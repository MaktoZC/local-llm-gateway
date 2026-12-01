# =============================================================
# setup-lan-gateway.ps1 — 一键部署局域网 LLM API 网关（Windows）
#
# 在本机（运行 Bionic / LM Studio 的 GPU 机）执行一次即可：
#   1) 把 gateway8090.js + gateway-daemon.ps1 复制到安装目录
#   2) 生成稳定 API Key（stable-api-key.txt，已存在则跳过）
#   3) 添加 Windows 防火墙入站规则
#   4) 创建开机自启快捷方式（Startup 文件夹）
#   5) 拉起守护进程并做健康检查
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1
#   powershell -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -Port 8090 -InstallDir D:\gw
#   powershell -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -SkipFirewall -SkipAutostart
#   # 后端地址固定（Ollama / lms server start）：不用 -BackendPort 就按 llama-server 自动探测
#   powershell -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -BackendPort 11434
#   powershell -ExecutionPolicy Bypass -File .\setup-lan-gateway.ps1 -BackendPort 1234 -BackendKey <后端key>
# =============================================================
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE "lan-llm-gateway"),
    [int]$Port = 8090,
    [switch]$SkipFirewall,
    [switch]$SkipAutostart,
    [string]$BackendHost = "127.0.0.1",
    [int]$BackendPort = 0,
    [string]$BackendKey = "",
    [string]$BindAddress = ""
)
$ErrorActionPreference = "Stop"
$SkillDir = $PSScriptRoot

Write-Host "=== LAN LLM Gateway 部署 ==="
Write-Host "安装目录: $InstallDir"
Write-Host "端口    : $Port（明文 HTTP）"
if ($BackendPort -gt 0) {
    Write-Host "后端    : http://${BackendHost}:${BackendPort}（固定后端，不探测 llama-server）"
} else {
    Write-Host "后端    : 自动探测 llama-server.exe（Bionic / LM Studio）"
}
Write-Host ""

# --- 1) 复制运行文件 ---
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
Copy-Item (Join-Path $SkillDir "gateway8090.js") $InstallDir -Force
Copy-Item (Join-Path $SkillDir "gateway-daemon.ps1") $InstallDir -Force
Write-Host "[+] 已复制 gateway8090.js / gateway-daemon.ps1"

# --- 1b) 固定后端（可选）---
# Ollama（127.0.0.1:11434）、lms server start（127.0.0.1:1234）这类地址固定的后端，
# 直接写 backend.json，守护进程就不再依赖 llama-server.exe 进程探测。
$backendFile = Join-Path $InstallDir "backend.json"
if ($BackendPort -gt 0) {
    $bcfg = [ordered]@{ host = $BackendHost; port = $BackendPort; key = $BackendKey }
    ($bcfg | ConvertTo-Json) | Set-Content -Path $backendFile -Encoding UTF8
    Write-Host "[+] 固定后端: http://${BackendHost}:${BackendPort}  ($backendFile)"
} elseif (Test-Path $backendFile) {
    Remove-Item $backendFile -Force
    Write-Host "[=] 已移除旧的 backend.json（本次按 llama-server 自动探测）"
}

# --- 2) 生成 Key ---
$keyFile = Join-Path $InstallDir "stable-api-key.txt"
if (-not (Test-Path $keyFile)) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $SkillDir "gen-lan-key.ps1") -OutFile $keyFile
    Write-Host "[+] 已生成稳定 Key"
} else {
    Write-Host "[=] Key 已存在，沿用: $keyFile"
}
$key = (Get-Content $keyFile -Raw).Trim()

