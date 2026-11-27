#!/usr/bin/env bash
# scripts/ のテスト。gh と claude を PATH 上のスタブに差し替えて、スクリプトを外から叩く。
# claude-review.sh は bosun を呼ぶ。bosun は本物を使い、状態の置き場所だけをテストごとに分ける。
# bosun は PATH から探す。別の場所のものを使うときは、PM_BOSUN_BIN で指す。
# 使い方: ./test.sh [テスト名の一部]
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FILTER="${1:-}"
PASS=0 FAIL=0

setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/fix" "$T/state" "$T/repo"
  export FIX="$T/fix" PM_STATE_DIR="$T/state" BOSUN_STATE_DIR="$T/bosun"
  cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$FIX/gh.log"
case "$1 $2" in
  "pr view")
    case "$*" in
      *"-q .body"*) cat "$FIX/body" ;;
      *) cat "$FIX/pr.json" ;;
    esac ;;
  "pr edit")
    # テストが $FIX/hold-edit を置いている間は、本文を書き換えずに待つ。
    while [ -e "$FIX/hold-edit" ]; do sleep 0.02; done
    while [ $# -gt 0 ]; do [ "$1" = "--body-file" ] && cp "$2" "$FIX/body"; shift; done ;;
  "pr list") cat "$FIX/prs.json" ;;
  "issue view") cat "$FIX/issue.json" ;;
  "repo view")
    case "$*" in
      *defaultBranchRef*) cat "$FIX/default-branch" 2>/dev/null || echo main ;;
      *) echo "acme/shop" ;;
    esac ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
  chmod +x "$T/bin/gh"
  PATH="$T/bin:$PATH"
}

teardown() { rm -rf "$T"; }

assert_eq() { # $1 期待, $2 実際, $3 説明
  if [ "$1" != "$2" ]; then
    echo "    NG: $3"; diff <(echo "$1") <(echo "$2") | sed 's/^/      /'; return 1
  fi
}
assert_contains() { # $1 全体, $2 含むべき文字列, $3 説明
  case "$1" in *"$2"*) ;; *) echo "    NG: $3"; echo "      「$2」が無い:"; echo "$1" | sed 's/^/      /'; return 1 ;; esac
}

run_test() {
  local name="$1"
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  local saved_path="$PATH"
  setup
  # if の条件の中では set -e が効かないので、素のサブシェルで走らせて終了コードを見る。
  ( set -e; "$name" ); local rc=$?
  if [ "$rc" -eq 0 ]; then PASS=$((PASS+1)); echo "ok   $name"; else FAIL=$((FAIL+1)); echo "FAIL $name"; fi
  teardown
  PATH="$saved_path"
}

# --- pr-review-log.sh --------------------------------------------------------

test_log_inserts_block_before_closes() {
  printf '概要です。\n\nCloses #12\n' > "$FIX/body"
  printf -- '- 1 回目: 判定 マージ可\n' > "$T/entry.md"
  "$HERE/pr-review-log.sh" 34 "$T/entry.md"
  expected='概要です。

## レビューの経過
<!-- progress-manager:review:start -->
- 1 回目: 判定 マージ可
<!-- progress-manager:review:end -->

Closes #12'
  assert_eq "$expected" "$(cat "$FIX/body")" "Closes の前に見出しつきのブロックが入る"
}

test_log_appends_to_existing_block() {
  printf '概要です。\n\nCloses #12\n' > "$FIX/body"
  printf -- '- 1 回目: 要修正 2\n' > "$T/e1.md"
  printf -- '- 2 回目: 要修正 0\n  - 申し送り: なし\n' > "$T/e2.md"
  "$HERE/pr-review-log.sh" 34 "$T/e1.md"
  "$HERE/pr-review-log.sh" 34 "$T/e2.md"
  expected='概要です。

## レビューの経過
<!-- progress-manager:review:start -->
- 1 回目: 要修正 2
- 2 回目: 要修正 0
  - 申し送り: なし
<!-- progress-manager:review:end -->

Closes #12'
  assert_eq "$expected" "$(cat "$FIX/body")" "2 回目は同じブロックの末尾に足され、見出しは増えない"
}

test_log_appends_block_at_end_without_closes() {
  printf '概要です。\n' > "$FIX/body"
  printf -- '- 1 回目: 判定 マージ可\n' > "$T/entry.md"
  "$HERE/pr-review-log.sh" 34 "$T/entry.md"
  expected='概要です。

## レビューの経過
<!-- progress-manager:review:start -->
- 1 回目: 判定 マージ可
<!-- progress-manager:review:end -->'
  assert_eq "$expected" "$(cat "$FIX/body")" "Closes が無ければ末尾に足す"
}

test_log_same_round_and_head_is_recorded_once() {
  printf '概要です。\n\nCloses #12\n' > "$FIX/body"
  printf -- '- 1 回目（2026-01-01、fable、段 A、abc1234）\n  - 判定: マージ可\n' > "$T/e1.md"
  printf -- '- 1 回目（2026-01-02、fable、段 A、abc1234）\n  - 判定: マージ可\n' > "$T/e1-next-day.md"
  printf -- '- 2 回目（2026-01-02、fable、段 A、def5678）\n  - 判定: マージ可\n' > "$T/e2.md"
  "$HERE/pr-review-log.sh" 34 "$T/e1.md"
  "$HERE/pr-review-log.sh" 34 "$T/e1-next-day.md"
  "$HERE/pr-review-log.sh" 34 "$T/e2.md"
  assert_eq 1 "$(grep -c '^- 1 回目' "$FIX/body")" "同じ回と同じ先頭の記録は、日付が違っても 1 件"
  assert_eq 1 "$(grep -c '^- 2 回目' "$FIX/body")" "別の回は足される"
}

test_log_appends_to_block_in_body_edited_on_web_with_crlf() {
  printf '概要です。\r\n\r\n## レビューの経過\r\n<!-- progress-manager:review:start -->\r\n- 1 回目（2026-01-01、fable、段 A、abc1234）\r\n<!-- progress-manager:review:end -->\r\n\r\nCloses #12\r\n' > "$FIX/body"
  printf -- '- 2 回目（2026-01-02、fable、段 A、def5678）\n' > "$T/e2.md"
  "$HERE/pr-review-log.sh" 34 "$T/e2.md"
  assert_eq 1 "$(grep -c '## レビューの経過' "$FIX/body")" "見出しは増えない"
  assert_eq "- 2 回目（2026-01-02、fable、段 A、def5678）" "$(tr -d '\r' < "$FIX/body" | grep -B1 'review:end' | head -1)" "2 回目は、既存のブロックの末尾に入る"
}

# status.sh は、ブロックの最後の記録を、最新のレビューとみなす。
block_headings() { awk '/^<!-- progress-manager:review:start -->$/ { on = 1; next } /^<!-- progress-manager:review:end -->$/ { on = 0 } on && /^- /' "$FIX/body"; }

test_log_appends_a_round_at_the_end_even_when_the_block_has_a_larger_number() {
  # 別のレビュアーの古い記録が、大きい番号で残っている場面。新しく書く記録が、最新である。
  printf '## レビューの経過\n<!-- progress-manager:review:start -->\n- 3 回目（2026-01-03、codex、ランク A、ccccccc）\n  - 判定: マージ可\n<!-- progress-manager:review:end -->\n' > "$FIX/body"
  printf -- '- 1 回目（2026-02-01、opus、ランク A、ddddddd）\n  - 判定: 人の判断待ち\n' > "$T/entry.md"
  "$HERE/pr-review-log.sh" 34 "$T/entry.md"
  assert_eq "- 3 回目（2026-01-03、codex、ランク A、ccccccc）
- 1 回目（2026-02-01、opus、ランク A、ddddddd）" "$(block_headings)" "新しい記録は、番号に関わらず、最後に足す"
}

