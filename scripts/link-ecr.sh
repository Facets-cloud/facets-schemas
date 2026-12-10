#!/usr/bin/env bash
# Usage: link-ecr.sh <accountName> <callbackHost> <webhookId> [--yes]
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
	echo "Usage: $0 <accountName> <callbackHost> <webhookId> [--yes]"
	exit 1
fi

ACCOUNT_NAME=$1
CALLBACKHOST=$2
WEBHOOKID=$3
check_host "$CALLBACKHOST"
[[ "$ACCOUNT_NAME" =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || die "invalid account name (used as the IAM user name): $ACCOUNT_NAME"
[ -n "$WEBHOOKID" ] || die "webhook id is required"
command -v jq >/dev/null || die "jq not found"

REGION=""
read -r -p "Please enter the AWS region: " REGION || true

REGION_VALID=false
AVAILABLE_REGIONS=$(aws ec2 describe-regions --query "Regions[].RegionName" --output text)
for AVAILABLE_REGION in $AVAILABLE_REGIONS; do
	if [ "$AVAILABLE_REGION" == "$REGION" ]; then
		REGION_VALID=true
		break
	fi
done

if ! $REGION_VALID; then
	echo "Invalid region: $REGION"
	exit 1
fi

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text)

confirm "$CALLBACKHOST" \
	"create IAM user $ACCOUNT_NAME in AWS account $AWS_ACCOUNT_ID and attach AmazonEC2ContainerRegistryFullAccess (all ECR repositories)" \
	"create an access key for that user and send it to Facets (the secret is not shown here)" \
	"use ECR in region $REGION"

aws iam create-user --user-name "$ACCOUNT_NAME" >/dev/null
ACCESS_KEY_JSON=$(aws iam create-access-key --user-name "$ACCOUNT_NAME")

ACCESS_KEY_ID=$(echo "$ACCESS_KEY_JSON" | jq -r '.AccessKey.AccessKeyId')
SECRET_ACCESS_KEY=$(echo "$ACCESS_KEY_JSON" | jq -r '.AccessKey.SecretAccessKey')

# Never print the secret key: it ends up in screen shares and logs.
echo "Access Key ID: $ACCESS_KEY_ID"

aws iam attach-user-policy --user-name "$ACCOUNT_NAME" --policy-arn "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess"

ECR_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

echo "ECR URI: $ECR_URI"

# The secret reaches jq through its environment and curl on stdin, never through argv (visible in ps).
FACETS_AWS_SECRET=$SECRET_ACCESS_KEY jq -cn --arg acct "$AWS_ACCOUNT_ID" --arg key "$ACCESS_KEY_ID" --arg region "$REGION" \
		--arg name "$ACCOUNT_NAME" --arg uri "$ECR_URI" --arg w "$WEBHOOKID" \
		'{payload:{artifactoryType:"ECR",awsAccountId:$acct,awsKey:$key,awsRegion:$region,awsSecret:$ENV.FACETS_AWS_SECRET,name:$name,uri:$uri},webhookId:$w}' |
	curl --fail --silent --show-error --proto '=https' --tlsv1.2 -X POST "https://${CALLBACKHOST}/public/v1/link-ecr" \
		-H "Content-Type: application/json" \
		--data-binary @- \
	|| die "could not send the ECR details to $CALLBACKHOST. The IAM user $ACCOUNT_NAME exists; delete its access key before re-running."
echo

echo "CURL request to the callback URI has been made with the ECR details."
