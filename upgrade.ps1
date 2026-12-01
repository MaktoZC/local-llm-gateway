# =============================================================
# upgrade.ps1 — 把 local-llm-gateway 升级到 1.01（多引擎聚合）
#
# 它做五件事：
#   1) 校验包内文件与 SHA256SUMS.txt 一致（不一致直接中止）
#   2) 备份现有技能目录 + 安装目录
#   3) 覆盖技能目录（%USERPROFILE%\.dsh\skills\local-llm-gateway）
#   4) 若已有安装目录：覆盖运行时文件并重启守护+路由
#   5) 轮询 /health，打印各引擎发现情况
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\upgrade.ps1 -DryRun   # 预演，不写任何东西
#   powershell -ExecutionPolicy Bypass -File .\upgrade.ps1           # 正式升级
#   powershell -ExecutionPolicy Bypass -File .\upgrade.ps1 -SkipRestart
#   powershell -ExecutionPolicy Bypass -File .\upgrade.ps1 -Rollback # 回滚到最近一次备份
#
# 注意：升级会重启一次现有网关（唯一一次断流）。脚本不删除任何旧文件。
# =============================================================
param(
    [string]$SkillDir = (Join-Path $env:USERPROFILE ".dsh\skills\local-llm-gateway"),
    [string]$InstallDir = (Join-Path $env:USERPROFILE "local-llm-gateway"),
    [int]$Port = 8090,
    [string]$BackupRoot = (Join-Path $env:USERPROFILE "local-llm-gateway-backups"),
    [switch]$DryRun,
    [switch]$SkipRestart,
    [switch]$Rollback
)
$ErrorActionPreference = "Stop"

$Pkg        = $PSScriptRoot
$SrcSkill   = Join-Path $Pkg "skill"
$Stamp      = Get-Date -Format "yyyyMMdd-HHmmss"
$BackupDir  = Join-Path $BackupRoot "backup-$Stamp"
$HealthUrl  = "http://127.0.0.1:$Port/health"

# 安装目录自动识别，优先级：
#   ① 正在运行的守护进程实际用的目录（最可靠：升级"活的"那一个）
#   ② 最近的 gateway-daemon.log —— 日志最新写入的那份就是真在用的
#   ③ %USERPROFILE%\local-llm-gateway（新默认）/ lan-llm-gateway（旧装目录）/ local-ai-gateway
#   ④ %USERPROFILE% 下任意含 gateway-daemon.ps1 的目录
if (-not $PSBoundParameters.ContainsKey('InstallDir')) {
    $live = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -and $_.CommandLine -match 'gateway-daemon\.ps1'
    } | ForEach-Object {
        if ($_.CommandLine -match '-File\s+"?([^"]*?gateway-daemon\.ps1)"?') { Split-Path $Matches[1] -Parent }
    } | Where-Object { $_ -and (Test-Path (Join-Path $_ "gateway-daemon.ps1")) } | Select-Object -Unique)

    if ($live) {
        $InstallDir = $live[0]
        if (@($live).Count -gt 1) { Write-Warn2 "发现多个在跑的安装: $($live -join ' ; ')；本脚本只升级第一个" }
    } else {
        # 没有在跑的守护：挑“最近还在用”的那一份，避免升级到废弃的旧目录
        $cands = @(
            (Join-Path $env:USERPROFILE "local-ai-gateway"),
            (Join-Path $env:USERPROFILE "local-llm-gateway"),
(Join-Path $env:USERPROFILE "lan-llm-gateway")
        )
        $cands += @(Get-ChildItem $env:USERPROFILE -Directory -ErrorAction SilentlyContinue |
                    Where-Object { Test-Path (Join-Path $_.FullName "gateway-daemon.ps1") } |
                    Select-Object -ExpandProperty FullName)
        $cands = @($cands | Where-Object { Test-Path (Join-Path $_ "gateway-daemon.ps1") } | Select-Object -Unique)
        if ($cands) {
            if ($cands.Count -gt 1) {
                $scored = $cands | ForEach-Object {
                    $log = Join-Path $_ "gateway-daemon.log"
                    $t = if (Test-Path $log) { (Get-Item $log).LastWriteTime } else { Get-Date "2000-01-01" }
                    [pscustomobject]@{ Dir = $_; Seen = $t }
                } | Sort-Object Seen -Descending
                if (@($scored).Count -gt 1) {
                    Write-Warn2 "发现多份安装: $($cands -join ' ; ')"
                    Write-Warn2 "按日志时间选用: $($scored[0].Dir)"
                }
                $InstallDir = $scored[0].Dir
            } else {
                $InstallDir = $cands[0]
            }
        }
    }
}