test_log_inserts_a_round_before_the_given_round() {
  # 途中の回の記録が本文から消えていて、あとから書き直す場面。次の回の記録の前に戻す。
  printf '概要です。\n\n## レビューの経過\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）\n  - 判定: 要修正の解消後にマージ可\n- 3 回目（2026-01-03、opus、ランク A、ccccccc）\n  - 判定: 人の判断待ち\n  - 件数: 判断が要る 1、要修正 0、推奨 0、任意 0\n<!-- progress-manager:review:end -->\n\nCloses #12\n' > "$FIX/body"
  printf -- '- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n  - 判定: マージ可\n' > "$T/entry.md"
  printf -- '- 3 回目（2026-01-03、opus、ランク A、ccccccc）\n  - 判定: 人の判断待ち\n' > "$T/next.md"
  "$HERE/pr-review-log.sh" -b "$T/next.md" 34 "$T/entry.md"
  expected='概要です。

## レビューの経過
<!-- progress-manager:review:start -->
- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）
  - 判定: 要修正の解消後にマージ可
- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）
  - 判定: マージ可
- 3 回目（2026-01-03、opus、ランク A、ccccccc）
  - 判定: 人の判断待ち
  - 件数: 判断が要る 1、要修正 0、推奨 0、任意 0
<!-- progress-manager:review:end -->

Closes #12'
  assert_eq "$expected" "$(cat "$FIX/body")" "指定した回の記録の前に入れる"
}

test_log_appends_a_round_when_the_given_round_is_not_in_the_block() {
  printf '## レビューの経過\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）\n  - 判定: マージ可\n<!-- progress-manager:review:end -->\n' > "$FIX/body"
  printf -- '- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n  - 判定: マージ可\n' > "$T/entry.md"
  printf -- '- 3 回目（2026-01-03、opus、ランク A、ccccccc）\n  - 判定: マージ可\n' > "$T/next.md"
  "$HERE/pr-review-log.sh" -b "$T/next.md" 34 "$T/entry.md"
  assert_eq "- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）
- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）" "$(block_headings)" "指定した回の記録が無ければ、最後に足す"
}

test_log_does_not_move_a_recorded_round() {
  printf '## レビューの経過\n<!-- progress-manager:review:start -->\n- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n  - 判定: マージ可\n- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）\n  - 判定: マージ可\n<!-- progress-manager:review:end -->\n' > "$FIX/body"
  cp "$FIX/body" "$T/before"
  printf -- '- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）\n  - 判定: マージ可\n' > "$T/entry.md"
  printf -- '- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n  - 判定: マージ可\n' > "$T/next.md"
  "$HERE/pr-review-log.sh" 34 "$T/entry.md"
  "$HERE/pr-review-log.sh" -b "$T/next.md" 34 "$T/entry.md"
  assert_eq "$(cat "$T/before")" "$(cat "$FIX/body")" "すでにある記録は、足さず、動かさない"
  assert_eq 0 "$(grep -c '^gh pr edit' "$FIX/gh.log" || true)" "本文を書き換えない"
}

test_log_looks_for_a_recorded_round_only_inside_the_block() {
  # ブロックの外に、同じ見出しの行がある場面。参考として貼った例や、転載である。
  printf '例:\n\n```\n- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n```\n\n## レビューの経過\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）\n  - 判定: マージ可\n<!-- progress-manager:review:end -->\n' > "$FIX/body"
  printf -- '- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）\n  - 判定: マージ可\n' > "$T/entry.md"
  "$HERE/pr-review-log.sh" 34 "$T/entry.md"
  assert_eq "- 1 回目（2026-01-01、opus、ランク A、aaaaaaa）
- 2 回目（2026-01-02、opus、ランク A、bbbbbbb）" "$(block_headings)" "ブロックに無い記録は、ブロックの外に同じ行があっても足す"
}

# --- claude-review.sh --------------------------------------------------------

# claude のスタブ。引数と stdin を控え、$FIX/claude.result を result にした出力を返す。
# 出力は、claude -p --output-format stream-json --verbose の形に合わせる。1 行が 1 つの JSON である。
# セッション ID は、--resume で渡されたものをそのまま返す。本物の claude も同じ ID を返す。
stub_claude() {
  cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$FIX/claude.calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/claude.calls"
echo "$*" > "$FIX/claude.args.$n"
cat > "$FIX/claude.stdin.$n"
s="sess-$n"; prev=""
for a in "$@"; do [ "$prev" = "--resume" ] && s="$a"; prev="$a"; done
jq -cn --arg s "$s" '{type:"system", subtype:"init", session_id:$s}'
[ -n "${CLAUDE_STUB_SLEEP:-}" ] && sleep "$CLAUDE_STUB_SLEEP"
# $FIX/claude.result.<呼び出しの番号> があれば、その呼び出しだけ、そちらを返す。
r="$FIX/claude.result"; [ -e "$r.$n" ] && r="$r.$n"
jq -cn --rawfile r "$r" '{type:"assistant", message:{content:[{type:"text", text:$r}]}}'
jq -cn --rawfile r "$r" --arg s "$s" \
  '{type:"result", subtype:"success", is_error:false, session_id:$s, result:$r,
    duration_api_ms:1200, total_cost_usd:0.5, num_turns:3, usage:{input_tokens:1, output_tokens:1}}'
touch "$FIX/claude.done.$n"
EOF
  chmod +x "$T/bin/claude"
}

wait_for_file() { # $1 できるのを待つファイル
  local n=0
  until [ -e "$1" ]; do
    n=$((n+1)); [ "$n" -lt 500 ] || { echo "    NG: $1 ができない"; return 1; }
    sleep 0.02
  done
}

# 呼び出しを、止められるように裏で始める。pid を CALLER に入れる。
# timeout は自分のプロセスグループを作り、止められると、グループごと止める。コマンドのタイムアウトで止められた場面にあたる。
# 出力は $T/call.out に残る。
start_call() { # 引数は claude-review.sh に渡す
  (cd "$T/repo" && exec timeout 60 "$HERE/claude-review.sh" "$@" > "$T/call.out" 2> /dev/null) &
  CALLER=$!
}
stop_call() { kill -TERM "$CALLER"; wait "$CALLER" 2>/dev/null || true; }

# レビューが始まってから（claude のスタブが呼ばれてから）、呼び出しを止める。
# 待ち時間で止めると、レビューが始まる前に止まっても気づけない。
call_and_stop_after_review_starts() { # 引数は claude-review.sh に渡す
  CLAUDE_STUB_SLEEP="${CLAUDE_STUB_SLEEP:-2}" start_call "$@"
  wait_for_file "$FIX/claude.calls"
  stop_call
}

# PR の head と同じコミットを HEAD に持つ作業ツリーを作る。
init_repo_and_pr() {
  git -C "$T/repo" init -q -b feat/12-x
  git -C "$T/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m first
  write_pr_json
  echo '{"comments":[]}' > "$FIX/issue.json"
  printf '概要です。\n\nCloses #12\n' > "$FIX/body"
}
write_pr_json() { # PR_CLOSING と PR_BODY で、紐づけと本文を差し替えられる
  local default_closing='[{"number":12}]'
  jq -n --arg oid "$(git -C "$T/repo" rev-parse HEAD)" --argjson closing "${PR_CLOSING:-$default_closing}" --arg body "${PR_BODY:-概要です。}" \
    '{number:34, title:"feat(x): y (#12)", headRefName:"feat/12-x", headRefOid:$oid, baseRefName:"main",
      closingIssuesReferences:$closing, body:$body}' > "$FIX/pr.json"
}
new_commit() {
  git -C "$T/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "$1"
  write_pr_json
}

REVIEW_RESULT='前置きです。
<<<FIX_REQUEST>>>
## 要修正
1. design.md の図が古い。
<<<PUBLIC_SUMMARY>>>
判定: 要修正の解消後にマージ可
件数: 要修正 1、推奨 0、任意 0
申し送り: なし
<<<INTERNAL_NOTES>>>
実測: スペックの直し漏れ 1 件。'

