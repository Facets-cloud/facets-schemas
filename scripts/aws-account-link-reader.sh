#!/usr/bin/env bash
# Read-only AWS link, run by aws-account-link.sh (mode 2) or on its own:
#   aws-account-link-reader.sh <CP_URL> <ROLE_NAME> <WEBHOOK_ID> <ACCOUNT_ID> [--trusted-role <role ARN>]... [--yes]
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

if [ "$#" -lt 4 ]; then
    echo "Usage: $0 <CP_URL> <ROLE_NAME> <WEBHOOK_ID> <ACCOUNT_ID> [--trusted-role <role ARN>]... [--yes]"
    exit 1
fi

CP_URL=$1
ROLE_NAME=$2
WEBHOOK_ID=$3
ACCOUNT_ID=$4
shift 4
TRUSTED=()
while [ "$#" -gt 0 ]; do
    [ "$1" = "--trusted-role" ] && [ "$#" -ge 2 ] || die "unexpected argument: $1"
    TRUSTED+=("$2")
    shift 2
done
command -v jq >/dev/null || die "jq not found"
check_host "$CP_URL"
[[ "$ROLE_NAME" =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || die "invalid role name: $ROLE_NAME"
[ -n "$WEBHOOK_ID" ] || die "webhook id is required"
[[ "$ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "Facets AWS account id must be 12 digits: $ACCOUNT_ID"
for arn in ${TRUSTED[@]+"${TRUSTED[@]}"}; do
    # ponytail: + not {1,512}: macOS regex caps repeat counts at 255; length checked apart
    [[ "$arn" =~ ^arn:aws:iam::${ACCOUNT_ID}:role/[A-Za-z0-9+=,.@_/-]+$ ]] && [ "${#arn}" -le 600 ] || die "trusted role must be a role in AWS account $ACCOUNT_ID: $arn"
done

TARGET=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
if [ "${#TRUSTED[@]}" -gt 0 ]; then TRUSTED_BY="only the Facets role(s) ${TRUSTED[*]}, with an external ID"
else TRUSTED_BY="any principal in AWS account $ACCOUNT_ID (Facets), with an external ID"; fi
confirm "$CP_URL" \
    "create (or reuse, if you agree) IAM role $ROLE_NAME in AWS account ${TARGET:-(unknown: aws sts get-caller-identity failed)}" \
    "let it be assumed by $TRUSTED_BY" \
    "attach read-only policies: ReadOnlyAccess, AmazonSSMReadOnlyAccess, and SSM session start/stop (inline)" \
    "optionally (you are asked next) give it read-only access to EKS clusters you pick"

# Generate External ID
EXTERNAL_ID=$(uuidgen)
echo "Generated External ID: $EXTERNAL_ID"

# Create trust policy
TRUST_POLICY=$(jq -cn --arg acct "$ACCOUNT_ID" --arg ext "$EXTERNAL_ID" \
    --argjson roles "$(jq -cn '$ARGS.positional | unique' --args ${TRUSTED[@]+"${TRUSTED[@]}"})" \
    '{Version:"2012-10-17",Statement:[{Effect:"Allow",Principal:{AWS:("arn:aws:iam::"+$acct+":root")},Action:"sts:AssumeRole",
      Condition:({StringEquals:{"sts:ExternalId":$ext}} | if ($roles|length) > 0 then .StringEquals["aws:PrincipalArn"]=$roles else . end)}]}')

# Create IAM role
CREATE_ROLE_OUTPUT=$(aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST_POLICY" --description "Read-only role for Facets discovery" 2>&1)
CREATE_ROLE_EXIT_CODE=$?

if [ $CREATE_ROLE_EXIT_CODE -ne 0 ]; then
    if echo "$CREATE_ROLE_OUTPUT" | grep -q "EntityAlreadyExists"; then
        echo "Role '$ROLE_NAME' already exists."
        read -r -p "Do you want to use the existing role? (y/n): " USE_EXISTING

        if [[ "$USE_EXISTING" =~ ^[Yy]$ ]]; then
            # Get existing role ARN
            ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text)
            if [ $? -ne 0 ]; then
                echo "Failed to get existing role details."
                exit 1
            fi
            echo "Using existing role: $ROLE_ARN"

            # Update trust policy
            echo "Updating trust policy..."
            aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "$TRUST_POLICY"
            if [ $? -ne 0 ]; then
                echo "Failed to update trust policy."
                exit 1
            fi
        else
            echo "Exiting. Please choose a different role name or delete the existing role."
            exit 1
        fi
    else
        echo "Failed to create IAM role: $CREATE_ROLE_OUTPUT"
        exit 1
    fi
else
    ROLE_ARN=$(echo "$CREATE_ROLE_OUTPUT" | jq -r .Role.Arn)
    echo "Role created successfully: $ROLE_ARN"
fi

# Attach AWS managed ReadOnlyAccess policy
aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn "arn:aws:iam::aws:policy/ReadOnlyAccess"
if [ $? -ne 0 ]; then
    echo "Failed to attach ReadOnlyAccess policy to IAM role."
    exit 1
fi
echo "ReadOnlyAccess policy attached successfully."

# Attach SSM policy for jumpbox access
aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn "arn:aws:iam::aws:policy/AmazonSSMReadOnlyAccess"
if [ $? -ne 0 ]; then
    echo "Warning: Failed to attach SSMReadOnlyAccess policy."
fi

# Create inline policy for SSM StartSession
SSM_SESSION_POLICY='{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "ssm:StartSession",
                "ssm:TerminateSession",
                "ssm:ResumeSession",
                "ssm:DescribeSessions",
                "ssm:GetConnectionStatus"
            ],
            "Resource": "*"
        }
    ]
}'

aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name "SSMSessionAccess" --policy-document "$SSM_SESSION_POLICY" 2>/dev/null
if [ $? -eq 0 ]; then
    echo "SSM session access policy attached successfully."
else
    echo "Warning: Failed to attach SSM session policy."
fi

# Initialize jumpbox info array for private clusters
declare -a JUMPBOX_INFO

# Ask if user wants to add EKS cluster read access
echo ""
read -r -p "Do you want to add read access to EKS clusters? (y/n): " ADD_EKS_ACCESS

if [[ "$ADD_EKS_ACCESS" =~ ^[Yy]$ ]]; then
    # Prompt for AWS region
    read -r -p "Enter AWS region (e.g., us-east-1): " AWS_REGION

    if [ -z "$AWS_REGION" ]; then
        echo "No region provided. Skipping EKS configuration..."
    else
        echo "Fetching EKS clusters in region $AWS_REGION..."
        EKS_CLUSTERS_JSON=$(aws eks list-clusters --region "$AWS_REGION" --query "clusters" --output json 2>&1)
        EKS_LIST_EXIT_CODE=$?

        if [ $EKS_LIST_EXIT_CODE -ne 0 ]; then
            echo "Failed to fetch EKS clusters: $EKS_CLUSTERS_JSON"
            echo "Skipping EKS configuration..."
        elif [ "$(echo "$EKS_CLUSTERS_JSON" | jq 'length')" -eq 0 ]; then
            echo "No EKS clusters found in region $AWS_REGION."
        else
            # Display clusters
            echo ""
            echo "Available EKS clusters:"
            echo "$EKS_CLUSTERS_JSON" | jq -r '.[]' | while read -r cluster; do
                echo "  - $cluster"
            done
            echo ""
            echo "Enter cluster names separated by spaces (or 'all' for all clusters):"
            read -r -p "Clusters: " CLUSTER_INPUT

            SELECTED_CLUSTERS=()
            if [[ "$CLUSTER_INPUT" == "all" ]]; then
                readarray -t SELECTED_CLUSTERS < <(echo "$EKS_CLUSTERS_JSON" | jq -r '.[]')
            else
                read -ra SELECTED_CLUSTERS <<< "$CLUSTER_INPUT"
            fi

            if [ ${#SELECTED_CLUSTERS[@]} -eq 0 ]; then
                echo "No clusters selected. Skipping EKS configuration."
            else
                echo ""
                echo "Configuring read access for ${#SELECTED_CLUSTERS[@]} cluster(s)..."

                for CLUSTER_NAME in "${SELECTED_CLUSTERS[@]}"; do
                    # Verify cluster exists
                    CLUSTER_INFO=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --output json 2>&1)
                    if [ $? -ne 0 ]; then
                        echo "  Warning: Cluster '$CLUSTER_NAME' not found. Skipping..."
                        continue
                    fi

                    # Get authentication mode
                    AUTH_MODE=$(echo "$CLUSTER_INFO" | jq -r '.cluster.accessConfig.authenticationMode // "CONFIG_MAP"')
                    echo ""
                    echo "  Processing cluster '$CLUSTER_NAME' (auth mode: $AUTH_MODE)..."

                    # Handle CONFIG_MAP mode
                    if [ "$AUTH_MODE" == "CONFIG_MAP" ]; then
                        echo ""
                        echo "  Cluster '$CLUSTER_NAME' currently only supports ConfigMap-based authentication."
                        echo "  Enabling IAM access entries is safe - all existing aws-auth ConfigMap entries continue to work."
                        read -r -p "  Enable IAM access for this cluster? (y/n): " UPGRADE_CLUSTER

                        if [[ "$UPGRADE_CLUSTER" =~ ^[Yy]$ ]]; then
                            echo "  Enabling IAM access entries..."
                            UPDATE_OUTPUT=$(aws eks update-cluster-config \
                                --name "$CLUSTER_NAME" \
                                --region "$AWS_REGION" \
                                --access-config authenticationMode=API_AND_CONFIG_MAP 2>&1)

                            if [ $? -ne 0 ]; then
                                echo "  Failed to upgrade cluster: $UPDATE_OUTPUT"
                                echo "  Skipping cluster '$CLUSTER_NAME'..."
                                continue
                            fi

                            echo "  Waiting for IAM access to be enabled (this may take a few minutes)..."
                            aws eks wait cluster-active --name "$CLUSTER_NAME" --region "$AWS_REGION"

                            if [ $? -ne 0 ]; then
                                echo "  Timed out waiting for cluster. Skipping..."
                                continue
                            fi

                            # Poll until auth mode actually changes (eventual consistency)
                            echo "  Verifying authentication mode change..."
                            POLL_COUNT=0
                            MAX_POLLS=60  # 5 minutes max (60 * 5 seconds)
                            while [ $POLL_COUNT -lt $MAX_POLLS ]; do
                                CURRENT_MODE=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
                                    --query 'cluster.accessConfig.authenticationMode' --output text 2>/dev/null)
                                if [ "$CURRENT_MODE" == "API_AND_CONFIG_MAP" ]; then
                                    break
                                fi
                                sleep 5
                                POLL_COUNT=$((POLL_COUNT + 1))
                            done

                            if [ "$CURRENT_MODE" != "API_AND_CONFIG_MAP" ]; then
                                echo "  Timed out waiting for auth mode change. Skipping..."
                                continue
                            fi

                            echo "  IAM access entries enabled successfully."
                        else
                            echo "  Skipping cluster '$CLUSTER_NAME'..."
                            continue
                        fi
                    fi

                    # Create access entry
                    echo "  Creating access entry..."
                    ACCESS_ENTRY_OUTPUT=$(aws eks create-access-entry \
                        --cluster-name "$CLUSTER_NAME" \
                        --region "$AWS_REGION" \
                        --principal-arn "$ROLE_ARN" \
                        --type STANDARD 2>&1)

                    if [ $? -ne 0 ]; then
                        if echo "$ACCESS_ENTRY_OUTPUT" | grep -q "ResourceInUseException"; then
                            echo "  Access entry already exists for this role."
                        else
                            echo "  Failed to create access entry: $ACCESS_ENTRY_OUTPUT"
                            continue
                        fi
                    fi

                    # Associate read-only access policy
                    echo "  Associating read-only access policy..."
                    POLICY_OUTPUT=$(aws eks associate-access-policy \
                        --cluster-name "$CLUSTER_NAME" \
                        --region "$AWS_REGION" \
                        --principal-arn "$ROLE_ARN" \
                        --policy-arn "arn:aws:eks::aws:cluster-access-policy/AmazonEKSAdminViewPolicy" \
                        --access-scope type=cluster 2>&1)

                    if [ $? -ne 0 ]; then
                        if echo "$POLICY_OUTPUT" | grep -q "ResourceInUseException"; then
                            echo "  Access policy already associated."
                        else
                            echo "  Failed to associate access policy: $POLICY_OUTPUT"
                            continue
                        fi
                    fi

                    echo "  ✓ Successfully configured read access for cluster '$CLUSTER_NAME'"

                    # Check if cluster is private
                    PUBLIC_ACCESS=$(echo "$CLUSTER_INFO" | jq -r '.cluster.resourcesVpcConfig.endpointPublicAccess')
                    PRIVATE_ACCESS=$(echo "$CLUSTER_INFO" | jq -r '.cluster.resourcesVpcConfig.endpointPrivateAccess')
                    CLUSTER_VPC=$(echo "$CLUSTER_INFO" | jq -r '.cluster.resourcesVpcConfig.vpcId')

                    if [ "$PUBLIC_ACCESS" == "false" ] && [ "$PRIVATE_ACCESS" == "true" ]; then
                        echo ""
                        echo "  Note: Cluster '$CLUSTER_NAME' has a private endpoint only."
                        echo "  A jumpbox (EC2 instance with SSM) in the cluster VPC is required for kubectl access."
                        echo ""
                        read -r -p "  Do you want to select a jumpbox instance now? (y/n): " SELECT_JUMPBOX

                        if [[ "$SELECT_JUMPBOX" =~ ^[Yy]$ ]]; then
                            # Find instances in cluster VPC with SSM connected
                            echo "  Fetching instances in VPC $CLUSTER_VPC with SSM connected..."

                            # Get all running instances in the cluster VPC
                            VPC_INSTANCE_IDS=$(aws ec2 describe-instances \
                                --region "$AWS_REGION" \
                                --filters "Name=vpc-id,Values=$CLUSTER_VPC" "Name=instance-state-name,Values=running" \
                                --query "Reservations[].Instances[].InstanceId" \
                                --output text 2>/dev/null)

                            if [ -z "$VPC_INSTANCE_IDS" ]; then
                                echo "  No running instances found in VPC $CLUSTER_VPC"
                                echo "  You'll need to set up a jumpbox with SSM agent in this VPC."
                            else
                                # Filter to only SSM-connected instances
                                VPC_INSTANCES=()
                                for INSTANCE_ID in $VPC_INSTANCE_IDS; do
                                    SSM_STATUS=$(aws ssm get-connection-status \
                                        --target "$INSTANCE_ID" \
                                        --region "$AWS_REGION" \
                                        --query 'Status' \
                                        --output text 2>/dev/null)

                                    if [ "$SSM_STATUS" == "connected" ]; then
                                        INSTANCE_NAME=$(aws ec2 describe-instances \
                                            --instance-ids "$INSTANCE_ID" \
                                            --region "$AWS_REGION" \
                                            --query "Reservations[0].Instances[0].Tags[?Key=='Name'].Value" \
                                            --output text 2>/dev/null)
                                        VPC_INSTANCES+=("$INSTANCE_ID:${INSTANCE_NAME:-unnamed}")
                                    fi
                                done

                                if [ ${#VPC_INSTANCES[@]} -eq 0 ]; then
                                    echo "  No instances with SSM connected found in VPC $CLUSTER_VPC"
                                    echo "  You'll need to set up a jumpbox with SSM agent in this VPC."
                                else
                                    echo ""
                                    echo "  Available instances (SSM connected) in VPC $CLUSTER_VPC:"
                                    for i in "${!VPC_INSTANCES[@]}"; do
                                        IFS=':' read -r inst_id inst_name <<< "${VPC_INSTANCES[$i]}"
                                        echo "    $((i+1))) $inst_id ($inst_name)"
                                    done
                                    echo ""
                                    read -r -p "  Select instance number (or press Enter to skip): " INSTANCE_CHOICE

                                    if [ -n "$INSTANCE_CHOICE" ] && [ "$INSTANCE_CHOICE" -ge 1 ] && [ "$INSTANCE_CHOICE" -le ${#VPC_INSTANCES[@]} ]; then
                                        SELECTED_INSTANCE="${VPC_INSTANCES[$((INSTANCE_CHOICE-1))]}"
                                        IFS=':' read -r JUMPBOX_ID JUMPBOX_NAME <<< "$SELECTED_INSTANCE"

                                        # Store jumpbox info for this cluster
                                        JUMPBOX_INFO+=("$CLUSTER_NAME:$AWS_REGION:$JUMPBOX_ID:$JUMPBOX_NAME:$CLUSTER_VPC")
                                        echo "  ✓ Jumpbox selected: $JUMPBOX_ID ($JUMPBOX_NAME)"
                                    fi
                                fi
                            fi
                        fi
                    fi
                done

                echo ""
                echo "EKS cluster access configuration complete."
            fi
        fi
    fi
fi

# Sleep 10 seconds
echo ""
echo "Sleeping 10 seconds..."
sleep 10

# Post data using curl
echo "Sending data to Facets..."
# No --fail: the status and body are reported below. The body goes on stdin, not in argv.
CURL_RESPONSE=$(jq -cn --arg w "$WEBHOOK_ID" --arg e "$EXTERNAL_ID" --arg r "$ROLE_ARN" --arg n "$ROLE_NAME" \
        '{payload:{externalId:$e,iamRole:$r,name:$n},webhookId:$w}' |
    curl --silent --show-error --proto '=https' --tlsv1.2 -w "\n%{http_code}" -X POST "https://${CP_URL}/public/v1/link-aws" \
    -H "accept: */*" \
    -H "Content-Type: application/json; charset=utf-8" \
    --data-binary @-)

HTTP_CODE=$(echo "$CURL_RESPONSE" | tail -n1)
RESPONSE_BODY=$(echo "$CURL_RESPONSE" | sed '$d')

if [ "$HTTP_CODE" -ne 200 ]; then
    echo "Failed to send data to the specified URL. HTTP response code: $HTTP_CODE"
    echo "Response body: $RESPONSE_BODY"
    exit 1
fi

echo "Data successfully sent to Facets."
echo ""
echo "============================================"
echo "Summary"
echo "============================================"
echo "  Role ARN: $ROLE_ARN"
echo "  External ID: $EXTERNAL_ID"

# Print jumpbox info if any private clusters were configured
if [ ${#JUMPBOX_INFO[@]} -gt 0 ]; then
    echo ""
    echo "Private Cluster Jumpboxes:"
    echo "--------------------------------------------"
    for info in "${JUMPBOX_INFO[@]}"; do
        IFS=':' read -r cluster region jumpbox_id jumpbox_name vpc_id <<< "$info"
        echo "  Cluster: $cluster"
        echo "    Region: $region"
        echo "    VPC: $vpc_id"
        echo "    Jumpbox Instance: $jumpbox_id ($jumpbox_name)"
        echo "    Connect via: aws ssm start-session --target $jumpbox_id --region $region"
        echo ""
    done
fi
echo "============================================"
