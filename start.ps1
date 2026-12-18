$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BackendDir = Join-Path $RootDir "backend"
$FrontendDir = Join-Path $RootDir "frontend"
$LogDir = Join-Path $RootDir "logs"

$StopDbOnExit = $false
foreach ($arg in $args) {
    if ($arg -eq "--stop-db" -or $arg -eq "-StopDb") {
        $StopDbOnExit = $true
    } elseif ($arg -eq "-h" -or $arg -eq "--help" -or $arg -eq "-Help") {
        Write-Host "Usage: .\start.ps1 [--stop-db]"
        Write-Host "  Starts PostgreSQL (Docker), runs Alembic migrations, and launches backend + frontend."
        Write-Host "  --stop-db   Also stops the PostgreSQL Docker container when exiting."
        exit 0
    }
}

$BackendProc = $null
$FrontendProc = $null
$ComposeCmd = @()

function Invoke-SafeNative {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = $RootDir
    )
    Push-Location $WorkingDirectory
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $FilePath @Arguments
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEAP
        Pop-Location
    }
}

function Stop-ProcessTree {
    param([System.Diagnostics.Process]$Proc)
    if ($null -ne $Proc -and -not $Proc.HasExited) {
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & taskkill /PID $Proc.Id /T /F 2>$null | Out-Null
        } catch {
            try { $Proc.Kill() } catch {}
        } finally {
            $ErrorActionPreference = $prevEAP
        }
    }
}

function Test-PortInUse {
    param([string]$PythonExe, [int]$Port)
    $code = "import socket, sys; s = socket.socket(); s.settimeout(0.5); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1]))) == 0 else 1)"
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $PythonExe -c $code "$Port" 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $prevEAP
    }
}

function Test-HttpReady {
    param([string]$PythonExe, [string[]]$Urls)
    $urlList = ($Urls | ForEach-Object { "'$_'" }) -join ", "
    $code = @"
import sys, urllib.request
for url in [$urlList]:
    try:
        with urllib.request.urlopen(url, timeout=1) as r:
            if r.status < 500:
                sys.exit(0)
    except Exception:
        pass
sys.exit(1)
"@
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $PythonExe -c $code 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $prevEAP
    }
}

