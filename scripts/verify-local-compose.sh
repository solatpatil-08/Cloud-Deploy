#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - Local Docker Compose Verification Script
# Verifies container builds, startup, database connectivity, and health probes.
#
# Local Environment Handling:
# - Never overwrites an existing .env file
# - Generates cryptographically random local-only secrets if .env is absent
# - Validates required environment variables without printing secret values
# ==============================================================================

set -euo pipefail

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo -e "${YELLOW}================================================================${NC}"
echo -e "${YELLOW}      CloudDeploy Phase 3: Docker & Compose Verification       ${NC}"
echo -e "${YELLOW}================================================================${NC}"

generate_random_password() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24
    else
        LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24
    fi
}

generate_random_hex_64() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
    else
        od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
    fi
}

# 1. Safe local environment initialization (never overwrite existing .env)
if [ ! -f .env ]; then
    if [ ! -f .env.example ]; then
        echo -e "${RED}[ERROR] Neither .env nor .env.example exists.${NC}" >&2
        exit 1
    fi

    echo -e "${YELLOW}[INFO] .env not found. Creating local development .env with freshly generated random secrets...${NC}"
    LOCAL_DB_PASS=$(generate_random_password)
    LOCAL_JWT_SECRET=$(generate_random_hex_64)
    LOCAL_GRAFANA_PASS=$(generate_random_password)

    OLD_UMASK=$(umask)
    umask 077
    TMP_ENV=$(mktemp .env.local.tmp.XXXXXX)
    umask "$OLD_UMASK"
    trap 'rm -f "${TMP_ENV:-}"' EXIT

    {
        echo "# Local Development Environment (Auto-generated - DO NOT COMMIT)"
        echo "SPRING_PROFILES_ACTIVE=prod"
        echo "AWS_REGION=local-dev"
        echo "AWS_LOGS_REGION=local-dev"
        echo "AWS_ACCOUNT_ID=000000000000"
        echo "ECR_REPOSITORY=clouddeploy-task-api"
        echo "ECR_REGISTRY=local"
        echo "IMAGE_TAG=local"
        echo "INSTANCE_ID=local-dev"
        echo "COMPOSE_PROFILES=monitoring"
        echo "LOW_MEMORY_MODE=false"
        echo "CORS_ALLOWED_ORIGINS=http://localhost:3000,http://localhost:5173,http://localhost:8080"
        echo "DB_NAME=clouddeploy_db"
        echo "DB_USERNAME=clouddeploy_user"
        echo "DB_PASSWORD=${LOCAL_DB_PASS}"
        echo "JWT_SECRET=${LOCAL_JWT_SECRET}"
        echo "JWT_EXPIRATION_MS=86400000"
        echo "HTTP_PORT=80"
        echo "HTTPS_PORT=443"
        echo "GRAFANA_ADMIN_USER=admin"
        echo "GRAFANA_ADMIN_PASSWORD=${LOCAL_GRAFANA_PASS}"
    } > "$TMP_ENV"

    chmod 600 "$TMP_ENV"
    mv -f "$TMP_ENV" .env
    TMP_ENV=""
    unset LOCAL_DB_PASS LOCAL_JWT_SECRET LOCAL_GRAFANA_PASS
    echo -e "${GREEN}[INFO] Generated .env securely (chmod 600; values redacted).${NC}"
else
    echo -e "${GREEN}[INFO] Using existing .env (preserved untouched).${NC}"
fi

# Validate required variables before starting containers (without printing secrets)
read_env_val() {
    grep -E "^$1=" .env | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true
}

DB_PASS_VAL=$(read_env_val "DB_PASSWORD")
JWT_VAL=$(read_env_val "JWT_SECRET")
GRAF_PASS_VAL=$(read_env_val "GRAFANA_ADMIN_PASSWORD")

if [ -z "$DB_PASS_VAL" ] || [ -z "$JWT_VAL" ] || [ -z "$GRAF_PASS_VAL" ]; then
    echo -e "${RED}[ERROR] Missing required values in .env (DB_PASSWORD, JWT_SECRET, or GRAFANA_ADMIN_PASSWORD is empty).${NC}" >&2
    echo -e "${YELLOW}Populate these variables in .env (or remove an incomplete .env so this script regenerates local defaults).${NC}" >&2
    exit 1
