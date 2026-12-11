# CloudDeploy – AWS-Based Containerized Application Deployment with CI/CD

CloudDeploy is an industry-grade deployment platform featuring a containerized Spring Boot 4 / Java 21 REST API deployed to AWS EC2 with zero-SSH (AWS Systems Manager) administration and full observability integration.

---

## 🛠️ Technology Stack
* **Language & Runtime:** Java 21 LTS
* **Framework:** Spring Boot 4.2.0 (Spring Framework 7.1, Jakarta EE 11, Jackson 3)
* **Build Tool:** Maven
* **Database & Migrations:** PostgreSQL 16, Flyway (`spring-boot-starter-flyway`)
* **Security:** Spring Security 7.2, JWT Authentication (HMAC-SHA256 via JJWT 0.12), BCrypt
* **Reverse Proxy:** Nginx 1.27 (Rate limiting, security headers, SSL-ready)
* **Containerization:** Docker (Multi-stage build, non-root user), Docker Compose
* **Observability:** Prometheus 2.53, Grafana 11.1, Node Exporter, Micrometer, Structured JSON Logback
* **Cloud Infrastructure (Upcoming Phases):** AWS EC2, AWS ECR, AWS Systems Manager (SSM), AWS IAM (OIDC)
* **CI/CD (Upcoming Phases):** GitHub Actions with automated rollback

---

## 🚀 Phases Implemented

### Phase 1: Architecture & Technical Alignment
* Comprehensive system, component, and deployment architecture design.
* Zero-SSH security model utilizing AWS Systems Manager.
* Forward-compatible Spring Boot and Java 21 baseline.

### Phase 2: CloudDeploy Task Manager REST API
* Stateless JWT authentication (`/api/v1/auth/register`, `/api/v1/auth/login`).
* User-specific task ownership and isolation (`/api/v1/tasks`).
* Dynamic filtering (status, priority, search), pagination, and sorting.
* Flyway migrations with database indexes.

### Phase 3: Containerization & Compose Orchestration
* Single canonical multi-stage root [`Dockerfile`](Dockerfile) (`maven:3.9-eclipse-temurin-21-alpine` -> `eclipse-temurin:21-jre-alpine`).
* Canonical Maven project under `backend/` with Maven Wrapper (`backend/mvnw`, `backend/mvnw.cmd`).
* Hardened execution under unprivileged `appuser:appgroup`.
* `compose.yaml` (local dev), `compose.prod.yaml` (2 GiB EC2 tuned ECR rollout), and `compose.prod.low-mem.yaml` (override).

### Phase 4: Nginx Reverse Proxy & Security Perimeter
* Front-facing reverse proxy exposing HTTP port 80 (port 443 disabled in Compose until valid CA-signed TLS certificates are provisioned).
* Strict rate limiting (5 req/s on auth, 20 req/s on API) and explicit externalized `CORS_ALLOWED_ORIGINS`.
* Public access to `/actuator/*` strictly blocked with HTTP 403 Forbidden; internal health probe mapped to `/health`.
* Modern TLSv1.2 & TLSv1.3 configuration snippets ready in `docker/nginx/snippets/ssl-params.conf` (never use self-signed certs in production).

### Phase 5: Observability Stack (Prometheus, Grafana & Node Exporter)
* **Prometheus:** 10s scraping of Spring Boot Actuator (`http_server_requests_seconds_bucket` histograms), 15s of Node Exporter, optional 30s cAdvisor (`container-monitoring` profile).
* **Grafana:** Automated datasource & dashboard provisioning (`uid: clouddeploy-observability`) with 95th-percentile latency (`histogram_quantile`), JVM, and host panels.
* **Security Posture:** Ports bound to loopback `127.0.0.1` (no public exposure); secure access via AWS SSM port forwarding.

---

## 📡 API Endpoints

### Authentication
* `POST /api/v1/auth/register` - Create a new user account
* `POST /api/v1/auth/login` - Authenticate and retrieve JWT Bearer token

### Tasks (`Authorization: Bearer <token>`)
* `POST /api/v1/tasks` - Create a new task
* `GET /api/v1/tasks` - List user tasks (supports `status`, `priority`, `search`, `page`, `size`, `sortBy`, `sortDir`)
* `GET /api/v1/tasks/{id}` - Retrieve task details by ID
* `PUT /api/v1/tasks/{id}` - Update task details
* `PATCH /api/v1/tasks/{id}/status` - Update task status
* `DELETE /api/v1/tasks/{id}` - Delete task

### Monitoring & Gateway Probes
* `GET /health` - Public health probe through Nginx
* `GET /actuator/prometheus` - Internal Prometheus metrics scrape endpoint

---

## 💻 Local Quickstart with Docker Compose

```bash
# 1. Run backend unit & integration tests with Maven Wrapper
cd backend
./mvnw clean verify        # Linux/macOS
.\mvnw.cmd clean verify    # Windows PowerShell
cd ..

# 2. Verify local Docker Compose stack (automatically generates random .env secrets if missing)
bash scripts/verify-local-compose.sh       # Linux/macOS
.\scripts\verify-local-compose.ps1         # Windows PowerShell

# 3. Optional: Enable cAdvisor Docker container metrics (+128 MiB limit, disabled in low-mem mode)
# COMPOSE_PROFILES=monitoring,container-monitoring docker compose up -d

# 4. Generate sample traffic & validate monitoring
bash scripts/generate-traffic.sh 15        # Linux/macOS
.\scripts\generate-traffic.ps1 -Cycles 15  # Windows PowerShell

# 5. Access Grafana Dashboards
# URL: http://localhost:3000
# Credentials: GRAFANA_ADMIN_USER / GRAFANA_ADMIN_PASSWORD from your untracked .env
```

---

## HTTPS / TLS Activation (Production)

Host port `443` is intentionally disabled in `compose.yaml` and `compose.prod.yaml` until valid CA-signed certificates (e.g., Let's Encrypt / Certbot) are provisioned:

1. Obtain valid certificates (`fullchain.pem`, `privkey.pem`) under `docker/nginx/ssl/` (**never** use `generate-self-signed.sh` certificates for production).
2. Uncomment the `server { listen 443 ssl; ... }` block in [`docker/nginx/conf.d/app.conf`](docker/nginx/conf.d/app.conf).
3. Uncomment `- "${HTTPS_PORT:-443}:443"` in [`compose.prod.yaml`](compose.prod.yaml) and reload Nginx.

---

## Credential Hygiene & Rotation Policy

If any environment ever used earlier placeholder passwords or JWT hex strings committed in pre-remediation Git history (`23fc5a7`, `4c2e1fc`, `9b7c1e1`, `67ed27c`, `0eadaed`), treat them as compromised:
1. Rotate `/clouddeploy/prod/DB_PASSWORD` (update PostgreSQL role + SSM SecureString), `/clouddeploy/prod/JWT_SECRET` (`openssl rand -hex 32`), and `/clouddeploy/prod/GRAFANA_ADMIN_PASSWORD` in SSM Parameter Store.
2. Re-sync EC2 runtime secrets via `scripts/fetch-ssm-secrets.sh` and recreate containers.