test_review_first_round_prints_fix_request_and_logs_public_summary() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34)"
  assert_contains "$out" "design.md の図が古い" "修正依頼が stdout に出る"
  case "$out" in *"実測:"*) echo "    NG: 内部の記録が stdout に出ている"; return 1 ;; esac
  body="$(cat "$FIX/body")"
  assert_contains "$body" "- 1 回目（" "PR 本文に 1 回目の記録が入る"
  assert_contains "$body" "  - 判定: 要修正の解消後にマージ可" "公開の要約が記録に入る"
  case "$body" in *"実測:"*) echo "    NG: 内部の記録が PR 本文に出ている"; return 1 ;; esac
}

test_review_second_round_resumes_the_same_session() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  first_head="$(git -C "$T/repo" rev-parse HEAD)"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  new_commit "fix review findings"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.args.2")" "--resume sess-1" "1 回目のセッションを続ける"
  assert_contains "$(cat "$FIX/claude.stdin.2")" "git diff $first_head..HEAD" "前回の先頭からの差分だけを見るよう頼む"
  assert_contains "$(cat "$FIX/body")" "- 2 回目（" "PR 本文に 2 回目の記録が入る"
}

test_review_refuses_when_local_head_is_not_the_pr_head() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  git -C "$T/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "not pushed"
  rc=0; err="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 1 "$rc" "終了コードは 1"
  assert_contains "$err" "push" "push を促す"
  assert_eq "" "$(cat "$FIX/claude.calls" 2>/dev/null)" "claude は呼ばれない"
}

test_review_same_head_returns_previous_result_without_new_review() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34)"
  assert_contains "$out" "design.md の図が古い" "前の修正依頼がもう一度出る"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "claude は 1 回しか呼ばれない"
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "PR 本文の記録は 1 件のまま"
}

test_review_survives_caller_being_killed_midway() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  call_and_stop_after_review_starts 34
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "design.md の図が古い" "呼び直すと、走っていたレビューの結果が得られる"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "claude は 1 回しか呼ばれない"
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "PR 本文の記録は 1 件"
}

issue_with_tier() { # $1 最新の実装依頼に書くレビューランク
  jq -n --arg t "$1" '{comments:[
    {body:"## 実装依頼（2026-01-01、Codex）\n- レビューランク: A"},
    {body:"レビューからの申し送りです。"},
    {body:("## 実装依頼（2026-01-02、Codex）\n- 範囲: x\n- レビューランク: " + $t + "\n")}]}' > "$FIX/issue.json"
}

test_review_ignores_the_old_name_of_the_rank_line() {
  stub_claude; init_repo_and_pr
  jq -n '{comments:[{body:"## 実装依頼（2026-01-01、Codex）\n- レビューの段: B"}]}' > "$FIX/issue.json"
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.args.1")" "--model claude-opus-5-5" "旧称「レビューの段」は読まず、ランク A として扱う"
}

test_review_tier_b_from_latest_request_comment_uses_cheaper_model() {
  stub_claude; init_repo_and_pr; issue_with_tier B
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.args.1")" "--model sonnet" "ランク B は sonnet で見る"
  assert_contains "$(cat "$FIX/body")" "、ランク B、" "PR 本文の記録にランクが入る"
  assert_contains "$(cat "$FIX/claude.stdin.1")" "要修正だけ" "ランク B のプロンプトは要修正に絞る"
}

test_review_tier_b_does_not_review_again_after_fixes() {
  stub_claude; init_repo_and_pr; issue_with_tier B
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  new_commit "fix"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1)"
  assert_contains "$out" "再レビューはありません" "再レビューしないことを伝える"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "claude は 1 回しか呼ばれない"
}

test_review_tier_a_stops_after_three_rounds() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  for n in 2 3; do new_commit "fix $n"; (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null); done
  new_commit "fix 4"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1)"
  assert_contains "$out" "上限" "上限に達したことを伝える"
  assert_eq 3 "$(cat "$FIX/claude.calls")" "claude は 3 回まで"
}

test_review_without_delimiters_returns_whole_result() {
  stub_claude; init_repo_and_pr
  echo '区切りを忘れたレビューです。要修正: 図が古い。' > "$FIX/claude.result"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "要修正: 図が古い" "全文が stdout に出る"
  assert_contains "$(cat "$FIX/body")" "要約を読み取れませんでした" "PR 本文には、読み取れなかったことを記録する"
}

test_review_claude_error_is_reported_and_can_be_retried() {
  init_repo_and_pr
  cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$FIX/claude.calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/claude.calls"
cat > /dev/null
echo '{"type":"result","is_error":true,"session_id":"sess-x","result":"Failed to authenticate: OAuth session expired"}'
exit 1
EOF
  chmod +x "$T/bin/claude"
  rc=0; err="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 1 "$rc" "終了コードは 1"
  assert_contains "$err" "Failed to authenticate" "claude のエラーの文面を伝える"
  assert_contains "$err" "レビューは行われていません" "レビューされていないことを明示する"
  case "$(cat "$FIX/body")" in *"回目（"*) echo "    NG: PR 本文に記録が入っている"; return 1 ;; esac
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1) || true
  assert_eq 2 "$(cat "$FIX/claude.calls")" "呼び直すと、もう一度 claude を試す"
  assert_eq "1 回目 失敗
1 回目 失敗" "$(cut -f2,3 "$PM_STATE_DIR/reviews/acme--shop/pr-34/calls.log" | tr '\t' ' ')" "レビューにならなかった呼び出しも残る"
}

test_review_error_reported_with_exit_code_0_is_retried_on_the_next_call() {
  # claude が終了コード 0 のまま、結果の行でエラーを報告する場面。bosun は、終了コードだけを見て済みの結果として持つ。
  init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$FIX/claude.calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/claude.calls"
cat > /dev/null
jq -cn '{type:"system", subtype:"init", session_id:"sess-x"}'
if [ "$n" -le 7 ]; then
  jq -cn '{type:"result", is_error:true, session_id:"sess-x", usage:{}, result:"API Error: overloaded"}'
else
  jq -cn --rawfile r "$FIX/claude.result" '{type:"result", is_error:false, session_id:"sess-x", usage:{}, result:$r}'
fi
EOF
  chmod +x "$T/bin/claude"
  rc=0; err="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 1 "$rc" "1 度目の呼び出しは、終了コード 1"
  assert_contains "$err" "API Error: overloaded" "claude のエラーの文面を伝える"
  assert_contains "$err" "レビューは行われていません" "レビューされていないことを明示する"
  case "$(cat "$FIX/body")" in *"回目（"*) echo "    NG: PR 本文に記録が入っている"; return 1 ;; esac
  # エラーが何度続いても、呼び直すたびに 1 回ずつ試す。済みのエラーをたどるだけで終わらない。
  for n in 2 3 4 5 6 7; do
    rc=0; (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1) || rc=$?
    assert_eq 1 "$rc" "$n 度目もエラーなら、終了コード 1"
    assert_eq "$n" "$(cat "$FIX/claude.calls")" "$n 度目の呼び出しは、済みのエラーを返さずに、もう一度 claude を試す"
  done
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "design.md の図が古い" "通れば、修正依頼が出る"
  assert_eq 8 "$(cat "$FIX/claude.calls")" "エラーだった回を飛ばして、1 回だけ claude を呼ぶ"
  assert_contains "$(cat "$FIX/body")" "- 1 回目（" "エラーだった呼び出しは、回に数えない"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_eq 8 "$(cat "$FIX/claude.calls")" "済みの先頭を呼び直しても、claude は呼ばない"
}

