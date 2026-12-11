# AWS Systems Manager (SSM) Host Bootstrapping & Administration Guide

This guide details how to remotely bootstrap, sync release assets, configure secrets, deploy, monitor, and roll back the **CloudDeploy** platform on **Amazon EC2 (Amazon Linux 2023)** without opening inbound SSH port 22.

---

## 1. Prerequisites & Required Variables

1. **EC2 Instance Profile**: Attach `CloudDeploy-EC2-Role` (with `AmazonSSMManagedInstanceCore` plus least-privilege ECR pull, CloudWatch Logs write, and SSM `/clouddeploy/prod/*` read permissions) to `CloudDeploy-Server`.
2. **SSM Agent**: Pre-installed and active on Amazon Linux 2023.
3. **Outbound Network**: Public subnet with Internet Gateway or private subnet with NAT Gateway / VPC endpoints for SSM, ECR, and CloudWatch Logs.
4. **Assigned AWS Environment Variables** *(no hardcoded region or account defaults)*:
   - `AWS_REGION`: The AWS region assigned to your account (auto-discovered on EC2 via IMDSv2 when omitted).
   - `AWS_LOGS_REGION`: Target region for CloudWatch Logs (defaults to `AWS_REGION`, or override independently).
   - `AWS_ACCOUNT_ID`: Your 12-digit AWS account ID (resolved dynamically via STS instance profile).
   - `ECR_REPOSITORY`: Private ECR repository name (e.g., `clouddeploy-task-api`).
   - `ECR_REGISTRY`: `${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com`.

---

## 2. Bootstrapping the Server via AWS Systems Manager

### Step A: Export Target Region & Lookup Instance ID

From your workstation or AWS CloudShell:

```bash
export AWS_REGION="<your-assigned-aws-region>"

INSTANCE_ID=$(aws ec2 describe-instances \
    --region "$AWS_REGION" \
    --filters "Name=tag:Name,Values=CloudDeploy-Server" "Name=instance-state-name,Values=running" \
    --query "Reservations[0].Instances[0].InstanceId" \
    --output text)

echo "Target EC2 Instance: ${INSTANCE_ID} in ${AWS_REGION}"
```

### Step B: Run Host Bootstrap via SSM Run Command

Replace `<RELEASE_TAG_OR_COMMIT_SHA>` with a pinned Git tag (e.g., `v1.0.0`) or full commit SHA rather than tracking a mutable branch:

```bash
RELEASE_REF="<RELEASE_TAG_OR_COMMIT_SHA>"

COMMAND_ID=$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --comment "Bootstrap CloudDeploy EC2 host (${RELEASE_REF})" \
    --parameters "commands=[
        \"mkdir -p /opt/clouddeploy/scripts /opt/clouddeploy/logs\",
        \"curl -fsSL https://raw.githubusercontent.com/solatpatil-08/Cloud-Deploy/${RELEASE_REF}/scripts/bootstrap-ec2.sh -o /opt/clouddeploy/scripts/bootstrap-ec2.sh\",
        \"chmod 750 /opt/clouddeploy/scripts/bootstrap-ec2.sh\",
        \"AWS_REGION=${AWS_REGION} bash /opt/clouddeploy/scripts/bootstrap-ec2.sh\"
    ]" \
    --query "Command.CommandId" \
    --output text)

aws ssm wait command-executed \
    --region "$AWS_REGION" \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID"

aws ssm get-command-invocation \
    --region "$AWS_REGION" \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" \
    --query "[Status, StandardOutputContent]" \
    --output text
```

### Step C: Sync Pinned Release Assets & Fetch Secrets from SSM

Once bootstrapped, sync all required deployment assets from a pinned commit/tag and generate `/opt/clouddeploy/.env` directly from SSM Parameter Store (`SecureString`):

```bash
aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --comment "Sync pinned release assets and SSM secrets" \
    --parameters "commands=[
        \"curl -fsSL https://raw.githubusercontent.com/solatpatil-08/Cloud-Deploy/${RELEASE_REF}/scripts/sync-release-assets.sh -o /opt/clouddeploy/scripts/sync-release-assets.sh\",
        \"chmod 750 /opt/clouddeploy/scripts/sync-release-assets.sh\",
        \"bash /opt/clouddeploy/scripts/sync-release-assets.sh ${RELEASE_REF}\",
        \"AWS_REGION=${AWS_REGION} AWS_LOGS_REGION=${AWS_LOGS_REGION:-$AWS_REGION} bash /opt/clouddeploy/scripts/fetch-ssm-secrets.sh\"
    ]"
```

> **Security Notes:**
> - `fetch-ssm-secrets.sh` authenticates using the EC2 IAM instance profile (static AWS credentials are rejected).
> - Secrets are written atomically with `umask 077`, `mktemp`, `chmod 600`, and `mv -f`. No secret values are printed to stdout or logs.
> - `sync-release-assets.sh` rejects mutable refs (`main`, `master`, `HEAD`) and never copies `.env*` or private key files.

---

## 3. Remote Shell Access (Session Manager)

Open an interactive terminal without an SSH key or inbound port 22:

```bash
aws ssm start-session \
    --region "$AWS_REGION" \
    --target "$INSTANCE_ID"
```

Switch to the deployment user and workspace:

```bash
sudo su - ec2-user
cd /opt/clouddeploy
./scripts/health-check.sh
```

