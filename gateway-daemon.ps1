# =============================================================
# gateway-daemon.ps1 — 8090 局域网网关守护（看门狗）
#
# 职责：
#   1. 自动探测后端：优先读 backend.json（固定后端，如本机 Ollama 127.0.0.1:11434），
#      没有则扫描 Bionic/LM Studio 的 llama-server --host 127.0.0.1 取端口与 key
#   2. 用固定局域网 Key 拉起 gateway8090.js（0.0.0.0:8090）
#   3. 后端端口/key 变化 -> 自动重启网关；网关崩溃 -> 自动拉起
#   4. 单实例锁 + 崩溃循环防护（180s 内 3 次即暂停 60s）
#
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File .\gateway-daemon.ps1
# =============================================================
param(
    [int]$Port = 8090
)

$LogFile = Join-Path $PSScriptRoot "gateway-daemon.log"
$OutLog  = Join-Path $PSScriptRoot "gateway.out.log"
$ErrLog  = Join-Path $PSScriptRoot "gateway.err.log"
$Gateway = Join-Path $PSScriptRoot "gateway8090.js"
$KeyFile = Join-Path $PSScriptRoot "stable-api-key.txt"
$BackendFile = Join-Path $PSScriptRoot "backend.json"
$BindFile = Join-Path $PSScriptRoot "gateway-bind.txt"

# --- 绑定地址（可选：组网虚拟 IP；由 setup -BindAddress 写入 gateway-bind.txt）---
# 未设置时网关沿用默认；设置时 gateway8090.js 会自动补一条 127.0.0.1 供本机 /health 探测
$bindAddr = $env:GATEWAY_BIND
if (-not $bindAddr -and (Test-Path $BindFile)) { $bindAddr = (Get-Content $BindFile -Raw).Trim() }

function Write-Log([string]$msg) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    try { Add-Content -Path $LogFile -Value $line -Encoding utf8 } catch {}
}

# --- 单实例锁（开机自启 + 手动） ---
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($false, "Global\Gw8090GatewayProart", [ref]$createdNew)
if (-not $createdNew) { Write-Host "[!] gateway daemon already running. Exiting."; exit 0 }

# --- 找 node ---
function Find-Node {
    $cands = @()
    $base = Join-Path $env:USERPROFILE "tools"
    if (Test-Path $base) {
        $cands = @(Get-ChildItem $base -Directory -Filter "node-v*" -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName "node.exe" })
    }
    foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}
$nodeExe = Find-Node
if (-not $nodeExe) { Write-Log "[FATAL] node.exe not found (tools folder + PATH)"; exit 1 }
Write-Log "[*] node: $nodeExe"

# --- 固定局域网 key ---
$lanKey = $null
if (Test-Path $KeyFile) { $lanKey = (Get-Content $KeyFile -Raw).Trim() }
if (-not $lanKey) { Write-Log "[FATAL] stable-api-key.txt missing"; exit 1 }
Write-Log ("[*] lan key: {0}..." -f $lanKey.Substring(0, [Math]::Min(11, $lanKey.Length)))

# --- 探测后端（端口 + key） ---
# 优先读 backend.json（固定后端，例如本机 Ollama 的 127.0.0.1:11434 / lms server start 的 1234）；
# 没有该文件时才回退到扫描 llama-server.exe（Bionic/LM Studio，端口/key 每次重启都会变）。
function Get-FixedBackend {
    if (-not (Test-Path $BackendFile)) { return $null }
    try {
        $b = Get-Content $BackendFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $p = 0
        if ($null -ne $b.port) { $p = [int]$b.port }
        if ($p -le 0 -or $p -gt 65535) { Write-Log "[W] backend.json 端口无效: $($b.port)，回退探测"; return $null }
        $h = "127.0.0.1"
        if ($b.host) { $h = [string]$b.host }
        $k = ""
        if ($null -ne $b.key) { $k = [string]$b.key }
        return [pscustomobject]@{ Host = $h; Port = $p; Key = $k }
    } catch {
        Write-Log "[W] backend.json 无效，回退探测: $($_.Exception.Message)"
        return $null
    }
}

