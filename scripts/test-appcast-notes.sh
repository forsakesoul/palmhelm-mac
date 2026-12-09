#!/bin/sh
# #283：appcast 更新说明的提取（不需要 DMG）：用临时目录造假 CHANGELOG，直接调 changelog_section。
set -u
D="$(cd "$(dirname "$0")" && pwd)"
. "$D/lib/changelog-section.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAIL=1; }

cat > "$T/a.md" <<'MD'
# Changelog

## 1.0 (166) · 2026-12-08

Intro line.

### Added
- One `code` $HOME "quote" & <b>

## 1.0 (165) · 2026-12-07

### Fixed
- Old

## 1.0 (1660) · later
- decoy
MD
GOT="$(changelog_section "$T/a.md" 1.0 166)" || bad "正常一节：不应失败"
WANT="$(printf 'Intro line.\n\n### Added\n- One `code` $HOME "quote" & <b>')"
[ "$GOT" = "$WANT" ] && ok "正常一节：取对、不含标题行、首尾空行已去、正文逐字" || bad "正常一节内容不对：$GOT"

GOT="$(changelog_section "$T/a.md" 1.0 165)"
[ "$GOT" = "$(printf '### Fixed\n- Old')" ] && ok "中间一节停在下一个 ## 前" || bad "165：$GOT"

printf '## 1.0 (170)\n\n- last one\n- end\n' > "$T/last.md"
GOT="$(changelog_section "$T/last.md" 1.0 170)"
[ "$GOT" = "$(printf -- '- last one\n- end')" ] && ok "最后一节（后面没有 ##）也能取到" || bad "最后一节：$GOT"

changelog_section "$T/a.md" 1.0 999 >/dev/null 2>&1 && bad "缺这一节应失败" || ok "缺这一节：失败"
changelog_section "$T/missing.md" 1.0 166 >/dev/null 2>&1 && bad "缺文件应失败" || ok "缺文件：失败"
printf '## 1.0 (171)\n\n## 1.0 (170)\n- x\n' > "$T/empty.md"
changelog_section "$T/empty.md" 1.0 171 >/dev/null 2>&1 && bad "空的一节应失败" || ok "这一节是空的：失败"
printf '## 1.0 (172)\n- bad ]]> here\n' > "$T/cdata.md"
changelog_section "$T/cdata.md" 1.0 172 >/dev/null 2>&1 && bad "含 ]]> 应失败" || ok "含 ]]>：失败（不截断 CDATA）"

# 缺中文 / 缺英文：目录里只有一份时，appcast-item.sh 在取说明那一步失败。这里用同一函数验证两份各自独立判定。
mkdir "$T/onlyen"; printf '## 1.0 (166)\n- en\n' > "$T/onlyen/CHANGELOG.md"
changelog_section "$T/onlyen/CHANGELOG.md" 1.0 166 >/dev/null && ok "英文有" || bad "英文应有"
changelog_section "$T/onlyen/CHANGELOG.zh-CN.md" 1.0 166 >/dev/null 2>&1 && bad "缺中文应失败" || ok "缺中文：失败"
mkdir "$T/onlyzh"; printf '## 1.0 (166)\n- zh\n' > "$T/onlyzh/CHANGELOG.zh-CN.md"
changelog_section "$T/onlyzh/CHANGELOG.md" 1.0 166 >/dev/null 2>&1 && bad "缺英文应失败" || ok "缺英文：失败"

# 整个脚本：没有 --changelog 就是用法错误（退出 2），不会打印 item。
OUT="$("$D/appcast-item.sh" /nonexistent.dmg 2>/dev/null)"; RC=$?
[ "$RC" = 2 ] && [ -z "$OUT" ] && ok "appcast-item.sh 缺 --changelog：退出 2、无输出" || bad "缺 --changelog：rc=$RC"

[ "$FAIL" = 0 ] && echo "全部通过" || { echo "有失败"; exit 1; }
