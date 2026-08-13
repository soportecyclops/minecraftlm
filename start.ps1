<#
.SYNOPSIS
    Levanta MinecraftLM (frontend + backend) con Ollama local,
    con validaciones, fallback a provider cloud, y logs.
#>

param(
    [string]$Model = "ollama/qwen3:4b",
    [switch]$SkipInstall
)

$ErrorActionPreference = "Stop"
$root = "C:\Proyectos\minecraftlm"
$backend = Join-Path $root "backend"
$frontend = Join-Path $root "frontend"
$ollamaUrl = "http://localhost:11434"

function Write-Step($msg) {
    Write-Host ""
    Write-Host "==> $msg" -ForegroundColor Cyan
}

function Write-Ok($msg) {
    Write-Host "    OK: $msg" -ForegroundColor Green
}

function Write-Warn2($msg) {
    Write-Host "    AVISO: $msg" -ForegroundColor Yellow
}

function Write-Err2($msg) {
    Write-Host "    ERROR: $msg" -ForegroundColor Red
}

function Test-Command($name) {
    return [bool](Get-Command $name -ErrorAction SilentlyContinue)
}

function Test-HttpUp($url, $timeoutSec) {
    try {
        $r = Invoke-WebRequest -Uri $url -TimeoutSec $timeoutSec -UseBasicParsing
        return $r.StatusCode -lt 500
    } catch {
        return $false
    }
}

function Wait-ForHttp($url, $label, $maxWaitSec) {
    $elapsed = 0
    while ($elapsed -lt $maxWaitSec) {
        if (Test-HttpUp $url 3) {
            Write-Ok "$label listo ($url)"
            return $true
        }
        Start-Sleep -Seconds 2
        $elapsed += 2
    }
    Write-Err2 "$label no respondio despues de $maxWaitSec s"
    return $false
}

Write-Step "Verificando prerequisitos"

$missing = @()
if (-not (Test-Command "uv"))     { $missing += "uv" }
if (-not (Test-Command "node"))   { $missing += "node" }
if (-not (Test-Command "npm"))    { $missing += "npm" }
if (-not (Test-Command "ollama")) { $missing += "ollama" }

if ($missing.Count -gt 0) {
    Write-Err2 "Faltan herramientas: $($missing -join ', ')"
    Write-Err2 "Instalalas antes de continuar."
    exit 1
}
Write-Ok "uv, node, npm, ollama presentes"

if (-not (Test-Path $backend)) {
    Write-Err2 "No existe $backend. Revisa que el repo este clonado."
    exit 1
}

Write-Step "Verificando servidor Ollama"

$ollamaUp = Test-HttpUp "$ollamaUrl/api/tags" 3

if (-not $ollamaUp) {
    Write-Warn2 "Ollama no responde en $ollamaUrl. Intentando iniciarlo..."
    Start-Process -WindowStyle Hidden -FilePath "ollama" -ArgumentList "serve"
    Start-Sleep -Seconds 5
    $ollamaUp = Test-HttpUp "$ollamaUrl/api/tags" 3
}

$useModel = $Model

if (-not $ollamaUp) {
    Write-Err2 "Ollama sigue sin responder."
    Write-Warn2 "Buscando fallback a un provider cloud configurado en backend\.env..."

    $envPath = Join-Path $backend ".env"
    $fallbackModel = $null
    if (Test-Path $envPath) {
        $envContent = Get-Content $envPath -Raw
        if ($envContent -match "ANTHROPIC_API_KEY=\S+") {
            $fallbackModel = "claude-opus-4-5-20251101"
        } elseif ($envContent -match "OPENAI_API_KEY=\S+") {
            $fallbackModel = "gpt-5.2"
        } elseif ($envContent -match "GEMINI_API_KEY=\S+") {
            $fallbackModel = "gemini/gemini-3-pro-preview"
        }
    }

    if ($fallbackModel) {
        Write-Warn2 "Usando fallback cloud: $fallbackModel (Ollama no disponible)"
        $useModel = $fallbackModel
    } else {
        Write-Err2 "No hay Ollama ni ninguna API key cloud configurada en backend\.env."
        Write-Err2 "Arranca Ollama manualmente (ollama serve) o configura una API key y reintenta."
        exit 1
    }
} else {
    Write-Ok "Ollama respondiendo en $ollamaUrl"

    if ($useModel -like "ollama/*") {
        $tag = $useModel -replace "^ollama/", ""
        $listOutput = (& ollama list 2>$null | Out-String)
        if ($listOutput -notmatch [regex]::Escape($tag)) {
            Write-Warn2 "El modelo '$tag' no esta descargado localmente."
            Write-Warn2 "Descargandolo con: ollama pull $tag"
            & ollama pull $tag
        } else {
            Write-Ok "Modelo '$tag' disponible en Ollama"
        }
    }
}

