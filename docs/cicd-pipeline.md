# CloudDeploy CI/CD Pipeline Architecture & Operations Guide

This document describes the automated Continuous Integration and Continuous Deployment (CI/CD) workflow defined in [`.github/workflows/ci-cd.yml`](file:///c:/CloudDeploy/.github/workflows/ci-cd.yml).

---

## 1. Pipeline Triggers & Execution Rules

| Trigger Event | Branch | `ci` Job Runs? | `deploy` Job Runs? | Concurrency Rule |
| :--- | :--- | :--- | :--- | :--- |
| **`pull_request`** | `main` | Yes | **No** (Blocked) | Cancels outdated PR runs on new commits |
| **`push`** | `main` | Yes | Yes (after `ci` passes) | Production deployments serialize (`cancel-in-progress: false`) |
| **`workflow_dispatch`** | `main` | Yes | Conditional (`deploy_to_production` input) | Production deployments serialize (`cancel-in-progress: false`) |

---

## 2. Continuous Integration (`ci` Job)

The `ci` job uses least-privilege `contents: read` permissions and runs on `ubuntu-latest`:

1. **Checkout & Java 21 Setup**: Uses `actions/checkout@v4` and `actions/setup-java@v4` (Eclipse Temurin JDK 21) with Maven caching keyed on [`backend/pom.xml`](file:///c:/CloudDeploy/backend/pom.xml).
2. **Compile & Unit Tests**: Runs `./mvnw` in `backend/` (`JwtTokenProviderTest`, `AuthServiceTest`, `TaskServiceTest`). Fails immediately on compilation or assertion errors.
3. **Integration Tests (`./mvnw verify`)**: Executes `CloudDeployApplicationIntegrationTest` against Spring Boot `4.2.0`, verifying Flyway (`V1`–`V3`), JPA schema validation (`ddl-auto=validate`), Spring Security `7.2`, CORS origin restrictions, Actuator/Prometheus histograms, Jackson 3 `ObjectMapper`, JWT role-claim consistency, and user task isolation.
4. **Docker Buildx Image Build**:
   - Builds [`Dockerfile`](file:///c:/CloudDeploy/Dockerfile) tagged strictly with `${{ github.sha }}` (`push: false`, `load: true`).
   - On `main` branch deployments, exports the exact tested image with `docker save` to an ephemeral 1-day GitHub artifact (`tested-docker-image-${{ github.sha }}`).
   - **Untested Image Prevention:** The `deploy` job loads and pushes this exact tested tarball rather than rebuilding a new image, guaranteeing the deployed container binary matches what passed tests in `ci`.

---

## 3. Continuous Deployment (`deploy` Job) & GitHub OIDC

The `deploy` job runs **only** if:
- `ci` succeeded (`needs: [ci]`, `success()`).
- Event is **not** a `pull_request`.
- Ref is `refs/heads/main`.
- Protected under the GitHub **`production`** Environment.

### GitHub OIDC Authentication (Zero Static Keys)
- Permissions are scoped to `contents: read` and `id-token: write` solely on `deploy`.
- `aws-actions/configure-aws-credentials@v4` requests a signed GitHub OIDC token (`aud: sts.amazonaws.com`, `sub: repo:solatpatil-08/Cloud-Deploy:environment:production`) and exchanges it for temporary STS credentials under `${{ vars.AWS_ROLE_ARN }}`.
- **No permanent `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` secrets exist in GitHub.**

### Immutable ECR Image Tagging & Digest Capture
- Logs into ECR via `aws-actions/amazon-ecr-login@v2`.
- Tags and pushes `${ECR_REGISTRY}/${ECR_REPOSITORY}:${{ github.sha }}` (does **not** rely on mutable `latest` tags for production deployments).
- Queries `aws ecr describe-images` to capture and verify the immutable SHA-256 `imageDigest`, publishing both URI and digest in the GitHub Actions Step Summary.

---

## 4. AWS Systems Manager (SSM) Deployment Execution

After pushing the immutable image to ECR, the pipeline calls `aws ssm send-command` (`AWS-RunShellScript`) targeting `${{ vars.EC2_INSTANCE_ID }}` and executes four steps remotely on EC2:

1. Downloads [`scripts/sync-release-assets.sh`](file:///c:/CloudDeploy/scripts/sync-release-assets.sh) at the exact commit `${{ github.sha }}`.
2. Runs `sync-release-assets.sh "${{ github.sha }}"` to update `compose.prod.yaml`, `compose.prod.low-mem.yaml`, `docker/nginx/`, `docker/prometheus/`, `docker/grafana/`, and `scripts/*.sh` (leaving local `.env` and SSL certificates untouched).
3. Runs [`scripts/fetch-ssm-secrets.sh`](file:///c:/CloudDeploy/scripts/fetch-ssm-secrets.sh) using the EC2 IAM Instance Profile to atomically refresh `/opt/clouddeploy/.env` (`chmod 600`) with decrypted `SecureString` parameters and region configuration (`AWS_REGION`, `AWS_LOGS_REGION`).
4. Runs [`scripts/deploy.sh`](file:///c:/CloudDeploy/scripts/deploy.sh) passing `${{ github.sha }}` as the target image tag.

---

## 5. Deployment Failure Handling & Automated Rollback

- **Health Verification:** `deploy.sh` recreates the single `clouddeploy-prod-app` container via `docker compose up -d --no-deps app` (never executing `docker compose down -v`, so PostgreSQL volumes stay intact). It polls [`scripts/health-check.sh`](file:///c:/CloudDeploy/scripts/health-check.sh) for up to 75 seconds across Docker, Postgres, App, Nginx, optional `monitoring` profile containers, `/health`, and `/actuator` HTTP 403 isolation.
- **Automated Rollback:** If the new container fails health verification within 75 seconds, `deploy.sh` logs container tail output, automatically invokes [`scripts/rollback.sh`](file:///c:/CloudDeploy/scripts/rollback.sh) to restore the previous version from `.previous_version`, and still exits with code `1`.
- **Pipeline Failure Propagation:** GitHub Actions waits via `aws ssm wait command-executed`, fetches `aws ssm get-command-invocation` stdout/stderr, writes the deployment summary, and **fails the workflow job** if `SSM Status != Success` so failed deployments are immediately surfaced even when automated rollback recovers the host.
- **Availability & Schema Caveat:** Single-container replacement incurs a brief restart window (typically 15–45s), and automatic image rollback assumes Flyway migrations remain backward-compatible with `.previous_version`.

---

## 6. Required GitHub Configuration

Configure the following in **GitHub Repository → Settings → Environments (`production`)** or **Actions → Variables** (use **Variables**, not permanent AWS credential Secrets):

| Variable Name | Example / Value | Purpose |
| :--- | :--- | :--- |
| `AWS_REGION` | `<your-assigned-aws-region>` | Target region for OIDC STS, ECR, EC2, and SSM |
| `AWS_LOGS_REGION` *(optional)* | `<your-cloudwatch-logs-region>` | Independent CloudWatch Logs region (defaults to `AWS_REGION`) |
| `AWS_ACCOUNT_ID` | `<12-digit-account-id>` | Target AWS account ID |
| `AWS_ROLE_ARN` | `arn:aws:iam::<AWS_ACCOUNT_ID>:role/CloudDeploy-GitHub-Deploy-Role` | IAM OIDC deployment role ARN |
| `ECR_REPOSITORY` | `clouddeploy-task-api` | Private Amazon ECR repository name |
| `EC2_INSTANCE_ID` | `i-xxxxxxxxxxxxxxxxx` | Target `CloudDeploy-Server` EC2 instance ID |

---

## 7. Troubleshooting

| Issue | Root Cause | Resolution |
| :--- | :--- | :--- |
| **`Error: Missing required GitHub repository/environment variable`** | One or more `vars.*` are missing or scoped to an environment without matching `environment: production`. | Add `AWS_REGION`, `AWS_ACCOUNT_ID`, `AWS_ROLE_ARN`, `ECR_REPOSITORY`, and `EC2_INSTANCE_ID` under the `production` environment or repository Variables. |
| **`Could not assume role with OIDC` (`AccessDenied`)** | OIDC provider missing, wrong `AWS_ROLE_ARN`, or OIDC `sub` mismatch (`environment: production` vs branch). | Verify `https://token.actions.githubusercontent.com` (`aud: sts.amazonaws.com`), restrict the `production` environment to `main`, and ensure [`aws/iam/github-oidc-trust-policy.json`](file:///c:/CloudDeploy/aws/iam/github-oidc-trust-policy.json) trusts `repo:solatpatil-08/Cloud-Deploy:environment:production`. |
| **`InvalidInstanceId` on `ssm send-command`** | EC2 instance is stopped, in a different region than `AWS_REGION`, or SSM agent isn't registered. | Check `EC2_INSTANCE_ID`, confirm EC2 is `running` with `CloudDeploy-EC2-Role` (`AmazonSSMManagedInstanceCore`) attached, and verify SSM Fleet Manager shows the instance `Online`. |
| **Deployment failed but host recovered** | New image `${{ github.sha }}` failed `/health` within 75s, triggering `rollback.sh`. | Inspect the `SSM Command Output` in the GitHub Actions run log and `/clouddeploy/api` CloudWatch logs to diagnose startup errors (e.g., Flyway SQL mismatch or JVM OOM). |
