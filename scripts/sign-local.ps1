#Requires -Version 5.1
<#
.SYNOPSIS
    autosign —— 用你的个人密钥批量给已编译的 APK 重新签名。

.DESCRIPTION
    对每个 APK 依次执行：zipalign -> apksigner sign -> apksigner verify。
    默认从 ~/.android-keys/autosign.properties 读取密钥与密码。

.PARAMETER Path
    APK 文件，或包含 APK 的目录（会递归查找 *.apk）。

.PARAMETER OutDir
    输出目录，默认 <Path>\signed 或 <APK所在目录>\signed。

.PARAMETER Verify
    只校验签名，不重新签名。

.EXAMPLE
    .\autosign.ps1 -Path .\download\*.apk
    .\autosign.ps1 -Path .\release -OutDir .\signed
    .\autosign.ps1 -Path .\app-release.apk -Verify
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string]$Path,

    [string]$OutDir,
    [string]$Keystore,
    [string]$Alias,
    [string]$StorePass,
    [string]$KeyPass,
    [string]$BuildTools,
    [switch]$Verify
)

$ErrorActionPreference = 'Stop'

function Write-Step  { param($m) Write-Host "`n==> $m" -ForegroundColor Cyan }
function Write-Ok    { param($m) Write-Host "    [OK] $m" -ForegroundColor Green }
function Write-Note  { param($m) Write-Host "    [--] $m" -ForegroundColor DarkGray }
function Write-Warn2 { param($m) Write-Host "    [!!] $m" -ForegroundColor Yellow }
function Write-Err   { param($m) Write-Host "    [XX] $m" -ForegroundColor Red }

# ------------------------------------------------------------ 定位 build-tools
function Resolve-BuildTools {
    param([string]$Explicit)

    if ($Explicit) {
        if (Test-Path -LiteralPath (Join-Path $Explicit 'apksigner.bat')) { return $Explicit }
        throw "指定的 build-tools 目录无效（缺少 apksigner.bat）: $Explicit"
    }

    $roots = @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, "$env:LOCALAPPDATA\Android\Sdk") |
             Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
             Select-Object -Unique

    foreach ($root in $roots) {
        $btRoot = Join-Path $root 'build-tools'
        if (-not (Test-Path -LiteralPath $btRoot)) { continue }

        $candidate = Get-ChildItem -LiteralPath $btRoot -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
                     Sort-Object { [version]$_.Name } -Descending |
                     Select-Object -First 1

        if ($candidate -and (Test-Path -LiteralPath (Join-Path $candidate.FullName 'apksigner.bat'))) {
            return $candidate.FullName
        }
    }

    throw "未找到 Android build-tools（需要 apksigner + zipalign）。`n请安装 Android SDK 的 build-tools，或设置 ANDROID_HOME，或用 -BuildTools 指定目录。"
}

# ------------------------------------------------------------ 读取个人配置
$cfg = @{}
$propsFile = Join-Path $env:USERPROFILE '.android-keys\autosign.properties'
if (Test-Path -LiteralPath $propsFile) {
    Get-Content -LiteralPath $propsFile | ForEach-Object {
        if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)$') { $cfg[$Matches[1]] = $Matches[2] }
    }
}

if (-not $Keystore)  { $Keystore  = $cfg['autosign.storeFile'] }
if (-not $Alias)     { $Alias     = $cfg['autosign.keyAlias'] }
if (-not $StorePass) { $StorePass = $cfg['autosign.storePassword'] }
if (-not $KeyPass)   { $KeyPass   = $cfg['autosign.keyPassword'] }
if (-not $Alias)     { $Alias     = 'personal' }

# ------------------------------------------------------------ 校验参数
if (-not $Verify) {
    if (-not $Keystore) {
        Write-Err '未提供密钥库，且找不到 ~/.android-keys/autosign.properties'
        Write-Note '请先运行 setup.ps1，或用 -Keystore / -StorePass 显式指定。'
        exit 1
    }
    if (-not (Test-Path -LiteralPath $Keystore)) {
        Write-Err "密钥库不存在: $Keystore"
        exit 1
    }
    if (-not $StorePass) {
        Write-Err '缺少密钥库密码（-StorePass 或 autosign.properties）'
        exit 1
    }
    if (-not $KeyPass) { $KeyPass = $StorePass }
}