test_review_does_not_start_while_the_review_of_the_previous_head_is_running() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  CLAUDE_STUB_SLEEP=3 call_and_stop_after_review_starts 34
  new_commit "pushed while the review is running"
  rc=0; err="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 1 "$rc" "終了コードは 1"
  assert_contains "$err" "bosun がレビューを始めませんでした" "始めなかったことを伝える"
  assert_contains "$err" "別の見張り役が動いている" "bosun の理由を伝える"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "claude は、前の先頭の 1 回しか呼ばれない"
  case "$(cat "$FIX/body")" in *"回目（"*) echo "    NG: PR 本文に記録が入っている"; return 1 ;; esac
}

wait_for_gh_call() { # $1 待つ gh の呼び出しの先頭
  local n=0
  until grep -q "^gh $1" "$FIX/gh.log" 2>/dev/null; do
    n=$((n+1)); [ "$n" -lt 500 ] || { echo "    NG: gh $1 まで進まない"; return 1; }
    sleep 0.02
  done
}

RECORD_FILES="done entry.md fix-request.md head internal.md out.json prompt.md public.md request-key result.md run.sh"

test_review_puts_a_round_record_in_place_only_when_it_is_complete() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  touch "$FIX/hold-edit"
  CLAUDE_STUB_SLEEP=1 start_call 34
  wait_for_file "$FIX/claude.calls"
  [ ! -e "$r" ] || { echo "    NG: レビューが終わる前に、回の場所に記録がある"; return 1; }
  # 記録は、そろえて回の場所に置いてから、PR 本文に書く。
  wait_for_gh_call "pr edit"
  assert_eq "$RECORD_FILES" "$(ls "$r" | tr '\n' ' ' | sed 's/ $//')" "PR 本文に書く時点で、回の記録がそろっている"
  stop_call; rm "$FIX/hold-edit"
  assert_eq "" "$(find "$PM_STATE_DIR/reviews/acme--shop/pr-34" -maxdepth 1 -name '.round-*')" "書きかけの記録を残さない"
}

test_review_writes_the_pr_body_later_when_a_call_stopped_after_recording_the_round() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  # 回の記録を置いたあと、PR 本文に書く前に止められた呼び出しを作る。
  touch "$FIX/hold-edit"
  start_call -m sonnet 34
  wait_for_gh_call "pr edit"
  stop_call; rm "$FIX/hold-edit"
  case "$(cat "$FIX/body")" in *"回目（"*) echo "    NG: 止められたのに、PR 本文に記録がある"; return 1 ;; esac
  # 別のモデルで呼び直しても、記録した回のレビューを返し、同じレビューを PR 本文に書く。
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "design.md の図が古い" "記録した回の修正依頼を返す"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "レビューし直さない"
  assert_contains "$(cat "$FIX/body")" "- 1 回目（" "PR 本文に、記録した回を書く"
  assert_contains "$(cat "$FIX/body")" "、sonnet、" "PR 本文のモデルは、記録した回のレビューのものである"
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "PR 本文の記録は 1 件"
}

test_review_writes_a_missing_round_to_the_pr_body_before_starting_the_next_round() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  touch "$FIX/hold-edit"
  start_call 34
  wait_for_gh_call "pr edit"
  stop_call; rm "$FIX/hold-edit"
  new_commit "fix review findings"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_eq "- 1 回目（
- 2 回目（" "$(grep -o '^- [0-9]* 回目（' "$FIX/body")" "抜けていた 1 回目を書いてから、2 回目を書く"
}

test_review_shows_the_recorded_round_when_another_request_recorded_it_first() {
  # 同じ先頭に、指定の違う 2 つの依頼がレビューを走らせた場面。回の記録は、先に置いたほうである。
  stub_claude; init_repo_and_pr
  printf '<<<FIX_REQUEST>>>\nSONNET の指摘\n<<<PUBLIC_SUMMARY>>>\n判定: マージ可\n' > "$FIX/claude.result.1"
  printf '<<<FIX_REQUEST>>>\nOPUS の指摘\n<<<PUBLIC_SUMMARY>>>\n判定: マージ不可\n' > "$FIX/claude.result.2"
  # sonnet のレビューは終わるが、呼んだ側は記録の前に止められている。
  CLAUDE_STUB_SLEEP=1 call_and_stop_after_review_starts -m sonnet 34
  wait_for_file "$FIX/claude.done.1"
  # opus の依頼がレビューを始める。sonnet の見張り役が終わるまでは断られるので、始まるまで呼び直す。
  n=0; until [ "$(cat "$FIX/claude.calls")" = 2 ]; do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "    NG: opus のレビューが始まらない"; return 1; }
    CLAUDE_STUB_SLEEP=2 start_call 34; sleep 0.3
    [ "$(cat "$FIX/claude.calls")" = 2 ] || stop_call
  done
  # opus のレビューが走っている間に、sonnet の呼び直しが、先に回を記録する。
  first="$(cd "$T/repo" && "$HERE/claude-review.sh" -m sonnet 34 2>/dev/null)"
  assert_contains "$first" "SONNET の指摘" "sonnet の呼び直しは、sonnet の結果を記録して返す"
  # opus の呼び出しは、レビューが終わると、記録した回（sonnet）を返す。
  rc=0; wait "$CALLER" || rc=$?
  assert_eq 0 "$rc" "opus の呼び出しは、エラーにならない"
  assert_contains "$(cat "$T/call.out")" "SONNET の指摘" "opus の呼び出し自身に、記録した回の修正依頼を返す"
  case "$(cat "$T/call.out")" in *"OPUS の指摘"*) echo "    NG: 記録していないレビューの修正依頼を返している"; return 1 ;; esac
  assert_eq 2 "$(cat "$FIX/claude.calls")" "レビューは、依頼ごとに 1 回ずつ走っている"
  second="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$second" "SONNET の指摘" "opus の依頼を呼び直しても、記録した回の修正依頼を返す"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  assert_contains "$(cat "$r/fix-request.md")" "SONNET の指摘" "回の記録は、先に置いたレビューのものである"
  assert_contains "$(cat "$r/run.sh")" "--agent-arg=sonnet" "記録するコマンドも、同じレビューのものである"
  assert_contains "$(cat "$FIX/body")" "、sonnet、" "PR 本文も、同じレビューのものである"
  assert_contains "$(cat "$FIX/body")" "判定: マージ可" "PR 本文の要約も、同じレビューのものである"
  # calls.log の行は、依頼の鍵を持つ。回の記録の request-key と同じ鍵の行が、記録したレビューの呼び出しである。
  log="$PM_STATE_DIR/reviews/acme--shop/pr-34/calls.log"
  key="$(cat "$r/request-key")"
  assert_contains "$key" ":sonnet:" "回の記録は、sonnet の依頼のものである"
  assert_eq "中断
合流" "$(awk -F '\t' -v k="$key" '$4 == k { print $3 }' "$log")" "記録したレビューの呼び出しを、鍵で見分けられる"
  assert_eq "開始" "$(awk -F '\t' -v k="$key" '$4 != k && $3 == "開始" { print $3 }' "$log")" "記録しなかったレビューの開始は、別の鍵で残る"
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "PR 本文の記録は 1 件"
  assert_eq "" "$(find "$PM_STATE_DIR/reviews/acme--shop/pr-34" -maxdepth 1 -name '.round-*')" "使わなかった下書きを残さない"
}

