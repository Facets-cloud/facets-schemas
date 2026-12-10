#!/usr/bin/env bash
# Usage: azure-account-link.sh <CP_URL> <PRINCIPAL_NAME> <WEBHOOK_ID> [--yes]
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.
set -euo pipefail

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

# Prompt for access mode
echo "Select access mode:"
echo "  1) Write access (default) - Use this to provision environments in Azure using Facets"
echo "  2) Read-only access - Use this to discover Facets blueprint from existing setup"
ACCESS_MODE=""
read -r -p "Enter choice [1]: " ACCESS_MODE || true

# Default to write mode if empty
ACCESS_MODE=${ACCESS_MODE:-1}

# Read-only mode runs the reader script, which asks for its own confirmation.
if [ "$ACCESS_MODE" = "2" ]; then
    echo ""
    echo "Read-only mode selected. Downloading reader script..."
    # ponytail: still fetched at run time (verified TLS, --fail); pin by commit SHA or inline it once scripts are versioned.
    READER_SCRIPT_URL="https://facets-cloud.github.io/facets-schemas/scripts/azure-account-link-reader.sh"
    TEMP_DIR=$(mktemp -d)
    trap 'rm -rf "$TEMP_DIR"' EXIT
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 "$READER_SCRIPT_URL" -o "$TEMP_DIR/reader.sh" \
        || die "failed to download reader script from $READER_SCRIPT_URL"

    echo "Executing reader script..."
    echo ""
    # Not exec: the EXIT trap removes the downloaded reader afterwards.
    FACETS_ASSUME_YES=$ASSUME_YES bash "$TEMP_DIR/reader.sh" "$CP_URL" "$PRINCIPAL_NAME" "$WEBHOOK_ID"
    exit 0
elif [ "$ACCESS_MODE" != "1" ]; then
    echo "Invalid choice. Defaulting to write access mode."
fi

echo ""
echo "Write access mode selected. Continuing with full permissions..."
echo ""

# Fetch all subscriptions in JSON format
echo "Fetching available subscriptions..."
SUBSCRIPTIONS_JSON=$(az account list --query "[].{name:name, id:id}" --output json) \
    || die "Failed to fetch subscriptions. Ensure you're logged in and try again."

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
    "create custom role facets-$PRINCIPAL_NAME in Azure subscription '$SUBSCRIPTION_NAME' ($SUBSCRIPTION_ID): write access to resource groups, networking, AKS, storage, databases, Redis, App Service, Service Bus and role assignments (it can grant itself more access)" \
    "create service principal facets-$PRINCIPAL_NAME with that role and a client secret" \
    "send the client secret to Facets (it is not shown here)"

# Set the subscription context
az account set --subscription "$SUBSCRIPTION_ID" &>/dev/null || die "Failed to set the subscription context."

ROLE_DEFINITION=$(jq -n --arg name "facets-$PRINCIPAL_NAME" --arg scope "/subscriptions/$SUBSCRIPTION_ID" '{
  "Name": $name,
  "Description": "Custom role with minimal permissions",
  "Actions": [
    "Microsoft.Resources/subscriptions/resourceGroups/*",
    "Microsoft.Network/virtualNetworks/*",
    "Microsoft.Network/networkSecurityGroups/*",
    "Microsoft.Network/publicIPAddresses/*",
    "Microsoft.Network/natGateways/*",
    "Microsoft.ContainerService/*",
    "Microsoft.Storage/storageAccounts/*",
    "Microsoft.Authorization/roleAssignments/*",
    "Microsoft.Network/privateDnsZones/*",
    "Microsoft.DBforMySQL/flexibleServers/*",
    "Microsoft.ManagedIdentity/userAssignedIdentities/*",
    "Microsoft.Network/applicationGateways/*",
    "Microsoft.Cache/redis/*",
    "Microsoft.Web/serverFarms/*",
    "Microsoft.Web/sites/*",
    "Microsoft.ServiceBus/namespaces/*",
    "Microsoft.ContainerService/managedClusters/*",
    "Microsoft.Compute/disks/write",
    "Microsoft.Compute/disks/read",
    "Microsoft.ServiceFabricMesh/register/action",
    "Microsoft.Network/routeTables/*",
    "Microsoft.DBforPostgreSQL/flexibleServers/*"
  ],
  "AssignableScopes": [$scope]
}')
az role definition create --role-definition "$ROLE_DEFINITION" \
    || echo "Role creation failed (may already exist). Proceeding anyway..."

# Create the Service Principal with retry to handle Azure role propagation delay
SP_JSON=""
MAX_RETRIES=4
RETRY_WAIT=30

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
SP_ERROR_FILE="$TEMP_DIR/sp-error"

for i in $(seq 1 $MAX_RETRIES); do
    # Keep stderr out of SP_JSON. The az CLI prints warnings to stderr, and a warning
    # in front of the JSON makes every jq call below return an empty value.
    if SP_JSON=$(az ad sp create-for-rbac --name "facets-$PRINCIPAL_NAME" --role "facets-$PRINCIPAL_NAME" --scopes /subscriptions/"$SUBSCRIPTION_ID" --only-show-errors --output json 2>"$SP_ERROR_FILE"); then
        break
    fi
    cat "$SP_ERROR_FILE"
    if [ "$i" -lt $MAX_RETRIES ]; then
        echo "Service Principal creation failed (attempt $i/$MAX_RETRIES). Role may still be propagating. Retrying in ${RETRY_WAIT}s..."
        sleep $RETRY_WAIT
    else
        die "Failed to create Service Principal after $MAX_RETRIES attempts."
    fi
done

# Extract necessary data from SP_JSON
CLIENT_ID=$(echo "$SP_JSON" | jq -r '.appId // empty')
CLIENT_SECRET=$(echo "$SP_JSON" | jq -r '.password // empty')
TENANT_ID=$(echo "$SP_JSON" | jq -r '.tenant // empty')

if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ] || [ -z "$TENANT_ID" ]; then
    echo "Could not read appId, password, and tenant from the Service Principal output. Output (password removed) was:"
    echo "$SP_JSON" | jq 'del(.password)' 2>/dev/null || echo "(not JSON)"
    exit 1
fi

echo "Service Principal created successfully."
# Never print the password: it ends up in screen shares and logs.
echo "$SP_JSON" | jq 'del(.password)'

# Sleep 10 seconds
echo "Sleeping 10 seconds"
sleep 10

# The secret reaches jq through its environment and curl on stdin, never through argv (visible in ps).
CURL_RESPONSE=$(FACETS_CLIENT_SECRET=$CLIENT_SECRET jq -cn --arg n "$PRINCIPAL_NAME" --arg c "$CLIENT_ID" --arg sub "$SUBSCRIPTION_ID" --arg t "$TENANT_ID" --arg w "$WEBHOOK_ID" \
        '{payload:{name:$n,clientId:$c,clientSecret:$ENV.FACETS_CLIENT_SECRET,subscriptionId:$sub,tenantId:$t},webhookId:$w}' |
    curl --silent --show-error --proto '=https' --tlsv1.2 -o /dev/null -w "%{http_code}" -X POST "https://$CP_URL/public/v1/link-azure" \
        -H "accept: */*" -H "Content-Type: application/json; charset=utf-8" --data-binary @-) || true

if [ "$CURL_RESPONSE" != 200 ]; then
    echo "Failed to send data to the specified URL. HTTP response code: $CURL_RESPONSE"
    exit 1
fi

echo "Data successfully sent to the specified URL."
