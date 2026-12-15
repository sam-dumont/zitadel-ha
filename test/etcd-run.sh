#!/work/busybox sh
# shellcheck shell=dash
# Starts the lab witness in the distroless etcd image, the way 45-zitadel's
# witness script does (busybox copied into /work for a shell): a member with
# data starts as it is; an empty one starts "new" only while the cluster
# forms (JOIN_ALLOW_NEW), else "existing", which etcd accepts only for a
# member that was re-added and never started. A witness holds no etcd client
# certificate, so it can't re-add itself (README "Rebuild").
set -eu
set -a; . /env/etcd; set +a
if [ ! -d "$ETCD_DATA_DIR/member" ]; then
  if [ "$JOIN_ALLOW_NEW" = 1 ]; then export ETCD_INITIAL_CLUSTER_STATE=new
  else export ETCD_INITIAL_CLUSTER_STATE=existing; fi
fi
exec /usr/local/bin/etcd
