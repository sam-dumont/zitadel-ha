#!/bin/bash
# zitadel-metrics: every 5 minutes, the backup numbers for node exporter's
# textfile collector. On the Patroni leader only (the replica removes its
# file, so a stale one never hides a stale backup):
#
#   zitadel_ha_backup_last_timestamp_seconds{repo,type}   newest backup's end
#   zitadel_ha_wal_archive_lag_segments{repo}             WAL segments not yet
#                                                         in that repo
#   zitadel_ha_pg_archive_failing                         Postgres's own view
#                                                         (pg_stat_archiver)
set -uo pipefail
node=/etc/zitadel-ha/node.json
wg=$(jq -r .wg "$node") stanza=$(jq -r .stanza "$node") textfile=$(jq -r .textfile "$node")
f="$textfile/zitadel_backup.prom"
# Certificates, on every node: the node's TLS, its etcd member and client
# certificates.
expiry() { openssl x509 -noout -enddate -in "$1" 2>/dev/null | cut -d= -f2 | xargs -r -I{} date -d {} +%s; }
{
  echo "# HELP zitadel_ha_cert_expiry_seconds When a certificate on this node expires."
  echo "# TYPE zitadel_ha_cert_expiry_seconds gauge"
  for c in tls:/etc/zitadel/tls/tls.crt etcd-member:/etc/etcd-tls/member.crt etcd-client:/etc/etcd-tls/client.crt etcd-ca:/etc/etcd-tls/ca.crt; do
    e=$(expiry "${c#*:}")
    [ -n "$e" ] && echo "zitadel_ha_cert_expiry_seconds{cert=\"${c%%:*}\"} $e"
  done
} > "$textfile/zitadel_certs.prom.tmp" && mv "$textfile/zitadel_certs.prom.tmp" "$textfile/zitadel_certs.prom"

# The rest on the Patroni leader only: a former leader removes its files, so
# a stale one never hides a stale backup.
if [ "$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://$wg:8008/primary")" != 200 ]; then
  rm -f -- "$f" "$textfile/zitadel_backup_steps.prom"; exit 0
fi
tmp=$(mktemp); trap 'rm -f -- "$tmp"' EXIT
info=$(runuser -u postgres -- pgbackrest --stanza="$stanza" --output=json info 2>/dev/null) || info='[]'
q() { runuser -u postgres -- psql -X -At -d postgres -c "$1"; }
cur=$(q "select pg_walfile_name(pg_current_wal_lsn())") || cur=
failing=$(q "select (coalesce(last_failed_time, 'epoch') > coalesce(last_archived_time, 'epoch'))::int from pg_stat_archiver") || failing=1
# A segment name is timeline (8 hex), log (8 hex), segment (8 hex), 256
# 16 MB segments per log: a number to subtract.
segno() { [ -n "$1" ] && echo $(( 16#${1:8:8} * 256 + 16#${1:16:8} )); }
{
  echo "# TYPE zitadel_ha_backup_last_timestamp_seconds gauge"
  jq -r '.[0].backup // [] | group_by([.database["repo-key"], .type])[] | max_by(.timestamp.stop)
         | "zitadel_ha_backup_last_timestamp_seconds{repo=\"\(.database["repo-key"])\",type=\"\(.type)\"} \(.timestamp.stop)"' <<<"$info"
  # A configured repo with no backup at all reads 0: the freshness alert
  # fires for it instead of staying silent.
  for r in $(jq -r '.repos[].index' "$node"); do
    jq -e --argjson r "$r" '[.[0].backup // [] | .[] | select(.database["repo-key"] == $r)] | length > 0' <<<"$info" >/dev/null ||
      echo "zitadel_ha_backup_last_timestamp_seconds{repo=\"$r\",type=\"none\"} 0"
  done
  echo "# TYPE zitadel_ha_wal_archive_lag_segments gauge"
  for r in $(jq -r '.repos[].index' "$node"); do
    max=$(jq -r --argjson r "$r" '[.[0].archive // [] | .[] | select(.database["repo-key"] == $r) | .max // empty] | max // empty' <<<"$info")
    if [ -n "$cur" ] && [ -n "$max" ]; then
      echo "zitadel_ha_wal_archive_lag_segments{repo=\"$r\"} $(( $(segno "$cur") - $(segno "$max") ))"
    else
      echo "zitadel_ha_wal_archive_lag_segments{repo=\"$r\"} -1"
    fi
  done
  echo "# TYPE zitadel_ha_pg_archive_failing gauge"
  echo "zitadel_ha_pg_archive_failing ${failing:-1}"
} > "$tmp"
install -m 0644 "$tmp" "$f"
