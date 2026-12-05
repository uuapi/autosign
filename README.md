# autosign

[![Self test](https://github.com/uuapi/autosign/actions/workflows/self-test.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/self-test.yml)
[![Lint workflows](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**自持 Android 签名密钥的自动化签名工具链。** 部署为一个 GitHub 复合 Action，
任何 APK 项目加一行 `uses:` 就能在 CI 里用你自己的密钥签名。

```
你的 APK 项目 ──push──▶ GitHub Actions ──▶ autosign ──▶ 个人密钥签名 ──▶ Release / Artifact
                                              ▲
                                    密钥只在 Secrets 里
```

---

## 目录

- [它解决什么问题](#它解决什么问题)
- [快速开始](#快速开始)
- [四种使用场景](#四种使用场景)
- [工作原理](#工作原理)
- [Action 参考](#action-参考)
- [本地工具链](#本地工具链)
- [备份与恢复](#备份与恢复)
- [安全模型](#安全模型)
- [版本与标签策略](#版本与标签策略)
- [环境要求](#环境要求)
- [项目结构](#项目结构)
- [设计取舍](#设计取舍)

延伸阅读：[架构与实现](docs/architecture.md) · [安全模型](docs/security.md) · [排障手册](docs/troubleshooting.md)

---

## 它解决什么问题

Android 的签名密钥是应用身份。谁持有密钥，谁才能发布"可覆盖升级"的新版本。
把这件事交给 CI 时，会遇到四个具体问题：

| 问题 | 后果 | 本项目的做法 |
|---|---|---|
| 密钥写进 `build.gradle` 或提交进仓库 | 泄露即永久失守，历史 commit 里也删不干净 | 只从 GitHub Secrets 读取，运行时落盘到 `$RUNNER_TEMP`，job 结束销毁 |
| 第三方签名服务替你保管密钥 | 信任外包，且服务不可用时无法发版 | 无外部依赖，runner 自带工具链 |
| 手写 `zipalign` + `apksigner` 脚本 | 顺序错、方案选错、校验漏做 | 封装成 Action，内置顺序与校验 |
| 换了密钥却没人发现 | 用户装不上新版本，或收到错误签名的包 | `expected-cert-sha256` 强制指纹校验，不符即失败 |

核心立场是 **fail-closed**：宁可构建失败，也不产出未通过校验或签名错误的产物。

---

## 快速开始

### 第 1 步 · 生成密钥（只做一次）

```bash
# macOS / Linux
mkdir -p ~/.android-keys
keytool -genkeypair -v -keystore ~/.android-keys/personal.keystore \
  -storetype PKCS12 -alias personal \
  -keyalg RSA -keysize 2048 -validity 36500 \
  -dname "CN=Your Name, O=Personal, C=CN"
```

```powershell
# Windows PowerShell
keytool -genkeypair -v -keystore "$HOME\.android-keys\personal.keystore" `
  -storetype PKCS12 -alias personal `
  -keyalg RSA -keysize 2048 -validity 36500 `
  -dname "CN=Your Name, O=Personal, C=CN"
```

Windows 也可以用一键脚本，它会生成随机强密码、写配置、收紧密钥目录 ACL：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\backup-keys.ps1 -Encrypt -GeneratePassphrase
```

> 密钥库 + 密码就是你应用的身份证。丢了它，已发布的应用**永远无法再升级**。
> 生成后立刻做[加密备份](#备份与恢复)。

### 第 2 步 · 写入 Secrets

把密钥库转成 Base64，然后加到**你要签名的那个仓库**（不是本仓库）：

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("$HOME\.android-keys\personal.keystore")) | Set-Clipboard
```

```bash
base64 -w0 ~/.android-keys/personal.keystore      # Linux
base64 -i ~/.android-keys/personal.keystore       # macOS
```

| Secret | 值 |
|---|---|
| `AUTOSIGN_KEYSTORE_BASE64` | 上面那串 Base64 |
| `AUTOSIGN_KEYSTORE_PASSWORD` | 密钥库密码 |
| `AUTOSIGN_KEY_ALIAS` | `personal` |
| `AUTOSIGN_KEY_PASSWORD` | 密钥密码（PKCS12 下通常与库密码相同） |

建议再加一个**仓库变量**（Variable，不是 Secret）用来锁定密钥身份：

| Variable | 值 |
|---|---|
| `SIGNING_CERT_SHA256` | 证书指纹，取自 `keytool -list -v` 的 `SHA256:` 行 |

```bash
gh secret set AUTOSIGN_KEYSTORE_BASE64   --body "$(cat personal.keystore.b64)"
gh secret set AUTOSIGN_KEYSTORE_PASSWORD --body '你的密码'
gh secret set AUTOSIGN_KEY_ALIAS         --body 'personal'
gh secret set AUTOSIGN_KEY_PASSWORD      --body '你的密码'
gh variable set SIGNING_CERT_SHA256      --body 'BC:92:25:AC:...:B6:1C'
```

### 第 3 步 · 引用

```yaml
      - name: Sign with my personal key
        id: autosign
        uses: uuapi/autosign@v1
        with:
          apk-path: app/build/outputs/apk/release/*.apk
          keystore-base64: ${{ secrets.AUTOSIGN_KEYSTORE_BASE64 }}
          keystore-password: ${{ secrets.AUTOSIGN_KEYSTORE_PASSWORD }}
          key-alias: ${{ secrets.AUTOSIGN_KEY_ALIAS }}
          key-password: ${{ secrets.AUTOSIGN_KEY_PASSWORD }}
          expected-cert-sha256: ${{ vars.SIGNING_CERT_SHA256 }}

      - uses: actions/upload-artifact@v4
        with:
          name: signed-apk
          path: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

之后每次发版，产物自动带上你的签名。

---

## 四种使用场景

| 场景 | 入口 |
|---|---|
| **A. 自己项目**：构建 → 签名 → 发版 | [`examples/build-and-sign.yml`](examples/build-and-sign.yml) |
| **B. 他人发布**：定时拉取 Release → 重签 → 发到自己仓库 | [`examples/resign-upstream.yml`](examples/resign-upstream.yml) |
| **C. 本地构建**：`gradlew assembleRelease` 也带个人签名 | `gradle/autosign.init.gradle`（全局注入，零改动） |
| **D. 存量 APK**：批量重签 / 只校验 | `scripts/sign-local.ps1`、`scripts/sign-apks.sh` |

### A. 自己项目

见 [`examples/build-and-sign.yml`](examples/build-and-sign.yml)。打 tag 时顺带发 Release：

```yaml
      - name: Publish to GitHub Release
        if: startsWith(github.ref, 'refs/tags/')
        uses: softprops/action-gh-release@v2
        with:
          files: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

### B. 他人 Release 自动重签

见 [`examples/resign-upstream.yml`](examples/resign-upstream.yml)，改两行即可：

```yaml
env:
  UPSTREAM_REPO: 'some-org/some-app'   # 上游仓库
  UPSTREAM_ASSET_GLOB: '*.apk'         # asset 模式
```

> ⚠️ 仅对**你有权修改与分发**的应用这样做。重签他人闭源应用再分发可能违反许可协议。

### C. 本地构建共用同一把钥匙

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
```

把 `gradle/autosign.init.gradle` 装进 `~/.gradle/init.d/`。此后本机**任何** Android
项目执行 `gradlew assembleRelease` 都自动使用你的密钥，项目文件零改动，
Groovy 与 Kotlin DSL 均生效。

项目级覆盖：在项目根放 `autosign.properties`

```properties
autosign.enabled=false     # 本项目不自动签
autosign.signDebug=true    # debug 包也用个人密钥
```

临时关闭：`AUTOSIGN_DISABLE=1`。

也可以不走全局注入，把 `gradle/signing.gradle` 复制到项目根，在
`app/build.gradle` 末行 `apply from: "$rootDir/signing.gradle"`。

### D. 批量重签

```powershell
.\scripts\sign-local.ps1 -Path .\download -OutDir .\signed
.\scripts\sign-local.ps1 -Path .\app-release.apk -Verify    # 只校验
```

```bash
INPUT_APK_PATH=./download INPUT_OUTPUT_DIR=./signed ./scripts/sign-apks.sh
```

---

## 工作原理

### 对每个 APK 做什么

```
zipalign -p -f 4      →  apksigner sign  →  apksigner verify --print-certs  →  SHA256SUMS
   4 字节对齐             按 minSdk 选方案       校验并回读指纹                 校验清单
```

对 `.aab` 改用 `jarsigner`（`apksigner` 只处理 APK）。

### 签名方案如何选择

`apksigner` 依据 APK 的 `minSdkVersion` 自动决定启用哪些方案，本项目不手动干预：

| `minSdkVersion` | v1 (JAR) | v2 | v3 | 说明 |
|---|:---:|:---:|:---:|---|
| < 24 | 必需 | 可选 | 可选 | Android 6 及以下只认 v1 |
| 24 – 27 | 不需要 | 必需 | 可选 | v2 自 Android 7.0 引入 |
| ≥ 28 | 不需要 | 不需要 | 必需 | v3 自 Android 9.0 引入，能力覆盖 v2 |

所以一个 `minSdk=29` 的包，`apksigner verify` 显示 `v1=false / v2=false / v3=true`
是**正确结果**，不是签名缺失。

v4 签名被显式关闭（`--v4-signing-enabled false`）——它只服务于增量安装，
会在产物目录里留下无用的 `.idsig` 文件。

### 刻意的行为

| 行为 | 原因 |
|---|---|
| 校验失败的产物**一律删除** | 输出目录里只应存在已通过校验的文件 |
| 同名输入**直接报错** | 两个目录下的 `app.apk` 会写到同一路径，静默覆盖是灾难 |
| 输出目录**自动剪枝** | 指向含历史产物的目录时，不会把上次结果再签一遍 |
| 密码走 `--ks-pass env:` | 不出现在 `ps` 可见的进程参数里 |
| 结果写入 **Job Summary** | 不用翻日志就能看到指纹与失败明细 |

---

## Action 参考

### 输入

| 名称 | 必填 | 默认 | 说明 |
|---|:---:|---|---|
| `apk-path` | ✅ | — | APK 文件、目录或 glob；目录会递归查找 `*.apk` / `*.aab` |
| `keystore-base64` | ⚠️ | `''` | 密钥库 Base64，与 `keystore-path` 二选一 |
| `keystore-path` | ⚠️ | `''` | runner 上已存在的密钥库路径 |
| `keystore-password` | ✅ | — | 密钥库密码 |
| `key-alias` | ✅ | — | 密钥别名 |
| `key-password` | | `''` | 留空则复用 `keystore-password` |
| `output-dir` | | `autosign-out` | 产物目录，相对工作目录 |
| `build-tools-version` | | `''` | 指定版本；留空自动选最高的可用版本 |
| `zipalign` | | `true` | 签名前是否对齐 |
| `fail-on-verify-error` | | `true` | 校验失败是否让步骤失败（产物始终删除） |
| `expected-cert-sha256` | | `''` | 期望指纹；不符立即中止。带冒号大写也可，会自动归一化 |

⚠️ `keystore-base64` 与 `keystore-path` 至少提供一个。

### 输出

| 名称 | 说明 |
|---|---|
| `signed-dir` | 产物目录 |
| `cert-sha256` | 实际签名证书的 SHA-256（小写无冒号） |
| `signed-files` | 已签名文件名，每行一个 |

### 退出语义

| 情况 | 结果 |
|---|---|
| 全部签名并校验通过 | 退出码 0 |
| 任一文件签名或校验失败 | 退出码 1，步骤失败，**不产出**该文件 |
| `expected-cert-sha256` 不匹配 | 立即中止，删除已产出文件 |
| 输入无匹配文件 | 退出码 1 |
| 同名文件冲突 | 该文件计为失败 |

---

## 本地工具链

| 脚本 | 平台 | 用途 |
|---|---|---|
| `scripts/sign-apks.sh` | Linux / macOS（Git Bash 亦可） | 批量签名，Action 的核心实现 |
| `scripts/sign-local.ps1` | Windows | 批量重签 / 只校验 |
| `scripts/setup-local.ps1` | Windows | 生成密钥、写配置、装全局 Gradle 注入 |
| `scripts/backup-keys.ps1` | Windows | 备份 + 回读验证（可选 AES-256 加密） |
| `scripts/decrypt-keys.ps1` | Windows | 解密加密备份 |
| `gradle/autosign.init.gradle` | 全平台 | 全局 Gradle 注入 |
| `gradle/signing.gradle` | 全平台 | 项目内显式引用 |

---

## 备份与恢复

密钥库丢失是不可逆的。备份必须**可验证**——没验证过的备份等于没有备份。

```powershell
.\scripts\backup-keys.ps1 -Encrypt -GeneratePassphrase
```

流程：

1. 用配置里的密码校验 keystore 可读，读取证书指纹
2. 导出 `personal.crt`（不含私钥，可公开）
3. 打包 `.android-keys`（keystore + 密码配置）+ 恢复说明
4. **回读验证**：解包 → 重新 `keytool -list` → 比对指纹
5. **AES-256 加密**：`AES-256-CBC + HMAC-SHA256`，密钥由 `PBKDF2-SHA256`（600000 轮）派生
6. **加密包回读**：解密 → 与原始 zip 比对 SHA-256 → 通过后才删除明文包
7. 口令写入独立文件，与加密包**分开存放**

恢复用独立脚本（不依赖备份脚本本身）：

```powershell
.\scripts\decrypt-keys.ps1 -File 个人Android签名密钥备份-20261205-193702.zip.enc
```

加密格式：

```
"AUTOSIGN1"(9) | salt(16) | iterations(4,LE) | iv(16) | ciphertext | HMAC-SHA256(32)
```

先验 HMAC 再解密，口令错误会明确报错，不会解出垃圾数据。

### 存放建议

| 位置 | 防什么 |
|---|---|
| 密码管理器附件 | 误删、换机 |
| U 盘 / 移动硬盘 | 磁盘故障、勒索软件 |
| 加密云盘 | 火灾、丢失、异地 |

口令与加密包**不要放同一处**——同处存放等于没有加密。

---

## 安全模型

> 完整威胁模型与应急响应见 [`docs/security.md`](docs/security.md)。

**这个仓库可以公开，密钥不行。** 要点：

1. **密钥只在 Secrets 里**。运行时解码到 `$RUNNER_TEMP`（权限 600），
   job 结束由 `if: always()` 步骤删除，runner 本身也是一次性的。
2. **密码不经过命令行参数**，走 `--ks-pass env:`。
3. **不要用 `pull_request_target` 触发签名**——那会把 Secrets 暴露给 fork PR。
   用 `pull_request`，fork PR 默认拿不到任何 Secret。
4. **建议加 Environment 保护**：Settings → Environments → 新建 `release`，
   勾选 Required reviewers，签名 job 设 `environment: release`。
5. **别把 keystore 当 artifact 上传**——公开仓库的 artifact 对任何有读权限的账号可见。
6. **用 `expected-cert-sha256` 锁死密钥身份**，防止 Secrets 被换掉却无人察觉。

GitHub Secrets **不是备份**：值存进去就无法读回明文，它能签名但不能恢复。

---

## 版本与标签策略

| 标签 | 语义 |
|---|---|
| `v1` | 浮动主版本标签，指向最新的 1.x 兼容版本。生产引用用这个 |
| `v1.0.0` | 不可变版本标签，用于审计与复现 |

引用 `@v1` 会随主版本更新自动获得修复。需要完全可复现时改用 `@v1.0.0`。

改动 Action 后需同步移动浮动标签：

```bash
git tag -f -a v1 -m "v1: 指向最新 1.x"
git push -f origin v1
```

---

## 环境要求

| 项 | 要求 |
|---|---|
| Runner | `ubuntu-latest` / `macos-latest`（预装 Android SDK） |
| JDK | 17+（Action 内部会 setup temurin 17） |
| build-tools | 自动选择最高的可用版本；缺失时用 `sdkmanager` 兜底安装 |
| 本地脚本 | Windows PowerShell 5.1+ / PowerShell 7；`sign-apks.sh` 需 bash 4+ |

不支持 Windows runner（`apksigner`/`zipalign` 的路径与执行语义差异未覆盖）。

---

## 项目结构

```
autosign/
├── action.yml                      # 复合 Action（云端核心）
├── docs/
│   ├── architecture.md             # 架构与实现细节
│   ├── security.md                 # 安全模型与威胁模型
│   └── troubleshooting.md          # 排障手册
├── scripts/
│   ├── sign-apks.sh                # 批量签名（Action 的核心实现）
│   ├── sign-local.ps1              # Windows 批量重签
│   ├── setup-local.ps1             # 初始化密钥与全局注入
│   ├── backup-keys.ps1             # 备份 + 回读验证（可选加密）
│   └── decrypt-keys.ps1            # 解密备份
├── gradle/
│   ├── autosign.init.gradle        # 全局 Gradle 注入
│   └── signing.gradle              # 项目内显式引用
├── examples/                       # 示例，不参与本仓库 CI
│   ├── build-and-sign.yml
│   └── resign-upstream.yml
└── .github/workflows/
    ├── self-test.yml               # 自测：造 APK → 签名 → 校验指纹
    └── lint-workflows.yml          # actionlint 守护 workflow 语法
```

---

## 设计取舍

**为什么是复合 Action 而不是 reusable workflow？**
复合 Action 可以插进任意 job 的任意位置，与调用方已有的构建、测试、发布流程共存；
reusable workflow 会接管整个 job，反而降低复用性。

**为什么不用 `android-actions/setup-android`？**
它执行的 `sdkmanager "tools"` 在新版 SDK 仓库中已不存在，实测必然失败。
runner 镜像本就预装 SDK，本项目只校验 `ANDROID_HOME`，缺失时才用 `sdkmanager` 兜底。

**为什么签名放在构建之后，而不是 Gradle `signingConfig`？**
构建与签名解耦后，密钥不需要出现在构建环境的任何配置里，
也不需要为每个项目改 `build.gradle`。代价是产物多一次拷贝。

**为什么不支持 split APK 的 `.apks` 归档？**
`.apks` 是 bundletool 容器而非 APK，需要引入 `bundletool` 与「输出 universal 还是多 split」
的产品决策。当前直接报错并给出指引，避免静默产出不可安装的包。

---

## 许可

MIT，见 [LICENSE](LICENSE)。
