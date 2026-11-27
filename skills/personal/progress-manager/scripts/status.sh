#!/usr/bin/env bash
# 進捗管理セッション用の状態確認。GitHub の Epic 配下の Issue、open の PR、デプロイの run を 1 回で出す。
# 依存: gh（認証済み）、jq、git。読み取りだけを行う。
set -euo pipefail

usage() {
  cat <<'EOF'
usage: status.sh [-R owner/repo] (-e EPIC | -i "N N N-M ...") [-w WORKFLOW] [-b BASE] [-c] [-x "N N ..."]

  -R  リポ（省略時は cwd の git remote から gh が解決する）
  -e  Epic の Issue 番号。sub-issues を 2 段（Story → Task）たどる
  -i  Issue 番号の列挙。範囲（597-624）も可。-e と併用すると追加で見る
  -w  デプロイの workflow ファイル名（例 deploy-staging.yml）。省略時は run を出さない
  -b  base ブランチ（既定はリポの既定ブランチ）
  -c  open の PR と、その PR の base との競合、base が同じ PR どうしの競合を git merge-tree で確かめる（git fetch を行う）
  -x  一覧から除く Issue 番号（次リリース送りなど）
EOF
  exit 2
}

REPO="" EPIC="" ISSUES="" WORKFLOW="" BASE="" CONFLICTS=0 EXCLUDE=""
while getopts "R:e:i:w:b:cx:h" opt; do
  case "$opt" in
    R) REPO="$OPTARG" ;; e) EPIC="$OPTARG" ;; i) ISSUES="$OPTARG" ;;
    w) WORKFLOW="$OPTARG" ;; b) BASE="$OPTARG" ;; c) CONFLICTS=1 ;;
    x) EXCLUDE="$OPTARG" ;; *) usage ;;
  esac
done
[ -z "$EPIC" ] && [ -z "$ISSUES" ] && usage
[ -z "$REPO" ] && REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
[ -z "$BASE" ] && BASE="$(gh repo view "$REPO" --json defaultBranchRef -q .defaultBranchRef.name)"
OWNER="${REPO%/*}" NAME="${REPO#*/}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

ISSUE_FIELDS='number title state stateReason body assignees(first:5){nodes{login}} labels(first:20){nodes{name}}'

# --- Issue の収集 -----------------------------------------------------------
echo '[]' > "$TMP/issues.json"
if [ -n "$EPIC" ]; then
  gh api graphql -H "GraphQL-Features: sub_issues" \
    -f owner="$OWNER" -f name="$NAME" -F number="$EPIC" -f query="
    query(\$owner:String!,\$name:String!,\$number:Int!){repository(owner:\$owner,name:\$name){issue(number:\$number){
      number title
      subIssues(first:100){nodes{ $ISSUE_FIELDS
        subIssues(first:100){nodes{ $ISSUE_FIELDS }}}}}}}" > "$TMP/epic.json"
  # 子を持つ直下の Issue を Story、持たないものを Task として扱う。
  jq '[.data.repository.issue.subIssues.nodes[] as $s
        | ($s | del(.subIssues) + {parent: null, level: (if ($s.subIssues.nodes | length) > 0 then "Story" else "Task" end),
                                   children: [$s.subIssues.nodes[] | {state, stateReason}]}),
          ($s.subIssues.nodes[] | . + {parent: $s.number, level: "Task"})]' "$TMP/epic.json" > "$TMP/issues.json"
fi
if [ -n "$ISSUES" ]; then
  nums=()
  for tok in $ISSUES; do
    if [[ "$tok" == *-* ]]; then nums+=($(seq "${tok%-*}" "${tok#*-}")); else nums+=("$tok"); fi
  done
  known="$(jq -r '.[].number' "$TMP/issues.json" | tr '\n' ' ')"
  for n in "${nums[@]}"; do
    case " $known " in *" $n "*) continue ;; esac
    gh issue view "$n" -R "$REPO" --json number,title,state,stateReason,body,assignees,labels 2>/dev/null |
      jq '{number,title,state,stateReason,body,parent:null,level:"Task",
           assignees:{nodes:[.assignees[]|{login}]},labels:{nodes:[.labels[]|{name}]}}' > "$TMP/one.json" || continue
    [ -s "$TMP/one.json" ] || continue # PR の番号などは黙って飛ばす
    jq --slurpfile one "$TMP/one.json" '. + $one' "$TMP/issues.json" > "$TMP/issues.next" && mv "$TMP/issues.next" "$TMP/issues.json"
  done
fi
if [ -n "$EXCLUDE" ]; then
  jq --arg x " $EXCLUDE " '[.[] | (.number | tostring) as $n | select(($x | contains(" " + $n + " ")) | not)]' "$TMP/issues.json" > "$TMP/issues.next" && mv "$TMP/issues.next" "$TMP/issues.json"
fi

# --- open の PR ------------------------------------------------------------
gh pr list -R "$REPO" --state open --limit 50 \
  --json number,title,headRefName,baseRefName,isDraft,mergeable,mergeStateStatus,additions,deletions,updatedAt,closingIssuesReferences,files,body > "$TMP/prs.raw.json"
