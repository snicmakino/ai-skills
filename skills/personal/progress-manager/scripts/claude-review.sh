#!/usr/bin/env bash
# Codex などの実装セッションが、自分の PR を Claude にレビューさせる。人の橋渡しを無くすためのもの。
# PR のブランチを checkout した作業ツリーで呼ぶ。修正依頼を stdout に出し、公開の要約を PR 本文に記録する。
# レビューの起動、終わるまでの待ち、呼び直しの合流、セッションの再開は、bosun に任せる（kgplanning/bosun の docs/decisions/0009）。
# このスクリプトが持つのは、プロンプトの組み立て、レビューランクと回数の決まり、結果の記録である。
# 依存: bosun、claude（認証済み）、gh（認証済み）、jq、git、awk、flock、sha256sum。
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
  bosun: PATH から探す。別の場所のものを使うときは、PM_BOSUN_BIN で指す。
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

# 記録は、呼び出しの結果が分かってから書く。時刻は、呼び出しを始めた時刻にする。
# 4 つ目の欄は、依頼の鍵である。レビューを頼む前に終わった呼び出しでは、空になる。
# 回の記録の request-key と同じ鍵の行が、その回に記録したレビューの呼び出しである。
CALLED_AT="$(date +%Y-%m-%dT%H:%M:%S)"
KEY=""
log_call() { printf '%s\t%s 回目\t%s\t%s\n' "$CALLED_AT" "$1" "$2" "$KEY" >> "$STATE/calls.log"; }

# 回の記録を、PR 本文に書く。同じ回と先頭の記録は、1 度しか足されない。
# pr-review-log.sh は、本文の全体を読んでから書き換える。読んでから書くまでの間に別の呼び出しが書くと、あとから書いた側が、先の記録を消す。
# ロックを握って、1 つずつ行う。
# $2 は、次の回のディレクトリである。渡すと、記録が本文に無いときに、次の回の記録の前に入れる。
# 渡さなければ、ブロックの最後に足す。ブロックの最後の記録が、最新のレビューとして読まれる。
log_round_to_pr_body() { # $1 回のディレクトリ, $2 次の回のディレクトリ（省ける）
  local before=()
  [ -z "${2:-}" ] || before=(-b "$2/entry.md")
  (
    flock 8
    "$HERE/pr-review-log.sh" -R "$REPO" "${before[@]}" "$PR" "$1/entry.md"
  ) 8> "$STATE/pr-body.lock"
}

LOCAL_HEAD="$(git rev-parse HEAD)"
if [ "$LOCAL_HEAD" != "$HEAD_SHA" ]; then
  echo "作業ツリーの HEAD（${LOCAL_HEAD:0:7}）が PR #$PR の先頭（${HEAD_SHA:0:7}）と違います。PR のブランチで、push を済ませてから呼んでください。" >&2
  exit 1
fi

# 終わった回の記録は、$STATE/round-<n>/ にある。記録は回が終わったときに書き、done を最後に置く。
# done の無いディレクトリは、記録の途中で止まったものか、bosun に載せ替える前のスクリプトの残りなので、数えない。
LAST="$(find "$STATE" -mindepth 2 -maxdepth 2 -path '*/round-*/done' | sed 's#.*/round-\([0-9]*\)/done#\1#' | sort -n | tail -1)"
# 回の記録は、回の場所に置いてから、PR 本文に書く。その間に止められた呼び出しがあれば、ここで書く。
# PR 本文に書くのは、回の場所に置いた記録だけである。
# 最新の回だけでなく、置いてある回をすべて確かめる。本文は手でも書き換えられるので、途中の回が消えていることがある。
# 最新の回から、さかのぼって確かめる。消えていた回は、1 つあとの回の記録の前に入れる。
# 1 つあとの回は、先に確かめてあるので、本文にある。最新の回が消えていれば、ブロックの最後に足す。
# すでにある記録と、ほかのレビュアーの記録は、動かさない。
NEXT_ROUND_DIR=""
for n in $(seq "${LAST:-0}" -1 1); do
  if [ -e "$STATE/round-$n/done" ] && [ -s "$STATE/round-$n/entry.md" ]; then
    log_round_to_pr_body "$STATE/round-$n" "$NEXT_ROUND_DIR"
    NEXT_ROUND_DIR="$STATE/round-$n"
  fi
