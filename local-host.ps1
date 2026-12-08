<#
.SYNOPSIS
Host the full Sukoon @ NITSRI stack locally bound to 0.0.0.0 (Docker or Native).

.DESCRIPTION
Runs the complete Sukoon @ NITSRI stack on the local machine bound to 0.0.0.0
so both localhost and LAN devices can connect without repeated VM Docker builds:

- Auto mode (default): uses Docker Compose if Docker CLI and daemon are active;
  otherwise automatically falls back to Native mode using local PostgreSQL,
  Redis, Python virtualenv (Daphne + Celery), and Node (SPA builds + gateway).
- Docker mode (-Mode Docker): runs the full Compose stack with LiveKit.
- Native mode (-Mode Native): runs Daphne, Celery (-P solo), static/watch SPAs,
  and a unified Node HTTP+WebSocket reverse proxy on 0.0.0.0:<Port>.

All generated runtime config, PID files, and logs live under ./data/local/
(already gitignored).

.EXAMPLE
.\local-host.ps1
Auto-detects Docker vs Native and hosts on http://0.0.0.0:8090.

.EXAMPLE
.\local-host.ps1 -NoBuild
Skips rebuilding Docker images or Angular production bundles.

.EXAMPLE
.\local-host.ps1 -Mode Native -Watch
Runs natively with Angular watch builds updating dist/www on file changes.

.EXAMPLE
.\local-host.ps1 -Mode Native -LiveKitUrl https://lk.campus-nexus.online -LiveKitApiKey <key> -LiveKitApiSecret <secret>
Runs natively while pointing WebRTC calls at an external/VM LiveKit server.

.EXAMPLE
.\local-host.ps1 -Down
Stops whichever local stack (Docker and/or Native) is running.
#>
[CmdletBinding()]
param(
    [int]$Port = 8090,
    [int]$BackendPort = 8200,
    [string]$BindIp = "",
    [ValidateSet("Auto", "Docker", "Native")]
    [string]$Mode = "Auto",
    [string]$LiveKitUrl = "",
    [string]$LiveKitApiKey = "",
    [string]$LiveKitApiSecret = "",
    [switch]$NoBuild,
    [switch]$Watch,
    [switch]$SkipSeed,
    [switch]$Down,
    [switch]$ResetData,
    [switch]$Logs
)

$ErrorActionPreference = "Stop"
$RepoRoot = $PSScriptRoot
Set-Location $RepoRoot

$ProjectName = "sukoon-local"
$LocalDir = Join-Path $RepoRoot "data\local"
$LogsDir = Join-Path $LocalDir "logs"
$PidFile = Join-Path $LocalDir "native.pids.json"
$GatewayScript = Join-Path $LocalDir "native-gateway.mjs"
$EnvFile = Join-Path $LocalDir ".env.local"
$OverrideFile = Join-Path $LocalDir "docker-compose.local.yml"
$LiveKitFile = Join-Path $LocalDir "livekit.local.yaml"

