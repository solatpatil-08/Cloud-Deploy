#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - Production Application Deployment Script
# Executes single-container recreate updates via Docker Compose on AWS EC2.
#
# Deployment Behavior & Availability Notice:
# - Recreates the single 'clouddeploy-prod-app' container in place (`up -d --no-deps app`).
# - Incurs a brief application restart downtime window (typically 15-45s) while
#   the replacement JVM starts and passes /actuator/health checks.
# - PostgreSQL persistent volumes (clouddeploy_prod_postgres_data) are NEVER deleted.
# - Automatically triggers rollback to `.previous_version` if health verification fails.
# ==============================================================================

set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
COMPOSE_FILE="${DEPLOY_DIR}/compose.prod.yaml"
LOW_MEM_COMPOSE_FILE="${DEPLOY_DIR}/compose.prod.low-mem.yaml"
ENV_FILE="${DEPLOY_DIR}/.env"
CURRENT_FILE="${DEPLOY_DIR}/.current_version"
PREVIOUS_FILE="${DEPLOY_DIR}/.previous_version"
HISTORY_LOG="${DEPLOY_DIR}/logs/deployment-history.log"
DEPLOY_LOG="${DEPLOY_DIR}/logs/deploy.log"

mkdir -p "${DEPLOY_DIR}/logs"
exec > >(tee -a "$DEPLOY_LOG") 2>&1

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# 1. Validate Image Tag Parameter
IMAGE_TAG="${1:-${IMAGE_TAG:-}}"
if [ -z "$IMAGE_TAG" ]; then
    echo -e "${RED}Error: Target image tag is required.${NC}" >&2
    echo -e "Usage: $0 <IMAGE_TAG>" >&2
    echo -e "Example: $0 v1.0.0" >&2
    exit 1
fi

echo -e "${CYAN}================================================================================${NC}"
echo -e "${CYAN}           CloudDeploy Production Application Deployment                        ${NC}"
echo -e "${CYAN}           Target Image Tag: ${IMAGE_TAG}                                      ${NC}"
echo -e "${CYAN}           Timestamp: $(date -u +'%Y-%m-%dT%H:%M:%SZ')                          ${NC}"
echo -e "${CYAN}================================================================================${NC}"

# Ensure environment file exists (sync from SSM via EC2 instance profile if absent)
if [ ! -f "$ENV_FILE" ]; then
    echo -e "${YELLOW}--> ${ENV_FILE} not found. Synchronizing secrets from AWS SSM...${NC}"
    if [ -f "${DEPLOY_DIR}/scripts/fetch-ssm-secrets.sh" ]; then
        bash "${DEPLOY_DIR}/scripts/fetch-ssm-secrets.sh"
    else
        echo -e "${RED}Error: ${ENV_FILE} missing and fetch-ssm-secrets.sh not found.${NC}" >&2
        exit 1
    fi
fi

# Helper to read non-secret config key from .env
read_env_var() {
    local key="$1"
    grep -E "^${key}=" "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true
}

AWS_REGION="${AWS_REGION:-$(read_env_var AWS_REGION)}"
AWS_LOGS_REGION="${AWS_LOGS_REGION:-$(read_env_var AWS_LOGS_REGION)}"
AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(read_env_var AWS_ACCOUNT_ID)}"
ECR_REPOSITORY="${ECR_REPOSITORY:-$(read_env_var ECR_REPOSITORY)}"
ECR_REGISTRY="${ECR_REGISTRY:-$(read_env_var ECR_REGISTRY)}"
COMPOSE_PROFILES="${COMPOSE_PROFILES:-$(read_env_var COMPOSE_PROFILES)}"
LOW_MEMORY_MODE="${LOW_MEMORY_MODE:-$(read_env_var LOW_MEMORY_MODE)}"

if [ -z "$AWS_REGION" ]; then
    echo -e "${RED}Error: AWS_REGION must be configured in ${ENV_FILE} or environment.${NC}" >&2
    exit 1
fi
AWS_LOGS_REGION="${AWS_LOGS_REGION:-$AWS_REGION}"

if [ -z "$ECR_REPOSITORY" ]; then
    echo -e "${RED}Error: ECR_REPOSITORY must be configured in ${ENV_FILE} or environment.${NC}" >&2
    exit 1
fi

