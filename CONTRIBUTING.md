# 贡献指南

## 改动前

- 修 bug 可以直接提 PR
- 新功能请先开 issue 说明使用场景，避免做完才发现方向不对
- 涉及签名逻辑、密钥处理、校验开关的改动，请在 PR 描述里说明安全影响

## 本地验证

提交前请至少跑通以下检查。CI 会重复执行，但本地更快。

### 1. Shell 语法

```bash
bash -n scripts/sign-apks.sh
```

### 2. YAML 结构

若改了 `action.yml`、`.github/workflows/**` 或 `examples/**`，用 actionlint 检查：

```bash
docker run --rm -v "$PWD:/repo" --workdir /repo \
  rhysd/actionlint:latest -color -shellcheck= \
  .github/workflows/*.yml examples/*.yml
```

### 3. 端到端签名

自测 workflow 会造一个真实 APK 并签名，再断言产物指纹与 Action 上报值一致：

```bash
# 触发方式：推送到 main，或在 Actions 页面手动运行 Self test
```

本地想跑同样的流程，需要 Android SDK 的 `build-tools`（含 `aapt2`、`zipalign`、`apksigner`）：

```bash
# 1. 造测试 APK
aapt2 link -o /tmp/unsigned.apk --manifest AndroidManifest.xml \
  -I "$ANDROID_HOME/platforms/android-34/android.jar"

# 2. 造测试密钥库
keytool -genkeypair -keystore /tmp/test.jks -storetype PKCS12 \
  -alias testkey -keyalg RSA -keysize 2048 -validity 365 \
  -dname "CN=Test" -storepass testpass123 -keypass testpass123

# 3. 跑签名
INPUT_APK_PATH=/tmp/unsigned.apk \
INPUT_KEYSTORE_PATH=/tmp/test.jks \
INPUT_KEYSTORE_PASSWORD=testpass123 \
INPUT_KEY_ALIAS=testkey \
INPUT_OUTPUT_DIR=/tmp/out \
  ./scripts/sign-apks.sh
```

## 编码约定

### Shell

- `set -euo pipefail` 开头
- 变量一律加引号：`"$var"`，除非明确需要分词
- 临时文件用 `mktemp -d`，并在所有退出路径上清理
- 外部命令的错误**不要**用 `>/dev/null 2>&1` 吞掉——失败时把原始输出打到 stderr
- 兼容 bash 3.2（macOS 自带）：不用 `declare -A`、不用 `${var,,}`

### PowerShell

- 参数化，避免交互式 `Read-Host`（除非是口令这类无法参数化的输入）
- 写文件统一用 `[IO.File]::WriteAllText` + `UTF8Encoding($false)`，避免 BOM
  ——带 BOM 的 `.properties` 会让 Java 读到的第一个键名变成 `\ufeff...`
- 破坏性操作（删除、覆盖）前先验证

### YAML

- 注释解释**为什么**，不解释**做了什么**
- `run:` 里的多行 heredoc 正文必须与块标量同缩进，否则会提前结束块标量
- 不要依赖 `jq`（ubuntu runner 镜像已移除预装）

## 依赖维护

`.github/workflows/` 与 `action.yml` 里的 Action 版本由 Dependabot 自动提 PR
（配置见 `.github/dependabot.yml`）。

⚠️ **`examples/*.yml` 不在 Dependabot 的扫描范围内。** Dependabot 的
`github-actions` 生态只扫描 `<directory>/.github/workflows/`，而 `examples/`
不是工作流目录——给 `directory` 填 `/examples` 也是无效配置，它只会去找
`examples/.github/workflows/`。

所以 examples 里的 Action 版本需要**手工同步**：每次合并 Dependabot PR 后，
顺手把 examples 里的版本号改成一致，避免示例教用户使用旧版本。

## 分支与发布流程

`main` 启用了分支保护：

| 规则 | 状态 |
|---|:---:|
| 禁止 force push | ✅ |
| 禁止删除分支 | ✅ |
| 要求状态检查（`sign` + `actionlint`）通过 | ✅ strict（需与 main 同步） |
| 管理员绕过 | ✅ 允许 |

含义：普通协作者与自动化 token 必须走 PR 且检查通过；仓库管理员可直接推送。

标签有独立规则：`refs/tags/v*.*.*` 禁止删除与更新（`v1.0.0`、`v1.1.0` 一旦发布即不可变），
`v1` 浮动标签不受限制。

### 发布新版本

```bash
# 1. 打不可变版本标签
git tag -a v1.2.0 -m "v1.2.0"

# 2. 移动浮动主版本标签
git tag -f -a v1 -m "v1: 指向最新 1.x"

# 3. 推送
git push origin v1.2.0
git push -f origin v1
```

⚠️ `v1.2.0` 推送后**不可更改**——标签规则会拒绝任何 update 与 delete。
版本号打错只能发一个新版本，不能覆盖。

`v1` 是唯一允许强推的标签，因为它必须跟随最新兼容版本。

## 提交信息

采用 Conventional Commits：

```
feat: 新增 split APK 支持
fix: 校验失败时残留产物未删除
docs: 补充签名方案选择说明
ci: actionlint 改用官方镜像
```

正文说明**问题**与**取舍**，不要只复述 diff。

## 绝对不要提交

- `*.jks` / `*.keystore` / `*.p12`
- `autosign.properties`、`keystore.properties`
- 任何真实口令、Base64 密钥、Secret 值
- `.android-keys/` 目录

`.gitignore` 已覆盖上述路径。若发现遗漏，请连同 `.gitignore` 一起修。

## PR 检查清单

- [ ] `bash -n` 通过
- [ ] actionlint 通过（若改了 YAML）
- [ ] 自测 workflow 通过
- [ ] 未引入新的第三方 Action 依赖（如必须，说明理由）
- [ ] 文档已同步更新（README / docs/）
- [ ] CHANGELOG 已更新（面向用户的改动）
