#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - SSM Parameter Store Secrets Retrieval Script
#
# Fetches decrypted SecureString production parameters via EC2 Instance Profile:
#   - /clouddeploy/prod/DB_PASSWORD
#   - /clouddeploy/prod/JWT_SECRET
#   - /clouddeploy/prod/GRAFANA_ADMIN_PASSWORD
#
# Security & Reliability Guarantees:
# - Uses EC2 IAM instance profile credentials (never static AWS credentials)
# - Requires explicit AWS_REGION (or discovers via EC2 IMDSv2); no hardcoded fallback
# - Supports independent AWS_LOGS_REGION (defaults to AWS_REGION if omitted)
# - Validates parameter existence, SecureString type, and non-empty values
# - Generates .env atomically using umask 077 + mktemp + chmod 600 + mv
# - Never prints secret values to stdout, stderr, or logs
# ==============================================================================

set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env}"
ENV_DIR="$(dirname "$ENV_FILE")"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

TMP_ENV=""
cleanup() {
    if [ -n "${TMP_ENV:-}" ] && [ -f "$TMP_ENV" ]; then
        rm -f "$TMP_ENV"
    fi
    unset SSM_DB_PASSWORD SSM_JWT_SECRET SSM_GRAFANA_PASSWORD FETCHED_JSON 2>/dev/null || true
}
trap cleanup EXIT

echo -e "${CYAN}================================================================${NC}"
echo -e "${CYAN}        CloudDeploy Secrets Synchronization (AWS SSM)           ${NC}"
echo -e "${CYAN}================================================================${NC}"

# Ensure required tooling is available
for cmd in aws jq curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "${RED}Error: Required command '${cmd}' is not installed or not in PATH.${NC}" >&2
        exit 1
    fi
done

# Reject static AWS credentials in environment if explicitly disallowed
if [ -n "${AWS_ACCESS_KEY_ID:-}" ] || [ -n "${AWS_SECRET_ACCESS_KEY:-}" ]; then
    echo -e "${RED}Error: Static AWS credentials detected in environment. Unset AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY and rely on the EC2 instance profile.${NC}" >&2
    exit 1
fi

