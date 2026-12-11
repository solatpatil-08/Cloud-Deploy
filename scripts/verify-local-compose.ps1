# ==============================================================================
# CloudDeploy - Local Docker Compose Verification Script (PowerShell)
# - Never overwrites an existing .env file
# - Generates cryptographically random local secrets if .env is absent
# - Validates required environment variables without printing secret values
# ==============================================================================

$ErrorActionPreference = "Stop"

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "      CloudDeploy Phase 3: Docker & Compose Verification       " -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

function New-RandomSecretString([int]$ByteLength = 24) {
    $bytes = New-Object byte[] $ByteLength
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return ([Convert]::ToBase64String($bytes) -replace '[^a-zA-Z0-9]', '').Substring(0, [Math]::Min(24, $ByteLength))
}

function New-RandomHex64() {
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return -join ($bytes | ForEach-Object { $_.ToString("x2") })
}

# 1. Safe local environment file check (never overwrite existing .env)
if (-not (Test-Path .env)) {
    if (-not (Test-Path .env.example)) {
        Write-Host "[ERROR] Neither .env nor .env.example exists." -ForegroundColor Red
        exit 1
    }

    Write-Host "[INFO] .env not found. Generating local development .env with random secrets..." -ForegroundColor Yellow
    $localDbPass = New-RandomSecretString 24
    $localJwtSecret = New-RandomHex64
    $localGrafanaPass = New-RandomSecretString 24

    $envContent = @"
# Local Development Environment (Auto-generated - DO NOT COMMIT)
SPRING_PROFILES_ACTIVE=prod
AWS_REGION=local-dev
AWS_LOGS_REGION=local-dev
AWS_ACCOUNT_ID=000000000000
ECR_REPOSITORY=clouddeploy-task-api
ECR_REGISTRY=local
IMAGE_TAG=local
INSTANCE_ID=local-dev
COMPOSE_PROFILES=monitoring
LOW_MEMORY_MODE=false
CORS_ALLOWED_ORIGINS=http://localhost:3000,http://localhost:5173,http://localhost:8080
DB_NAME=clouddeploy_db
DB_USERNAME=clouddeploy_user
DB_PASSWORD=$localDbPass
JWT_SECRET=$localJwtSecret
JWT_EXPIRATION_MS=86400000
HTTP_PORT=80
HTTPS_PORT=443
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD=$localGrafanaPass
"@
    Set-Content -Path .env -Value $envContent -Encoding UTF8
    $localDbPass = $null; $localJwtSecret = $null; $localGrafanaPass = $null
    Write-Host "[INFO] Generated .env securely (secret values redacted)." -ForegroundColor Green
} else {
    Write-Host "[INFO] Using existing .env (preserved untouched)." -ForegroundColor Green
}

# Validate required variables without displaying secrets
$envMap = @{}
Get-Content .env | ForEach-Object {
    if ($_ -match '^\s*([^#=\s]+)\s*=(.*)$') {
        $envMap[$matches[1]] = $matches[2].Trim().Trim('"')
    }
}

foreach ($required in @("DB_PASSWORD", "JWT_SECRET", "GRAFANA_ADMIN_PASSWORD")) {
    if (-not $envMap.ContainsKey($required) -or [string]::IsNullOrWhiteSpace($envMap[$required])) {
        Write-Host "[ERROR] Missing or empty required variable '$required' in .env." -ForegroundColor Red
        Write-Host "Populate '$required' in .env or remove incomplete .env so this script can generate fresh local defaults." -ForegroundColor Yellow
        exit 1
    }
}

if ($envMap["JWT_SECRET"].Length -lt 32) {
    Write-Host "[ERROR] JWT_SECRET in .env must be at least 32 characters long for HS256 security." -ForegroundColor Red
    exit 1
}
$envMap.Clear()

# 2. Build Docker containers
Write-Host "`n[1/6] Building Spring Boot application image..." -ForegroundColor Yellow
docker compose build --no-cache app
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# 3. Start services
Write-Host "`n[2/6] Starting PostgreSQL, Application, and Nginx..." -ForegroundColor Yellow
docker compose up -d
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# 4. Wait for health checks
Write-Host "`n[3/6] Waiting for service health checks to pass..." -ForegroundColor Yellow
$maxRetries = 18
$count = 0
$healthy = $false

while ($count -lt $maxRetries) {
    $appStatus = docker inspect --format='{{json .State.Health.Status}}' clouddeploy-app 2>$null
    $dbStatus = docker inspect --format='{{json .State.Health.Status}}' clouddeploy-postgres 2>$null
    $nginxStatus = docker inspect --format='{{json .State.Health.Status}}' clouddeploy-nginx 2>$null

    Write-Host "Attempt ($($count+1)/$maxRetries) - postgres: $dbStatus | app: $appStatus | nginx: $nginxStatus"

    if ($appStatus -eq '"healthy"' -and $dbStatus -eq '"healthy"' -and $nginxStatus -eq '"healthy"') {
        $healthy = $true
        break
    }

    Start-Sleep -Seconds 5
    $count++
}

if (-not $healthy) {
    Write-Host "`n[ERROR] Services failed to reach healthy state within timeout!" -ForegroundColor Red
    docker compose logs
    exit 1
}

Write-Host "`n[SUCCESS] All containers are healthy!" -ForegroundColor Green

# 5. Check Health Endpoint via Nginx (/health)
Write-Host "`n[4/6] Querying /health via Nginx..." -ForegroundColor Yellow
try {
    $health = Invoke-RestMethod -Uri "http://localhost/health" -Method Get
    Write-Host "Health Status: $($health.status)" -ForegroundColor Green
} catch {
    Write-Host "[ERROR] Failed to query /health endpoint: $_" -ForegroundColor Red
    exit 1
}

# 6. Check Auth Endpoint
Write-Host "`n[5/6] Testing API user registration through Nginx..." -ForegroundColor Yellow
$randSuffix = Get-Random -Minimum 1000 -Maximum 9999
$body = @{
    username = "ps_test_$randSuffix"
    email = "ps_test_$randSuffix@example.com"
    password = "LocalVerifyPass123!"
} | ConvertTo-Json

try {
    $res = Invoke-RestMethod -Uri "http://localhost/api/v1/auth/register" -Method Post -Body $body -ContentType "application/json"
    if ([string]::IsNullOrWhiteSpace($res.token)) {
        throw "Empty token returned"
    }
    Write-Host "[SUCCESS] User created and JWT token returned!" -ForegroundColor Green
} catch {
    Write-Host "[ERROR] Registration failed: $_" -ForegroundColor Red
    exit 1
}

Write-Host "`n[6/6] Docker Compose Services:" -ForegroundColor Yellow
docker compose ps

Write-Host "`n================================================================" -ForegroundColor Green
Write-Host "      Local Compose Verification PASSED! Stack is operational.  " -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
