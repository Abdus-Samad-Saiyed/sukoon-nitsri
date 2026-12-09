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
    [ValidateRange(1024, 65533)]
    [int]$LiveKitPort = 7880,
    [string]$BindIp = "",
    [ValidateSet("Auto", "Docker", "Native")]
    [string]$Mode = "Auto",
    [string]$LiveKitUrl = $env:LIVEKIT_URL,
    [string]$LiveKitInternalUrl = $env:LIVEKIT_INTERNAL_URL,
    [string]$LiveKitApiKey = $env:LIVEKIT_API_KEY,
    [string]$LiveKitApiSecret = $env:LIVEKIT_API_SECRET,
    [string]$LiveKitExecutable = "",
    [switch]$NonInteractive,
    [switch]$NoBuild,
    [switch]$ForceBuild,
    [switch]$Watch,
    [switch]$SkipSeed,
    [switch]$Down,
    [switch]$ResetData,
    [switch]$Logs
)

$ErrorActionPreference = "Stop"
if ($ForceBuild -and $NoBuild) { throw "Choose either -ForceBuild or -NoBuild." }
if ($Watch -and $NoBuild) { throw "-Watch requires builds. Remove -NoBuild." }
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

function Test-Command([string]$Command, [string[]]$Arguments) {
    $ErrorActionPreference = "Continue"
    $PSNativeCommandUseErrorActionPreference = $false
    $null = & $Command @Arguments 2>&1
    return $LASTEXITCODE -eq 0
}

function Confirm-DependencyAction([string]$Problem, [string]$Remedy) {
    Write-Warn "$Problem $Remedy"
    if ($NonInteractive -or [Console]::IsInputRedirected -or
        (Read-Host "Run this step now? [y/N]") -notmatch '^(y|yes)$') { throw "$Problem $Remedy" }
}

function Install-WingetPackage([string]$Package) {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        throw "WinGet is unavailable. Install $Package manually and reopen PowerShell."
    }
    & winget.exe install --exact --id $Package | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "WinGet failed to install $Package (exit $LASTEXITCODE)." }
    $env:Path = @($env:Path, [Environment]::GetEnvironmentVariable("Path", "Machine"),
        [Environment]::GetEnvironmentVariable("Path", "User")) -join ";"
}

function Test-DockerAvailable {
    return (Get-Command docker -ErrorAction SilentlyContinue) -and
        (Test-Command docker @("compose", "version")) -and (Test-Command docker @("info"))
}

function Confirm-DockerPrerequisites {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Confirm-DependencyAction "Docker CLI is missing. Docker mode needs the engine and Compose." "Install Docker Desktop using winget install --exact --id Docker.DockerDesktop."
        Install-WingetPackage "Docker.DockerDesktop"
    }
    if (-not (Test-Command docker @("compose", "version"))) {
        throw "Docker Compose V2 is missing. Repair Docker Desktop using winget upgrade --exact --id Docker.DockerDesktop."
    }
    if (-not (Test-Command docker @("info"))) {
        $desktop = Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"
        if (-not (Test-Path -LiteralPath $desktop)) {
            throw "Docker engine is unreachable. Start the engine for the active Docker context or install Docker Desktop with the WSL2 backend."
        }
        Confirm-DependencyAction "Docker engine is stopped or inaccessible. The containers need it." "Start Docker Desktop and wait for the engine."
        Start-Process -FilePath $desktop -WindowStyle Hidden
        Wait-Ready "Docker engine" { Test-Command docker @("info") } -Attempts 45
    }
}

function Wait-Ready([string]$Name, [scriptblock]$Check, [int]$Attempts = 30) {
    for ($i = 0; $i -lt $Attempts; $i++) {
        if (& $Check) { return }
        Start-Sleep -Seconds 1
    }
    throw "$Name did not become ready. Check data/local/logs or .\local-host.ps1 -Logs for startup errors."
}

function Test-HttpReady([string]$Url) {
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
        return $response.StatusCode -eq 200
    } catch { return $false }
}