done
if [ -n "$LAST" ] && [ "$(cat "$STATE/round-$LAST/head")" = "$HEAD_SHA" ]; then
  echo "（この先頭 ${HEAD_SHA:0:7} は $LAST 回目でレビュー済みです。前の修正依頼をもう一度出します。）" >&2
  log_call "$LAST" "済みの再表示"
  print_fix_request "$STATE/round-$LAST"
  exit 0
fi
# 同じ先頭で終わっていないレビューは、同じ回のまま bosun が引き受ける。走っていれば合流し、失敗していればやり直す。
ROUND=$(( ${LAST:-0} + 1 ))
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

BOSUN="${PM_BOSUN_BIN:-bosun}"
if ! command -v "$BOSUN" > /dev/null; then
  echo "bosun が見つかりません。kgplanning/bosun で cargo install --path . を実行するか、PM_BOSUN_BIN で場所を指してください。" >&2
  exit 2
fi

# この呼び出しの作業用。回の記録は、レビューが終わってから $STATE/round-<n>/ に書く。
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# 呼び出し側のコマンドがタイムアウトすると、このスクリプトは止められる。レビューは bosun の側で走り続ける。
# 呼び直しは、走っているレビューに合流する。止められたことは、ここで残す。
trap 'log_call "$ROUND" "中断"; exit 143' TERM INT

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

# 2 回目からは、bosun が同じジョブのセッションを再開する。プロンプトは、前回からの差分だけを頼む。
if [ "$ROUND" -gt 1 ]; then
  PREV_HEAD="$(cat "$STATE/round-$LAST/head")"
  cat > "$WORK/prompt.md" <<EOF
修正が入りました（PR の先頭は $HEAD_SHA）。前回の指摘が解消したかと、新しい差分（git diff $PREV_HEAD..HEAD）だけを見てください。
採らなかった指摘と理由は、PR の本文（gh pr view $PR）に書いてあります。理由が妥当なら、同じ指摘を繰り返さないでください。
コードを直さない、質問で止まらない、は前回と同じです。件数は、この時点で残っているものを数えてください。

$OUTPUT_FORMAT
EOF
else
cat > "$WORK/prompt.md" <<EOF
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

# --restricted は settings ファイルを読まない。読むと auto モードの分類器が、許可リストに無いコマンドを通す（実運用で pnpm exec が走った）。
# Bash は restricted で消えるので --tools で戻し、許可は --allowedTools だけにする。読めるのは作業ツリーと、auto-memory のディレクトリだけ。
# pnpm は検査のコマンドだけを許す。丸ごと許すと、exec と dlx で任意のコマンドが通る。
# -p と、出力の形と、セッションの再開の指定は、bosun が足す。
MEMORY_DIR="${PM_CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}/$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)" | sed 's#/#-#g')/memory"
ADD_DIR_ARGS=(); [ -d "$MEMORY_DIR" ] && ADD_DIR_ARGS=(--add-dir "$MEMORY_DIR")
CLAUDE_ARGS=(--model "$MODEL" --permission-prompts none
  --restricted --tools "Bash,Read,Grep,Glob" "${ADD_DIR_ARGS[@]}"
  --allowedTools "Read Grep Glob Bash(git diff *) Bash(git log *) Bash(git show *) Bash(git status *) Bash(gh issue view *) Bash(gh pr view *) Bash(gh pr diff *) Bash(pnpm test) Bash(pnpm test *) Bash(pnpm typecheck) Bash(pnpm typecheck *) Bash(pnpm knip) Bash(pnpm knip *) Bash(pnpm turbo run *)"
  --disallowedTools "Edit Write NotebookEdit")

# ジョブの鍵は PR ごとに決める。ランクやモデルを変えても同じジョブで、同じセッションを続ける。
# bosun は、すでにあるジョブと内容の違う依頼を断る。ランクは回ごとに変わりうるので、bosun には渡さず、回の記録に残す。
# 作業ツリーを書き換えないので、worktree を作らずに、この作業ツリーで動かす。
bosun_args() { # $1 依頼の鍵, $2 プロンプトのファイル
  local arg
  printf '%s\0' run "$REPO#$PR" --kind review --agent claude --in-place \
    --job-key "claude-review:$REPO#$PR" --key "$1" --prompt-file "$2"
  for arg in "${CLAUDE_ARGS[@]}"; do printf '%s\0' "--agent-arg=$arg"; done
}

