# Changelog

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [1.1.1] — 2026-12-05

依赖升级与文档改版，**无行为变更**。

### 变更

- `actions/checkout` v4 → v7
- `actions/setup-java` v4 → v6
- `actions/upload-artifact` v4 → v7
- 示例中的 `softprops/action-gh-release` v2 → v3

上述均为 Node 20 → 24 运行时升级与 ESM 迁移，输入输出接口未变，
不影响本项目的任何用法。

### 文档

- README 全面改版：流程图、信任边界图、方案对比、可折叠参考表
- `CONTRIBUTING.md` 补充分支保护、标签规则与发布流程

## [1.1.0] — 2026-12-05

文档体系与工程化完善，无破坏性改动。

### 新增

- `docs/architecture.md`：组件划分、端到端数据流、密钥注入路径、工具链解析、
  签名方案选择、幂等性与边界处理、输出契约、失败模式设计
- `docs/security.md`：资产清单、信任边界、**可见性矩阵**、威胁模型（11 项）、
  密钥生命周期、已知限制、泄露应急响应
- `docs/troubleshooting.md`：按症状组织的排障手册，含真实错误信息与验证命令
- `SECURITY.md`：漏洞报告流程、响应时限、范围界定
- `CONTRIBUTING.md`：本地验证步骤、编码约定、提交规范、PR 检查清单
- `.github/ISSUE_TEMPLATE/`、`PULL_REQUEST_TEMPLATE.md`、`dependabot.yml`、`.editorconfig`

### 改进

- README 重写：增加「它解决什么问题」「工作原理」「版本与标签策略」「设计取舍」等章节，
  并给出签名方案与 `minSdkVersion` 的对应关系（解释 `v1=false / v2=false` 是正常结果）
- 自测新增**负向测试**：验证 `expected-cert-sha256` 不匹配时步骤确实失败且不残留产物
  —— 这是项目的核心承诺，此前无 CI 覆盖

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
