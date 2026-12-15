#!/bin/bash
# zitadel-backup: daily on both nodes, acts on the Patroni leader only. One
# backup per repo (full on Sunday, differential otherwise; pgBackRest then
# expires what's past the repo's retention); Sunday adds `verify` (every
# file of every backup in that repo still reads and decrypts). Then one
# `check` (it takes no --repo: WAL archiving works end to end to every
# repo). Each step logs one line, and its result goes to the node exporter
# textfile, which the freshness alerts read.
set -uo pipefail
node=/etc/zitadel-ha/node.json
wg=$(jq -r .wg "$node") stanza=$(jq -r .stanza "$node") textfile=$(jq -r .textfile "$node")
[ "$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://$wg:8008/primary")" = 200 ] || exit 0

type="diff"; [ "$(date +%u)" = 7 ] && type="full"
out=$(mktemp); trap 'rm -f -- "$out" "$out.prom"' EXIT
pb() { runuser -u postgres -- pgbackrest --stanza="$stanza" "$@" >"$out" 2>&1; }
{
  echo "# TYPE zitadel_ha_backup_step_ok gauge"
  echo "# TYPE zitadel_ha_backup_step_timestamp_seconds gauge"
} > "$out.prom"
for r in $(jq -r '.repos[].index' "$node"); do
  rname=$(jq -r --argjson i "$r" '.repos[] | select(.index == $i) | .name' "$node")
  steps="backup"; [ "$type" = full ] && steps="backup verify"
  for step in $steps; do
    case "$step" in
      backup) pb --repo="$r" --type="$type" backup ;;
      verify) pb --repo="$r" verify ;;
    esac
    rc=$?
    if [ "$rc" = 0 ]; then
      what=$step; [ "$step" = backup ] && what="$type backup"
      echo "zitadel-backup: repo$r ($rname) $what ok"
      ok=1
    else
      echo "zitadel-backup: repo$r ($rname) $step failed: $(grep -m1 -E 'ERROR|WARN' "$out" || tail -1 "$out")"
      ok=0
    fi
    echo "zitadel_ha_backup_step_ok{repo=\"$r\",repo_name=\"$rname\",step=\"$step\"} $ok" >> "$out.prom"
    echo "zitadel_ha_backup_step_timestamp_seconds{repo=\"$r\",repo_name=\"$rname\",step=\"$step\"} $(date +%s)" >> "$out.prom"
  done
done
if pb check; then
  echo "zitadel-backup: check ok (WAL reaches every repo)"; ok=1
else
  echo "zitadel-backup: check failed: $(grep -m1 -E 'ERROR|WARN' "$out" || tail -1 "$out")"; ok=0
fi
echo "zitadel_ha_backup_step_ok{repo=\"all\",repo_name=\"all\",step=\"check\"} $ok" >> "$out.prom"
echo "zitadel_ha_backup_step_timestamp_seconds{repo=\"all\",repo_name=\"all\",step=\"check\"} $(date +%s)" >> "$out.prom"
install -m 0644 "$out.prom" "$textfile/zitadel_backup_steps.prom"
# The freshness numbers right away, not at the next 5-minute run.
/usr/local/sbin/zitadel-metrics || true