# --- 2b) 收紧 Key 文件权限：只留 SYSTEM + Administrators（用 SID 避开系统语言差异）---
try {
    & icacls.exe $keyFile /inheritance:r /grant:r '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "[+] 已收紧 Key 文件权限（仅 SYSTEM + Administrators）"
    } else {
        Write-Warning "收紧 Key 文件权限失败，请手动: icacls `"$keyFile`" /inheritance:r /grant:r *S-1-5-18:F *S-1-5-32-544:F"
    }
} catch {
    Write-Warning "收紧 Key 文件权限失败（非致命）: $($_.Exception.Message)"
}

# --- 2c) 绑定地址（可选：组网虚拟 IP；网关会自动补 127.0.0.1 供本机探测）---
$bindFile = Join-Path $InstallDir "gateway-bind.txt"
if ($BindAddress) {
    [System.IO.File]::WriteAllText($bindFile, $BindAddress + [Environment]::NewLine)
    Write-Host "[+] 绑定地址: $BindAddress（自动补 127.0.0.1 供本机探测）"
} elseif (Test-Path $bindFile) {
    Remove-Item $bindFile -Force
    Write-Host "[=] 已移除旧的 gateway-bind.txt（本次绑所有地址）"
}

# --- 3) 防火墙（需要管理员权限；失败不阻塞） ---
function Get-LanSubnetCidr {
    # 取主用网卡所在网段，例如 192.168.1.0/24
    try {
        $addr = Get-NetIPAddress -AddressFamily IPv4 |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
            Sort-Object InterfaceMetric | Select-Object -First 1
        if (-not $addr) { return $null }
        $cidr = 24
        if ($addr.PrefixLength) { $cidr = [int]$addr.PrefixLength }
        $ipB = [Net.IPAddress]::Parse($addr.IPAddress).GetAddressBytes()
        $maskB = @(0..3 | ForEach-Object {
            $bits = $_ * 8
            if ($cidr -ge ($bits + 8)) { 255 }
            elseif ($cidr -le $bits) { 0 }
            else { [int](256 - [Math]::Pow(2, ($bits + 8 - $cidr))) }
        })
        $netB = @(0..3 | ForEach-Object { [int]$ipB[$_] -band [int]$maskB[$_] })
        return ("{0}/{1}" -f ([string]::Join('.', $netB)), $cidr)
    } catch { return $null }
}

function Add-GwFirewallRule([string]$name, [int]$port) {
    if ($null -ne (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
        Write-Host "[=] 防火墙规则已存在: $name"
        return
    }
    # 网卡常被 Windows 判成「公用网络」，只写 Profile Private,Domain 的规则等于没放行。
    # 所以改成 Profile Any + 限定本机网段：公用网络下也能进，又不会对整个互联网敞开。
    $scope = Get-LanSubnetCidr
    try {
        if ($scope) {
            New-NetFirewallRule -DisplayName $name -Direction Inbound -Protocol TCP `
                -LocalPort $port -Action Allow -Profile Any -RemoteAddress $scope | Out-Null
            Write-Host "[+] 已添加防火墙规则: $name (TCP $port, 仅 $scope)"
        } else {
            New-NetFirewallRule -DisplayName $name -Direction Inbound -Protocol TCP `
                -LocalPort $port -Action Allow -Profile Private,Domain -RemoteAddress LocalSubnet | Out-Null
            Write-Host "[+] 已添加防火墙规则: $name (TCP $port, Private/Domain, LocalSubnet)"
        }
    } catch {
        Write-Warning "添加防火墙规则失败（可能需要管理员权限）: $($_.Exception.Message)"
        Write-Warning "请手动放行: 高级防火墙 -> 入站规则 -> 新建 -> TCP $port"
    }
}
if (-not $SkipFirewall) {
    Add-GwFirewallRule "LAN-LLM-Gateway-$Port" $Port
}

# --- 4) 开机自启 ---
$daemon = Join-Path $InstallDir "gateway-daemon.ps1"
if (-not $SkipAutostart) {
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk = Join-Path $startup "LAN-LLM-Gateway.lnk"
    $wsh = New-Object -ComObject WScript.Shell
    $s = $wsh.CreateShortcut($lnk)
    $s.TargetPath = "$env:ComSpec"
    $s.Arguments = "/c powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$daemon`" -Port $Port"
    $s.Description = "LAN LLM gateway watchdog (port $Port)"
    $s.WorkingDirectory = $InstallDir
    $s.Save()
    Write-Host "[+] 已创建开机自启: $lnk"
}

# --- 5) 拉起守护进程 ---
# 守护进程自带单实例锁：若已有实例在跑，这次拉起会直接退出，无害。
$daemonArgs = @('-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File', "`"$daemon`"", '-Port', "$Port")
Start-Process -FilePath "powershell" -ArgumentList $daemonArgs -WindowStyle Hidden
Write-Host "[+] 已请求启动守护进程"

# --- 6) 健康检查 ---
$healthUrl = "http://127.0.0.1:$Port/health"

Write-Host ""
Write-Host "等待网关就绪 ..."
$ok = $false            # 网关 + 后端都就绪
$gwUp = $false          # 网关本身能应答（后端可能还没起来）
for ($i = 0; $i -lt 12; $i++) {
    Start-Sleep -Seconds 2
    try {
        # 用 WebRequest 而不是 Invoke-WebRequest：后者在部分机器上会莫名失败，且默认会走系统代理。
        $req = [System.Net.WebRequest]::Create($healthUrl)
        $req.Proxy = $null
        $req.Timeout = 3000
        $req.ReadWriteTimeout = 3000
        $resp = $req.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $h = $sr.ReadToEnd()
        } finally { $resp.Close() }

        $gwUp = $true
        Write-Host "health: $h"
        if ($h -match '"backendReachable":true') { $ok = $true; break }
        Write-Host "[..] 网关在跑，但后端尚未就绪（Bionic/LM Studio 后端是否已启动？）"
    } catch {
        $m = $_.Exception.Message
        if (-not $m -and $_.Exception.InnerException) { $m = $_.Exception.InnerException.Message }
        Write-Host "[..] 网关尚未就绪 （$m）"
    }
}

# --- 汇总 ---
$ip = ""
try {
    $ip = (Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Sort-Object InterfaceMetric | Select-Object -First 1).IPAddress
} catch {}

Write-Host ""
Write-Host "================ 部署结果 ================"
if ($ip) {
    Write-Host "Base URL : http://${ip}:${Port}/v1"
} else {
    Write-Host "Base URL : http://<本机局域网IP>:${Port}/v1"
}
Write-Host "API Key  : $key"
Write-Host "健康检查 : $healthUrl"
Write-Host "日志     : $InstallDir\gateway-daemon.log"
Write-Host "==========================================="

if (-not $ok) {
    Write-Host ""
    if ($gwUp) {
        # 网关自己在应答，只是后端没就绪：部署是成功的，守护进程会在后端出现后自动接入
        Write-Host "提示: 网关已就绪，但 Bionic/LM Studio 后端当前未就绪（未加载模型？）。"
        Write-Host "      后端起来后守护进程会自动接入，无需重跑本脚本。"
        Write-Host ""
        exit 0
    }
    Write-Host "注意: 网关可能尚未就绪。请确认 Bionic/LM Studio 后端已加载模型，"
    Write-Host "       稍后重试健康检查；守护进程会在后端就绪后自动接入。"
    exit 1
}
