#!/bin/sh
# etcd-join: run before etcd starts. On a member that has data it does
# nothing. On a fresh data dir (a rebuilt node, a witness that lost its
# volume) it makes the cluster take this member back: remove its old entry,
# add it again, and start with the running cluster's member list. Without
# that, a member that comes back empty under its old ID crashes the leader's
# view of the raft log.
#
# POSIX sh and busybox only: it also runs in the distroless etcd image of a
# witness, with a static busybox copied in.
#
# Env: ETCD_NAME, ETCD_DATA_DIR, ETCD_INITIAL_ADVERTISE_PEER_URLS (as for
# etcd), ETCDCTL_CACERT/CERT/KEY (a cert the cluster accepts as a client),
# JOIN_ENDPOINTS (the other members' client URLs, comma-separated),
# JOIN_GENERATION (the cluster generation this member belongs to),
# JOIN_OUT (env file to write: ETCD_INITIAL_CLUSTER[_STATE] overrides),
# JOIN_ALLOW_NEW (1: may start a brand-new cluster, see below).
#
# Fails closed. A cluster that answers `member list` exists: this member
# joins it, if it is of this generation (/zitadel-ha/etcd-generation, written
# by zitadel-ops once it has quorum), and refuses otherwise. Nobody answering
# can mean "no cluster yet" or "can't reach it" (a witness down, a link
# down): a fresh member starting "new" then would form a cluster of its own,
# and its data dir would keep it out of the real one for good. So it exits
# non-zero and its supervisor retries, unless JOIN_ALLOW_NEW=1: set only for
# the first bring-up of a generation (README "etcd").
set -eu
out=${JOIN_OUT:?}
umask 022

if [ -d "$ETCD_DATA_DIR/member" ]; then
  : > "$out"
  exit 0
fi

ctl() { etcdctl --endpoints="$JOIN_ENDPOINTS" --dial-timeout=5s --command-timeout=20s "$@"; }

if ! members=$(ctl member list 2>/dev/null); then
  if [ "${JOIN_ALLOW_NEW:-0}" = 1 ]; then
    echo "etcd-join: no cluster answers and JOIN_ALLOW_NEW=1: $ETCD_NAME starts a new generation-$JOIN_GENERATION cluster"
    echo "ETCD_INITIAL_CLUSTER_STATE=new" > "$out"
    exit 0
  fi
  echo "etcd-join: no cluster answers on $JOIN_ENDPOINTS: not starting $ETCD_NAME (retrying; JOIN_ALLOW_NEW=1 only for a first bring-up)"
  exit 1
fi
gen=$(ctl get /zitadel-ha/etcd-generation --print-value-only 2>/dev/null) || { echo "etcd-join: the cluster answers but not reads: retrying"; exit 1; }
if [ -n "$gen" ] && [ "$gen" != "$JOIN_GENERATION" ]; then
  echo "etcd-join: the cluster that answers is generation $gen, this member is $JOIN_GENERATION: refusing"
  exit 1
fi
if [ -z "$gen" ] && [ "${JOIN_ALLOW_NEW:-0}" != 1 ]; then
  echo "etcd-join: the cluster that answers has no generation yet (still forming): retrying"
  exit 1
fi

# "id, status, name, peer URLs, client URLs, is learner"; an added member
# that never started has an empty name.
line=$(printf '%s\n' "$members" | awk -F', ' -v n="$ETCD_NAME" -v p="$ETCD_INITIAL_ADVERTISE_PEER_URLS" '$3 == n || $4 == p { print; exit }')
case "$line" in
  "")
    ctl member add "$ETCD_NAME" --peer-urls="$ETCD_INITIAL_ADVERTISE_PEER_URLS" >/dev/null
    echo "etcd-join: added $ETCD_NAME" ;;
  *", unstarted, "*)
    echo "etcd-join: $ETCD_NAME was added before and never started: joining" ;;
  *)
    id=${line%%,*}
    ctl member remove "$id" >/dev/null
    ctl member add "$ETCD_NAME" --peer-urls="$ETCD_INITIAL_ADVERTISE_PEER_URLS" >/dev/null
    echo "etcd-join: replaced $ETCD_NAME (old member $id)" ;;
esac

cluster=$(ctl member list | awk -F', ' -v n="$ETCD_NAME" -v p="$ETCD_INITIAL_ADVERTISE_PEER_URLS" '
  { name = $3; if (name == "" && $4 == p) name = n
    if (name != "") { printf "%s%s=%s", sep, name, $4; sep = "," } }')
printf 'ETCD_INITIAL_CLUSTER=%s\nETCD_INITIAL_CLUSTER_STATE=existing\n' "$cluster" > "$out"