$DaemonFile = Join-Path $InstallDir "gateway-daemon.ps1"
$RouterFile = Join-Path $InstallDir "router8090.js"

function Write-Step($msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    [+] $msg" -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host "    [!] $msg" -ForegroundColor Yellow }
function Write-Bad($msg)  { Write-Host "    [x] $msg" -ForegroundColor Red }

# 只动本安装目录下的进程，避免误杀别处的网关（比如测试用的第二个实例）
function Stop-Gateway([switch]$Quiet) {
    $esc = [regex]::Escape($InstallDir)
    # 排除自己与全部祖先进程：调用方 shell 的命令行里可能包含同样的关键字，
    # 不排除会把宿主一起杀掉（Windows 上表现为 Job 直接消失）。
    $excl = @($PID); $pp = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
    while ($pp -and $pp.ParentProcessId -and $pp.ParentProcessId -ne 0) {
        $excl += $pp.ParentProcessId
        $pp = Get-CimInstance Win32_Process -Filter "ProcessId=$($pp.ParentProcessId)" -ErrorAction SilentlyContinue
    }
    $victims = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $excl -notcontains $_.ProcessId -and $_.CommandLine -and
        (($_.Name -eq 'node.exe' -and $_.CommandLine -match 'router8090\.js' -and $_.CommandLine -match $esc) -or
         ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'gateway-daemon\.ps1' -and $_.CommandLine -match $esc))
    }
    foreach ($p in $victims) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        if (-not $Quiet) { Write-Ok "已停止 $($p.Name) pid=$($p.ProcessId)" }
    }
    if (-not $victims -and -not $Quiet) { Write-Warn2 "没有发现正在运行的守护/路由进程" }
}

function Start-Gateway {
    $ps = "C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe"
    $null = Start-Process -FilePath $ps `
        -ArgumentList @('-NoProfile','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File',"`"$DaemonFile`"",'-Port',"$Port",'-RateMax','300') `
        -WindowStyle Hidden -PassThru
    Write-Ok "已用新代码拉起守护（端口 $Port）"
}

# ---------------------------------------------------------------- 回滚
if ($Rollback) {
    Write-Step "回滚到最近一次备份"
    if (-not (Test-Path $BackupRoot)) { Write-Bad "没有备份目录: $BackupRoot"; exit 1 }
    $latest = Get-ChildItem $BackupRoot -Directory -Filter "backup-*" |
              Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest) { Write-Bad "$BackupRoot 下没有 backup-* 目录"; exit 1 }
    Write-Host "    使用备份: $($latest.FullName)"
    if ($DryRun) { Write-Ok "预演：会把 skill/ 与 install/ 拷回原位并重启守护"; exit 0 }

    Stop-Gateway -Quiet
    try {
        if (Test-Path (Join-Path $latest.FullName "skill")) {
            New-Item -ItemType Directory -Path $SkillDir -Force | Out-Null
            Copy-Item (Join-Path $latest.FullName "skill\*") $SkillDir -Recurse -Force
            Write-Ok "技能目录已回滚"
        }
        if (Test-Path (Join-Path $latest.FullName "install")) {
            # stable-api-key.txt 等文件被故意收紧成只读，直接覆盖会被拒；逐个补写权限再拷
            $me = "$env:USERDOMAIN\$env:USERNAME"
            $restored = 0
            foreach ($f in Get-ChildItem (Join-Path $latest.FullName "install") -File) {
                $dstFile = Join-Path $InstallDir $f.Name
                try {
                    if (Test-Path $dstFile) { & icacls.exe $dstFile /grant "${me}:(W)" 2>$null | Out-Null }
                    Copy-Item $f.FullName $dstFile -Force
                    $restored++
                } catch {
                    Write-Warn2 "跳过 $($f.Name): $($_.Exception.Message)"
                }
            }
            # 恢复 Key 文件的最小权限（与 setup 保持一致）
            $kf = Join-Path $InstallDir "stable-api-key.txt"
            if (Test-Path $kf) {
                & icacls.exe $kf /inheritance:r /grant:r "${me}:(R)" '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' 2>$null | Out-Null
            }
            Write-Ok "安装目录已回滚（$restored 个文件）"
        }
    } finally {
        # 无论回滚是否完全成功，都必须把网关拉起来，不能让机器停在没有网关的状态
        Start-Gateway
        Start-Sleep -Seconds 6
        try {
            $h = (Invoke-WebRequest $HealthUrl -UseBasicParsing -TimeoutSec 8).Content | ConvertFrom-Json
            Write-Ok "回滚后网关正常（status=$($h.status)）"
        } catch {
            Write-Bad "回滚后网关未应答，请看 $(Join-Path $InstallDir 'gateway-daemon.log')"
            exit 1
        }
    }
    exit 0
}