# base が default 以外の PR では、GitHub は Closes を紐づけない。空なら PR 本文の Closes の行から拾う。
# PR 本文を Web で編集すると CRLF になるので、ここで落としておく。
jq '[.[] | .body = ((.body // "") | gsub("\r"; "")) | . + {closes: (
      if (.closingIssuesReferences | length) > 0 then [.closingIssuesReferences[].number]
      else [.body | split("\n")[] | select(test("^(Closes|Fixes|Resolves) #[0-9]+"; "i")) | scan("#([0-9]+)")[0] | tonumber]
      end)}]' "$TMP/prs.raw.json" > "$TMP/prs.json"

# --- Blocked by の解決 ------------------------------------------------------
# 本文の「Blocked by:」の行から #N を拾う。リスト外の Issue は state を引いて補う。
jq -r '[.[] | select(.state=="OPEN") | (.body // "") | split("\n")[] | select(test("^[-*]?\\s*Blocked by\\s*[:：]"; "i")) | [scan("#([0-9]+)")[0]][] ] | unique[]' "$TMP/issues.json" > "$TMP/blockers.txt" || true
jq -r '.[] | "\(.number)\t\(.state)"' "$TMP/issues.json" > "$TMP/states.tsv"
while read -r b; do
  [ -z "$b" ] && continue
  grep -q "^$b	" "$TMP/states.tsv" && continue
  st="$(gh issue view "$b" -R "$REPO" --json state -q .state 2>/dev/null || echo UNKNOWN)"
  printf '%s\t%s\n' "$b" "$st" >> "$TMP/states.tsv"
done < "$TMP/blockers.txt"
jq -R -s 'split("\n") | map(select(length>0) | split("\t") | {key: .[0], value: .[1]}) | from_entries' "$TMP/states.tsv" > "$TMP/states.json"

echo "== $REPO  $(date '+%Y-%m-%d %H:%M')"
if git rev-parse --git-dir >/dev/null 2>&1; then
  git fetch -q origin "$BASE" 2>/dev/null || true
  echo "base: origin/$BASE = $(git log -1 --format='%h %s' "origin/$BASE" 2>/dev/null | cut -c1-100)"
fi