test_review_does_not_reuse_a_round_that_another_head_recorded_meanwhile() {
  # レビューを待っている間に、別の先頭のレビューが、同じ番号の回を記録した場面。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  (cd "$T/repo"; rc=0; CLAUDE_STUB_SLEEP=2 "$HERE/claude-review.sh" 34 > "$T/out" 2> "$T/err" || rc=$?; echo "$rc" > "$T/rc") &
  wait_for_file "$FIX/claude.calls"
  mkdir -p "$r"
  echo "0000000000000000000000000000000000000000" > "$r/head"
  echo "0000000000000000000000000000000000000000:rank-A:claude-opus-5-5:other" > "$r/request-key"
  printf -- '- 1 回目（2026-01-01、claude-opus-5-5、ランク A、0000000）\n  - 判定: マージ可\n' > "$r/entry.md"
  echo "別の先頭の修正依頼" > "$r/fix-request.md"; : > "$r/public.md"; touch "$r/done"
  wait
  assert_eq 1 "$(cat "$T/rc")" "終了コードは 1"
  assert_contains "$(cat "$T/err")" "別の先頭のレビューが、先に記録しています" "回の番号が使われたことを伝える"
  case "$(cat "$T/out")" in *"別の先頭の修正依頼"*) echo "    NG: 別の先頭の修正依頼を返している"; return 1 ;; esac
  assert_eq "別の先頭の修正依頼" "$(cat "$r/fix-request.md")" "先に置かれた記録を書き換えない"
  # 呼び直すと、次の回として、前回からの差分を頼む。
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "design.md の図が古い" "呼び直すと、修正依頼が出る"
  assert_contains "$(cat "$FIX/body")" "- 2 回目（" "次の回として記録する"
}

test_review_restores_every_round_missing_from_the_pr_body() {
  # PR 本文は、全体を読んでから書き換える。遅れた書き込みや手での編集で、途中の回の記録が消えることがある。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  cp "$FIX/body" "$T/body-after-round-1"
  for n in 2 3; do new_commit "fix $n"; (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null); done
  cp "$FIX/body" "$T/body-after-round-3"
  cp "$T/body-after-round-1" "$FIX/body"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  assert_eq "- 1 回目（
- 2 回目（
- 3 回目（" "$(grep -o '^- [0-9]* 回目（' "$FIX/body")" "消えていた回を、すべて書き直す"
  # 途中の回だけが消えていた場合も、番号の順に戻す。status.sh は、最後の記録を最新とみなす。
  awk '/^- 2 回目（/ { skip = 1; next } /^- [0-9]+ 回目（/ { skip = 0 } /^<!-- progress-manager:review:end -->/ { skip = 0 } !skip' "$T/body-after-round-3" > "$FIX/body"
  assert_eq "- 1 回目（
- 3 回目（" "$(grep -o '^- [0-9]* 回目（' "$FIX/body")" "テストの前提: 2 回目だけが消えている"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  assert_eq "$(cat "$T/body-after-round-3")" "$(cat "$FIX/body")" "途中の回を、次の回の前に書き直す。最新の回が最後にある"
}

test_review_updates_the_pr_body_one_call_at_a_time() {
  # 本文を読んでから書くまでの間に、別の呼び出しが本文を読むと、あとから書いた側が、先の記録を消す。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  body_reads() { grep -c '^gh pr view .*-q .body' "$FIX/gh.log" 2>/dev/null || true; }
  pr_reads() { grep -c '^gh pr view .*--json number' "$FIX/gh.log" 2>/dev/null || true; }
  touch "$FIX/hold-edit"
  start_call 34
  wait_for_gh_call "pr edit"
  first="$CALLER"
  reads_before="$(body_reads)"; calls_before="$(pr_reads)"
  # 2 つ目の呼び出しが始まったことを確かめてから、本文を読んでいないことを確かめる。
  start_call 34
  n=0; until [ "$(pr_reads)" -gt "$calls_before" ]; do n=$((n+1)); [ "$n" -lt 500 ] || { echo "    NG: 2 つ目の呼び出しが始まらない"; return 1; }; sleep 0.02; done
  sleep 0.5
  assert_eq "$reads_before" "$(body_reads)" "先の呼び出しが書き終わるまで、本文を読まない"
  rm "$FIX/hold-edit"
  wait "$first" 2>/dev/null || true; wait "$CALLER" 2>/dev/null || true
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "PR 本文の記録は 1 件"
}

test_review_keeps_its_round_last_when_the_body_has_a_larger_number_of_another_reviewer() {
  # PR 本文に、別のレビュアーの古い記録が、大きい番号で残っている場面。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  printf '概要です。\n\n## レビューの経過\n<!-- progress-manager:review:start -->\n- 3 回目（2026-01-03、codex、ランク A、ccccccc）\n  - 判定: マージ可\n  - 件数: 判断が要る 0、要修正 0、推奨 0、任意 0\n<!-- progress-manager:review:end -->\n\nCloses #12\n' > "$FIX/body"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(block_headings | tail -1)" "- 1 回目（" "新しいレビューの記録が、ブロックの最後にある"
  assert_eq 2 "$(block_headings | wc -l | tr -d ' ')" "別のレビュアーの記録は、残す"
}

test_review_does_not_move_its_round_past_a_newer_record_of_another_reviewer() {
  # このスクリプトのレビューのあとで、別のレビュアーが記録を足した場面。最新は、別のレビュアーの記録である。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  printf -- '- 1 回目（2026-02-01、codex、ランク A、eeeeeee）\n  - 判定: 人の判断待ち\n' > "$T/other.md"
  "$HERE/pr-review-log.sh" 34 "$T/other.md"
  cp "$FIX/body" "$T/before"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  assert_eq "$(cat "$T/before")" "$(cat "$FIX/body")" "済みの回を呼び直しても、記録の並びを変えない"
}

test_review_call_with_other_arguments_for_claude_is_a_different_request() {
  # メモリの場所が変わると、claude に渡す --add-dir が変わる。合流すると、記録するコマンドが実際のレビューと食い違う。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  name="$(echo "$T/repo" | sed 's#/#-#g')"
  mkdir -p "$T/projects-a/$name/memory" "$T/projects-b/$name/memory"
  PM_CLAUDE_PROJECTS_DIR="$T/projects-a" call_and_stop_after_review_starts 34
  rc=0; (cd "$T/repo" && PM_CLAUDE_PROJECTS_DIR="$T/projects-b" "$HERE/claude-review.sh" 34 > /dev/null 2>&1) || rc=$?
  assert_eq 1 "$rc" "claude への指定が違う呼び出しは、走っているレビューに合流しない"
  wait_for_file "$FIX/claude.done.1"
  n=0; until (cd "$T/repo" && PM_CLAUDE_PROJECTS_DIR="$T/projects-b" "$HERE/claude-review.sh" 34 > /dev/null 2>&1); do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "    NG: 先のレビューが終わっても始まらない"; return 1; }; sleep 0.05
  done
  assert_contains "$(cat "$FIX/claude.args.2")" "--add-dir $T/projects-b/$name/memory" "頼んだ指定で claude を呼ぶ"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  assert_contains "$(cat "$r/run.sh")" "--agent-arg=$T/projects-b/$name/memory" "記録するコマンドは、実際にレビューした指定である"
}

