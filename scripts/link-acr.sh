#!/usr/bin/env bash
# Usage: link-acr.sh <account_name> <callback_host> <webhookId> [--yes]
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.

# Exit if any command fails. No -u: the menu answers below are read as possibly-empty numbers.
set -eo pipefail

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

# Check for required parameters
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 <account_name> <callback_uri> <webhookId> [--yes]"
    exit 1
fi

# Assign parameters to variables
account_name="$1"
callback_uri="$2"
webhookId="$3"
check_host "$callback_uri"
[ -n "$account_name" ] || die "account name is required"
[ -n "$webhookId" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

# Function to validate Azure location
validate_location() {
    local location=$1 valid_locations
    valid_locations=$(az account list-locations --query "[].name" --output tsv)
    if echo "$valid_locations" | grep -w -q "$location"; then
        return 0
    else
        return 1
    fi
}

# Function to validate ACR name availability
validate_acr_name() {
    local acr_name=$1
    az acr check-name --name "$acr_name" --query "nameAvailable" --output tsv
}

# Ask the user which subscription they would like to use
subscriptions_list=$(az account list --query "[].{name:name, id:id}" --output json)
subscriptions_count=$(echo "$subscriptions_list" | jq length)

echo "Available Azure Subscriptions:"
for i in $(seq 0 $((subscriptions_count - 1))); do
    subscription_name=$(echo "$subscriptions_list" | jq -r ".[$i].name")
    subscription_id=$(echo "$subscriptions_list" | jq -r ".[$i].id")
    echo "$((i + 1))) $subscription_name ($subscription_id)"
done

read -r -p "Select the Azure Subscription you want to use: " selected_subscription_number
selected_subscription_index=$((selected_subscription_number - 1))

# Validate selection
if [ "$selected_subscription_index" -lt 0 ] || [ "$selected_subscription_index" -ge "$subscriptions_count" ]; then
    echo "Invalid selection."
    exit 1
fi

selected_subscription_id=$(echo "$subscriptions_list" | jq -r ".[$selected_subscription_index].id")

# Set the selected subscription
az account set --subscription "$selected_subscription_id"

# Ask the user if they want to create a new ACR or use an existing one
echo "Do you want to create a new Azure Container Registry or use an existing one?"
options=("Create a new Azure Container Registry" "Use an existing Azure Container Registry")
for i in "${!options[@]}"; do
    echo "$((i + 1))) ${options[$i]}"
done

read -r -p "Slect your option " choice
choice=$((choice - 1))

create_acr=false
if [ "$choice" -eq 0 ]; then
    # User wants to create a new ACR

    # List available resource groups
    resource_groups_list=$(az group list --query "[].{name:name}" --output tsv)
    read -r -d '' -a resource_groups <<< "$resource_groups_list" || true

    echo "Available Azure Resource Groups:"
    for i in "${!resource_groups[@]}"; do
        echo "$((i + 1))) ${resource_groups[$i]}"
    done

    read -r -p "Select the Azure Resource Group you want to use: " selected_resource_group_number
    selected_resource_group_index=$((selected_resource_group_number - 1))

    # Validate selection
    if [ "$selected_resource_group_index" -lt 0 ] || [ "$selected_resource_group_index" -ge ${#resource_groups[@]} ]; then
        echo "Invalid selection."
        exit 1
    fi

    selected_resource_group=${resource_groups[$selected_resource_group_index]}

    # Ask the user for location and validate it
    while true; do
        read -r -p "Enter the location for the new ACR: " location
        if validate_location "$location"; then
            break
        else
            echo "Invalid location. Valid locations are:"
            az account list-locations --query "[].name" --output tsv | column
        fi
    done

    # Ask the user for ACR name and validate availability
    while true; do
        read -r -p "Enter a name for the new Azure Container Registry: " new_acr_name
        if [ "$(validate_acr_name "$new_acr_name")" = "true" ]; then
            break
        else
            echo "ACR name '$new_acr_name' is not available. Please try another name."
        fi
    done

    # Provide a numbered list for SKU selection
    skus=("Basic" "Standard" "Premium")

    echo "Available SKUs:"
    for i in "${!skus[@]}"; do
        echo "$((i + 1))) ${skus[$i]}"
    done

    read -r -p "Select the SKU you want to use: " selected_sku_number
    selected_sku_index=$((selected_sku_number - 1))

    # Validate selection
    if [ "$selected_sku_index" -lt 0 ] || [ "$selected_sku_index" -ge ${#skus[@]} ]; then
        echo "Invalid selection."
        exit 1
    fi

    acr_sku=${skus[$selected_sku_index]}

    create_acr=true
    acr_name=$new_acr_name
else
    # User wants to use an existing ACR in the selected subscription
    acr_list=$(az acr list --subscription "$selected_subscription_id" --query "[].{name:name}" --output tsv)
    read -r -d '' -a acr_names <<< "$acr_list" || true # Convert to an array

    echo "Available Azure Container Registries:"
    for i in "${!acr_names[@]}"; do
        echo "$((i + 1))) ${acr_names[$i]}"
    done

    # Ask the user to select an ACR by number
    read -r -p "Select the Azure Container Registry you want to use: " selected_number
    selected_index=$((selected_number - 1))

    # Validate selection
    if [ "$selected_index" -lt 0 ] || [ "$selected_index" -ge ${#acr_names[@]} ]; then
        echo "Invalid selection."
        exit 1
    fi

    # Get the chosen ACR name
    acr_name=${acr_names[$selected_index]}
fi

if $create_acr; then
    acr_step="create container registry $acr_name ($acr_sku, $location) in resource group $selected_resource_group with the admin user enabled"
else
    acr_step="use existing container registry $acr_name"
fi
confirm "$callback_uri" \
    "in Azure subscription $selected_subscription_id: $acr_step" \
    "send its admin username and password (push and pull on the whole registry) to Facets (the password is not shown here)"

if $create_acr; then
    # Create the new ACR and enable admin user
    az acr create --name "$new_acr_name" --resource-group "$selected_resource_group" --sku "$acr_sku" --location "$location" --admin-enabled true
fi

# Get the login server for the ACR
acr_login_server="https://$(az acr show --name "$acr_name" --query loginServer --output tsv)"

# Get the credentials for the ACR
acr_username=$(az acr credential show --name "$acr_name" --query "username" --output tsv)
acr_password=$(az acr credential show --name "$acr_name" --query "passwords[0].value" --output tsv)

# The password reaches jq through its environment and curl on stdin, never through argv (visible in ps).
FACETS_ACR_PASSWORD=$acr_password jq -cn --arg name "$account_name" --arg uri "$acr_login_server" --arg user "$acr_username" --arg w "$webhookId" \
        '{payload:{artifactoryName:$name,artifactoryType:"AZURE_CONTAINER_REGISTRY",password:$ENV.FACETS_ACR_PASSWORD,uri:$uri,username:$user},webhookId:$w}' |
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 -X POST "https://$callback_uri/public/v1/link-docker-registries" \
        -H "Content-Type: application/json" \
        --data-binary @-
echo

# Inform the user that the script is finished
echo "CURL request to the callback URI has been made with the ACR credentials."
