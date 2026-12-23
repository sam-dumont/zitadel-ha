#!/bin/bash
# zitadel-reboot-gate: on this node's days, reboots it when an update needs
# it, and only when the other node and etcd can carry the service meanwhile.
# A timer alone would reboot into an outage the day the other node is down.
#
# Needs a reboot: a new kernel (/run/reboot-required), or a library under
# Patroni, PostgreSQL, etcd, Docker or containerd, which needrestart leaves
# alone. That is how a PostgreSQL minor from Debian reaches the running
# server: the package swaps the binaries, the server keeps the old ones until
# this restart. The leader hands over first, so the server that restarts is
# always the replica.
set -euo pipefail
trap 'echo "zitadel-reboot-gate: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
node=/etc/zitadel-ha/node.json
j() { jq -r ".$1" "$node"; }
name=$(j name) self=$(j wg) peer=$(j peer_wg) peer_name=$(j peer_name) domain=$(j domain)
. /etc/patroni/secrets.env
log() { echo "zitadel-reboot-gate: $*"; }
code() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$1"; }

need=
# (.pkgs may be missing: under set -e a failed substitution would end the
# script silently.)
[ -f /run/reboot-required ] && need="kernel or package ($(cat /run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ' || true))"
# Read whole, then searched: under pipefail a grep -q that leaves early
# reads as "no match", and the reboot would wait for the next gate day.
svcs=$(needrestart -b -r l 2>/dev/null || true)
if grep -qE '^NEEDRESTART-SVC: (patroni-zitadel|etcd|docker|containerd)' <<<"$svcs"; then
  need="${need:+$need, }a cluster service's libraries"
fi
[ -n "$need" ] || exit 0
log "reboot wanted: $need"

[ "$(code "http://$peer:8008/health")" = 200 ] || { log "$peer_name's Patroni isn't healthy: not rebooting"; exit 0; }
# The peer as clients see it: its own Caddy, its own ZITADEL (Caddy marks
# which upstream answered).
up=$(curl -s -o /dev/null -D - --max-time 10 --connect-to "$domain:443:$peer:8443" "https://$domain/.well-known/openid-configuration" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-zitadel-upstream"{print $2}')
[ "$up" = "127.0.0.1:8080" ] || { log "$peer_name doesn't serve from its own ZITADEL (${up:-no answer}): not rebooting"; exit 0; }

# etcd keeps its quorum without this member.
export ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd-tls/ca.crt ETCDCTL_CERT=/etc/etcd-tls/client.crt ETCDCTL_KEY=/etc/etcd-tls/client.key
members=$(j etcd_member_count)
healthy=$(ETCDCTL_ENDPOINTS=$(j etcd_others) etcdctl endpoint health --dial-timeout=3s 2>&1 | grep -c 'is healthy' || true)
[ "$healthy" -ge $(( members / 2 + 1 )) ] || { log "only $healthy other etcd members healthy: not rebooting"; exit 0; }

cluster=$(curl -sf --max-time 5 "http://$self:8008/cluster")
jq -e --arg p "$peer_name" '.members[] | select(.name == $p) | select(.role == "sync_standby" or .role == "leader" or .role == "primary")' <<<"$cluster" >/dev/null \
  || { log "$peer_name isn't the synchronous standby: not rebooting"; exit 0; }

if [ -z "${ZITADEL_HA_GATE_LOCKED:-}" ]; then
  # One node in maintenance at a time, cluster-wide (the other gate, a
  # ZITADEL release restart, a defrag). Five minutes at most, waiting
  # included. Not acquired: today is skipped. Through the reboot itself the
  # lock is kept by a hold without a lease (below), released by this node
  # once it serves again: no TTL that could run out while it boots.
  ETCDCTL_ENDPOINTS=$(j etcd_all); export ETCDCTL_ENDPOINTS
  # The marker goes by environment: etcdctl would read a --flag after the
  # command as its own and refuse to run.
  if ! ZITADEL_HA_GATE_LOCKED=1 timeout 300 etcdctl lock --ttl=600 /zitadel-ha/maintenance "$0"; then
    log "maintenance lock busy or etcd unreachable: not rebooting today"
  fi
  exit 0
fi

# Another node's reboot hold: that node isn't back yet. A gate that was
# already waiting when the hold was put gets the lock anyway (etcd's lock
# only waits for keys older than its own), so check here, inside it.
held=$(ETCDCTL_ENDPOINTS=$(j etcd_all) etcdctl get --prefix --keys-only /zitadel-ha/maintenance/zz-reboot- | grep -v "/zz-reboot-$name\$" | grep . || true)
[ -z "$held" ] || { log "${held##*/zz-reboot-} hasn't come back from its reboot yet: not rebooting"; exit 0; }
if [ "$(code "http://$self:8008/primary")" = 200 ]; then
  log "switching over to $peer_name"
  # The REST password on stdin, never on the command line.
  printf 'user = "patroni:%s"\n' "$PATRONI_REST" | curl -sf --max-time 30 -K - -X POST "http://$self:8008/switchover" \
    -H 'Content-Type: application/json' -d "{\"leader\": \"$name\", \"candidate\": \"$peer_name\"}" >/dev/null
  for _ in $(seq 1 30); do
    [ "$(code "http://$peer:8008/primary")" = 200 ] && break
    sleep 2
  done
  [ "$(code "http://$peer:8008/primary")" = 200 ] || { log "switchover didn't complete: not rebooting"; exit 1; }
fi

# The hold: a key under the lock's prefix with no lease. Anyone waiting for
# the lock waits for it too (etcd's lock serves keys by creation order), and
# it outlives this process and its lease. zitadel-ops deletes it once this
# node serves again; one that stays raises ZitadelMaintenanceHeld.
if ! ETCDCTL_ENDPOINTS=$(j etcd_all) etcdctl put "/zitadel-ha/maintenance/zz-reboot-$name" "$(date +%s) reboot" >/dev/null; then
  log "can't leave the maintenance hold in etcd: not rebooting"; exit 1
fi
log "rebooting"
${ZITADEL_HA_REBOOT_CMD:-systemctl reboot}
