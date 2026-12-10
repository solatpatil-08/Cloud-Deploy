#!/usr/bin/env bash
# ==============================================================================
# CloudDeploy - EC2 Host Bootstrap Automation Script
# Target OS: Amazon Linux 2023 (AL2023)
#
# Tasks:
# 1. Resolve region and AWS account metadata (no hardcoded region defaults)
# 2. Install Docker, Git, jq, and core system utilities
# 3. Pin Docker Compose v2.32.4 with SHA256 checksum verification
# 4. Enable and start Docker daemon at boot & add ec2-user to docker group
# 5. Ensure amazon-ssm-agent is active
# 6. Create /opt/clouddeploy, application, and monitoring directories
# 7. Configure required permissions and write host metadata
# 8. Verify Docker and Docker Compose installation
# ==============================================================================

set -euo pipefail

mkdir -p /var/log
exec > >(tee -a /var/log/clouddeploy-bootstrap.log) 2>&1

COMPOSE_VERSION="v2.32.4"
COMPOSE_SHA256="ed1917fb54db184192ea9d0717bcd59e3662ea79db48bff36d3475516c480a6b"
DEPLOY_DIR="${DEPLOY_DIR:-/opt/clouddeploy}"
ECR_REPOSITORY="${ECR_REPOSITORY:-clouddeploy-task-api}"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Ensure execution as root or sudo
if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}Error: This script must be executed as root or with sudo.${NC}" >&2
    exit 1
fi

