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
    [string]$InstallDir = (Join-Path $env:USERPROFILE "local-llm-gateway"),
    [int]$Port = 8090,
    [switch]$SkipFirewall,
    [switch]$SkipAutostart,
    [switch]$Local,                       # 仅本机：绑 127.0.0.1 + 不建防火墙规则
    [int]$RateMax = 300,                  # 每 IP 每窗口请求数；0 = 不限（回环永远不限）
    [string]$BackendHost = "127.0.0.1",
    [int]$BackendPort = 0,
    [string]$BackendKey = "",
    [string]$BindAddress = ""
)
$ErrorActionPreference = "Stop"
$SkillDir = $PSScriptRoot

# --- -Local 是 -BindAddress 127.0.0.1 + -SkipFirewall 的快捷写法 ---
if ($Local) {
    if (-not $BindAddress) { $BindAddress = "127.0.0.1" }
    $SkipFirewall = $true
}
$loopbackOnly = ($BindAddress -eq "127.0.0.1" -or $BindAddress -eq "::1")

Write-Host "=== Local LLM Gateway 部署（多引擎聚合） ==="
Write-Host "安装目录: $InstallDir"
Write-Host "端口    : $Port（明文 HTTP）"
if ($loopbackOnly) {
    Write-Host "绑定    : 127.0.0.1（仅本机，局域网不可达）"
} elseif ($BindAddress) {
    Write-Host "绑定    : $BindAddress（自动补 127.0.0.1 供本机探测）"
} else {
    Write-Host "绑定    : 所有网卡（局域网可访问）"
}
if ($BackendPort -gt 0) {
    Write-Host "后端    : http://${BackendHost}:${BackendPort}（固定后端，写入 backend.json）"
} else {
    Write-Host "后端    : 自动发现（Strata 实例 / llama-server / Ollama / LM Studio / engines.json）"
}
Write-Host ""

# --- 1) 复制运行文件 ---
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

# 端口占用预检：同一端口已有网关在跑时，新守护会陷入崩溃循环
$busy = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($busy) {
    Write-Warning "端口 $Port 已被 pid $($busy.OwningProcess) 占用（可能已有安装）。"
    Write-Warning "请先停止该进程，或换一个 -Port；本次继续部署但守护可能无法启动。"
}

Copy-Item (Join-Path $SkillDir "gateway8090.js") $InstallDir -Force
Copy-Item (Join-Path $SkillDir "gateway-daemon.ps1") $InstallDir -Force
if (Test-Path (Join-Path $SkillDir "router8090.js")) {
    Copy-Item (Join-Path $SkillDir "router8090.js") $InstallDir -Force
    Write-Host "[+] 已复制 gateway8090.js / gateway-daemon.ps1 / router8090.js（多引擎路由）"
} else {
    Write-Host "[+] 已复制 gateway8090.js / gateway-daemon.ps1"
}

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

