#!/usr/bin/env bash
# Usage: link-gar.sh <artifactory_name> <callback_host> <webhookId> [--yes]
# Keyless: link-gar.sh <artifactory_name> <callback_host> <webhookId> --trust <member> [--repository <uri>] [--pull-project <project id>]... [--yes]
#   --trust         who may use the registry's service account; copied from Facets. No key is created.
#   --repository    link this repository without asking. Used to move a registry that has a key, so
#                   the script stops before switching when its clusters could not pull afterwards.
#   --pull-project  a Google project whose clusters pull from the registry; repeat for more.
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

# --- Keyless mode (--trust): no key is created. Today's three-argument call skips all of this.
usage_keyless() { echo "Usage: $0 <artifactory_name> <callback_uri> <webhookId> --trust <member> [--repository <uri>] [--pull-project <project id>]... [--yes]" >&2; exit 1; }

# --- Copied to gar-allow-project.sh, which is downloaded on its own. Keep the two the same.
PROJECT_RE='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
# parse_repository <uri>: sets LOCATION, PROJECT_ID and REPOSITORY.
parse_repository() {
    local re='^(https://)?([a-z][a-z0-9-]*)-docker[.]pkg[.]dev/([a-z][a-z0-9-]{4,28}[a-z0-9])/([a-z][a-z0-9-]{0,62}|((us|eu|asia)[.])?gcr[.]io)/?$'
    [[ "$1" =~ $re ]] || die "the repository must be https://<location>-docker.pkg.dev/<project>/<repository>, got: $1"
    LOCATION=${BASH_REMATCH[2]}; PROJECT_ID=${BASH_REMATCH[3]}; REPOSITORY=${BASH_REMATCH[4]}
}
# project_number <project id>: its number, or nothing when it cannot be read.
project_number() {
    local n
    n=$(gcloud projects describe "$1" --format='value(projectNumber)' 2>/dev/null) || n=""
    if [[ "$n" =~ ^[0-9]+$ ]]; then echo "$n"; fi
}
# Every service account of a Google project, which includes those its cluster nodes run as.
project_members() { echo "principalSet://cloudresourcemanager.googleapis.com/projects/$1/type/ServiceAccount"; }
# allow_project <project number>: lets that project's service accounts read the repository.
allow_project() {
    gcloud artifacts repositories add-iam-policy-binding "$REPOSITORY" --location "$LOCATION" --project "$PROJECT_ID" \
        --member "$(project_members "$1")" --role roles/artifactregistry.reader >/dev/null
}
# --- end of copied block