Write-Host "=== local-llm-gateway 升级到 1.01 ==="
Write-Host "包目录    : $Pkg"
Write-Host "技能目录  : $SkillDir"
Write-Host "安装目录  : $InstallDir（存在则一并升级运行时）"
Write-Host "备份目录  : $BackupDir"
Write-Host "端口      : $Port"
if ($DryRun) { Write-Host "模式      : 预演（不写、不重启）" -ForegroundColor Yellow }

# ---------------------------------------------------------------- 1) 校验
Write-Step "校验包完整性"
$sumFile = Join-Path $Pkg "SHA256SUMS.txt"
if (-not (Test-Path $SrcSkill)) { Write-Bad "找不到 skill 目录: $SrcSkill"; exit 1 }
$files = Get-ChildItem $SrcSkill -File
if ($files.Count -eq 0) { Write-Bad "skill 目录是空的"; exit 1 }

$bad = 0
$expected = @{}
if (Test-Path $sumFile) {
    foreach ($line in Get-Content $sumFile) {
        if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') { $expected[$Matches[2]] = $Matches[1].ToLower() }
    }
}
foreach ($f in $files) {
    $h = (Get-FileHash -Path $f.FullName -Algorithm SHA256).Hash.ToLower()
    if ($expected.Count -gt 0) {
        if (-not $expected.ContainsKey($f.Name)) { Write-Warn2 "$($f.Name) 不在清单中（仍会复制）"; continue }
        if ($expected[$f.Name] -ne $h) { Write-Bad "$($f.Name) 校验不一致"; $bad++ }
    }
    Write-Host ("    {0,-24} {1}" -f $f.Name, $h.Substring(0,16))
}
if ($bad -gt 0) { Write-Bad "包已损坏或有文件被改过，中止。"; exit 1 }
if ($expected.Count -eq 0) { Write-Warn2 "没有 SHA256SUMS.txt，跳过比对（只打印实际哈希）" } else { Write-Ok "全部一致" }

# ---------------------------------------------------------------- 2) 备份
Write-Step "备份现有文件"
if ($DryRun) {
    Write-Ok "预演：会备份 $SkillDir 与 $InstallDir 到 $BackupDir"
} else {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    if (Test-Path $SkillDir) {
        Copy-Item $SkillDir (Join-Path $BackupDir "skill") -Recurse -Force
        Write-Ok "已备份技能目录"
    } else { Write-Warn2 "技能目录不存在，跳过备份（全新安装）" }
    if (Test-Path $InstallDir) {
        # 日志不备份，省空间；其余文件全留
        New-Item -ItemType Directory -Path (Join-Path $BackupDir "install") -Force | Out-Null
        Get-ChildItem $InstallDir -File | Where-Object { $_.Extension -ne ".log" } |
            ForEach-Object { Copy-Item $_.FullName (Join-Path $BackupDir "install") -Force }
        Write-Ok "已备份安装目录（不含 *.log）"
    } else { Write-Warn2 "安装目录不存在，将只升级技能目录" }
}

# ---------------------------------------------------------------- 3) 覆盖技能目录
Write-Step "更新技能目录"
if ($DryRun) {
    Write-Ok "预演：会把 $($files.Count) 个文件复制到 $SkillDir"
} else {
    New-Item -ItemType Directory -Path $SkillDir -Force | Out-Null
    Copy-Item (Join-Path $SrcSkill "*") $SkillDir -Recurse -Force
    Write-Ok "已复制 $($files.Count) 个文件"
}

