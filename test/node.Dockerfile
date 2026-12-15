# A zitadel-ha node for the test lab: Debian trixie with systemd, the
# packages the converge script installs already in the image (it still runs
# its own apt step; this only saves the download), and nothing else. The
# lab installs the same zitadel-sync units cloud-init writes, points them at
# the lab's metadata server, and boots /sbin/init: from there the node runs
# the module's own scripts, as on Scaleway.
# renovate: datasource=docker depName=docker.io/library/debian
FROM docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
ENV DEBIAN_FRONTEND=noninteractive
RUN mkdir -p /etc/postgresql-common && echo "create_main_cluster = false" > /etc/postgresql-common/createcluster.conf \
 && apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus iproute2 procps curl ca-certificates \
    postgresql-17 patroni python3-etcd python3-psycopg2 etcd-server etcd-client pgbackrest \
    docker.io docker-cli docker-compose wireguard-tools nftables jq chrony openssl \
    prometheus-node-exporter prometheus-node-exporter-collectors moreutils python3-apt \
    needrestart unattended-upgrades apt-listchanges >/dev/null \
 && rm -rf /var/lib/etcd/default \
 # Container noise: no clock to set, no getty, no udev.
 && systemctl mask etcd.service patroni.service postgresql.service chrony.service systemd-timesyncd.service getty@.service console-getty.service \
    systemd-udevd.service systemd-udev-trigger.service systemd-firstboot.service >/dev/null 2>&1
# The lab's first-boot seam (cloud-init's part on Scaleway): /lab/*.sh,
# mounted by the lab, run once at boot if present.
RUN printf '[Unit]\nDescription=lab first boot\nAfter=network-online.target\nConditionPathExists=/lab/lab-setup.sh\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/lab/lab-setup.sh\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/lab-setup.service \
 && printf '[Unit]\nDescription=lab images\nAfter=docker.service\nRequires=docker.service\nConditionPathExists=/lab/lab-images.sh\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/lab/lab-images.sh\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/lab-images.service \
 && systemctl enable lab-setup.service lab-images.service >/dev/null 2>&1
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
