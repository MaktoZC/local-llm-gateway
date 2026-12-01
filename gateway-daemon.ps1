# =============================================================
# gateway-daemon.ps1 — 本机多引擎网关守护（看门狗）  v2
#
# 职责：
#   1. 发现所有本机可用的推理引擎（可同时多个）：
#        - engines.json（用户显式声明，优先级最高）
#        - Strata 原生实例  %USERPROFILE%\.strata\data\native-instances\*.json
#        - backend.json（旧版兼容：固定端口 + 固定 key）
#        - llama-server.exe 进程（Bionic / LM Studio，从命令行解析 --port / --api-key）
#        - 常见固定端口：Ollama 11434、LM Studio 1234
#   2. 把「引擎清单」写成 upstreams.json，router8090.js 读它做按模型名分发
#      （router 自己监听文件变化，2 秒内热加载，不需要重启进程）
#   3. 网关崩溃 -> 自动拉起；崩溃循环 -> 退避
#   4. 单实例锁（锁名带端口，不同端口互不干扰）
#
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File .\gateway-daemon.ps1 -Port 8090
# =============================================================
param(
    [int]$Port = 8090,
    [int]$RateMax = 300        # 每 IP 每 60s 请求数；0 = 不限流；回环地址永远不限
)

$LogFile      = Join-Path $PSScriptRoot "gateway-daemon.log"
$OutLog       = Join-Path $PSScriptRoot "gateway.out.log"
$ErrLog       = Join-Path $PSScriptRoot "gateway.err.log"
$Router       = Join-Path $PSScriptRoot "router8090.js"
$Gateway      = Join-Path $PSScriptRoot "gateway8090.js"
$KeyFile      = Join-Path $PSScriptRoot "stable-api-key.txt"
$BackendFile  = Join-Path $PSScriptRoot "backend.json"
$EnginesFile  = Join-Path $PSScriptRoot "engines.json"
$UpstreamFile = Join-Path $PSScriptRoot "upstreams.json"
$BindFile     = Join-Path $PSScriptRoot "gateway-bind.txt"

# 优先用多引擎路由器；没有就退回单后端代理（向后兼容）
$Entry = $Router
if (-not (Test-Path $Entry)) { $Entry = $Gateway }

# --- 绑定地址 ---
$bindAddr = $env:GATEWAY_BIND
if (-not $bindAddr -and (Test-Path $BindFile)) { $bindAddr = (Get-Content $BindFile -Raw).Trim() }

function Write-Log([string]$msg) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    try { Add-Content -Path $LogFile -Value $line -Encoding utf8 } catch {}
}

# --- 单实例锁（锁名带端口；旧名 Gw8090GatewayProart 的拼写错误顺带修掉） ---
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($false, ("Global\GwGateway-$Port"), [ref]$createdNew)
if (-not $createdNew) { Write-Host "[!] gateway daemon for port $Port already running. Exiting."; exit 0 }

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

# --- 固定网关 key ---
$lanKey = $null
if (Test-Path $KeyFile) { $lanKey = (Get-Content $KeyFile -Raw).Trim() }
if (-not $lanKey) {
    if (Test-Path $KeyFile) { Write-Log "[FATAL] stable-api-key.txt exists but is unreadable (check ACL): $KeyFile" }
    else                    { Write-Log "[FATAL] stable-api-key.txt not found: $KeyFile" }
    exit 1
}
Write-Log ("[*] lan key: {0}..." -f $lanKey.Substring(0, [Math]::Min(11, $lanKey.Length)))

# --- 工具：端口在听吗 ---
function Test-Listen([int]$p) {
    $null -ne (Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1)
}

