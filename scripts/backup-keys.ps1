#Requires -Version 5.1
<#
.SYNOPSIS
    备份并验证个人签名密钥库，可选 AES-256 加密。

.DESCRIPTION
    1. 用 autosign.properties 里的密码校验 keystore 可读，打印证书指纹
    2. 导出证书 personal.crt（不含私钥，可公开分享）
    3. 把整个 .android-keys 目录（keystore + 密码配置）打包成带时间戳的 zip
    4. 回读验证：解包到临时目录，重新用 keytool 校验并比对指纹
       —— 没验证过的备份等于没有备份
    5. 在压缩包内生成 用途说明.txt（不含密码）

    加 -Encrypt 时额外：
    6. 用 AES-256-CBC + HMAC-SHA256（PBKDF2-SHA256 派生密钥）加密成 .enc
    7. 回读验证：解密到临时文件，与原始 zip 比对 SHA-256
    8. 确认可恢复后删除明文 zip（除非加 -KeepPlain）

.PARAMETER Encrypt
    生成加密包，可安全上传到网盘。

.PARAMETER GeneratePassphrase
    随机生成 32 位口令并写入单独的 口令-请移入密码管理器.txt。

.PARAMETER Passphrase
    直接指定口令（不推荐，会留在命令历史里）。

.PARAMETER Label
    加密文件名前缀，默认「个人Android签名密钥备份」。

.EXAMPLE
    .\backup-keys.ps1 -Encrypt -GeneratePassphrase
#>
[CmdletBinding()]
param(
    [string]$RootDir = $env:USERPROFILE,
    [string]$OutDir  = (Join-Path $env:USERPROFILE 'Documents\android-keys-backup'),
    [switch]$Encrypt,
    [switch]$GeneratePassphrase,
    [string]$Passphrase,
    [string]$Label = '个人Android签名密钥备份',
    [switch]$KeepPlain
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

function Get-CertFingerprint {
    param([string]$Keytool, [string]$Keystore, [string]$Alias, [string]$Password)
    $out = & $Keytool -list -v -keystore $Keystore -alias $Alias -storepass $Password 2>&1
    if ($LASTEXITCODE -ne 0) { throw "keytool 校验失败（密码与密钥库不匹配？）" }
    $line = $out | Select-String -Pattern 'SHA256:|SHA-256:' | Select-Object -First 1
    if (-not $line) { throw '无法从 keytool 输出中解析证书指纹' }
    return (($line.Line -replace '.*SHA-?256:\s*', '').Trim())
}

# ---------------------------------------------------------------- 加密原语
# 格式: "AUTOSIGN1"(9) | salt(16) | iterations(4,LE) | iv(16) | ciphertext | hmac-sha256(32)
# 密钥: PBKDF2-SHA256(passphrase, salt, iter) -> 64B, 前 32B 加密, 后 32B 做 MAC
$Script:Magic = [Text.Encoding]::ASCII.GetBytes('AUTOSIGN1')
$Script:DefaultIterations = 600000

function New-DerivedKeys {
    param([string]$Pass, [byte[]]$Salt, [int]$Iterations)
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes(
        $Pass, $Salt, $Iterations, [Security.Cryptography.HashAlgorithmName]::SHA256)
    $mat = $kdf.GetBytes(64)
    return @{ Enc = $mat[0..31]; Mac = $mat[32..63] }
}

function Protect-Bytes {
    param([byte[]]$Data, [string]$Pass, [int]$Iterations = $Script:DefaultIterations)

    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16; $rng.GetBytes($salt)
    $iv   = New-Object byte[] 16; $rng.GetBytes($iv)
    $rng.Dispose()

    $keys = New-DerivedKeys -Pass $Pass -Salt $salt -Iterations $Iterations

    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = $keys.Enc; $aes.IV = $iv
    $aes.Mode = [Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [Security.Cryptography.PaddingMode]::PKCS7
    $enc = $aes.CreateEncryptor()
    $cipher = $enc.TransformFinalBlock($Data, 0, $Data.Length)
    $enc.Dispose(); $aes.Dispose()

    $ms = New-Object IO.MemoryStream
    $ms.Write($Script:Magic, 0, $Script:Magic.Length)
    $ms.Write($salt, 0, $salt.Length)
    $ms.Write([BitConverter]::GetBytes([uint32]$Iterations), 0, 4)
    $ms.Write($iv, 0, $iv.Length)
    $ms.Write($cipher, 0, $cipher.Length)
    $body = $ms.ToArray()
    $ms.Dispose()

    $hmac = New-Object Security.Cryptography.HMACSHA256(,$keys.Mac)
    $tag = $hmac.ComputeHash($body)
    $hmac.Dispose()

    $out = New-Object byte[] ($body.Length + $tag.Length)
    [Array]::Copy($body, 0, $out, 0, $body.Length)
    [Array]::Copy($tag, 0, $out, $body.Length, $tag.Length)
    return $out
}

function Unprotect-Bytes {
    param([byte[]]$Blob, [string]$Pass)

    if ($Blob.Length -lt 9 + 16 + 4 + 16 + 32) { throw '文件太小，不是有效的加密备份' }
    for ($i = 0; $i -lt $Script:Magic.Length; $i++) {
        if ($Blob[$i] -ne $Script:Magic[$i]) { throw '文件头不匹配，不是 autosign 加密包' }
    }

    $salt = $Blob[9..24]
    $iter = [BitConverter]::ToUInt32($Blob, 25)
    $iv   = $Blob[29..44]
    $bodyLen = $Blob.Length - 32
    $body = $Blob[0..($bodyLen - 1)]
    $tag  = $Blob[$bodyLen..($Blob.Length - 1)]

    $keys = New-DerivedKeys -Pass $Pass -Salt $salt -Iterations $iter
    $hmac = New-Object Security.Cryptography.HMACSHA256(,$keys.Mac)
    $calc = $hmac.ComputeHash($body)
    $hmac.Dispose()

    $diff = 0
    for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($calc[$i] -bxor $tag[$i]) }
    if ($diff -ne 0) { throw '口令错误，或文件已损坏（HMAC 校验不通过）' }

    $cipher = $Blob[45..($bodyLen - 1)]
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = $keys.Enc; $aes.IV = $iv
    $aes.Mode = [Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [Security.Cryptography.PaddingMode]::PKCS7
    $dec = $aes.CreateDecryptor()
    $plain = $dec.TransformFinalBlock($cipher, 0, $cipher.Length)
    $dec.Dispose(); $aes.Dispose()
    return $plain
}

# ---------------------------------------------------------------- 主流程
Write-Host '=====================================================' -ForegroundColor Magenta
Write-Host '  autosign  —— 密钥库备份与验证' -ForegroundColor Magenta
Write-Host '=====================================================' -ForegroundColor Magenta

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

$keytool = (Get-Command keytool -ErrorAction SilentlyContinue).Source
if (-not $keytool) { Write-Err '未找到 keytool，请安装 JDK 并加入 PATH'; exit 1 }

Write-Step '校验密钥库并读取证书指纹'
try {
    $originalFp = Get-CertFingerprint -Keytool $keytool -Keystore $keystore -Alias $keyAlias -Password $storePass
} catch {
    Write-Err $_.Exception.Message
    exit 1
}
Write-Ok "证书 SHA-256: $originalFp"

Write-Step '准备备份内容'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$work  = Join-Path ([System.IO.Path]::GetTempPath()) ("autosign-backup-" + [guid]::NewGuid().ToString('N'))
$stage = Join-Path $work 'android-keys'
New-Item -ItemType Directory -Force -Path $stage | Out-Null

Copy-Item -LiteralPath $keystore -Destination (Join-Path $stage 'personal.keystore') -Force
Copy-Item -LiteralPath $props    -Destination (Join-Path $stage 'autosign.properties') -Force

$crtPath = Join-Path $work 'personal.crt'
& $keytool -exportcert -rfc -keystore $keystore -alias $keyAlias -storepass $storePass -file $crtPath 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $crtPath)) {
    Write-Ok '已导出证书 personal.crt（不含私钥）'
} else {
    Write-Warn2 '导出证书失败（不影响备份）'
}

