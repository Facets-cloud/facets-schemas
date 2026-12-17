#!/usr/bin/env bash
# Usage: azure-account-link-reader.sh <CP_URL> <PRINCIPAL_NAME> <WEBHOOK_ID> [--yes]
# No set -e: the flow below checks each step's status itself and skips optional steps that fail.

# --- Shared by the link scripts. Each one is downloaded on its own, so this block is copied, not sourced.
ASSUME_YES=${FACETS_ASSUME_YES:-0}
_args=()
for _a in "$@"; do case "$_a" in -y|--yes) ASSUME_YES=1 ;; *) _args+=("$_a") ;; esac; done
set -- ${_args[@]+"${_args[@]}"}
die() { echo "ERROR: $*" >&2; exit 1; }
check_host() { [[ "$1" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "invalid control plane host: $1"; }
# confirm <cp host> <line>...: show what will change and where the result goes, then require a typed "yes".
confirm() {
    local host=$1 reply=""; shift
    {
        echo; echo "This will:"; printf '  - %s\n' "$@"
        echo "  - send the result to the Facets control plane at https://$host"
        case "${host%:*}" in
            *.facets.cloud|*.facetsapp.cloud) ;;
            *) echo; echo "WARNING: $host is not a Facets-hosted control plane (*.facets.cloud, *.facetsapp.cloud)."
               echo "Continue only if it is your own Facets control plane and you copied this command from it." ;;
        esac
        echo
    } >&2
    [ "$ASSUME_YES" = 1 ] && return 0
    printf "Type 'yes' to continue: " >&2
    # The terminal, not stdin, so this still asks when the script is piped in.
    if ! read -r reply 2>/dev/null < "${FACETS_PROMPT_IN:-/dev/tty}"; then
        echo >&2; die "no terminal to confirm on; re-run with --yes to skip the confirmation"
    fi
    [ "$reply" = yes ] || { echo "Aborted. Nothing was changed." >&2; exit 1; }
}
# --- end of shared block

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 <CP_URL> <PRINCIPAL_NAME> <WEBHOOK_ID> [--yes]"
    exit 1
fi

