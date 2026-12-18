# Migrating ECR registry roles to read/list only

Registry roles created with "Container registry access" (`aws-account-link.sh`, choice 3)
between facets-schemas #104 (merged 2026-12-15) and the read-only policy got an inline
policy that allows push and pull and lets the role rewrite its own trust (`SelfTrust`).
Running the link script again does not fix them: it fails because the role already exists.
Use the commands below instead.

## 1. Find the roles (control plane)

Every such account has `accessScope: CONTAINER_REGISTRY`. The IAM role name is the account
name. Read-only query against the control plane's Mongo:

```js
db.account.find(
  { provider: "AWS", accessScope: "CONTAINER_REGISTRY" },
  { name: 1, createdAt: 1 }
)
```

The role ARN and external ID are stored in Secrets Manager, not in Mongo. The ARN is shown
on the account in Settings > Accounts.

## 2. Update each role (customer, in the registry AWS account)

Run these with IAM rights in the account that owns the registry. `ROLE` is the account name
from step 1.

```bash
ROLE=<account name>

# The current policy must be the old registry policy: this prints SelfTrust.
# Stop if it does not.
aws iam get-role-policy --role-name "$ROLE" --policy-name "$ROLE-Policy" \
  --query 'PolicyDocument.Statement[].Sid' --output text

# Replace it with the read/list-only policy (the same policy aws-account-link.sh embeds).
aws iam put-role-policy --role-name "$ROLE" --policy-name "$ROLE-Policy" --policy-document '{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Action": ["ecr:DescribeRepositories", "ecr:DescribeImages", "ecr:ListImages"],
      "Effect": "Allow",
      "Resource": "*"
    }
  ]
}'
```

Once Facets gives you the control plane role ARN, also limit the trust to that role. This
keeps the Facets account principal and the external ID, and adds an `aws:PrincipalArn`
condition. If the trust policy is not the one the link script created, jq fails and the
trust is not changed.

```bash
FACETS_ROLE_ARN=<control plane role ARN from Facets>
aws iam get-role --role-name "$ROLE" --query Role.AssumeRolePolicyDocument --output json |
  jq -e --arg r "$FACETS_ROLE_ARN" '
    if (.Statement | length) == 1 and .Statement[0].Condition.StringEquals["sts:ExternalId"]
    then .Statement[0].Condition.StringEquals["aws:PrincipalArn"] = [$r]
    else error("unexpected trust policy; not changed") end' > trust.json &&
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document file://trust.json
rm -f trust.json
```

## 3. Check

```bash
aws iam get-role-policy --role-name "$ROLE" --policy-name "$ROLE-Policy" --query PolicyDocument.Statement
aws iam get-role --role-name "$ROLE" --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition'
```

The first command must list only `ecr:DescribeRepositories`, `ecr:DescribeImages` and
`ecr:ListImages`. The second must still show `sts:ExternalId`, and `aws:PrincipalArn` if
you limited the trust.