$usage = @"
# 这是什么

个人 Android 应用的**签名密钥备份**。用于给 fcmfix 等自建 APK 签名，
与 Google Play / 上游官方发布无关。

- 生成时间: $stamp
- 密钥别名: $keyAlias
- 密钥库文件: personal.keystore (PKCS12, RSA 2048)
- 密码配置: autosign.properties （内含明文密码）
- 证书 SHA-256:
  $originalFp

# 恢复步骤

1. 解压后把 android-keys 目录放回用户主目录：

   Windows : %USERPROFILE%\.android-keys\
   Linux   : ~/.android-keys/

2. 验证（密码在 autosign.properties 的 autosign.storePassword）：

   keytool -list -v -keystore personal.keystore -alias $keyAlias

3. 核对输出的 SHA-256 是否等于上面那串。不一致说明不是同一把钥匙，别用。

4. 重新配置 GitHub Secrets（每个要签名的仓库一次）：

   AUTOSIGN_KEYSTORE_BASE64   = base64(personal.keystore)
   AUTOSIGN_KEYSTORE_PASSWORD = autosign.properties 里的密码
   AUTOSIGN_KEY_ALIAS         = $keyAlias
   AUTOSIGN_KEY_PASSWORD      = 同上
   变量 SIGNING_CERT_SHA256   = 上面的证书指纹

# 注意

- 换钥匙会导致已发布应用无法覆盖升级，老用户必须卸载重装。
- 本包含明文密码，未加密时不要上传网盘。
"@
Set-Content -LiteralPath (Join-Path $work '用途说明.txt') -Value $usage -Encoding UTF8
Write-Ok '已生成 用途说明.txt'