# A just-created service account takes a while to show up in IAM, so grants on it are retried.
iam_retry() {
    local i
    for i in 1 2 3 4 5 6; do
        "$@" && return 0
        [ "$i" = 6 ] || { echo "IAM not ready yet, retrying in 10s..." >&2; sleep 10; }
    done
    return 1
}
# choose <title> <default or empty> <option>...: asks on fd 3, sets CHOICE.
choose() {
    local title=$1 default=$2 i ans; shift 2
    echo "$title"
    for ((i = 1; i <= $#; i++)); do printf '  %2d) %s\n' "$i" "${!i}"; done
    while :; do
        if [ -n "$default" ]; then printf 'Number, or Enter for %s: ' "$default"; else printf 'Number: '; fi
        IFS= read -r -u 3 ans || die "nothing chosen"
        if [ -z "$ans" ] && [ -n "$default" ]; then CHOICE=$default; return; fi
        if [[ "$ans" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "$#" ]; then i=$((10#$ans)); CHOICE=${!i}; return; fi
        echo "Enter a number from 1 to $#."
    done
}
# Asks which Google projects pull, when the command names none. The registry's own is the default.
ask_pull_projects() {
    local ans p
    PULL_PROJECTS=("$PROJECT_ID")
    if [ "$HAVE_PROMPT" != 1 ]; then
        echo "No terminal to ask on: only clusters in $PROJECT_ID will be allowed to pull (name others with --pull-project)."
        return 0
    fi
    printf 'Google projects whose clusters pull from this registry, separated by spaces (Enter for %s): ' "$PROJECT_ID"
    IFS= read -r -u 3 ans || ans=""
    [ -n "$ans" ] || return 0
    PULL_PROJECTS=()
    for p in $ans; do
        [[ "$p" =~ $PROJECT_RE ]] || die "invalid project id: $p"
        PULL_PROJECTS+=("$p")
    done
}
# The command for someone who may change access on the repository.
print_grant() {
    local number=$2
    [ -n "$number" ] || number="\$(gcloud projects describe $1 --format='value(projectNumber)')"
    echo "  gcloud artifacts repositories add-iam-policy-binding $REPOSITORY --location $LOCATION --project $PROJECT_ID --role roles/artifactregistry.reader --member \"$(project_members "$number")\"" >&2
}

keyless() {
    [ "$#" -ge 3 ] || usage_keyless
    local name=$1 host=$2 webhook=$3 trust="" repository="" i p; shift 3
    PULL_PROJECTS=()
    while [ "$#" -gt 0 ]; do
        [ "$#" -ge 2 ] || usage_keyless
        case "$1" in
            --trust) trust=$2 ;;
            --repository) repository=$2 ;;
            --pull-project) [[ "$2" =~ $PROJECT_RE ]] || die "invalid --pull-project: $2"; PULL_PROJECTS+=("$2") ;;
            *) usage_keyless ;;
        esac
        shift 2
    done
    check_host "$host"
    [ -n "$name" ] || die "the registry name is required"
    [ -n "$webhook" ] || die "webhook id is required"
    command -v jq >/dev/null || die "jq not found"

    # One exact identity, never a set of them.
    local wif='^principal://iam[.]googleapis[.]com/projects/[0-9]+/locations/global/workloadIdentityPools/[a-z0-9-]+/subject/system:serviceaccount:[a-z0-9-]+:[a-z0-9.-]+$'
    local sa='^serviceAccount:[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com$'
    local trust_role
    if [[ "$trust" =~ $wif ]]; then trust_role=roles/iam.workloadIdentityUser
    elif [[ "$trust" =~ $sa ]]; then trust_role=roles/iam.serviceAccountTokenCreator
    else die "invalid --trust: ${trust:-<empty>}. Copy the whole command from Facets"; fi

    # The terminal, not stdin, so this still asks when the script is piped in.
    HAVE_PROMPT=0
    if { exec 3< "${FACETS_PROMPT_IN:-/dev/tty}"; } 2>/dev/null; then HAVE_PROMPT=1; fi
    if [ -n "$repository" ]; then
        parse_repository "$repository"
    else
        [ "$HAVE_PROMPT" = 1 ] || die "no terminal to choose a repository on; pass --repository <uri>"
        local list=() l current
        current=$(gcloud config get-value project 2>/dev/null || true)
        echo "Fetching available projects..."
        while IFS= read -r l; do if [ -n "$l" ]; then list+=("$l"); fi; done < <(gcloud projects list --filter="NOT projectId:sys-*" --format='value(projectId)')
        [ "${#list[@]}" -gt 0 ] || die "No projects are available. Ensure you're logged in."
        case " ${list[*]} " in *" $current "*) ;; *) current="" ;; esac
        choose "Which project holds the registry?" "$current" "${list[@]}"; PROJECT_ID=$CHOICE
        list=()
        # value(name) would print the short name only, without the location.
        while IFS= read -r l; do if [ -n "$l" ]; then list+=("$l"); fi; done < <(gcloud artifacts repositories list --project "$PROJECT_ID" --filter="format=DOCKER" --format='value(name.segment(1),name.segment(3),name.segment(5))' 2>/dev/null |
            awk 'NF==3 {print "https://" $2 "-docker.pkg.dev/" $1 "/" $3}')
        [ "${#list[@]}" -gt 0 ] || die "project $PROJECT_ID has no Docker repository in Artifact Registry. Create one, then run this again"
        choose "Which repository should Facets link?" "" "${list[@]}"
        parse_repository "$CHOICE"
    fi
    local uri="https://$LOCATION-docker.pkg.dev/$PROJECT_ID/$REPOSITORY" format
    format=$(gcloud artifacts repositories describe "$REPOSITORY" --location "$LOCATION" --project "$PROJECT_ID" --format='value(format)') ||
        die "could not read repository $uri"
    [ "$format" = DOCKER ] || die "$uri holds $format packages; only Docker repositories can be linked"

    [ "${#PULL_PROJECTS[@]}" -gt 0 ] || ask_pull_projects

    # Service account id: 6-30 characters. A name that does not fit as it is gets a checksum, so
    # two registries never share an account.
    local id
    id=$(printf '%s' "$name" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9-' '-')
    if [ "$id" != "$name" ] || [ "${#id}" -gt 23 ] || [ "${id%-}" != "$id" ]; then
        id="$(printf '%s' "$id" | cut -c1-12)-$(printf '%s' "$name" | cksum | cut -d' ' -f1)"
    fi
    id="gar-ro-$id"
    local email="$id@$PROJECT_ID.iam.gserviceaccount.com"

    local numbers=() plan=() unreadable=0 n
    for p in "${PULL_PROJECTS[@]}"; do
        n=$(project_number "$p"); numbers+=("$n")
        if [ -n "$n" ]; then
            plan+=("let every service account of Google project $p ($n) read that repository, so its clusters can pull. Anything there running as one of them can read it too, not only cluster nodes")
        else
            unreadable=1
            plan+=("NOT let clusters of Google project $p pull: its project number could not be read. The command to run is shown at the end")
        fi
    done
    # A registry that works with a key today must not lose it before its clusters can pull.
    if [ -n "$repository" ] && [ "$unreadable" = 1 ]; then
        echo "ERROR: could not read the number of every Google project that pulls. Nothing was changed." >&2
        echo "Ask someone who can to run the following, or get access to view those projects, then run this again:" >&2
        for i in "${!numbers[@]}"; do [ -n "${numbers[$i]}" ] || print_grant "${PULL_PROJECTS[$i]}" ""; done
        exit 1
    fi
    confirm "$host" \
        "use Artifact Registry repository $uri" \
        "${plan[@]}" \
        "in GCP project $PROJECT_ID: enable the Artifact Registry and IAM APIs, create service account $id (or reuse it) and grant it read on that repository (roles/artifactregistry.reader). It can also read any other repository there that is open to all service accounts of the project" \
        "let that service account be used only by $trust ($trust_role); no key is created"

    # Pull access first: when it fails on a move, nothing else has changed.
    local missing=()
    for i in "${!PULL_PROJECTS[@]}"; do
        if [ -z "${numbers[$i]}" ] || ! allow_project "${numbers[$i]}"; then missing+=("$i"); fi
    done
    if [ -n "$repository" ] && [ "${#missing[@]}" -gt 0 ]; then
        echo "ERROR: Google refused pull access, so the registry was not switched. Ask someone who can to run:" >&2
        for i in "${missing[@]}"; do print_grant "${PULL_PROJECTS[$i]}" "${numbers[$i]}"; done
        echo "Then run this command again." >&2
        exit 1
    fi

    gcloud services enable artifactregistry.googleapis.com iam.googleapis.com iamcredentials.googleapis.com --project "$PROJECT_ID"
    if gcloud iam service-accounts describe "$email" --project "$PROJECT_ID" >/dev/null 2>&1; then
        echo "Service account exists: $email"
    else
        gcloud iam service-accounts create "$id" --display-name "Facets registry reader" --project "$PROJECT_ID"
    fi
    iam_retry gcloud artifacts repositories add-iam-policy-binding "$REPOSITORY" --location "$LOCATION" --project "$PROJECT_ID" \
        --member "serviceAccount:$email" --role roles/artifactregistry.reader >/dev/null || die "could not let $email read $uri"
    iam_retry gcloud iam service-accounts add-iam-policy-binding "$email" --project "$PROJECT_ID" \
        --member "$trust" --role "$trust_role" --condition=None >/dev/null || die "could not let $trust use $email"

    local body code attempt
    body=$(jq -nc --arg uri "$uri" --arg email "$email" --arg w "$webhook" '{webhookId:$w,payload:{uri:$uri,serviceAccountEmail:$email}}')
    RESP=$(mktemp); trap 'rm -f "$RESP"' EXIT
    # The control plane reads the repository before it saves, and Google's grants take a few minutes.
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
        # No -f: the reason for a refusal is in the body.
        code=$(printf '%s' "$body" | curl -sS --proto '=https' --tlsv1.2 -X POST -H 'Content-Type: application/json' \
            --data-binary @- -o "$RESP" -w '%{http_code}' "https://$host/public/v1/link-gar") || die "could not reach the control plane at $host"
        if [[ "$code" == 2* || $attempt -eq 12 ]] || ! grep -q "Google refused access" "$RESP"; then break; fi
        echo "Waiting for the grant to apply (attempt $attempt of 12)..."
        sleep 15
    done
    if [[ "$code" != 2* ]]; then
        echo "ERROR: the control plane rejected the link (HTTP $code):" >&2; cat "$RESP" >&2; echo >&2
        echo "The Google side is set up. Fix the issue above and run the same command again." >&2
        exit 1
    fi
    echo "Linked $uri without a key. Facets reads it as $email."
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "WARNING: clusters in these projects cannot pull until someone who may change access on the repository runs:" >&2
        for i in "${missing[@]}"; do print_grant "${PULL_PROJECTS[$i]}" "${numbers[$i]}"; done
    fi
    echo "For clusters in another Google project later, run gar-allow-project.sh '$uri' <project id>."
}
for _a in "$@"; do
    if [ "$_a" = --trust ]; then keyless "$@"; exit 0; fi
done
# --- end of keyless mode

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
