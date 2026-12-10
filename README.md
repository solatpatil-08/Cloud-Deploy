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
* Production multi-stage `Dockerfile` (`maven:3.9-eclipse-temurin-21-alpine` $\to$ `eclipse-temurin:21-jre-alpine`).
* Hardened execution under unprivileged `appuser:appgroup`.
* `compose.yaml` (local dev) and `compose.prod.yaml` (ECR image deployment with data preservation).

### Phase 4: Nginx Reverse Proxy & Security Perimeter
* Front-facing reverse proxy exposing ports 80/443.
* Strict rate limiting (5 req/s on auth, 20 req/s on API).
* Public access to `/actuator/*` strictly blocked with HTTP 403 Forbidden.
* Internal health probe mapped to `/health`.
* Modern TLSv1.2 & TLSv1.3 configuration snippets ready for SSL certificate activation.

### Phase 5: Observability Stack (Prometheus, Grafana & Node Exporter)
* **Prometheus:** 10s scraping of Spring Boot Actuator, 15s of Node Exporter, 15-day persistent retention.
* **Grafana:** Automated datasource and dashboard provisioning.
* **16 Monitoring Panels:** Application uptime, request rates, HTTP status codes, latency, JVM heap/CPU/threads, GC pause time, EC2 host CPU, memory, disk, and load.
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
# 1. Clone repository
git clone https://github.com/solatpatil-08/Cloud-Deploy.git
cd Cloud-Deploy

# 2. Setup environment variables (never commit .env!)
cp .env.example .env
# Populate DB_PASSWORD, JWT_SECRET, GRAFANA_ADMIN_PASSWORD, AWS_REGION, AWS_LOGS_REGION in .env

# 3. Start containers
docker compose up -d

# 4. Generate sample traffic
bash scripts/generate-traffic.sh 15        # Linux/macOS
.\scripts\generate-traffic.ps1 -Cycles 15  # Windows PowerShell

# 5. Access Grafana Dashboards
# URL: http://localhost:3000
# Credentials: GRAFANA_ADMIN_USER / GRAFANA_ADMIN_PASSWORD from your .env
```