fi

if [ "${#JWT_VAL}" -lt 32 ]; then
    echo -e "${RED}[ERROR] JWT_SECRET in .env must be at least 32 characters long for HS256 security.${NC}" >&2
    exit 1
fi
unset DB_PASS_VAL JWT_VAL GRAF_PASS_VAL

# 2. Build Docker containers
echo -e "\n${YELLOW}[1/6] Building Spring Boot application image...${NC}"
docker compose build --no-cache app

# 3. Start services in background
echo -e "\n${YELLOW}[2/6] Starting PostgreSQL, Application, and Nginx...${NC}"
docker compose up -d

# 4. Wait and poll for healthy status
echo -e "\n${YELLOW}[3/6] Waiting for service health checks to pass (up to 90s)...${NC}"
MAX_RETRIES=18
COUNT=0
HEALTHY=false

while [ $COUNT -lt $MAX_RETRIES ]; do
    APP_STATUS=$(docker inspect --format='{{json .State.Health.Status}}' clouddeploy-app 2>/dev/null || echo "\"starting\"")
    DB_STATUS=$(docker inspect --format='{{json .State.Health.Status}}' clouddeploy-postgres 2>/dev/null || echo "\"starting\"")
    NGINX_STATUS=$(docker inspect --format='{{json .State.Health.Status}}' clouddeploy-nginx 2>/dev/null || echo "\"starting\"")

    echo "Attempt $((COUNT+1))/$MAX_RETRIES - postgres: $DB_STATUS | app: $APP_STATUS | nginx: $NGINX_STATUS"

    if [ "$APP_STATUS" = "\"healthy\"" ] && [ "$DB_STATUS" = "\"healthy\"" ] && [ "$NGINX_STATUS" = "\"healthy\"" ]; then
        HEALTHY=true
        break
    fi

    sleep 5
    COUNT=$((COUNT+1))
done

if [ "$HEALTHY" = false ]; then
    echo -e "\n${RED}[ERROR] Services failed to reach healthy state within timeout!${NC}"
    echo -e "${YELLOW}Dumping container logs for diagnostics:${NC}"
    docker compose logs
    exit 1
fi

echo -e "\n${GREEN}[SUCCESS] All containers are running and healthy!${NC}"

# 5. Verify Database Communication via Nginx API
echo -e "\n${YELLOW}[4/6] Verifying Spring Boot connection to PostgreSQL via Health endpoint...${NC}"
HEALTH_BODY=$(curl -s http://localhost/health)
echo "Response: $HEALTH_BODY"

if grep -q '"status":"UP"' <<<"$HEALTH_BODY"; then
    echo -e "${GREEN}[SUCCESS] Health endpoint reports UP!${NC}"
else
    echo -e "${RED}[ERROR] Health endpoint did not return UP!${NC}"
    exit 1
fi

# 6. Verify End-to-End User Registration & DB Persistence through Nginx
echo -e "\n${YELLOW}[5/6] Testing End-to-End API via Nginx (User Registration)...${NC}"
RAND_SUFFIX=$((RANDOM % 9000 + 1000))
REG_RESPONSE=$(curl -s -X POST http://localhost/api/v1/auth/register \
  -H "Content-Type: application/json" \
  -d "{\"username\":\"compose_test_${RAND_SUFFIX}\",\"email\":\"compose_test_${RAND_SUFFIX}@example.com\",\"password\":\"LocalVerifyPass123!\"}")

if grep -q '"token"' <<<"$REG_RESPONSE"; then
    echo -e "${GREEN}[SUCCESS] User registered and JWT generated! Database communication is operational.${NC}"
else
    echo -e "${RED}[ERROR] User registration failed!${NC}"
    exit 1
fi

# 7. Summary
echo -e "\n${YELLOW}[6/6] Checking container status...${NC}"
docker compose ps

echo -e "\n${GREEN}================================================================${NC}"
echo -e "${GREEN}      Local Compose Verification PASSED! Stack is operational.  ${NC}"
echo -e "${GREEN}================================================================${NC}"