Write-Step "Configurando backend\.env"

$envPath = Join-Path $backend ".env"
$envExamplePath = Join-Path $backend ".env.example"

if (-not (Test-Path $envPath)) {
    if (Test-Path $envExamplePath) {
        Copy-Item $envExamplePath $envPath
    } else {
        New-Item -ItemType File -Path $envPath | Out-Null
    }
}

$envLines = Get-Content $envPath | Where-Object { $_ -notmatch "^LLM_MODEL=" }
$envLines += "LLM_MODEL=$useModel"
$envLines | Set-Content -Encoding utf8 $envPath

Write-Ok "LLM_MODEL=$useModel"

if (-not $SkipInstall) {
    Write-Step "Verificando dependencias del backend"
    $venvPath = Join-Path $backend ".venv"
    if (-not (Test-Path $venvPath)) {
        Write-Warn2 "No existe .venv, corriendo uv sync..."
        Push-Location $backend
        uv sync
        Pop-Location
    } else {
        Write-Ok "Backend ya tiene .venv"
    }

    Write-Step "Verificando dependencias del frontend"
    $nodeModulesPath = Join-Path $frontend "node_modules"
    if (-not (Test-Path $nodeModulesPath)) {
        Write-Warn2 "No existe node_modules, corriendo npm install..."
        Push-Location $frontend
        npm install
        Pop-Location
    } else {
        Write-Ok "Frontend ya tiene node_modules"
    }
}

Write-Step "Verificando puertos libres (8000 backend / 5173 frontend)"

function Test-PortFree($port) {
    $inUse = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
    return -not $inUse
}

if (-not (Test-PortFree 8000)) {
    Write-Warn2 "Puerto 8000 ya esta en uso. Puede que el backend ya este corriendo."
}
if (-not (Test-PortFree 5173)) {
    Write-Warn2 "Puerto 5173 ya esta en uso. Puede que el frontend ya este corriendo."
}

Write-Step "Levantando backend y frontend como jobs en background"

$backendJob = Start-Job -Name "minecraftlm-backend" -ScriptBlock {
    param($backendPath)
    $ErrorActionPreference = "Continue"
    Set-Location $backendPath
    uv run uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload 2>&1 | ForEach-Object { "$_" }
} -ArgumentList $backend

$frontendJob = Start-Job -Name "minecraftlm-frontend" -ScriptBlock {
    param($frontendPath)
    $ErrorActionPreference = "Continue"
    Set-Location $frontendPath
    npm run dev 2>&1 | ForEach-Object { "$_" }
} -ArgumentList $frontend

Write-Ok "Jobs iniciados (backend=$($backendJob.Id), frontend=$($frontendJob.Id))"

Write-Step "Esperando que los servidores respondan"

$backendReady = Wait-ForHttp "http://localhost:8000/docs" "Backend" 60
$frontendReady = Wait-ForHttp "http://localhost:5173" "Frontend" 60

if (-not $backendReady -or -not $frontendReady) {
    Write-Err2 "Alguno de los servidores no arranco. Mostrando logs:"
    Write-Host "--- BACKEND LOG ---" -ForegroundColor Red
    Receive-Job $backendJob -ErrorAction SilentlyContinue
    Write-Host "--- FRONTEND LOG ---" -ForegroundColor Red
    Receive-Job $frontendJob -ErrorAction SilentlyContinue
    Stop-Job $backendJob, $frontendJob -ErrorAction SilentlyContinue
    Remove-Job $backendJob, $frontendJob -ErrorAction SilentlyContinue
    exit 1
}

Write-Ok "Backend: http://localhost:8000"
Write-Ok "Frontend: http://localhost:5173"
Write-Ok "Modelo activo: $useModel"

Start-Process "http://localhost:5173"

Write-Step "Corriendo. Presiona Ctrl+C para detener todo."

try {
    while ($true) {
        Start-Sleep -Seconds 2

        $bLines = Receive-Job $backendJob -ErrorAction SilentlyContinue
        if ($bLines) { $bLines | ForEach-Object { Write-Host "[backend] $_" } }

        $fLines = Receive-Job $frontendJob -ErrorAction SilentlyContinue
        if ($fLines) { $fLines | ForEach-Object { Write-Host "[frontend] $_" } }

        if ($backendJob.State -eq "Failed" -or $frontendJob.State -eq "Failed") {
            Write-Err2 "Uno de los jobs fallo."
            break
        }
    }
} finally {
    Write-Step "Deteniendo servidores..."
    Stop-Job $backendJob, $frontendJob -ErrorAction SilentlyContinue
    Remove-Job $backendJob, $frontendJob -Force -ErrorAction SilentlyContinue
    Write-Ok "Listo, todo detenido."
}
