#!/usr/bin/env bash
# Codex などの実装セッションが、自分の PR を Claude にレビューさせる。人の橋渡しを無くすためのもの。
# PR のブランチを checkout した作業ツリーで呼ぶ。修正依頼を stdout に出し、公開の要約を PR 本文に記録する。
# 依存: claude（認証済み）、gh（認証済み）、jq、git、awk。
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: claude-review.sh [-R owner/repo] [-t A|B|C] [-m MODEL] <PR>

  PR のブランチを checkout し、push を済ませた作業ツリーで呼ぶ。
  -t  レビューランク。省略時は、Issue の「実装依頼」のコメント（追記を含む）に最後に現れた「レビューランク: X」から読む。無ければ A
      A = 上位のモデルで、修正のたびに見直す / B = 安いモデルで 1 回だけ、要修正に絞る / C = レビューを呼ばずに終わる
  -m  レビューに使うモデル（既定はランク A = claude-opus-5-5、ランク B = sonnet。2026-09-24 に fable から替えた）

  認証: ~/.config/progress-manager/claude-oauth-token（権限 600）があれば、中身を CLAUDE_CODE_OAUTH_TOKEN として claude に渡す。
        中身は claude setup-token で作る長期トークン。無ければ、claude の通常の認証に任せる。
EOF
  exit 2
}

REPO="" MODEL="" TIER="" MAX_ROUNDS=3
while getopts "R:t:m:h" opt; do
  case "$opt" in R) REPO="$OPTARG" ;; t) TIER="$OPTARG" ;; m) MODEL="$OPTARG" ;; *) usage ;; esac
done
shift $((OPTIND-1))
[ $# -eq 1 ] || usage
PR="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ -z "$REPO" ] && REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

TOKEN_FILE="${PM_CLAUDE_TOKEN_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/progress-manager/claude-oauth-token}"
STATE="${PM_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/progress-manager}/reviews/${REPO//\//--}/pr-$PR"
mkdir -p "$STATE"

gh pr view "$PR" -R "$REPO" --json number,title,headRefName,headRefOid,baseRefName,closingIssuesReferences,body > "$STATE/pr.json"
HEAD_SHA="$(jq -r .headRefOid "$STATE/pr.json")"
BASE="$(jq -r .baseRefName "$STATE/pr.json")"
# base が default 以外の PR では、GitHub は Closes を紐づけない。空なら PR 本文の Closes の行から拾う。
ISSUE="$(jq -r '.closingIssuesReferences[0].number
  // ([(.body // "") | gsub("\r"; "") | split("\n")[] | capture("^(Closes|Fixes|Resolves) #(?<n>[0-9]+)"; "i").n][0])
  // empty' "$STATE/pr.json")"

if [ -z "$TIER" ] && [ -n "$ISSUE" ]; then
  TIER="$(gh issue view "$ISSUE" -R "$REPO" --json comments |
    jq -r '.comments[].body | select(test("^## 実装依頼")) | gsub("\r"; "")' |
    sed -n 's/^[-*[:space:]]*レビューランク[:：][[:space:]]*\([A-Za-z]\).*/\1/p' | tail -1 | tr a-z A-Z)"
fi
TIER="${TIER:-A}"
case "$TIER" in
  A) : "${MODEL:=claude-opus-5-5}" ;;
  B) : "${MODEL:=sonnet}" ;;
  C) echo "ランク C はレビューを呼びません。機械検査（hook）が通っていれば、止まってください。"; exit 0 ;;
  *) echo "レビューランクが A、B、C のどれでもない: $TIER" >&2; exit 2 ;;
esac

# 「判断が要る」の指摘は、実装者が自分で片方を選んで進むと、人が判断する機会が消える。先頭で止める。
print_fix_request() { # $1 回のディレクトリ
  local n; n="$(sed -n 's/^件数[:：].*判断が要る[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$1/public.md" | head -1)"
  if [ "${n:-0}" -gt 0 ]; then
    echo "【止まってください】「判断が要る」の指摘が $n 件あります。この指摘は人が決めます。自分で片方を選んで進めないでください。"
    echo "この指摘に関わらない要修正だけを直して push し、再レビューは呼ばずに止まってください。PR 本文の「判断した点」に、判断を待っている点と、選択肢ごとの影響を書いてください。"
    echo
  fi
  cat "$1/fix-request.md"
}