# --- 引擎发现 ---
# 返回 @{ name; host; port; key; models } 列表，按端口去重，先到先得
function Get-Engines {
    $out = New-Object System.Collections.ArrayList
    $ports = @{}

    function Add-Engine([string]$name, [int]$port, [string]$key, $models, [string]$host_) {
        if ($port -le 0 -or $port -gt 65535) { return }
        if ($ports.ContainsKey($port)) { return }
        $null = $ports.Add($port, $true)
        $h = "127.0.0.1"
        if ($host_) { $h = $host_ }
        $m = @()
        if ($models) { $m = @($models | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique) }
        $null = $out.Add([pscustomobject]@{ name = $name; host = $h; port = $port; key = $key; models = $m })
    }

    # 1) 用户显式声明
    if (Test-Path $EnginesFile) {
        try {
            $raw = Get-Content $EnginesFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $list = @($raw)
            if ($raw -and $raw.engines) { $list = @($raw.engines) }
            foreach ($e in $list) {
                if (-not $e) { continue }
                Add-Engine ([string]$e.name) ([int]$e.port) ([string]$e.key) $e.models ([string]$e.host)
            }
        } catch {
            Write-Log ("[W] engines.json invalid: {0}" -f $_.Exception.Message)
        }
    }

    # 2) Strata 原生实例（端口和 key 每次重启都会变，以实例文件为准）
    $instDir = Join-Path $env:USERPROFILE ".strata\data\native-instances"
    if (Test-Path $instDir) {
        foreach ($f in @(Get-ChildItem $instDir -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
            try {
                $j = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if (-not $j.port) { continue }
                $p = [int]$j.port
                if (-not (Test-Listen $p)) { continue }
                $models = @()
                if ($j.model_name) { $models += [string]$j.model_name }
                if ($j.aliases) { $models += @($j.aliases) }
                Add-Engine "strata" $p ([string]$j.api_key) $models $null
            } catch {
                Write-Log ("[W] strata instance unreadable: {0}" -f $f.Name)
            }
        }
    }

    # 3) 旧版兼容：backend.json（固定后端）
    if (Test-Path $BackendFile) {
        try {
            $b = Get-Content $BackendFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($b.port) {
                $p = [int]$b.port
                if (Test-Listen $p) { Add-Engine "primary" $p ([string]$b.key) @() ([string]$b.host) }
            }
        } catch {}
    }

    # 4) llama-server.exe（Bionic / LM Studio 的动态端口）
    foreach ($pr in @(Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue)) {
        $cl = [string]$pr.CommandLine
        if ($cl -match '--port\s+(\d+)') {
            $p = [int]$Matches[1]
            $k = ""
            if ($cl -match '--api-key\s+(\S+)') { $k = $Matches[1] }
            Add-Engine "llama-$p" $p $k @() "127.0.0.1"
        }
    }

    # 5) 常见固定端口
    if (Test-Listen 11434) { Add-Engine "ollama" 11434 "" @() "127.0.0.1" }
    if (Test-Listen 1234)  { Add-Engine "lmstudio" 1234 "" @() "127.0.0.1" }

    return @($out)
}

function Get-Signature($engines) {
    ($engines | Sort-Object name | ForEach-Object { "{0}|{1}|{2}" -f $_.name, $_.port, $(if ($_.key) { $_.key.GetHashCode() } else { 0 }) }) -join ";"
}

function Save-Upstreams($engines) {
    $arr = @()
    foreach ($e in $engines) {
        $arr += [ordered]@{ name = $e.name; host = $e.host; port = $e.port; key = $e.key; models = @($e.models) }
    }
    # PS 5.1 的 ConvertTo-Json 会把单元素数组拆成对象，这里手动保证是 JSON 数组
    if ($arr.Count -eq 0) {
        $json = "[]"
    } elseif ($arr.Count -eq 1) {
        $json = "[" + (ConvertTo-Json -InputObject $arr[0] -Depth 5 -Compress) + "]"
    } else {
        $json = ConvertTo-Json -InputObject $arr -Depth 5
    }
    $tmp = "$UpstreamFile.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    try {
        Move-Item -Path $tmp -Destination $UpstreamFile -Force -ErrorAction Stop
    } catch {
        # 目标上有显式 ACL 时 Move-Item -Force 会失败，退化为原地写
        try { [System.IO.File]::WriteAllText($UpstreamFile, $json, (New-Object System.Text.UTF8Encoding($false))) } catch {}
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }

    # upstreams.json 里有各引擎的真实 Key：每次写完都重新收权（Move-Item 生成的新文件会继承父目录 ACL，
    # 所以不能只做一次）。只留运行者读+写：不能只给 R —— Windows 上对显式只读 ACL 的文件
    # Move-Item -Force 会失败，之后每次更新都会退化成原地写。
    $me = "$env:USERDOMAIN\$env:USERNAME"
    try {
        & icacls.exe $UpstreamFile /inheritance:r /grant:r "${me}:(R,W)" 2>&1 | Out-Null
        $null = Get-Content $UpstreamFile -Raw -ErrorAction Stop
    } catch {
        if (-not $script:aclWarned) {
            $script:aclWarned = $true
            Write-Log "[W] upstreams.json 收权失败（含明文引擎 Key，注意目录权限）"
        }
    }
}