Write-Step '打包'
$zip = Join-Path $OutDir "android-keys-backup-$stamp.zip"
Compress-Archive -Path (Join-Path $work '*') -DestinationPath $zip -Force
Write-Ok ("已生成: {0} ({1} B)" -f $zip, (Get-Item -LiteralPath $zip).Length)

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
    Write-Ok '备份可用，指纹一致'
} catch {
    Write-Err "回读验证失败: $($_.Exception.Message)"
    Write-Note "这份备份不可信，请勿依赖: $zip"
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    exit 1
}
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

# ---------------------------------------------------------------- 加密
$encPath = $null
if ($Encrypt) {
    Write-Step 'AES-256 加密'

    $encPath = Join-Path $OutDir ("{0}-{1}.zip.enc" -f $Label, $stamp)

    if ($GeneratePassphrase -and -not $Passphrase) {
        $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
        $Passphrase = -join (1..32 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
        $pwFile = Join-Path $OutDir '口令-请移入密码管理器.txt'
        $pwText = @"
这是加密备份的口令，与 $(Split-Path -Leaf $encPath) 配套使用。

口令:
$Passphrase

请立刻把它存进密码管理器，然后删除本文件。
本文件与加密包不要放在同一处（否则加密没有意义）。
"@
        [IO.File]::WriteAllText($pwFile, $pwText, (New-Object Text.UTF8Encoding($false)))
        Write-Ok "口令已生成并写入: $pwFile"
    } elseif (-not $Passphrase) {
        $sec = Read-Host -AsSecureString '请输入加密口令'
        $Passphrase = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    if ([string]::IsNullOrWhiteSpace($Passphrase) -or $Passphrase.Length -lt 12) {
        Write-Err '口令不能为空且至少 12 位'
        exit 1
    }

    $encPath = Join-Path $OutDir ("{0}-{1}.zip.enc" -f $Label, $stamp)
    $plain = [IO.File]::ReadAllBytes($zip)
    $blob  = Protect-Bytes -Data $plain -Pass $Passphrase
    [IO.File]::WriteAllBytes($encPath, $blob)
    Write-Ok ("已加密: {0} ({1} B)" -f $encPath, (Get-Item -LiteralPath $encPath).Length)

    Write-Step '加密包回读验证（解密 → 比对 SHA-256）'
    $tmpEnc = Join-Path ([System.IO.Path]::GetTempPath()) ("autosign-dec-" + [guid]::NewGuid().ToString('N') + ".zip")
    try {
        $back = Unprotect-Bytes -Blob ([IO.File]::ReadAllBytes($encPath)) -Pass $Passphrase
        [IO.File]::WriteAllBytes($tmpEnc, $back)
        $h1 = (Get-FileHash -LiteralPath $zip    -Algorithm SHA256).Hash
        $h2 = (Get-FileHash -LiteralPath $tmpEnc -Algorithm SHA256).Hash
        if ($h1 -ne $h2) { throw '解密结果与原包不一致' }
        Write-Ok '加密包可正确解密，内容一致'
    } catch {
        Write-Err "加密验证失败: $($_.Exception.Message)"
        Write-Note '已删除不可信的加密包，请重试。'
        Remove-Item -LiteralPath $encPath -Force -ErrorAction SilentlyContinue
        exit 1
    } finally {
        if (Test-Path -LiteralPath $tmpEnc) { Remove-Item -LiteralPath $tmpEnc -Force -ErrorAction SilentlyContinue }
    }

    if (-not $KeepPlain) {
        Remove-Item -LiteralPath $zip -Force
        Write-Ok '已删除明文 zip（加密包验证通过后才删）'
    } else {
        Write-Warn2 "保留了明文 zip: $zip（-KeepPlain）"
    }
}

# ---------------------------------------------------------------- 汇总
Write-Host "`n=====================================================" -ForegroundColor Magenta
Write-Host '  备份完成且已验证' -ForegroundColor Green
Write-Host '=====================================================' -ForegroundColor Magenta
if ($encPath) {
    Write-Host "  加密包   : $encPath"
    Write-Host "  口令文件 : $(Join-Path $OutDir '口令-请移入密码管理器.txt')"
} else {
    Write-Host "  备份文件 : $zip"
}
Write-Host "  证书指纹 : $originalFp"
Write-Host "  别名     : $keyAlias"
Write-Host ''
if ($encPath) {
    Write-Host '  接下来（按顺序）：' -ForegroundColor Yellow
    Write-Host '    1) 把 口令 存进密码管理器，然后删除口令文件'
    Write-Host '    2) 把加密包上传到网盘（可公开传输，没有口令解不开）'
    Write-Host '    3) 再拷一份到 U 盘'
} else {
    Write-Host '  ⚠ 未加密：内含明文密码，不要上传网盘。加 -Encrypt 生成可外传的版本。' -ForegroundColor Red
}
Write-Host ''
