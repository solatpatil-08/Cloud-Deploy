#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - Application Rollback Automation Script
# Restores the previously deployed application Docker image tag on failure.
#
# Safety & Limitations:
# - NEVER deletes PostgreSQL persistent volumes or executes `docker compose down -v`
# - Recreates the single 'clouddeploy-prod-app' container with `.previous_version`
# - Assumes Flyway migrations remain backward-compatible with the previous release
# - Verifies health of restored version before declaring success
# ==============================================================================

set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
PREVIOUS_FILE="${DEPLOY_DIR}/.previous_version"
CURRENT_FILE="${DEPLOY_DIR}/.current_version"
ENV_FILE="${DEPLOY_DIR}/.env"
COMPOSE_FILE="${DEPLOY_DIR}/compose.prod.yaml"
LOW_MEM_COMPOSE_FILE="${DEPLOY_DIR}/compose.prod.low-mem.yaml"
HISTORY_LOG="${DEPLOY_DIR}/logs/deployment-history.log"
LOG_FILE="${DEPLOY_DIR}/logs/rollback.log"

mkdir -p "${DEPLOY_DIR}/logs"
exec > >(tee -a "$LOG_FILE") 2>&1

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${CYAN}================================================================================${NC}"
echo -e "${CYAN}                    CloudDeploy Application Rollback                            ${NC}"
echo -e "${CYAN}                    Timestamp: $(date -u +'%Y-%m-%dT%H:%M:%SZ')                 ${NC}"
echo -e "${CYAN}================================================================================${NC}"

# 1. Identify previous application version
if [ ! -f "$PREVIOUS_FILE" ] || [ ! -s "$PREVIOUS_FILE" ]; then
    echo -e "${RED}Error: Previous version file '${PREVIOUS_FILE}' not found or empty.${NC}" >&2
    echo -e "${RED}Cannot determine previous version to rollback to.${NC}" >&2
    exit 1
fi

PREVIOUS_TAG=$(tr -d ' \r\n' < "$PREVIOUS_FILE")
CURRENT_TAG="unknown"
if [ -f "$CURRENT_FILE" ]; then
    CURRENT_TAG=$(tr -d ' \r\n' < "$CURRENT_FILE")
fi

echo -e "${YELLOW}--> Current version:  ${CYAN}${CURRENT_TAG}${NC}"
echo -e "${YELLOW}--> Rollback target:  ${CYAN}${PREVIOUS_TAG}${NC}"

if [ "$PREVIOUS_TAG" = "$CURRENT_TAG" ]; then
    echo -e "${YELLOW}Warning: Rollback target matches current version (${PREVIOUS_TAG}). Proceeding with re-deploy.${NC}"
fi

read_env_var() {
    local key="$1"
    if [ -f "$ENV_FILE" ]; then
        grep -E "^${key}=" "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true
    fi
}

AWS_REGION="${AWS_REGION:-$(read_env_var AWS_REGION)}"
AWS_LOGS_REGION="${AWS_LOGS_REGION:-$(read_env_var AWS_LOGS_REGION)}"
AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(read_env_var AWS_ACCOUNT_ID)}"
ECR_REGISTRY="${ECR_REGISTRY:-$(read_env_var ECR_REGISTRY)}"
ECR_REPOSITORY="${ECR_REPOSITORY:-$(read_env_var ECR_REPOSITORY)}"
COMPOSE_PROFILES="${COMPOSE_PROFILES:-$(read_env_var COMPOSE_PROFILES)}"
LOW_MEMORY_MODE="${LOW_MEMORY_MODE:-$(read_env_var LOW_MEMORY_MODE)}"

if [ -z "$AWS_REGION" ]; then
    echo -e "${RED}Error: AWS_REGION is not configured in ${ENV_FILE} or environment.${NC}" >&2
    exit 1
fi
AWS_LOGS_REGION="${AWS_LOGS_REGION:-$AWS_REGION}"

if [ -z "$ECR_REGISTRY" ] && [ -n "$AWS_ACCOUNT_ID" ]; then
    ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
fi
if [ -z "$ECR_REPOSITORY" ]; then
    ECR_REPOSITORY="clouddeploy-task-api"
fi

export AWS_REGION AWS_LOGS_REGION ECR_REPOSITORY ECR_REGISTRY COMPOSE_PROFILES

COMPOSE_ARGS=(-f "$COMPOSE_FILE")
if [ "${LOW_MEMORY_MODE:-false}" = "true" ] && [ -f "$LOW_MEM_COMPOSE_FILE" ]; then
    COMPOSE_ARGS+=(-f "$LOW_MEM_COMPOSE_FILE")
fi