function Write-Info([string]$msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "[ OK ] $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Write-Err([string]$msg)  { Write-Host "[ERR ] $msg" -ForegroundColor Red }

function Test-DockerAvailable {
    $dockerCmd = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $dockerCmd) { return $false }
    $null = & docker info 2>&1
    if ($LASTEXITCODE -ne 0) { return $false }
    $null = & docker compose version 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Get-PrimaryLanIp {
    try {
        $candidates = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
            $_.IPAddress -ne "127.0.0.1" -and
            $_.IPAddress -notlike "169.254.*" -and
            $_.InterfaceAlias -notmatch "vEthernet|Loopback|Docker|WSL" -and
            $_.AddressState -eq "Preferred"
        }
        $selected = $candidates | Sort-Object InterfaceMetric | Select-Object -First 1 -ExpandProperty IPAddress
        if ($selected) { return $selected }
    } catch {
    }
    return "127.0.0.1"
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

function Test-TcpPort([string]$HostName, [int]$TargetPort) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($HostName, $TargetPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(800, $false)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Stop-NativeProcesses {
    if (-not (Test-Path $PidFile)) {
        return $false
    }
    $stoppedAny = $false
    try {
        $entries = Get-Content $PidFile -Raw | ConvertFrom-Json
        foreach ($entry in $entries) {
            if ($entry.pid) {
                $proc = Get-Process -Id ([int]$entry.pid) -ErrorAction SilentlyContinue
                if ($proc) {
                    Write-Info "Stopping $($entry.name) (PID $($entry.pid))..."
                    Stop-Process -Id ([int]$entry.pid) -Force -ErrorAction SilentlyContinue
                    $stoppedAny = $true
                }
            }
        }
    } catch {
    }
    Remove-Item -Force -ErrorAction SilentlyContinue $PidFile
    return $stoppedAny
}

function Ensure-LocalFiles([int]$GatewayPort, [string]$HostIp) {
    New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot "data\uploads") | Out-Null
    New-Item -ItemType Directory -Force -Path $LocalDir | Out-Null
    New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null

    $baseHost = if ($HostIp -and $HostIp -ne "0.0.0.0") { $HostIp } else { "127.0.0.1" }
    $csrfOrigins = @(
        "http://localhost:$GatewayPort",
        "http://127.0.0.1:$GatewayPort",
        "http://0.0.0.0:$GatewayPort",
        "http://localhost:$BackendPort",
        "http://127.0.0.1:$BackendPort"
    )
    if ($baseHost -ne "127.0.0.1") {
        $csrfOrigins += "http://${baseHost}:$GatewayPort"
        $csrfOrigins += "http://${baseHost}:$BackendPort"
    }
    $csrfLine = ($csrfOrigins | Select-Object -Unique) -join ","

    $lkUrl = if ($LiveKitUrl) { $LiveKitUrl } else { "http://${baseHost}:7880" }
    $lkKey = if ($LiveKitApiKey) { $LiveKitApiKey } else { "devkey" }
    $lkSecret = if ($LiveKitApiSecret) { $LiveKitApiSecret } else { "devsecret-change-in-production-32chars" }

    $envContent = @"
# Auto-generated by local-host.ps1 (gitignored under data/local/)
GATEWAY_PORT=$GatewayPort
PATIENT_PORT=8081
PRACTITIONER_PORT=8080
ADMIN_PORT=8082

DJANGOSECRET_KEY=sukoon-local-dev-secret-key-not-for-prod
DEBUG=False
ALLOWED_HOSTS=*
CSRF_TRUSTED_ORIGINS=$csrfLine
DEFAULT_TIME_ZONE=Asia/Kolkata

DATABASE_NAME=hcw
DATABASE_USER=hcw
DATABASE_PASSWORD=hcw

TENANT_SCHEMA=sukoon
TENANT_NAME=Sukoon @ NITSRI (Local)
TENANT_PRIMARY_DOMAIN=localhost
BACKEND_BASE_URL=http://${baseHost}:$GatewayPort
PATIENT_BASE_URL=http://${baseHost}:$GatewayPort/student
PRACTITIONER_BASE_URL=http://${baseHost}:$GatewayPort/counsellor

LIVEKIT_URL=$lkUrl
LIVEKIT_API_KEY=$lkKey
LIVEKIT_API_SECRET=$lkSecret

SUPERUSER_EMAIL=admin@example.com
SUPERUSER_PASSWORD=Test1234
"@
    Write-Utf8NoBom $EnvFile $envContent

    $nodeIpBlock = ""
    if ($baseHost -ne "127.0.0.1") {
        $nodeIpBlock = "  node_ip: `"$baseHost`"`n"
    }
    $livekitContent = @"
port: 7880
bind_addresses:
  - "0.0.0.0"

rtc:
  tcp_port: 7881
  udp_port: 7882
  use_external_ip: false
${nodeIpBlock}
redis:
  address: redis:6379
  db: 1

turn:
  enabled: true
  udp_port: 3478
  relay_range_start: 30000
  relay_range_end: 30100

logging:
  level: info
"@
    Write-Utf8NoBom $LiveKitFile $livekitContent

    $overrideContent = @"
services:
  admin:
    ports: !override
      - "0.0.0.0:`${ADMIN_PORT:-8082}:8080"

  patient:
    ports: !override
      - "0.0.0.0:`${PATIENT_PORT:-8081}:8081"

  practitioner:
    ports: !override
      - "0.0.0.0:`${PRACTITIONER_PORT:-8080}:8080"

  gateway:
    ports: !override
      - "0.0.0.0:`${GATEWAY_PORT:-8090}:80"

  livekit:
    command: --config /etc/livekit.local.yaml
    volumes:
      - ./data/local/livekit.local.yaml:/etc/livekit.local.yaml:ro
    ports: !override
      - "0.0.0.0:7880:7880"
      - "0.0.0.0:7881:7881"
      - "0.0.0.0:7882:7882/udp"
      - "0.0.0.0:3478:3478/udp"
      - "0.0.0.0:30000-30100:30000-30100/udp"
"@
    Write-Utf8NoBom $OverrideFile $overrideContent

    $gatewayJs = @'
import http from "node:http";
import net from "node:net";
import fs from "node:fs";
import path from "node:path";

const PORT = Number(process.env.GATEWAY_PORT || 8090);
const BACKEND_HOST = "127.0.0.1";
const BACKEND_PORT = Number(process.env.BACKEND_PORT || 8200);
const REPO_ROOT = process.env.REPO_ROOT;

const PORTAL_DIR = path.join(REPO_ROOT, "portal");
const STUDENT_DIR = path.join(REPO_ROOT, "patient", "www");
const COUNSELLOR_DIR = path.join(REPO_ROOT, "practitioner", "dist", "practitioner", "browser");
const STATIC_DIR = path.join(REPO_ROOT, "backend", "statics");
const UPLOAD_DIR = path.join(REPO_ROOT, "backend", "uploads");

const MIME_TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".mjs": "application/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".ico": "image/x-icon",
  ".woff": "font/woff",
  ".woff2": "font/woff2",
  ".ttf": "font/ttf",
  ".webmanifest": "application/manifest+json",
};

function sendRedirect(res, location) {
  res.writeHead(301, { Location: location });
  res.end();
}

function sendFile(res, filePath, extraHeaders = {}) {
  const ext = path.extname(filePath).toLowerCase();
  const contentType = MIME_TYPES[ext] || "application/octet-stream";
  const headers = { "Content-Type": contentType, ...extraHeaders };
  if (ext === ".html" || path.basename(filePath) === "ngsw.json") {
    headers["Cache-Control"] = "no-store, no-cache, must-revalidate";
  }
  res.writeHead(200, headers);
  fs.createReadStream(filePath).pipe(res);
}

function resolveSafeFile(baseDir, relPath) {
  const cleanRel = decodeURIComponent(relPath).replace(/^\/+/, "");
  const fullPath = path.resolve(baseDir, cleanRel);
  const resolvedBase = path.resolve(baseDir);
  if (fullPath !== resolvedBase && !fullPath.startsWith(resolvedBase + path.sep)) {
    return null;
  }
  return fullPath;
}

function serveSpa(res, baseDir, subPath) {
  const target = resolveSafeFile(baseDir, subPath || "index.html");
  if (target && fs.existsSync(target) && fs.statSync(target).isFile()) {
    return sendFile(res, target);
  }
  const indexFile = path.join(baseDir, "index.html");
  if (fs.existsSync(indexFile)) {
    return sendFile(res, indexFile);
  }
  res.writeHead(404, { "Content-Type": "text/plain" });
  res.end("Frontend bundle not built yet.");
}

function proxyHttp(req, res) {
  const headers = { ...req.headers };
  const proto = req.headers["x-forwarded-proto"] || "http";
  headers["x-forwarded-proto"] = proto;
  headers["x-forwarded-host"] = req.headers.host || "";
  headers["x-real-ip"] = req.socket.remoteAddress || "";

  const proxyReq = http.request(
    {
      hostname: BACKEND_HOST,
      port: BACKEND_PORT,
      path: req.url,
      method: req.method,
      headers,
    },
    (proxyRes) => {
      res.writeHead(proxyRes.statusCode || 502, proxyRes.headers);
      proxyRes.pipe(res);
    }
  );
  proxyReq.on("error", (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { "Content-Type": "text/plain" });
    }
    res.end("Backend unavailable: " + err.message);
  });
  req.pipe(proxyReq);
}

