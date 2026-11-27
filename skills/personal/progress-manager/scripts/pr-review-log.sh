#!/usr/bin/env bash
# PR 本文の「レビューの経過」のブロックに、1 回ぶんの記録を足す。本文の編集は通知が飛ばない。
# 記録は、ブロックの最後に足す。ブロックの中の並びは、書いた順である。status.sh は、最後の記録を最新とみなす。
# 依存: gh（認証済み）、awk。
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: pr-review-log.sh [-R owner/repo] [-b 後の回の記録のファイル] <PR> <記録のファイル>

  -b  記録を、ブロックの最後ではなく、このファイルの回の記録の前に入れる。
      本文から消えた途中の回を、書き直すときに使う。最後に足すと、古い回が最新に見える。
      このファイルの回の記録がブロックに無ければ、最後に足す。
EOF
  exit 2
}

REPO_ARGS=() BEFORE=""
while getopts "R:b:h" opt; do
  case "$opt" in R) REPO_ARGS=(-R "$OPTARG") ;; b) BEFORE="$OPTARG" ;; *) usage ;; esac
done
shift $((OPTIND-1))
[ $# -eq 2 ] || usage
PR="$1" ENTRY="$2"
[ -s "$ENTRY" ] || { echo "記録のファイルが空か、無い: $ENTRY" >&2; exit 1; }
[ -z "$BEFORE" ] || [ -s "$BEFORE" ] || { echo "後の回の記録のファイルが空か、無い: $BEFORE" >&2; exit 1; }

START='<!-- progress-manager:review:start -->'
END='<!-- progress-manager:review:end -->'
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# PR 本文を Web で編集すると CRLF になる。目印の行の一致が外れるので、読むときに落とす。
gh pr view "$PR" "${REPO_ARGS[@]}" --json body -q .body | tr -d '\r' > "$TMP/body"

# 記録を見分けるのは、先頭の行の、回の番号と HEAD の 7 桁である。読み取れなければ、空になる。
round_key() { head -1 "$1" | sed -n 's/^\(- [0-9][0-9]* 回目\)（.*/\1（/p'; }
sha_key() { head -1 "$1" | sed -n 's/.*、\([0-9a-f]\{7,40\}\)）[[:space:]]*$/、\1）/p'; }
BEFORE_ROUND="" BEFORE_SHA=""
if [ -n "$BEFORE" ]; then BEFORE_ROUND="$(round_key "$BEFORE")"; BEFORE_SHA="$(sha_key "$BEFORE")"; fi

# 同じ回と HEAD の記録がブロックにすでにあれば、足さない。記録のあとで殺された呼び直しが、二重に書くのを防ぐ。
# 探すのは、ブロックの中だけである。ブロックの外の同じ行は、例として貼ったものや転載なので、数えない。
# すでにある記録は、動かさない。終了コード 3 は、本文を変えなくてよいことを表す。
changed=0
awk -v start="$START" -v end="$END" -v entry="$ENTRY" \
    -v round="$(round_key "$ENTRY")" -v sha="$(sha_key "$ENTRY")" \
    -v before_round="$BEFORE_ROUND" -v before_sha="$BEFORE_SHA" '
  function emit_entry(   line) { while ((getline line < entry) > 0) print line; close(entry) }
  function emit_block() { print "## レビューの経過"; print start; emit_entry(); print end }
  # 行が、回の番号で始まり、HEAD で終わるか。どちらかが読み取れていなければ、当たらない。
  function is_record(line, r, s) {
    return r != "" && s != "" && index(line, r) == 1 && substr(line, length(line) - length(s) + 1) == s
  }
  { lines[NR] = $0 }
  END {
    block_start = 0; block_end = 0; closes = 0
    for (i = 1; i <= NR; i++) {
      if (!block_start && lines[i] == start) block_start = i
      else if (block_start && !block_end && lines[i] == end) block_end = i
      if (!closes && lines[i] ~ /^(Closes|Fixes|Resolves) #[0-9]+/) closes = i
    }
    has_block = block_start && block_end
    # 入れる場所。指定した回の記録がブロックにあれば、その前。無ければ、ブロックの最後。
    insert_at = block_end
    if (has_block) {
      for (i = block_start + 1; i < block_end; i++) {
        if (is_record(lines[i], round, sha)) exit 3
        if (insert_at == block_end && is_record(lines[i], before_round, before_sha)) insert_at = i
      }
    }
    for (i = 1; i <= NR; i++) {
      if (has_block && i == insert_at) emit_entry()
      if (!has_block && i == closes) { emit_block(); print "" }
      print lines[i]
    }
    if (!has_block && !closes) { if (NR > 0 && lines[NR] != "") print ""; emit_block() }
  }' "$TMP/body" > "$TMP/next" || changed=$?
case "$changed" in
  0) ;;
  3) exit 0 ;;
  *) echo "PR 本文の記録を組み立てられない（awk の終了コード $changed）" >&2; exit 1 ;;
esac

gh pr edit "$PR" "${REPO_ARGS[@]}" --body-file "$TMP/next" > /dev/null