# 2. Authenticate to ECR and ensure target rollback image exists
if [ -n "$ECR_REGISTRY" ] && command -v aws >/dev/null 2>&1; then
    echo -e "${YELLOW}--> Authenticating to AWS ECR in ${AWS_REGION}...${NC}"
    aws ecr get-login-password --region "$AWS_REGION" 2>/dev/null | \
        docker login --username AWS --password-stdin "$ECR_REGISTRY" >/dev/null 2>&1 || true

    echo -e "${YELLOW}--> Verifying presence of target image: ${ECR_REGISTRY}/${ECR_REPOSITORY}:${PREVIOUS_TAG}...${NC}"
    docker pull "${ECR_REGISTRY}/${ECR_REPOSITORY}:${PREVIOUS_TAG}" || {
        echo -e "${YELLOW}Warning: Pull failed; checking if image exists in local Docker cache.${NC}"
        docker image inspect "${ECR_REGISTRY}/${ECR_REPOSITORY}:${PREVIOUS_TAG}" >/dev/null 2>&1 || {
            echo -e "${RED}Error: Target rollback image ${ECR_REGISTRY}/${ECR_REPOSITORY}:${PREVIOUS_TAG} unavailable.${NC}" >&2
            exit 1
        }
    }
fi

# 3. Atomically update deployment image reference in .env
echo -e "${YELLOW}--> Updating runtime configuration in ${ENV_FILE}...${NC}"
if [ -f "$ENV_FILE" ]; then
    TMP_ENV=$(mktemp "${DEPLOY_DIR}/.env.rollback.XXXXXX")
    chmod 600 "$TMP_ENV"
    trap 'rm -f "${TMP_ENV:-}"' EXIT

    cp "$ENV_FILE" "$TMP_ENV"
    if grep -q '^IMAGE_TAG=' "$TMP_ENV"; then
        sed -i "s|^IMAGE_TAG=.*|IMAGE_TAG=${PREVIOUS_TAG}|" "$TMP_ENV"
    else
        echo "IMAGE_TAG=${PREVIOUS_TAG}" >> "$TMP_ENV"
    fi
    mv -f "$TMP_ENV" "$ENV_FILE"
    TMP_ENV=""
    chmod 600 "$ENV_FILE"
fi

# 4. Recreate the application container (Preserve all database volumes!)
echo -e "${YELLOW}--> Recreating application container with image tag ${PREVIOUS_TAG}...${NC}"
echo -e "    ${GREEN}[SAFETY CHECK] PostgreSQL persistent volumes remain untouched.${NC}"

docker compose "${COMPOSE_ARGS[@]}" up -d --no-deps app
docker compose "${COMPOSE_ARGS[@]}" up -d nginx

# 5. Wait for application health check
echo -e "${YELLOW}--> Awaiting application container health verification...${NC}"
HEALTH_SCRIPT="${DEPLOY_DIR}/scripts/health-check.sh"
TIMEOUT=75
ELAPSED=0
HEALTHY=false

while [ $ELAPSED -lt $TIMEOUT ]; do
    if [ -f "$HEALTH_SCRIPT" ]; then
        if bash "$HEALTH_SCRIPT" --quiet; then
            HEALTHY=true
            break
        fi
    else
        if grep -q '"status":"UP"' <<<"$(curl -sf -m 5 "http://localhost/health" 2>/dev/null || true)"; then
            HEALTHY=true
            break
        fi
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
    echo "  Waiting for service health... (${ELAPSED}/${TIMEOUT}s)"
done

if [ "$HEALTHY" = true ]; then
    echo "$PREVIOUS_TAG" > "$CURRENT_FILE"

    TIMESTAMP=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    echo "[${TIMESTAMP}] ROLLBACK SUCCESS: Restored ${PREVIOUS_TAG} (Replaced failing ${CURRENT_TAG})" >> "$HISTORY_LOG"

    echo -e "\n${GREEN}================================================================================${NC}"
    echo -e "${GREEN}>>> ROLLBACK SUCCESSFUL: Restored application version ${PREVIOUS_TAG} <<<${NC}"
    echo -e "${GREEN}================================================================================${NC}"
    exit 0
else
    TIMESTAMP=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    echo "[${TIMESTAMP}] ROLLBACK FAILED: Version ${PREVIOUS_TAG} did not become healthy within ${TIMEOUT}s" >> "$HISTORY_LOG"

    echo -e "\n${RED}================================================================================${NC}"
    echo -e "${RED}>>> ROLLBACK FAILED: Application did not recover to healthy state within ${TIMEOUT}s. <<<${NC}"
    echo -e "${RED}================================================================================${NC}"
    docker compose "${COMPOSE_ARGS[@]}" logs --tail 40 app || true
    exit 1
fi