const server = http.createServer((req, res) => {
  const urlObj = new URL(req.url || "/", "http://localhost");
  const pathname = urlObj.pathname;
  const search = urlObj.search || "";

  if (pathname === "/") {
    return sendFile(res, path.join(PORTAL_DIR, "index.html"));
  }
  if (pathname === "/favicon.ico") {
    const icon = path.join(COUNSELLOR_DIR, "favicon.ico");
    if (fs.existsSync(icon)) return sendFile(res, icon);
  }
  if (pathname === "/anonymous" || pathname.startsWith("/anonymous/")) {
    return sendRedirect(res, `/student/anonymous${search}`);
  }
  if (pathname === "/student") return sendRedirect(res, "/student/");
  if (pathname.startsWith("/student/")) {
    return serveSpa(res, STUDENT_DIR, pathname.slice("/student/".length));
  }
  if (pathname === "/counsellor") return sendRedirect(res, "/counsellor/");
  if (pathname.startsWith("/counsellor/")) {
    return serveSpa(res, COUNSELLOR_DIR, pathname.slice("/counsellor/".length));
  }
  if (pathname === "/patient") return sendRedirect(res, "/student/");
  if (pathname.startsWith("/patient/")) {
    return sendRedirect(res, `/student/${pathname.slice("/patient/".length)}${search}`);
  }
  if (pathname === "/practitioner") return sendRedirect(res, "/counsellor/");
  if (pathname.startsWith("/practitioner/")) {
    return sendRedirect(res, `/counsellor/${pathname.slice("/practitioner/".length)}${search}`);
  }
  if (pathname === "/admin") return sendRedirect(res, "/en/admin/");
  if (pathname.startsWith("/admin/")) {
    return sendRedirect(res, `/en/admin/${pathname.slice("/admin/".length)}${search}`);
  }
  if (pathname.startsWith("/static/")) {
    const f = resolveSafeFile(STATIC_DIR, pathname.slice("/static/".length));
    if (f && fs.existsSync(f) && fs.statSync(f).isFile()) return sendFile(res, f);
  }
  if (pathname.startsWith("/upload/")) {
    const f = resolveSafeFile(UPLOAD_DIR, pathname.slice("/upload/".length));
    if (f && fs.existsSync(f) && fs.statSync(f).isFile()) return sendFile(res, f);
  }
  if (/^\/(api|ws|en|i18n|accounts|upload|static)\b/.test(pathname)) {
    return proxyHttp(req, res);
  }
  res.writeHead(404, { "Content-Type": "text/plain" });
  res.end("Not found");
});

