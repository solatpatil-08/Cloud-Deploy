# AWS IAM, GitHub OIDC & ECR Least-Privilege Setup Guide

This guide documents how to configure **zero-static-credential authentication** for both the **EC2 runtime host** (`CloudDeploy-EC2-Role`) and the **GitHub Actions CI/CD pipeline** (`CloudDeploy-GitHub-Deploy-Role`) using **AWS IAM**, **OpenID Connect (OIDC)**, and **Amazon ECR Lifecycle Policies** within an **AWS Free Plan** budget.

> [!IMPORTANT]
> Before pasting any JSON template into the AWS Management Console, replace every placeholder token with your account's assigned values:
> - `<AWS_ACCOUNT_ID>`: Your 12-digit AWS account ID
> - `<AWS_REGION>`: Your assigned AWS deployment region (for EC2, ECR, and SSM Parameter Store)
> - `<AWS_LOGS_REGION>`: Your CloudWatch Logs region (can match `<AWS_REGION>` or differ independently)
> - `<ECR_REPOSITORY>`: Your ECR private repository name (e.g., `clouddeploy-task-api`)

---

## Architecture & Cost Posture (AWS Free Plan Safe)

- **Zero Static AWS Credentials:** Neither EC2 nor GitHub Actions uses IAM user access keys (`AKIA...`). EC2 uses an IAM Instance Profile with IMDSv2; GitHub Actions exchanges short-lived OIDC JWT tokens via `sts:AssumeRoleWithWebIdentity`.
- **Free Plan Guardrails:**
  - Single EC2 instance in a public subnet (no **NAT Gateway**, no **ALB/NLB**).
  - Self-hosted PostgreSQL, Nginx, Prometheus, and Grafana inside Docker (no **Amazon RDS**, no **Amazon Managed Grafana**).
  - ECR Lifecycle Policy ([`aws/ecr/lifecycle-policy.json`](file:///c:/CloudDeploy/aws/ecr/lifecycle-policy.json)) expires untagged layers after 3 days and caps repository history at 5 recent images to stay within Free Tier ECR storage allowances.

---

## 1. Creating the GitHub OIDC Identity Provider

1. Open the **AWS Management Console** → **IAM** → **Identity providers**.
2. Click **Add provider**.
3. Configure the provider:
   - **Provider type**: `OpenID Connect`
   - **Provider URL**: `https://token.actions.githubusercontent.com`
   - **Audience**: `sts.amazonaws.com`
4. Click **Add provider**.
5. Confirm the provider ARN appears as:
   `arn:aws:iam::<AWS_ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com`

---

## 2. Creating the EC2 Runtime Role (`CloudDeploy-EC2-Role`)

### Step 2.1: Create Role & Trust Policy
1. Navigate to **IAM** → **Roles** → **Create role**.
2. Select **Custom trust policy** (or **AWS service** → **EC2**).
3. Paste the contents of [`aws/iam/ec2-trust-policy.json`](file:///c:/CloudDeploy/aws/iam/ec2-trust-policy.json):
   - Allows only `ec2.amazonaws.com` to call `sts:AssumeRole`.
4. Click **Next**.

### Step 2.2: Attach AWS Managed SSM Policy
1. Search for and check **`AmazonSSMManagedInstanceCore`**.
   - Enables AWS Systems Manager Session Manager and Run Command (`amazon-ssm-agent`) without opening inbound SSH port 22.
2. Click **Next**, name the role **`CloudDeploy-EC2-Role`**, and click **Create role**.

### Step 2.3: Attach Least-Privilege Runtime Policy
1. Open **`CloudDeploy-EC2-Role`** → **Permissions** tab → **Add permissions** → **Create inline policy** (or create a standalone Customer Managed Policy named **`CloudDeploy-EC2-Runtime-Policy`**).
2. Switch to the **JSON** editor and paste [`aws/iam/ec2-runtime-policy.json`](file:///c:/CloudDeploy/aws/iam/ec2-runtime-policy.json) after substituting `<AWS_ACCOUNT_ID>`, `<AWS_REGION>`, `<AWS_LOGS_REGION>`, and `<ECR_REPOSITORY>`.
3. Name it **`CloudDeploy-EC2-Runtime-Policy`** and click **Create policy**.

**Runtime Permissions Granted:**
- **ECR Auth & Pull:** `ecr:GetAuthorizationToken` plus layer pull actions strictly on `repository/<ECR_REPOSITORY>`.
- **SSM Secrets Read:** `ssm:GetParameter` and `ssm:GetParameters` strictly on `/clouddeploy/prod/DB_PASSWORD`, `/clouddeploy/prod/JWT_SECRET`, and `/clouddeploy/prod/GRAFANA_ADMIN_PASSWORD`.
- **KMS Decrypt:** `kms:Decrypt` conditioned strictly via `kms:ViaService = ssm.<AWS_REGION>.amazonaws.com` and `kms:CallerAccount = <AWS_ACCOUNT_ID>`.
- **CloudWatch Logs Write:** `logs:CreateLogStream`, `logs:PutLogEvents`, `logs:DescribeLogStreams` strictly on `/clouddeploy/api`, `/clouddeploy/nginx`, and `/clouddeploy/postgres`.

---

## 3. Creating the GitHub Actions Role (`CloudDeploy-GitHub-Deploy-Role`)

### Step 3.1: Create Role & Configure OIDC Trust Policy
1. Navigate to **IAM** → **Roles** → **Create role**.
2. Select **Custom trust policy**.
3. Paste [`aws/iam/github-oidc-trust-policy.json`](file:///c:/CloudDeploy/aws/iam/github-oidc-trust-policy.json) and replace `<AWS_ACCOUNT_ID>`:
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Sid": "GitHubActionsOIDCProductionEnvironmentTrust",
         "Effect": "Allow",
         "Principal": {
           "Federated": "arn:aws:iam::<AWS_ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
         },
         "Action": "sts:AssumeRoleWithWebIdentity",
         "Condition": {
           "StringEquals": {
             "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
             "token.actions.githubusercontent.com:sub": "repo:solatpatil-08/Cloud-Deploy:environment:production"
           }
         }
       }
     ]
   }
   ```
4. **Trust Restriction Guarantee:** Because the `deploy` job in [`.github/workflows/ci-cd.yml`](file:///c:/CloudDeploy/.github/workflows/ci-cd.yml) targets `environment: production`, GitHub emits the environment-scoped OIDC subject `repo:solatpatil-08/Cloud-Deploy:environment:production`. Restrict the GitHub `production` environment's deployment branch policy to `main` only so pull requests, forks, and feature branches cannot access the environment or obtain AWS credentials.

### Step 3.2: Attach GitHub Deployment Policy
1. Skip managed policies (do **NOT** attach `AdministratorAccess` or `PowerUserAccess`), click **Next**.
2. Name the role **`CloudDeploy-GitHub-Deploy-Role`** and create it.
3. Open **`CloudDeploy-GitHub-Deploy-Role`** → **Add permissions** → **Create inline policy** (or attach Customer Managed Policy **`CloudDeploy-GitHub-Deploy-Policy`**).
4. Paste [`aws/iam/github-deploy-policy.json`](file:///c:/CloudDeploy/aws/iam/github-deploy-policy.json) with `<AWS_REGION>`, `<AWS_ACCOUNT_ID>`, and `<ECR_REPOSITORY>` replaced.

---

## 4. Documented Wildcard (`Resource: "*"`) Exceptions

AWS IAM requires `"Resource": "*"` for specific service-level APIs that do not operate on a targetable ARN. Every `"*"` in these policies is intentional and constrained where AWS allows:

| Policy File | Statement `Sid` | Action(s) | Why `"Resource": "*"` Is Unavoidable & Mitigations |
| :--- | :--- | :--- | :--- |
| `ec2-runtime-policy.json` | `ECRAuthToken` | `ecr:GetAuthorizationToken` | AWS ECR authorization tokens are registry-wide per account/region and reject repository ARNs. |
| `ec2-runtime-policy.json` | `KMSDecryptSSMSecureStrings` | `kms:Decrypt` | Avoids hardcoding the AWS-managed `alias/aws/ssm` KMS Key ID; mitigated with `kms:ViaService` (`ssm.<AWS_REGION>.amazonaws.com`) and `kms:CallerAccount` conditions so direct KMS decryption outside SSM is blocked. |
| `github-deploy-policy.json` | `ECRAuthToken` | `ecr:GetAuthorizationToken` | AWS ECR requires `*` for token retrieval before repository-scoped `PutImage` calls. |
| `github-deploy-policy.json` | `SSMSendCommandTaggedTargetEC2` | `ssm:SendCommand` | Uses `instance/*` constrained by `"ssm:resourceTag/Name": "CloudDeploy-Server"` (or replace `*` with your exact `<EC2_INSTANCE_ID>` once launched for single-instance pinning). |
| `github-deploy-policy.json` | `SSMCommandStatusRetrieval` | `ssm:GetCommandInvocation`, `ssm:ListCommandInvocations`, `ssm:ListCommands` | AWS Systems Manager does not support resource-level ARNs for command status polling APIs; `*` is required to retrieve command exit codes and stdout. |

---

## 5. Applying the ECR Lifecycle Policy

1. Open **Amazon ECR** → **Private repositories** → **`<ECR_REPOSITORY>`**.
2. Go to **Lifecycle Policy** → **Create rule** (or **Edit JSON**).
3. Apply the rules from [`aws/ecr/lifecycle-policy.json`](file:///c:/CloudDeploy/aws/ecr/lifecycle-policy.json):
   - **Rule 1 (`untagged`)**: Expires untagged layers/images older than `3` days.
   - **Rule 2 (`any`)**: Keeps only the **5** most recent images (`latest`, current release, and recent rollback candidates).

---

## 6. Configuring the EC2 Instance Profile

When launching or updating EC2 in the AWS Console:
1. Note: Roles created via the AWS Console under **EC2** automatically create an Instance Profile with the same name (`CloudDeploy-EC2-Role`). If created via Custom Trust Policy or CLI, create an Instance Profile (`CloudDeploy-EC2-InstanceProfile`) and attach `CloudDeploy-EC2-Role`.
2. Open **EC2** → **Instances** → select **`CloudDeploy-Server`**.
3. Click **Actions** → **Security** → **Modify IAM role**.
4. Select **`CloudDeploy-EC2-Role`** (or `CloudDeploy-EC2-InstanceProfile`) and click **Update IAM role**.
5. Ensure **IMDSv2** is enforced (**Actions** → **Instance settings** → **Modify instance metadata options** → **IMDSv2: Required**, Hop limit: `1`).

---

## 7. Verifying Permissions

### A. Simulate Policies Before Deployment (Read-Only AWS CLI)
Run from an administrative AWS CLI session (or IAM Policy Simulator in the AWS Console):

```bash
# 1. Verify EC2 Runtime Role can read SSM parameter and push logs
aws iam simulate-principal-policy \
    --policy-source-arn "arn:aws:iam::<AWS_ACCOUNT_ID>:role/CloudDeploy-EC2-Role" \
    --action-names ssm:GetParameters ecr:BatchGetImage logs:PutLogEvents \
    --resource-arns \
      "arn:aws:ssm:<AWS_REGION>:<AWS_ACCOUNT_ID>:parameter/clouddeploy/prod/DB_PASSWORD" \
      "arn:aws:ecr:<AWS_REGION>:<AWS_ACCOUNT_ID>:repository/<ECR_REPOSITORY>" \
      "arn:aws:logs:<AWS_LOGS_REGION>:<AWS_ACCOUNT_ID>:log-group:/clouddeploy/api:*"

# 2. Verify GitHub Deploy Role is DENIED destructive/unrelated actions
aws iam simulate-principal-policy \
    --policy-source-arn "arn:aws:iam::<AWS_ACCOUNT_ID>:role/CloudDeploy-GitHub-Deploy-Role" \
    --action-names s3:DeleteBucket iam:CreateUser ec2:TerminateInstances
```
*Expected:* `allowed` for the scoped CloudDeploy operations; `implicitDeny` for `s3:DeleteBucket`, `iam:CreateUser`, and `ec2:TerminateInstances`.

### B. Verify Inside EC2 via SSM Session Manager
Once `CloudDeploy-Server` is running:
```bash
# Confirm Instance Profile identity (never returns IAM User credentials)
aws sts get-caller-identity --region <AWS_REGION>

# Confirm SSM SecureString retrieval works without static keys
aws ssm get-parameter --region <AWS_REGION> --name /clouddeploy/prod/DB_PASSWORD --with-decryption --query "Parameter.Type"
```

---

## 8. Troubleshooting `AccessDenied` Errors

| Error / Symptom | Likely Cause | Resolution |
| :--- | :--- | :--- |
| **`Not authorized to perform sts:AssumeRoleWithWebIdentity`** in GitHub Actions | Workflow ran from a Pull Request, non-`main` branch, or mismatched OIDC `aud`/`sub`. | Ensure the workflow uses `id-token: write` inside `environment: production`, the `production` environment allows `main` only, `aws/iam/github-oidc-trust-policy.json` trusts `repo:solatpatil-08/Cloud-Deploy:environment:production`, and `token.actions.githubusercontent.com` OIDC provider exists in the same AWS account. |
| **`AccessDeniedException` on `ssm:GetParameters` with `--with-decryption`** | Missing `kms:Decrypt` statement or wrong `kms:ViaService` region (`ssm.<AWS_REGION>.amazonaws.com`). | Confirm `<AWS_REGION>` matches between `SSMParameterStoreReadProdSecrets` and `KMSDecryptSSMSecureStrings` in `ec2-runtime-policy.json` (and parameter is `SecureString` encrypted with `alias/aws/ssm`). |
| **`User ... is not authorized to perform: ssm:SendCommand on resource: ...:instance/...`** | EC2 instance lacks the `Name=CloudDeploy-Server` tag, or wrong `<AWS_REGION>`/`<AWS_ACCOUNT_ID>`. | Tag the EC2 instance with `Name = CloudDeploy-Server` or pin the exact instance ARN (`arn:aws:ec2:<AWS_REGION>:<AWS_ACCOUNT_ID>:instance/<EC2_INSTANCE_ID>`). |
| **EC2 missing from Systems Manager Fleet Manager / Run Command** | `AmazonSSMManagedInstanceCore` not attached to EC2 instance profile, or outbound HTTPS (443) blocked. | Attach `AmazonSSMManagedInstanceCore` to `CloudDeploy-EC2-Role`, verify outbound port 443 in `CloudDeploy-SG`, and run `systemctl status amazon-ssm-agent`. |
| **`awslogs` Docker driver fails with `AccessDeniedException`** | `<AWS_LOGS_REGION>` in `.env` differs from the region specified in `CloudWatchLogsWriteServiceStreams`, or log group `/clouddeploy/*` doesn't exist yet. | Align `AWS_LOGS_REGION` in `/opt/clouddeploy/.env` with the policy's log-group region and confirm `/clouddeploy/api`, `/clouddeploy/nginx`, and `/clouddeploy/postgres` exist in that region. |
| **`ecr:GetAuthorizationToken` or `PutImage` denied in CI/CD** | Policy still contains literal `<AWS_ACCOUNT_ID>` / `<ECR_REPOSITORY>` placeholders or wrong `<AWS_REGION>`. | Replace all `<...>` placeholders in the AWS IAM Console policy JSON and verify GitHub Actions `AWS_REGION` matches the ECR repository's region. |