test_review_keeps_the_same_session_when_the_rank_changes_between_rounds() {
  stub_claude; init_repo_and_pr; issue_with_tier B
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" -t B 34 > /dev/null)
  new_commit "fix"
  (cd "$T/repo" && "$HERE/claude-review.sh" -t A 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.args.2")" "--resume sess-1" "ランクを変えても、同じ PR のセッションを続ける"
  assert_contains "$(cat "$FIX/claude.args.2")" "--model claude-opus-5-5" "モデルは、新しいランクのものにする"
  assert_contains "$(cat "$FIX/body")" "- 2 回目（" "2 回目として記録する"
}

test_review_call_with_another_model_is_a_different_request_and_does_not_join() {
  # 合流すると、記録するモデルやコマンドが、実際に走ったレビューのものと食い違う。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  call_and_stop_after_review_starts -m sonnet 34
  rc=0; err="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 1 "$rc" "別のモデルの呼び出しは、走っているレビューに合流しない"
  assert_contains "$err" "bosun がレビューを始めませんでした" "始めなかったことを伝える"
  wait_for_file "$FIX/claude.done.1"
  # 先のレビューが終わってから呼び直すと、頼んだモデルでレビューする。
  n=0; until out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"; do n=$((n+1)); [ "$n" -lt 100 ] || { echo "    NG: 先のレビューが終わっても始まらない"; return 1; }; sleep 0.05; done
  assert_contains "$out" "design.md の図が古い" "修正依頼が出る"
  assert_eq 2 "$(cat "$FIX/claude.calls")" "頼んだモデルで、もう一度 claude を呼ぶ"
  assert_contains "$(cat "$FIX/claude.args.2")" "--model claude-opus-5-5" "頼んだモデルで呼ぶ"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  assert_contains "$(cat "$FIX/body")" "、claude-opus-5-5、" "PR 本文のモデルは、実際にレビューしたモデルである"
  assert_contains "$(cat "$r/run.sh")" "--agent-arg=claude-opus-5-5" "記録するコマンドも、実際にレビューしたモデルである"
  assert_eq "$(cat "$FIX/claude.stdin.2")" "$(cat "$r/prompt.md")" "記録するプロンプトは、実際に渡したものである"
}

test_review_tells_how_to_install_bosun_when_it_is_missing() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  rc=0; err="$(cd "$T/repo" && PM_BOSUN_BIN="$T/bin/no-such-bosun" "$HERE/claude-review.sh" 34 2>&1 >/dev/null)" || rc=$?
  assert_eq 2 "$rc" "終了コードは 2"
  assert_contains "$err" "cargo install" "入れ方を伝える"
  assert_eq "" "$(cat "$FIX/claude.calls" 2>/dev/null)" "claude は呼ばれない"
}

test_review_passes_long_lived_token_from_file_without_leaving_it_in_state() {
  init_repo_and_pr
  cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo "${CLAUDE_CODE_OAUTH_TOKEN:-}" > "$FIX/claude.token"
jq -cn '{type:"system", subtype:"init", session_id:"s"}'
jq -cn '{type:"result", is_error:false, session_id:"s", usage:{}, result:"<<<FIX_REQUEST>>>\n指摘なし\n<<<PUBLIC_SUMMARY>>>\n判定: マージ可"}'
EOF
  chmod +x "$T/bin/claude"
  echo "tok-secret-123" > "$T/token"; chmod 600 "$T/token"
  (cd "$T/repo" && PM_CLAUDE_TOKEN_FILE="$T/token" "$HERE/claude-review.sh" 34 > /dev/null)
  assert_eq "tok-secret-123" "$(cat "$FIX/claude.token")" "claude にトークンが渡る"
  assert_eq "" "$(grep -rl 'tok-secret-123' "$T/state" "$T/bosun" || true)" "state と bosun のファイルにトークンが残らない"
}

test_review_finds_issue_from_closes_line_when_github_does_not_link_it() {
  # base が default 以外の PR では、GitHub は Closes を紐づけず closingIssuesReferences が空になる。
  stub_claude
  PR_CLOSING='[]' PR_BODY=$'概要です。\r\n\r\nCloses #12\r\n' init_repo_and_pr
  issue_with_tier B
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.stdin.1")" "gh issue view 12 --comments" "プロンプトに Issue への導線がある"
  assert_contains "$(cat "$FIX/claude.args.1")" "--model sonnet" "Issue の実装依頼からランク B を読めている"
}

test_review_reads_tier_from_request_even_when_a_later_addendum_has_no_tier() {
  stub_claude; init_repo_and_pr
  jq -n '{comments:[
    {body:"## 実装依頼（2026-01-01、Codex）\n- レビューランク: B"},
    {body:"## 実装依頼への追記（2026-01-02）\n- 範囲を 1 ファイル広げます。"}]}' > "$FIX/issue.json"
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.args.1")" "--model sonnet" "追記にランクの行が無くても、元の依頼のランク B を読む"
}

test_review_tier_c_does_not_call_reviewer_and_tells_to_stop() {
  stub_claude; init_repo_and_pr; issue_with_tier C
  rc=0; out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>&1)" || rc=$?
  assert_eq 0 "$rc" "正常に終わる"
  assert_contains "$out" "ランク C はレビューを呼びません" "レビューが無いことを伝える"
  assert_eq "" "$(cat "$FIX/claude.calls" 2>/dev/null)" "claude は呼ばれない"
}

test_review_allows_only_check_commands_of_pnpm() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  args="$(cat "$FIX/claude.args.1")"
  case "$args" in *"Bash(pnpm *)"*) echo "    NG: pnpm を丸ごと許可している（exec と dlx で任意のコマンドが通る）"; return 1 ;; esac
  for c in "pnpm test" "pnpm typecheck" "pnpm knip" "pnpm turbo run"; do
    assert_contains "$args" "Bash($c *)" "$c は許可する"
  done
}

test_review_logs_only_the_three_known_lines_of_public_summary() {
  stub_claude; init_repo_and_pr
  cat > "$FIX/claude.result" <<'EOF'
<<<FIX_REQUEST>>>
指摘なし
<<<PUBLIC_SUMMARY>>>
以下が要約です。
判定: マージ可
件数: 要修正 0、推奨 0、任意 0
申し送り: なし
補足: 実装者は今回も図を直し漏らした。
<<<INTERNAL_NOTES>>>
なし
EOF
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  body="$(cat "$FIX/body")"
  assert_contains "$body" "  - 判定: マージ可" "判定は出る"
  assert_contains "$body" "  - 申し送り: なし" "申し送りは出る"
  case "$body" in *"補足:"*|*"以下が要約"*) echo "    NG: 決めた 3 種以外の行が PR 本文に出ている"; return 1 ;; esac
}

test_review_ignores_an_unfinished_round_left_by_the_script_before_bosun() {
  # bosun に載せ替える前のスクリプトは、回のディレクトリを始めに作り、pid と結果のファイルを置いていた。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  r="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"; mkdir -p "$r"
  git -C "$T/repo" rev-parse HEAD > "$r/head"
  echo 99999 > "$r/pid"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$out" "design.md の図が古い" "終わっていない回は、レビューし直す"
  assert_eq 1 "$(cat "$FIX/claude.calls")" "claude を呼ぶ"
  assert_contains "$(cat "$FIX/body")" "- 1 回目（" "回の番号は進めず、1 回目として記録する"
  [ ! -e "$r/pid" ] || { echo "    NG: 古い pid のファイルが残っている"; return 1; }
  [ -e "$r/done" ] || { echo "    NG: 回の記録が終わっていない"; return 1; }
}

test_review_keeps_records_of_a_round_but_no_process_state() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  s="$PM_STATE_DIR/reviews/acme--shop/pr-34"; r="$s/round-1"
  assert_eq "$(git -C "$T/repo" rev-parse HEAD)" "$(cat "$r/head")" "レビューした先頭を残す"
  assert_contains "$(cat "$r/fix-request.md")" "design.md の図が古い" "修正依頼の全文を残す"
  assert_contains "$(cat "$r/internal.md")" "実測:" "内部の記録を残す"
  assert_eq '{"duration_api_ms":1200,"total_cost_usd":0.5,"num_turns":3}' \
    "$(jq -c '{duration_api_ms, total_cost_usd, num_turns}' "$r/out.json")" "所要と費用を、claude の結果の行から残す"
  assert_contains "$(cat "$r/run.sh")" "run acme/shop#34 --kind review --agent claude" "起動したコマンドを残す"
  assert_contains "$(cat "$r/run.sh")" "--prompt-file $r/prompt.md" "コマンドは、記録の場所のプロンプトを指す"
  assert_contains "$(cat "$r/prompt.md")" "PR #34 をレビューしてください" "プロンプトを残す"
  # 起動、待ち、セッションの再開は bosun が持つ。プロセスの状態を、こちらには置かない。
  assert_eq "" "$(find "$s" -name pid -o -name session_id -o -name 'out.json.tmp' -o -name err.log)" "プロセスの状態のファイルは作らない"
}