server.on("upgrade", (req, socket, head) => {
  const upstream = net.connect(BACKEND_PORT, BACKEND_HOST, () => {
    let raw = `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n`;
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      raw += `${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}\r\n`;
    }
    raw += "\r\n";
    upstream.write(raw);
    if (head && head.length > 0) upstream.write(head);
    socket.pipe(upstream);
    upstream.pipe(socket);
  });
  upstream.on("error", () => socket.destroy());
  socket.on("error", () => upstream.destroy());
});

server.listen(PORT, "0.0.0.0", () => {
  console.log(`Sukoon local native gateway listening on http://0.0.0.0:${PORT}`);
});
'@
    Write-Utf8NoBom $GatewayScript $gatewayJs
}

function Invoke-Compose([string[]]$ComposeArgs) {
    $allArgs = @(
        "compose",
        "-p", $ProjectName,
        "--env-file", $EnvFile,
        "-f", (Join-Path $RepoRoot "docker-compose.yml"),
        "-f", $OverrideFile
    ) + $ComposeArgs
    & docker @allArgs
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose failed with exit code $LASTEXITCODE (args: $($ComposeArgs -join ' '))"
    }
}

function Get-SeedScript([string]$HostIp, [bool]$SeedDemoUsers) {
    $seedFlag = if ($SeedDemoUsers) { "1" } else { "0" }
    return @"
from datetime import time
from allauth.account.models import EmailAddress
from django_tenants.utils import schema_context
from tenants.models import Domain, Tenant
from django.contrib.auth import get_user_model
from consultations.models import BookingSlot

User = get_user_model()
tenant = Tenant.objects.filter(schema_name="sukoon").first() or Tenant.objects.exclude(schema_name="public").order_by("id").first()
if tenant is None:
    raise RuntimeError("No tenant found to attach local domains.")

hosts = ["localhost", "127.0.0.1", "0.0.0.0", "$HostIp"]
for h in dict.fromkeys(hosts):
    if h:
        Domain.objects.get_or_create(domain=h, defaults={"tenant": tenant, "is_primary": False})

if "$seedFlag" == "1":
    with schema_context(tenant.schema_name):
        counsellors = [
            ("ananya.sharma@nitsri.ac.in", "Ananya", "Sharma"),
            ("aarav.mehta@nitsri.ac.in", "Aarav", "Mehta"),
            ("kavita.kaul@nitsri.ac.in", "Kavita", "Kaul"),
        ]
        for email, first, last in counsellors:
            user, created = User.objects.get_or_create(
                email=email,
                defaults={
                    "first_name": first,
                    "last_name": last,
                    "job_title": "Campus Counsellor",
                    "is_practitioner": True,
                    "is_active": True,
                    "timezone": "Asia/Kolkata",
                    "communication_method": "email",
                },
            )
            if created:
                user.set_password("Test1234")
                user.save()
            elif not user.is_practitioner or not user.is_active:
                user.is_practitioner = True
                user.is_active = True
                user.save(update_fields=["is_practitioner", "is_active"])
            EmailAddress.objects.get_or_create(
                user=user,
                email=email,
                defaults={"verified": True, "primary": True},
            )
            if not BookingSlot.objects.filter(user=user).exists():
                BookingSlot.objects.create(
                    created_by=user,
                    user=user,
                    start_time=time(0, 0),
                    end_time=time(23, 59),
                    start_break=None,
                    end_break=None,
                    monday=True,
                    tuesday=True,
                    wednesday=True,
                    thursday=True,
                    friday=True,
                    saturday=True,
                    sunday=True,
                )

        student, s_created = User.objects.get_or_create(
            email="student1@nitsri.ac.in",
            defaults={
                "first_name": "Rohan",
                "last_name": "Verma",
                "is_practitioner": False,
                "is_active": True,
                "timezone": "Asia/Kolkata",
                "communication_method": "email",
            },
        )
        if s_created:
            student.set_password("Test1234")
            student.save()
        EmailAddress.objects.get_or_create(
            user=student,
            email="student1@nitsri.ac.in",
            defaults={"verified": True, "primary": True},
        )
print("Local domains and seed data ready for schema:", tenant.schema_name)
"@
}