# --- 网关进程管理 ---
$gw = $null
$gwSig = $null
$crashTimes = @()

function Start-Gateway {
    $env:PORT             = [string]$Port
    $env:GATEWAY_BIND     = [string]$bindAddr
    $env:LAN_GATEWAY_KEY  = [string]$lanKey
    $env:UPSTREAMS_FILE   = [string]$UpstreamFile
    $env:RATE_MAX         = [string]$RateMax

    $arg = '"' + $Entry + '"'
    $p = Start-Process -FilePath $nodeExe -ArgumentList $arg -WorkingDirectory $PSScriptRoot `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog
    $script:gw = $p
    Write-Log ("[+] gateway started pid={0} entry={1} -> {2}" -f $p.Id, (Split-Path $Entry -Leaf), $gwSig)
}

Write-Log ("[*] gateway daemon v2 started; port={0}; entry={1}" -f $Port, (Split-Path $Entry -Leaf))

while ($true) {
    $engines = @(Get-Engines)
    $sig = Get-Signature $engines

    if ($engines.Count -eq 0) {
        if ($sig -ne $gwSig) {
            Write-Log "[W] no local engine found - waiting (router keeps last config)"
            $gwSig = $sig
        }
        # 清空清单会打断正在使用的入口，所以"无引擎"时保留上一次的 upstreams.json
    } elseif ($sig -ne $gwSig) {
        Save-Upstreams $engines
        $names = ($engines | ForEach-Object { "{0}@{1}" -f $_.name, $_.port }) -join ", "
        Write-Log ("[*] engines changed: {0}" -f $names)
        $gwSig = $sig
    }

    if ($gw -and -not $gw.HasExited) {
        Start-Sleep -Seconds 5
        continue
    }

    if ($gw) {
        try { $null = $gw.WaitForExit() } catch {}
        Write-Log ("[-] gateway pid={0} exited code={1}" -f $gw.Id, $gw.ExitCode)
        $gw = $null
    }

    $now = [DateTimeOffset]::UtcNow
    $crashTimes = @($crashTimes | Where-Object { ($now - [DateTimeOffset]$_).TotalSeconds -lt 180 })
    if ($crashTimes.Count -ge 3) {
        Write-Log "[FATAL] gateway crash loop (3x/180s) - backing off 60s"
        $crashTimes = @()
        Start-Sleep -Seconds 60
        continue
    }

    Start-Gateway
    Start-Sleep -Seconds 2
    if ($gw -and $gw.HasExited) {
        Write-Log ("[-] gateway exited immediately code={0}" -f $gw.ExitCode)
        $crashTimes += [DateTimeOffset]::UtcNow
        $gw = $null
    }
}
