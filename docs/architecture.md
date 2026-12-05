# 架构与实现

本文描述 autosign 的内部结构、关键实现决策，以及这些决策要解决的问题。

- [组件划分](#组件划分)
- [端到端数据流](#端到端数据流)
- [密钥注入路径](#密钥注入路径)
- [密码传递机制](#密码传递机制)
- [工具链解析](#工具链解析)
- [签名方案选择](#签名方案选择)
- [幂等性与边界处理](#幂等性与边界处理)
- [输出契约](#输出契约)
- [失败模式设计](#失败模式设计)
- [扩展点](#扩展点)

---

## 组件划分

```
┌─────────────────────────────────────────────────────────────────┐
│  调用方仓库（APK 项目）                                          │
│    .github/workflows/*.yml                                      │
│        └─ uses: uuapi/autosign@v1                               │
└───────────────────────────┬─────────────────────────────────────┘
                            │
┌───────────────────────────▼─────────────────────────────────────┐
│  action.yml（复合 Action）                                       │
│    1. actions/setup-java        → JDK 17                        │
│    2. Ensure Android SDK        → 校验 ANDROID_HOME，按需装 tools │
│    3. Prepare keystore          → Base64 解码到 $RUNNER_TEMP     │
│    4. Sign                      → 调用 scripts/sign-apks.sh      │
│    5. Clean up keystore         → if: always() 删除              │
└───────────────────────────┬─────────────────────────────────────┘
                            │ 环境变量
┌───────────────────────────▼─────────────────────────────────────┐
│  scripts/sign-apks.sh（唯一的签名实现）                          │
│    参数校验 → 解析工具链 → 收集目标 → 逐个签名 → 汇总            │
└─────────────────────────────────────────────────────────────────┘
```

**单一实现原则**：签名逻辑只存在于 `scripts/sign-apks.sh`。Action 只是它的调用外壳，
本地 Linux/macOS 可以直接跑同一个脚本。Windows 侧的 `sign-local.ps1` 是独立的
PowerShell 实现（用于本地批量重签），不参与 CI 路径，避免两套逻辑互相污染。

---

## 端到端数据流

以「自己项目构建后签名」为例：

```
1. checkout ──────────────────────────────▶ 源码
2. setup-java ────────────────────────────▶ JDK 17
3. ./gradlew assembleRelease ─────────────▶ app-release-unsigned.apk
                                              │
4. autosign@v1                                │
   ├─ Secrets 注入为环境变量                   │
   ├─ Base64 解码 → $RUNNER_TEMP/autosign/keystore.jks (600)
   ├─ sign-apks.sh                             │
   │    ├─ zipalign -p -f 4 ──────────────────▶ /tmp/xxx/aligned.apk
   │    ├─ apksigner sign ────────────────────▶ autosign-out/app-release-unsigned.apk
   │    ├─ apksigner verify --print-certs ────▶ 证书指纹
   │    └─ SHA256SUMS                          │
   ├─ 写 $GITHUB_OUTPUT / $GITHUB_STEP_SUMMARY  │
   └─ if: always() 删除 $RUNNER_TEMP/autosign   │
                                                ▼
5. upload-artifact / action-gh-release ────▶ 已签名产物
```

关键点：**签名发生在构建之后**，构建环境里不存在任何密钥配置。
这样既不用改 `build.gradle`，也不用为每个项目维护 `signingConfigs`。

---

## 密钥注入路径

密钥在整条链路上只以三种形态存在，且都是短暂的：

| 阶段 | 形态 | 生命周期 |
|---|---|---|
| Secrets | GitHub 加密存储 | 长期 |
| Step 环境变量 | 进程内存 | 该 step |
| 磁盘文件 | `$RUNNER_TEMP/autosign/keystore.jks`，权限 600 | 到 job 结束 |

解码步骤刻意做了两处防护：

```bash
printf '%s' "$KS_B64" | base64 -d > "$DEST"
chmod 600 "$DEST"
if [ ! -s "$DEST" ]; then
  echo "::error::密钥库解码后为空，请检查 Base64 是否正确"
  exit 1
fi
```

- `printf` 而非 `echo`：避免 `echo` 对反斜杠的解释导致 Base64 损坏
- 空文件检查：Base64 写错时 `base64 -d` 可能产出空文件而不报错

清理步骤使用 `if: always()`，保证签名失败时也会删除：

```yaml
    - name: Clean up keystore
      if: always()
      shell: bash
      run: rm -rf "$RUNNER_TEMP/autosign" || true
```

`$RUNNER_TEMP` 本身在 job 结束后由 runner 销毁，清理是纵深防御而非唯一保障。

---

## 密码传递机制

`apksigner` 支持四种口令来源：`pass:`（明文参数）、`env:`、`file:`、`stdin`。

本项目使用 `env:`：

```bash
export AUTOSIGN_KS_PASS="$KS_PASS"
export AUTOSIGN_KEY_PASS="$KEY_PASS"
...
apksigner sign --ks-pass env:AUTOSIGN_KS_PASS --key-pass env:AUTOSIGN_KEY_PASS
```

理由：`pass:` 会把口令放进进程参数，`ps` / `/proc/*/cmdline` 可见。
`env:` 只存在于进程环境，虽然同机 root 仍可读取，但已经移除了最廉价的一条泄露路径。

`file:` 也可行，但在 MSYS/Git Bash 下路径转换会把 `/c/...` 变成 `C:\c\...` 导致失败，
`env:` 没有这个问题。

**例外**：`.aab` 走 `jarsigner`，它没有等价的环境变量方案，口令只能通过
`-storepass` / `-keypass` 传递。这是已知限制，在 CI 的一次性 runner 上风险可控。

---

## 工具链解析

不同平台的 build-tools 目录结构不同，解析逻辑要同时满足：

| 平台 | `apksigner` | `zipalign` |
|---|---|---|
| Linux | `apksigner`（无扩展名） | `zipalign` |
| Windows SDK | `apksigner.bat` | `zipalign.exe` |

```bash
find_tool() {
  local dir="$1" name="$2" p
  for p in "$dir/$name" "$dir/$name.exe" "$dir/$name.bat"; do
    [ -f "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}
```

用 `-f` 而不是 `-x`：Windows 解压出来的 SDK 常常没有可执行位，
`-x` 会误判为「找不到工具」，而真实原因（执行失败）被掩盖。

版本选择按语义化三段数字降序：

```bash
sort -t. -k1,1nr -k2,2nr -k3,3nr
```

不用全局 `-r`——实测部分 `sort` 实现会忽略它，导致选出最低版本（本项目真实踩过）。
不用 `sort -V`——macOS 的 BSD sort 不支持。

---

## 签名方案选择

`apksigner` 依据 `minSdkVersion` 决定启用哪些方案，本项目不传任何 `--vN-signing-enabled`，
只显式关闭 v4。

| `minSdkVersion` | v1 | v2 | v3 | v4 |
|---|:---:|:---:|:---:|:---:|
| < 24 | ✅ 必需 | ✅ | ✅ | ✕ |
| 24 – 27 | ✕ | ✅ 必需 | ✅ | ✕ |
| ≥ 28 | ✕ | ✕ | ✅ 必需 | ✕ |

v4 被关闭的原因：它只为 `adb install --incremental` 服务，会在产物目录留下
`.idsig` 旁文件，对分发毫无用处。

> 因此 `minSdk ≥ 28` 的包显示 `v1=false / v2=false / v3=true` 是**预期结果**。

---

## 幂等性与边界处理

### 重复签名

`apksigner sign` 会替换已有签名而不是追加，因此对已签名 APK 再签是幂等的
（同一密钥下产物哈希一致）。本项目不阻止重复签名——这正是「重签他人 APK」的基础能力。

### 输出目录剪枝

若 `apk-path` 指向的目录包含输出目录，第二次运行会把上次产物再签一遍：

```bash
TARGETS="$(find "$IN_ABS" -path "$OUT_ABS" -prune -o \
             -type f \( -name '*.apk' -o -name '*.aab' \) -print | sort)"
```

`-path ... -prune -o ... -print` 是 find 的标准剪枝写法，比事后过滤更高效且不会漏。

输入目录与输出目录相同时直接拒绝执行——那样会无限自噬。

### 同名冲突

```
in/a/app.apk
in/b/app.apk
```

两者都会写到 `out/app.apk`，后一个静默覆盖前一个。本项目直接报错：

```bash
if printf '%s' "$OUT_NAMES" | grep -Fxq -- "$base"; then
  mark_failed "$base" "输出文件名冲突（存在多个同名输入），请分批处理"
  continue
fi
```

用 `grep -Fxq`（整行、固定字符串、静默）而非关联数组，是为了兼容 bash 3.2
（macOS 自带版本不支持 `declare -A`）。

### 校验失败

```bash
if ! VERIFY_OUT="$("$APKSIGNER" verify --print-certs "$out" 2>&1)"; then
  rm -f "$out"          # 无论是否让步骤失败，产物都删除
  ...
fi
```

先删产物再决定是否失败。否则 `fail-on-verify-error=false` 时会在输出目录留下
未通过校验的文件，下游无从分辨。

---

## 输出契约

### `$GITHUB_OUTPUT`

```
signed-dir=<目录>
cert-sha256=<小写无冒号>
signed-files<<__AUTOSIGN_EOF__
a.apk
b.apk
__AUTOSIGN_EOF__
```

多行值使用 heredoc 分隔符（`signed-files`），分隔符选用不易与文件名冲突的
`__AUTOSIGN_EOF__`。

未设置 `$GITHUB_OUTPUT` 时降级为打印到 stdout，便于本地直接运行。

### `$GITHUB_STEP_SUMMARY`

输出 Markdown 表格：成功/失败数、证书指纹、build-tools 版本、zipalign 开关、
产物目录，以及折叠的文件清单与失败明细。这让 Actions 页面首屏就能看到结论，
不必翻日志。

### `SHA256SUMS`

```
<sha256>  a.apk
<sha256>  b.apk
```

用 `find -print0 | sort -z | xargs -0 -r sha256sum` 生成，`-0`/`-z` 保证含空格
或换行的文件名不会破坏解析。

---

## 失败模式设计

整体原则：**fail-closed**。任何不确定的情况都选择失败，而不是产出可疑产物。

| 失败点 | 行为 | 理由 |
|---|---|---|
| 密钥库缺失 / 密码未提供 | 立即退出 1 | 无法签名 |
| `ANDROID_HOME` 未设置 | 立即退出 1 | 无工具链 |
| 输入无匹配文件 | 立即退出 1 | 通常是路径写错 |
| `zipalign` 失败 | 该文件计失败，保留原始错误输出 | 曾因 `>/dev/null` 吞掉错误而难以定位 |
| `apksigner` 签名失败 | 该文件计失败，删除半成品 | 半成品不可用 |
| 校验失败 | 删除产物；按开关决定是否整体失败 | 产物不能带病流出 |
| 指纹与 `expected-cert-sha256` 不符 | **立即中止全部** | 说明密钥配置错误，继续无意义 |
| `.apks` 归档 | 计失败并提示 | 静默跳过会让人以为签名成功 |

`expected-cert-sha256` 使用「立即中止」而非「计为失败」：这是配置错误而非单文件问题，
继续处理其余文件只会产出更多错误签名的包。

---

## 扩展点

| 想做的事 | 改哪里 |
|---|---|
| 支持 `.apks` / split APK | `sign-apks.sh` 的 `case "$ext"` 分支，接入 bundletool |
| 并行签名 | 主循环改为 `xargs -P`，需处理日志交错与失败聚合 |
| 自定义签名方案 | 在 `apksigner sign` 处透传 `--v1/v2/v3-signing-enabled` |
| 更换加密算法 | `backup-keys.ps1` 的 `Protect-Bytes` / `Unprotect-Bytes` 与格式头 |
| 新增 CI 平台 | `action.yml` 的 SDK 校验步骤，注意 Windows runner 未覆盖 |