function Find-PythonExe {
    $venvPy = Join-Path $RepoRoot "venv\Scripts\python.exe"
    if (Test-Path $venvPy) { return $venvPy }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "Python executable was not found (checked $venvPy and PATH)."
}

function Find-NodeExe {
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "Node.js ('node') was not found in PATH."
}

function Find-RedisExe {
    $cmd = Get-Command redis-server -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $wingetPkg = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Filter "redis-server.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    return $wingetPkg
}

function Find-LiveKitExe {
    $cmd = Get-Command livekit-server -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $localBin = Join-Path $LocalDir "livekit-server.exe"
    if (Test-Path $localBin) { return $localBin }
    return $null
}

function Import-DotEnvIfUnset([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    foreach ($line in (Get-Content $Path)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) { continue }
        $idx = $trimmed.IndexOf("=")
        if ($idx -lt 1) { continue }
        $key = $trimmed.Substring(0, $idx).Trim()
        $val = $trimmed.Substring($idx + 1).Trim().Trim('"').Trim("'")
        if (-not (Test-Path "Env:$key")) {
            Set-Item -Path "Env:$key" -Value $val
        }
    }
}

function Invoke-NativePython([string]$PyExe, [string[]]$ArgsList) {
    Push-Location (Join-Path $RepoRoot "backend")
    try {
        & $PyExe @ArgsList
        if ($LASTEXITCODE -ne 0) {
            throw "Python command failed ($($ArgsList -join ' ')) with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}

function Start-DockerMode([string]$HostIp) {
    Write-Info "Configuring Docker local stack (Gateway: 0.0.0.0:$Port, LAN IP: $HostIp)..."
    Ensure-LocalFiles -GatewayPort $Port -HostIp $HostIp

    if (-not $NoBuild) {
        Write-Info "Building Docker images locally (api, admin, patient, practitioner)..."
        Invoke-Compose @("build", "api", "admin", "patient", "practitioner")
    } else {
        Write-Info "Skipping Docker image build (-NoBuild)."
    }

    Write-Info "Starting PostgreSQL & Redis..."
    Invoke-Compose @("up", "-d", "db", "redis")

    Write-Info "Running database migrations & tenant bootstrap..."
    Invoke-Compose @("run", "--rm", "migrate")
    Invoke-Compose @("run", "--rm", "--no-deps", "provision")

    Write-Info "Starting all services (api, admin, celery, scheduler, livekit, patient, practitioner, gateway)..."
    Invoke-Compose @("up", "-d", "api", "admin", "celery", "scheduler", "livekit", "patient", "practitioner", "gateway")

    Write-Info "Waiting for API health check..."
    for ($i = 0; $i -lt 45; $i++) {
        $status = & docker inspect --format "{{.State.Health.Status}}" "$ProjectName-api-1" 2>$null
        if ($status -eq "healthy") { break }
        Start-Sleep -Seconds 2
    }

    Write-Info "Running sync_sukoon..."
    Invoke-Compose @("exec", "-T", "api", "python", "manage.py", "sync_sukoon")

    Write-Info "Registering local host domains & demo users..."
    $pySetup = Get-SeedScript -HostIp $HostIp -SeedDemoUsers (-not $SkipSeed)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pySetup))
    Invoke-Compose @("exec", "-T", "api", "sh", "-c", "echo $b64 | base64 -d | python manage.py shell")

    Write-Info "Restarting gateway..."
    Invoke-Compose @("restart", "gateway")

    Print-Summary -RunningMode "Docker" -HostIp $HostIp -LiveKitStatus "http://${HostIp}:7880 (local LiveKit container)"
}

function Start-NativeMode([string]$HostIp) {
    $pyExe = Find-PythonExe
    $nodeExe = Find-NodeExe
    $npmCmd = (Get-Command npm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    if (-not $npmCmd) { $npmCmd = "npm.cmd" }

    Write-Info "Starting in NATIVE fallback mode (Gateway: 0.0.0.0:$Port, Daphne: 0.0.0.0:$BackendPort, LAN IP: $HostIp)..."
    $null = Stop-NativeProcesses
    Ensure-LocalFiles -GatewayPort $Port -HostIp $HostIp

    # Check PostgreSQL
    if (-not (Test-TcpPort "127.0.0.1" 5432)) {
        $pgSvc = Get-Service -Name "*postgres*" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pgSvc -and $pgSvc.Status -ne "Running") {
            Write-Info "Starting PostgreSQL service ($($pgSvc.Name))..."
            Start-Service $pgSvc.Name
            Start-Sleep -Seconds 2
        }
    }
    if (-not (Test-TcpPort "127.0.0.1" 5432)) {
        throw "PostgreSQL is not reachable on 127.0.0.1:5432."
    }
    Write-Ok "PostgreSQL ready on 127.0.0.1:5432."

    $pids = @()

    # Ensure Redis is running
    if (-not (Test-TcpPort "127.0.0.1" 6379)) {
        $redisExe = Find-RedisExe
        if (-not $redisExe) {
            throw "Redis is not listening on 127.0.0.1:6379 and redis-server.exe was not found."
        }
        Write-Info "Starting Redis ($redisExe)..."
        $redisProc = Start-Process -FilePath $redisExe -WorkingDirectory $LocalDir -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "redis.out.log") -RedirectStandardError (Join-Path $LogsDir "redis.err.log") -PassThru
        $pids += @{ name = "redis"; pid = $redisProc.Id }
        for ($i = 0; $i -lt 15; $i++) {
            if (Test-TcpPort "127.0.0.1" 6379) { break }
            Start-Sleep -Milliseconds 300
        }
    }
    Write-Ok "Redis ready on 127.0.0.1:6379."

    # Build or verify Angular bundles unless -NoBuild
    $patientIndex = Join-Path $RepoRoot "patient\www\index.html"
    $practitionerIndex = Join-Path $RepoRoot "practitioner\dist\practitioner\browser\index.html"
    if (-not $NoBuild -or -not (Test-Path $patientIndex)) {
        Write-Info "Building Student (patient) production bundle..."
        Push-Location (Join-Path $RepoRoot "patient")
        try {
            & $npmCmd run build
            if ($LASTEXITCODE -ne 0) { throw "patient build failed." }
        } finally { Pop-Location }
    } else {
        Write-Info "Using existing Student bundle (-NoBuild)."
    }

    if (-not $NoBuild -or -not (Test-Path $practitionerIndex)) {
        Write-Info "Building Counsellor (practitioner) production bundle..."
        Push-Location (Join-Path $RepoRoot "practitioner")
        try {
            & $npmCmd run build
            if ($LASTEXITCODE -ne 0) { throw "practitioner build failed." }
        } finally { Pop-Location }
    } else {
        Write-Info "Using existing Counsellor bundle (-NoBuild)."
    }

    # Optional LiveKit native binary vs explicit URL
    $lkExe = Find-LiveKitExe
    $lkStatusText = ""
    if ($LiveKitUrl) {
        $env:LIVEKIT_URL = $LiveKitUrl
        if ($LiveKitApiKey) { $env:LIVEKIT_API_KEY = $LiveKitApiKey }
        if ($LiveKitApiSecret) { $env:LIVEKIT_API_SECRET = $LiveKitApiSecret }
        $lkStatusText = "$($env:LIVEKIT_URL) (external LiveKit)"
    } elseif ($lkExe) {
        if (-not (Test-TcpPort "127.0.0.1" 7880)) {
            Write-Info "Starting local livekit-server ($lkExe)..."
            $env:LIVEKIT_KEYS = "devkey: devsecret-change-in-production-32chars"
            $lkConfigNative = Join-Path $LocalDir "livekit.native.yaml"
            $lkYamlText = (Get-Content $LiveKitFile -Raw) -replace "address:\s*redis:6379", "address: 127.0.0.1:6379"
            Write-Utf8NoBom $lkConfigNative $lkYamlText
            $lkProc = Start-Process -FilePath $lkExe -ArgumentList @("--config", $lkConfigNative) -WorkingDirectory $LocalDir -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "livekit.out.log") -RedirectStandardError (Join-Path $LogsDir "livekit.err.log") -PassThru
            $pids += @{ name = "livekit"; pid = $lkProc.Id }
        }
        $env:LIVEKIT_URL = "http://${HostIp}:7880"
        $env:LIVEKIT_API_KEY = "devkey"
        $env:LIVEKIT_API_SECRET = "devsecret-change-in-production-32chars"
        $lkStatusText = "http://${HostIp}:7880 (local livekit-server)"
    } else {
        $lkStatusText = "No local livekit-server.exe / Docker (WebRTC calls require Docker, data/local/livekit-server.exe, or -LiveKitUrl)"
        Write-Warn $lkStatusText
    }

    # Configure Django environment (process env overrides backend/.env)
    Import-DotEnvIfUnset (Join-Path $RepoRoot "backend\.env")
    $baseHost = if ($HostIp -and $HostIp -ne "0.0.0.0") { $HostIp } else { "127.0.0.1" }
    $csrfList = @(
        "http://localhost:$Port",
        "http://127.0.0.1:$Port",
        "http://0.0.0.0:$Port",
        "http://localhost:$BackendPort",
        "http://127.0.0.1:$BackendPort"
    )
    if ($baseHost -ne "127.0.0.1") {
        $csrfList += "http://${baseHost}:$Port"
        $csrfList += "http://${baseHost}:$BackendPort"
    }
    $env:PYTHONUNBUFFERED = "1"
    $env:ALLOWED_HOSTS = "*"
    $env:CSRF_TRUSTED_ORIGINS = ($csrfList | Select-Object -Unique) -join ","
    $env:TENANT_SCHEMA = "sukoon"
    $env:TENANT_NAME = "Sukoon @ NITSRI (Local)"
    $env:TENANT_PRIMARY_DOMAIN = "localhost"
    $env:BACKEND_BASE_URL = "http://${baseHost}:$Port"
    $env:PATIENT_BASE_URL = "http://${baseHost}:$Port/student"
    $env:PRACTITIONER_BASE_URL = "http://${baseHost}:$Port/counsellor"
    $env:STATIC_ROOT = (Join-Path $RepoRoot "backend\statics") -replace "\\", "/"
    $env:MEDIA_ROOT = (Join-Path $RepoRoot "backend\uploads") -replace "\\", "/"
    $env:SUPERUSER_EMAIL = "admin@example.com"
    $env:SUPERUSER_PASSWORD = "Test1234"
    New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot "backend\uploads") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot "backend\statics") | Out-Null

    Write-Info "Running Django migrations & static collection..."
    Invoke-NativePython $pyExe @("manage.py", "migrate", "--noinput")
    Invoke-NativePython $pyExe @("manage.py", "collectstatic", "--noinput")
    Invoke-NativePython $pyExe @("manage.py", "bootstrap_tenant", "--skip-email-check", "--skip-s3-check")
    Invoke-NativePython $pyExe @("manage.py", "sync_sukoon")

    Write-Info "Registering local host domains & demo users..."
    $pySetup = Get-SeedScript -HostIp $HostIp -SeedDemoUsers (-not $SkipSeed)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pySetup))
    Invoke-NativePython $pyExe @("manage.py", "shell", "-c", "import base64; exec(base64.b64decode('$b64').decode())")

    # Launch Daphne (0.0.0.0:$BackendPort), Celery (-P solo), and Node Reverse-Proxy Gateway (0.0.0.0:$Port)
    Write-Info "Starting Daphne ASGI server on 0.0.0.0:$BackendPort..."
    $daphneProc = Start-Process -FilePath $pyExe -ArgumentList @("-m", "daphne", "-b", "0.0.0.0", "-p", "$BackendPort", "core.asgi:application") -WorkingDirectory (Join-Path $RepoRoot "backend") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "daphne.out.log") -RedirectStandardError (Join-Path $LogsDir "daphne.err.log") -PassThru
    $pids += @{ name = "daphne"; pid = $daphneProc.Id }

    Write-Info "Starting Celery worker (-P solo)..."
    $celeryProc = Start-Process -FilePath $pyExe -ArgumentList @("-m", "celery", "-A", "core.celery", "worker", "-P", "solo", "--loglevel=info") -WorkingDirectory (Join-Path $RepoRoot "backend") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "celery.out.log") -RedirectStandardError (Join-Path $LogsDir "celery.err.log") -PassThru
    $pids += @{ name = "celery"; pid = $celeryProc.Id }

    $env:GATEWAY_PORT = "$Port"
    $env:BACKEND_PORT = "$BackendPort"
    $env:REPO_ROOT = $RepoRoot
    Write-Info "Starting Node Gateway on 0.0.0.0:$Port..."
    $gwProc = Start-Process -FilePath $nodeExe -ArgumentList @($GatewayScript) -WorkingDirectory $RepoRoot -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "gateway.out.log") -RedirectStandardError (Join-Path $LogsDir "gateway.err.log") -PassThru
    $pids += @{ name = "gateway"; pid = $gwProc.Id }

    if ($Watch) {
        Write-Info "Starting Angular watch builds (-Watch)..."
        $npxCmd = (Get-Command npx.cmd -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
        if (-not $npxCmd) { $npxCmd = "npx.cmd" }
        $pwProc = Start-Process -FilePath $npxCmd -ArgumentList @("ng", "build", "--watch", "--configuration=production") -WorkingDirectory (Join-Path $RepoRoot "patient") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "patient-watch.out.log") -RedirectStandardError (Join-Path $LogsDir "patient-watch.err.log") -PassThru
        $cwProc = Start-Process -FilePath $npxCmd -ArgumentList @("ng", "build", "--watch", "--configuration=production") -WorkingDirectory (Join-Path $RepoRoot "practitioner") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "practitioner-watch.out.log") -RedirectStandardError (Join-Path $LogsDir "practitioner-watch.err.log") -PassThru
        $pids += @{ name = "patient-watch"; pid = $pwProc.Id }
        $pids += @{ name = "practitioner-watch"; pid = $cwProc.Id }
    }

    Write-Utf8NoBom $PidFile ($pids | ConvertTo-Json -Depth 3)

    Write-Info "Waiting for local gateway + API health check..."
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/api/health/" -UseBasicParsing -TimeoutSec 2
            if ($resp.StatusCode -eq 200) {
                $ready = $true
                break
            }
        } catch {
        }
        Start-Sleep -Seconds 1
    }
    if (-not $ready) {
        Write-Warn "Gateway/API did not respond 200 on http://127.0.0.1:$Port/api/health/ within 30s. Check logs via .\local-host.ps1 -Logs"
    }

    Print-Summary -RunningMode "Native (Fallback)" -HostIp $HostIp -LiveKitStatus $lkStatusText
}

