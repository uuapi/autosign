#!/usr/bin/env bash
# ============================================================================
#  sign-apks.sh —— 用个人密钥库批量签名 APK / AAB
#
#  由 action.yml 调用；也可在任意 Linux/macOS 环境单独使用：
#
#    INPUT_APK_PATH=./app.apk \
#    INPUT_KEYSTORE_PATH=~/.android-keys/personal.keystore \
#    INPUT_KEYSTORE_PASSWORD=xxx \
#    INPUT_KEY_ALIAS=personal \
#    INPUT_OUTPUT_DIR=out \
#      ./scripts/sign-apks.sh
#
#  退出码：0 全部成功；1 有失败
# ============================================================================
set -euo pipefail

APK_PATH="${INPUT_APK_PATH:-}"
KEYSTORE="${INPUT_KEYSTORE_PATH:-${AUTOSIGN_KEYSTORE:-}}"
KS_PASS="${INPUT_KEYSTORE_PASSWORD:-}"
KEY_ALIAS="${INPUT_KEY_ALIAS:-}"
KEY_PASS="${INPUT_KEY_PASSWORD:-$KS_PASS}"
OUT_DIR="${INPUT_OUTPUT_DIR:-autosign-out}"
BT_WANT="${INPUT_BUILD_TOOLS_VERSION:-}"
DO_ZIPALIGN="${INPUT_ZIPALIGN:-true}"
FAIL_ON_VERIFY="${INPUT_FAIL_ON_VERIFY_ERROR:-true}"
EXPECTED_SHA="${INPUT_EXPECTED_CERT_SHA256:-}"

step() { printf '\n==> %s\n' "$*"; }
log()  { printf '    %s\n' "$*"; }
warn() { printf '    [!!] %s\n' "$*" >&2; }
die()  { printf '    [XX] %s\n' "$*" >&2; exit 1; }

# 密码改用环境变量传给 apksigner，避免出现在进程参数（ps 可见）里。
# apksigner 支持 --ks-pass env:<VAR>，见 PasswordRetriever。
export AUTOSIGN_KS_PASS="$KS_PASS"
export AUTOSIGN_KEY_PASS="$KEY_PASS"

# 指纹归一化：去冒号、去空格、转小写（keytool 输出与 apksigner 输出格式不同）
normalize_sha() {
  printf '%s' "$1" | tr -d ': \r\n' | tr 'A-F' 'a-f'
}

# ------------------------------------------------------------------ 参数校验
step "参数检查"
[ -n "$APK_PATH" ]  || die "apk-path 未提供"
[ -n "$KEYSTORE" ]  || die "keystore 未提供（keystore-base64 / keystore-path）"
[ -f "$KEYSTORE" ]  || die "密钥库文件不存在: $KEYSTORE"
[ -n "$KS_PASS" ]   || die "keystore-password 未提供"
[ -n "$KEY_ALIAS" ] || die "key-alias 未提供"
log "密钥库 : $KEYSTORE"
log "别名   : $KEY_ALIAS"
log "输入   : $APK_PATH"