test_review_recorded_command_can_be_rerun_with_another_model_and_job_key() {
  # MODELS.md の「レビューの対照の手順」と同じ置換で、run.sh を流し直す。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  R="$PM_STATE_DIR/reviews/acme--shop/pr-34/round-1"
  C="$R/contrast-fable"
  mkdir -p "$C"
  sed 's/PR #34 をレビューしてください/PR #34 を対照としてレビューしてください/' "$R/prompt.md" > "$C/prompt.md"
  sed -e 's/--agent-arg=claude-opus-5-5/--agent-arg=fable/' -e 's|--job-key [^ ]*|--job-key contrast-fable--acme--shop--pr-34|' -e "s#$R/#$C/#g" "$R/run.sh" > "$C/run.sh"
  (cd "$T/repo" && bash "$C/run.sh") > "$C/bosun.out"
  assert_contains "$(cat "$C/bosun.out")" "request: started" "別のジョブとして、新しく始まる"
  assert_contains "$(cat "$FIX/claude.args.2")" "--model fable" "替えたモデルで claude を呼ぶ"
  case "$(cat "$FIX/claude.args.2")" in *"--resume"*) echo "    NG: 元のレビューのセッションを再開している"; return 1 ;; esac
  assert_contains "$(cat "$FIX/claude.stdin.2")" "対照としてレビュー" "出力先に置いたプロンプトを渡す"
  jq -cR 'fromjson? | select(.type == "result")' "$(sed -n 's/^log: //p' "$C/bosun.out")" | tail -1 > "$C/out.json"
  assert_eq '{"duration_api_ms":1200,"total_cost_usd":0.5,"num_turns":3}' \
    "$(jq -c '{duration_api_ms, total_cost_usd, num_turns}' "$C/out.json")" "所要と費用は、出力の log の行が指すファイルから読める"
  assert_eq 1 "$(grep -c '回目（' "$FIX/body")" "対照のレビューは、PR 本文に記録しない"
}

test_review_logs_each_call_as_interrupted_joined_or_reshown() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  call_and_stop_after_review_starts 34
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  log="$PM_STATE_DIR/reviews/acme--shop/pr-34/calls.log"
  assert_eq "1 回目 中断
1 回目 合流
1 回目 済みの再表示" "$(cut -f2,3 "$log" | tr '\t' ' ')" "呼び出しごとに、回と種類が 1 行ずつ残る"
  assert_eq 3 "$(cut -f1 "$log" | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}')" "各行の先頭は時刻"
}

test_review_logs_a_call_that_ran_to_the_end_as_started() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  before="$(date +%s)"
  (cd "$T/repo" && CLAUDE_STUB_SLEEP=3 "$HERE/claude-review.sh" 34 > /dev/null 2>&1)
  log="$PM_STATE_DIR/reviews/acme--shop/pr-34/calls.log"
  assert_eq "1 回目 開始" "$(cut -f2,3 "$log" | tr '\t' ' ')" "最後まで待った呼び出しは、開始として残る"
  # 記録はレビューが終わってから書くが、時刻は呼び出しを始めた時刻にする。レビューの開始の時刻として使えるようにするためである。
  logged="$(date -d "$(cut -f1 "$log")" +%s)"
  [ $(( logged - before )) -le 1 ] || { echo "    NG: 時刻が、呼び出しを始めた時刻でない（$(( logged - before )) 秒あと）"; return 1; }
}

test_review_tells_implementer_to_stop_when_a_finding_needs_human_decision() {
  stub_claude; init_repo_and_pr
  cat > "$FIX/claude.result" <<'EOF'
<<<FIX_REQUEST>>>
## 判断が要る
1. 入力の検証を、この PR で直すか #99 へ送るかを決めてください。
## 要修正
1. design.md の図が古い。
<<<PUBLIC_SUMMARY>>>
判定: 人の判断待ち
件数: 判断が要る 1、要修正 1、推奨 0、任意 0
申し送り: なし
<<<INTERNAL_NOTES>>>
なし
EOF
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  assert_contains "$(echo "$out" | head -3)" "「判断が要る」の指摘が 1 件あります" "先頭で件数を伝える"
  assert_contains "$(echo "$out" | head -3)" "止まってください" "先頭で、止まるよう伝える"
  assert_contains "$out" "#99 へ送るか" "指摘の本文も出る"
  assert_contains "$(cat "$FIX/body")" "  - 件数: 判断が要る 1、要修正 1" "PR 本文の件数に、判断が要る件数が入る"
}

test_review_does_not_tell_to_stop_when_no_finding_needs_human_decision() {
  stub_claude; init_repo_and_pr
  printf '<<<FIX_REQUEST>>>\n指摘なし\n<<<PUBLIC_SUMMARY>>>\n判定: マージ可\n件数: 判断が要る 0、要修正 0、推奨 0、任意 0\n申し送り: なし\n' > "$FIX/claude.result"
  out="$(cd "$T/repo" && "$HERE/claude-review.sh" 34 2>/dev/null)"
  case "$out" in *"止まってください"*) echo "    NG: 判断が要る指摘が 0 件なのに、止まるよう伝えている"; return 1 ;; esac
}

test_review_prompt_keeps_a_path_for_human_decisions_and_request_errors() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  prompt="$(cat "$FIX/claude.stdin.1")"
  assert_contains "$prompt" "実装依頼と設計ドキュメントが食い違うときは、設計を正とし、食い違いそのものを" "依頼の誤りを、実装者とレビュアーが共有しない"
  assert_contains "$prompt" "重大度順（判断が要る、要修正、推奨、任意）" "修正依頼に 4 つめの区分がある"
  assert_contains "$prompt" "件数: 判断が要る <n>、要修正 <n>、推奨 <n>、任意 <n>" "件数の行に、判断が要る件数がある"
}

test_review_prompt_tells_reviewer_to_run_bash_one_command_at_a_time() {
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  assert_contains "$(cat "$FIX/claude.stdin.1")" "Bash は 1 コマンドずつ実行する。パイプ、;、プロセス置換を使わない。ファイルは Read と Grep で読む" "複合の Bash は拒否されるので、先に伝える"
}

test_review_logs_calls_that_end_without_a_review() {
  stub_claude; init_repo_and_pr; issue_with_tier B
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  new_commit "fix"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  log="$PM_STATE_DIR/reviews/acme--shop/pr-34/calls.log"
  assert_eq "1 回目 開始
2 回目 再レビューなし" "$(cut -f2,3 "$log" | tr '\t' ' ')" "再レビューなしで終わる呼び出しも残る"
  issue_with_tier A; rm -rf "$PM_STATE_DIR/reviews/acme--shop/pr-34"
  (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null)
  for n in 2 3 4; do new_commit "fix $n"; (cd "$T/repo" && "$HERE/claude-review.sh" 34 > /dev/null); done
  assert_eq "4 回目 上限" "$(tail -1 "$log" | cut -f2,3 | tr '\t' ' ')" "上限で終わる呼び出しも残る"
}

test_review_runs_claude_restricted_so_only_the_allow_list_applies() {
  # 設定ファイルの auto モードの分類器が、許可リストに無い pnpm exec を通した（実運用で確認）。
  stub_claude; init_repo_and_pr
  echo "$REVIEW_RESULT" > "$FIX/claude.result"
  mem="$T/projects/$(echo "$T/repo" | sed 's#/#-#g')/memory"; mkdir -p "$mem"
  (cd "$T/repo" && PM_CLAUDE_PROJECTS_DIR="$T/projects" "$HERE/claude-review.sh" 34 > /dev/null)
  args="$(cat "$FIX/claude.args.1")"
  assert_contains "$args" "--restricted" "settings ファイルを読まない"
  assert_contains "$args" "--tools Bash,Read,Grep,Glob" "restricted で消える Bash を名指しで戻す"
  assert_contains "$args" "--add-dir $mem" "メモリのディレクトリは読めるようにする"
}

# --- status.sh ---------------------------------------------------------------