function Get-BionicBackend {
    $fixed = Get-FixedBackend
    if ($fixed) { return $fixed }
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '--host 127\.0\.0\.1 --port \d+' })
    if ($procs.Count -eq 0) { return $null }
    $target = $procs | Where-Object { $_.CommandLine -match 'extensions[\\/]backends' } | Select-Object -First 1
    if (-not $target) { $target = $procs[0] }
    $port = $null; $key = $null
    if ($target.CommandLine -match '--port (\d+)')     { $port = [int]$Matches[1] }
    if ($target.CommandLine -match '--api-key (\S+)')  { $key  = $Matches[1] }
    if (-not $port) { return $null }
    if (-not $key)  { $key = "" }   # 允许无 Key 后端（如 lms server start 风格），网关自动适配
    return [pscustomobject]@{ Host = "127.0.0.1"; Port = $port; Key = $key }
}

# --- 网关进程管理 ---
$gw = $null
$gwSig = $null
$crashTimes = @()

function Stop-Gateway {
    $global:gw
    if ($gw -and -not $gw.HasExited) {
        try { $gw.Kill() } catch {}
        try { $gw.WaitForExit(3000) } catch {}
    }
    $global:gw = $null
    $global:gwSig = $null
}

function Start-Gateway([pscustomobject]$backend) {
    $bh = "127.0.0.1"
    if ($backend.Host) { $bh = [string]$backend.Host }
    $env:BIONIC_BACKEND_HOST = $bh
    $env:BIONIC_BACKEND_PORT = [string]$backend.Port
    $env:BIONIC_BACKEND_KEY  = [string]$backend.Key
    $env:LAN_GATEWAY_KEY     = $lanKey
    $env:PORT                = [string]$Port
    $env:GATEWAY_BIND        = [string]$bindAddr

    $arg = '"' + $Gateway + '"'
    $p = Start-Process -FilePath $nodeExe -ArgumentList $arg -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -PassThru -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog
    $global:gw = $p
    $global:gwSig = ("{0}:{1}" -f $backend.Port, $backend.Key)
    Write-Log ("[+] gateway started pid={0} -> backend {1}:{2} [http]" -f $p.Id, $bh, $backend.Port)
}

Write-Log ("[*] gateway daemon v1 started; port={0}" -f $Port)
while ($true) {
    $backend = Get-BionicBackend

    # 网关存活：只关心后端是否变了
    if ($gw -and -not $gw.HasExited) {
        if ($backend) {
            $sig = "{0}:{1}" -f $backend.Port, $backend.Key
            if ($sig -ne $gwSig) {
                Write-Log ("[*] backend changed ({0} -> {1}); restarting gateway" -f $gwSig, $sig)
                Stop-Gateway
            }
        }
        Start-Sleep -Seconds 5
        continue
    }

    # 网关已死（或从未拉起）：记录退出码便于诊断
    if ($gw) {
        try { [void]$gw.WaitForExit() } catch {}
        Write-Log ("[-] gateway pid={0} exited code={1}" -f $gw.Id, $gw.ExitCode)
        $gw = $null
        $gwSig = $null
    }

    # 网关需要（重）拉起
    if ($backend) {
        $now = [DateTimeOffset]::UtcNow
        $crashTimes = @($crashTimes | Where-Object { ($now - [DateTimeOffset]$_).TotalSeconds -lt 180 })
        if ($crashTimes.Count -ge 3) {
            Write-Log "[FATAL] gateway crash loop (3x/180s) - backing off 60s"
            $crashTimes = @()
            Start-Sleep -Seconds 60
            continue
        }
        if ($crashTimes.Count -gt 0) { Write-Log ("[W] restarting after {0} recent crash(es)" -f $crashTimes.Count) }
        Start-Gateway $backend
        Start-Sleep -Seconds 2
        if ($gw -and $gw.HasExited) {
            $code = $gw.ExitCode
            $crashTimes += [DateTimeOffset]::UtcNow
            $gw = $null
            Write-Log ("[-] gateway exited immediately code={0}" -f $code)
        }
    } else {
        Write-Log "[W] no backend found (no backend.json, no llama-server) - waiting 10s"
        Start-Sleep -Seconds 10
    }
}