# ---------------------------------------------------------------- 4) 运行时
$hasInstall = Test-Path $DaemonFile
Write-Step "运行时部署"
if (-not $hasInstall) {
    Write-Warn2 "没有找到 $DaemonFile"
    Write-Warn2 "这是全新机器：请运行 $SrcSkill\setup-lan-gateway.ps1 完成安装"
    Write-Host ""
    Write-Host "升级结果: 技能目录已更新，安装待执行（setup 会处理）"
    exit 0
}
if ($DryRun) {
    Write-Ok "预演：会覆盖 router8090.js / gateway-daemon.ps1 / gateway8090.js / start-gateway.ps1"
    Write-Ok "预演：会停掉现有守护+路由，再用新代码拉起（一次断流）"
    Write-Host ""
    Write-Host "预演结束，未做任何修改。去掉 -DryRun 即正式升级。"
    exit 0
}

Stop-Gateway
Start-Sleep -Milliseconds 800
foreach ($n in @("router8090.js","gateway-daemon.ps1","gateway8090.js")) {
    $s = Join-Path $SrcSkill $n
    if (Test-Path $s) { Copy-Item $s $InstallDir -Force; Write-Ok "已更新 $n" }
}
# 自启入口：确保指向新守护并显式带端口/限流
$launcher = Join-Path $InstallDir "start-gateway.ps1"
@"
# start-gateway.ps1 - logon launcher for the local AI gateway (multi-engine router).
# Keep this file ASCII: PowerShell 5.1 reads UTF-8-without-BOM as GBK.
& (Join-Path `$PSScriptRoot "gateway-daemon.ps1") -Port $Port -RateMax 300
"@ | Set-Content $launcher -Encoding ascii
Write-Ok "已更新 start-gateway.ps1（端口 $Port，限流 300）"

if (-not $SkipRestart) {
    Start-Gateway
} else {
    Write-Warn2 "按要求跳过重启；请稍后手动运行 $launcher"
    exit 0
}

# ---------------------------------------------------------------- 5) 健康检查
Write-Step "健康检查（最多等 40 秒）"
$ok = $false
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Seconds 2
    try {
        $r = Invoke-WebRequest $HealthUrl -UseBasicParsing -TimeoutSec 5
        $hj = $r.Content | ConvertFrom-Json
        $alive = @($hj.upstreams | Where-Object { $_.alive })
        Write-Ok "网关已在 $Port 应答（status=$($hj.status), 绑定=$($hj.bind)）"
        if (@($hj.upstreams).Count -eq 0) {
            Write-Warn2 "还没有发现任何本地引擎（模型未加载？引擎起来后守护会自动接入）"
        } else {
            foreach ($u in $hj.upstreams) {
                $tag = if ($u.alive) { "alive" } else { "unreachable" }
                Write-Host ("    - {0,-10} {1}:{2}  {3}  models={4}" -f $u.name, $u.host, $u.port, $tag, $u.models)
            }
        }
        $ok = $true
        break
    } catch { }
}
if (-not $ok) {
    Write-Bad "40 秒内没能连上 $HealthUrl"
    Write-Host "----- gateway-daemon.log (tail 20) -----"
    $dlog = Join-Path $InstallDir "gateway-daemon.log"
    if (Test-Path $dlog) { Get-Content $dlog -Tail 20 | ForEach-Object { Write-Host "  $_" } }
    else { Write-Host "  (没有日志，守护可能没跑起来)" }
    Write-Host "----------------------------------------"
    Write-Host ""
    Write-Host "回滚: powershell -ExecutionPolicy Bypass -File .\upgrade.ps1 -Rollback"
    exit 1
}

# ---------------------------------------------------------------- 6) 汇总
$key = ""
if (Test-Path (Join-Path $InstallDir "stable-api-key.txt")) {
    $key = (Get-Content (Join-Path $InstallDir "stable-api-key.txt") -Raw).Trim()
}
$ip = (Get-NetIPAddress -AddressFamily IPv4 -PrefixOrigin Dhcp,Manual -ErrorAction SilentlyContinue |
       Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "127.0.0.1" } |
       Select-Object -First 1).IPAddress

Write-Host ""
Write-Host "================ 升级完成 ================"
if ($ip) { Write-Host "Base URL : http://${ip}:${Port}/v1" }
Write-Host "            http://127.0.0.1:${Port}/v1（本机）"
if ($key) { Write-Host "API Key  : $key" } else { Write-Host "API Key  : 未找到 stable-api-key.txt（全新机器请先跑 setup）" }
Write-Host "模型清单 : http://127.0.0.1:${Port}/v1/models"
Write-Host "日志     : $InstallDir\gateway-daemon.log"
Write-Host "备份     : $BackupDir"
Write-Host "回滚     : powershell -ExecutionPolicy Bypass -File .\upgrade.ps1 -Rollback"
Write-Host "=========================================="