# --- 2b) 收紧 Key 文件权限：只留 SYSTEM + Administrators + 当前用户 ---
# 注意：/inheritance:r 会清空所有继承权限。如果这里不显式给当前用户读权限，
# 那么以该用户身份运行的守护进程就读不到 Key（常见于 Administrators 是
# "Group used for deny only" 的机器），表现为日志里 [FATAL] stable-api-key.txt missing。
$me = "$env:USERDOMAIN\$env:USERNAME"
try {
    & icacls.exe $keyFile /inheritance:r /grant:r "${me}:(R)" '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' | Out-Null
    if ($LASTEXITCODE -eq 0) {
        # 收权后自检：读不到就回滚，绝不留下一个读不了的 Key
        try {
            $null = Get-Content $keyFile -Raw -ErrorAction Stop
            Write-Host "[+] 已收紧 Key 文件权限（$me + SYSTEM + Administrators）"
        } catch {
            & icacls.exe $keyFile /grant "${me}:(R)" | Out-Null
            Write-Warning "收紧后当前用户读不到 Key，已回滚为可读。请检查 ACL。"
        }
    } else {
        Write-Warning "收紧 Key 文件权限失败，请手动: icacls `"$keyFile`" /inheritance:r /grant:r ${me}:R *S-1-5-18:F *S-1-5-32-544:F"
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
    Add-GwFirewallRule "LOCAL-LLM-Gateway-$Port" $Port
}

# --- 4) 开机自启 ---
$daemon = Join-Path $InstallDir "gateway-daemon.ps1"
if (-not $SkipAutostart) {
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk = Join-Path $startup "LOCAL-LLM-Gateway.lnk"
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
$daemonArgs = @('-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File', "`"$daemon`"", '-Port', "$Port", '-RateMax', "$RateMax")
Start-Process -FilePath "powershell" -ArgumentList $daemonArgs -WindowStyle Hidden
Write-Host "[+] 已请求启动守护进程"

# --- 6) 健康检查 ---
$healthUrl = "http://127.0.0.1:$Port/health"

Write-Host ""
Write-Host "等待网关就绪 ..."
$ok = $false            # 引擎清单里至少有一个活的
$gwUp = $false          # 网关本身能应答（引擎可能还没起来）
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

        $firstUp = -not $gwUp
        $gwUp = $true
        if ($firstUp) { Write-Host "health: $h" }

        # v2：upstreams[].alive；v1：backendReachable
        $hj = $null
        try { $hj = $h | ConvertFrom-Json } catch {}
        if ($hj -and ($hj.PSObject.Properties.Name -contains 'upstreams')) {
            $alive = @($hj.upstreams | Where-Object { $_.alive })
            if ($alive.Count -gt 0) { $ok = $true; break }
            if ($firstUp) { Write-Host "[..] 网关在跑，但当前没有可用的本地引擎（模型未加载？稍后会自动发现）" }
        } elseif ($hj -and $hj.backendReachable -eq $true) {
            $ok = $true; break
        } elseif ($firstUp) {
            Write-Host "[..] 网关在跑，但后端尚未就绪（引擎是否已启动？）"
        }
    } catch {
        if (-not $gwUp) {
            $m = $_.Exception.Message
            if (-not $m -and $_.Exception.InnerException) { $m = $_.Exception.InnerException.Message }
            Write-Host "[..] 网关尚未就绪 （$m）"
        }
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
if ($loopbackOnly -or -not $ip) {
    Write-Host "Base URL : http://127.0.0.1:${Port}/v1"
    if ($loopbackOnly) { Write-Host "           （仅本机，局域网不可达）" }
} else {
    Write-Host "Base URL : http://${ip}:${Port}/v1"
    Write-Host "           http://127.0.0.1:${Port}/v1（本机）"
}
Write-Host "API Key  : $key"
Write-Host "健康检查 : $healthUrl"
Write-Host "模型列表 : http://127.0.0.1:${Port}/v1/models（所有已发现引擎的合并清单）"
Write-Host "日志     : $InstallDir\gateway-daemon.log"
Write-Host "==========================================="

if (-not $ok) {
    Write-Host ""
    if ($gwUp) {
        # 网关自己在应答，只是还没发现引擎：部署是成功的，守护会在引擎出现后自动接入
        Write-Host "提示: 网关已就绪，但当前没有发现本地引擎（模型未加载？）。"
        Write-Host "      引擎起来后守护进程会自动发现，无需重跑本脚本。"
        Write-Host ""
        exit 0
    }
    Write-Host "注意: 网关未能启动。下面是守护日志尾部，先看这里再查别的："
    $dlog = Join-Path $InstallDir "gateway-daemon.log"
    if (Test-Path $dlog) {
        Write-Host "----- gateway-daemon.log (tail 15) -----"
        Get-Content $dlog -Tail 15 | ForEach-Object { Write-Host "  $_" }
        Write-Host "---------------------------------------"
    } else {
        Write-Host "  (没有 gateway-daemon.log，守护可能根本没跑起来)"
    }
    exit 1
}
