# Changelog

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [1.0.0] — 2026-12-05

首个可用版本。

### 新增

- `action.yml` 复合 Action：`zipalign` → `apksigner sign`（v1/v2/v3）→ `apksigner verify`，
  输出 `signed-dir` / `cert-sha256` / `signed-files`
- `scripts/sign-apks.sh`：批量签名，支持目录、单个文件、glob，APK 用 apksigner，AAB 用 jarsigner
- `scripts/setup-local.ps1`：一键生成密钥库、写配置、收紧目录 ACL、安装全局 Gradle 注入
- `scripts/sign-local.ps1`：Windows 批量重签 / 校验
- `scripts/backup-keys.ps1`：备份密钥库并**回读验证**（解包 → 重新校验 → 比对指纹），
  同时在包内生成 `用途说明.txt`；加 `-Encrypt` 时用 AES-256-CBC + HMAC-SHA256
  （PBKDF2-SHA256 600000 轮）加密，并解密回读比对 SHA-256 后才删除明文 zip
- `scripts/decrypt-keys.ps1`：独立的解密脚本，恢复时不依赖备份脚本
- `gradle/autosign.init.gradle`：全局 Gradle 自动签名（`~/.gradle/init.d/`，项目零改动）
- `gradle/signing.gradle`：项目内显式引用版
- `examples/build-and-sign.yml`、`examples/resign-upstream.yml`：可复制的工作流模板
- 自测 workflow：用 `aapt2` 造真实 APK → 签名 → 断言产物指纹与上报值一致

### 修复

- 移除 `android-actions/setup-android`：它执行的 `sdkmanager "tools"` 在新版 SDK 仓库中已不存在，必然失败
- 示例 workflow 移出 `.github/workflows/`，避免在打 tag 时因缺少 `gradlew` 而失败
- `zipalign` 的错误输出不再被丢弃，失败时能看到真实原因
- build-tools 版本排序改用逐键降序（全局 `-r` 在部分 `sort` 实现上被忽略）
- 关闭 v4 签名，避免产物目录里多出 `.idsig` 文件

### 安全

- 密码通过 `--ks-pass env:` 传给 apksigner，不再出现在进程参数中
- 新增 `expected-cert-sha256` 输入：实际密钥与期望指纹不符时立即中止，防止 Secrets 配错
- 校验失败的产物一律删除，绝不留在输出目录

### 体验

- 输出 GitHub Actions Job Summary：签名结果、证书指纹、build-tools 版本、失败明细
- 输出 `SHA256SUMS` 校验清单
- 输入目录含输出目录时自动剪枝，避免重复签名上次产物