test_status_shows_review_log_of_open_prs() {
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  jq -n '[{number:34, title:"feat", headRefName:"feat/12-x", isDraft:false, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
           additions:1, deletions:0, updatedAt:"2026-01-01T00:00:00Z", closingIssuesReferences:[{number:12}], files:[{path:"a.ts"}],
           body:"概要\n\n## レビューの経過\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、fable、段 A、abc1234）\n  - 判定: 要修正の解消後にマージ可\n- 2 回目（2026-01-02、fable、段 A、def5678）\n  - 判定: マージ可\n  - 件数: 要修正 0、推奨 1、任意 0\n<!-- progress-manager:review:end -->\n\nCloses #12"},
          {number:35, title:"chore", headRefName:"chore/13-y", isDraft:false, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
           additions:1, deletions:0, updatedAt:"2026-01-01T00:00:00Z", closingIssuesReferences:[], files:[{path:"b.ts"}], body:"概要だけ"}]' > "$FIX/prs.json"
  out="$(cd "$T" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$out" "-- レビューの経過" "見出しが出る"
  assert_contains "$out" "#34: 2 回目（2026-01-02、fable、段 A、def5678） 判定: マージ可 / 件数: 要修正 0、推奨 1、任意 0" "最新の回の判定と件数が 1 行で出る"
  assert_contains "$out" "#35: 記録なし" "記録の無い PR はそう出る"
}

status_pr() { # $1 番号, $2 closing の JSON, $3 本文, $4 base, $5 head
  jq -n --argjson n "$1" --argjson closing "$2" --arg body "$3" --arg base "${4:-main}" --arg head "${5:-feat/x}" \
    '{number:$n, title:"feat", headRefName:$head, baseRefName:$base, isDraft:false, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
      additions:1, deletions:0, updatedAt:"2026-01-01T00:00:00Z", closingIssuesReferences:$closing, files:[{path:"src/pr-\($n).ts"}], body:$body}'
}

test_status_links_pr_to_issue_by_closes_line_when_github_does_not_link_it() {
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  status_pr 34 '[]' $'概要\r\n\r\nCloses #12\r\n' feat/brand | jq -s . > "$FIX/prs.json"
  out="$(cd "$T" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$(echo "$out" | grep '^#12')" "PR #34" "PR が開いている Issue は、着手可能ではなく PR ありと出る"
}

test_status_conflict_check_compares_each_pr_with_its_own_base() {
  g() { git -C "$T/work" -c user.name=t -c user.email=t@example.com "$@"; }
  git init -q --bare -b main "$T/origin.git"
  git init -q -b main "$T/work"; g remote add origin "$T/origin.git"
  echo v0 > "$T/work/a.txt"; g add a.txt; g commit -q -m init
  g branch feat/brand
  echo main-v2 > "$T/work/a.txt"; g commit -q -am "main changes a"
  g switch -q -c feat/y; echo y > "$T/work/c.txt"; g add c.txt; g commit -q -m y
  g switch -q feat/brand; echo brand > "$T/work/a.txt"; g commit -q -am "brand changes a"
  g switch -q -c feat/x; echo x > "$T/work/b.txt"; g add b.txt; g commit -q -m x
  g push -q origin main feat/brand feat/x feat/y
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  { status_pr 34 '[]' "概要" feat/brand feat/x; status_pr 35 '[]' "概要" main feat/y; } | jq -s . > "$FIX/prs.json"
  out="$(cd "$T/work" && "$HERE/status.sh" -R acme/shop -i 12 -c)"
  assert_contains "$out" "#34 × feat/brand: 競合なし" "feat/brand 向けの PR は feat/brand と比べる（main とは a.txt が競合する構成）"
  assert_contains "$out" "#35 × main: 競合なし" "main 向けの PR は main と比べる"
  case "$out" in *"#34 × #35"*) echo "    NG: base の違う PR どうしを比べている"; return 1 ;; esac
}

test_status_reads_review_log_from_body_with_crlf() {
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  status_pr 34 '[{"number":12}]' $'概要\r\n\r\n## レビューの経過\r\n<!-- progress-manager:review:start -->\r\n- 1 回目（2026-01-01、fable、段 A、abc1234）\r\n  - 判定: マージ可\r\n<!-- progress-manager:review:end -->\r\n' | jq -s . > "$FIX/prs.json"
  out="$(cd "$T" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$out" "#34: 1 回目（2026-01-01、fable、段 A、abc1234） 判定: マージ可" "CRLF の本文からも記録を読める"
}

test_status_flags_pr_waiting_for_human_decision() {
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  { status_pr 34 '[{"number":12}]' $'概要\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、fable、段 A、abc1234）\n  - 判定: 人の判断待ち\n  - 件数: 判断が要る 2、要修正 1、推奨 0、任意 0\n<!-- progress-manager:review:end -->'
    status_pr 35 '[]' $'概要\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、opus、段 B、def5678）\n  - 判定: マージ可\n  - 件数: 判断が要る 0、要修正 0、推奨 0、任意 0\n<!-- progress-manager:review:end -->'; } | jq -s . > "$FIX/prs.json"
  out="$(cd "$T" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$out" "!! #34: 人の判断を待っている指摘が 2 件ある" "判断待ちの PR に印が付く"
  case "$out" in *"!! #35"*) echo "    NG: 判断待ちが 0 件の PR に印が付いている"; return 1 ;; esac
}

test_status_and_log_work_with_old_and_new_rank_names_mixed_in_one_body() {
  body=$'概要\n\n## レビューの経過\n<!-- progress-manager:review:start -->\n- 1 回目（2026-01-01、fable、段 A、abc1234）\n  - 判定: 要修正の解消後にマージ可\n- 2 回目（2026-01-02、fable、ランク A、def5678）\n  - 判定: マージ可\n  - 件数: 判断が要る 0、要修正 0、推奨 0、任意 0\n<!-- progress-manager:review:end -->\n\nCloses #12'
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  status_pr 34 '[{"number":12}]' "$body" | jq -s . > "$FIX/prs.json"
  out="$(cd "$T" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$out" "#34: 2 回目（2026-01-02、fable、ランク A、def5678） 判定: マージ可" "最新の回を読む"
  printf '%s\n' "$body" > "$FIX/body"
  printf -- '- 1 回目（2026-01-03、fable、ランク A、abc1234）\n  - 判定: マージ可\n' > "$T/e.md"
  "$HERE/pr-review-log.sh" 34 "$T/e.md"
  assert_eq 1 "$(grep -c '^- 1 回目' "$FIX/body")" "旧称の記録があっても、同じ回と先頭の記録は足さない"
}
test_status_base_defaults_to_the_default_branch_of_the_repo() {
  g() { git -C "$T/work" -c user.name=t -c user.email=t@example.com "$@"; }
  git init -q --bare -b trunk "$T/origin.git"
  git init -q -b trunk "$T/work"; g remote add origin "$T/origin.git"
  echo v0 > "$T/work/a.txt"; g add a.txt; g commit -q -m "trunk の先頭"
  g switch -q -c release; echo v1 > "$T/work/a.txt"; g commit -q -am "release の先頭"
  g push -q origin trunk release
  echo trunk > "$FIX/default-branch"
  echo '{"number":12,"title":"x","state":"OPEN","stateReason":null,"body":"","assignees":[],"labels":[]}' > "$FIX/issue.json"
  echo '[]' > "$FIX/prs.json"
  out="$(cd "$T/work" && "$HERE/status.sh" -R acme/shop -i 12)"
  assert_contains "$out" "trunk の先頭" "-b が無ければ、リポの既定ブランチの先頭を出す"
  out="$(cd "$T/work" && "$HERE/status.sh" -R acme/shop -i 12 -b release)"
  assert_contains "$out" "release の先頭" "-b があれば、そのブランチの先頭を出す"
}

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do run_test "$t"; done
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