log_call() { printf '%s\t%s 回目\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$1" "$2" >> "$STATE/calls.log"; }

LOCAL_HEAD="$(git rev-parse HEAD)"
if [ "$LOCAL_HEAD" != "$HEAD_SHA" ]; then
  echo "作業ツリーの HEAD（${LOCAL_HEAD:0:7}）が PR #$PR の先頭（${HEAD_SHA:0:7}）と違います。PR のブランチで、push を済ませてから呼んでください。" >&2
  exit 1
fi

LAST="$(find "$STATE" -maxdepth 1 -name 'round-*' -type d | sed 's/.*round-//' | sort -n | tail -1)"
if [ -n "$LAST" ] && [ "$(cat "$STATE/round-$LAST/head")" = "$HEAD_SHA" ]; then
  if [ -e "$STATE/round-$LAST/done" ]; then
    echo "（この先頭 ${HEAD_SHA:0:7} は $LAST 回目でレビュー済みです。前の修正依頼をもう一度出します。）" >&2
    log_call "$LAST" "済みの再表示"
    print_fix_request "$STATE/round-$LAST"
    exit 0
  fi
  # 同じ先頭で終わっていない回は、新しい回にせず、走っているレビューに合流する（死んでいればやり直す）。
  ROUND="$LAST"
  LAST="$(( LAST - 1 ))"; [ "$LAST" -eq 0 ] && LAST=""
else
  ROUND=$(( ${LAST:-0} + 1 ))
fi
if [ "$TIER" = "B" ] && [ "$ROUND" -gt 1 ]; then
  log_call "$ROUND" "再レビューなし"
  echo "ランク B の再レビューはありません。要修正を直したことと、採らなかった指摘の理由を PR 本文に書いて、止まってください。"
  exit 0
fi
if [ "$ROUND" -gt "$MAX_ROUNDS" ]; then
  log_call "$ROUND" "上限"
  echo "レビューの上限（$MAX_ROUNDS 回）に達しました。残っている指摘と、採らなかった理由を PR 本文に書いて、止まってください。続きは人が判断します。"
  exit 0
fi
RDIR="$STATE/round-$ROUND"
mkdir -p "$RDIR"
echo "$HEAD_SHA" > "$RDIR/head"

# 結果が出ていれば、走っていないと見なす（pid は、終わったあとで別のプロセスに使い回されうる）。
running() { [ ! -s "$RDIR/out.json" ] && [ -s "$RDIR/pid" ] && kill -0 "$(cat "$RDIR/pid")" 2>/dev/null; }

if running || [ -s "$RDIR/out.json" ]; then log_call "$ROUND" "合流"; else log_call "$ROUND" "開始"; fi

if ! running && [ ! -s "$RDIR/out.json" ]; then

OUTPUT_FORMAT="$(cat <<'EOF'
出力は、次の 3 つの区切り行をこの順に、行頭から単独の行として必ず含めてください。

<<<FIX_REQUEST>>>
実装セッションへそのまま渡す修正依頼。重大度順（判断が要る、要修正、推奨、任意）で、ファイルと行、理由、期待する状態を書く。メモリや skill を前提にせず、根拠は本文に書き下す。指摘が無ければ「指摘なし」と書く。
「判断が要る」は、直し方ではなく、人の決定を求める指摘である。使うのは次の 3 つに限る。(1) 範囲の判断（この PR で直すか、別の Issue へ送るか）。(2) 実装依頼と設計ドキュメントの食い違い。(3) 完了の定義や設計の読みが割れていて、Issue と設計からはどちらとも決められない点。選択肢と、それぞれの影響を書く。Issue と設計から答えが出るものは、要修正にする。
<<<PUBLIC_SUMMARY>>>
PR 本文に載る要約。リポを読める人すべてに見えるので、内輪の事情は書かない。次の 3 行だけを書く。
判定: <マージ可 | 要修正の解消後にマージ可 | 人の判断待ち | マージ不可>
件数: 判断が要る <n>、要修正 <n>、推奨 <n>、任意 <n>
申し送り: <後続の Issue へ申し送る点。無ければ「なし」>
<<<INTERNAL_NOTES>>>
進捗管理セッション向けの記録。実装者の実測（手戻りの量、規約逸脱の種類、仕様の読み違い、範囲の逸脱、スペックの直し漏れ）を 5 行以内で書く。
EOF
)"