# ------------------------------------------------------------- 定位 build-tools
# 兼容 Windows 下的 .exe / .bat 后缀（Git Bash / MSYS 环境）。
# 用 -f 而非 -x：Windows 解压出来的 SDK 常常没有可执行位，
# 真正执行失败时会给出更明确的报错。
find_tool() {
  local dir="$1" name="$2" p
  for p in "$dir/$name" "$dir/$name.exe" "$dir/$name.bat"; do
    if [ -f "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

step "定位 Android build-tools"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK" ] && [ -d "$SDK" ] || die "ANDROID_HOME / ANDROID_SDK_ROOT 未设置或不存在"

BT_ROOT="$SDK/build-tools"
[ -d "$BT_ROOT" ] || die "找不到目录: $BT_ROOT"

BT=""
if [ -n "$BT_WANT" ] && find_tool "$BT_ROOT/$BT_WANT" apksigner >/dev/null; then
  BT="$BT_ROOT/$BT_WANT"
else
  # 取版本号最高且确实含 apksigner 的一个
  # 用 -k..nr 逐键降序，比全局 -r 更可靠（某些 sort 实现会忽略全局 -r）
  for v in $(ls -1 "$BT_ROOT" 2>/dev/null \
             | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
             | sort -t. -k1,1nr -k2,2nr -k3,3nr); do
    if find_tool "$BT_ROOT/$v" apksigner >/dev/null; then
      BT="$BT_ROOT/$v"
      break
    fi
  done
  [ -n "$BT" ] || die "build-tools 下没有可用版本（找不到 apksigner）"
fi

APKSIGNER="$(find_tool "$BT" apksigner)" || die "缺少 apksigner: $BT"
ZIPALIGN=""
if [ "$DO_ZIPALIGN" = "true" ]; then
  ZIPALIGN="$(find_tool "$BT" zipalign)" || die "缺少 zipalign: $BT"
fi
log "build-tools : $BT"

# ------------------------------------------------------------------ 收集目标
step "收集待签名文件"
mkdir -p "$OUT_DIR"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"

if [ -d "$APK_PATH" ]; then
  IN_ABS="$(cd "$APK_PATH" && pwd)"
  [ "$IN_ABS" != "$OUT_ABS" ] || die "输入目录与输出目录相同，拒绝执行（会把产物再签一遍）"
  # -path ... -prune：跳过输出目录，避免重复签名上次的产物
  TARGETS="$(find "$IN_ABS" -path "$OUT_ABS" -prune -o \
               -type f \( -name '*.apk' -o -name '*.aab' \) -print | sort)"
elif [ -f "$APK_PATH" ]; then
  TARGETS="$APK_PATH"
else
  # 支持 shell glob
  TARGETS="$(compgen -G "$APK_PATH" || true)"
fi

[ -n "$TARGETS" ] || die "没有匹配到任何 .apk / .aab: $APK_PATH"

COUNT="$(printf '%s\n' "$TARGETS" | grep -c . || true)"
log "共 $COUNT 个文件"

# ------------------------------------------------------------------ 逐个签名
CERT_SHA=""
SIGNED_LIST=""
FAIL_LIST=""
OUT_NAMES=""
FAILED=0
OK_COUNT=0

# 记录一个失败（用于汇总与 Job Summary）
mark_failed() {
  local name="$1" reason="$2"
  warn "$reason"
  FAIL_LIST="${FAIL_LIST}- \`${name}\` — ${reason}"$'\n'
  FAILED=$((FAILED + 1))
}

while IFS= read -r f; do
  [ -n "$f" ] || continue
  base="$(basename "$f")"
  ext="${base##*.}"
  printf '\n--- %s\n' "$base"

  # 同名文件会写到同一个输出路径，静默覆盖是灾难，直接报错
  if printf '%s' "$OUT_NAMES" | grep -Fxq -- "$base"; then
    mark_failed "$base" "输出文件名冲突（存在多个同名输入），请分批处理"
    continue
  fi
  OUT_NAMES="${OUT_NAMES}${base}"$'\n'

  case "$ext" in
    apks)
      mark_failed "$base" "跳过 .apks：这是 bundletool 归档，请先解包成 APK"
      continue
      ;;
    aab)
      # AAB 用 jarsigner 重签（apksigner 只处理 APK）。
      # 注意：jarsigner 没有 env:/file: 密码方案，只能走命令行参数。
      out="$OUT_DIR/$base"
      cp -f "$f" "$out"
      if ! jarsigner -keystore "$KEYSTORE" \
            -storepass "$KS_PASS" -keypass "$KEY_PASS" \
            -digestalg SHA-256 -sigalg SHA256withRSA \
            "$out" "$KEY_ALIAS" >/dev/null 2>&1; then
        rm -f "$out"
        mark_failed "$base" "jarsigner 签名失败"
        continue
      fi
      if ! jarsigner -verify "$out" >/dev/null 2>&1; then
        rm -f "$out"
        mark_failed "$base" "AAB 校验失败"
        continue
      fi
      log "OK  $base"
      SIGNED_LIST="${SIGNED_LIST}${base}"$'\n'
      OK_COUNT=$((OK_COUNT + 1))
      continue
      ;;
    apk) ;;
    *)
      warn "跳过不支持的类型: $base"
      continue
      ;;
  esac

  # ---- APK：zipalign -> apksigner sign -> verify ----
  TMP="$(mktemp -d)"
  SRC="$f"

  if [ "$DO_ZIPALIGN" = "true" ]; then
    if ! ZIP_OUT="$("$ZIPALIGN" -p -f 4 "$f" "$TMP/aligned.apk" 2>&1)"; then
      printf '%s\n' "$ZIP_OUT" | sed 's/^/      /' >&2
      rm -rf "$TMP"
      mark_failed "$base" "zipalign 失败"
      continue
    fi
    SRC="$TMP/aligned.apk"
  fi

  out="$OUT_DIR/$base"
  if ! SIGN_OUT="$("$APKSIGNER" sign \
        --ks "$KEYSTORE" \
        --ks-key-alias "$KEY_ALIAS" \
        --ks-pass env:AUTOSIGN_KS_PASS \
        --key-pass env:AUTOSIGN_KEY_PASS \
        --v4-signing-enabled false \
        --out "$out" \
        "$SRC" 2>&1)"; then
    printf '%s\n' "$SIGN_OUT" | sed 's/^/      /' >&2
    rm -rf "$TMP" "$out"
    mark_failed "$base" "apksigner 签名失败"
    continue
  fi
  rm -rf "$TMP"

  # 校验失败一律删掉产物：绝不让未通过校验的文件留在输出目录
  if ! VERIFY_OUT="$("$APKSIGNER" verify --print-certs "$out" 2>&1)"; then
    printf '%s\n' "$VERIFY_OUT" | sed 's/^/      /' >&2
    rm -f "$out"
    if [ "$FAIL_ON_VERIFY" = "true" ]; then
      mark_failed "$base" "签名后校验未通过"
    else
      warn "签名后校验未通过，已删除产物: $base"
    fi
    continue
  fi

  sha="$(printf '%s\n' "$VERIFY_OUT" | sed -n 's/.*SHA-256 digest: *//p' | head -n 1)"

  # 指纹自检：防止 Secrets 配错导致用错密钥却不自知
  if [ -n "$EXPECTED_SHA" ] && [ "$(normalize_sha "$sha")" != "$(normalize_sha "$EXPECTED_SHA")" ]; then
    rm -f "$out"
    die "证书指纹与 expected-cert-sha256 不一致，已中止。
         期望: $EXPECTED_SHA
         实际: $sha
         请检查 AUTOSIGN_KEYSTORE_BASE64 / AUTOSIGN_KEY_ALIAS 是否配错。"
  fi

  [ -n "$CERT_SHA" ] || CERT_SHA="$sha"

  log "OK  $base"
  log "    cert SHA-256: ${sha:-<未解析>}"
  SIGNED_LIST="${SIGNED_LIST}${base}"$'\n'
  OK_COUNT=$((OK_COUNT + 1))