CP_URL=$1
PRINCIPAL_NAME="$2"
WEBHOOK_ID=$3
check_host "$CP_URL"
[ -n "$PRINCIPAL_NAME" ] || die "principal name is required"
[ -n "$WEBHOOK_ID" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

# Track if aks-preview extension was removed
EXTENSION_REMOVED=false

# Fetch all subscriptions in JSON format
echo "Fetching available subscriptions..."
SUBSCRIPTIONS_JSON=$(az account list --query "[].{name:name, id:id}" --output json --only-show-errors)

if [ $? -ne 0 ]; then
    echo "Failed to fetch subscriptions. Ensure you're logged in and try again."
    exit 1
fi

# Convert JSON to "CSV"
SUBSCRIPTIONS=$(echo "$SUBSCRIPTIONS_JSON" | jq -r '.[] | "\(.name):\(.id)"')

if [ -z "$SUBSCRIPTIONS" ]; then
    echo "No subscriptions are available."
    exit 1
fi

# Display subscriptions and prompt for choice
echo "Please select a subscription by number:"
SUBSCRIPTION_ID=""
IFS=$'\n' # Ensure we split lines on newlines
# shellcheck disable=SC2086 # split on the newlines set just above
select SUBSCRIPTION_LINE in $SUBSCRIPTIONS; do
    SUBSCRIPTION_NAME=$(echo "$SUBSCRIPTION_LINE" | cut -d":" -f1)
    SUBSCRIPTION_ID=$(echo "$SUBSCRIPTION_LINE" | cut -d":" -f2)
    if [ -n "$SUBSCRIPTION_ID" ]; then
        echo "You have selected subscription '$SUBSCRIPTION_NAME' with ID '$SUBSCRIPTION_ID'"
        break
    else
        echo "Invalid selection. Please select a number from the list."
    fi
done
[ -n "$SUBSCRIPTION_ID" ] || die "no subscription selected"
IFS=$' \t\n'

confirm "$CP_URL" \
    "create service principal facets-$PRINCIPAL_NAME with the Reader role on Azure subscription '$SUBSCRIPTION_NAME' ($SUBSCRIPTION_ID) and a client secret" \
    "optionally (you are asked next) give it read and run-command access to AKS clusters you pick" \
    "send the client secret to Facets (it is not shown here)"

# Set the subscription context
az account set --subscription "$SUBSCRIPTION_ID" &>/dev/null

if [ $? -ne 0 ]; then
    echo "Failed to set the subscription context."
    exit 1
fi

# Create the Service Principal with Reader role, with retry to handle transient propagation delays
SP_JSON=""
MAX_RETRIES=4
RETRY_WAIT=30

for i in $(seq 1 $MAX_RETRIES); do
    # stderr apart from SP_JSON: a warning in front of the JSON breaks jq below.
    if SP_JSON=$(az ad sp create-for-rbac --name "facets-$PRINCIPAL_NAME" --role "Reader" --scopes /subscriptions/"$SUBSCRIPTION_ID" --only-show-errors --output json); then
        break
    fi
    if [ "$i" -lt $MAX_RETRIES ]; then
        echo "Service Principal creation failed (attempt $i/$MAX_RETRIES). Retrying in ${RETRY_WAIT}s..."
        sleep $RETRY_WAIT
    else
        echo "Failed to create Service Principal after $MAX_RETRIES attempts."
        exit 1
    fi
done

# Extract necessary data from SP_JSON
CLIENT_ID=$(echo "$SP_JSON" | jq -r .appId)
CLIENT_SECRET=$(echo "$SP_JSON" | jq -r .password)
TENANT_ID=$(echo "$SP_JSON" | jq -r .tenant)

echo "Service Principal created successfully."
# Never print the password: it ends up in screen shares and logs.
echo "$SP_JSON" | jq 'del(.password)'

# Ask if user wants to add AKS cluster read access
echo ""
read -r -p "Do you want to add read access to AKS clusters? (y/n): " ADD_AKS_ACCESS

if [[ "$ADD_AKS_ACCESS" =~ ^[Yy]$ ]]; then
    echo "Fetching AKS clusters in subscription..."
    AKS_CLUSTERS_JSON=$(az aks list --subscription "$SUBSCRIPTION_ID" --query "[].{name:name, resourceGroup:resourceGroup, id:id, enableAzureRbac:aadProfile.enableAzureRbac}" --output json --only-show-errors 2>&1)
    AKS_LIST_EXIT_CODE=$?

    # Check if it's the msrestazure error and offer to fix it
    if [ $AKS_LIST_EXIT_CODE -ne 0 ] && echo "$AKS_CLUSTERS_JSON" | grep -q "No module named 'msrestazure'"; then
        echo ""
        echo "Detected an Azure CLI extension issue with 'aks-preview'."
        echo "The extension has a broken dependency that prevents AKS commands from working."
        echo ""
        read -r -p "Temporarily remove 'aks-preview' extension to continue? (It will be reinstalled at the end) [y/N]: " REMOVE_EXTENSION

        if [[ "$REMOVE_EXTENSION" =~ ^[Yy]$ ]]; then
            echo "Removing aks-preview extension..."
            az extension remove --name aks-preview &>/dev/null

            if [ $? -eq 0 ]; then
                EXTENSION_REMOVED=true
                echo "Extension removed. Retrying..."
                echo ""

                # Retry fetching clusters
                echo "Fetching AKS clusters in subscription..."
                AKS_CLUSTERS_JSON=$(az aks list --subscription "$SUBSCRIPTION_ID" --query "[].{name:name, resourceGroup:resourceGroup, id:id, enableAzureRbac:aadProfile.enableAzureRbac}" --output json --only-show-errors 2>&1)
                AKS_LIST_EXIT_CODE=$?
            else
                echo "Failed to remove extension. Skipping AKS configuration..."
            fi
        else
            echo "Skipping AKS configuration..."
        fi
    fi

    if [ $AKS_LIST_EXIT_CODE -ne 0 ]; then
        echo "Failed to fetch AKS clusters. Skipping AKS configuration..."
    elif [ "$(echo "$AKS_CLUSTERS_JSON" | jq 'length')" -eq 0 ]; then
        echo "No AKS clusters found in this subscription."
    else
        # Filter clusters with Azure RBAC enabled
        RBAC_ENABLED_CLUSTERS=$(echo "$AKS_CLUSTERS_JSON" | jq '[.[] | select(.enableAzureRbac == true)]')
        RBAC_CLUSTER_COUNT=$(echo "$RBAC_ENABLED_CLUSTERS" | jq 'length')

        if [ "$RBAC_CLUSTER_COUNT" -eq 0 ]; then
            echo ""
            echo "No AKS clusters with Azure RBAC enabled found in this subscription."
            echo "To enable Azure RBAC on a cluster, run:"
            echo "  az aks update --resource-group <RG> --name <CLUSTER> --enable-azure-rbac"
            echo ""
            echo "Skipping AKS configuration..."
        else
            # Display clusters with Azure RBAC enabled
            echo ""
            echo "Available AKS clusters (with Azure RBAC enabled):"
            echo "$RBAC_ENABLED_CLUSTERS" | jq -r '.[] | "  - \(.name) (RG: \(.resourceGroup))"'
            echo ""
            echo "Enter cluster names separated by spaces (or 'all' for all clusters):"
            read -r -p "Clusters: " CLUSTER_INPUT

            SELECTED_CLUSTERS=()
            if [[ "$CLUSTER_INPUT" == "all" ]]; then
                read -r -d '' -a SELECTED_CLUSTERS < <(echo "$RBAC_ENABLED_CLUSTERS" | jq -r '.[].name') || true
            else
                read -ra SELECTED_CLUSTERS <<< "$CLUSTER_INPUT"
            fi

            # Verify all selected clusters exist in the RBAC-enabled list
            CLUSTERS_TO_GRANT=()

            for CLUSTER_NAME in "${SELECTED_CLUSTERS[@]}"; do
                CLUSTER_INFO=$(echo "$RBAC_ENABLED_CLUSTERS" | jq -r --arg name "$CLUSTER_NAME" '.[] | select(.name == $name)')

                if [ -z "$CLUSTER_INFO" ]; then
                    echo "Warning: Cluster '$CLUSTER_NAME' not found or does not have Azure RBAC enabled. Skipping..."
                    continue
                fi

                CLUSTER_ID=$(echo "$CLUSTER_INFO" | jq -r '.id')
                CLUSTERS_TO_GRANT+=("$CLUSTER_ID:$CLUSTER_NAME")
            done

            if [ ${#CLUSTERS_TO_GRANT[@]} -eq 0 ]; then
                echo "No valid clusters selected. Skipping AKS role assignment."
            else
            echo ""
            echo "Granting AKS read access to ${#CLUSTERS_TO_GRANT[@]} cluster(s)..."

            for CLUSTER_DATA in "${CLUSTERS_TO_GRANT[@]}"; do
                IFS=':' read -r CLUSTER_ID CLUSTER_NAME <<< "$CLUSTER_DATA"

                echo "  - Granting access to '$CLUSTER_NAME'..."

                # Assign Azure Kubernetes Service RBAC Reader role (at cluster scope = all namespaces)
                RBAC_READER_ERROR=$(az role assignment create \
                    --assignee "$CLIENT_ID" \
                    --role "Azure Kubernetes Service RBAC Reader" \
                    --scope "$CLUSTER_ID" 2>&1)

                if [ $? -ne 0 ]; then
                    echo "    Warning: Failed to assign RBAC Reader role to '$CLUSTER_NAME'"
                    if echo "$RBAC_READER_ERROR" | grep -q "already exists"; then
                        echo "    (Role assignment already exists)"
                    else
                        echo "    Error: $RBAC_READER_ERROR"
                    fi
                fi

                # Assign Cluster User role for credential access
                CLUSTER_USER_ERROR=$(az role assignment create \
                    --assignee "$CLIENT_ID" \
                    --role "Azure Kubernetes Service Cluster User Role" \
                    --scope "$CLUSTER_ID" 2>&1)

                if [ $? -ne 0 ]; then
                    echo "    Warning: Failed to assign Cluster User role to '$CLUSTER_NAME'"
                    if echo "$CLUSTER_USER_ERROR" | grep -q "already exists"; then
                        echo "    (Role assignment already exists)"
                    else
                        echo "    Error: $CLUSTER_USER_ERROR"
                    fi
                fi

                # Create custom role definition for remote access if it doesn't exist
                CUSTOM_ROLE_NAME="AKS Remote Access Reader"
                ROLE_EXISTS=$(az role definition list --name "$CUSTOM_ROLE_NAME" --subscription "$SUBSCRIPTION_ID" --query "[].name" -o tsv)

                if [ -z "$ROLE_EXISTS" ]; then
                    az role definition create --role-definition "{
                        \"Name\": \"$CUSTOM_ROLE_NAME\",
                        \"Description\": \"Enables remote viewing of cluster resources without network access\",
                        \"Actions\": [
                            \"Microsoft.ContainerService/managedClusters/runcommand/action\",
                            \"Microsoft.ContainerService/managedClusters/commandResults/read\"
                        ],
                        \"AssignableScopes\": [\"/subscriptions/$SUBSCRIPTION_ID\"]
                    }" &>/dev/null
                fi

                # Assign the custom remote access role
                CUSTOM_ROLE_ERROR=$(az role assignment create \
                    --assignee "$CLIENT_ID" \
                    --role "$CUSTOM_ROLE_NAME" \
                    --scope "$CLUSTER_ID" 2>&1)

                if [ $? -eq 0 ]; then
                    echo "    ✓ Successfully granted read access to '$CLUSTER_NAME'"
                else
                    echo "    Warning: Failed to assign remote access role to '$CLUSTER_NAME'"
                    if echo "$CUSTOM_ROLE_ERROR" | grep -q "already exists"; then
                        echo "    (Role assignment already exists)"
                        echo "    ✓ Read access already configured for '$CLUSTER_NAME'"
                    else
                        echo "    Error: $CUSTOM_ROLE_ERROR"
                    fi
                fi
            done

                echo ""
                echo "AKS cluster access configuration complete."
            fi
        fi
    fi
fi

# Sleep 10 seconds
echo ""
echo "Sleeping 10 seconds..."
sleep 10

# The secret reaches jq through its environment and curl on stdin, never through argv (visible in ps).
CURL_RESPONSE=$(FACETS_CLIENT_SECRET=$CLIENT_SECRET jq -cn \
  --arg name "$PRINCIPAL_NAME" \
  --arg clientId "$CLIENT_ID" \
  --arg subscriptionId "$SUBSCRIPTION_ID" \
  --arg tenantId "$TENANT_ID" \
  --arg webhookId "$WEBHOOK_ID" \
  '{payload: {name: $name, clientId: $clientId, clientSecret: $ENV.FACETS_CLIENT_SECRET, subscriptionId: $subscriptionId, tenantId: $tenantId}, webhookId: $webhookId}' |
  curl --silent --show-error --proto '=https' --tlsv1.2 -w "\n%{http_code}" -X POST "https://$CP_URL/public/v1/link-azure" \
    -H "accept: */*" -H "Content-Type: application/json; charset=utf-8" --data-binary @-)

HTTP_CODE=$(echo "$CURL_RESPONSE" | tail -n1)
RESPONSE_BODY=$(echo "$CURL_RESPONSE" | sed '$d')

if [ "$HTTP_CODE" != 200 ]; then
    echo "Failed to send data to the specified URL. HTTP response code: $HTTP_CODE"
    echo "Response body: $RESPONSE_BODY"
    exit 1
fi

echo "Data successfully sent to the specified URL."

# Reinstall aks-preview extension if it was removed
if [ "$EXTENSION_REMOVED" = true ]; then
    echo ""
    echo "Reinstalling aks-preview extension..."
    az extension add --name aks-preview &>/dev/null

    if [ $? -eq 0 ]; then
        echo "Extension reinstalled successfully."
    else
        echo "Warning: Failed to reinstall aks-preview extension."
        echo "You can manually reinstall it with: az extension add --name aks-preview"
    fi
fi