TIER_NOTE=""
if [ "$TIER" = "B" ]; then
  TIER_NOTE="- このレビューは 1 回だけで、再レビューはありません。直さないと壊れるもの、仕様や規約に反するものを要修正として確実に拾うことに集中してください。実装者が直すのは要修正だけです。推奨と任意は、後で読む人に役立つものに絞ってください。"
fi

RESUME_ARGS=()
if [ "$ROUND" -gt 1 ]; then
  PREV_HEAD="$(cat "$STATE/round-$LAST/head")"
  RESUME_ARGS=(--resume "$(cat "$STATE/session_id")")
  cat > "$RDIR/prompt.md" <<EOF
修正が入りました（PR の先頭は $HEAD_SHA）。前回の指摘が解消したかと、新しい差分（git diff $PREV_HEAD..HEAD）だけを見てください。
採らなかった指摘と理由は、PR の本文（gh pr view $PR）に書いてあります。理由が妥当なら、同じ指摘を繰り返さないでください。
コードを直さない、質問で止まらない、は前回と同じです。件数は、この時点で残っているものを数えてください。

$OUTPUT_FORMAT
EOF
else
cat > "$RDIR/prompt.md" <<EOF
PR #$PR をレビューしてください（${ISSUE:+Issue #$ISSUE、}base は $BASE）。実装者とは別の目で見るクロスレビューです。
このプロンプトは、実装セッションがスクリプトから送っています。人は見ていないので、質問で止まらずに最後まで進めてください。

- コードを直しません。指摘を出すだけです。ファイルの編集、コミット、push、マージ、Issue と PR への書き込みはしないでください。
- いまの作業ツリーは、PR の先頭（$HEAD_SHA）を checkout してあります。差分は git diff origin/$BASE...HEAD で見てください。
- 先に読むもの: ${ISSUE:+gh issue view $ISSUE --comments で Issue の本文と、最新の「実装依頼」のコメント（「レビューの重点」があれば従う）。}PR の本文（gh pr view $PR）。プロジェクトの CLAUDE.md が指すスペックと設計ドキュメントの該当節。関連するメモリ。
- push の時点の hook で型検査とテストは通っています。全体を再実行する必要はありません。疑わしい点を確かめるのに要る検査だけを実行してください。
- 仕様との整合（Spec）と規約（Standards）の 2 軸で見てください。
  - Spec: 完了の定義を 1 項目ずつ、対応するテストがあるかで確かめる。後続の Issue が使う契約として足りているか。
  - 範囲: 実装依頼の範囲外が変わっていないか。変わっていれば、理由が PR 本文にあるか。
  - Standards: 実装者から見えない規範（コメント規律、エラーの扱い、依存境界、ログ、PR 本文の文章規範）。
  - スペックの変更が実装と合っているか。同じ語が出る他の節、図、ファイル構成や対応表の節に直し漏れが無いか。
  - メモリにしか無い決定と食い違っていないか。
- 実装依頼のコメントは、誤っていることがあります。実装依頼と設計ドキュメントが食い違うときは、設計を正とし、食い違いそのものを「判断が要る」の指摘として出してください。実装が依頼どおりでも、設計と違えば指摘の対象です。
- 指摘は出し切ってください。1 回で見つけられるものを次の回へ残さないでください。同じ根から出ている指摘は、根を 1 つ示してください。
- Bash は 1 コマンドずつ実行する。パイプ、;、プロセス置換を使わない。ファイルは Read と Grep で読む。許可の無いコマンドは拒否されて、そのぶん見落とす。
$TIER_NOTE

$OUTPUT_FORMAT
EOF
fi

