# 排障手册

按**症状**组织。每条给出：现象 → 原因 → 验证方式 → 修复。

- [安装失败](#安装失败)
- [签名校验与运行异常](#签名校验与运行异常)
- [Action 报错](#action-报错)
- [本地脚本报错](#本地脚本报错)
- [备份与恢复](#备份与恢复)
- [仍然无法定位](#仍然无法定位)

---

## 安装失败

### 应用未安装 / INSTALL_FAILED_UPDATE_INCOMPATIBLE

**现象**

```
Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.example.app signatures
do not match previously installed version; ignoring!]
```

或手机上提示「应用未安装」。

**原因** 新包的签名与设备上已安装版本不同。Android 用签名判定「是不是同一个应用」。

**验证**

```bash
# 设备上已安装的签名
adb shell dumpsys package com.example.app | grep -A2 "signatures"

# 新包的签名
apksigner verify --print-certs app-release.apk | grep "SHA-256 digest"
```

两者不一致即确认。

**修复** 卸载旧版后重装：

```bash
adb uninstall com.example.app
adb install app-release.apk
```

⚠️ 应用数据会丢失。能保留数据的前提是设备已 root 且做过完整备份。

---

### 同一版本反复装不上，或装完立刻被覆盖

**原因** 构建与签名用了不同的密钥。典型情形：本地用 `keystore.properties` 签名，
CI 用另一把钥匙签，两者交替安装互相冲突。

**修复** 本地与 CI 必须共用同一把密钥：

```properties
# 项目根 keystore.properties（记得 gitignore）
storeFile=C:/Users/<你>/.android-keys/personal.keystore
storePassword=…
keyAlias=personal
keyPassword=…
```

并确认 CI 的 `AUTOSIGN_KEYSTORE_BASE64` 来自同一个 `personal.keystore`。

---

## 签名校验与运行异常

### 装完闪退，或某些功能失效

**原因** 应用内置了签名校验（自校验、SafetyNet、Play Integrity、服务端绑定包名+签名）。
重签破坏了这些校验。

**验证**

```bash
adb logcat | grep -iE "signature|integrity|attest"
```

**修复** 没有通用方案。可选方向：

- 确认该应用是否允许自建构建（开源项目通常有官方渠道）
- 关闭服务端的签名白名单（仅限你自己控制的服务）
- 接受部分功能不可用

这属于预期行为，不是本工具的缺陷。

---

### `apksigner verify` 显示 `v1=false / v2=false`

**现象**

```
Verifies
Verified using v1 scheme (JAR signing): false
Verified using v2 scheme (APK Signature Scheme v2): false
Verified using v3 scheme (APK Signature Scheme v3): true
```

**原因** 这是**正常结果**，不是签名缺失。`apksigner` 按 `minSdkVersion` 决定启用哪些方案：

| `minSdkVersion` | v1 | v2 | v3 |
|---|:---:|:---:|:---:|
| < 24 | 必需 | 启用 | 启用 |
| 24 – 27 | — | 必需 | 启用 |
| ≥ 28 | — | — | 必需 |

**验证** 查看 `minSdkVersion`：

```bash
aapt dump badging app-release.apk | grep sdkVersion
```

若 `sdkVersion >= 28`，只有 v3 是正确的。

**修复** 无需修复。仅当 `minSdkVersion < 24` 却显示 `v1=false` 时才是问题。

---

### Play Protect 提示「未知来源」或「有害应用」

**原因** 不是签名问题。Play Protect 依据分发渠道与安装来源判断，与签名无关。

**修复** 无法通过签名解决。向用户说明来源，或走正规商店渠道。

---

## Action 报错

### `::error::必须提供 keystore-base64 或 keystore-path 之一`

**原因** 两个密钥输入都没传。

**修复** 检查 `with:` 块。常见错误是 Secret 名拼错，导致取值为空：

```yaml
keystore-base64: ${{ secrets.AUTOSIGN_KEYSTORE_BASE64 }}   # 注意大小写
```

---

### `::error::密钥库解码后为空，请检查 Base64 是否正确`

**原因** Base64 内容损坏。常见于：

- 复制时被编辑器自动换行
- 用了 `base64 -w 76`（带换行），粘贴时丢失
- 把 `.jks` 文件本身当 Base64 粘了进去

**验证** 本地还原测试：

```bash
echo "$B64" | base64 -d > test.jks
keytool -list -keystore test.jks
```

**修复** 重新生成单行 Base64：

```bash
base64 -w0 personal.keystore      # Linux
base64 -i personal.keystore       # macOS（输出本就单行）
```

---

### `::error::找不到 Android SDK（ANDROID_HOME 未设置）`

**原因** runner 上没有 Android SDK，或 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 均未设置。

**修复** 本项目不在 `windows-latest` 上支持。若用自托管 runner，先安装 Android SDK
并设置 `ANDROID_HOME`。

---

### `[XX] 证书指纹与 expected-cert-sha256 不一致，已中止。`

**现象**

```
[XX] 证书指纹与 expected-cert-sha256 不一致，已中止。
     期望: <A>
     实际: <B>
```

**原因** 实际使用的密钥与期望不符。常见原因：

- `AUTOSIGN_KEYSTORE_BASE64` 指向了旧的/错误的密钥库
- `AUTOSIGN_KEY_ALIAS` 指向了密钥库中的另一个别名
- 轮换过密钥但没更新 `SIGNING_CERT_SHA256`

**验证**

```bash
keytool -list -v -keystore personal.keystore -alias personal | grep SHA256
```

**修复** 二选一：修正 Secrets 使其指向正确密钥，或更新 `SIGNING_CERT_SHA256`。
**不要**为了让它通过而删掉这个变量——它是防止错误签名的唯一闸门。

---

### `[XX] 输出文件名冲突（存在多个同名输入），请分批处理`

**原因** 输入目录里有多個同名 APK（如 `v1/app.apk` 与 `v2/app.apk`），
它们会写到同一个输出路径。

**修复** 分批处理，或把产物重命名后再签：

```bash
mkdir -p staged
for f in $(find download -name '*.apk'); do
  cp "$f" "staged/$(dirname "${f#download/}" | tr '/' '_')_$(basename "$f")"
done
```

---

### `[XX] 没有匹配到任何 .apk / .aab: <path>`

**原因** 路径写错，或构建产物名与预期不符。

**验证** 在上一步之后打印产物：

```yaml
      - run: find . -name '*.apk' -not -path './.git/*'
```

**常见坑** 如果 `app/build.gradle` 配了 `signingConfig`，AGP 产出的是
`app-release.apk` 而非 `app-release-unsigned.apk`，路径要相应调整。

---

### `[XX] 有 N 个文件处理失败`

**原因** 汇总信息。真正的错误在同名步骤的日志上方，每条以 `[!!]` 开头。

**修复** 往上翻日志找 `[!!]` 行。`zipalign` / `apksigner` 的原始错误会缩进打印在其后。

---

## 本地脚本报错

### `未找到 keytool`

**原因** 没有 JDK，或 `keytool` 不在 `PATH`。

**修复** 安装 JDK 17+ 并把 `bin` 加入 `PATH`：

```powershell
# 验证
keytool -help
```

---

### `找不到 ~/.android-keys/autosign.properties`

**原因** 还没初始化，或密钥放在了别处。

**修复**

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
```

---

### 全局 Gradle 注入没生效

**验证** 构建日志里应出现 `[autosign] 已为 :app 注入个人签名 (alias=personal)`。

**排查顺序**

1. 文件是否在 `~/.gradle/init.d/autosign.init.gradle`
2. `~/.android-keys/autosign.properties` 是否存在且 `autosign.enabled=true`
3. 是否设置了环境变量 `AUTOSIGN_DISABLE=1`
4. 项目根是否有 `autosign.properties` 把 `autosign.enabled` 设为 `false`
5. 项目是否在 `build.gradle` 里**之后**又显式设置了 `signingConfig`——后设置的会覆盖注入值

**关闭全局注入**

```powershell
Remove-Item "$env:USERPROFILE\.gradle\init.d\autosign.init.gradle"
```

---

### `.apks` 文件被跳过

**原因** `.apks` 是 bundletool 归档，不是 APK。

**修复**

```bash
bundletool build-apks --bundle=app.aab --output=app.apks --ks=... # 直接产出已签名归档
# 或解包后逐个签
```

---

## 备份与恢复

### 解密时报「口令错误，或文件已损坏（HMAC 校验不通过）」

**原因** 口令不对，或文件在传输中损坏。HMAC 会在解密前校验，因此不会解出垃圾数据。

**验证** 比对文件大小与 SHA-256（备份时生成过）：

```bash
sha256sum 个人Android签名密钥备份-*.zip.enc
```

**修复** 用密码管理器里的原始口令重试。若确认口令正确，说明文件损坏，换另一份副本。

---

### 恢复后 `keytool` 打不开密钥库

**原因** 通常是解压路径不对，或 `autosign.properties` 里的密码与实际不匹配。

**验证**

```bash
keytool -list -v -keystore personal.keystore -alias personal
```

**修复** 确认 `android-keys` 目录结构完整（`personal.keystore` + `autosign.properties`
在同一层），且放回的是 `%USERPROFILE%\.android-keys\`。

---

## 仍然无法定位

收集以下信息再提问：

```bash
# 环境
java -version
echo "$ANDROID_HOME"
ls "$ANDROID_HOME/build-tools"

# 产物
apksigner verify --print-certs --verbose app-release.apk
keytool -list -v -keystore personal.keystore -alias personal

# 设备
adb shell dumpsys package <包名> | grep -A2 signatures
```

**提问前请确认**：不要在 issue 里粘贴 keystore 内容、Base64、口令或任何 Secret 值。
证书指纹可以公开，密钥不行。