function Print-Summary([string]$RunningMode, [string]$HostIp, [string]$LiveKitStatus) {
    $baseHost = if ($HostIp -and $HostIp -ne "0.0.0.0") { $HostIp } else { "127.0.0.1" }
    Write-Host ""
    Write-Ok "Sukoon @ NITSRI is running locally in $RunningMode mode (bound to 0.0.0.0:$Port)"
    Write-Host ""
    Write-Host "  Portal:            http://localhost:$Port/   (LAN: http://${baseHost}:$Port/)"
    Write-Host "  Student App:       http://localhost:$Port/student/   (LAN: http://${baseHost}:$Port/student/)"
    Write-Host "  Anonymous Session: http://localhost:$Port/student/anonymous"
    Write-Host "  Counsellor App:    http://localhost:$Port/counsellor/   (LAN: http://${baseHost}:$Port/counsellor/)"
    Write-Host "  Django Admin:      http://localhost:$Port/en/admin/"
    Write-Host "  LiveKit WebRTC:    $LiveKitStatus"
    Write-Host ""
    if (-not $SkipSeed) {
        Write-Host "  Local Demo Accounts (Password: Test1234):"
        Write-Host "    Counsellors: ananya.sharma@nitsri.ac.in | aarav.mehta@nitsri.ac.in | kavita.kaul@nitsri.ac.in"
        Write-Host "    Student:     student1@nitsri.ac.in"
        Write-Host "    Admin:       admin@example.com"
        Write-Host ""
    }
    Write-Host "  Useful commands:"
    Write-Host "    View logs:       .\local-host.ps1 -Logs"
    Write-Host "    Fast restart:    .\local-host.ps1 -NoBuild"
    Write-Host "    Stop stack:      .\local-host.ps1 -Down"
}

