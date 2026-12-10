#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - Release Asset Synchronization Script
#
# Downloads an immutable Git commit SHA or release tag from GitHub and syncs
# ONLY the required deployment assets to the EC2 host (/opt/clouddeploy):
#   - compose.prod.yaml
#   - compose.prod.low-mem.yaml (if present in release)
#   - docker/nginx/   (preserving local SSL certificates under docker/nginx/ssl/)
#   - docker/prometheus/
#   - docker/grafana/
#   - scripts/deploy.sh
#   - scripts/rollback.sh
#   - scripts/health-check.sh
#   - scripts/fetch-ssm-secrets.sh
#
# Security & Safety Rules:
# - Requires a specific Git tag or commit SHA (rejects 'main', 'master', 'HEAD')
# - NEVER downloads or overwrites .env, .env.*, *.pem, or *.key secrets
# - Validates required assets inside extracted archive before applying changes
# ==============================================================================

set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
GITHUB_REPO="${GITHUB_REPO:-solatpatil-08/Cloud-Deploy}"
RELEASE_REF="${1:-${RELEASE_REF:-}}"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

STAGING_DIR=""
cleanup() {
    if [ -n "${STAGING_DIR:-}" ] && [ -d "$STAGING_DIR" ]; then
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT

usage() {
    echo "Usage: $0 <COMMIT_SHA_OR_RELEASE_TAG>" >&2
    echo "Example: $0 v1.0.0" >&2
    echo "Example: $0 a9e5ffe9edc2cef350e007cb3ae39026fbb9e8f3" >&2
}

if [ -z "$RELEASE_REF" ]; then
    echo -e "${RED}Error: A specific Git commit SHA or release tag is required.${NC}" >&2
    usage
    exit 1
fi

# Reject mutable branch references so releases are strictly pinned
case "$RELEASE_REF" in
    main|master|develop|HEAD|latest)
        echo -e "${RED}Error: Mutable branch/ref '${RELEASE_REF}' is not allowed. Specify an exact Git tag or commit SHA.${NC}" >&2
        exit 1
        ;;
esac

if ! [[ "$RELEASE_REF" =~ ^[a-zA-Z0-9._/-]+$ ]] || [[ "$RELEASE_REF" == *".."* ]]; then
    echo -e "${RED}Error: Invalid Git reference format '${RELEASE_REF}'.${NC}" >&2
    exit 1
fi

for cmd in curl tar mkdir cp chmod; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "${RED}Error: Required command '${cmd}' not found.${NC}" >&2
        exit 1
    fi
done

echo -e "${CYAN}================================================================================${NC}"
echo -e "${CYAN}            CloudDeploy Release Asset Sync (Pinned Reference)                   ${NC}"
echo -e "${CYAN}            Repository: ${GITHUB_REPO} | Ref: ${RELEASE_REF}                    ${NC}"
echo -e "${CYAN}================================================================================${NC}"

STAGING_DIR=$(mktemp -d)
ARCHIVE_FILE="${STAGING_DIR}/release.tar.gz"
EXTRACT_DIR="${STAGING_DIR}/extracted"
mkdir -p "$EXTRACT_DIR"

ARCHIVE_URL="https://github.com/${GITHUB_REPO}/archive/${RELEASE_REF}.tar.gz"
echo -e "${YELLOW}--> Downloading archive from ${ARCHIVE_URL}...${NC}"
curl -fsSL "$ARCHIVE_URL" -o "$ARCHIVE_FILE"

echo -e "${YELLOW}--> Extracting release archive into isolated staging directory...${NC}"
tar -xzf "$ARCHIVE_FILE" -C "$EXTRACT_DIR"

SOURCE_ROOT=$(find "$EXTRACT_DIR" -mindepth 1 -maxdepth 1 -type d | head -n1)
if [ -z "$SOURCE_ROOT" ] || [ ! -d "$SOURCE_ROOT" ]; then
    echo -e "${RED}Error: Could not locate extracted source root directory.${NC}" >&2
    exit 1
fi

# Verify all required deployment files exist in the pinned release before modifying host
REQUIRED_FILES=(
    "compose.prod.yaml"
    "docker/nginx/nginx.conf"
    "docker/prometheus/prometheus.yml"
    "scripts/deploy.sh"
    "scripts/rollback.sh"
    "scripts/health-check.sh"
    "scripts/fetch-ssm-secrets.sh"
)
REQUIRED_DIRS=(
    "docker/nginx"
    "docker/prometheus"
    "docker/grafana"
)