---

## 4. Deployment, Health Verification & Rollback Behavior

### Deployment Behavior (`scripts/deploy.sh`)
1. Reads `AWS_REGION`, `AWS_LOGS_REGION`, `ECR_REPOSITORY`, `ECR_REGISTRY`, `COMPOSE_PROFILES`, and `LOW_MEMORY_MODE` from `/opt/clouddeploy/.env`.
2. Authenticates Docker to ECR using the EC2 IAM instance profile (`aws ecr get-login-password`).
3. Pulls the target image `${ECR_REGISTRY}/${ECR_REPOSITORY}:${IMAGE_TAG}`.
4. Records the previously running tag in `.previous_version` and updates `.env` atomically.
5. Recreates the single `clouddeploy-prod-app` container via `docker compose up -d --no-deps app`.
   - **Availability Notice:** Because this topology runs a **single application container**, deployment is **not guaranteed zero-downtime**. Recreating `clouddeploy-prod-app` introduces a brief restart window (typically 15–45 seconds) until the JVM boots and passes `/actuator/health`.
   - PostgreSQL persistent volumes (`clouddeploy_prod_postgres_data`) are **never** deleted (`docker compose down -v` is never used).
6. Polls `scripts/health-check.sh --quiet` up to 75 seconds to verify Docker, PostgreSQL, Spring Boot, Nginx, optional monitoring containers (`monitoring` profile), `/health` HTTP 200 `UP`, and `/actuator` HTTP 403 block.

### Rollback Behavior (`scripts/rollback.sh`)
- Triggered automatically by `deploy.sh` when health verification times out, or manually via SSM:
  ```bash
  aws ssm send-command \
      --region "$AWS_REGION" \
      --instance-ids "$INSTANCE_ID" \
      --document-name "AWS-RunShellScript" \
      --comment "Deploy or Rollback CloudDeploy" \
      --parameters 'commands=["cd /opt/clouddeploy","bash scripts/deploy.sh <IMAGE_TAG>"]'
  ```
- Reads `.previous_version`, pulls the prior image tag from ECR (or falls back to the local Docker image cache if still present), atomically updates `.env`, and recreates `clouddeploy-prod-app` without modifying `postgres_data`.
- **Schema Compatibility Caveat:** Because Flyway forward database migrations are not automatically reversed on rollback, automated image rollback assumes database schema changes remain backward-compatible with `.previous_version`.

---

## 5. Free-Tier / 2 GiB EC2 Optimization Modes

`compose.prod.yaml` is tuned for a 2 GiB EC2 host, and monitoring services (`prometheus`, `grafana`, `node-exporter`) are grouped under the optional `monitoring` Docker Compose profile:

| Mode | `.env` Settings | Memory Footprint | Command Equivalent |
| :--- | :--- | :--- | :--- |
| **2 GiB Standard + Monitoring** | `COMPOSE_PROFILES=monitoring`<br>`LOW_MEMORY_MODE=false` | ~1.5 GiB container cap | `COMPOSE_PROFILES=monitoring docker compose -f compose.prod.yaml up -d` |
| **Low-Memory + Monitoring** | `COMPOSE_PROFILES=monitoring`<br>`LOW_MEMORY_MODE=true` | ~1.1 GiB container cap | `COMPOSE_PROFILES=monitoring docker compose -f compose.prod.yaml -f compose.prod.low-mem.yaml up -d` |
| **Low-Memory Core Only** | `COMPOSE_PROFILES=`<br>`LOW_MEMORY_MODE=true` | ~750 MiB container cap | `docker compose -f compose.prod.yaml -f compose.prod.low-mem.yaml up -d` |
| **Optional Container Exporter** | `COMPOSE_PROFILES=monitoring,container-monitoring`<br>`LOW_MEMORY_MODE=false` | +128 MiB cAdvisor cap (~1.66 GiB total) | `COMPOSE_PROFILES=monitoring,container-monitoring docker compose -f compose.prod.yaml up -d` |

> **HTTPS / TLS Certificate Notice:** Port `443` is disabled by default in `compose.prod.yaml`. To activate HTTPS in production, provision valid CA-signed certificates (e.g., Let's Encrypt) in `/opt/clouddeploy/docker/nginx/ssl/` (never use self-signed certs in production), uncomment the `443 ssl` server block in `docker/nginx/conf.d/app.conf`, and uncomment `- "${HTTPS_PORT:-443}:443"` in `compose.prod.yaml`.

---

## 6. Administrative Port Forwarding (Prometheus & Grafana)

Prometheus (`127.0.0.1:9090`) and Grafana (`127.0.0.1:3000`) are never exposed publicly. When the `monitoring` profile is active, forward ports locally via SSM:

```bash
# Forward Grafana (:3000 -> localhost:8002)
aws ssm start-session \
    --region "$AWS_REGION" \
    --target "$INSTANCE_ID" \
    --document-name AWS-StartPortForwardingSession \
    --parameters '{"portNumber":["3000"],"localPortNumber":["8002"]}'

# Forward Prometheus (:9090 -> localhost:8001)
aws ssm start-session \
    --region "$AWS_REGION" \
    --target "$INSTANCE_ID" \
    --document-name AWS-StartPortForwardingSession \
    --parameters '{"portNumber":["9090"],"localPortNumber":["8001"]}'
```