# Preserve existing non-secret runtime settings if .env already exists
EXISTING_IMAGE_TAG=""
EXISTING_COMPOSE_PROFILES=""
EXISTING_LOW_MEM=""
EXISTING_AWS_REGION=""
EXISTING_AWS_LOGS_REGION=""
EXISTING_ECR_REPOSITORY=""
if [ -f "$ENV_FILE" ]; then
    EXISTING_IMAGE_TAG=$(grep -E '^IMAGE_TAG=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
    EXISTING_COMPOSE_PROFILES=$(grep -E '^COMPOSE_PROFILES=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
    EXISTING_LOW_MEM=$(grep -E '^LOW_MEMORY_MODE=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
    EXISTING_AWS_REGION=$(grep -E '^AWS_REGION=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
    EXISTING_AWS_LOGS_REGION=$(grep -E '^AWS_LOGS_REGION=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
    EXISTING_ECR_REPOSITORY=$(grep -E '^ECR_REPOSITORY=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
fi

# Resolve AWS_REGION (Env -> existing .env -> IMDSv2 -> fail)
AWS_REGION="${AWS_REGION:-${EXISTING_AWS_REGION:-}}"
if [ -z "$AWS_REGION" ]; then
    IMDS_TOKEN=$(curl -sf -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
    if [ -n "$IMDS_TOKEN" ]; then
        AWS_REGION=$(curl -sf -m 2 -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" \
            "http://169.254.169.254/latest/meta-data/placement/region" 2>/dev/null || true)
    fi
fi

if [ -z "$AWS_REGION" ]; then
    echo -e "${RED}Error: AWS_REGION is required and could not be detected from EC2 IMDSv2.${NC}" >&2
    echo -e "${RED}Export AWS_REGION=<your-assigned-region> and re-run.${NC}" >&2
    exit 1
fi

# CloudWatch Logs region can be configured independently; defaults to AWS_REGION
AWS_LOGS_REGION="${AWS_LOGS_REGION:-${EXISTING_AWS_LOGS_REGION:-${AWS_REGION}}}"

# Discover AWS Account ID via EC2 Instance Profile (STS)
AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --region "$AWS_REGION" --query "Account" --output text 2>/dev/null || true)}"
if ! [[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]]; then
    echo -e "${RED}Error: Failed to resolve valid 12-digit AWS_ACCOUNT_ID via IAM instance profile.${NC}" >&2
    exit 1
fi

ECR_REPOSITORY="${ECR_REPOSITORY:-${EXISTING_ECR_REPOSITORY:-clouddeploy-task-api}}"
ECR_REGISTRY="${ECR_REGISTRY:-${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com}"
IMAGE_TAG="${IMAGE_TAG:-${EXISTING_IMAGE_TAG:-latest}}"
COMPOSE_PROFILES="${COMPOSE_PROFILES:-${EXISTING_COMPOSE_PROFILES:-monitoring}}"
LOW_MEMORY_MODE="${LOW_MEMORY_MODE:-${EXISTING_LOW_MEM:-false}}"
INSTANCE_ID="${INSTANCE_ID:-CloudDeploy-Server}"

echo -e "  AWS Region:       ${CYAN}${AWS_REGION}${NC}"
echo -e "  CloudWatch Region:${CYAN}${AWS_LOGS_REGION}${NC}"
echo -e "  ECR Registry:     ${CYAN}${ECR_REGISTRY}${NC}"
echo -e "  ECR Repository:   ${CYAN}${ECR_REPOSITORY}${NC}"

echo -e "${YELLOW}--> Fetching SecureString parameters from SSM Parameter Store...${NC}"

REQUIRED_PARAMS=(
    "/clouddeploy/prod/DB_PASSWORD"
    "/clouddeploy/prod/JWT_SECRET"
    "/clouddeploy/prod/GRAFANA_ADMIN_PASSWORD"
)

FETCHED_JSON=$(aws ssm get-parameters \
    --region "$AWS_REGION" \
    --names "${REQUIRED_PARAMS[@]}" \
    --with-decryption \
    --output json)

# Validate no invalid/missing parameters were returned
INVALID_COUNT=$(echo "$FETCHED_JSON" | jq '.InvalidParameters | length')
if [ "$INVALID_COUNT" -ne 0 ]; then
    INVALID_LIST=$(echo "$FETCHED_JSON" | jq -r '.InvalidParameters | join(", ")')
    echo -e "${RED}Error: Missing or inaccessible SSM parameter(s): ${INVALID_LIST}${NC}" >&2
    exit 1
fi

# Validate SecureString type and extract values strictly into memory
extract_secure_param() {
    local param_name="$1"
    local param_type
    local param_val

    param_type=$(echo "$FETCHED_JSON" | jq -r --arg name "$param_name" '.Parameters[] | select(.Name==$name) | .Type')
    if [ "$param_type" != "SecureString" ]; then
        echo -e "${RED}Error: Parameter '${param_name}' must be of type SecureString (found: '${param_type:-none}').${NC}" >&2
        return 1
    fi

    param_val=$(echo "$FETCHED_JSON" | jq -r --arg name "$param_name" '.Parameters[] | select(.Name==$name) | .Value')
    if [ -z "$param_val" ] || [ "$param_val" = "null" ]; then
        echo -e "${RED}Error: Parameter '${param_name}' returned an empty value.${NC}" >&2
        return 1
    fi

    printf '%s' "$param_val"
}

SSM_DB_PASSWORD=$(extract_secure_param "/clouddeploy/prod/DB_PASSWORD")
SSM_JWT_SECRET=$(extract_secure_param "/clouddeploy/prod/JWT_SECRET")
SSM_GRAFANA_PASSWORD=$(extract_secure_param "/clouddeploy/prod/GRAFANA_ADMIN_PASSWORD")

if [ "${#SSM_JWT_SECRET}" -lt 32 ]; then
    echo -e "${RED}Error: /clouddeploy/prod/JWT_SECRET must be at least 32 characters for HS256 signing.${NC}" >&2
    exit 1
fi

echo -e "${GREEN}--> Successfully validated all SecureString parameters (values redacted).${NC}"

# Ensure destination directory exists
mkdir -p "$ENV_DIR"

# Atomic file generation with strict permissions before writing secrets
OLD_UMASK=$(umask)
umask 077
TMP_ENV=$(mktemp "${ENV_DIR}/.env.tmp.XXXXXX")
umask "$OLD_UMASK"
chmod 600 "$TMP_ENV"

{
    printf "# ==============================================================================\n"
    printf "# CloudDeploy Runtime Environment (Generated: %s)\n" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    printf "# Managed by scripts/fetch-ssm-secrets.sh - DO NOT COMMIT\n"
    printf "# ==============================================================================\n"
    printf "SPRING_PROFILES_ACTIVE=prod\n"
    printf "AWS_REGION=%s\n" "$AWS_REGION"
    printf "AWS_LOGS_REGION=%s\n" "$AWS_LOGS_REGION"
    printf "AWS_ACCOUNT_ID=%s\n" "$AWS_ACCOUNT_ID"
    printf "ECR_REPOSITORY=%s\n" "$ECR_REPOSITORY"
    printf "ECR_REGISTRY=%s\n" "$ECR_REGISTRY"
    printf "IMAGE_TAG=%s\n" "$IMAGE_TAG"
    printf "INSTANCE_ID=%s\n" "$INSTANCE_ID"
    printf "COMPOSE_PROFILES=%s\n" "$COMPOSE_PROFILES"
    printf "LOW_MEMORY_MODE=%s\n" "$LOW_MEMORY_MODE"
    printf "DB_NAME=%s\n" "${DB_NAME:-clouddeploy_db}"
    printf "DB_USERNAME=%s\n" "${DB_USERNAME:-clouddeploy_user}"
    printf "DB_PASSWORD=%s\n" "$SSM_DB_PASSWORD"
    printf "JWT_SECRET=%s\n" "$SSM_JWT_SECRET"
    printf "JWT_EXPIRATION_MS=%s\n" "${JWT_EXPIRATION_MS:-86400000}"
    printf "GRAFANA_ADMIN_USER=%s\n" "${GRAFANA_ADMIN_USER:-admin}"
    printf "GRAFANA_ADMIN_PASSWORD=%s\n" "$SSM_GRAFANA_PASSWORD"
    printf "HTTP_PORT=%s\n" "${HTTP_PORT:-80}"
    printf "HTTPS_PORT=%s\n" "${HTTPS_PORT:-443}"
} > "$TMP_ENV"

chmod 600 "$TMP_ENV"
mv -f "$TMP_ENV" "$ENV_FILE"
TMP_ENV=""
chmod 600 "$ENV_FILE"

echo -e "${GREEN}--> Atomically generated ${ENV_FILE} with permissions 600.${NC}"
