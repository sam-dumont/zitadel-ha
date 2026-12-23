#!/bin/bash
# Patroni and etcd's cluster version.
#
# Patroni reads etcd's /version once, when it starts, and picks its API
# path from the cluster version: 3.0 means /v3alpha, which etcd 3.5 doesn't
# serve, so every lease grant is a 404 for the life of the process. A new
# etcd cluster stays at version 3.0 until every member has reported its own
# version, so one member out of reach (a witness whose tunnel isn't up)
# keeps it there even with quorum (2026-12-11: both nodes' Patroni down,
# 404 on every call, while four of five members had a leader).
#
#   zitadel-patroni-wait              ExecStartPre of patroni-zitadel: waits
#                                     until etcd is ready for Patroni, a line
#                                     every 30 s, gives up after 20 minutes
#                                     (systemd starts it again 10 s later)
#   zitadel-patroni-wait --check      once: 0 when ready
#   zitadel-patroni-wait --watchdog   from its timer, every minute: restarts
#                                     a running Patroni that has had 404s
#                                     from etcd for 5 minutes while etcd is
#                                     ready (it chose its path too early)
#
# Ready: every member Patroni talks to (the two nodes, patroni.yml) that
# answers says cluster version 3.4 or newer, and one of them has a leader.
set -uo pipefail
n=/etc/zitadel-ha/node.json
eps="https://$(jq -r .wg "$n"):2379 https://$(jq -r .peer_wg "$n"):2379"
WAIT_S=${ZITADEL_HA_PATRONI_WAIT_S:-1200}
WATCHDOG_S=${ZITADEL_HA_PATRONI_WATCHDOG_S:-300}
log() { echo "zitadel-patroni-wait: $*"; }
ec() {
  curl -s --max-time 5 --cacert /etc/etcd-tls/ca.crt --cert /etc/etcd-tls/client.crt \
    --key /etc/etcd-tls/client.key "$@"
}
# ready: 0 when Patroni can start; why not in $why.
ready() {
  local e v cv answered=0 leader=0
  why=
  for e in $eps; do
    v=$(ec "$e/version") || continue
    cv=$(jq -r '.etcdcluster // empty' <<<"$v" 2>/dev/null) || continue
    [ -n "$cv" ] || continue
    answered=1
    if ! awk -v v="$cv" 'BEGIN { split(v, p, "."); exit !(v ~ /^[0-9]+\.[0-9]+/ && (p[1] + 0 > 3 || (p[1] + 0 == 3 && p[2] + 0 >= 4))) }'; then
      why="$e reports cluster version $cv: a new etcd cluster stays at 3.0 until every member, witnesses included, has reported its version"
      return 1
    fi
    ec "$e/health" | jq -e '.health == "true"' >/dev/null 2>&1 && leader=1
  done
  [ "$answered" = 1 ] || { why="no etcd member answers ($eps)"; return 1; }
  [ "$leader" = 1 ] || { why="etcd has no leader"; return 1; }
}

case "${1:-}" in
--check)
  ready || { log "$why"; exit 1; }
  ;;
--watchdog)
  s=/run/zitadel-ha/patroni-404-since
  install -d -m 0755 /run/zitadel-ha
  # Read whole, then searched: under pipefail a grep -q that leaves early
  # reads as "no 404" and resets the count.
  recent=$(journalctl -u patroni-zitadel --since -75s -o cat --no-pager 2>/dev/null)
  if ! systemctl is-active --quiet patroni-zitadel ||
    ! grep -q '404 page not found' <<<"$recent"; then
    rm -f "$s"; exit 0
  fi
  [ -s "$s" ] || { date +%s > "$s"; exit 0; }
  t=$(( $(date +%s) - $(cat "$s") ))
  [ "$t" -ge "$WATCHDOG_S" ] || exit 0
  ready || { log "Patroni has had 404s from etcd for ${t} s, not restarting it: $why"; exit 0; }
  log "Patroni has had 404s from etcd for ${t} s while etcd is ready: restarting it (it reads etcd's version only at start)"
  rm -f "$s"
  systemctl restart --no-block patroni-zitadel
  ;;
"")
  start=$(date +%s) next=0
  until ready; do
    now=$(date +%s)
    [ $((now - start)) -lt "$WAIT_S" ] || { log "still not ready after ${WAIT_S} s: $why"; exit 1; }
    [ "$now" -lt "$next" ] || { log "Patroni waits for etcd: $why"; next=$((now + 30)); }
    sleep 5
  done
  [ "$next" = 0 ] || log "etcd is ready for Patroni after $(( $(date +%s) - start )) s"
  ;;
*) echo "usage: $0 [--check|--watchdog]" >&2; exit 2 ;;
esac