echo
echo "== Issue（完了 / PR あり / 着手可能 / 待ち）"
jq -r --slurpfile st "$TMP/states.json" --slurpfile prs "$TMP/prs.json" '
  ($st[0]) as $state
  | ([ $prs[0][] | {pr: .number, closes: .closes} ]) as $prmap
  | def blockers: [ (.body // "") | split("\n")[] | select(test("^[-*]?\\s*Blocked by\\s*[:：]"; "i")) | [scan("#([0-9]+)")[0]][] ] | unique;
    def note: [ (.body // "") | split("\n")[] | select(test("^[-*]?\\s*Blocked by\\s*[:：]"; "i")) | select(test("未起票|未定|TBD"; "i")) ] | length > 0;
    sort_by(.number)[]
  | . as $i
  | ([ $prmap[] | select(.closes | index($i.number)) | .pr ]) as $pr
  | (blockers | map(select($state[.] != "CLOSED"))) as $open
  | (if .state == "CLOSED" then (if .stateReason == "NOT_PLANNED" then "廃止" else "完了" end)
     elif .level == "Story" then
       ((.children // []) | "Task \([.[]|select(.state=="CLOSED" and .stateReason!="NOT_PLANNED")]|length)/\([.[]|select(.stateReason!="NOT_PLANNED")]|length) 完了")
     elif ($pr | length) > 0 then "PR #\($pr | map(tostring) | join(",#"))"
     elif ($open | length) > 0 then "待ち ← #\($open | join(" #"))"
     elif note then "待ち ← Issue 化されていない前提あり"
     else "着手可能" end) as $status
  | [ "#\(.number)", .level, (if .parent then "⊂#\(.parent)" else "" end), $status,
      ([.assignees.nodes[].login] | join(",")),
      ([.labels.nodes[].name | select(test("needs-decision|blocked|HITL"; "i"))] | join(",")),
      (.title | .[0:60]) ] | @tsv' "$TMP/issues.json" | column -t -s $'\t'

echo
echo "== 集計"
jq -r --slurpfile st "$TMP/states.json" '
  [ .[] | select(.level=="Task") ] as $t
  | "Task: 完了 \([$t[]|select(.state=="CLOSED" and .stateReason!="NOT_PLANNED")]|length) / 廃止 \([$t[]|select(.stateReason=="NOT_PLANNED")]|length) / 残り \([$t[]|select(.state=="OPEN")]|length)"' "$TMP/issues.json"

echo
echo "== open の PR"
if [ "$(jq length "$TMP/prs.json")" -eq 0 ]; then echo "なし"; else
  jq -r '.[] | [ "#\(.number)", .headRefName, (if .isDraft then "draft" else "" end), .mergeable, .mergeStateStatus,
      "+\(.additions)/-\(.deletions)", "files=\(.files|length)", "closes=\(.closes|map(tostring)|join(","))", .updatedAt ] | @tsv' "$TMP/prs.json" | column -t -s $'\t'
  echo
  echo "-- PR どうしで重なる変更ファイル"
  jq -r '[ .[] | {n: .number, f: [.files[].path]} ] as $p
    | [ range(0; $p|length) as $a | range($a+1; $p|length) as $b
        | {a: $p[$a].n, b: $p[$b].n, common: ($p[$a].f - ($p[$a].f - $p[$b].f))} | select(.common|length>0) ]
    | if length == 0 then "なし" else .[] | "#\(.a) × #\(.b): \(.common | join(", "))" end' "$TMP/prs.json"
  echo
  echo "-- レビューの経過（PR 本文の記録。最新の回）"
  # claude-review.sh と pr-review-log.sh が PR 本文に書くブロックから、最後の回の見出しと判定、件数を拾う。
  jq -r '.[] | .number as $n
    | ((.body // "") | split("\n")) as $l
    | ($l | index("<!-- progress-manager:review:start -->")) as $s
    | ($l | index("<!-- progress-manager:review:end -->")) as $e
    | if $s == null or $e == null then "#\($n): 記録なし"
      else $l[$s+1:$e] as $b
        | ([ $b | to_entries[] | select(.value | startswith("- ")) | .key ] | last) as $h
        | if $h == null then "#\($n): 記録なし"
          else ([ $b[$h+1:][] | select(test("^  - 件数: ")) | capture("判断が要る\\s*(?<k>[0-9]+)").k | tonumber ] | first // 0) as $wait
            | "#\($n): \($b[$h][2:]) " + ([ $b[$h+1:][] | select(test("^  - (判定|件数): ")) | .[4:] ] | join(" / "))
              + (if $wait > 0 then "\n!! #\($n): 人の判断を待っている指摘が \($wait) 件ある。実装者は止まっている" else "" end)
          end
      end' "$TMP/prs.json"
fi

if [ "$CONFLICTS" -eq 1 ] && [ "$(jq length "$TMP/prs.json")" -gt 0 ]; then
  echo
  echo "-- 競合（git merge-tree）"
  # PR は自分の base と比べる。PR どうしは、base が同じものだけを比べる。
  mapfile -t prs < <(jq -r '.[] | "\(.number)\t\(.headRefName)\t\(.baseRefName)"' "$TMP/prs.json")
  pr_n=() pr_head=() pr_base=()
  for p in "${prs[@]}"; do IFS=$'\t' read -r n h b <<< "$p"; pr_n+=("$n"); pr_head+=("$h"); pr_base+=("$b"); done
  for ref in "${pr_head[@]}" "${pr_base[@]}"; do git fetch -q origin "$ref" 2>/dev/null || true; done
  check() { # $1 表示名 A, $2 ref A, $3 表示名 B, $4 ref B
    local out; out="$(git merge-tree --write-tree --name-only "$2" "$4" 2>&1 | grep '^CONFLICT' || true)"
    if [ -n "$out" ]; then echo "$1 × $3:"; echo "$out" | sed 's/^/    /'; else echo "$1 × $3: 競合なし"; fi
  }
  for ((a=0; a<${#pr_n[@]}; a++)); do check "#${pr_n[$a]}" "origin/${pr_head[$a]}" "${pr_base[$a]}" "origin/${pr_base[$a]}"; done
  for ((a=0; a<${#pr_n[@]}; a++)); do for ((b=a+1; b<${#pr_n[@]}; b++)); do
    [ "${pr_base[$a]}" = "${pr_base[$b]}" ] || continue
    check "#${pr_n[$a]}" "origin/${pr_head[$a]}" "#${pr_n[$b]}" "origin/${pr_head[$b]}"
  done; done
fi

if [ -n "$WORKFLOW" ]; then
  echo
  echo "== $WORKFLOW の run"
  gh run list -R "$REPO" --workflow "$WORKFLOW" --limit 6 --json databaseId,status,conclusion,headSha,createdAt,displayTitle > "$TMP/runs.json"
  jq -r '.[] | [ .databaseId, .status, (.conclusion // ""), .headSha[0:7], .createdAt, (.displayTitle | .[0:60]) ] | @tsv' "$TMP/runs.json" | column -t -s $'\t'
  pending="$(jq '[.[] | select(.status=="queued" or .status=="pending" or .status=="waiting")] | length' "$TMP/runs.json")"
  running="$(jq '[.[] | select(.status=="in_progress")] | length' "$TMP/runs.json")"
  failed="$(jq -r '[.[] | select(.conclusion=="failure")][0].headSha // "" | .[0:7]' "$TMP/runs.json")"
  echo "実行中 $running / 待機 $pending"
  [ "$pending" -ge 1 ] && echo "!! 待機中の run がある。次のマージは待機が消えてから（待機は 1 本しか保持されない設定が多い）"
  [ -n "$failed" ] && echo "!! 直近に失敗した run がある（$failed）。後続の run で回復したかを確かめる"
fi
exit 0