if [ -z "$ECR_REGISTRY" ]; then
    if [ -n "$AWS_ACCOUNT_ID" ]; then
        ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
    else
        echo -e "${RED}Error: ECR_REGISTRY (or AWS_ACCOUNT_ID) must be configured in ${ENV_FILE}.${NC}" >&2
        exit 1
    fi
fi

export AWS_REGION AWS_LOGS_REGION ECR_REPOSITORY ECR_REGISTRY COMPOSE_PROFILES

COMPOSE_ARGS=(-f "$COMPOSE_FILE")
if [ "${LOW_MEMORY_MODE:-false}" = "true" ] && [ -f "$LOW_MEM_COMPOSE_FILE" ]; then
    echo -e "${CYAN}--> Low-memory profile enabled: layering compose.prod.low-mem.yaml${NC}"
    COMPOSE_ARGS+=(-f "$LOW_MEM_COMPOSE_FILE")
fi

FULL_IMAGE_URI="${ECR_REGISTRY}/${ECR_REPOSITORY}:${IMAGE_TAG}"

# 2. Authenticate with AWS ECR using EC2 Instance Role
echo -e "\n${YELLOW}[1/6] Authenticating to Amazon ECR (${AWS_REGION})...${NC}"
if ! command -v aws >/dev/null 2>&1; then
    echo -e "${RED}Error: AWS CLI is not installed or not in PATH.${NC}" >&2
    exit 1
fi

aws ecr get-login-password --region "$AWS_REGION" | \
    docker login --username AWS --password-stdin "$ECR_REGISTRY"

echo -e "${GREEN}--> ECR authentication succeeded.${NC}"

# 3. Pull specified Docker image
echo -e "\n${YELLOW}[2/6] Pulling application image: ${CYAN}${FULL_IMAGE_URI}${NC}..."
docker pull "$FULL_IMAGE_URI"

# 4. Preserve currently deployed image tag before changing state
echo -e "\n${YELLOW}[3/6] Preserving previous version metadata...${NC}"
CURRENT_TAG=""
if [ -f "$CURRENT_FILE" ]; then
    CURRENT_TAG=$(tr -d ' \r\n' < "$CURRENT_FILE")
elif grep -q '^IMAGE_TAG=' "$ENV_FILE"; then
    CURRENT_TAG=$(read_env_var IMAGE_TAG)
fi

if [ -n "$CURRENT_TAG" ] && [ "$CURRENT_TAG" != "$IMAGE_TAG" ]; then
    echo "$CURRENT_TAG" > "$PREVIOUS_FILE"
    echo -e "  Saved previous version: ${CYAN}${CURRENT_TAG}${NC} -> ${PREVIOUS_FILE}"
else
    echo -e "  Initial deployment or re-deploying same tag: ${IMAGE_TAG}"
fi

# 5. Update deployment image reference and region settings in .env
echo -e "\n${YELLOW}[4/6] Updating deployment runtime configuration...${NC}"
TMP_ENV=$(mktemp "${DEPLOY_DIR}/.env.deploy.XXXXXX")
chmod 600 "$TMP_ENV"
trap 'rm -f "${TMP_ENV:-}"' EXIT

cp "$ENV_FILE" "$TMP_ENV"
if grep -q '^IMAGE_TAG=' "$TMP_ENV"; then
    sed -i "s|^IMAGE_TAG=.*|IMAGE_TAG=${IMAGE_TAG}|" "$TMP_ENV"
else
    echo "IMAGE_TAG=${IMAGE_TAG}" >> "$TMP_ENV"
fi
if grep -q '^AWS_LOGS_REGION=' "$TMP_ENV"; then
    sed -i "s|^AWS_LOGS_REGION=.*|AWS_LOGS_REGION=${AWS_LOGS_REGION}|" "$TMP_ENV"
else
    echo "AWS_LOGS_REGION=${AWS_LOGS_REGION}" >> "$TMP_ENV"
fi
mv -f "$TMP_ENV" "$ENV_FILE"
TMP_ENV=""
chmod 600 "$ENV_FILE"
echo -e "  Updated IMAGE_TAG=${IMAGE_TAG} (AWS_LOGS_REGION=${AWS_LOGS_REGION}) in ${ENV_FILE}"