done <<< "$TARGETS"

# ------------------------------------------------------------------ 汇总产物
step "生成校验清单"
if [ -d "$OUT_DIR" ] && command -v sha256sum >/dev/null 2>&1; then
  ( cd "$OUT_DIR" && find . -maxdepth 1 -type f \( -name '*.apk' -o -name '*.aab' \) \
      -print0 | sort -z | xargs -0 -r sha256sum | sed 's#\./##g' > SHA256SUMS ) || true
  [ -s "$OUT_DIR/SHA256SUMS" ] && log "已写入 $OUT_DIR/SHA256SUMS"
fi

# ------------------------------------------------------------------ 输出
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "signed-dir=$OUT_DIR"
    echo "cert-sha256=$CERT_SHA"
    echo "signed-files<<__AUTOSIGN_EOF__"
    printf '%s' "$SIGNED_LIST"
    echo "__AUTOSIGN_EOF__"
  } >> "$GITHUB_OUTPUT"
else
  log "signed-dir   = $OUT_DIR"
  log "cert-sha256  = $CERT_SHA"
  log "signed-files = $(printf '%s' "$SIGNED_LIST" | tr '\n' ' ')"
fi

# ------------------------------------------------------- Job Summary（可选）
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  BT_NAME="$(basename "$BT")"
  {
    if [ "$FAILED" -eq 0 ]; then
      echo "### apk-autosign — 全部成功"
    else
      echo "### apk-autosign — 有失败"
    fi
    echo
    echo "| 项 | 值 |"
    echo "| --- | --- |"
    echo "| 成功 / 失败 | ${OK_COUNT} / ${FAILED} |"
    echo "| 签名证书 SHA-256 | \`${CERT_SHA:-未获取}\` |"
    echo "| build-tools | \`${BT_NAME}\` |"
    echo "| zipalign | \`${DO_ZIPALIGN}\` |"
    echo "| 输出目录 | \`${OUT_DIR}\` |"
    if [ -n "$SIGNED_LIST" ]; then
      echo
      echo "<details><summary>已签名文件（${OK_COUNT}）</summary>"
      echo
      printf '%s' "$SIGNED_LIST" | sed 's/^/- /'
      echo
      echo "</details>"
    fi
    if [ -n "$FAIL_LIST" ]; then
      echo
      echo "**失败项：**"
      echo
      printf '%s' "$FAIL_LIST"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

# ------------------------------------------------------------------ 结果
printf '\n=====================================================\n'
log "成功 $OK_COUNT / 失败 $FAILED"
[ -n "$CERT_SHA" ] && log "签名证书 SHA-256: $CERT_SHA"
printf '=====================================================\n'

if [ "$FAILED" -gt 0 ]; then
  die "有 $FAILED 个文件处理失败"
fi

exit 0
