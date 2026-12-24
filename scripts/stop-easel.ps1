#Requires -Version 5.1
<#
停止本机部署的 Easel：
  1. 先停止 Easel Web（默认端口 7860）；
  2. 再停止 OpenClaw gateway（默认端口 37289）。

只处理本项目启动的进程；服务本来就没运行时也会正常返回 0。
用项目根目录的 stop-easel.cmd 双击，或 powershell -File scripts\stop-easel.ps1。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# 项目根由脚本自身位置推导（本脚本位于 <项目根>\scripts）。
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$EaselExe = Join-Path $ProjectRoot '.venv\Scripts\easel.exe'
$VenvScripts = Join-Path $ProjectRoot '.venv\Scripts'
$WebApp = Join-Path $ProjectRoot 'web\app.py'
$WebPort = 7860
$GatewayPort = 37289

function Write-Step([string]$Message) {
    Write-Host "[Easel] $Message" -ForegroundColor Cyan
}

function Write-Ok([string]$Message) {
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Get-ListeningPids([int]$Port) {
    return @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique)
}

function Test-IsWebProcess($Process) {
    if (-not $Process -or -not $Process.CommandLine) { return $false }
    $commandLine = [string]$Process.CommandLine
    $venvPattern = $VenvScripts
    $appPattern = $WebApp
    return ($commandLine.IndexOf($venvPattern, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
           ($commandLine.IndexOf($appPattern, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Wait-PortClosed([int]$Port, [int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ((Get-ListeningPids $Port).Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 300
    }
    return ((Get-ListeningPids $Port).Count -eq 0)
}

try {
    if (-not (Test-Path -LiteralPath $EaselExe)) {
        throw "未找到 Easel：$EaselExe"
    }
    Set-Location -LiteralPath $ProjectRoot

    # 1) 先停 Web，避免它继续向 gateway 发请求。
    $webPids = Get-ListeningPids $WebPort
    if ($webPids.Count -eq 0) {
        Write-Ok 'Easel Web 未在运行'
    } else {
        $all = @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name, CommandLine)
        $listener = $all | Where-Object { $_.ProcessId -in $webPids } | Select-Object -First 1
        if (-not $listener -or -not (Test-IsWebProcess $listener)) {
            $owner = if ($listener) { "$($listener.Name) PID=$($listener.ProcessId)" } else { "PID=$($webPids -join ',')" }
            throw "端口 $WebPort 被其他程序占用（$owner），不是本项目的 Easel Web；未停止任何进程"
        }

        # 从监听进程向上找到本项目的 easel.exe 启动链，再整棵树结束。
        $root = $listener
        while ($true) {
            $parent = $all | Where-Object { $_.ProcessId -eq $root.ParentProcessId } | Select-Object -First 1
            if ($parent -and (Test-IsWebProcess $parent)) { $root = $parent } else { break }
        }

        Write-Step "正在停止 Easel Web（PID $($root.ProcessId)）..."
        & taskkill.exe /PID $root.ProcessId /T /F 2>&1 | Out-Null
        if (-not (Wait-PortClosed $WebPort 15)) {
            throw "Easel Web 仍在监听端口 $WebPort，停止失败"
        }
        Write-Ok 'Easel Web 已停止'
    }

    # 2) 停 OpenClaw gateway；非 OpenClaw 模式下 easel 会自行说明无需网关。
    Write-Step '正在停止 OpenClaw 网关...'
    & $EaselExe gateway stop
    if (-not (Wait-PortClosed $GatewayPort 15)) {
        # 官方 stop 没停掉时只结束可确认属于 OpenClaw easel 网关的进程。
        $gatewayPids = Get-ListeningPids $GatewayPort
        $gatewayProc = Get-CimInstance Win32_Process | Where-Object { $_.ProcessId -in $gatewayPids } | Select-Object -First 1
        if ($gatewayProc -and $gatewayProc.CommandLine -match 'openclaw' -and
            $gatewayProc.CommandLine -match '--profile\s+easel' -and $gatewayProc.CommandLine -match 'gateway') {
            Write-Step "强制结束 OpenClaw 网关（PID $($gatewayProc.ProcessId)）..."
            & taskkill.exe /PID $gatewayProc.ProcessId /T /F 2>&1 | Out-Null
        }
        if (-not (Wait-PortClosed $GatewayPort 10)) {
            throw "OpenClaw 网关仍在监听端口 $GatewayPort，停止失败"
        }
    }
    Write-Ok 'OpenClaw 网关已停止（或当前引擎无需网关）'

    $webLeft = Get-ListeningPids $WebPort
    $gatewayLeft = Get-ListeningPids $GatewayPort
    if ($webLeft.Count -gt 0 -or $gatewayLeft.Count -gt 0) {
        throw '端口仍在监听，停止未完成'
    }

    Write-Host ''
    Write-Host '  Easel 已停止' -ForegroundColor Green
    exit 0
} catch {
    Write-Host ''
    Write-Host "停止失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
