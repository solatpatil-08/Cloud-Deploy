#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - Full-Stack Health Check Automation Script
# Verifies container health, system services, and HTTP endpoint availability.
#
# Checks performed:
# 1. Docker daemon service
# 2. Core containers (clouddeploy-prod-postgres, clouddeploy-prod-app, clouddeploy-prod-nginx)
# 3. Optional monitoring containers (prometheus, grafana, node-exporter) when
#    COMPOSE_PROFILES includes 'monitoring' or monitoring containers are running
# 4. Public health endpoint (http://localhost/health)
# 5. Actuator security check (http://localhost/actuator blocked with HTTP 403)
#
# Exit Codes:
#   0 - All active components healthy
#   1 - One or more components degraded or down
# ==============================================================================

set -euo pipefail

QUIET=false
for arg in "$@"; do
    case "$arg" in
        --quiet|-q)
            QUIET=true
            ;;
    esac
done

DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env}"
if [ -z "${COMPOSE_PROFILES:-}" ] && [ -f "$ENV_FILE" ]; then
    COMPOSE_PROFILES=$(grep -E '^COMPOSE_PROFILES=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' "\r\n' || true)
fi

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log() {
    if [ "$QUIET" = false ]; then
        echo -e "$1"
    fi
}

log "${CYAN}================================================================================${NC}"
log "${CYAN}                  CloudDeploy Production Health Check Audit                     ${NC}"
log "${CYAN}                  Timestamp: $(date -u +'%Y-%m-%dT%H:%M:%SZ')                   ${NC}"
log "${CYAN}================================================================================${NC}"

FAILED=0

check_container() {
    local name="$1"
    local expected_status="${2:-healthy}"

    local container_id
    container_id=$(docker ps -aq -f "name=^/${name}$" || true)

    if [ -z "$container_id" ]; then
        log "  Container ${name}: ${RED}[FAIL] Container does not exist${NC}"
        FAILED=$((FAILED + 1))
        return
    fi

    local state
    local health
    state=$(docker inspect --format='{{.State.Status}}' "$container_id" 2>/dev/null || echo "unknown")
    health=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_id" 2>/dev/null || echo "none")

    if [ "$state" != "running" ]; then
        log "  Container ${name}: ${RED}[FAIL] State is ${state} (expected: running)${NC}"
        FAILED=$((FAILED + 1))
        return
    fi

    if [ "$health" != "none" ] && [ "$health" != "$expected_status" ]; then
        log "  Container ${name}: ${RED}[FAIL] Health is ${health} (expected: ${expected_status})${NC}"
        FAILED=$((FAILED + 1))
        return
    fi

    if [ "$health" = "none" ]; then
        log "  Container ${name}: ${GREEN}[PASS] Running (no healthcheck defined)${NC}"
    else
        log "  Container ${name}: ${GREEN}[PASS] Running & Healthy${NC}"
    fi
}

# 1. Docker Daemon Check
log "\n${YELLOW}[1/4] Checking Docker Daemon Service...${NC}"
if systemctl is-active --quiet docker 2>/dev/null || docker info >/dev/null 2>&1; then
    log "  Docker Service: ${GREEN}[PASS] Active & Running${NC}"
else
    log "  Docker Service: ${RED}[FAIL] Inactive or not responding${NC}"
    FAILED=$((FAILED + 1))
fi

# 2. Core & Optional Monitoring Container Audits
log "\n${YELLOW}[2/4] Checking Production Containers...${NC}"
check_container "clouddeploy-prod-postgres" "healthy"
check_container "clouddeploy-prod-app" "healthy"
check_container "clouddeploy-prod-nginx" "healthy"

MONITORING_ENABLED=false
if [[ ",${COMPOSE_PROFILES:-}," == *",monitoring,"* ]]; then
    MONITORING_ENABLED=true
fi

if [ "$MONITORING_ENABLED" = true ] || [ -n "$(docker ps -aq -f "name=^/clouddeploy-prod-prometheus$")" ]; then
    check_container "clouddeploy-prod-prometheus" "healthy"
    check_container "clouddeploy-prod-grafana" "healthy"
    if [ "$MONITORING_ENABLED" = true ] || [ -n "$(docker ps -aq -f "name=^/clouddeploy-prod-node-exporter$")" ]; then
        check_container "clouddeploy-prod-node-exporter" "none"
    fi
else
    log "  Monitoring Stack: ${CYAN}[SKIP] 'monitoring' profile not enabled (core-only mode)${NC}"
fi

if [[ ",${COMPOSE_PROFILES:-}," == *",container-monitoring,"* ]] || [ -n "$(docker ps -aq -f "name=^/clouddeploy-prod-cadvisor$")" ]; then
    check_container "clouddeploy-prod-cadvisor" "none"
fi

# 3. Application Health Probe (/health)
log "\n${YELLOW}[3/4] Testing Application Public Health Endpoint...${NC}"
HEALTH_RES=$(curl -s -m 5 "http://localhost/health" 2>/dev/null || echo "{}")
if grep -q '"status":"UP"' <<<"$HEALTH_RES"; then
    log "  HTTP GET http://localhost/health: ${GREEN}[PASS] Status: UP${NC}"
else
    log "  HTTP GET http://localhost/health: ${RED}[FAIL] Response: ${HEALTH_RES}${NC}"
    FAILED=$((FAILED + 1))
fi

# 4. Security Verification (Actuator endpoint blocked from public ingress)
log "\n${YELLOW}[4/4] Verifying Actuator Security Rules...${NC}"
ACTUATOR_CODE=$(curl -s -m 5 -o /dev/null -w "%{http_code}" "http://localhost/actuator" 2>/dev/null || echo "000")
if [ "$ACTUATOR_CODE" = "403" ]; then
    log "  Public Actuator Access: ${GREEN}[PASS] Blocked with HTTP 403 Forbidden${NC}"
else
    log "  Public Actuator Access: ${RED}[FAIL] Unexpected HTTP code: ${ACTUATOR_CODE} (Expected: 403)${NC}"
    FAILED=$((FAILED + 1))
fi

# Final Summary
log "\n${CYAN}================================================================================${NC}"
if [ "$FAILED" -eq 0 ]; then
    log "${GREEN}>>> HEALTH CHECK AUDIT PASSED: All active services and endpoints are operational. <<<${NC}"
    log "${CYAN}================================================================================${NC}"
    exit 0
else
    log "${RED}>>> HEALTH CHECK AUDIT FAILED: ${FAILED} check(s) reported errors. <<<${NC}"
    log "${CYAN}================================================================================${NC}"
    exit 1
fi
