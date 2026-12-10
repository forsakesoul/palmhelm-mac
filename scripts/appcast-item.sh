#!/bin/sh
# 为一个已公证的最终 DMG 生成 appcast <item>（#189）：只打印 item，不改任何仓库文件。
#   scripts/appcast-item.sh <最终DMG> --changelog <公开仓 checkout 目录> [--tools <Sparkle bin 目录>]
# 版本与构建号取自 DMG 内 App 的 Info.plist；签名用登录钥匙串中 account palmhelm 的 EdDSA 私钥（私钥不读出、不打印）。
# 工具缺省为 ${PALMHELM_WORK:-~/Code/github/palmhelm/work}/tools/sparkle-2.10.1/bin。
# --changelog：目录里的 CHANGELOG.md（英文）与 CHANGELOG.zh-CN.md（中文）都要有本版 `## <版本> (<构建号>)` 一节，原样放进更新窗口的两段 description；
#   缺一份、为空或含 `]]>` 都退出非零、不打印 item（不发出没有说明的更新）。
# 自检：签名必须通过 sign_update --verify；App 内 SUPublicEDKey 必须与 generate_keys -p 输出一致。任一失败即退出非零，不打印 item。
set -eu
. "$(dirname "$0")/lib/changelog-section.sh"
WORK="${PALMHELM_WORK:-$HOME/Code/github/palmhelm/work}"
TOOLS="$WORK/tools/sparkle-2.10.1/bin"
DMG=""
CHANGELOG_DIR=""
usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --changelog) [ $# -ge 2 ] || usage; CHANGELOG_DIR="$2"; shift 2 ;;
    --tools) [ $# -ge 2 ] || usage; TOOLS="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) [ -z "$DMG" ] || usage; DMG="$1"; shift ;;
  esac
done
[ -n "$DMG" ] || usage
[ -n "$CHANGELOG_DIR" ] || usage
[ -f "$DMG" ] || { echo "找不到 DMG：$DMG" >&2; exit 1; }
for t in sign_update generate_keys; do [ -x "$TOOLS/$t" ] || { echo "缺少 $TOOLS/$t" >&2; exit 1; }; done

MNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >/dev/null
trap 'hdiutil detach "$MNT" >/dev/null 2>&1 || true; rmdir "$MNT" 2>/dev/null || true' EXIT
INFO="$MNT/Palmhelm.app/Contents/Info.plist"
[ -f "$INFO" ] || { echo "DMG 内缺少 Palmhelm.app/Contents/Info.plist" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$INFO" 2>/dev/null || { echo "Info.plist 缺少 $1" >&2; exit 1; }; }
VER="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
APP_KEY="$(plist SUPublicEDKey)"
# 对完整字符串判断（不用逐行匹配）：拒绝空值、换行、非数字与点以外的字符、首尾点与连续点。
case "$BUILD" in ''|*[!0-9]*) echo "构建号须为非空纯数字：$BUILD" >&2; exit 1 ;; esac
case "$VER" in ''|*[!0-9.]*|.*|*.|*..*) echo "版本须为点分数字段：$VER" >&2; exit 1 ;; esac

# 更新说明（#283，#330 跨版本累计）：本版起最多 10 节（带标题），末尾追加完整记录链接；两份 CHANGELOG 都要有本版一节，先于签名取，缺了就不往下走。
NOTES_EN="$(changelog_sections "$CHANGELOG_DIR/CHANGELOG.md" "$VER" "$BUILD" 10)" || { echo "CHANGELOG.md 缺少 ## $VER ($BUILD) 一节、为空或含 ]]>" >&2; exit 1; }
NOTES_ZH="$(changelog_sections "$CHANGELOG_DIR/CHANGELOG.zh-CN.md" "$VER" "$BUILD" 10)" || { echo "CHANGELOG.zh-CN.md 缺少 ## $VER ($BUILD) 一节、为空或含 ]]>" >&2; exit 1; }

# 公钥自检：App 内的 SUPublicEDKey 必须是本机 account palmhelm 的公钥。
KEY_NOW="$("$TOOLS/generate_keys" --account palmhelm -p)" || { echo "读取 palmhelm 公钥失败" >&2; exit 1; }
[ "$APP_KEY" = "$KEY_NOW" ] || { echo "App 内 SUPublicEDKey 与 palmhelm 钥匙串公钥不一致" >&2; exit 1; }

SIG_LINE="$("$TOOLS/sign_update" --account palmhelm "$DMG")" || { echo "签名失败" >&2; exit 1; }
SIG="$(printf '%s\n' "$SIG_LINE" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
[ -n "$SIG" ] || { echo "无法从 sign_update 输出取得签名" >&2; exit 1; }
LEN="$(stat -f %z "$DMG")"

# 签名自检：同一份 DMG 与签名必须通过验证；改动过的 DMG 应失败（由 A5 另测）。
"$TOOLS/sign_update" --account palmhelm --verify "$DMG" "$SIG" >/dev/null 2>&1 || { echo "签名自检未通过" >&2; exit 1; }

TAG="v$VER-$BUILD"
cat <<ITEM
<item>
  <title>Palmhelm $VER ($BUILD)</title>
  <sparkle:version>$BUILD</sparkle:version>
  <sparkle:shortVersionString>$VER</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
  <description xml:lang="en" sparkle:format="markdown"><![CDATA[
$NOTES_EN

[Full changelog](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.md)
]]></description>
  <description xml:lang="zh-Hans" sparkle:format="markdown"><![CDATA[
$NOTES_ZH

[完整更新记录](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.zh-CN.md)
]]></description>
  <sparkle:fullReleaseNotesLink>https://github.com/forsakesoul/palmhelm/releases/tag/$TAG</sparkle:fullReleaseNotesLink>
  <enclosure url="https://github.com/forsakesoul/palmhelm/releases/download/$TAG/Palmhelm.dmg" length="$LEN" type="application/x-apple-diskimage" sparkle:edSignature="$SIG"/>
</item>
ITEM
