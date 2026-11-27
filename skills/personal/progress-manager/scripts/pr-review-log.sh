#!/usr/bin/env bash
# PR 本文の「レビューの経過」のブロックに、1 回ぶんの記録を足す。本文の編集は通知が飛ばない。
# 記録は、回の番号の順に並べる。番号の大きい回がすでにあれば、その前に入れる。status.sh は、最後の記録を最新とみなす。
# 依存: gh（認証済み）、awk。
set -euo pipefail

usage() {
  echo 'usage: pr-review-log.sh [-R owner/repo] <PR> <記録のファイル>' >&2
  exit 2
}

REPO_ARGS=()
while getopts "R:h" opt; do
  case "$opt" in R) REPO_ARGS=(-R "$OPTARG") ;; *) usage ;; esac
done
shift $((OPTIND-1))
[ $# -eq 2 ] || usage
PR="$1" ENTRY="$2"
[ -s "$ENTRY" ] || { echo "記録のファイルが空か、無い: $ENTRY" >&2; exit 1; }

START='<!-- progress-manager:review:start -->'
END='<!-- progress-manager:review:end -->'
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# PR 本文を Web で編集すると CRLF になる。目印の行の一致が外れるので、読むときに落とす。
gh pr view "$PR" "${REPO_ARGS[@]}" --json body -q .body | tr -d '\r' > "$TMP/body"

# 同じ回（番号と HEAD の 7 桁）の記録がすでにあれば足さない。記録のあとで殺された呼び直しが、二重に書くのを防ぐ。
ROUND_KEY="$(head -1 "$ENTRY" | sed -n 's/^\(- [0-9][0-9]* 回目\)（.*/\1/p')"
SHA_KEY="$(head -1 "$ENTRY" | sed -n 's/.*、\([0-9a-f]\{7,40\}\)）[[:space:]]*$/\1/p')"
if [ -n "$ROUND_KEY" ] && [ -n "$SHA_KEY" ] &&
   awk -v r="$ROUND_KEY（" -v s="、$SHA_KEY）" 'index($0, r) == 1 && substr($0, length($0) - length(s) + 1) == s { found = 1 } END { exit !found }' "$TMP/body"; then
  exit 0
fi

# 足す記録の、回の番号。先頭の行が「- <n> 回目」の形でなければ、空になる。そのときは、ブロックの最後に足す。
ROUND_NUMBER="$(head -1 "$ENTRY" | sed -n 's/^- \([0-9][0-9]*\) 回目.*/\1/p')"

awk -v start="$START" -v end="$END" -v entry="$ENTRY" -v round="$ROUND_NUMBER" '
  function emit_entry(   line) { while ((getline line < entry) > 0) print line; close(entry) }
  function emit_block() { print "## レビューの経過"; print start; emit_entry(); print end }
  { lines[NR] = $0 }
  END {
    has_block = 0; closes = 0; in_block = 0; insert_at = 0
    for (i = 1; i <= NR; i++) {
      if (lines[i] == start) in_block = 1
      # ブロックの中で、足す回より番号の大きい最初の記録の前に入れる。番号は、数として比べる。
      if (in_block && !insert_at && round != "" && lines[i] ~ /^- [0-9]+ 回目/ && substr(lines[i], 3) + 0 > round + 0) insert_at = i
      if (lines[i] == end) { has_block = 1; in_block = 0; if (!insert_at) insert_at = i }
      if (!closes && lines[i] ~ /^(Closes|Fixes|Resolves) #[0-9]+/) closes = i
    }
    for (i = 1; i <= NR; i++) {
      if (has_block && i == insert_at) emit_entry()
      if (!has_block && i == closes) { emit_block(); print "" }
      print lines[i]
    }
    if (!has_block && !closes) { if (NR > 0 && lines[NR] != "") print ""; emit_block() }
  }' "$TMP/body" > "$TMP/next"

gh pr edit "$PR" "${REPO_ARGS[@]}" --body-file "$TMP/next" > /dev/null