# 依頼の鍵は、PR の先頭と、このレビューに渡すもの（ランク、claude への指定、プロンプト）から決める。
# 同じ指定の呼び直しは、bosun が走っているレビューに合流させる。どれかを変えた呼び直しは、別の依頼になり、合流しない。
# 合流した呼び出しが残す記録（モデル、コマンド、プロンプト）が、実際に走ったレビューのものと食い違わないようにするためである。
# ランクとモデルは、bosun の記録を読むときに見分けられるように、そのまま入れる。
REQUEST_DIGEST="$({ printf '%s\0' "$TIER" "${CLAUDE_ARGS[@]}"; cat "$WORK/prompt.md"; } | sha256sum | cut -c1-16)"
REQUEST_KEY="$HEAD_SHA:rank-$TIER:$MODEL:$REQUEST_DIGEST"

# トークンは環境変数で渡す。bosun は、呼んだ側の環境変数を claude まで受け継ぐ。ファイルには書かない。
[ -s "$TOKEN_FILE" ] && export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$TOKEN_FILE")"

# レビューされなかったことを伝えて終わる。$1 は、分かっている理由の文。
fail_without_review() {
  {
    echo "$1 レビューは行われていません。"
    [ -s "$WORK/error-detail" ] && cat "$WORK/error-detail"
    echo "もう一度呼ぶと、この回をやり直します。続けて失敗するなら、レビューなしで止まり、PR 本文にそのことを書いてください。"
  } >&2
  log_call "$ROUND" "失敗"
  exit 1
}

# bosun は、claude の終了コードだけで成功と失敗を分ける。終了コードが 0 でも、claude が結果の行でエラーを報告していることがある。
# その結果を bosun は済みのものとして返し続けるので、やり直すときは、依頼の鍵を替える。
# 鍵は、エラーだった attempt の番号から決める。呼び直すたびに同じ順でたどるので、どこまで進んだかを覚えておかなくてよい。
# たどる先の attempt は、たどる前の attempt より後に始まっている。番号は増えていくので、たどり終わる。
# 1 回の呼び出しが始めるレビューは、多くても 1 つである。エラーなら、そこで伝えて終わる。
KEY="$REQUEST_KEY"
while :; do
  ARGS=(); while IFS= read -r -d '' arg; do ARGS+=("$arg"); done < <(bosun_args "$KEY" "$WORK/prompt.md")
  rc=0; "$BOSUN" "${ARGS[@]}" > "$WORK/bosun.out" 2> "$WORK/bosun.err" || rc=$?
  REQUEST="$(sed -n 's/^request: //p' "$WORK/bosun.out" | head -1)"
  ATTEMPT="$(sed -n 's/^attempt: //p' "$WORK/bosun.out" | head -1)"
  LOG="$(sed -n 's/^log: //p' "$WORK/bosun.out" | head -1)"
  if [ -z "$LOG" ]; then
    # bosun が attempt を始めなかった。別の先頭や、別の指定のレビューが走っている、などである。
    cat "$WORK/bosun.out" "$WORK/bosun.err" > "$WORK/error-detail"
    fail_without_review "bosun がレビューを始めませんでした。"
  fi
  # 結果の行は、claude の出力のログにある。JSON として読めない行は飛ばす。
  jq -cR 'fromjson? | select(type == "object" and .type == "result")' "$LOG" | tail -1 > "$WORK/out.json"
  if [ "$rc" -eq 0 ] && [ "$(jq -r 'if .is_error == false and (.result | type) == "string" then "ok" else "ng" end' "$WORK/out.json" 2>/dev/null)" = "ok" ]; then
    break
  fi
  if [ "$rc" -eq 0 ] && [ "$REQUEST" = "already-finished" ] && [ -n "$ATTEMPT" ]; then
    # 前の呼び出しで伝えたエラーである。依頼の鍵を替えて、やり直す。
    KEY="$REQUEST_KEY.retry-after-$ATTEMPT"
    continue
  fi
  {
    jq -r '.result // empty' "$WORK/out.json" 2>/dev/null || true
    [ -s "$(dirname "$LOG")/stderr.log" ] && tail -5 "$(dirname "$LOG")/stderr.log"
  } > "$WORK/error-detail"
  fail_without_review "claude がエラーで終わりました。"
done

