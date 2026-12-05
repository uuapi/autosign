# apk-autosign

[![Self test](https://github.com/uuapi/autosign/actions/workflows/self-test.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/self-test.yml)
[![Lint workflows](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml/badge.svg)](https://github.com/uuapi/autosign/actions/workflows/lint-workflows.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

用**你自己的密钥**给 APK 自动签名 —— 部署在 GitHub 上，任何新项目一行引用就生效。

```
你的 APK 项目  ──push──▶  GitHub Actions  ──▶  apk-autosign  ──▶  个人密钥签名 ──▶  Release / Artifact
                                                    ▲
                                          密钥库存在 Secrets 里
```

| 场景 | 用什么 |
|---|---|
| 自己写的 APK 项目，构建后自动签 | 复合 Action `uses: uuapi/autosign@v1` |
| 别人的 GitHub Release 想自动重签 | `examples/resign-upstream.yml` |
| 本地 `gradlew assembleRelease` 也想带上个人签名 | `gradle/autosign.init.gradle`（全局注入） |
| 手上已有一堆 APK 要批量重签 | `scripts/sign-local.ps1`（Windows）/ `scripts/sign-apks.sh`（Linux/macOS） |

---

## 一、5 分钟上手

### 第 1 步：生成你自己的密钥库（只做一次）

在本地任意装了 JDK 的机器上：

```powershell
# Windows PowerShell
keytool -genkeypair -v -keystore "$HOME\.android-keys\personal.keystore" `
  -storetype PKCS12 -alias personal `
  -keyalg RSA -keysize 2048 -validity 36500 `
  -dname "CN=Your Name, O=Personal, C=CN"
```

```bash
# macOS / Linux
mkdir -p ~/.android-keys
keytool -genkeypair -v -keystore ~/.android-keys/personal.keystore \
  -storetype PKCS12 -alias personal \
  -keyalg RSA -keysize 2048 -validity 36500 \
  -dname "CN=Your Name, O=Personal, C=CN"
```

> 会提示你设置密码。**这个密钥库文件 + 密码就是你的"个人签名"本身**，
> 请立刻离线备份（U 盘 / 密码管理器 / 加密云盘）。
> 丢了它，你就永远无法再升级用这把钥匙签过的应用。

Windows 用户也可以直接跑一键脚本，它会帮你随机生成强密码、写好配置、收紧密钥目录权限：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
```

生成后**立刻**备份（会回读验证，确保备份真的能用）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\backup-keys.ps1
```

### 第 2 步：转成 Base64 并存入 GitHub Secrets

```powershell
# Windows：直接进剪贴板
[Convert]::ToBase64String([IO.File]::ReadAllBytes("$HOME\.android-keys\personal.keystore")) | Set-Clipboard
```

```bash
# macOS
base64 -i ~/.android-keys/personal.keystore | pbcopy
# Linux
base64 -w0 ~/.android-keys/personal.keystore
```

然后到**你将要运行签名的那个仓库**（不是本仓库）添加 4 个 Secret：

| Secret 名 | 值 |
|---|---|
| `AUTOSIGN_KEYSTORE_BASE64` | 上面那串 Base64 |
| `AUTOSIGN_KEYSTORE_PASSWORD` | 密钥库密码 |
| `AUTOSIGN_KEY_ALIAS` | `personal`（或你自定义的别名） |
| `AUTOSIGN_KEY_PASSWORD` | 密钥密码（PKCS12 通常与库密码相同） |

用 GitHub CLI 更快：

```bash
gh secret set AUTOSIGN_KEYSTORE_BASE64  --body "$(cat personal.keystore.b64)"
gh secret set AUTOSIGN_KEYSTORE_PASSWORD --body '你的密码'
gh secret set AUTOSIGN_KEY_ALIAS         --body 'personal'
gh secret set AUTOSIGN_KEY_PASSWORD      --body '你的密码'
```

### 第 3 步：在项目里引用

本仓库已部署在 `uuapi/autosign`，在**任意 APK 项目**的
`.github/workflows/build.yml` 里加一步：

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

      - uses: actions/upload-artifact@v4
        with:
          name: signed-apk
          path: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

完事。以后这个项目每次发版，产物都会带上你的签名。

---

## 二、三种典型用法

### A. 自己的项目：构建 → 签名 → 发版

见 [`examples/build-and-sign.yml`](examples/build-and-sign.yml)，核心就是上面那一段。
打 tag 时顺带发 Release：

```yaml
      - name: Publish to GitHub Release
        if: startsWith(github.ref, 'refs/tags/')
        uses: softprops/action-gh-release@v2
        with:
          files: ${{ steps.autosign.outputs.signed-dir }}/*.apk
```

### B. 别人的 Release：定时拉取 → 重签 → 发布到你的仓库

见 [`examples/resign-upstream.yml`](examples/resign-upstream.yml)。
改两个变量即可：

```yaml
env:
  UPSTREAM_REPO: 'some-org/some-app'   # 上游仓库
  UPSTREAM_ASSET_GLOB: '*.apk'         # 上游 asset 模式
```

它会每天拉最新 release、重签、然后以 `autosign-<上游tag>-<日期>` 为 tag 发到你自己的 Release 里。

> ⚠️ 只对**你有权修改和分发**的应用这么做。重签他人的闭源应用再分发，
> 可能违反其许可协议。

### C. 本地开发也用同一把钥匙

**方式 1：全局 Gradle 注入（推荐，零侵入）**

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local.ps1
```

它会把 `gradle/autosign.init.gradle` 安装到 `~/.gradle/init.d/`。
此后本机**任何** Android 项目执行 `gradlew assembleRelease` 都会自动使用你的密钥，
项目文件一行都不用改，Groovy / Kotlin DSL 都生效。

在项目根放一个 `autosign.properties` 可以覆盖或关闭：

```properties
autosign.enabled=false          # 这个项目不自动签
autosign.signDebug=true         # debug 包也用个人密钥
```

临时关闭：设置环境变量 `AUTOSIGN_DISABLE=1`。

**方式 2：项目内显式引用**

把 `gradle/signing.gradle` 复制到项目根，然后在 `app/build.gradle` **最后一行**：

```groovy
apply from: "$rootDir/signing.gradle"
```

密钥和密码仍然从 `~/.android-keys/` 读取，不会进仓库。

**方式 3：批量重签已编译好的 APK**

```powershell
.\scripts\sign-local.ps1 -Path .\download -OutDir .\signed
.\scripts\sign-local.ps1 -Path .\app-release.apk -Verify   # 只校验
```

```bash
INPUT_APK_PATH=./download INPUT_OUTPUT_DIR=./signed ./scripts/sign-apks.sh
```

---

## 三、Action 输入 / 输出

### 输入

| 名称 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `apk-path` | ✅ | — | APK 文件、目录或 glob，支持一次签多个 |
| `keystore-base64` | ⚠️ | `''` | 密钥库 Base64，与 `keystore-path` 二选一 |
| `keystore-path` | ⚠️ | `''` | runner 上已有的密钥库路径 |
| `keystore-password` | ✅ | — | 密钥库密码 |
| `key-alias` | ✅ | — | 密钥别名 |
| `key-password` | | `''` | 留空则复用 `keystore-password` |
| `output-dir` | | `autosign-out` | 签名产物目录 |
| `build-tools-version` | | `''` | 留空自动选最新可用版本 |
| `zipalign` | | `true` | 签名前是否对齐 |
| `fail-on-verify-error` | | `true` | 校验失败是否让步骤失败 |
| `expected-cert-sha256` | | `''` | 期望的证书指纹。设置后若实际密钥不符立即中止，防止 Secrets 配错 |

### 输出

| 名称 | 说明 |
|---|---|
| `signed-dir` | 签名产物目录 |
| `cert-sha256` | 签名证书 SHA-256 指纹（用来核对是不是同一把钥匙） |
| `signed-files` | 已签名文件名，每行一个 |

### 它到底做了什么

对每个 APK：

1. `zipalign -p -f 4` —— 4 字节对齐
2. `apksigner sign` —— 按 `minSdkVersion` 自动选择 v1/v2/v3 签名方案
3. `apksigner verify --print-certs` —— 校验并回读证书指纹
4. 生成 `SHA256SUMS` 校验清单

对 `.aab` 用 `jarsigner` 重签（`apksigner` 只处理 APK）。

几个刻意的行为：

- **校验失败一律删除产物**，输出目录里永远只会留下通过校验的文件
- **同名输入直接报错**，不会让两个不同目录下的 `app.apk` 静默互相覆盖
- **输出目录自动剪枝**，指向包含历史产物的目录时不会把上次的结果再签一遍
- 结果同时写入 Actions 的 **Job Summary**，不用翻日志就能看到签名结果和指纹

---

## 四、安全须知

**这个仓库可以公开，但密钥不行。** 关键点：

1. **密钥库只存在 Secrets 里**。Action 运行时把它解码到 `$RUNNER_TEMP`（权限 600），
   job 结束由 `if: always()` 步骤删除，且 runner 本身是一次性的。
2. **绝不要 `echo` 密码或 Base64**。GitHub 会自动打码 Secret，但自己别主动打印。
3. **密码不经过命令行参数**。签名时用 `apksigner --ks-pass env:AUTOSIGN_KS_PASS`，
   密码通过环境变量传递，不会出现在 `ps` 能看到的进程参数里。
   （例外：`.aab` 走 `jarsigner`，它没有等价的环境变量方案。）
4. **用 `expected-cert-sha256` 上保险**。把正确指纹写进 workflow 后，一旦 Secrets
   被换成别的密钥，构建会立刻失败而不是静默产出错误签名的包：

   ```yaml
   expected-cert-sha256: 32:89:30:99:07:01:B2:2A:...:26:A9:A8
   ```

   指纹可以从 `keytool -list -v -keystore personal.keystore` 的 `SHA256:` 行复制，
   带冒号大写也没关系（工具会归一化）。
5. **不要用 `pull_request_target` 触发签名**。那会把 Secrets 暴露给来自 fork 的 PR。
   用 `pull_request` —— fork PR 默认拿不到任何 Secret。
6. **建议加 Environment 保护**（Settings → Environments → 新建 `release`）：
   勾选 Required reviewers，并把签名 job 设为 `environment: release`。
   这样每次签名都要你手动点确认，等于给密钥上了第二把锁。
7. **别上传 keystore 作为 artifact**。Artifact 在公开仓库对所有人可见。
8. 定期轮换密码；`gh secret set` 覆盖即可，密钥库本身可以不变。

### 备份与恢复演练

密钥库丢了，你发布过的应用就**永远无法升级**。所以生成密钥后立刻备份：

```powershell
.\scripts\backup-keys.ps1
```

它会：

1. 用配置里的密码校验 keystore 可读，打印证书指纹
2. 导出 `personal.crt`（不含私钥，可公开）
3. 把整个 `.android-keys`（keystore + 密码配置）打包成带时间戳的 zip
4. **回读验证**：解包到临时目录、重新 `keytool -list`、比对指纹
   —— 没验证过的备份等于没有备份
5. 在包内生成 `用途说明.txt`（恢复步骤与指纹，不含密码）

加 `-Encrypt` 会再套一层 AES-256，之后可以安全上传网盘：

```powershell
.\scripts\backup-keys.ps1 -Encrypt -GeneratePassphrase
```

加密后会**解密回读比对 SHA-256**，确认可恢复才删除明文 zip。
口令写到单独的 `口令-请移入密码管理器.txt`，与加密包**分开存放**。

恢复用 `scripts/decrypt-keys.ps1`（独立脚本，不依赖备份脚本）：

```powershell
.\scripts\decrypt-keys.ps1 -File 个人Android签名密钥备份-20261205-193702.zip.enc
```

加密格式：`AUTOSIGN1 | salt(16) | iterations(4) | iv(16) | ciphertext | HMAC-SHA256(32)`，
AES-256-CBC + HMAC-SHA256，密钥由 PBKDF2-SHA256 派生（600000 轮）。
口令错误会因 HMAC 校验失败而明确报错，不会解出垃圾数据。

> 未加密的 zip 内含明文密码，不要直接上传网盘。

**忘记密码怎么办？** 只要 `.android-keys/autosign.properties` 还在，
密码就能从里面直接读到。真正无解的是「文件和密码同时丢失」——
所以风险管理的重点不是记性，而是**多副本**。

⚠️ GitHub Secrets **不是**备份：Secrets 存进去就无法读回明文，
它能用来签名，但不能用来恢复。

唯一的「后悔药」是 Google Play App Signing——如果你通过 Play 分发，
可以申请重置上传密钥，用户无感。走 GitHub 分发则没有这个选项。

---

## 五、常见问题

**Q：签完装不上，提示"应用未安装 / 签名不一致"？**
签名变了。必须先卸载原版再装，数据会丢。要保数据只能靠 root 备份或应用自带的迁移功能。

**Q：装完闪退 / 某些功能失效？**
应用可能有签名校验、Play Integrity 检测。重签会破坏这些校验，属于预期行为。

**Q：split APK（`base.apk` + `split_config.*.apk`）怎么办？**
本工具会给目录下每个 APK 用同一把钥匙签名。安装时用
`adb install-multiple base.apk split_config.*.apk`，或者先合并成 universal APK。

**Q：`.apks` 文件？**
那是 bundletool 归档，不是 APK。先用 `bundletool install-apks` 或解包后逐个签。

**Q：Actions 要花钱吗？**
公开仓库的标准 runner 免费；私有仓库有每月免费额度（2,000 分钟）。

**Q：想换一把新钥匙？**
换 Secrets 即可。但注意：新钥匙签的包无法覆盖旧钥匙签的包，用户必须卸载重装。
所以**发布第一个版本前**就把钥匙定下来。

**Q：怎么确认产物真的是我的签名？**
看 `steps.autosign.outputs.cert-sha256`，或本地 `apksigner verify --print-certs xxx.apk`，
和 `keytool -list -v -keystore personal.keystore` 输出的 SHA256 对比。

---

## 六、目录结构

```
apk-autosign/
├── action.yml                          # 复合 Action（云端核心）
├── CHANGELOG.md                        # 版本变更记录
├── scripts/
│   ├── sign-apks.sh                    # Linux/macOS 批量签名脚本
│   ├── setup-local.ps1                 # Windows 一键初始化
│   ├── sign-local.ps1                  # Windows 批量重签
│   ├── backup-keys.ps1                 # 备份密钥库并回读验证（可选 AES-256 加密）
│   └── decrypt-keys.ps1                # 解密加密备份
├── gradle/
│   ├── autosign.init.gradle            # 全局 Gradle 注入（~/.gradle/init.d/）
│   └── signing.gradle                  # 项目内显式引用版
├── .github/workflows/
│   ├── self-test.yml                   # 自测：造 APK → 签名 → 校验指纹
│   └── lint-workflows.yml              # actionlint 守护 workflow 语法
└── examples/                           # 示例，不参与本仓库 CI，复制到目标项目使用
    ├── build-and-sign.yml              # 自己项目构建后签名
    └── resign-upstream.yml             # 上游 release 自动重签
```

---

## 许可

MIT，见 [LICENSE](LICENSE)。