# 6. Recreate application container via Docker Compose (single-container restart)
echo -e "\n${YELLOW}[5/6] Recreating application container via Docker Compose...${NC}"
echo -e "  ${GREEN}[SAFETY CHECK] PostgreSQL persistent volumes remain mounted and untouched.${NC}"
echo -e "  ${YELLOW}[NOTICE] Single-container recreation incurs a brief restart window until healthy.${NC}"

# Ensure supporting core services (and optional monitoring profile if COMPOSE_PROFILES=monitoring) are up
docker compose "${COMPOSE_ARGS[@]}" up -d postgres
if [[ ",${COMPOSE_PROFILES}," == *",monitoring,"* ]]; then
    echo -e "  Starting optional monitoring stack (COMPOSE_PROFILES=${COMPOSE_PROFILES})..."
    docker compose "${COMPOSE_ARGS[@]}" up -d prometheus grafana node-exporter
fi
if [[ ",${COMPOSE_PROFILES}," == *",container-monitoring,"* ]]; then
    echo -e "  Starting optional cAdvisor container metrics exporter..."
    docker compose "${COMPOSE_ARGS[@]}" up -d cadvisor
fi

# Recreate app with new image tag and ensure Nginx proxy is active
docker compose "${COMPOSE_ARGS[@]}" up -d --no-deps app
docker compose "${COMPOSE_ARGS[@]}" up -d nginx

# 7. Wait for application health checks and verify availability
echo -e "\n${YELLOW}[6/6] Verifying application health and endpoint availability...${NC}"
HEALTH_SCRIPT="${DEPLOY_DIR}/scripts/health-check.sh"
TIMEOUT=75
ELAPSED=0
DEPLOY_SUCCESS=false

while [ $ELAPSED -lt $TIMEOUT ]; do
    if [ -f "$HEALTH_SCRIPT" ]; then
        if bash "$HEALTH_SCRIPT" --quiet; then
            DEPLOY_SUCCESS=true
            break
        fi
    else
        if grep -q '"status":"UP"' <<<"$(curl -sf -m 5 "http://localhost/health" 2>/dev/null || true)"; then
            DEPLOY_SUCCESS=true
            break
        fi
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
    echo "  Polling health check... (${ELAPSED}/${TIMEOUT}s)"
done

if [ "$DEPLOY_SUCCESS" = true ]; then
    echo "$IMAGE_TAG" > "$CURRENT_FILE"
    TIMESTAMP=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    echo "[${TIMESTAMP}] DEPLOY SUCCESS: Image tag '${IMAGE_TAG}' deployed (region=${AWS_REGION}, logs=${AWS_LOGS_REGION})" >> "$HISTORY_LOG"

    echo -e "\n${GREEN}================================================================================${NC}"
    echo -e "${GREEN}>>> DEPLOYMENT SUCCEEDED: Application is UP and HEALTHY on ${IMAGE_TAG} <<<${NC}"
    echo -e "${GREEN}================================================================================${NC}"
    exit 0
else
    TIMESTAMP=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    echo "[${TIMESTAMP}] DEPLOY FAILED: Image tag '${IMAGE_TAG}' failed health probe after ${TIMEOUT}s" >> "$HISTORY_LOG"

    echo -e "\n${RED}================================================================================${NC}"
    echo -e "${RED}>>> DEPLOYMENT FAILED: Application unhealthy after ${TIMEOUT}s. <<<${NC}"
    echo -e "${RED}================================================================================${NC}"

    echo -e "\n${YELLOW}Application container logs:${NC}"
    docker compose "${COMPOSE_ARGS[@]}" logs --tail 40 app || true

    # Automated Rollback Trigger
    if [ -f "$PREVIOUS_FILE" ] && [ -s "$PREVIOUS_FILE" ]; then
        PREV_ROLLBACK=$(tr -d ' \r\n' < "$PREVIOUS_FILE")
        echo -e "\n${YELLOW}--> Initiating automatic rollback to previous version: ${CYAN}${PREV_ROLLBACK}${NC}...${NC}"
        if [ -f "${DEPLOY_DIR}/scripts/rollback.sh" ]; then
            bash "${DEPLOY_DIR}/scripts/rollback.sh" || {
                echo -e "${RED}Critical: Rollback procedure encountered an error.${NC}" >&2
            }
        fi
    else
        echo -e "${RED}No previous version available in ${PREVIOUS_FILE} to rollback to.${NC}" >&2
    fi

    exit 1
fi