# ------------------------------------------------------------ 收集 APK
$resolved = Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue
if (-not $resolved) { Write-Err "路径不存在: $Path"; exit 1 }
$target = $resolved.ProviderPath

$apks = if (Test-Path -LiteralPath $target -PathType Container) {
    Get-ChildItem -LiteralPath $target -Filter '*.apk' -Recurse -File
} else {
    Get-Item -LiteralPath $target
}

if (-not $apks) { Write-Err "没有找到任何 .apk: $Path"; exit 1 }

$bt        = Resolve-BuildTools -Explicit $BuildTools
$apksigner = Join-Path $bt 'apksigner.bat'
$zipalign  = Join-Path $bt 'zipalign.exe'

Write-Step "工具链: $bt"
Write-Ok "apksigner : $apksigner"
if (-not $Verify) { Write-Ok "zipalign  : $zipalign" }
Write-Note "待处理 $($apks.Count) 个 APK"

# ------------------------------------------------------------ 输出目录
if (-not $OutDir) {
    $base   = if (Test-Path -LiteralPath $target -PathType Container) { $target } else { Split-Path -Parent $target }
    $OutDir = Join-Path $base 'signed'
}
if (-not $Verify) {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
}

# ------------------------------------------------------------ 主循环
$results = @()

foreach ($apk in $apks) {
    $name = $apk.Name
    Write-Host "`n--- $name" -ForegroundColor White

    if ($Verify) {
        $out = & $apksigner verify --print-certs --verbose $apk.FullName 2>&1
        $code = $LASTEXITCODE
        $out | Select-String -Pattern 'Verifies|SHA-256 digest|Signer #1 certificate DN|ERROR|DOES NOT VERIFY' |
            ForEach-Object { Write-Note $_.Line.Trim() }
        $results += [pscustomobject]@{
            APK    = $name
            Status = if ($code -eq 0) { 'OK' } else { 'FAIL' }
            Detail = if ($code -eq 0) { '签名有效' } else { '校验失败' }
        }
        continue
    }

    $tmp     = Join-Path ([System.IO.Path]::GetTempPath()) ("autosign_" + [guid]::NewGuid().ToString('N'))
    $aligned = Join-Path $tmp 'aligned.apk'
    $output  = Join-Path $OutDir $name
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null

    try {
        # 1) 对齐
        & $zipalign -p -f 4 $apk.FullName $aligned 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "zipalign 失败 (exit=$LASTEXITCODE)" }

        # 2) 签名
        $signOut = & $apksigner sign `
            --ks $Keystore `
            --ks-key-alias $Alias `
            --ks-pass "pass:$StorePass" `
            --key-pass "pass:$KeyPass" `
            --out $output `
            $aligned 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw ("apksigner 失败 (exit=$LASTEXITCODE): " + ($signOut -join ' '))
        }

        # 3) 验证
        $verOut = & $apksigner verify --print-certs $output 2>&1
        $verCode = $LASTEXITCODE
        $sha = ($verOut | Select-String -Pattern 'SHA-256 digest' | Select-Object -First 1)

        if ($verCode -eq 0) {
            Write-Ok "已签名 -> $output"
            if ($sha) { Write-Note $sha.Line.Trim() }
            $results += [pscustomobject]@{
                APK    = $name
                Status = 'OK'
                Detail = if ($sha) { ($sha.Line -replace '.*SHA-256 digest:\s*', '').Trim() } else { '已签名' }
            }
        } else {
            throw '签名后校验未通过'
        }
    }
    catch {
        Write-Err $_.Exception.Message
        $results += [pscustomobject]@{ APK = $name; Status = 'FAIL'; Detail = $_.Exception.Message }
    }
    finally {
        if (-not $KeepTemp -and (Test-Path -LiteralPath $tmp)) {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ------------------------------------------------------------ 汇总
Write-Host "`n=====================================================" -ForegroundColor Magenta
$results | Format-Table -AutoSize | Out-String | Write-Host

$failed = @($results | Where-Object { $_.Status -ne 'OK' })
if ($failed.Count -gt 0) {
    Write-Err "$($failed.Count) 个 APK 处理失败"
    exit 1
}

Write-Ok "全部完成（$($results.Count) 个）"
if (-not $Verify) {
    Write-Host "`n输出目录: $OutDir" -ForegroundColor Green
    Write-Host '注意：签名与原版不同，安装前必须先卸载原应用（数据会丢失）。' -ForegroundColor Yellow
}
