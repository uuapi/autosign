#Requires -Version 5.1
<#
.SYNOPSIS
    备份并验证个人签名密钥库。

.DESCRIPTION
    1. 用 autosign.properties 里的密码校验 keystore 可读，打印证书指纹
    2. 导出证书 personal.crt（不含私钥，可公开分享）
    3. 把整个 .android-keys 目录（keystore + 密码配置）打包成带时间戳的 zip
    4. 回读验证：解包到临时目录，重新用 keytool 校验并比对指纹
       —— 没验证过的备份等于没有备份
    5. 在压缩包内生成 RECOVERY.md 恢复卡片（不含密码）

.PARAMETER RootDir
    密钥所在根目录，默认 $env:USERPROFILE（即 ~/.android-keys）

.PARAMETER OutDir
    备份输出目录，默认 ~/Documents/android-keys-backup

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\backup-keys.ps1
#>
[CmdletBinding()]
param(
    [string]$RootDir = $env:USERPROFILE,
    [string]$OutDir  = (Join-Path $env:USERPROFILE 'Documents\android-keys-backup')
)

$ErrorActionPreference = 'Stop'

function Write-Step { param($m) Write-Host "`n==> $m" -ForegroundColor Cyan }
function Write-Ok   { param($m) Write-Host "    [OK] $m" -ForegroundColor Green }
function Write-Note { param($m) Write-Host "    [--] $m" -ForegroundColor DarkGray }
function Write-Warn2{ param($m) Write-Host "    [!!] $m" -ForegroundColor Yellow }
function Write-Err  { param($m) Write-Host "    [XX] $m" -ForegroundColor Red }

function Normalize-Fingerprint {
    param([string]$Value)
    return ($Value -replace '[: \r\n]', '').ToLowerInvariant()
}

# 从 keytool -list -v 的输出里取证书指纹
function Get-CertFingerprint {
    param([string]$Keytool, [string]$Keystore, [string]$Alias, [string]$Password)
    $out = & $Keytool -list -v -keystore $Keystore -alias $Alias -storepass $Password 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "keytool 校验失败（密码与密钥库不匹配？）: $($out -join ' ')"
    }
    $line = $out | Select-String -Pattern 'SHA256:|SHA-256:' | Select-Object -First 1
    if (-not $line) { throw '无法从 keytool 输出中解析证书指纹' }
    return (($line.Line -replace '.*SHA-?256:\s*', '').Trim())
}

Write-Host '=====================================================' -ForegroundColor Magenta
Write-Host '  autosign  —— 密钥库备份与验证' -ForegroundColor Magenta
Write-Host '=====================================================' -ForegroundColor Magenta

# ---------------------------------------------------------------- 1. 定位
Write-Step '定位密钥库与配置'
$keysDir  = Join-Path $RootDir '.android-keys'
$keystore = Join-Path $keysDir 'personal.keystore'
$props    = Join-Path $keysDir 'autosign.properties'

if (-not (Test-Path -LiteralPath $keystore)) {
    Write-Err "找不到密钥库: $keystore"
    Write-Note '请先运行 scripts\setup-local.ps1 生成密钥。'
    exit 1
}
if (-not (Test-Path -LiteralPath $props)) {
    Write-Err "找不到配置文件: $props（密码无法确定）"
    Write-Note '如果密码还在别处，可手工指定后再备份。'
    exit 1
}

$cfg = @{}
Get-Content -LiteralPath $props | ForEach-Object {
    if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)$') { $cfg[$Matches[1]] = $Matches[2] }
}
$storePass = $cfg['autosign.storePassword']
$keyAlias  = $cfg['autosign.keyAlias']
if (-not $storePass) { Write-Err '配置文件里没有密码，无法验证备份'; exit 1 }
if (-not $keyAlias)  { $keyAlias = 'personal' }
Write-Ok "密钥库: $keystore"
Write-Ok "别名  : $keyAlias"

# ---------------------------------------------------------------- 2. keytool
$keytool = (Get-Command keytool -ErrorAction SilentlyContinue).Source
if (-not $keytool) { Write-Err '未找到 keytool，请安装 JDK 并加入 PATH'; exit 1 }

# ---------------------------------------------------------------- 3. 验证
Write-Step '校验密钥库并读取证书指纹'
try {
    $originalFp = Get-CertFingerprint -Keytool $keytool -Keystore $keystore -Alias $keyAlias -Password $storePass
} catch {
    Write-Err $_.Exception.Message
    exit 1
}
Write-Ok "证书 SHA-256: $originalFp"

# ---------------------------------------------------------------- 4. 暂存
Write-Step '准备备份内容'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
$work    = Join-Path ([System.IO.Path]::GetTempPath()) ("autosign-backup-" + [guid]::NewGuid().ToString('N'))
$stage   = Join-Path $work 'android-keys'
New-Item -ItemType Directory -Force -Path $stage | Out-Null

