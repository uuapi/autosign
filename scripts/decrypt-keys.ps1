#Requires -Version 5.1
<#
.SYNOPSIS
    解密 backup-keys.ps1 -Encrypt 生成的加密备份。

.DESCRIPTION
    格式: "AUTOSIGN1" | salt(16) | iterations(4) | iv(16) | ciphertext | hmac-sha256(32)
    先校验 HMAC（口令错误或文件损坏会明确报错），再解密。

.EXAMPLE
    .\decrypt-keys.ps1 -File .\个人Android签名密钥备份-20261205-185540.zip.enc
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string]$File,
    [string]$OutFile,
    [string]$Passphrase
)

$ErrorActionPreference = 'Stop'

function Write-Ok  { param($m) Write-Host "    [OK] $m" -ForegroundColor Green }
function Write-Err { param($m) Write-Host "    [XX] $m" -ForegroundColor Red }

$Script:Magic = [Text.Encoding]::ASCII.GetBytes('AUTOSIGN1')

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

    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes(
        $Pass, $salt, [int]$iter, [Security.Cryptography.HashAlgorithmName]::SHA256)
    $mat = $kdf.GetBytes(64)
    $encKey = $mat[0..31]
    $macKey = $mat[32..63]

    $hmac = New-Object Security.Cryptography.HMACSHA256(,$macKey)
    $calc = $hmac.ComputeHash($body)
    $hmac.Dispose()

    $diff = 0
    for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($calc[$i] -bxor $tag[$i]) }
    if ($diff -ne 0) { throw '口令错误，或文件已损坏（HMAC 校验不通过）' }

    $cipher = $Blob[45..($bodyLen - 1)]
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = $encKey; $aes.IV = $iv
    $aes.Mode = [Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [Security.Cryptography.PaddingMode]::PKCS7
    $dec = $aes.CreateDecryptor()
    $plain = $dec.TransformFinalBlock($cipher, 0, $cipher.Length)
    $dec.Dispose(); $aes.Dispose()
    return $plain
}

if (-not (Test-Path -LiteralPath $File)) { Write-Err "文件不存在: $File"; exit 1 }

if (-not $Passphrase) {
    $sec = Read-Host -AsSecureString '请输入加密口令'
    $Passphrase = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}

if (-not $OutFile) {
    $OutFile = if ($File -like '*.enc') { $File.Substring(0, $File.Length - 4) } else { "$File.decrypted.zip" }
}

try {
    $blob = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $File).ProviderPath)
    $plain = Unprotect-Bytes -Blob $blob -Pass $Passphrase
    [IO.File]::WriteAllBytes($OutFile, $plain)
    Write-Ok "已解密 -> $OutFile ($($plain.Length) B)"
    Write-Host ''
    Write-Host '  下一步：解压后把 android-keys 目录放回 %USERPROFILE%\.android-keys\' -ForegroundColor Yellow
    Write-Host '  然后 keytool -list -v -keystore personal.keystore -alias personal 核对指纹' -ForegroundColor Yellow
    Write-Host ''
} catch {
    Write-Err $_.Exception.Message
    exit 1
}
