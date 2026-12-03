umask 077

url='https://git.floating-gate.com/api/v1/repos/jinji/nixos-config/actions/runs?ref=refs%2Fheads%2Fmain&page=1&limit=20'
if ! runs=$(curl -fsS --max-time 5 "$url" | jq -r '
  .workflow_runs
  | if type != "array" then error("invalid workflow_runs") else .[] end
  | [.id, .index_in_repo, .status, (.stopped // "-")] | @tsv
'); then
  printf '%s\n' 'CI 取得失敗'
  exit 0
fi

label() {
  case "$1" in
    success) echo 成功 ;;
    failure) echo 失敗 ;;
    cancelled|canceled) echo 取消 ;;
    skipped) echo スキップ ;;
    running|in_progress) echo 実行中 ;;
    waiting|queued|pending|requested) echo 待機中 ;;
    *) printf '%s\n' "$1" ;;
  esac
}

if [[ -z $runs ]]; then
  printf '%s\n' 'CI 履歴なし'
  exit 0
fi

IFS=$'\t' read -r id number status stopped <<< "$runs"
printf 'CI #%s %s\n' "$number" "$(label "$status")"

state="${XDG_STATE_HOME:-$HOME/.local/state}/forgejo-ci-status"
mkdir -p "$state" || exit 0
seen="$state/notified"
exec 9>"$state/lock"
flock -n 9 || exit 0

if [[ ! -e $seen ]]; then
  awk -F '\t' '$4 != "-" { print $1 ":" $4 }' <<< "$runs" > "$seen.tmp" &&
    mv -f "$seen.tmp" "$seen"
  exit 0
fi

while IFS=$'\t' read -r id number status stopped; do
  [[ $stopped == - ]] && continue
  completion="$id:$stopped"
  grep -Fxq -- "$completion" "$seen" && continue
  if timeout 1s notify-send -a 'Forgejo CI' "nixos-config #$number $(label "$status")"; then
    printf '%s\n' "$completion" >> "$seen"
  fi
done <<< "$runs"
