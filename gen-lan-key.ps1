# =============================================================
# gen-lan-key.ps1 — 生成稳定局域网 API Key（sk-lm-<64位hex>）
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\gen-lan-key.ps1
#   powershell -ExecutionPolicy Bypass -File .\gen-lan-key.ps1 -OutFile D:\gw\stable-api-key.txt
#   powershell -ExecutionPolicy Bypass -File .\gen-lan-key.ps1 -Force   # 强制重新生成
# =============================================================
param(
    [string]$OutFile = (Join-Path $PSScriptRoot "stable-api-key.txt"),
    [switch]$Force
)

if ((Test-Path $OutFile) -and -not $Force) {
    Write-Host "Key 已存在: $OutFile（如需重新生成请加 -Force）"
    exit 0
}

# .NET Framework (PS 5.1) 没有 RandomNumberGenerator.Fill，统一走 Create().GetBytes()
$bytes = New-Object byte[] 32
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes)
$rng.Dispose()
if (($bytes | Where-Object { $_ -ne 0 }).Count -lt 32) {
    throw "随机数生成失败：得到的 Key 不是 256 位全随机，拒绝写入（检查 .NET 环境）"
}
$hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
$key = "sk-lm-$hex"

$dir = Split-Path $OutFile -Parent
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
[System.IO.File]::WriteAllText($OutFile, $key + [Environment]::NewLine)

Write-Host "生成: $key"
Write-Host "保存: $OutFile"
Write-Host "警告: 此 Key 等同密码——拿到它就能消耗这台机器的算力和电费，请妥善保管。"