for req_file in "${REQUIRED_FILES[@]}"; do
    if [ ! -f "${SOURCE_ROOT}/${req_file}" ]; then
        echo -e "${RED}Error: Required asset '${req_file}' missing in ref '${RELEASE_REF}'. Aborting sync.${NC}" >&2
        exit 1
    fi
done

for req_dir in "${REQUIRED_DIRS[@]}"; do
    if [ ! -d "${SOURCE_ROOT}/${req_dir}" ]; then
        echo -e "${RED}Error: Required directory '${req_dir}' missing in ref '${RELEASE_REF}'. Aborting sync.${NC}" >&2
        exit 1
    fi
done

# Guard against any secrets ever existing in staged files to copy
if find "${SOURCE_ROOT}/docker" "${SOURCE_ROOT}/scripts" -maxdepth 4 \( -name ".env*" -o -name "*.pem" -o -name "*.key" \) | grep -q .; then
    echo -e "${YELLOW}--> Stripping any .env/key/pem artifacts from staging directories...${NC}"
    find "${SOURCE_ROOT}/docker" "${SOURCE_ROOT}/scripts" \( -name ".env*" -o -name "*.pem" -o -name "*.key" \) -delete
fi

echo -e "${YELLOW}--> Synchronizing verified assets to ${DEPLOY_DIR}...${NC}"
mkdir -p "${DEPLOY_DIR}/scripts" "${DEPLOY_DIR}/docker/nginx/ssl" "${DEPLOY_DIR}/logs"

# Preserve local host SSL certificates if present
SSL_BACKUP="${STAGING_DIR}/ssl_backup"
mkdir -p "$SSL_BACKUP"
if [ -d "${DEPLOY_DIR}/docker/nginx/ssl" ]; then
    cp -a "${DEPLOY_DIR}/docker/nginx/ssl/." "$SSL_BACKUP/" 2>/dev/null || true
fi

# Sync compose configuration(s)
cp -f "${SOURCE_ROOT}/compose.prod.yaml" "${DEPLOY_DIR}/compose.prod.yaml"
if [ -f "${SOURCE_ROOT}/compose.prod.low-mem.yaml" ]; then
    cp -f "${SOURCE_ROOT}/compose.prod.low-mem.yaml" "${DEPLOY_DIR}/compose.prod.low-mem.yaml"
fi

# Sync docker config trees cleanly without touching local .env
rm -rf "${DEPLOY_DIR}/docker/nginx" "${DEPLOY_DIR}/docker/prometheus" "${DEPLOY_DIR}/docker/grafana"
cp -a "${SOURCE_ROOT}/docker/nginx" "${DEPLOY_DIR}/docker/"
cp -a "${SOURCE_ROOT}/docker/prometheus" "${DEPLOY_DIR}/docker/"
cp -a "${SOURCE_ROOT}/docker/grafana" "${DEPLOY_DIR}/docker/"

# Restore preserved local SSL certificates
mkdir -p "${DEPLOY_DIR}/docker/nginx/ssl"
cp -a "${SSL_BACKUP}/." "${DEPLOY_DIR}/docker/nginx/ssl/" 2>/dev/null || true

# Sync operational scripts
SYNCED_SCRIPTS=(
    "deploy.sh"
    "rollback.sh"
    "health-check.sh"
    "fetch-ssm-secrets.sh"
)
for script_name in "${SYNCED_SCRIPTS[@]}"; do
    cp -f "${SOURCE_ROOT}/scripts/${script_name}" "${DEPLOY_DIR}/scripts/${script_name}"
    chmod 750 "${DEPLOY_DIR}/scripts/${script_name}"
done

# Record synced reference metadata
echo "$RELEASE_REF" > "${DEPLOY_DIR}/.release_ref"

echo -e "${GREEN}================================================================================${NC}"
echo -e "${GREEN}   Release assets synced cleanly for ref '${RELEASE_REF}' to ${DEPLOY_DIR}.     ${NC}"
echo -e "${GREEN}   Local .env and SSL certificates were preserved and untouched.                ${NC}"
echo -e "${GREEN}================================================================================${NC}"