function Confirm-GatewayReady([string]$HostIp) {
    Wait-Ready "Gateway API health" { Test-HttpReady "http://127.0.0.1:$Port/api/health/" }
    foreach ($hostToCheck in (@("localhost", "127.0.0.1", $HostIp) | Select-Object -Unique)) {
        $origin = "http://${hostToCheck}:$Port"
        foreach ($route in @("/", "/student/", "/student/anonymous", "/counsellor/", "/en/admin/login/", "/api/config/")) {
            if (-not (Test-HttpReady "$origin$route")) { throw "Gateway route failed at $origin$route." }
        }
        Write-Ok "Portal, Student, Anonymous Support, Counsellor, Admin and tenant API respond at $origin."
    }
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
                if ($proc -and (-not $entry.started -or $proc.StartTime.ToUniversalTime().Ticks -eq $entry.started)) {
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

    $lkUrl = if ($LiveKitUrl) { $LiveKitUrl } else { "http://${baseHost}:$LiveKitPort" }
    $lkInternal = if ($LiveKitInternalUrl) { $LiveKitInternalUrl } elseif (-not $LiveKitUrl) { "http://livekit:$LiveKitPort" } else { $lkUrl }
    $lkKey = if ($LiveKitApiKey) { $LiveKitApiKey } else { "devkey" }
    $lkSecret = if ($LiveKitApiSecret) { $LiveKitApiSecret } else { "devsecret-change-in-production-32chars" }

    $envContent = @"
# Auto-generated by local-host.ps1 (gitignored under data/local/)
TAG=sukoon-local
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
LIVEKIT_INTERNAL_URL=$lkInternal
LIVEKIT_API_KEY=$lkKey
LIVEKIT_API_SECRET=$lkSecret

SUPERUSER_EMAIL=admin@example.com
SUPERUSER_PASSWORD=Test1234
"@
    Write-Utf8NoBom $EnvFile $envContent

    $nodeIpBlock = ""
    if ($baseHost -ne "127.0.0.1" -or $selectedMode -eq "Docker") {
        $nodeIpBlock = "  node_ip: `"$baseHost`"`n"
    }
    $livekitContent = @"
port: $LiveKitPort
bind_addresses:
  - "0.0.0.0"

rtc:
  tcp_port: $($LiveKitPort + 1)
  udp_port: $($LiveKitPort + 2)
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
      - "0.0.0.0:$($LiveKitPort):$($LiveKitPort)"
      - "0.0.0.0:$($LiveKitPort + 1):$($LiveKitPort + 1)"
      - "0.0.0.0:$($LiveKitPort + 2):$($LiveKitPort + 2)/udp"
      - "0.0.0.0:3478:3478/udp"
      - "0.0.0.0:30000-30100:30000-30100/udp"
    healthcheck:
      test: ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:$($LiveKitPort)/"]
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
const STATIC_DIR = path.join(REPO_ROOT, "data", "local", "statics");
const UPLOAD_DIR = path.join(REPO_ROOT, "data", "local", "uploads");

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
tenant = Tenant.objects.get(schema_name="sukoon")

hosts = ["127.0.0.1", "$HostIp"]
for h in dict.fromkeys(hosts):
    if h:
        domain_obj, created = Domain.objects.get_or_create(
            domain=h,
            defaults={"tenant": tenant, "is_primary": False},
        )
        if not created and domain_obj.tenant_id != tenant.pk:
            domain_obj.tenant = tenant
            domain_obj.is_primary = False
            domain_obj.save(update_fields=["tenant", "is_primary"])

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
    if (-not (Test-Path -LiteralPath $venvPy) -or -not (Test-Command $venvPy @("--version"))) {
        $missing = "The virtualenv at $venvPy is missing or unusable. Django, Daphne and Celery need it."
        if (-not (Get-Command py.exe -ErrorAction SilentlyContinue) -or -not (Test-Command py.exe @("-3.13", "--version"))) {
            Confirm-DependencyAction "$missing Python 3.13 is the repository's build and CI version." "Install using winget install --exact --id Python.Python.3.13."
            Install-WingetPackage "Python.Python.3.13"
        }
        Confirm-DependencyAction $missing "Create it with py -3.13 -m venv venv."
        & py.exe -3.13 -m venv (Join-Path $RepoRoot "venv")
        if ($LASTEXITCODE -ne 0) { throw "Could not create the virtualenv (exit $LASTEXITCODE)." }
    }

    $imports = "import celery, daphne, django, django_tenants, livekit.api, psycopg, redis"
    if (-not (Test-Command $venvPy @("-c", $imports))) {
        Confirm-DependencyAction "The virtualenv is missing backend packages." "Run venv\Scripts\python.exe -m pip install -r backend\requirements.txt."
        & $venvPy -m pip install -r (Join-Path $RepoRoot "backend\requirements.txt") | Out-Host
        if ($LASTEXITCODE -ne 0 -or -not (Test-Command $venvPy @("-c", $imports))) {
            throw "Backend prerequisites are still unavailable after pip install."
        }
    }
    return $venvPy
}

function Find-NodeExe {
    $node = Get-Command node.exe -ErrorAction SilentlyContinue
    $version = if ($node) { [version]((& $node.Source --version).TrimStart("v")) }
    $supported = $version -and ($version.Major -eq 24 -or
        ($version.Major -eq 22 -and $version.Minor -ge 12) -or
        ($version.Major -eq 20 -and $version.Minor -ge 19))
    if (-not $supported -or -not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) {
        Confirm-DependencyAction "Compatible Node.js and npm are required by Angular 20 and the gateway." "Install Node.js 24 LTS using winget install --exact --id OpenJS.NodeJS.24."
        Install-WingetPackage "OpenJS.NodeJS.24"
        $node = Get-Command node.exe
        if ((& $node.Source --version) -notmatch '^v24\.' -or -not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) {
            throw "Node.js 24 and npm are still unavailable. Reopen PowerShell and check PATH."
        }
    }
    return $node.Source
}

function Confirm-FrontendDependencies([string]$AppDir) {
    if (Test-Path -LiteralPath (Join-Path $AppDir "node_modules\@angular\cli\bin\ng.js")) { return }
    $app = Split-Path $AppDir -Leaf
    Confirm-DependencyAction "$app/node_modules is missing or incomplete. The Angular build needs the locked packages." "Run npx --yes yarn@1.22.22 install --frozen-lockfile in $app."
    Push-Location $AppDir
    try {
        & npx.cmd --yes yarn@1.22.22 install --frozen-lockfile
        if ($LASTEXITCODE -ne 0) { throw "$app dependency installation failed (exit $LASTEXITCODE)." }
    } finally { Pop-Location }
}

function Find-RedisExe {
    $cmd = Get-Command redis-server -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $wingetPkg = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\WinGet\Packages" -Filter "redis-server.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    return $wingetPkg
}

function Find-LiveKitExe {
    if ($LiveKitExecutable) { return (Resolve-Path -LiteralPath $LiveKitExecutable).Path }
    $cmd = Get-Command livekit-server -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $localBin = Join-Path $LocalDir "livekit-server.exe"
    if (Test-Path $localBin) { return $localBin }
    return $null
}

function Install-LiveKitBinary {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "amd64" }
    $apiUrl = "https://api.github.com/repos/livekit/livekit/releases/latest"
    $headers = @{ "User-Agent" = "sukoon-local-host" }
    Write-Info "Fetching latest LiveKit release metadata ($arch)..."
    $release = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 20
    $assetPattern = "windows_${arch}\.zip$"
    $zipAsset = $release.assets | Where-Object { $_.name -match $assetPattern } | Select-Object -First 1
    if (-not $zipAsset) {
        throw "Could not find a Windows ($arch) LiveKit archive in release $($release.tag_name)."
    }

    $tmpDir = Join-Path $env:TEMP ("sukoon-livekit-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        $zipPath = Join-Path $tmpDir $zipAsset.name
        Write-Info "Downloading $($zipAsset.name) ($($release.tag_name))..."
        Invoke-WebRequest -Uri $zipAsset.browser_download_url -OutFile $zipPath -UseBasicParsing -TimeoutSec 120

        $checksumAsset = $release.assets | Where-Object { $_.name -eq "checksums.txt" } | Select-Object -First 1
        if ($checksumAsset) {
            $checksumPath = Join-Path $tmpDir "checksums.txt"
            Invoke-WebRequest -Uri $checksumAsset.browser_download_url -OutFile $checksumPath -UseBasicParsing -TimeoutSec 30
            $expectedLine = Get-Content $checksumPath | Where-Object { $_ -match ([regex]::Escape($zipAsset.name) + '$') } | Select-Object -First 1
            if ($expectedLine) {
                $expectedHash = ($expectedLine -split '\s+')[0].Trim().ToLowerInvariant()
                $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actualHash -ne $expectedHash) {
                    throw "SHA-256 verification failed for $($zipAsset.name) (expected $expectedHash, got $actualHash)."
                }
                Write-Ok "Verified SHA-256 checksum for $($zipAsset.name)."
            }
        }

        $extractDir = Join-Path $tmpDir "unzipped"
        Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force
        $exeSrc = Get-ChildItem -Path $extractDir -Filter "livekit-server.exe" -Recurse | Select-Object -First 1
        if (-not $exeSrc) {
            throw "livekit-server.exe was not found inside $($zipAsset.name)."
        }

        New-Item -ItemType Directory -Force -Path $LocalDir | Out-Null
        $destExe = Join-Path $LocalDir "livekit-server.exe"
        Copy-Item -Path $exeSrc.FullName -Destination $destExe -Force
        Write-Ok "Installed livekit-server.exe ($($release.tag_name)) to $destExe"
        return $destExe
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmpDir
    }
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