# Resolve AWS_REGION (Explicit env -> EC2 IMDSv2 placement region -> fail)
AWS_REGION="${AWS_REGION:-}"
if [ -z "$AWS_REGION" ]; then
    IMDS_TOKEN=$(curl -sf -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
    if [ -n "$IMDS_TOKEN" ]; then
        AWS_REGION=$(curl -sf -m 2 -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" \
            "http://169.254.169.254/latest/meta-data/placement/region" 2>/dev/null || true)
    fi
fi

if [ -z "$AWS_REGION" ]; then
    echo -e "${RED}Error: AWS_REGION must be set or discoverable via EC2 IMDSv2.${NC}" >&2
    echo -e "${RED}Example: AWS_REGION=<your-assigned-region> bash bootstrap-ec2.sh${NC}" >&2
    exit 1
fi

AWS_LOGS_REGION="${AWS_LOGS_REGION:-${AWS_REGION}}"
AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-}"
if [ -z "$AWS_ACCOUNT_ID" ] && command -v aws >/dev/null 2>&1; then
    AWS_ACCOUNT_ID=$(aws sts get-caller-identity --region "$AWS_REGION" --query "Account" --output text 2>/dev/null || true)
fi

if [ -n "$AWS_ACCOUNT_ID" ]; then
    ECR_REGISTRY="${ECR_REGISTRY:-${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com}"
else
    ECR_REGISTRY="${ECR_REGISTRY:-}"
fi

echo -e "${CYAN}================================================================================${NC}"
echo -e "${CYAN}     CloudDeploy EC2 Host Bootstrap: Amazon Linux 2023                          ${NC}"
echo -e "${CYAN}     AWS_REGION: ${AWS_REGION} | AWS_LOGS_REGION: ${AWS_LOGS_REGION}            ${NC}"
echo -e "${CYAN}     Timestamp: $(date -u +'%Y-%m-%dT%H:%M:%SZ')                                ${NC}"
echo -e "${CYAN}================================================================================${NC}"

# 1. Update system packages
echo -e "\n${YELLOW}[1/8] Updating system packages...${NC}"
dnf update -y

# 2. Install Docker, Git, jq, and dependencies
echo -e "\n${YELLOW}[2/8] Installing Docker, Git, jq, and dependencies...${NC}"
dnf install -y docker git jq libxcrypt-compat curl

# 3. Pin Docker Compose v2 with SHA256 checksum verification
echo -e "\n${YELLOW}[3/8] Installing Docker Compose ${COMPOSE_VERSION} with SHA256 verification...${NC}"
DOCKER_PLUGIN_DIR="/usr/local/lib/docker/cli-plugins"
mkdir -p "$DOCKER_PLUGIN_DIR"
COMPOSE_BIN="${DOCKER_PLUGIN_DIR}/docker-compose"
COMPOSE_URL="https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-x86_64"

curl -fsSL "$COMPOSE_URL" -o "$COMPOSE_BIN"
echo "${COMPOSE_SHA256}  ${COMPOSE_BIN}" | sha256sum -c -
chmod +x "$COMPOSE_BIN"
ln -sf "$COMPOSE_BIN" /usr/local/bin/docker-compose

# 4. Enable and start Docker service
echo -e "\n${YELLOW}[4/8] Configuring and starting Docker service...${NC}"
systemctl daemon-reload
systemctl enable --now docker

if id -u ec2-user >/dev/null 2>&1; then
    usermod -aG docker ec2-user
    echo -e "  ${GREEN}Added ec2-user to docker group.${NC}"
fi

# 5. Ensure Amazon SSM Agent is active
echo -e "\n${YELLOW}[5/8] Ensuring AWS Systems Manager (amazon-ssm-agent) is running...${NC}"
systemctl enable --now amazon-ssm-agent
SSM_STATUS=$(systemctl is-active amazon-ssm-agent || echo "inactive")
echo -e "  SSM Agent status: ${GREEN}${SSM_STATUS}${NC}"

# 6. Create /opt/clouddeploy and deployment subdirectories
echo -e "\n${YELLOW}[6/8] Preparing deployment directories at ${DEPLOY_DIR}...${NC}"
mkdir -p "${DEPLOY_DIR}/scripts"
mkdir -p "${DEPLOY_DIR}/logs"
mkdir -p "${DEPLOY_DIR}/docker/nginx/conf.d"
mkdir -p "${DEPLOY_DIR}/docker/nginx/snippets"
mkdir -p "${DEPLOY_DIR}/docker/nginx/ssl"
mkdir -p "${DEPLOY_DIR}/docker/prometheus"
mkdir -p "${DEPLOY_DIR}/docker/grafana/provisioning/datasources"
mkdir -p "${DEPLOY_DIR}/docker/grafana/provisioning/dashboards"
mkdir -p "${DEPLOY_DIR}/docker/grafana/dashboards"

# 7. Configure required permissions
echo -e "\n${YELLOW}[7/8] Configuring filesystem permissions...${NC}"
if id -u ec2-user >/dev/null 2>&1; then
    chown -R ec2-user:ec2-user "${DEPLOY_DIR}"
fi
chmod 755 "${DEPLOY_DIR}"
chmod 750 "${DEPLOY_DIR}/logs"

# 8. Verify Docker installation
echo -e "\n${YELLOW}[8/8] Verifying Docker and Docker Compose installation...${NC}"
DOCKER_VER=$(docker --version)
COMPOSE_VER=$(docker compose version)

echo -e "  Docker:         ${GREEN}${DOCKER_VER}${NC}"
echo -e "  Docker Compose: ${GREEN}${COMPOSE_VER}${NC}"

docker info >/dev/null 2>&1
echo -e "  Docker Daemon:  ${GREEN}Active & Responsive${NC}"

# Record non-secret host bootstrap metadata
cat <<EOF > "${DEPLOY_DIR}/BOOTSTRAP_COMPLETE"
CloudDeploy Host Bootstrap Completed Successfully.
Timestamp: $(date -u +'%Y-%m-%dT%H:%M:%SZ')
AWS_REGION: ${AWS_REGION}
AWS_LOGS_REGION: ${AWS_LOGS_REGION}
AWS_ACCOUNT_ID: ${AWS_ACCOUNT_ID:-unresolved}
ECR_REPOSITORY: ${ECR_REPOSITORY}
ECR_REGISTRY: ${ECR_REGISTRY:-unresolved}
Docker Version: ${DOCKER_VER}
Docker Compose Version: ${COMPOSE_VER}
SSM Agent Status: ${SSM_STATUS}
EOF

if id -u ec2-user >/dev/null 2>&1; then
    chown ec2-user:ec2-user "${DEPLOY_DIR}/BOOTSTRAP_COMPLETE"
fi

echo -e "\n${GREEN}================================================================================${NC}"
echo -e "${GREEN}     EC2 Host Bootstrap Complete! Server is ready for asset sync & SSM setup.   ${NC}"
echo -e "${GREEN}================================================================================${NC}"
