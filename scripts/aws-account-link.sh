#!/usr/bin/env bash

# Setup links (control plane /v2/setup/<id>) pass the policy to apply as a file:
#   aws-account-link.sh <CP_HOST> <NAME> <WEBHOOK_ID> <FACETS_ACCOUNT_ID> --policy policy.json [--trusted-role <role ARN>]... [--yes]
# The Settings > Accounts command uses the 4-argument flow below it:
#   aws-account-link.sh <CP_HOST> <NAME> <WEBHOOK_ID> <FACETS_ACCOUNT_ID> [--trusted-role <role ARN>]... [--yes]
# Each --trusted-role limits the trust to that Facets role (aws:PrincipalArn), so
# other roles in the Facets account can't assume this one even with the external ID.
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

# policy_summary <policy file>: every allowed action, grouped under the resource it applies to.
policy_summary() {
    jq -r '[.Statement | if type == "array" then .[] else . end | select(.Effect == "Allow")
        | {r: (if .NotResource then "everything except " + ([.NotResource] | flatten | join(", "))
               else ([.Resource // "(no resource)"] | flatten) as $r | if ($r | index("*")) then "all resources" else ($r | join(", ")) end end),
           a: (if .NotAction then ["everything except " + ([.NotAction] | flatten | join(", "))] else [.Action] | flatten end)}]
        | group_by(.r) | map((map(.a[]) | unique) as $a | "\($a | length) on \(.[0].r): \($a | join(", "))") | join("; ")' "$1"
}
# trust_policy <facets account> <external id> <trusted role ARN>...
trust_policy() {
    local acct=$1 ext=$2; shift 2
    jq -cn --arg acct "$acct" --arg ext "$ext" --argjson roles "$(jq -cn '$ARGS.positional | unique' --args "$@")" \
        '{Version:"2012-10-17",Statement:[{Effect:"Allow",Principal:{AWS:("arn:aws:iam::"+$acct+":root")},Action:"sts:AssumeRole",
          Condition:({StringEquals:{"sts:ExternalId":$ext}} | if ($roles|length) > 0 then .StringEquals["aws:PrincipalArn"]=$roles else . end)}]}'
}
# validate <host> <role name> <facets account> <trusted role ARN>...
validate() {
    check_host "$1"
    [[ "$2" =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || die "invalid role name: $2"
    [[ "$3" =~ ^[0-9]{12}$ ]] || die "Facets AWS account id must be 12 digits: $3"
    local acct=$3 arn; shift 3
    for arn in "$@"; do
        # ponytail: + not {1,512}: macOS regex caps repeat counts at 255; length checked apart
        [[ "$arn" =~ ^arn:aws:iam::${acct}:role/[A-Za-z0-9+=,.@_/-]+$ ]] && [ "${#arn}" -le 600 ] || die "trusted role must be a role in AWS account $acct: $arn"
    done
}
# trusted_by <facets account> <trusted role ARN>...
trusted_by() {
    local acct=$1; shift
    if [ "$#" -gt 0 ]; then echo "only the Facets role(s) $*, with an external ID"
    else echo "any principal in AWS account $acct (Facets), with an external ID"; fi
}
target_account() {
    local a; a=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || a=""
    echo "${a:-(unknown: aws sts get-caller-identity failed)}"
}

# parse_trusted <args>...: the rest of the command line is --trusted-role <ARN> pairs.
TRUSTED=()
parse_trusted() {
    while [ "$#" -gt 0 ]; do
        [ "$1" = "--trusted-role" ] && [ "$#" -ge 2 ] || die "unexpected argument: $1"
        TRUSTED+=("$2")
        shift 2
    done
}

if [ "$#" -ge 6 ] && [ "$5" = "--policy" ]; then
    CP_HOST=$1 ROLE_NAME=$2 WEBHOOK_ID=$3 ACCOUNT_ID=$4 POLICY_FILE=$6
    shift 6
    parse_trusted "$@"
    command -v aws >/dev/null || die "aws CLI not found"
    command -v jq >/dev/null || die "jq not found"
    validate "$CP_HOST" "$ROLE_NAME" "$ACCOUNT_ID" ${TRUSTED[@]+"${TRUSTED[@]}"}
    [ -n "$WEBHOOK_ID" ] || die "webhook id is required"
    [ -r "$POLICY_FILE" ] || die "policy file not readable: $POLICY_FILE"
    jq -e '.Statement | length > 0' "$POLICY_FILE" >/dev/null || die "policy file is not an IAM policy: $POLICY_FILE"

    confirm "$CP_HOST" \
        "create or update IAM role $ROLE_NAME in AWS account $(target_account)" \
        "let it be assumed by $(trusted_by "$ACCOUNT_ID" ${TRUSTED[@]+"${TRUSTED[@]}"})" \
        "attach inline policy ${ROLE_NAME}-Policy from $POLICY_FILE: $(policy_summary "$POLICY_FILE")"

    EXTERNAL_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
    TRUST_POLICY=$(trust_policy "$ACCOUNT_ID" "$EXTERNAL_ID" ${TRUSTED[@]+"${TRUSTED[@]}"})

    # A re-run of the same link (for example after a failed callback) updates the
    # role it created; a role this link did not create is never touched.
    if EXISTING=$(aws iam get-role --role-name "$ROLE_NAME" --output json 2>/dev/null); then
        OWNER=$(aws iam list-role-tags --role-name "$ROLE_NAME" --output json | jq -r '.Tags[]? | select(.Key=="facets-setup-link") | .Value')
        [ "$OWNER" = "$WEBHOOK_ID" ] || die "IAM role $ROLE_NAME already exists and was not created by this setup link; ask for a link with another account name"
        aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "$TRUST_POLICY"
        ROLE_ARN=$(echo "$EXISTING" | jq -r .Role.Arn)
        echo "Updated role: $ROLE_ARN"
    else
        ROLE_ARN=$(aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST_POLICY" \
            --description "Facets control plane access, created from a setup link" \
            --tags "Key=facets-setup-link,Value=$WEBHOOK_ID" --output json | jq -r .Role.Arn)
        echo "Created role: $ROLE_ARN"
    fi
    aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name "${ROLE_NAME}-Policy" --policy-document "file://$POLICY_FILE"
    echo "Attached policy ${ROLE_NAME}-Policy."

    echo "Waiting 10 seconds for IAM to propagate..."
    sleep 10
    RESP=$(mktemp)
    trap 'rm -f "$RESP"' EXIT
    # No -f: curl drops the response body on an HTTP error with -f, and that body
    # carries the control plane's reason. The status is checked below instead.
    CODE=$(jq -cn --arg w "$WEBHOOK_ID" --arg e "$EXTERNAL_ID" --arg r "$ROLE_ARN" --arg n "$ROLE_NAME" \
            '{webhookId:$w,payload:{externalId:$e,iamRole:$r,name:$n}}' |
        curl -sS --proto "=${CP_SCHEME:-https}" --tlsv1.2 --retry 3 -X POST -H 'Content-Type: application/json' --data-binary @- -o "$RESP" \
        -w '%{http_code}' "${CP_SCHEME:-https}://${CP_HOST}/public/v1/link-aws") || die "could not reach the control plane at $CP_HOST"
    if [[ "$CODE" != 2* ]]; then
        echo "ERROR: control plane rejected the link (HTTP $CODE):" >&2; cat "$RESP" >&2; echo >&2
        echo "The role is in place; fix the issue above and run the same command again." >&2
        exit 1
    fi
    if [ "${#TRUSTED[@]}" -gt 0 ]; then
        echo "Linked '$ROLE_NAME': role $ROLE_ARN trusted only by ${TRUSTED[*]} with an external ID."
    else
        echo "Linked '$ROLE_NAME': role $ROLE_ARN trusted by AWS account $ACCOUNT_ID with an external ID."
    fi
    exit 0
fi

if [ "$#" -lt 4 ]; then
    echo "Usage: $0 <CP_URL> <ROLE_NAME> <WEBHOOK_ID> <ACCOUNT_ID> [--policy <policy.json>] [--trusted-role <role ARN>]... [--yes]"
    exit 1
fi

CP_URL=$1
ROLE_NAME=$2
WEBHOOK_ID=$3
ACCOUNT_ID=$4
shift 4
parse_trusted "$@"
validate "$CP_URL" "$ROLE_NAME" "$ACCOUNT_ID" ${TRUSTED[@]+"${TRUSTED[@]}"}
[ -n "$WEBHOOK_ID" ] || die "webhook id is required"

# Prompt for access mode
echo "Select access mode:"
echo "  1) Write access (default) - Use this to provision environments in AWS using Facets"
echo "  2) Read-only access - Use this to discover Facets blueprint from existing setup"
echo "  3) Container registry access - Use this to link an ECR registry (list repositories and images only)"
echo "  4) Container registry access with push - Same as 3, plus push to facets/* repositories"
ACCESS_MODE=""
read -r -p "Enter choice [1]: " ACCESS_MODE || true

# Default to write mode if empty
ACCESS_MODE=${ACCESS_MODE:-1}

# Read-only mode runs the reader script, which asks for its own confirmation.
if [ "$ACCESS_MODE" = "2" ]; then
    echo ""
    echo "Read-only mode selected. Downloading reader script..."
    # ponytail: still fetched at run time (verified TLS, --fail); pin by commit SHA or inline it once scripts are versioned.
    READER_SCRIPT_URL="https://facets-cloud.github.io/facets-schemas/scripts/aws-account-link-reader.sh"
    TEMP_DIR=$(mktemp -d)
    trap 'rm -rf "$TEMP_DIR"' EXIT
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 "$READER_SCRIPT_URL" -o "$TEMP_DIR/reader.sh" \
        || die "failed to download reader script from $READER_SCRIPT_URL"

    echo "Executing reader script..."
    echo ""
    READER_ARGS=("$CP_URL" "$ROLE_NAME" "$WEBHOOK_ID" "$ACCOUNT_ID")
    for arn in ${TRUSTED[@]+"${TRUSTED[@]}"}; do READER_ARGS+=(--trusted-role "$arn"); done
    # Not exec: the EXIT trap removes the downloaded reader afterwards.
    FACETS_ASSUME_YES=$ASSUME_YES bash "$TEMP_DIR/reader.sh" "${READER_ARGS[@]}"
    exit 0
fi

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
POLICY_FILE="$TEMP_DIR/policy.json"
SCOPE=""

if [ "$ACCESS_MODE" = "3" ]; then
    echo ""
    echo "Container registry access mode selected. Continuing with ECR read/list permissions only..."
    echo ""
    SCOPE=CONTAINER_REGISTRY
    POLICY_DESC="ECR read-only: list repositories and images, no pull or push"
    # Embedded like the write policy, so it can't change between download and run.
    # scripts/aws-ecr-policy.json is the same policy, kept for older copies of this script.
    cat > "$POLICY_FILE" <<'POLICY'
{
    "Version": "2012-10-17",
    "Statement": [
      {
        "Action": [
          "ecr:DescribeRepositories",
          "ecr:DescribeImages",
          "ecr:ListImages"
        ],
        "Effect": "Allow",
        "Resource": "*"
      }
    ]
}
POLICY
elif [ "$ACCESS_MODE" = "4" ]; then
    echo ""
    echo "Container registry access with push selected. Continuing with ECR list permissions and push to facets/* only..."
    echo ""
    SCOPE=CONTAINER_REGISTRY_PUSH
    POLICY_DESC="ECR list repositories and images; create facets/* repositories, push to them and set their tag and lifecycle rules (lifecycle rules can expire images); no image pull"
    cat > "$POLICY_FILE" <<'POLICY'
{
    "Version": "2012-10-17",
    "Statement": [
      {
        "Action": [
          "ecr:DescribeRepositories",
          "ecr:DescribeImages",
          "ecr:ListImages",
          "ecr:GetAuthorizationToken"
        ],
        "Effect": "Allow",
        "Resource": "*"
      },
      {
        "Action": [
          "ecr:CreateRepository",
          "ecr:PutImageTagMutability",
          "ecr:GetLifecyclePolicy",
          "ecr:PutLifecyclePolicy",
          "ecr:BatchCheckLayerAvailability",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage",
          "ecr:BatchGetImage"
        ],
        "Effect": "Allow",
        "Resource": "arn:aws:ecr:*:*:repository/facets/*"
      }
    ]
}
POLICY
else
    if [ "$ACCESS_MODE" != "1" ]; then
        echo "Invalid choice. Defaulting to write access mode."
    fi
    echo ""
    echo "Write access mode selected. Continuing with full permissions..."
    echo ""
    POLICY_DESC="admin-level, includes iam:*"
    # The write policy ships inside this script, so it can't change between download and run.
    cat > "$POLICY_FILE" <<'POLICY'
{
    "Version": "2012-10-17",
    "Statement": [
      {
        "Action": [
          "ssm:*",
          "iam:*",
          "lambda:*",
          "apigateway:*",
          "s3:*",
          "sqs:*",
          "cloudwatch:*",
          "ec2:*",
          "acm:*",
          "route53:*",
          "eks:*",
          "dynamodb:*",
          "autoscaling:*",
          "logs:*",
          "codebuild:*",
          "elasticfilesystem:*",
          "ecr:*",
          "events:*",
          "elasticloadbalancing:*",
          "cloudfront:*",
          "rds:*",
          "application-autoscaling:DeleteScalingPolicy",
          "application-autoscaling:DeregisterScalableTarget",
          "application-autoscaling:DescribeScalableTargets",
          "application-autoscaling:DescribeScalingActivities",
          "application-autoscaling:DescribeScalingPolicies",
          "application-autoscaling:PutScalingPolicy",
          "application-autoscaling:RegisterScalableTarget",
          "sns:*",
          "kms:*",
          "outposts:GetOutpostInstanceTypes",
          "elasticache:*",
          "memorydb:*",
          "ce:*",
          "dax:*",
          "dlm:*",
          "kafka:*",
          "kafka-cluster:*",
          "kafkaconnect:*",
          "es:*",
          "secretsmanager:*",
          "ecs:*"
        ],
        "Effect": "Allow",
        "Resource": "*"
      }
    ]
  }
POLICY
fi

confirm "$CP_URL" \
    "create IAM role $ROLE_NAME in AWS account $(target_account)" \
    "let it be assumed by $(trusted_by "$ACCOUNT_ID" ${TRUSTED[@]+"${TRUSTED[@]}"})" \
    "attach inline policy ${ROLE_NAME}-Policy ($POLICY_DESC): $(policy_summary "$POLICY_FILE")"

EXTERNAL_ID=$(uuidgen)
echo "Generated External ID: $EXTERNAL_ID"

TRUST_POLICY=$(trust_policy "$ACCOUNT_ID" "$EXTERNAL_ID" ${TRUSTED[@]+"${TRUSTED[@]}"})

CREATE_ROLE_OUTPUT=$(aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST_POLICY" --description "Role created from external policy JSON") \
    || die "Failed to create IAM role $ROLE_NAME. If it already exists, link again from Facets with a new account name; an existing role is not changed. Otherwise check your IAM permissions."

ROLE_ARN=$(echo "$CREATE_ROLE_OUTPUT" | jq -r .Role.Arn)
echo "Role created successfully: $ROLE_ARN"

aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name "${ROLE_NAME}-Policy" --policy-document "file://$POLICY_FILE" \
    || die "Failed to attach policy to IAM role. Ensure you have the necessary permissions."

echo "Policy attached successfully to '$ROLE_NAME'."

echo "externalId: $EXTERNAL_ID"
echo "iamRole: $ROLE_ARN"
echo "name: $ROLE_NAME"

echo "Sleeping 10 seconds"
sleep 10

# Post data using curl (body on stdin, not in argv)
jq -cn --arg w "$WEBHOOK_ID" --arg e "$EXTERNAL_ID" --arg r "$ROLE_ARN" --arg n "$ROLE_NAME" --arg s "$SCOPE" \
        '{payload:({externalId:$e,iamRole:$r,name:$n} + (if $s == "" then {} else {accessScope:$s} end)),webhookId:$w}' |
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 -X POST "https://${CP_URL}/public/v1/link-aws" \
        -H "accept: */*" -H "Content-Type: application/json; charset=utf-8" --data-binary @- \
    || die "Could not send the role to ${CP_URL}. The role is in place; contact Facets support with the role ARN above."
echo

echo "Data posted successfully to ${CP_URL}."
