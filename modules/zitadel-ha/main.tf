# Two Scaleway instances that serve one ZITADEL together. Each runs
# PostgreSQL under Patroni (synchronous replication, failsafe mode), an etcd
# member, ZITADEL's API and login UI and Caddy in Docker. Either node serves
# every request; writes reach the Patroni leader through the DSN.
#
# Nothing on a node is set by hand: cloud-init installs one timer that runs
# the converge script (templates/zitadel-ops.sh) every minute, and that
# script brings a fresh Debian box to serving. Immutable nodes: the boot
# configuration is read once, so a change to it is a node replacement, one
# node at a time (README "Changes"). Only the runtime key (the release, the
# login token, etcd's bootstrap switch) moves on a running node.
terraform {
  required_version = ">= 1.10"
  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = ">= 2.40"
    }
  }
}
