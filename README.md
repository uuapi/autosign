<div align="center">

# autosign

**自持 Android 签名密钥的自动化签名工具链**

用你自己的密钥给 APK 签名 · 一行 `uses:` 接入 CI · 无外部服务依赖

[![Self test](https://github.com/uuapi/autosign/actions/workflows/self-test.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/self-test.yml)
[![Lint workflows](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-1.1.1-2ea44f.svg)](CHANGELOG.md)
[![Runner](https://img.shields.io/badge/runner-ubuntu%20%7C%20macOS-informational.svg)](#环境要求)

[快速开始](#快速开始) · [工作原理](#工作原理) · [安全模型](#安全模型) · [排障手册](docs/troubleshooting.md) · [架构详解](docs/architecture.md)

</div>

---

```mermaid
flowchart LR
    P["APK 项目<br/>push / tag"] --> A["GitHub Actions"]
    S["Secrets<br/>keystore · Base64"] -. "解码到临时目录<br/>600 权限" .-> A
    A --> Z["zipalign<br/>4 字节对齐"]
    Z --> G["apksigner sign<br/>按 minSdk 选 v1/v2/v3"]
    G --> V{"verify<br/>回读证书指纹"}
    V -- "通过" --> R["Release / Artifact"]
    V -- "失败" --> F["删除产物<br/>构建失败"]
    style S fill:#1f6feb,color:#fff
    style V fill:#8957e5,color:#fff
    style F fill:#da3633,color:#fff
    style R fill:#238636,color:#fff
```

<div align="center">

| 🔐 **密钥自持** | ⚡ **零外部依赖** | 🛡️ **失败即拦截** |
|:---:|:---:|:---:|
| 只从 GitHub Secrets 读取<br/>落盘到临时目录，job 结束销毁 | runner 自带工具链<br/>不依赖第三方签名服务 | 校验不通过就删产物<br/>指纹不符立即中止 |
| **📦 多形态支持** | **🔍 可核对** | **💾 可恢复** |
| APK / AAB / 目录 / glob<br/>批量处理 | 输出证书指纹<br/>支持强制校验 | 备份 + 回读验证<br/>可选 AES-256 加密 |

</div>

---

## 它解决什么问题

Android 的签名密钥是应用身份——谁持有密钥，谁才能发布可覆盖升级的新版本。
把它交给 CI 时会遇到四个具体问题：

| 问题 | 后果 | 本项目的做法 |
|---|---|---|
| 密钥写进 `build.gradle` 或提交进仓库 | 泄露即永久失守，历史 commit 删不干净 | 只从 Secrets 读取，运行时落盘到 `$RUNNER_TEMP`，job 结束销毁 |
| 交给第三方签名服务保管 | 信任外包；服务挂了就无法发版 | 无外部依赖，runner 自带工具链 |
| 手写 `zipalign` + `apksigner` 脚本 | 顺序错、方案选错、校验漏做 | 封装为 Action，内置顺序与校验 |
| 换了密钥却无人察觉 | 用户装不上，或收到错误签名的包 | `expected-cert-sha256` 强制校验，不符即失败 |

核心立场是 **fail-closed**：宁可构建失败，也不产出未通过校验或签名错误的产物。

---

## 快速开始

### ① 生成密钥（只做一次）

```bash
mkdir -p ~/.android-keys
keytool -genkeypair -v -keystore ~/.android-keys/personal.keystore \
  -storetype PKCS12 -alias personal \
  -keyalg RSA -keysize 2048 -validity 36500 \
  -dname "CN=Your Name, O=Personal, C=CN"
```

<details>
<summary>Windows 一键脚本（生成 + 备份 + 全局 Gradle 注入）</summary>

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\backup-keys.ps1 -Encrypt -GeneratePassphrase
```

</details>

> ⚠️ 密钥库 + 密码就是你应用的身份证。丢了它，已发布的应用**永远无法再升级**。
> 生成后立刻做[加密备份](#备份与恢复)。

### ② 写入 Secrets

```powershell
# Windows
[Convert]::ToBase64String([IO.File]::ReadAllBytes("$HOME\.android-keys\personal.keystore")) | Set-Clipboard
```

```bash
base64 -w0 ~/.android-keys/personal.keystore      # Linux
base64 -i ~/.android-keys/personal.keystore       # macOS
```

加到**你要签名的那个仓库**（不是本仓库）：

| Secret | 值 |
|---|---|
| `AUTOSIGN_KEYSTORE_BASE64` | 上面那串 Base64 |
| `AUTOSIGN_KEYSTORE_PASSWORD` | 密钥库密码 |
| `AUTOSIGN_KEY_ALIAS` | `personal` |
| `AUTOSIGN_KEY_PASSWORD` | 密钥密码（PKCS12 下通常与库密码相同） |

再补一个**仓库变量**锁定密钥身份：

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

### ③ 引用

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

      - uses: actions/upload-artifact@v7
        with:
          name: signed-apk
          path: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

之后每次发版，产物自动带上你的签名。

---

## 四种使用场景

| 场景 | 入口 |
|---|---|
| **A. 自己项目** · 构建 → 签名 → 发版 | [`examples/build-and-sign.yml`](examples/build-and-sign.yml) |
| **B. 他人发布** · 定时拉取 Release → 重签 → 发到自己仓库 | [`examples/resign-upstream.yml`](examples/resign-upstream.yml) |
| **C. 本地构建** · `gradlew assembleRelease` 也带个人签名 | `gradle/autosign.init.gradle`（全局注入，零改动） |
| **D. 存量 APK** · 批量重签 / 只校验 | `scripts/sign-local.ps1`、`scripts/sign-apks.sh` |

<details>
<summary><b>A. 自己项目</b> — 打 tag 时顺带发 Release</summary>

```yaml
      - name: Publish to GitHub Release
        if: startsWith(github.ref, 'refs/tags/')
        uses: softprops/action-gh-release@v3
        with:
          files: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

</details>

<details>
<summary><b>B. 他人 Release 自动重签</b> — 改两行即可</summary>

```yaml
env:
  UPSTREAM_REPO: 'some-org/some-app'   # 上游仓库
  UPSTREAM_ASSET_GLOB: '*.apk'         # asset 模式
```

> ⚠️ 仅对**你有权修改与分发**的应用这样做。重签他人闭源应用再分发可能违反许可协议。

</details>

<details>
<summary><b>C. 本地构建共用同一把钥匙</b></summary>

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

</details>

<details>
<summary><b>D. 批量重签</b></summary>

```powershell
.\scripts\sign-local.ps1 -Path .\download -OutDir .\signed
.\scripts\sign-local.ps1 -Path .\app-release.apk -Verify    # 只校验
```

```bash
INPUT_APK_PATH=./download INPUT_OUTPUT_DIR=./signed ./scripts/sign-apks.sh
```

</details>

---

## 工作原理

```mermaid
sequenceDiagram
    autonumber
    participant CI as GitHub Actions
    participant AS as autosign
    participant SDK as build-tools
    participant OUT as 产物

    CI->>AS: apk-path + Secrets（环境变量）
    AS->>AS: Base64 解码 → RUNNER_TEMP/keystore.jks (600)
    AS->>SDK: zipalign -p -f 4
    SDK-->>AS: aligned.apk
    AS->>SDK: apksigner sign（ks-pass env:）
    SDK-->>AS: 已签名 APK
    AS->>SDK: apksigner verify --print-certs
    SDK-->>AS: 证书指纹
    alt 指纹匹配 expected-cert-sha256
        AS->>OUT: 保留产物 + SHA256SUMS
        AS->>CI: outputs + Job Summary
    else 不匹配或校验失败
        AS->>OUT: 删除产物
        AS->>CI: 退出码 1
    end
    AS->>AS: if always() 删除临时密钥库
```

### 签名方案如何选择

`apksigner` 依据 APK 的 `minSdkVersion` 自动决定启用哪些方案，本项目不手动干预：

| `minSdkVersion` | v1 (JAR) | v2 | v3 | 说明 |
|---|:---:|:---:|:---:|---|
| < 24 | 必需 | 可选 | 可选 | Android 6 及以下只认 v1 |
| 24 – 27 | 不需要 | 必需 | 可选 | v2 自 Android 7.0 引入 |
| ≥ 28 | 不需要 | 不需要 | 必需 | v3 自 Android 9.0 引入，能力覆盖 v2 |

所以 `minSdk=29` 的包显示 `v1=false / v2=false / v3=true` 是**正确结果**，不是签名缺失。

v4 被显式关闭——它只服务于 `adb install --incremental`，会在产物目录留下无用的 `.idsig`。

### 刻意的行为

| 行为 | 原因 |
|---|---|
| 校验失败的产物**一律删除** | 输出目录里只应存在已通过校验的文件 |
| 同名输入**直接报错** | 两个目录下的 `app.apk` 会写到同一路径，静默覆盖是灾难 |
| 输出目录**自动剪枝** | 指向含历史产物的目录时，不会把上次结果再签一遍 |
| 密码走 `--ks-pass env:` | 不出现在 `ps` 可见的进程参数里 |
| 结果写入 **Job Summary** | 不翻日志就能看到指纹与失败明细 |

---

## 安全模型

```mermaid
flowchart TB
    subgraph T1["✅ 信任"]
        GH["GitHub 平台<br/>Secrets 存储 · 日志打码"]
        RUN["托管 Runner 镜像"]
    end
    subgraph T2["⚠️ 部分信任"]
        TH["第三方 Action"]
        DP["构建依赖"]
    end
    subgraph T3["❌ 不信任"]
        FK["Fork PR"]
        VS["公开访客"]
    end
    T1 --> T2 --> T3
    style T1 fill:#238636,color:#fff
    style T2 fill:#9e6a03,color:#fff
    style T3 fill:#da3633,color:#fff
```

**这个仓库可以公开，密钥不行。** 要点：

1. **密钥只在 Secrets 里**。运行时解码到 `$RUNNER_TEMP`（600 权限），
   job 结束由 `if: always()` 删除，runner 本身也是一次性的。
2. **密码不经过命令行参数**，走 `--ks-pass env:`。
3. **不要用 `pull_request_target` 触发签名**——那会把 Secrets 暴露给 fork PR。
4. **建议加 Environment 保护**：Settings → Environments → `release`，
   勾选 Required reviewers，签名 job 设 `environment: release`。
5. **别把 keystore 当 artifact 上传**——公开仓库的 artifact 对有读权限的账号可见。
6. **用 `expected-cert-sha256` 锁死密钥身份**，防止 Secrets 被换掉却无人察觉。

> GitHub Secrets **不是备份**：值存进去就无法读回明文，它能签名但不能恢复。

完整威胁模型（11 项）、可见性矩阵与泄露应急响应见 [**docs/security.md**](docs/security.md)。

---

## Action 参考

<details open>
<summary><b>输入</b></summary>

| 名称 | 必填 | 默认 | 说明 |
|---|:---:|---|---|
| `apk-path` | ✅ | — | APK 文件、目录或 glob；目录会递归查找 `*.apk` / `*.aab` |
| `keystore-base64` | ⚠️ | `''` | 密钥库 Base64，与 `keystore-path` 二选一 |
| `keystore-path` | ⚠️ | `''` | runner 上已存在的密钥库路径 |
| `keystore-password` | ✅ | — | 密钥库密码 |
| `key-alias` | ✅ | — | 密钥别名 |
| `key-password` | | `''` | 留空则复用 `keystore-password` |
| `output-dir` | | `autosign-out` | 产物目录，相对工作目录 |
| `build-tools-version` | | `''` | 指定版本；留空自动选最高可用版本 |
| `zipalign` | | `true` | 签名前是否对齐 |
| `fail-on-verify-error` | | `true` | 校验失败是否让步骤失败（产物始终删除） |
| `expected-cert-sha256` | | `''` | 期望指纹；不符立即中止。带冒号大写也可，会自动归一化 |

</details>

<details>
<summary><b>输出</b></summary>

| 名称 | 说明 |
|---|---|
| `signed-dir` | 产物目录 |
| `cert-sha256` | 实际签名证书的 SHA-256（小写无冒号） |
| `signed-files` | 已签名文件名，每行一个 |

</details>

<details>
<summary><b>退出语义</b></summary>

| 情况 | 结果 |
|---|---|
| 全部签名并校验通过 | 退出码 0 |
| 任一文件签名或校验失败 | 退出码 1，步骤失败，**不产出**该文件 |
| `expected-cert-sha256` 不匹配 | 立即中止，删除已产出文件 |
| 输入无匹配文件 | 退出码 1 |
| 同名文件冲突 | 该文件计为失败 |

</details>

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

```mermaid
flowchart LR
    A["keystore + 密码配置"] --> B["打包 zip"]
    B --> C{"解包回读<br/>比对指纹"}
    C -- "一致" --> D["AES-256 加密"]
    C -- "不一致" --> X["中止，不留备份"]
    D --> E{"解密回读<br/>比对 SHA-256"}
    E -- "一致" --> F["删除明文 zip<br/>保留 .enc"]
    E -- "不一致" --> X
    style F fill:#238636,color:#fff
    style X fill:#da3633,color:#fff
```

加密格式：

```
"AUTOSIGN1"(9) | salt(16) | iterations(4,LE) | iv(16) | ciphertext | HMAC-SHA256(32)
```

AES-256-CBC + HMAC-SHA256，密钥由 PBKDF2-SHA256（600000 轮）派生。
先验 HMAC 再解密，口令错误会明确报错，不会解出垃圾数据。

恢复用独立脚本（不依赖备份脚本本身）：

```powershell
.\scripts\decrypt-keys.ps1 -File 个人Android签名密钥备份-20261205-193702.zip.enc
```

### 存放建议

| 位置 | 防什么 |
|---|---|
| 密码管理器附件 | 误删、换机 |
| U 盘 / 移动硬盘 | 磁盘故障、勒索软件 |
| 加密云盘 | 火灾、丢失、异地 |

口令与加密包**不要放同一处**——同处存放等于没有加密。

---

## 方案对比

| | 手写脚本 | 第三方签名服务 | Play App Signing | **autosign** |
|---|:---:|:---:|:---:|:---:|
| 密钥归属 | 自己 | **服务方** | **Google** | 自己 |
| 外部依赖 | 无 | 有 | 有 | 无 |
| 服务不可用时可发版 | ✅ | ❌ | — | ✅ |
| 内置校验 | 需自己写 | 视服务 | — | ✅ |
| 指纹强制校验 | 需自己写 | 少见 | — | ✅ |
| 适合自建分发 | ✅ | ✅ | ❌ | ✅ |
| 换钥匙后老用户 | 需重装 | 需重装 | 无感 | 需重装 |

---

## 版本与标签策略

| 标签 | 语义 |
|---|---|
| `v1` | 浮动主版本标签，指向最新 1.x 兼容版本。生产引用用这个 |
| `v1.1.1` | 不可变版本标签，用于审计与复现 |

标签有独立规则：`refs/tags/v*.*.*` 禁止删除与更新，`v1` 允许强推以跟随最新版本。
需要完全可复现时改用 `@v1.1.1`。

---

## 环境要求

| 项 | 要求 |
|---|---|
| Runner | `ubuntu-latest` / `macos-latest`（预装 Android SDK） |
| JDK | 17+（Action 内部会 setup temurin 17） |
| build-tools | 自动选最高可用版本；缺失时用 `sdkmanager` 兜底安装 |
| 本地脚本 | Windows PowerShell 5.1+ / PowerShell 7；`sign-apks.sh` 需 bash 4+ |

不支持 Windows runner（`apksigner` / `zipalign` 的路径与执行语义差异未覆盖）。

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
└── .github/workflows/
    ├── self-test.yml               # 自测：造 APK → 签名 → 校验指纹 → 负向测试
    └── lint-workflows.yml          # actionlint 守护 workflow 语法
```

---

## 设计取舍

| 决策 | 理由 |
|---|---|
| 复合 Action 而非 reusable workflow | 可插进任意 job 的任意位置，与调用方已有流程共存 |
| 不用 `android-actions/setup-android` | 它执行的 `sdkmanager "tools"` 在新版 SDK 仓库中已不存在，实测必然失败 |
| 签名放在构建之后而非 `signingConfig` | 密钥不进构建环境，也不用为每个项目改 `build.gradle` |
| 不支持 `.apks` 归档 | 需要 bundletool 与「universal 还是多 split」的产品决策；当前直接报错并给出指引 |

---

<div align="center">

**[MIT License](LICENSE)** · 文档：[架构](docs/architecture.md) · [安全](docs/security.md) · [排障](docs/troubleshooting.md) · [变更](CHANGELOG.md)

<sub>签名密钥是你应用的身份证 —— 请像对待身份证一样对待它。</sub>

</div>