# 呼び出し側のコマンドがタイムアウトで殺されても、レビューは走り切らせる。呼び直しは下の待ちに合流する。
# --restricted は settings ファイルを読まない。読むと auto モードの分類器が、許可リストに無いコマンドを通す（#717 で pnpm exec が走った）。
# Bash は restricted で消えるので --tools で戻し、許可は --allowedTools だけにする。読めるのは作業ツリーと、auto-memory のディレクトリだけ。
# pnpm は検査のコマンドだけを許す。丸ごと許すと、exec と dlx で任意のコマンドが通る。
MEMORY_DIR="${PM_CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}/$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)" | sed 's#/#-#g')/memory"
ADD_DIR_ARGS=(); [ -d "$MEMORY_DIR" ] && ADD_DIR_ARGS=(--add-dir "$MEMORY_DIR")
CLAUDE_ARGS=(-p "${RESUME_ARGS[@]}" --model "$MODEL" --output-format json --permission-prompts none
  --restricted --tools "Bash,Read,Grep,Glob" "${ADD_DIR_ARGS[@]}"
  --allowedTools "Read Grep Glob Bash(git diff *) Bash(git log *) Bash(git show *) Bash(git status *) Bash(gh issue view *) Bash(gh pr view *) Bash(gh pr diff *) Bash(pnpm test) Bash(pnpm test *) Bash(pnpm typecheck) Bash(pnpm typecheck *) Bash(pnpm knip) Bash(pnpm knip *) Bash(pnpm turbo run *)"
  --disallowedTools "Edit Write NotebookEdit")
{
  echo '#!/usr/bin/env bash'
  printf 'echo $$ > %q\n' "$RDIR/pid"
  # トークンは実行のときにファイルから読む。run.sh には値を書かない。
  printf '[ -s %q ] && export CLAUDE_CODE_OAUTH_TOKEN="$(cat %q)"\n' "$TOKEN_FILE" "$TOKEN_FILE"
  printf 'claude'; printf ' %q' "${CLAUDE_ARGS[@]}"
  printf ' < %q > %q 2> %q\n' "$RDIR/prompt.md" "$RDIR/out.json.tmp" "$RDIR/err.log"
  printf 'mv %q %q\n' "$RDIR/out.json.tmp" "$RDIR/out.json"
} > "$RDIR/run.sh"
setsid bash "$RDIR/run.sh" < /dev/null > /dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$RDIR/pid" ] && break; sleep 0.1; done
fi

while running; do sleep 1; done
if [ "$(jq -r 'if .is_error == false and (.result | type) == "string" then "ok" else "ng" end' "$RDIR/out.json" 2>/dev/null)" != "ok" ]; then
  {
    echo "claude がエラーで終わりました。レビューは行われていません。"
    jq -r '.result // empty' "$RDIR/out.json" 2>/dev/null || true
    [ -s "$RDIR/err.log" ] && tail -5 "$RDIR/err.log"
    echo "もう一度呼ぶと、この回をやり直します。続けて失敗するなら、レビューなしで止まり、PR 本文にそのことを書いてください。"
  } >&2
  rm -f "$RDIR/pid" "$RDIR/out.json"
  exit 1
fi

jq -r .result "$RDIR/out.json" > "$RDIR/result.md"
jq -r .session_id "$RDIR/out.json" > "$STATE/session_id"
section() { # $1 区切りの名前。次の区切りの手前までを出す。
  awk -v name="<<<$1>>>" '$0 == name { on = 1; next } /^<<<[A-Z_]+>>>$/ { on = 0 } on' "$RDIR/result.md"
}
section FIX_REQUEST > "$RDIR/fix-request.md"
# PR 本文はリポを読める人すべてに見える。決めた 3 種の行だけを通す。
section PUBLIC_SUMMARY | { grep -E '^(判定|件数|申し送り)[:：]' || true; } > "$RDIR/public.md"
section INTERNAL_NOTES > "$RDIR/internal.md"
if [ ! -s "$RDIR/fix-request.md" ] || [ ! -s "$RDIR/public.md" ]; then
  echo "レビューの出力に区切り行がありません。全文を修正依頼として返します。" >&2
  cp "$RDIR/result.md" "$RDIR/fix-request.md"
  echo "要約を読み取れませんでした。修正依頼の全文は実装セッションに渡してあります。" > "$RDIR/public.md"
fi

{
  echo "- $ROUND 回目（$(date +%Y-%m-%d)、$MODEL、ランク $TIER、${HEAD_SHA:0:7}）"
  sed -e '/^[[:space:]]*$/d' -e 's/^/  - /' "$RDIR/public.md"
} > "$RDIR/entry.md"
"$HERE/pr-review-log.sh" -R "$REPO" "$PR" "$RDIR/entry.md"
touch "$RDIR/done"

print_fix_request "$RDIR"