try {
    Write-Host "[AgentMemory] Checking prerequisites..." -ForegroundColor Cyan

    foreach ($cmd in @("docker", "node", "npm")) {
        if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
            Write-Host "[ERROR] '$cmd' is required but not installed or not in PATH." -ForegroundColor Red
            exit 1
        }
    }

    $NpmCmd = if (Get-Command "npm.cmd" -ErrorAction SilentlyContinue) { "npm.cmd" } else { "npm" }

    # Detect docker compose v2 vs docker-compose v1
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & docker compose version 2>$null | Out-Null
    $composeV2Ok = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $prevEAP

    if ($composeV2Ok) {
        $ComposeCmd = @("docker", "compose")
    } elseif (Get-Command "docker-compose" -ErrorAction SilentlyContinue) {
        $ComposeCmd = @("docker-compose")
    } else {
        Write-Host "[ERROR] Docker Compose is required but not installed." -ForegroundColor Red
        exit 1
    }

    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & docker info 2>$null | Out-Null
    $dockerRunning = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = $prevEAP

    if (-not $dockerRunning) {
        Write-Host "[ERROR] Docker daemon is not running. Please start Docker Desktop and try again." -ForegroundColor Red
        exit 1
    }

    # 1. Ensure .env exists
    $EnvFile = Join-Path $RootDir ".env"
    $EnvExample = Join-Path $RootDir ".env.example"
    if (-not (Test-Path $EnvFile)) {
        if (Test-Path $EnvExample) {
            Write-Host "[AgentMemory] Creating .env from .env.example..."
            Copy-Item $EnvExample $EnvFile
            Write-Host "[WARN] Reminder: Update SECRET_KEY and LLM settings in .env if needed." -ForegroundColor Yellow
        } else {
            Write-Host "[ERROR] Neither .env nor .env.example found in $RootDir." -ForegroundColor Red
            exit 1
        }
    }

    # 2. Ensure backend virtualenv & dependencies (Windows uses Scripts\)
    $VenvDir = Join-Path $BackendDir ".venv"
    $ScriptsDir = Join-Path $VenvDir "Scripts"
    $VenvPy = Join-Path $ScriptsDir "python.exe"
    $VenvUvicorn = Join-Path $ScriptsDir "uvicorn.exe"
    $VenvAlembic = Join-Path $ScriptsDir "alembic.exe"

    if (-not (Test-Path $VenvPy) -or -not (Test-Path $VenvUvicorn) -or -not (Test-Path $VenvAlembic)) {
        Write-Host "[AgentMemory] Setting up backend virtual environment..."
        if (Get-Command "uv" -ErrorAction SilentlyContinue) {
            if (-not (Test-Path $VenvPy)) {
                $rc = Invoke-SafeNative -FilePath "uv" -Arguments @("venv", "--python", "3.12") -WorkingDirectory $BackendDir
                if ($rc -ne 0) { exit $rc }
            }
            $rc = Invoke-SafeNative -FilePath "uv" -Arguments @("pip", "install", "--python", $VenvPy, "-e", ".[dev]") -WorkingDirectory $BackendDir
            if ($rc -ne 0) { exit $rc }
        } else {
            $SysPy = if (Get-Command "py" -ErrorAction SilentlyContinue) { "py" } elseif (Get-Command "python" -ErrorAction SilentlyContinue) { "python" } else { "" }
            if (-not $SysPy) {
                Write-Host "[ERROR] Neither 'uv' nor 'python' found in PATH." -ForegroundColor Red
                exit 1
            }
            if (-not (Test-Path $VenvPy)) {
                $venvArgs = if ($SysPy -eq "py") { @("-3.12", "-m", "venv", ".venv") } else { @("-m", "venv", ".venv") }
                $rc = Invoke-SafeNative -FilePath $SysPy -Arguments $venvArgs -WorkingDirectory $BackendDir
                if ($rc -ne 0) { exit $rc }
            }
            $rc = Invoke-SafeNative -FilePath $VenvPy -Arguments @("-m", "pip", "install", "-e", ".[dev]") -WorkingDirectory $BackendDir
            if ($rc -ne 0) { exit $rc }
        }
    }

    # 3. Ensure frontend node_modules
    $NodeModules = Join-Path $FrontendDir "node_modules"
    if (-not (Test-Path $NodeModules)) {
        Write-Host "[AgentMemory] Installing frontend dependencies..."
        $rc = Invoke-SafeNative -FilePath $NpmCmd -Arguments @("install") -WorkingDirectory $FrontendDir
        if ($rc -ne 0) { exit $rc }
    }

    # 4. Port checks
    if (Test-PortInUse -PythonExe $VenvPy -Port 8000) {
        Write-Host "[ERROR] Port 8000 is already in use. Stop the existing backend process first." -ForegroundColor Red
        exit 1
    }
    if (Test-PortInUse -PythonExe $VenvPy -Port 5173) {
        Write-Host "[ERROR] Port 5173 is already in use. Stop the existing frontend process first." -ForegroundColor Red
        exit 1
    }

    # 5. Start PostgreSQL + pgvector container and wait for healthcheck
    Write-Host "[AgentMemory] Starting PostgreSQL + pgvector..."
    $composeExe = $ComposeCmd[0]
    $composeArgs = @()
    if ($ComposeCmd.Count -gt 1) { $composeArgs += $ComposeCmd[1] }
    $composeArgs += @("up", "-d")
    $rc = Invoke-SafeNative -FilePath $composeExe -Arguments $composeArgs -WorkingDirectory $RootDir
    if ($rc -ne 0) { exit $rc }

    Write-Host "[AgentMemory] Waiting for PostgreSQL to become healthy..."
    $DbReady = $false
    for ($i = 0; $i -lt 30; $i++) {
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $health = (& docker inspect -f "{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}" agentmemory_db 2>$null)
        $ErrorActionPreference = $prevEAP
        if ($health -eq "healthy") {
            $DbReady = $true
            break
        }
        Start-Sleep -Seconds 2
    }
    if (-not $DbReady) {
        Write-Host "[ERROR] PostgreSQL did not become healthy in time. Check: docker compose logs db" -ForegroundColor Red
        exit 1
    }

    # 6. Run Alembic database migrations
    Write-Host "[AgentMemory] Applying database migrations..."
    $rc = Invoke-SafeNative -FilePath $VenvAlembic -Arguments @("upgrade", "head") -WorkingDirectory $BackendDir
    if ($rc -ne 0) { exit $rc }

    # 7. Start Backend & Frontend
    if (-not (Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir | Out-Null
    }
    $BackendOutLog = Join-Path $LogDir "backend.out.log"
    $BackendErrLog = Join-Path $LogDir "backend.log"
    $FrontendOutLog = Join-Path $LogDir "frontend.log"
    $FrontendErrLog = Join-Path $LogDir "frontend.err.log"

    foreach ($logFile in @($BackendOutLog, $BackendErrLog, $FrontendOutLog, $FrontendErrLog)) {
        Set-Content -Path $logFile -Value "" -NoNewline
    }

    Write-Host "[AgentMemory] Starting FastAPI backend (:8000)..."
    $BackendProc = Start-Process -FilePath $VenvUvicorn `
        -ArgumentList @("app.main:app", "--reload", "--host", "127.0.0.1", "--port", "8000") `
        -WorkingDirectory $BackendDir `
        -NoNewWindow -PassThru `
        -RedirectStandardOutput $BackendOutLog `
        -RedirectStandardError $BackendErrLog

    Write-Host "[AgentMemory] Waiting for backend health check..."
    $BackendReady = $false
    for ($i = 0; $i -lt 45; $i++) {
        if ($BackendProc.HasExited) {
            Write-Host "[ERROR] Backend exited unexpectedly. Last log lines:" -ForegroundColor Red
            Get-Content $BackendErrLog -Tail 30 -ErrorAction SilentlyContinue
            Get-Content $BackendOutLog -Tail 30 -ErrorAction SilentlyContinue
            exit 1
        }
        if (Test-HttpReady -PythonExe $VenvPy -Urls @("http://127.0.0.1:8000/health")) {
            $BackendReady = $true
            break
        }
        Start-Sleep -Seconds 1
    }
    if (-not $BackendReady) {
        Write-Host "[ERROR] Backend did not become healthy in time. Check logs\backend.log" -ForegroundColor Red
        Get-Content $BackendErrLog -Tail 30 -ErrorAction SilentlyContinue
        exit 1
    }

    Write-Host "[AgentMemory] Starting Vite frontend (:5173)..."
    $FrontendProc = Start-Process -FilePath "cmd.exe" `
        -ArgumentList @("/c", "npm", "run", "dev") `
        -WorkingDirectory $FrontendDir `
        -NoNewWindow -PassThru `
        -RedirectStandardOutput $FrontendOutLog `
        -RedirectStandardError $FrontendErrLog


    Write-Host "[AgentMemory] Waiting for frontend dev server..."
    $FrontendReady = $false
    for ($i = 0; $i -lt 30; $i++) {
        if ($FrontendProc.HasExited) {
            Write-Host "[ERROR] Frontend exited unexpectedly. Last log lines:" -ForegroundColor Red
            Get-Content $FrontendOutLog -Tail 30 -ErrorAction SilentlyContinue
            Get-Content $FrontendErrLog -Tail 30 -ErrorAction SilentlyContinue
            exit 1
        }
        if (Test-HttpReady -PythonExe $VenvPy -Urls @("http://localhost:5173", "http://127.0.0.1:5173")) {
            $FrontendReady = $true
            break
        }
        Start-Sleep -Seconds 1
    }
    if (-not $FrontendReady) {
        Write-Host "[ERROR] Frontend did not respond in time. Check logs\frontend.log" -ForegroundColor Red
        Get-Content $FrontendOutLog -Tail 30 -ErrorAction SilentlyContinue
        exit 1
    }

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host "AgentMemory is live!" -ForegroundColor Green
    Write-Host "  Web App:   http://localhost:5173"
    Write-Host "  API Docs:  http://127.0.0.1:8000/docs"
    Write-Host "  Health:    http://127.0.0.1:8000/health"
    Write-Host "  Logs:      logs\backend.log & logs\frontend.log"
    Write-Host "Press Ctrl+C to stop backend and frontend."
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host ""

    # Track log line counts and stream new lines live until Ctrl+C or process exit
    $logFiles = @(
        @{ Path = $BackendErrLog;  Tag = "[backend]";  Seen = 0 },
        @{ Path = $BackendOutLog;  Tag = "[backend]";  Seen = 0 },
        @{ Path = $FrontendOutLog; Tag = "[frontend]"; Seen = 0 },
        @{ Path = $FrontendErrLog; Tag = "[frontend]"; Seen = 0 }
    )

    while (-not $BackendProc.HasExited -and -not $FrontendProc.HasExited) {
        foreach ($entry in $logFiles) {
            if (Test-Path $entry.Path) {
                $lines = @(Get-Content -Path $entry.Path -ErrorAction SilentlyContinue)
                if ($lines.Count -gt $entry.Seen) {
                    for ($idx = $entry.Seen; $idx -lt $lines.Count; $idx++) {
                        Write-Host "$($entry.Tag) $($lines[$idx])"
                    }
                    $entry.Seen = $lines.Count
                }
            }
        }
        Start-Sleep -Milliseconds 300
    }

    Write-Host "[WARN] One of the AgentMemory services exited unexpectedly. Check logs\ for details." -ForegroundColor Yellow
} finally {
    Write-Host ""
    Write-Host "[AgentMemory] Shutting down services..." -ForegroundColor Cyan
    Stop-ProcessTree -Proc $FrontendProc
    Stop-ProcessTree -Proc $BackendProc

    if ($StopDbOnExit -and $ComposeCmd.Count -gt 0) {
        Write-Host "[AgentMemory] Stopping PostgreSQL container..."
        $composeExe = $ComposeCmd[0]
        $composeArgs = @()
        if ($ComposeCmd.Count -gt 1) { $composeArgs += $ComposeCmd[1] }
        $composeArgs += @("stop")
        Invoke-SafeNative -FilePath $composeExe -Arguments $composeArgs -WorkingDirectory $RootDir | Out-Null
    } else {
        Write-Host "[INFO] PostgreSQL container is still running. Stop it anytime with: docker compose down"
    }
}