#!/bin/sh
# 持续动画门禁（#296）：无限动画 / 逐帧时钟 / 亚秒周期会让失焦窗口空转 CPU。
# 命中行（或紧邻的上一行）必须带注释 `motion-ok: <何时停止>`（如 `// motion-ok: 窗口非 key / 10 秒后停`），否则列出 文件:行 并 exit 1。
# 纯注释行不算命中；测试目录不扫。用法：sh scripts/check-motion.sh
set -eu
cd "$(git rev-parse --show-toplevel)"
PATTERN='repeatForever|TimelineView\(\.animation|phaseAnimator|keyframeAnimator|CADisplayLink|\.periodic\(from:[^)]*by: *0?\.[0-9]|PalmhelmMotion\.shimmer'
export PATTERN
OUT="$(mktemp)"
trap 'rm -f "$OUT"' EXIT
git ls-files '*.swift' | grep -v 'Tests/' | while IFS= read -r f; do
  awk -v f="$f" '
    { t = $0; sub(/^[ \t]+/, "", t) }
    t !~ /^\/\// && $0 ~ ENVIRON["PATTERN"] && $0 !~ /motion-ok:/ && prev !~ /motion-ok:/ { printf "%s:%d: %s\n", f, NR, t }
    { prev = $0 }
  ' "$f"
done > "$OUT"
if [ -s "$OUT" ]; then
  cat "$OUT" >&2
  echo "持续动画缺少 motion-ok: 注释（写明何时停止），见 scripts/check-motion.sh" >&2
  exit 1
fi
echo "check-motion: ok"