Copy-Item -LiteralPath $keystore -Destination (Join-Path $stage 'personal.keystore') -Force
Copy-Item -LiteralPath $props    -Destination (Join-Path $stage 'autosign.properties') -Force

# 导出一份公开证书（不含私钥）
$crtPath = Join-Path $work 'personal.crt'
& $keytool -exportcert -rfc -keystore $keystore -alias $keyAlias -storepass $storePass -file $crtPath 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $crtPath)) {
    Write-Ok '已导出证书 personal.crt（不含私钥）'
} else {
    Write-Warn2 '导出证书失败（不影响备份）'
}

# 恢复卡片：只写恢复所需的事实，不写密码
$recovery = @"
# 个人 Android 签名密钥 — 恢复卡片

生成时间: $stamp
证书 SHA-256 指纹:
$originalFp

密钥别名: $keyAlias
密钥库文件: personal.keystore
密码配置: autosign.properties （内含明文密码，本卡片刻意不重复记录）

## 恢复步骤

1. 把 ``android-keys`` 目录放回用户主目录：

   Windows:
     %USERPROFILE%\.android-keys\
   Linux / macOS:
     ~/.android-keys/

2. 确认能用（会要求输入密码，或直接用配置里的密码）：

     keytool -list -v -keystore .android-keys/personal.keystore -alias $keyAlias

3. 核对输出的 SHA-256 指纹是否等于上面那串。
   不一致说明这份不是同一把钥匙，不要用它签名。

4. 重新配置 GitHub Secrets（每个要签名的仓库一次）：

     AUTOSIGN_KEYSTORE_BASE64   = base64(personal.keystore)
     AUTOSIGN_KEYSTORE_PASSWORD = autosign.properties 里的 autosign.storePassword
     AUTOSIGN_KEY_ALIAS         = $keyAlias
     AUTOSIGN_KEY_PASSWORD      = 同上

## 重要提醒

- 这把钥匙一旦更换，已发布应用的老用户无法覆盖升级，必须卸载重装。
- 本压缩包含明文密码，请存放在加密容器或密码管理器中，不要裸传网盘。
"@
Set-Content -LiteralPath (Join-Path $work 'RECOVERY.md') -Value $recovery -Encoding UTF8
Write-Ok '已生成恢复卡片 RECOVERY.md'

# ---------------------------------------------------------------- 5. 打包
Write-Step '打包'
$zip = Join-Path $OutDir "android-keys-backup-$stamp.zip"
Compress-Archive -Path (Join-Path $work '*') -DestinationPath $zip -Force
$size = (Get-Item -LiteralPath $zip).Length
Write-Ok "已生成: $zip ($size 字节)"

# ---------------------------------------------------------------- 6. 回读验证
Write-Step '回读验证（解包 → 重新校验 → 比对指纹）'
$verifyDir = Join-Path $work 'verify'
try {
    Expand-Archive -LiteralPath $zip -DestinationPath $verifyDir -Force

    $vKeystore = Join-Path $verifyDir 'android-keys\personal.keystore'
    $vProps    = Join-Path $verifyDir 'android-keys\autosign.properties'
    if (-not (Test-Path -LiteralPath $vKeystore)) { throw '备份里没有 keystore' }
    if (-not (Test-Path -LiteralPath $vProps))    { throw '备份里没有 autosign.properties' }

    $vCfg = @{}
    Get-Content -LiteralPath $vProps | ForEach-Object {
        if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)$') { $vCfg[$Matches[1]] = $Matches[2] }
    }
    $vFp = Get-CertFingerprint -Keytool $keytool -Keystore $vKeystore -Alias $keyAlias -Password $vCfg['autosign.storePassword']

    if ((Normalize-Fingerprint $vFp) -ne (Normalize-Fingerprint $originalFp)) {
        throw "备份内密钥指纹不一致: $vFp"
    }
    Write-Ok "备份可用，指纹一致"
    Write-Ok "  $vFp"
} catch {
    Write-Err "回读验证失败: $($_.Exception.Message)"
    Write-Note "这份备份不可信，请勿依赖: $zip"
    exit 1
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 7. 汇总
Write-Host "`n=====================================================" -ForegroundColor Magenta
Write-Host '  备份完成且已验证' -ForegroundColor Green
Write-Host '=====================================================' -ForegroundColor Magenta
Write-Host "  备份文件 : $zip"
Write-Host "  证书指纹 : $originalFp"
Write-Host "  别名     : $keyAlias"
Write-Host ''
Write-Host '  接下来请立刻做（否则备份等于没做）：' -ForegroundColor Yellow
Write-Host '    1) 把这个 zip 移进密码管理器 / 加密容器'
Write-Host '    2) 再复制一份到离线介质（U 盘）'
Write-Host '    3) 把上面的证书指纹记进密码管理器，日后核对用'
Write-Host ''
Write-Host '  ⚠ 该 zip 内含明文密码，不要直接传网盘或发聊天工具。' -ForegroundColor Red
Write-Host ''
