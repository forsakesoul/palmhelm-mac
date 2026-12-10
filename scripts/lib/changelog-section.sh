# 被 appcast-item.sh 与 test-appcast-notes.sh source（#283）。
# changelog_section <CHANGELOG 文件> <版本> <构建号>：打印 `## <版本> (<构建号>)` 开头的那一节（到下一个 `## ` 之前，不含标题行，去掉首尾空行）。
# 文件里没有这一节、或这一节是空的，返回非零；含 `]]>`（会截断 CDATA）也返回非零。正文原样输出，不改写。
changelog_section() {
  _cs_out="$(awk -v h="## $2 ($3)" '
    !on && index($0, h) == 1 { on = 1; found = 1; next }
    on && /^## / { exit }
    on { buf[++n] = $0 }
    END {
      if (!found) exit 3
      s = 1; while (s <= n && buf[s] ~ /^[ \t]*$/) s++
      e = n; while (e >= s && buf[e] ~ /^[ \t]*$/) e--
      for (i = s; i <= e; i++) print buf[i]
    }' "$1")" || return 1
  [ -n "$_cs_out" ] || return 1
  case "$_cs_out" in *']]>'*) return 1 ;; esac
  printf '%s\n' "$_cs_out"
}

# changelog_sections <CHANGELOG 文件> <版本> <构建号> <K>（#330）：从 `## <版本> (<构建号>)` 起，保留各节的 `## ` 标题行，最多 K 节（到第 K+1 个 `## ` 之前；不足 K 节到文件尾）。
# 本版缺失 / 为空、K 不是正整数、整段含 `]]>` 都返回非零。首尾空行去掉，正文原样输出。
changelog_sections() {
  case "$4" in ''|*[!0-9]*|0) return 1 ;; esac
  changelog_section "$1" "$2" "$3" >/dev/null || return 1
  _cs_out="$(awk -v h="## $2 ($3)" -v k="$4" '
    !on && index($0, h) == 1 { on = 1; found = 1; sec = 1; buf[++n] = $0; next }
    on && /^## / { if (++sec > k) exit }
    on { buf[++n] = $0 }
    END {
      if (!found) exit 3
      e = n; while (e >= 1 && buf[e] ~ /^[ \t]*$/) e--
      for (i = 1; i <= e; i++) print buf[i]
    }' "$1")" || return 1
  [ -n "$_cs_out" ] || return 1
  case "$_cs_out" in *']]>'*) return 1 ;; esac
  printf '%s\n' "$_cs_out"
}
