#Requires -Version 5.1
<#
一键启动本机已部署的 Easel：
  1. 若当前引擎是 OpenClaw，先确保 OpenClaw gateway 已启动；
  2. 启动 Easel Web（FastAPI + React）；
  3. 就绪后用默认浏览器打开 http://localhost:7860。

可重复执行：已经在运行的服务会被跳过。
用项目根目录的 start-easel.cmd 双击启动；命令行调试可加 -NoBrowser。
Node 24 / FFmpeg 不在 PATH 时，可用 EASEL_NODE_DIR / EASEL_FFMPEG_DIR 指定目录。
#>
[CmdletBinding()]
param(
    [switch]$NoBrowser,
    [string]$NodeDir = '',
    [string]$FfmpegDir = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# 项目根由脚本自身位置推导（本脚本位于 <项目根>\scripts）。
$ProjectRoot = Split-Path -Parent $PSScriptRoot
# 本机部署默认路径；可用环境变量或参数覆盖。
if (-not $NodeDir) {
    $NodeDir = if ($env:EASEL_NODE_DIR) { $env:EASEL_NODE_DIR } else { 'D:\huashuo\soft\node24\node-v24.24.0-win-x64' }
}
if (-not $FfmpegDir) {
    $FfmpegDir = if ($env:EASEL_FFMPEG_DIR) { $env:EASEL_FFMPEG_DIR } else { 'D:\huashuo\soft\ffmpeg' }
}
$WebUrl = 'http://127.0.0.1:7860/'
$BrowserUrl = 'http://localhost:7860'
$GatewayHealthUrl = 'http://127.0.0.1:37289/healthz'

$InstallDir = Join-Path $ProjectRoot 'outputs\_install'
$EaselExe = Join-Path $ProjectRoot '.venv\Scripts\easel.exe'
$GatewayScript = Join-Path $ProjectRoot 'scripts\gateway.ps1'
$HarnessConfig = Join-Path $ProjectRoot 'outputs\_harness\config.json'

function Write-Step([string]$Message) {
    Write-Host "[Easel] $Message" -ForegroundColor Cyan
}

function Write-Ok([string]$Message) {
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Test-HttpOk([string]$Url) {
    try {
        $request = [System.Net.WebRequest]::Create($Url)
        $request.Method = 'GET'
        $request.Timeout = 2000
        $request.ReadWriteTimeout = 2000
        $request.Proxy = $null
        $response = $request.GetResponse()
        try { return ([int]$response.StatusCode -eq 200) }
        finally { $response.Close() }
    } catch {
        return $false
    }
}

function Show-LogTail([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        Get-Content -LiteralPath $Path -Tail 15 -Encoding UTF8 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    }
}

function Get-RuntimeId {
    if ($env:EASEL_AGENT_RUNTIME) { return $env:EASEL_AGENT_RUNTIME.Trim().ToLower() }
    if (Test-Path -LiteralPath $HarnessConfig) {
        try {
            $cfg = [IO.File]::ReadAllText($HarnessConfig, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($cfg.runtime) { return ([string]$cfg.runtime).Trim().ToLower() }
        } catch { }
    }
    return 'openclaw'
}

try {
    if (-not (Test-Path -LiteralPath $EaselExe)) {
        throw "未找到 Easel 启动器：$EaselExe"
    }
    if (-not (Test-Path -LiteralPath $NodeDir)) {
        throw "未找到 Node 24：$NodeDir（可设置 EASEL_NODE_DIR 或传 -NodeDir）"
    }
    if (-not (Test-Path -LiteralPath $GatewayScript)) {
        throw "未找到网关脚本：$GatewayScript"
    }

    # 本机没有把 Node 24 / FFmpeg 加进系统 PATH；只影响本次启动的进程树。
    $env:Path = "$NodeDir;$FfmpegDir;$env:Path"
    Set-Location -LiteralPath $ProjectRoot
    if (-not (Test-Path -LiteralPath $InstallDir)) {
        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    }

    # 1) OpenClaw 模式的常驻网关（其它引擎不需要）。
    $runtime = Get-RuntimeId
    if ($runtime -eq 'openclaw') {
        if (Test-HttpOk $GatewayHealthUrl) {
            Write-Ok 'OpenClaw 网关已在运行'
        } else {
            Write-Step '正在启动 OpenClaw 网关（首次可能需要 1-2 分钟）...'
            $gwOut = Join-Path $InstallDir 'gateway-start.out.log'
            $gwErr = Join-Path $InstallDir 'gateway-start.err.log'
            $gwProc = Start-Process -FilePath 'powershell.exe' `
                -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $GatewayScript, 'start') `
                -WorkingDirectory $ProjectRoot -WindowStyle Hidden `
                -RedirectStandardOutput $gwOut -RedirectStandardError $gwErr -PassThru

            $deadline = (Get-Date).AddSeconds(150)
            while ((Get-Date) -lt $deadline) {
                if (Test-HttpOk $GatewayHealthUrl) { break }
                if ($gwProc.HasExited -and $gwProc.ExitCode -ne 0) { break }
                Start-Sleep -Milliseconds 500
            }
            if (-not (Test-HttpOk $GatewayHealthUrl)) {
                Show-LogTail $gwErr
                Show-LogTail $gwOut
                throw 'OpenClaw 网关启动失败，详细日志见 outputs\_install\gateway-start.*.log'
            }
            Write-Ok 'OpenClaw 网关已就绪'
        }
    } else {
        Write-Step "当前执行引擎为 $runtime，无需 OpenClaw 网关"
    }

    # 2) Web（FastAPI 会自己托管已构建的 React 静态资源）。
    if (Test-HttpOk $WebUrl) {
        Write-Ok 'Easel Web 已在运行'
    } else {
        Write-Step '正在启动 Easel Web...'
        $webOut = Join-Path $InstallDir 'web-stdout.log'
        $webErr = Join-Path $InstallDir 'web-stderr.log'
        $webProc = Start-Process -FilePath $EaselExe -ArgumentList @('web') `
            -WorkingDirectory $ProjectRoot -WindowStyle Hidden `
            -RedirectStandardOutput $webOut -RedirectStandardError $webErr -PassThru

        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline) {
            if (Test-HttpOk $WebUrl) { break }
            if ($webProc.HasExited -and $webProc.ExitCode -ne 0) { break }
            Start-Sleep -Milliseconds 500
        }
        if (-not (Test-HttpOk $WebUrl)) {
            Show-LogTail $webErr
            Show-LogTail $webOut
            throw 'Easel Web 启动失败，详细日志见 outputs\_install\web-*.log'
        }
        Write-Ok 'Easel Web 已就绪'
    }

    Write-Host ''
    Write-Host "  Easel 已启动：$BrowserUrl" -ForegroundColor Green
    if (-not $NoBrowser) {
        try { Start-Process $BrowserUrl | Out-Null }
        catch { Write-Host "  未能自动打开浏览器：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
    Start-Sleep -Seconds 1
    exit 0
} catch {
    Write-Host ''
    Write-Host "启动失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