if (-not $BindIp) {
    $BindIp = Get-PrimaryLanIp
}

$dockerReady = Test-DockerAvailable

if ($Down) {
    $stoppedNative = Stop-NativeProcesses
    if ($dockerReady) {
        Write-Info "Stopping Docker stack ($ProjectName)..."
        if ((Test-Path $EnvFile) -and (Test-Path $OverrideFile)) {
            if ($ResetData) { Invoke-Compose @("down", "-v", "--remove-orphans") }
            else { Invoke-Compose @("down", "--remove-orphans") }
        } else {
            if ($ResetData) { & docker compose -p $ProjectName down -v --remove-orphans }
            else { & docker compose -p $ProjectName down --remove-orphans }
        }
    }
    if ($ResetData) {
        Write-Warn "Clearing local ./data/postgres_data and ./data/uploads..."
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "data\postgres_data")
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "data\uploads")
    }
    if ($stoppedNative -or $dockerReady) {
        Write-Ok "Local stack stopped."
    } else {
        Write-Info "No active local services found."
    }
    exit 0
}

if ($Logs) {
    if ($Mode -eq "Docker" -or ($Mode -eq "Auto" -and $dockerReady -and -not (Test-Path $PidFile))) {
        Invoke-Compose @("logs", "-f", "--tail=100")
    } else {
        $logFiles = Get-ChildItem $LogsDir -Filter "*.log" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName
        if (-not $logFiles) {
            Write-Warn "No native log files found in $LogsDir."
            exit 0
        }
        Get-Content -Path $logFiles -Tail 40 -Wait
    }
    exit 0
}

$selectedMode = switch ($Mode) {
    "Docker" {
        if (-not $dockerReady) {
            Write-Err "Docker CLI/daemon is unavailable for -Mode Docker. Re-run with -Mode Auto or -Mode Native."
            exit 1
        }
        "Docker"
    }
    "Native" { "Native" }
    default {
        if ($dockerReady) { "Docker" }
        else {
            Write-Warn "Docker CLI/daemon not available — falling back to Native mode."
            "Native"
        }
    }
}

if ($selectedMode -eq "Docker") {
    Start-DockerMode -HostIp $BindIp
} else {
    Start-NativeMode -HostIp $BindIp
}