function Test-FrontendNeedsBuild([string]$AppDir, [string]$IndexFile) {
    if ($NoBuild) {
        if (-not (Test-Path -LiteralPath $IndexFile)) { throw "-NoBuild requires an existing Angular bundle: $IndexFile." }
        return $false
    }
    if ($ForceBuild -or -not (Test-Path -LiteralPath $IndexFile)) { return $true }

    $builtTime = (Get-Item $IndexFile).LastWriteTimeUtc
    $watchPaths = @("src", "public", "package.json", "yarn.lock", "angular.json", "tsconfig.json", "tsconfig.app.json", "ngsw-config.json")
    foreach ($rel in $watchPaths) {
        $p = Join-Path $AppDir $rel
        if (-not (Test-Path $p)) { continue }
        $item = Get-Item $p
        if ($item.PSIsContainer) {
            $newer = Get-ChildItem -Path $p -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTimeUtc -gt $builtTime } |
                Select-Object -First 1
            if ($newer) { return $true }
        } elseif ($item.LastWriteTimeUtc -gt $builtTime) {
            return $true
        }
    }
    return $false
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
    if ($Watch) { throw "-Watch is available in Native mode." }
    Ensure-LocalFiles -GatewayPort $Port -HostIp $HostIp
    Invoke-Compose @("config", "--quiet")
    if (-not $NoBuild) {
        $buildArgs = @("build")
        if ($ForceBuild) { $buildArgs += "--no-cache" }
        Invoke-Compose ($buildArgs + @("api", "admin", "patient", "practitioner"))
    } else {
        foreach ($service in @("backend", "admin", "patient", "practitioner")) {
            $image = "docker.io/iabsis/hcw6-$($service):sukoon-local"
            if (-not (Test-Command docker @("image", "inspect", $image))) {
                throw "-NoBuild requires the local image $image. Rerun without -NoBuild."
            }
        }
    }

    $infra = @("db", "redis")
    if (-not $LiveKitUrl) { $infra += "livekit" }
    Invoke-Compose (@("up", "-d", "--wait", "--wait-timeout", "150") + $infra)
    Invoke-Compose @("run", "--rm", "--no-deps", "-T", "migrate")
    Invoke-Compose @("run", "--rm", "--no-deps", "-T", "provision", "python", "manage.py", "bootstrap_tenant", "--skip-email-check", "--skip-s3-check")
    $pySetup = Get-SeedScript -HostIp $HostIp -SeedDemoUsers (-not $SkipSeed)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pySetup))
    Invoke-Compose @("run", "--rm", "--no-deps", "-T", "api", "python", "manage.py", "shell", "-c", "import base64; exec(base64.b64decode('$b64').decode())")
    Invoke-Compose @("run", "--rm", "--no-deps", "-T", "api", "python", "manage.py", "sync_sukoon", "--all-tenants", "--single-livekit")
    Invoke-Compose @("up", "-d", "--no-build", "--wait", "--wait-timeout", "180", "api", "admin", "celery", "scheduler", "patient", "practitioner", "gateway")
    Confirm-GatewayReady $HostIp
    $status = if ($LiveKitUrl) { $LiveKitUrl } else { "http://${HostIp}:$LiveKitPort (local LiveKit container)" }
    Print-Summary -RunningMode "Docker" -HostIp $HostIp -LiveKitStatus $status
}