# 回の記録を書く。下書きの場所でそろえてから、回の場所に置く。書きかけの記録を、回の場所に置かない。
# 途中で止まると、回の場所には何も置かれない。次の呼び出しが、bosun から結果を受け取って書き直す。
RDIR="$STATE/round-$ROUND"
DRAFT="$(mktemp -d "$STATE/.round-$ROUND.XXXXXX")"
trap 'rm -rf "$WORK" "$DRAFT"' EXIT
echo "$HEAD_SHA" > "$DRAFT/head"
# どの依頼のレビューかを残す。回を先に記録した依頼と、同じかどうかを見分けるのに使う。
echo "$KEY" > "$DRAFT/request-key"
# プロンプトは、bosun が attempt に渡したものを写す。
cp "$(dirname "$LOG")/prompt.md" "$DRAFT/prompt.md"
cp "$WORK/out.json" "$DRAFT/out.json"
{
  echo '#!/usr/bin/env bash'
  echo '# このレビューを起動したコマンドの記録。claude-review.sh は、同じ引数で bosun を呼んだ。'
  echo '# 対照のレビューでは、モデルとジョブの鍵を替えて流す（MODELS.md）。'
  # トークンは実行のときにファイルから読む。run.sh には値を書かない。
  printf '[ -s %q ] && export CLAUDE_CODE_OAUTH_TOKEN="$(cat %q)"\n' "$TOKEN_FILE" "$TOKEN_FILE"
  printf '%q' "$BOSUN"
  while IFS= read -r -d '' arg; do printf ' %q' "$arg"; done < <(bosun_args "$KEY" "$RDIR/prompt.md")
  printf '\n'
} > "$DRAFT/run.sh"

jq -r .result "$DRAFT/out.json" > "$DRAFT/result.md"
section() { # $1 区切りの名前。次の区切りの手前までを出す。
  awk -v name="<<<$1>>>" '$0 == name { on = 1; next } /^<<<[A-Z_]+>>>$/ { on = 0 } on' "$DRAFT/result.md"
}
section FIX_REQUEST > "$DRAFT/fix-request.md"
# PR 本文はリポを読める人すべてに見える。決めた 3 種の行だけを通す。
section PUBLIC_SUMMARY | { grep -E '^(判定|件数|申し送り)[:：]' || true; } > "$DRAFT/public.md"
section INTERNAL_NOTES > "$DRAFT/internal.md"
if [ ! -s "$DRAFT/fix-request.md" ] || [ ! -s "$DRAFT/public.md" ]; then
  echo "レビューの出力に区切り行がありません。全文を修正依頼として返します。" >&2
  cp "$DRAFT/result.md" "$DRAFT/fix-request.md"
  echo "要約を読み取れませんでした。修正依頼の全文は実装セッションに渡してあります。" > "$DRAFT/public.md"
fi

{
  echo "- $ROUND 回目（$(date +%Y-%m-%d)、$MODEL、ランク $TIER、${HEAD_SHA:0:7}）"
  sed -e '/^[[:space:]]*$/d' -e 's/^/  - /' "$DRAFT/public.md"
} > "$DRAFT/entry.md"
touch "$DRAFT/done"

# そろった記録を、回の場所に置く。確かめてから置くまでを、ロックを握って行う。
# 握らないと、確かめたあとで別の呼び出しが置いた記録を、消してしまう順序がある。
# 回の場所に置いた記録は、あとから消さない。回の記録は、先に置いた依頼のものである。
exec 9> "$STATE/record.lock"
flock 9
if [ -e "$RDIR/done" ]; then
  if [ "$(cat "$RDIR/head")" != "$HEAD_SHA" ]; then
    # 待っている間に、別の先頭のレビューが、この番号の回を記録した。その記録は、この先頭のものではない。
    # このレビューは、回の番号と、前回からの差分の頼み方が、いまの記録と合わない。記録せずに終わる。
    flock -u 9
    : > "$WORK/error-detail"
    fail_without_review "$ROUND 回目は、別の先頭のレビューが、先に記録しています。"
  fi
  if [ "$(cat "$RDIR/request-key" 2> /dev/null)" != "$KEY" ]; then
    echo "（この回は、指定の違う別の依頼が、先にレビューを記録しています。記録されている修正依頼を出します。）" >&2
  fi
else
  # done の無いディレクトリは、bosun に載せ替える前のスクリプトの残りである。
  rm -rf "$RDIR"
  mv "$DRAFT" "$RDIR"
fi
flock -u 9

# PR 本文には、回の場所に置いた記録を書く。回の記録、PR 本文、返す修正依頼が、同じレビューを指す。
# ここで止められても、次の呼び出しが書く。
log_round_to_pr_body "$RDIR"

# この呼び出しがレビューを始めたのか、前の呼び出しが始めたレビューの結果を受け取ったのかを残す。
case "$REQUEST" in
  started) log_call "$ROUND" "開始" ;;
  joined | already-finished) log_call "$ROUND" "合流" ;;
  *) log_call "$ROUND" "不明（$REQUEST）" ;;
esac

print_fix_request "$RDIR"
