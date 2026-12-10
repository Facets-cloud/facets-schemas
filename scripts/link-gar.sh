#!/usr/bin/env bash
# Usage: link-gar.sh <artifactory_name> <callback_host> <webhookId> [--yes]
# Before changing anything the script shows what it will do and asks for a typed "yes";
# --yes (or FACETS_ASSUME_YES=1) skips that prompt.

# No -u: the menu answers below are read as possibly-empty numbers.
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

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 <artifactory_name> <callback_uri> <webhookId> [--yes]"
    exit 1
fi

artifactory_name="$1"
callback_uri="$2"
webhookId="$3"
check_host "$callback_uri"
# Used in the service account id ($artifactory_name-sa): GCP allows lowercase letters, digits and '-'.
[[ "$artifactory_name" =~ ^[a-z][a-z0-9-]*$ ]] || die "invalid name (lowercase letters, digits, '-'; starts with a letter): $artifactory_name"
[ -n "$webhookId" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

# Prompt user to select a Google Cloud project
echo "Fetching list of Google Cloud projects..."
project_list=$(gcloud projects list --format="value(projectId)")

echo "Available Google Cloud Projects:"
PS3="Please select the project number: "
# shellcheck disable=SC2086 # one project id per word
select project_id in $project_list; do
    if [ -n "$project_id" ]; then
        echo "You have selected project: $project_id"
        # Local gcloud setting only; the repository list below reads from this project.
        gcloud config set project "$project_id"
        break
    else
        echo "Invalid selection. Please try again."
    fi
done

valid_locations=$(gcloud artifacts locations list --format="value(name)")
available_formats=("DOCKER" "MAVEN" "NPM" "APT" "YUM")

read -r -p "Do you want to create a new Google Artifact Registry (N/y)? " create_new_gar

repository_name="$artifactory_name" # Default to the name provided by the user

if [[ $create_new_gar =~ ^[Yy]$ ]]; then
    read -r -p "Enter a name for the new Google Artifact Registry: " new_gar_name
    repository_name="$new_gar_name" # Use the new name

    while true; do
        read -r -p "Enter the location for the new Artifact Registry (e.g., us-central1): " location
        
        if echo "$valid_locations" | grep -qxF -- "$location"; then
            break
        else
            echo "Invalid location. Valid locations are:"
            echo "$valid_locations"
            echo "Please try again."
        fi
    done

    read -r -p "Enter the description for the new Artifact Registry: " description

    echo "Available repository formats:"
    for i in "${!available_formats[@]}"; do
        echo "$((i + 1))) ${available_formats[$i]}"
    done

    read -r -p "Select the number for the repository format: " format_selection
    format_index=$((format_selection - 1))

    if [ "$format_index" -lt 0 ] || [ "$format_index" -ge ${#available_formats[@]} ]; then
        echo "Invalid selection."
        exit 1
    fi

    format=${available_formats[$format_index]}
    gar_step="create $format Artifact Registry repository $repository_name in $location"
else
    # Assume that the location is provided for existing repositories
    gar_list_json=$(gcloud artifacts repositories list --format="json")
    
    # Parse the JSON and get an array of registry names
    IFS=$'\n' read -r -d '' -a gar_names < <(echo "$gar_list_json" | jq -r '.[].name' && printf '\0')
    
    echo "Available Google Artifact Registries:"
    for i in "${!gar_names[@]}"; do
        echo "$((i + 1))) ${gar_names[$i]}"
    done
    
    read -r -p "Select the number of the Google Artifact Registry you want to use: " selected_number
    selected_index=$((selected_number - 1))

    if [[ $selected_index -lt 0 ]] || [[ $selected_index -ge ${#gar_names[@]} ]]; then
        echo "Invalid selection."
        exit 1
    fi
    
    selected_registry_name="${gar_names[$selected_index]}"
    # Parse the location from the selected registry name
    location=$(echo "$selected_registry_name" | cut -d'/' -f4)
    repository_name=$(echo "$selected_registry_name" | cut -d'/' -f6)
    gar_step="use existing Artifact Registry repository $repository_name in $location"
fi

service_account_name="$artifactory_name-sa"
confirm "$callback_uri" \
    "in GCP project $project_id: $gar_step" \
    "create service account $service_account_name@$project_id.iam.gserviceaccount.com and grant it roles/artifactregistry.writer and roles/storage.objectViewer on the whole project" \
    "create a key for that service account and send it to Facets (it is not shown here)"

if [[ $create_new_gar =~ ^[Yy]$ ]]; then
    # Create the new Artifact Registry
    gcloud artifacts repositories create "$repository_name" \
        --repository-format="$format" \
        --location="$location" \
        --description="$description"
fi

# Construct the URI for the Artifact Registry
project_id=$(gcloud config get-value core/project)
uri="https://${location}-docker.pkg.dev/${project_id}/${repository_name}"

echo "The Google Artifact Registry URI is: $uri"

# Create a service account and fetch its credentials
gcloud iam service-accounts create "$service_account_name" --display-name "Artifact Registry Service Account"
gcloud projects add-iam-policy-binding "$project_id" \
    --member="serviceAccount:$service_account_name@$project_id.iam.gserviceaccount.com" \
    --role="roles/artifactregistry.writer"
gcloud projects add-iam-policy-binding "$project_id" \
    --member="serviceAccount:$service_account_name@$project_id.iam.gserviceaccount.com" \
    --role="roles/storage.objectViewer"
key_dir=$(mktemp -d)
trap 'rm -rf "$key_dir"' EXIT
key_path="$key_dir/key.json"
gcloud iam service-accounts keys create "$key_path" --iam-account "$service_account_name@$project_id.iam.gserviceaccount.com"

# Send the base64 key on stdin: it is never in any process's argv.
base64 < "$key_path" | tr -d '\n' | jq -Rc --arg name "$artifactory_name" --arg uri "$uri" --arg w "$webhookId" \
        '{payload:{artifactoryName:$name,artifactoryType:"GOOGLE_ARTIFACT_REGISTRY",password:.,uri:$uri,username:"_json_key_base64"},webhookId:$w}' |
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 -X POST "https://$callback_uri/public/v1/link-docker-registries" \
        -H "Content-Type: application/json" \
        --data-binary @-
echo

echo "CURL request to the callback URI has been made with the Google Artifact Registry details."