function Start-NativeMode([string]$HostIp) {
    Import-DotEnvIfUnset (Join-Path $RepoRoot "backend\.env")
    $pgHost = if ($env:DATABASE_HOST) { $env:DATABASE_HOST } else { "127.0.0.1" }
    $pgPort = if ($env:DATABASE_PORT) { [int]$env:DATABASE_PORT } else { 5432 }
    $redisHost = if ($env:REDIS_HOST) { $env:REDIS_HOST } else { "127.0.0.1" }
    $redisPort = if ($env:REDIS_PORT) { [int]$env:REDIS_PORT } else { 6379 }
    $env:DATABASE_HOST = $pgHost
    $env:DATABASE_PORT = "$pgPort"
    $env:REDIS_HOST = $redisHost
    $env:REDIS_PORT = "$redisPort"
    $env:DEFAULT_TIME_ZONE = "Asia/Kolkata"
    $pyExe = Find-PythonExe
    $nodeExe = Find-NodeExe
    $npmCmd = (Get-Command npm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    if (-not $npmCmd) { $npmCmd = "npm.cmd" }

    Write-Info "Starting in NATIVE fallback mode (Gateway: 0.0.0.0:$Port, Daphne: 127.0.0.1:$BackendPort, LAN IP: $HostIp)..."
    Ensure-LocalFiles -GatewayPort $Port -HostIp $HostIp
    $wasManagedRedis = (Test-Path -LiteralPath $PidFile) -and
        ((Get-Content -LiteralPath $PidFile -Raw | ConvertFrom-Json).name -contains "redis")
    $null = Stop-NativeProcesses
    foreach ($listenPort in @($Port, $BackendPort)) {
        if (Test-TcpPort "127.0.0.1" $listenPort) { throw "Port $listenPort is already in use." }
    }

    if (-not (Test-TcpPort $pgHost $pgPort)) {
        if ($pgHost -notin @("localhost", "127.0.0.1")) {
            throw "PostgreSQL is unreachable at ${pgHost}:$pgPort. Start the configured database server."
        }
        $service = Get-Service -Name "*postgres*" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $service) {
            Confirm-DependencyAction "PostgreSQL is missing. It stores the Django tenant schemas." "Install using winget install --exact --id PostgreSQL.PostgreSQL.18."
            Install-WingetPackage "PostgreSQL.PostgreSQL.18"
            throw "Configure the PostgreSQL database and role in backend/.env, then rerun."
        }
        if ($service.Status -ne "Running") {
            Confirm-DependencyAction "PostgreSQL service $($service.Name) is stopped. It stores the tenant schemas." "Start it from an elevated PowerShell with Start-Service $($service.Name)."
            Start-Service -Name $service.Name
        }
        Wait-Ready "PostgreSQL at ${pgHost}:$pgPort" { Test-TcpPort $pgHost $pgPort } -Attempts 10
    }
    foreach ($name in @("DATABASE_NAME", "DATABASE_USER", "DATABASE_PASSWORD")) {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            throw "$name is missing. Configure the PostgreSQL database and role in backend/.env."
        }
    }

    $pids = @()
    try {
        if (-not (Test-TcpPort $redisHost $redisPort)) {
            if ($redisHost -notin @("localhost", "127.0.0.1")) {
                throw "Redis is unreachable at ${redisHost}:$redisPort. Start the configured Redis server."
            }
            $redisExe = Find-RedisExe
            if (-not $redisExe) {
                Confirm-DependencyAction "Redis is missing. Django WebSockets, cache and Celery need it." "Install using winget install --exact --id taizod1024.redis-windows-fork."
                Install-WingetPackage "taizod1024.redis-windows-fork"
                $redisExe = Find-RedisExe
                if (-not $redisExe) { throw "Redis executable still unavailable after installation." }
            }
            if (-not $wasManagedRedis) {
                Confirm-DependencyAction "Redis is stopped at ${redisHost}:$redisPort. Calls and chat need Redis." "Start the local Redis process on loopback."
            }
            $redisProc = Start-Process -FilePath $redisExe -ArgumentList @("--bind", "127.0.0.1", "--port", "$redisPort") -WorkingDirectory $LocalDir -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "redis.out.log") -RedirectStandardError (Join-Path $LogsDir "redis.err.log") -PassThru
            $pids += @{ name = "redis"; pid = $redisProc.Id }
            Wait-Ready "Redis at ${redisHost}:$redisPort" { Test-TcpPort $redisHost $redisPort } -Attempts 15
        }

        # Build or verify Angular bundles (skip unchanged bundles unless -ForceBuild)
        $patientDir = Join-Path $RepoRoot "patient"
        $practitionerDir = Join-Path $RepoRoot "practitioner"
        $patientIndex = Join-Path $patientDir "www\index.html"
        $practitionerIndex = Join-Path $practitionerDir "dist\practitioner\browser\index.html"

        if (Test-FrontendNeedsBuild $patientDir $patientIndex) {
            Write-Info "Building Student (patient) production bundle..."
            Confirm-FrontendDependencies $patientDir
            Push-Location $patientDir
            try {
                & $npmCmd run build
                if ($LASTEXITCODE -ne 0) { throw "patient build failed." }
            } finally { Pop-Location }
        } else {
            Write-Info "Student bundle is up to date (skipping build; pass -ForceBuild to rebuild)."
        }

        if (Test-FrontendNeedsBuild $practitionerDir $practitionerIndex) {
            Write-Info "Building Counsellor (practitioner) production bundle..."
            Confirm-FrontendDependencies $practitionerDir
            Push-Location $practitionerDir
            try {
                & $npmCmd run build
                if ($LASTEXITCODE -ne 0) { throw "practitioner build failed." }
            } finally { Pop-Location }
        } else {
            Write-Info "Counsellor bundle is up to date (skipping build; pass -ForceBuild to rebuild)."
        }

        if ($LiveKitUrl) {
            $env:LIVEKIT_URL = $LiveKitUrl
            $env:LIVEKIT_INTERNAL_URL = if ($LiveKitInternalUrl) { $LiveKitInternalUrl } else { $LiveKitUrl }
            $env:LIVEKIT_API_KEY = $LiveKitApiKey
            $env:LIVEKIT_API_SECRET = $LiveKitApiSecret
        } else {
            $env:LIVEKIT_URL = "http://${HostIp}:$LiveKitPort"
            $env:LIVEKIT_INTERNAL_URL = "http://127.0.0.1:$LiveKitPort"
            $env:LIVEKIT_API_KEY = if ($LiveKitApiKey) { $LiveKitApiKey } else { "devkey" }
            $env:LIVEKIT_API_SECRET = if ($LiveKitApiSecret) { $LiveKitApiSecret } else { "devsecret-change-in-production-32chars" }
            if (-not (Test-TcpPort "127.0.0.1" $LiveKitPort)) {
                $lkExe = Find-LiveKitExe
                if (-not $lkExe) {
                    Confirm-DependencyAction "livekit-server.exe is missing. LiveKit is required for WebRTC calling." "Open the official LiveKit releases page, or pass an installed executable or external LiveKit URL."
                    Start-Process "https://github.com/livekit/livekit/releases"
                    throw "Place livekit-server.exe in $LocalDir or pass -LiveKitExecutable, then rerun."
                }
                $lkConfigNative = Join-Path $LocalDir "livekit.native.yaml"
                $lkYaml = (Get-Content $LiveKitFile -Raw) -replace "address:\s*redis:6379", "address: ${redisHost}:$redisPort"
                Write-Utf8NoBom $lkConfigNative $lkYaml
                $env:LIVEKIT_KEYS = "$($env:LIVEKIT_API_KEY): $($env:LIVEKIT_API_SECRET)"
                $lkProc = Start-Process -FilePath $lkExe -ArgumentList @("--config", ('"{0}"' -f $lkConfigNative), "--redis-host", "${redisHost}:$redisPort") -WorkingDirectory $LocalDir -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "livekit.out.log") -RedirectStandardError (Join-Path $LogsDir "livekit.err.log") -PassThru
                $pids += @{ name = "livekit"; pid = $lkProc.Id }
            }
        }
        $healthUrl = ($env:LIVEKIT_INTERNAL_URL -replace "^ws", "http").TrimEnd("/") + "/"
        Wait-Ready "LiveKit at $healthUrl" { Test-HttpReady $healthUrl } -Attempts 15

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
        $env:ALLOWED_HOSTS = (@("localhost", "127.0.0.1", $baseHost) | Select-Object -Unique) -join ","
        $env:CSRF_TRUSTED_ORIGINS = ($csrfList | Select-Object -Unique) -join ","
        $env:TENANT_SCHEMA = "sukoon"
        $env:TENANT_NAME = "Sukoon @ NITSRI (Local)"
        $env:TENANT_PRIMARY_DOMAIN = "localhost"
        $env:BACKEND_BASE_URL = "http://${baseHost}:$Port"
        $env:PATIENT_BASE_URL = "http://${baseHost}:$Port/student"
        $env:PRACTITIONER_BASE_URL = "http://${baseHost}:$Port/counsellor"
        $env:STATIC_ROOT = (Join-Path $LocalDir "statics") -replace "\\", "/"
        $env:MEDIA_ROOT = (Join-Path $LocalDir "uploads") -replace "\\", "/"
        if (-not $env:DJANGOSECRET_KEY) { $env:DJANGOSECRET_KEY = "sukoon-local-dev-secret-key-not-for-prod" }
        if (-not $env:SUPERUSER_EMAIL) { $env:SUPERUSER_EMAIL = "admin@example.com" }
        if (-not $env:SUPERUSER_PASSWORD) { $env:SUPERUSER_PASSWORD = "Test1234" }
        New-Item -ItemType Directory -Force -Path (Join-Path $LocalDir "uploads") | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $LocalDir "statics") | Out-Null

        Write-Info "Running Django migrations & static collection..."
        Invoke-NativePython $pyExe @("manage.py", "migrate", "--noinput")
        Invoke-NativePython $pyExe @("manage.py", "collectstatic", "--noinput")
        Invoke-NativePython $pyExe @("manage.py", "bootstrap_tenant", "--skip-email-check", "--skip-s3-check")

        Write-Info "Registering local host domains & demo users..."
        $pySetup = Get-SeedScript -HostIp $HostIp -SeedDemoUsers (-not $SkipSeed)
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pySetup))
        Invoke-NativePython $pyExe @("manage.py", "shell", "-c", "import base64; exec(base64.b64decode('$b64').decode())")

        Invoke-NativePython $pyExe @("manage.py", "sync_sukoon", "--all-tenants", "--single-livekit")

        # Launch Daphne (127.0.0.1:$BackendPort), Celery (-P solo), and Node Reverse-Proxy Gateway (0.0.0.0:$Port)
        Write-Info "Starting Daphne ASGI server on 127.0.0.1:$BackendPort..."
        $daphneProc = Start-Process -FilePath $pyExe -ArgumentList @("-m", "daphne", "-b", "127.0.0.1", "-p", "$BackendPort", "core.asgi:application") -WorkingDirectory (Join-Path $RepoRoot "backend") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "daphne.out.log") -RedirectStandardError (Join-Path $LogsDir "daphne.err.log") -PassThru
        $pids += @{ name = "daphne"; pid = $daphneProc.Id }

        Write-Info "Starting Celery worker (-P solo)..."
        $celeryProc = Start-Process -FilePath $pyExe -ArgumentList @("-m", "celery", "-A", "core.celery", "worker", "-P", "solo", "--loglevel=info") -WorkingDirectory (Join-Path $RepoRoot "backend") -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "celery.out.log") -RedirectStandardError (Join-Path $LogsDir "celery.err.log") -PassThru
        $pids += @{ name = "celery"; pid = $celeryProc.Id }

        $env:GATEWAY_PORT = "$Port"
        $env:BACKEND_PORT = "$BackendPort"
        $env:REPO_ROOT = $RepoRoot
        Write-Info "Starting Node Gateway on 0.0.0.0:$Port..."
        $gwProc = Start-Process -FilePath $nodeExe -ArgumentList @(('"{0}"' -f $GatewayScript)) -WorkingDirectory $RepoRoot -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "gateway.out.log") -RedirectStandardError (Join-Path $LogsDir "gateway.err.log") -PassThru
        $pids += @{ name = "gateway"; pid = $gwProc.Id }

        if ($Watch) {
            Write-Info "Starting Angular watch builds (-Watch)..."
            foreach ($app in @("patient", "practitioner")) {
                $appDir = Join-Path $RepoRoot $app
                Confirm-FrontendDependencies $appDir
                $cli = Join-Path $appDir "node_modules\@angular\cli\bin\ng.js"
                $watcher = Start-Process -FilePath $nodeExe -ArgumentList @(('"{0}"' -f $cli), "build", "--watch", "--configuration=production") -WorkingDirectory $appDir -WindowStyle Hidden -RedirectStandardOutput (Join-Path $LogsDir "$app-watch.out.log") -RedirectStandardError (Join-Path $LogsDir "$app-watch.err.log") -PassThru
                $pids += @{ name = "$app-watch"; pid = $watcher.Id }
            }
        }

        Confirm-GatewayReady $HostIp
        foreach ($entry in $pids) {
            $process = Get-Process -Id $entry.pid -ErrorAction SilentlyContinue
            if (-not $process) { throw "$($entry.name) exited during startup. Check $LogsDir." }
            $entry.started = $process.StartTime.ToUniversalTime().Ticks
        }
        Write-Utf8NoBom $PidFile (ConvertTo-Json -InputObject $pids -Depth 3)
    } catch {
        foreach ($entry in $pids) { Stop-Process -Id $entry.pid -ErrorAction SilentlyContinue }
        throw
    }
    Print-Summary -RunningMode "Native" -HostIp $HostIp -LiveKitStatus $env:LIVEKIT_URL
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
        Write-Host "    Student:     student1@nitsri.ac.in (email or SMS code)"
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
        if (-not $dockerReady) { Confirm-DockerPrerequisites }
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

if ($LiveKitUrl -and (-not $LiveKitApiKey -or -not $LiveKitApiSecret)) {
    throw "External LiveKit requires an API key and secret in the flags or environment."
}

if ($BindIp -ne "127.0.0.1" -and $BindIp -notin @(Get-NetIPAddress -AddressFamily IPv4 | Select-Object -ExpandProperty IPAddress)) {
    throw "-BindIp must be an IPv4 address assigned to this Windows host."
}
if ($selectedMode -eq "Docker") {
    Start-DockerMode -HostIp $BindIp
} else {
    Start-NativeMode -HostIp $BindIp
}
