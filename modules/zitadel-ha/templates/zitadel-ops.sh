#!/bin/bash
# zitadel-ops: a zitadel-ha node, from its instance metadata. zitadel-sync
# (cloud-init) runs it every minute.
#
# Immutable node: every metadata key but `runtime` is read once, at the
# first run after boot, and cached under /var/lib/zitadel-ha/boot for the
# node's life. A configuration change is a new node (README "Changes"), never
# an edit in place. Only two things move on a running node:
#
#   runtime   the ZITADEL release (zitadel, login and Caddy images), rolled
#             canary first with a soak and an automatic rollback; the login
#             UI's token; etcd's bootstrap switch; the desired config hash,
#             which this node compares with the one it booted with
#   TLS       renewed here (zitadel-acme), by HTTP-01 once acme_enabled
#
# Idempotent: a run with nothing new changes nothing.
set -euo pipefail
# set -e never ends a run without saying where.
trap 'echo "zitadel-ops: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
umask 022
exec 9>/run/zitadel-ops.lock
flock -n 9 || exit 0

MD=${ZITADEL_HA_MD_URL:-http://169.254.42.42/user_data}
boot=/var/lib/zitadel-ha/boot
st=/var/lib/zitadel-ops
install -d -m 0700 "$boot" "$st"
tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
log() { echo "zitadel-ops: $*"; }
err() { echo "zitadel-ops: $*" >&2; }

# The boot files come in three metadata keys (boot-scripts, boot-config,
# boot-secrets), each a gzipped, base64 JSON map of name -> content:
# Scaleway refuses a server's 16th key (render/main.tf). A group is fetched
# once (the metadata server serves user_data only to privileged source
# ports: root on the host) and kept, like everything it holds.
grp() {
  [ -f "$boot/$1.json" ] && return 0
  curl -sf --local-port 1-1023 "$MD/$1" | base64 -d | gunzip > "$boot/.$1.json" || return 1
  jq -e 'type == "object"' "$boot/.$1.json" >/dev/null || return 1
  mv "$boot/.$1.json" "$boot/$1.json"
}
# md <name>: a boot file, unpacked from its group once, then fixed.
md() {
  if [ ! -f "$boot/$1" ]; then
    local g
    for g in boot-config boot-scripts boot-secrets; do
      grp "$g" || return 1
      if jq -e --arg k "$1" 'has($k)' "$boot/$g.json" >/dev/null; then
        jq -j --arg k "$1" '.[$k]' "$boot/$g.json" > "$boot/.$1"
        mv "$boot/.$1" "$boot/$1"
        break
      fi
    done
    [ -f "$boot/$1" ] || return 1
  fi
  cat "$boot/$1"
}
# put <key> <dest> <mode> <owner:group>: install a boot key as a file;
# returns 0 when the file changed.
put() {
  md "$1" > "$tmp/$1" || return 1
  if [ -e "$2" ] && cmp -s "$tmp/$1" "$2"; then return 1; fi
  install -D -m "$3" -o "${4%%:*}" -g "${4##*:}" "$tmp/$1" "$2"
  return 0
}
unit() {
  if ! cmp -s "$2" "/etc/systemd/system/$1"; then
    install -D -m 0644 "$2" "/etc/systemd/system/$1"
    systemctl daemon-reload
    return 0
  fi
  return 1
}

install -d -m 0755 /etc/zitadel-ha
put node /etc/zitadel-ha/node.json 0644 root:root || true
[ -s /etc/zitadel-ha/node.json ] || { log "no node metadata yet"; exit 0; }
node=$(cat /etc/zitadel-ha/node.json)
j() { jq -r ".$1" <<<"$node"; }
name=$(j name) wg=$(j wg) stanza=$(j stanza) domain=$(j domain)
textfile=$(j textfile)
install -d -m 0755 "$textfile"

# The runtime key, live. Without it (a node created a moment before its
# runtime key) nothing past the system setup runs.
runtime=
if curl -sf --local-port 1-1023 "$MD/runtime" > "$tmp/runtime" && jq -e .images "$tmp/runtime" >/dev/null 2>&1; then
  runtime=$(cat "$tmp/runtime")
fi
r() { jq -r ".$1 // empty" <<<"$runtime"; }

# --- Packages ----------------------------------------------------------------
# No default cluster and no daemon before its config: Debian starts what it
# installs. Patroni runs PostgreSQL itself (patroni-zitadel below).
if [ ! -f "$st/packages-v5" ]; then
  install -d -m 0755 /etc/postgresql-common
  echo "create_main_cluster = false" > /etc/postgresql-common/createcluster.conf
  systemctl mask etcd.service patroni.service postgresql.service >/dev/null 2>&1 || true
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    postgresql-17 patroni python3-etcd python3-psycopg2 etcd-server etcd-client pgbackrest \
    docker.io docker-cli docker-compose wireguard-tools nftables jq chrony openssl \
    prometheus-node-exporter prometheus-node-exporter-collectors moreutils python3-apt \
    needrestart unattended-upgrades apt-listchanges >/dev/null
  rm -rf /var/lib/etcd/default
  touch "$st/packages-v5"
  log "packages installed"
fi

# Majors stay put for the node's life; a major move is a new node.
cat > "$tmp/pin" <<'EOF'
Package: etcd-server etcd-client
Pin: version 3.5.*
Pin-Priority: 1001

Package: patroni
Pin: version 4.0.*
Pin-Priority: 1001

Package: pgbackrest
Pin: version 2.*
Pin-Priority: 1001

Package: postgresql-17
Pin: version 17.*
Pin-Priority: 1001
EOF
cmp -s "$tmp/pin" /etc/apt/preferences.d/zitadel-ha || install -m 0644 "$tmp/pin" /etc/apt/preferences.d/zitadel-ha

# etcd's own build (etcd.image): etcd and etcdctl copied out of the image,
# pulled by digest, over Debian's, which dpkg-divert keeps aside so an
# etcd-server update can't put them back. Before etcd first starts; on a
# running member the new binary waits for the next restart (the reboot
# gate). A failed pull keeps what is there (Debian's on a new node: same
# minor, it serves) and retries next run.
# is_etcd <binary> <version>. The output is read whole before grep sees it:
# piped, grep -q leaves at the first line, etcd dies of SIGPIPE on the next
# and pipefail calls the right version a wrong one (nodes reinstalled the
# same etcd about a hundred times a day).
is_etcd() {
  local out
  out=$("$1" --version 2>/dev/null) && grep -qx "etcd Version: $2" <<<"$out"
}
ei=$(j etcd_image)
if [ -n "$ei" ]; then
  ev=$(sed -n 's/.*:v\([0-9][0-9.]*\)@sha256:.*/\1/p' <<<"$ei")
  if [ -n "$ev" ] && ! is_etcd /usr/bin/etcd "$ev"; then
    if docker pull -q "$ei" >/dev/null 2>"$tmp/epull" && cid=$(docker create "$ei" 2>/dev/null); then
      ok=1
      for b in etcd etcdctl; do docker cp "$cid:/usr/local/bin/$b" "$tmp/$b" >/dev/null 2>&1 || ok=; done
      docker rm "$cid" >/dev/null 2>&1
      if [ -n "$ok" ] && is_etcd "$tmp/etcd" "$ev"; then
        for b in etcd etcdctl; do
          dpkg-divert --local --rename --divert "/usr/bin/$b.debian" --add "/usr/bin/$b" >/dev/null
          install -m 0755 "$tmp/$b" "/usr/bin/$b"
        done
        log "etcd $ev installed from $ei"
      else
        err "etcd $ev: the binaries in $ei are missing or another version: keeping $(/usr/bin/etcd --version 2>/dev/null | head -1)"
      fi
    else
      err "etcd $ev not installed: can't pull $ei ($(tail -1 "$tmp/epull" 2>/dev/null)): retrying next run"
    fi
  fi
fi

# --- Updates -----------------------------------------------------------------
# Security, point releases and -updates daily, each node at its own hour. No
# automatic reboot: zitadel-reboot-gate decides, one node at a time.
cat > "$tmp/auto" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
cmp -s "$tmp/auto" /etc/apt/apt.conf.d/20auto-upgrades || install -m 0644 "$tmp/auto" /etc/apt/apt.conf.d/20auto-upgrades
cat > "$tmp/uu" <<'EOF'
Unattended-Upgrade::Origins-Pattern {
  "origin=Debian,codename=${distro_codename},label=Debian";
  "origin=Debian,codename=${distro_codename}-updates";
  "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
cmp -s "$tmp/uu" /etc/apt/apt.conf.d/52unattended-upgrades-local || install -m 0644 "$tmp/uu" /etc/apt/apt.conf.d/52unattended-upgrades-local
printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %s\nRandomizedDelaySec=10m\n' "$(j upgrade_time)" > "$tmp/upg"
unit apt-daily-upgrade.timer.d/zz-zitadel-ha.conf "$tmp/upg" || true
# needrestart restarts what an update touched, except the cluster's own
# services: those wait for the reboot gate.
cat > "$tmp/nr" <<'EOF'
$nrconf{restart} = 'a';
$nrconf{override_rc}{qr(^patroni)} = 0;
$nrconf{override_rc}{qr(^postgresql)} = 0;
$nrconf{override_rc}{qr(^etcd)} = 0;
$nrconf{override_rc}{qr(^docker)} = 0;
$nrconf{override_rc}{qr(^containerd)} = 0;
$nrconf{override_rc}{qr(^wg-quick)} = 0;
$nrconf{override_rc}{qr(^zitadel)} = 0;
EOF
cmp -s "$tmp/nr" /etc/needrestart/conf.d/50-zitadel-ha.conf || install -D -m 0644 "$tmp/nr" /etc/needrestart/conf.d/50-zitadel-ha.conf

# --- Disk and time -------------------------------------------------------------
printf '[Journal]\nSystemMaxUse=500M\nMaxRetentionSec=14day\n' > "$tmp/jd"
if ! cmp -s "$tmp/jd" /etc/systemd/journald.conf.d/zitadel-ha.conf; then
  install -D -m 0644 "$tmp/jd" /etc/systemd/journald.conf.d/zitadel-ha.conf
  systemctl restart systemd-journald
fi
# The prune keeps every image a release here may start (the runtime key's
# images_allowed, what runs, lego: $st/keep-images, written each run), so a
# rollback never waits on a pull from a registry that may be down.
cat > "$tmp/prune" <<'PRUNE'
#!/bin/bash
# zitadel-prune: removes the images no release on this node can need.
set -uo pipefail
keep=/var/lib/zitadel-ops/keep-images
[ -s "$keep" ] || { echo "zitadel-prune: no keep list yet: not pruning" >&2; exit 0; }
ids=$(while read -r ref; do docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null; done < "$keep" | sort -u)
for id in $(docker image ls -q --no-trunc | sort -u); do
  grep -qx "$id" <<<"$ids" && continue
  docker image rm "$id" >/dev/null 2>&1 && echo "zitadel-prune: removed $id"
done
exit 0
PRUNE
cmp -s "$tmp/prune" /usr/local/sbin/zitadel-prune || install -m 0700 "$tmp/prune" /usr/local/sbin/zitadel-prune
printf '[Unit]\nDescription=Prune unused Docker images\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/zitadel-prune\n' > "$tmp/prune.s"
printf '[Unit]\nDescription=Prune unused Docker images weekly\n[Timer]\nOnCalendar=Mon 03:00\nRandomizedDelaySec=1h\nPersistent=true\n[Install]\nWantedBy=timers.target\n' > "$tmp/prune.t"
unit docker-prune.service "$tmp/prune.s" || true
unit docker-prune.timer "$tmp/prune.t" || true
systemctl is-enabled --quiet docker-prune.timer || systemctl enable --now docker-prune.timer >/dev/null 2>&1 || true
# chrony: tokens and OIDC codes have short lives.
systemctl is-active --quiet chrony || systemctl enable --now chrony >/dev/null 2>&1 || true

# --- Firewall ------------------------------------------------------------------
# Checked before it's applied; a rule set that doesn't check is logged and
# retried next run (the node then never reports ready: the roll stops here).
if put nftables /etc/nftables.conf.new 0644 root:root || [ ! -f "$st/nftables-applied" ]; then
  if nft -c -f /etc/nftables.conf.new 2>"$tmp/nft"; then
    install -m 0755 /etc/nftables.conf.new /etc/nftables.conf
    nft -f /etc/nftables.conf
    systemctl enable nftables >/dev/null 2>&1 || true
    touch "$st/nftables-applied"
    log "nftables applied"
  else
    rm -f /etc/nftables.conf.new
    err "nftables rules don't check: $(head -1 "$tmp/nft")"
    exit 1
  fi
fi
# The metadata client needs privileged source ports. Host-network
# containers drop all capabilities, even when running as UID 0.
cat > "$tmp/sysctl" <<'EOF'
net.ipv4.ip_unprivileged_port_start = 1024
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
EOF
if ! cmp -s "$tmp/sysctl" /etc/sysctl.d/90-zitadel-ha.conf; then
  install -m 0644 "$tmp/sysctl" /etc/sysctl.d/90-zitadel-ha.conf
  sysctl -q --system || true
fi
if [ "$(sysctl -n net.ipv4.ip_unprivileged_port_start)" != 1024 ]; then
  err "unexpected privileged port range, refusing to start services"
  exit 1
fi

# --- IPv6: <prefix>::1 -----------------------------------------------------------
# The routed /64 is reserved, but SLAAC builds the host part from the MAC,
# which a rebuilt node changes: the AAAA records point at <prefix>::1, added
# here. preferred_lft 0: it answers, but outgoing traffic keeps the SLAAC
# address as its source.
v6if=$(ip -6 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
if [ -n "$v6if" ]; then
  v6g=$(ip -6 -o addr show dev "$v6if" scope global 2>/dev/null | awk '$4 ~ /\/64$/ { print $4; exit }')
  if [ -n "$v6g" ]; then
    v6a=$(python3 -c 'import ipaddress, sys; print(ipaddress.ip_interface(sys.argv[1]).network[1])' "$v6g")
    grep -q " $v6a/128 " <<<"$(ip -6 -o addr show dev "$v6if")" || { ip -6 addr replace "$v6a/128" dev "$v6if" preferred_lft 0 && log "IPv6 $v6a added"; }
  fi
fi

# --- WireGuard -------------------------------------------------------------------
if put wireguard /etc/wireguard/wg0.conf 0600 root:root; then
  systemctl enable wg-quick@wg0 >/dev/null 2>&1
  systemctl restart wg-quick@wg0
  log "wg0 up"
fi
systemctl is-active --quiet wg-quick@wg0 || systemctl start wg-quick@wg0

# --- etcd ------------------------------------------------------------------------
md etcd-tls > "$tmp/etls"
install -d -m 0755 /etc/etcd-tls
for f in ca.crt:ca:root:root:0644 peer-ca.crt:peer_ca:root:root:0644 \
         member.crt:member_crt:root:etcd:0640 member.key:member_key:root:etcd:0640 \
         server.crt:server_crt:root:etcd:0640 server.key:server_key:root:etcd:0640 \
         client.crt:client_crt:root:postgres:0640 client.key:client_key:root:postgres:0640 \
         gateway.crt:client_crt:root:etcd:0640 gateway.key:client_key:root:etcd:0640; do
  IFS=: read -r file field owner group mode <<<"$f"
  jq -j ".$field // empty" "$tmp/etls" > "$tmp/$file"
  [ -s "$tmp/$file" ] || { err "etcd-tls has no $field: stopping"; exit 1; }
  cmp -s "$tmp/$file" "/etc/etcd-tls/$file" || install -m "$mode" -o "$owner" -g "$group" "$tmp/$file" "/etc/etcd-tls/$file"
done
put etcd-join /usr/local/sbin/etcd-join 0755 root:root || true
# etcd-join before every start: a fresh data dir rejoins the running
# cluster; with no cluster answering it refuses (and systemd retries) unless
# the runtime's etcd_bootstrap allows a new one (README "etcd").
allow_new=0; [ "$(r etcd_bootstrap)" = true ] && allow_new=1
cat > "$tmp/etcd-dropin" <<EOF
[Unit]
StartLimitIntervalSec=0
[Service]
Environment=JOIN_OUT=/etc/default/etcd.join JOIN_GENERATION=$(j etcd_generation) JOIN_ALLOW_NEW=$allow_new
Environment=JOIN_ENDPOINTS=$(j etcd_others)
Environment=ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd-tls/ca.crt ETCDCTL_CERT=/etc/etcd-tls/client.crt ETCDCTL_KEY=/etc/etcd-tls/client.key
EnvironmentFile=/etc/default/etcd
ExecStartPre=+/usr/local/sbin/etcd-join
EnvironmentFile=-/etc/default/etcd.join
Restart=always
RestartSec=10
EOF
unit etcd.service.d/zitadel-ha.conf "$tmp/etcd-dropin" || true
install -d -m 0700 -o etcd -g etcd /var/lib/etcd 2>/dev/null || true
if put etcd /etc/default/etcd 0644 root:root; then
  systemctl unmask etcd.service >/dev/null 2>&1
  systemctl enable etcd.service >/dev/null 2>&1
fi
systemctl is-active --quiet etcd || systemctl start --no-block etcd || true
export ETCDCTL_API=3 ETCDCTL_ENDPOINTS="https://$wg:2379" ETCDCTL_CACERT=/etc/etcd-tls/ca.crt \
  ETCDCTL_CERT=/etc/etcd-tls/client.crt ETCDCTL_KEY=/etc/etcd-tls/client.key ETCDCTL_DIAL_TIMEOUT=5s \
  ETCDCTL_COMMAND_TIMEOUT=15s
# eget <key>: the value, empty when absent; exits the run on an etcd error
# (never mistake "etcd didn't answer" for "not done yet").
eget() {
  local v
  v=$(etcdctl get --print-value-only "$1" 2>"$tmp/eget.err") || { err "etcd: $(tail -1 "$tmp/eget.err"): stopping this run"; exit 1; }
  printf '%s' "$v"
}
eput() { etcdctl put "$1" "$2" >/dev/null; }
etcd_ok=
if etcdctl endpoint health >/dev/null 2>&1; then
  etcd_ok=1
  gen=$(j etcd_generation)
  [ "$(eget /zitadel-ha/etcd-generation)" = "$gen" ] || eput /zitadel-ha/etcd-generation "$gen"
fi
# maint <command...>: under the cluster-wide maintenance lock (reboots and
# ZITADEL rolls, one node at a time). 10 minutes at most, waiting included.
maint() {
  timeout 600 etcdctl lock --ttl=60 /zitadel-ha/maintenance "$@"
}

# --- Docker, TLS, Caddy ------------------------------------------------------------------
cat > "$tmp/daemon" <<'EOF'
{"bridge": "none", "iptables": false, "ip6tables": false, "live-restore": true,
 "no-new-privileges": true, "log-driver": "journald", "log-opts": {"tag": "{{.Name}}"}}
EOF
if ! cmp -s "$tmp/daemon" /etc/docker/daemon.json; then
  install -D -m 0644 "$tmp/daemon" /etc/docker/daemon.json
  systemctl restart docker
fi
install -d -m 0700 /etc/zitadel /var/lib/zitadel/bootstrap
install -d -m 0755 /etc/zitadel/caddy /etc/zitadel/caddy/tls /etc/zitadel/tls
install -d -m 0700 /var/lib/zitadel-acme
install -d -m 0755 /var/lib/zitadel-acme/webroot
install -d -m 0700 /run/zitadel/caddy-admin
put zitadel-env /etc/zitadel/zitadel.env 0600 root:root || true
put login-env /etc/zitadel/login.env 0600 root:root || true
put compose /etc/zitadel/compose.yaml 0600 root:root || true
put caddy /etc/zitadel/caddy/Caddyfile 0644 root:root || true
put caddy-tls /etc/zitadel/caddy-tls.caddy 0644 root:root || true
put caddy-allow /usr/local/sbin/zitadel-caddy-allow 0755 root:root || true
put acme-script /usr/local/sbin/zitadel-acme 0700 root:root || true
put acme /etc/zitadel/acme.json 0600 root:root || true

# The certificate: a static one from the metadata, or this node's own by
# ACME HTTP-01 (zitadel-acme, daily), only once the runtime key allows it.
# Nothing serves HTTPS until one exists: Caddy runs port 80 alone.
if [ -n "$runtime" ]; then
  jq -r '.acme_enabled == true' <<<"$runtime" > "$tmp/acme-enabled"
  cmp -s "$tmp/acme-enabled" /etc/zitadel/acme-enabled || install -m 0644 "$tmp/acme-enabled" /etc/zitadel/acme-enabled
fi
if [ "$(jq -r .mode /etc/zitadel/acme.json)" = static ]; then
  jq -j .crt /etc/zitadel/acme.json > "$tmp/tls.crt"; jq -j .key /etc/zitadel/acme.json > "$tmp/tls.key"
  cmp -s "$tmp/tls.crt" /etc/zitadel/tls/tls.crt || { install -m 0644 "$tmp/tls.crt" /etc/zitadel/tls/tls.crt; install -m 0600 "$tmp/tls.key" /etc/zitadel/tls/tls.key; }
elif [ ! -s /etc/zitadel/tls/tls.crt ]; then
  /usr/local/sbin/zitadel-acme || log "no certificate yet: retrying next run"
fi
# The HTTPS sites go in once there's a certificate for them.
if [ -s /etc/zitadel/tls/tls.crt ] && ! cmp -s /etc/zitadel/caddy-tls.caddy /etc/zitadel/caddy/tls/sites.caddy; then
  install -m 0644 /etc/zitadel/caddy-tls.caddy /etc/zitadel/caddy/tls/sites.caddy
  caddy_reload_wanted=1
fi

# The login UI's token: from the runtime key (never etcd). Before the owner
# has put it there, the node that ran init uses the file init wrote. Here
# only for a node that has none yet; a change on a running node goes canary
# first (below, after the release).
pat=$(r login_pat)
if [ -n "$pat" ] && [ ! -s /var/lib/zitadel/bootstrap/login-client.pat ]; then
  (umask 077; printf '%s' "$pat" > /var/lib/zitadel/bootstrap/login-client.pat)
fi
unset pat

dc() { docker compose --env-file /etc/zitadel/images.env -f /etc/zitadel/compose.yaml "$@"; }
sha_of() { jq -cS . "$1" | sha1sum | cut -c1-40; }
# The releases this node may run: the ones Terraform lists in the runtime
# key (images_allowed: the target and the ones before it). etcd names
# releases too (current, a record's prev), but a release only etcd names is
# never started: write access to etcd must not mean running code here.
: > "$tmp/allowed"
if [ -n "$runtime" ]; then
  jq -c '(.images_allowed // [.images])[]' <<<"$runtime" | while IFS= read -r rel; do
    printf '%s\n' "$rel" | jq -cS . | sha1sum | cut -c1-40
  done > "$tmp/allowed"
fi
allowed() { [ -s "$1" ] && grep -qx "$(sha_of "$1")" "$tmp/allowed"; }
# ensure_images <images.json>: pull what isn't there yet, nothing else.
ensure_images() {
  local img
  for img in $(jq -r '.zitadel, .login, .caddy' "$1"); do
    docker image inspect "$img" >/dev/null 2>&1 && continue
    docker pull -q "$img" >/dev/null 2>"$tmp/pull" || { err "can't pull $img: $(tail -1 "$tmp/pull")"; return 1; }
  done
}
write_env() { jq -r '"ZITADEL_IMAGE=\(.zitadel)\nLOGIN_IMAGE=\(.login)\nCADDY_IMAGE=\(.caddy)"' "$1"; }

# Caddy also carries the plain-HTTP backup repos (TLS to them on loopback,
# for pgBackRest), so it must run before Patroni needs a repo: a replica
# restored from the backups, stanza-create, a full restore. Until a release
# runs here it starts alone, with the release etcd calls current (else the
# runtime's), if Terraform allows it; the release logic below replaces it
# with the wanted one.
if [ "$(docker inspect -f '{{.State.Running}}' zitadel-caddy-1 2>/dev/null)" != true ]; then
  if [ -s "$st/images.json" ]; then
    cp "$st/images.json" "$tmp/shim.json"
  else
    : > "$tmp/shim.json"
    [ -n "$etcd_ok" ] && eget /zitadel-ha/release/current > "$tmp/shim.json"
    allowed "$tmp/shim.json" || jq -c '.images // empty' <<<"$runtime" > "$tmp/shim.json"
  fi
  # The Caddyfile imports the admin allowlist: without it Caddy exits (and
  # Docker restarts it in a loop), so the first one goes in now.
  if [ ! -f /etc/zitadel/caddy/admin-allow.caddy ]; then
    /usr/local/sbin/zitadel-caddy-allow /etc/zitadel-ha/node.json "$st" > "$tmp/allow0"
    install -m 0644 "$tmp/allow0" /etc/zitadel/caddy/admin-allow.caddy
  fi
  if allowed "$tmp/shim.json" && ensure_images "$tmp/shim.json"; then
    [ -s /etc/zitadel/images.env ] || write_env "$tmp/shim.json" > /etc/zitadel/images.env
    dc up -d --no-deps caddy >/dev/null 2>&1 && log "Caddy started" || err "Caddy didn't start"
  fi
elif [ -n "${caddy_reload_wanted:-}" ]; then
  docker exec zitadel-caddy-1 caddy reload --config /etc/caddy/Caddyfile --address unix//run/caddy-admin/admin.sock >/dev/null 2>&1 \
    && log "Caddy reloaded with the HTTPS sites" || err "Caddy reload with the HTTPS sites failed"
fi

# --- Patroni and pgBackRest ----------------------------------------------------------
put patroni-secrets /etc/patroni/secrets.env 0640 root:postgres || true
put pg-bootstrap /usr/local/sbin/zitadel-pg-bootstrap 0755 root:root || true
put pg-restore /usr/local/sbin/zitadel-pg-restore 0755 root:root || true
install -d -m 0750 -o postgres -g postgres /var/spool/pgbackrest /var/lib/pgbackrest
put pgbackrest /etc/pgbackrest/pgbackrest.conf 0640 root:postgres || true
# The scope guard, before every Patroni start:
#  - a data dir from another Patroni scope (db.generation) is never started
#    under this one;
#  - an empty data dir with no cluster in etcd means Patroni would initdb a
#    new, empty database. At db.generation 1 that's right only when no repo
#    holds a backup of this stanza; otherwise the database exists in the
#    backups (etcd was rebuilt, both nodes lost) and starting empty would
#    bury it: refused, bump db.generation to restore (README "Rebuild
#    everything"). etcd not answering, or any repo unavailable, is a refusal
#    too.
cat > "$tmp/scope-guard" <<'GUARD'
#!/bin/bash
set -uo pipefail
n=/etc/zitadel-ha/node.json
scope=$(jq -r .scope "$n") stanza=$(jq -r .stanza "$n")
d=/var/lib/postgresql/17/zitadel f=/var/lib/postgresql/17/zitadel-ha.scope
say() { echo "zitadel-pg-scope-guard: $*"; }
if [ -s "$d/PG_VERSION" ]; then
  if [ -f "$f" ] && [ "$(cat "$f")" != "$scope" ]; then
    say "$d belongs to scope $(cat "$f"), not $scope: refusing to start (README \"Rebuild everything\")"; exit 1
  fi
elif [ "$(jq -r .db_restore "$n")" != true ]; then
  ETCDCTL_ENDPOINTS=$(jq -r .etcd_all "$n")
  export ETCDCTL_API=3 ETCDCTL_ENDPOINTS ETCDCTL_CACERT=/etc/etcd-tls/ca.crt \
    ETCDCTL_CERT=/etc/etcd-tls/client.crt ETCDCTL_KEY=/etc/etcd-tls/client.key ETCDCTL_DIAL_TIMEOUT=5s
  init=$(etcdctl get --print-value-only "/patroni/$scope/initialize") || { say "etcd doesn't answer: not starting with an empty data dir"; exit 1; }
  if [ -z "$init" ]; then
    # Only a missing stanza path (pgBackRest status 1) proves a fresh
    # destination. An unreachable repo might hold our only backup.
    repos=$(jq -er '.repos | select(length > 0) | .[].index' "$n") || exit 1
    for i in $repos; do
      if ! info=$(timeout 30 pgbackrest --stanza="$stanza" --repo="$i" --io-timeout=10 --output=json info 2>/dev/null) ||
         ! jq -e 'length == 1 and (.[0].repo | length == 1) and .[0].repo[0].status.code == 1 and (.[0].backup | length == 0)' <<<"$info" >/dev/null; then
        say "cannot confirm repo$i is fresh for $stanza: refusing initdb. Check connectivity and backups before choosing a restore generation."
        exit 1
      fi
    done
  fi
fi
echo "$scope" > "$f"
GUARD
install -m 0755 "$tmp/scope-guard" /usr/local/sbin/zitadel-pg-scope-guard
# Patroni starts only once etcd reports the cluster version it needs (it
# reads it once, at start: patroni-wait.sh), waiting up to 20 minutes per
# try; its watchdog restarts one that started too early anyway.
put patroni-wait /usr/local/sbin/zitadel-patroni-wait 0755 root:root || true
cat > "$tmp/patroni-unit" <<'EOF'
[Unit]
Description=Patroni (ZITADEL's PostgreSQL)
After=network-online.target wg-quick@wg0.service etcd.service
Wants=network-online.target
StartLimitIntervalSec=0
[Service]
Type=simple
User=postgres
Group=postgres
ExecStartPre=/usr/local/sbin/zitadel-patroni-wait
ExecStartPre=/usr/local/sbin/zitadel-pg-scope-guard
ExecStart=/usr/bin/patroni /etc/patroni/zitadel.yml
ExecReload=/bin/kill -HUP $MAINPID
KillMode=process
TimeoutStartSec=1500
TimeoutStopSec=30
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF
unit patroni-zitadel.service "$tmp/patroni-unit" || true
systemctl is-enabled --quiet patroni-zitadel || systemctl enable patroni-zitadel >/dev/null 2>&1
install -d -m 0700 -o postgres -g postgres /var/lib/postgresql/17
put patroni /etc/patroni/zitadel.yml 0640 root:postgres || true
[ -n "$etcd_ok" ] && { systemctl is-active --quiet patroni-zitadel || systemctl start --no-block patroni-zitadel || true; }

pstate() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://$1:8008/$2"; }
is_leader() { [ "$(pstate "$wg" primary)" = 200 ]; }

# Patroni's on_role_change callback (runs as postgres, must return fast):
# a mark for the backup below.
cat > "$tmp/rc" <<'RC'
#!/bin/sh
# zitadel-role-change <action> <role> <scope>: Patroni callback.
case "$2" in primary|master) touch /var/lib/pgbackrest/role-change ;; esac
exit 0
RC
cmp -s "$tmp/rc" /usr/local/sbin/zitadel-role-change || install -m 0755 "$tmp/rc" /usr/local/sbin/zitadel-role-change

# The stanza, once per pgBackRest config, on the leader. stanza-create
# works on every repo at once; a repo behind this node's TLS shim (Caddy)
# only answers once Caddy runs, further down, so a failure here is retried
# next run and never holds up the rest (bounded; a refused port fails fast).
if is_leader; then
  mark="$st/stanza-$(sha1sum /etc/pgbackrest/pgbackrest.conf | cut -c1-12)"
  if [ ! -f "$mark" ]; then
    if timeout 120 runuser -u postgres -- pgbackrest --stanza="$stanza" --io-timeout=15 stanza-create >"$tmp/sc" 2>&1; then
      touch "$mark"; log "pgbackrest stanza ready"
    else
      err "pgbackrest stanza-create failed, retried next run: $(grep -m1 ERROR "$tmp/sc" || tail -1 "$tmp/sc")"
    fi
  fi
  # Promoted since the last run: a backup now (the nightly one's script and
  # metrics), closing the archive gap a failover can leave.
  if [ -f /var/lib/pgbackrest/role-change ] && [ -f "$mark" ]; then
    if systemctl start --no-block zitadel-backup.service; then
      rm -f /var/lib/pgbackrest/role-change; log "promoted: backup started"
    fi
  fi
fi


# --- The ZITADEL release -------------------------------------------------------------------
# A release is the images triple; its record in etcd is
# /zitadel-ha/release/<sha1 of the triple>, JSON {state, since, fails, prev}:
#   soak    the canary runs it; checked every run for canary_minutes
#   ok      soaked clean: the other node (and any fresh node) takes it
#   failed  3 failed checks in a row: the canary went back to prev, the
#           other node never took it, a fresh node starts prev. Cleared
#           with `etcdctl del /zitadel-ha/release/<sha>` (README "Upgrades").
# Only releases in the runtime key's images_allowed ever start here.
#
# setup (migrations) runs once per zitadel image on the leader, after a
# backup, BEFORE the canary's soak: the schema is shared, so a soak that
# fails leaves the database on the new schema under the old binaries.
# ZITADEL's migrations are additive as a rule, but nothing here proves it:
# that state raises ZitadelSchemaAhead, and the way back is the pre-setup
# backup (README "Upgrades"). A failed setup backs off (10 min doubling, at
# most 6 h).
canary_minutes=$(j canary_minutes)
canary=$(j canary)
peer=$(j peer_wg)
cur_json="$st/images.json"

direct_ready() {
  # A release whose Caddy config doesn't validate never started: what still
  # answers is the one before it.
  [ ! -f "/run/zitadel-invalid-$(sha_of "$cur_json" 2>/dev/null)" ] &&
  curl -sf -o /dev/null --max-time 5 --http2-prior-knowledge "http://127.0.0.1:8080/debug/ready" &&
  curl -sf -o /dev/null --max-time 5 --http2-prior-knowledge -H "Host: $domain" -H "X-Forwarded-Proto: https" \
    "http://127.0.0.1:8080/.well-known/openid-configuration" &&
  curl -sf -o /dev/null --max-time 5 "http://127.0.0.1:3000/ui/v2/login/healthy" &&
  login_ready
}
# The login page from this node's own login UI (it calls the API with the
# login token: a bad token fails here).
login_ready() {
  curl -sf -o /dev/null --max-time 10 -H "Host: $domain" -H "X-Forwarded-Proto: https" \
    "http://127.0.0.1:3000/ui/v2/login/loginname"
}

# The peer serves on its own: Patroni healthy and its Caddy answering from
# its own ZITADEL. Checked under the maintenance lock before this node stops
# serving for a restart: our own automation never takes the last node down.
cat > "$tmp/peer-serving" <<PEER
#!/bin/bash
[ "\$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' http://$peer:8008/health)" = 200 ] || exit 1
up=\$(curl -s -o /dev/null -D - --max-time 10 --connect-to "$domain:443:$peer:8443" "https://$domain/.well-known/openid-configuration" |
  tr -d '\r' | awk -F': ' 'tolower(\$1)=="x-zitadel-upstream"{print \$2}')
[ "\$up" = 127.0.0.1:8080 ]
PEER
chmod 0700 "$tmp/peer-serving"

# restart <script>: run it under the maintenance lock. When this node serves
# now, only while the peer serves too (else it waits for the next run).
# 0: done, 1: the script failed, 2: lock not acquired, 3: peer not serving
# (or still rebooting).
restart() {
  local guard=:
  # Through bash: $tmp can be on a noexec /tmp (it was in the lab, and the
  # guard then failed forever: the canary never took a release).
  direct_ready && guard="/bin/bash $tmp/peer-serving"
  cat > "$tmp/locked" <<LOCKED
#!/bin/bash
# Another node's reboot hold: it isn't back, this one may be all that serves.
etcdctl get --prefix --keys-only /zitadel-ha/maintenance/zz-reboot- | grep -v "/zz-reboot-$name\$" | grep -q . && exit 4
$guard || exit 3
touch "$tmp/locked.in"
exec /bin/bash "$1"
LOCKED
  rm -f "$tmp/locked.in"
  local rc=0
  maint /bin/bash "$tmp/locked" || rc=$?
  if [ ! -f "$tmp/locked.in" ]; then
    case $rc in
      3) err "the peer isn't serving: not restarting this node's ZITADEL while it carries every client (next run)"; return 3 ;;
      4) err "the other node hasn't come back from its reboot (its hold is in etcd): not restarting (next run)"; return 3 ;;
      *) err "maintenance lock not acquired: trying again next run"; return 2 ;;
    esac
  fi
  [ "$rc" = 0 ] || return 1
}

# start <images.json>: run that triple here; returns once it answers (or 5
# minutes pass: failure). Caddy's config is checked once per boot before
# anything starts: a broken one keeps the release from starting.
start() {
  allowed "$1" || { err "release $(sha_of "$1" | cut -c1-12) isn't in the runtime key's images_allowed: not starting it"; touch "$tmp/refused"; return 1; }
  ensure_images "$1" || return 1
  local vmark
  vmark="/run/zitadel-caddy-valid-$(jq -r .caddy "$1" | sha1sum | cut -c1-12)"
  if [ ! -f "$vmark" ]; then
    if docker run --rm --network none -v /etc/zitadel/caddy:/etc/caddy:ro -v /etc/zitadel/tls:/tls:ro \
         "$(jq -r .caddy "$1")" caddy validate --config /etc/caddy/Caddyfile >"$tmp/cv" 2>&1; then
      touch "$vmark"
    else
      err "Caddy's config doesn't validate with release $(sha_of "$1" | cut -c1-12): not starting it ($(tail -1 "$tmp/cv"))"
      touch "/run/zitadel-invalid-$(sha_of "$1")"
      # On the canary a release that can't start counts as running and
      # failing: its soak fails it and goes back. Elsewhere it never ran.
      [ "$canary" = true ] && cp "$1" "$cur_json"
      return 1
    fi
  fi
  write_env "$1" > "$tmp/images.env"
  cat > "$tmp/start" <<START
#!/bin/bash
install -m 0600 "$tmp/images.env" /etc/zitadel/images.env
cp "$1" "$cur_json.new" && mv "$cur_json.new" "$cur_json"
docker compose --env-file /etc/zitadel/images.env -f /etc/zitadel/compose.yaml up -d --remove-orphans zitadel login caddy
for _ in \$(seq 1 60); do
  curl -sf -o /dev/null --http2-prior-knowledge http://127.0.0.1:8080/debug/ready &&
  curl -sf -o /dev/null http://127.0.0.1:3000/ui/v2/login/healthy && exit 0
  sleep 5
done
exit 1
START
  restart "$tmp/start"
}

# record <state> <fails> <prev file> [since]: the release's record.
record() {
  local prev=null
  [ -s "$3" ] && prev=$(jq -c . "$3")
  eput "/zitadel-ha/release/$tsha" "$(jq -cn --arg s "$1" --argjson f "$2" --argjson p "$prev" --argjson since "${4:-$(date +%s)}" \
    '{state: $s, since: $since, fails: $f, prev: $p}')"
}
state_of() { eget "/zitadel-ha/release/$1" | jq -r '.state // empty' 2>/dev/null || true; }

if [ -n "$runtime" ] && [ -n "$etcd_ok" ] && [ -s /etc/zitadel/tls/tls.crt ]; then
  jq -c .images <<<"$runtime" > "$tmp/target.json"
  tsha=$(sha_of "$tmp/target.json")
  zsha=$(jq -r .zitadel "$tmp/target.json" | sha1sum | cut -c1-40)
  rel=$(eget "/zitadel-ha/release/$tsha"); rel=${rel:-null}
  state=$(jq -r '.state // empty' <<<"$rel")
  # The last release that passed its canary: what a fresh node falls back
  # to, and the canary's way back.
  eget /zitadel-ha/release/current > "$tmp/current.json"
  # The way back from this release: its record's prev, else current (if it
  # isn't this one), else what ran here before the canary took it.
  jq -c '.prev // empty' <<<"$rel" > "$tmp/prev.json"
  [ -s "$tmp/prev.json" ] || { [ -s "$tmp/current.json" ] && [ "$(sha_of "$tmp/current.json")" != "$tsha" ] && cp "$tmp/current.json" "$tmp/prev.json"; } || true
  [ -s "$tmp/prev.json" ] || { [ -s "$st/before-canary.json" ] && cp "$st/before-canary.json" "$tmp/prev.json"; } || true

  /usr/local/sbin/zitadel-caddy-allow /etc/zitadel-ha/node.json "$st" > "$tmp/allow"
  [ -f /etc/zitadel/caddy/admin-allow.caddy ] || install -m 0644 "$tmp/allow" /etc/zitadel/caddy/admin-allow.caddy

  # Schema: init once (unless the database already has one: a restore),
  # setup once per zitadel image, both on the leader.
  if is_leader && [ "$state" != failed ] && allowed "$tmp/target.json"; then
    if [ -z "$(eget /zitadel-ha/init)" ]; then
      has_schema=$(runuser -u postgres -- psql -X -At -d zitadel -c "select to_regclass('eventstore.events2') is not null" 2>/dev/null || echo f)
      ensure_images "$tmp/target.json"
      write_env "$tmp/target.json" > /etc/zitadel/images.env
      if [ "$has_schema" = t ] || dc run --rm -T zitadel-init; then
        runuser -u postgres -- psql -X -q -v ON_ERROR_STOP=1 -d zitadel <<'SQL'
grant connect on database zitadel to zitadel_audit;
grant usage on schema eventstore to zitadel_audit;
grant select on eventstore.events2 to zitadel_audit;
SQL
        eput /zitadel-ha/init "$(date -u +%FT%TZ) $name"
        log "zitadel init done"
      fi
    fi
    if [ -n "$(eget /zitadel-ha/init)" ] && [ -z "$(eget "/zitadel-ha/setup/$zsha")" ]; then
      fail=$(eget "/zitadel-ha/setup-failed/$zsha"); n=0 at=0
      [ -n "$fail" ] && { n=${fail%% *}; at=${fail#* }; }
      wait_s=0
      if [ "$n" -gt 0 ]; then wait_s=$(( 600 << (n > 6 ? 6 : n - 1) )); [ "$wait_s" -gt 21600 ] && wait_s=21600; fi
      if [ $(( $(date +%s) - at )) -ge "$wait_s" ]; then
        backup_ok=1
        if [ -n "$(etcdctl get --prefix --keys-only /zitadel-ha/setup/)" ]; then
          # Before migrations: a differential backup to the first repo that
          # takes one (setup can't be undone; this is the way back).
          backup_ok=
          for i in $(jq -r '.repos[].index' /etc/zitadel-ha/node.json); do
            if runuser -u postgres -- pgbackrest --stanza="$stanza" --repo="$i" --type=diff backup >/dev/null 2>"$tmp/bk"; then
              backup_ok=1; log "pre-setup backup to repo$i done"
              eput "/zitadel-ha/pre-setup-backup/$zsha" "$(date -u +%FT%TZ) repo$i $(runuser -u postgres -- pgbackrest --stanza="$stanza" --repo="$i" --output=json info | jq -r '.[0].backup[-1].label')"
              break
            fi
            err "pre-setup backup to repo$i failed: $(tail -1 "$tmp/bk")"
          done
        fi
        ensure_images "$tmp/target.json"
        write_env "$tmp/target.json" > "$tmp/setup.env"
        if [ -n "$backup_ok" ] && docker compose --env-file "$tmp/setup.env" -f /etc/zitadel/compose.yaml run --rm -T zitadel-setup; then
          eput "/zitadel-ha/setup/$zsha" "$(date -u +%FT%TZ) $name $(jq -r .zitadel "$tmp/target.json")"
          etcdctl del "/zitadel-ha/setup-failed/$zsha" >/dev/null
          log "zitadel setup done for $(jq -r .zitadel "$tmp/target.json")"
        else
          eput "/zitadel-ha/setup-failed/$zsha" "$(( n + 1 )) $(date +%s)"
          err "zitadel setup failed (attempt $(( n + 1 ))): backing off"
        fi
      fi
    fi
  fi

  setup_done=$(eget "/zitadel-ha/setup/$zsha")
  csha=; [ -s "$cur_json" ] && csha=$(sha_of "$cur_json")
  running=$(docker inspect -f '{{.State.Running}}' zitadel-zitadel-1 2>/dev/null || echo false)

  if [ "$running" != true ]; then
    # Nothing running (a fresh or rebooted node).
    if [ "$state" = failed ]; then
      if [ -s "$tmp/prev.json" ]; then start "$tmp/prev.json" && log "started the previous release (release $tsha failed its canary)"; fi
    elif [ -n "$setup_done" ] && [ "$state" = ok ]; then
      start "$tmp/target.json" && log "started release $tsha"
    elif [ -n "$setup_done" ] && [ "$canary" = true ]; then
      # A rebuilt canary starts its soak over: the time before it was
      # rebuilt says nothing about this node.
      if [ -z "$state" ]; then record soak 0 "$tmp/current.json"
      elif [ "$state" = soak ]; then record soak 0 "$tmp/prev.json"; fi
      start "$tmp/target.json" && log "canary: started release $tsha, soaking"
    elif [ -s "$tmp/current.json" ]; then
      start "$tmp/current.json" && log "started the current release while $tsha soaks on the canary"
    elif [ -n "$setup_done" ] && [ -z "$state" ]; then
      start "$tmp/target.json" && log "started release $tsha"
    fi
  elif [ "$state" = failed ]; then
    # Still on the failed release, or back on one that doesn't answer: the
    # way back again, every run until it answers.
    if [ "$csha" = "$tsha" ] || ! direct_ready; then
      if [ -s "$tmp/prev.json" ]; then
        start "$tmp/prev.json" && log "back on the previous release (release $tsha failed its canary)" ||
          err "release $tsha failed its canary and the previous one doesn't answer either: retrying next run"
      else
        err "release $tsha failed its canary and there's no previous release to go back to"
      fi
    elif [ "$(date +%M)" = 00 ]; then
      log "holding the previous release: $tsha failed its canary"
    fi
  elif [ "$csha" != "$tsha" ] && [ -n "$setup_done" ]; then
    if [ "$canary" = true ]; then
      case "$state" in
        ok) start "$tmp/target.json" && log "release $tsha running" ;;
        *)
          # The way back is what runs here if it passed its own canary,
          # else the cluster's current.
          if [ "$(state_of "$csha")" = ok ]; then cp "$cur_json" "$tmp/back.json"; else cp "$tmp/current.json" "$tmp/back.json"; fi
          record soak 0 "$tmp/back.json"
          cp "$cur_json" "$st/before-canary.json"
          start "$tmp/target.json" && log "canary: release $tsha running here, soaking $canary_minutes minutes" \
            || err "canary: release $tsha not healthy right after the roll (the soak counts it)" ;;
      esac
    elif [ "$state" = ok ]; then
      start "$tmp/target.json" && log "release $tsha running (the canary passed)" || err "release $tsha not healthy after the roll"
    fi
  fi

  # The canary's soak: three failed checks in a row and it goes back.
  rel=$(eget "/zitadel-ha/release/$tsha"); rel=${rel:-null}
  if [ "$canary" = true ] && [ "$(jq -r '.state // empty' <<<"$rel")" = soak ] && [ -s "$cur_json" ] && [ "$(sha_of "$cur_json")" = "$tsha" ]; then
    since=$(jq -r .since <<<"$rel") fails=$(jq -r .fails <<<"$rel")
    jq -c '.prev // empty' <<<"$rel" > "$tmp/rprev.json"
    if direct_ready; then
      if [ $(( $(date +%s) - since )) -ge $(( canary_minutes * 60 )) ]; then
        record ok 0 "$tmp/rprev.json" "$since"
        eput /zitadel-ha/release/current "$(cat "$cur_json")"
        log "canary: release $tsha healthy for $canary_minutes minutes, the other node follows"
      elif [ "$fails" != 0 ]; then
        record soak 0 "$tmp/rprev.json" "$since"
      fi
    else
      fails=$((fails + 1))
      if [ "$fails" -ge 3 ]; then
        record failed "$fails" "$tmp/rprev.json" "$since"
        err "canary: release $tsha failed 3 checks in a row: going back"
        if [ -s "$tmp/prev.json" ]; then
          start "$tmp/prev.json" && log "canary: back on the previous release" || err "canary: the previous release isn't healthy either: retrying every run"
        fi
      else
        record soak "$fails" "$tmp/rprev.json" "$since"; err "canary: check failed ($fails/3)"
      fi
    fi
  fi
  # The first release of a new cluster has nothing to compare with: it's
  # current as soon as it answers here, no soak.
  csha=; [ -s "$cur_json" ] && csha=$(sha_of "$cur_json")
  if [ ! -s "$tmp/current.json" ] && [ "$csha" = "$tsha" ] && direct_ready; then
    record ok 0 /dev/null
    eput /zitadel-ha/release/current "$(cat "$cur_json")"
    log "release $tsha is the cluster's first: current"
  fi

  # The login UI's token changed in the runtime key: the canary restarts its
  # login UI with it first and checks a login page; the other node follows
  # once that worked (/zitadel-ha/login-pat/<sha256>). A token that doesn't
  # work goes back to the old one on the canary, and the other node never
  # takes it.
  psha=$(r login_pat_sha256)
  pat=$(r login_pat)
  pfile=/var/lib/zitadel/bootstrap/login-client.pat
  if [ -n "$pat" ] && [ -n "$psha" ]; then
    printf '%s' "$pat" > "$tmp/pat"
    if [ ! -s "$pfile" ] || [ "$(docker inspect -f '{{.State.Running}}' zitadel-login-1 2>/dev/null)" != true ]; then
      cmp -s "$tmp/pat" "$pfile" || install -m 0600 "$tmp/pat" "$pfile"
    # init writes the file with a trailing newline, the runtime key has
    # none: the same token, not a change to roll.
    elif [ "$(cat "$tmp/pat")" != "$(cat "$pfile")" ]; then
      pstate=$(eget "/zitadel-ha/login-pat/$psha")
      if [ "$canary" = true ] || [ "$pstate" = ok ]; then
        if [ "$pstate" = failed ]; then
          [ "$(date +%M)" = 00 ] && err "the login token in the runtime key failed on the canary: keeping the old one"
        else
          cp "$pfile" "$st/login-pat.old"
          cat > "$tmp/patswap" <<PAT
#!/bin/bash
install -m 0600 "$tmp/pat" "$pfile"
docker compose --env-file /etc/zitadel/images.env -f /etc/zitadel/compose.yaml up -d --no-deps --force-recreate login
for _ in \$(seq 1 24); do
  curl -sf -o /dev/null --max-time 10 -H "Host: $domain" -H "X-Forwarded-Proto: https" http://127.0.0.1:3000/ui/v2/login/loginname && exit 0
  sleep 5
done
exit 1
PAT
          if restart "$tmp/patswap"; then
            [ "$canary" = true ] && eput "/zitadel-ha/login-pat/$psha" ok
            log "login UI restarted with the new token"
          elif [ -f "$tmp/locked.in" ]; then
            err "the login UI doesn't work with the new token: back to the old one"
            install -m 0600 "$st/login-pat.old" "$pfile"
            docker compose --env-file /etc/zitadel/images.env -f /etc/zitadel/compose.yaml up -d --no-deps --force-recreate login >/dev/null 2>&1 || true
            [ "$canary" = true ] && eput "/zitadel-ha/login-pat/$psha" failed
          fi
        fi
      fi
    fi
  fi
  unset pat

  # Every release a node here may start, and the lego image: what the image
  # prune keeps.
  { jq -r '(.images_allowed // [.images])[] | .zitadel, .login, .caddy' <<<"$runtime"
    [ -s "$cur_json" ] && jq -r '.zitadel, .login, .caddy' "$cur_json"
    jq -r '.lego_image // empty' /etc/zitadel/acme.json
  } | sort -u > "$st/keep-images"

  # The maintenance hold this node left before a reboot (zitadel-reboot-gate):
  # released once it serves again, not on a timer that could run out while
  # it boots.
  if [ -n "$(eget "/zitadel-ha/maintenance/zz-reboot-$name")" ] && direct_ready && [ "$(pstate "$wg" health)" = 200 ]; then
    etcdctl del "/zitadel-ha/maintenance/zz-reboot-$name" >/dev/null && log "back from the reboot: maintenance hold released"
  fi

  # The admin allowlist (DNS names resolved now): checked by Caddy before it
  # is reloaded; a bad one keeps the last good.
  if docker inspect zitadel-caddy-1 >/dev/null 2>&1 && ! cmp -s "$tmp/allow" /etc/zitadel/caddy/admin-allow.caddy; then
    cp /etc/zitadel/caddy/admin-allow.caddy "$tmp/allow.good"
    install -m 0644 "$tmp/allow" /etc/zitadel/caddy/admin-allow.caddy
    if docker exec zitadel-caddy-1 caddy validate --config /etc/caddy/Caddyfile >"$tmp/cv" 2>&1 &&
       docker exec zitadel-caddy-1 caddy reload --config /etc/caddy/Caddyfile --address unix//run/caddy-admin/admin.sock >"$tmp/cr" 2>&1; then
      log "admin allowlist updated"
    else
      install -m 0644 "$tmp/allow.good" /etc/zitadel/caddy/admin-allow.caddy
      log "admin allowlist rejected by Caddy, kept the last good: $(tail -1 "$tmp/cv")"
    fi
  fi
fi

# --- Helpers: guard, backups, metrics, reboot gate, audit, ACME --------------------------
for s in zitadel-guard zitadel-backup zitadel-metrics; do
  put "$s" "/usr/local/sbin/$s" 0700 root:root || true
done
put reboot-gate /usr/local/sbin/zitadel-reboot-gate 0700 root:root || true
printf '[Unit]\nDescription=Stop taking clients while this node cannot serve them\nAfter=docker.service\n[Service]\nExecStart=/usr/local/sbin/zitadel-guard\nRestart=always\nRestartSec=5\n[Install]\nWantedBy=multi-user.target\n' > "$tmp/guard"
unit zitadel-guard.service "$tmp/guard" || true
systemctl is-enabled --quiet zitadel-guard || systemctl enable zitadel-guard >/dev/null 2>&1
systemctl is-active --quiet zitadel-guard || systemctl start zitadel-guard

# The drain, on every clean shutdown (a roll's replace, a reboot, a stop):
# Caddy goes first, so clients get a refused connection here and use the
# other address; then, if this node leads, a switchover to the peer while
# both still run, so ZITADEL's writes move in about a second instead of
# waiting for the leader key to expire. Ordered after Docker and Patroni,
# so systemd runs its stop before theirs; after WireGuard and etcd too: the
# lab showed a draining node's Caddy answering 503 once while its WireGuard
# (the route to the peer's ZITADEL) went down in parallel.
cat > "$tmp/drain" <<'DRAIN'
#!/bin/bash
# zitadel-drain: ExecStop of zitadel-drain.service.
n=/etc/zitadel-ha/node.json
name=$(jq -r .name "$n") self=$(jq -r .wg "$n") peer=$(jq -r .peer_wg "$n") peer_name=$(jq -r .peer_name "$n")
. /etc/patroni/secrets.env
code() { curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$1"; }
docker stop -t 10 zitadel-caddy-1 >/dev/null 2>&1
if [ "$(code "http://$self:8008/primary")" = 200 ] && [ "$(code "http://$peer:8008/health")" = 200 ]; then
  printf 'user = "patroni:%s"\n' "$PATRONI_REST" | curl -s --max-time 30 -K - -X POST "http://$self:8008/switchover" \
    -H 'Content-Type: application/json' -d "{\"leader\": \"$name\", \"candidate\": \"$peer_name\"}" >/dev/null
  for _ in $(seq 1 30); do [ "$(code "http://$peer:8008/primary")" = 200 ] && break; sleep 1; done
fi
exit 0
DRAIN
cmp -s "$tmp/drain" /usr/local/sbin/zitadel-drain || install -m 0700 "$tmp/drain" /usr/local/sbin/zitadel-drain
printf '[Unit]\nDescription=Hand clients and the database to the other node before this one stops\nAfter=docker.service patroni-zitadel.service etcd.service wg-quick@wg0.service network-online.target\nWants=network-online.target\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\nExecStop=/usr/local/sbin/zitadel-drain\nTimeoutStopSec=60\n[Install]\nWantedBy=multi-user.target\n' > "$tmp/drain.s"
unit zitadel-drain.service "$tmp/drain.s" || true
systemctl is-enabled --quiet zitadel-drain || systemctl enable zitadel-drain >/dev/null 2>&1
systemctl is-active --quiet zitadel-drain || systemctl start zitadel-drain

timer() { # name, description, OnCalendar, command
  printf '[Unit]\nDescription=%s\n[Service]\nType=oneshot\nExecStart=%s\n' "$2" "$4" > "$tmp/$1.s"
  printf '[Unit]\nDescription=%s\n[Timer]\nOnCalendar=%s\nRandomizedDelaySec=2m\nPersistent=true\n[Install]\nWantedBy=timers.target\n' "$2" "$3" > "$tmp/$1.t"
  unit "$1.service" "$tmp/$1.s" || true
  unit "$1.timer" "$tmp/$1.t" || true
  systemctl is-enabled --quiet "$1.timer" || systemctl enable --now "$1.timer" >/dev/null 2>&1
}
timer zitadel-backup "ZITADEL backups (leader only)" "*-*-* 02:15" /usr/local/sbin/zitadel-backup
# etcd defragmentation, weekly: auto-compaction frees space inside the
# database file, only a defrag gives it back (the quota counts the file).
# One member at a time, each only while the cluster is healthy, under the
# maintenance lock; the canary also does the members outside this module.
cat > "$tmp/defrag" <<'DEFRAG'
#!/bin/bash
# zitadel-etcd-defrag: defragments this node's etcd members list, one by one.
set -uo pipefail
n=/etc/zitadel-ha/node.json
export ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd-tls/ca.crt ETCDCTL_CERT=/etc/etcd-tls/client.crt ETCDCTL_KEY=/etc/etcd-tls/client.key
all=$(jq -r .etcd_all "$n")
rc=0
for u in $(jq -r .etcd_defrag "$n" | tr ',' ' '); do
  if ! ETCDCTL_ENDPOINTS=$all etcdctl endpoint health --cluster >/dev/null 2>&1; then
    echo "zitadel-etcd-defrag: the cluster isn't fully healthy: skipping $u" >&2; rc=1; continue
  fi
  held=$(ETCDCTL_ENDPOINTS=$all etcdctl get --prefix --keys-only /zitadel-ha/maintenance/zz-reboot- 2>/dev/null) || held=unknown
  if [ -n "$held" ]; then
    echo "zitadel-etcd-defrag: a node hasn't come back from its reboot: skipping $u" >&2; rc=1; continue
  fi
  # The member and the timeout go by environment: etcdctl lock reads a
  # --flag after the command as its own and refuses to run.
  if out=$(ETCDCTL_ENDPOINTS=$all timeout 600 etcdctl lock --ttl=60 /zitadel-ha/maintenance \
       env ETCDCTL_ENDPOINTS="$u" ETCDCTL_COMMAND_TIMEOUT=60s etcdctl defrag 2>&1); then
    echo "zitadel-etcd-defrag: $u defragmented"
  else
    echo "zitadel-etcd-defrag: $u: defrag failed or the maintenance lock is busy: $(tail -n 1 <<<"$out" | cut -c1-300)" >&2; rc=1
  fi
done
exit $rc
DEFRAG
cmp -s "$tmp/defrag" /usr/local/sbin/zitadel-etcd-defrag || install -m 0700 "$tmp/defrag" /usr/local/sbin/zitadel-etcd-defrag
if [ "$(j canary)" = true ]; then dd="Sun 03:40"; else dd="Wed 03:40"; fi
timer zitadel-etcd-defrag "Defragment etcd (one member at a time)" "$dd" /usr/local/sbin/zitadel-etcd-defrag
timer zitadel-metrics "zitadel-ha metrics for node exporter" "*:0/5" /usr/local/sbin/zitadel-metrics
timer zitadel-patroni-watchdog "Restart a Patroni that reads etcd with the wrong API version" "*:*:00" "/usr/local/sbin/zitadel-patroni-wait --watchdog"
timer zitadel-reboot-gate "Reboot for updates when the other node can carry ZITADEL" "$(j reboot_days) 04:30" /usr/local/sbin/zitadel-reboot-gate
[ "$(jq -r .mode /etc/zitadel/acme.json)" = static ] || timer zitadel-acme "Renew this node's certificate (HTTP-01)" "*-*-* 05:20" /usr/local/sbin/zitadel-acme

echo "ARGS=\"--web.listen-address=$wg:9100 --collector.textfile.directory=$textfile\"" > "$tmp/ne"
if ! cmp -s "$tmp/ne" /etc/default/prometheus-node-exporter; then
  install -m 0644 "$tmp/ne" /etc/default/prometheus-node-exporter
  systemctl restart prometheus-node-exporter
fi
# OS update state: Debian's apt collector (apt_info.py, every 15 minutes,
# written whole through sponge into the textfile dir above, which is the
# package's own path): apt_upgrades_pending by origin, and
# node_reboot_required from /run/reboot-required, the flag the reboot gate
# reads. The same collector and metric names as a Debian Proxmox host, so a
# monitoring stack reads every Debian machine one way. The package's other
# collectors (NVMe, SMART, IPMI, Mellanox) have no hardware here: masked, so
# they can't fail every 15 minutes.
for c in nvme smartmon ipmitool-sensor mellanox-hca-temp; do
  [ "$(systemctl is-enabled "prometheus-node-exporter-$c.timer" 2>/dev/null)" = masked ] ||
    systemctl mask --now "prometheus-node-exporter-$c.timer" >/dev/null 2>&1 || true
done
systemctl is-enabled --quiet prometheus-node-exporter-apt.timer || systemctl enable --now prometheus-node-exporter-apt.timer >/dev/null 2>&1 || true

put audit-script /usr/local/sbin/zitadel-audit 0755 root:root || true
put audit-env /etc/zitadel/audit.env 0600 root:root || true
cat > "$tmp/aunit" <<EOF
[Unit]
Description=ZITADEL security events to the journal
After=patroni-zitadel.service
[Service]
EnvironmentFile=/etc/zitadel/audit.env
Environment=ZITADEL_AUDIT_SELF=$wg
ExecStart=/usr/local/sbin/zitadel-audit
SyslogIdentifier=zitadel-audit
DynamicUser=yes
Restart=always
RestartSec=30
[Install]
WantedBy=multi-user.target
EOF
unit zitadel-audit.service "$tmp/aunit" || true
if [ "$(j audit_enabled)" = true ]; then
  systemctl is-enabled --quiet zitadel-audit || systemctl enable zitadel-audit >/dev/null 2>&1
  systemctl is-active --quiet zitadel-audit || systemctl start zitadel-audit
fi

# --- Vector (optional) -------------------------------------------------------------------
# Its .deb into this run's temp dir (removed on exit); a failed download is
# logged and retried next run, never a failed run.
if [ "$(j logs_enabled)" = true ]; then
  vv=$(j vector.version) vs=$(j vector.sha256)
  if ! grep -q "^vector $vv " <<<"$(vector --version 2>/dev/null)"; then
    if curl -fsSL -o "$tmp/vector.deb" "https://github.com/vectordotdev/vector/releases/download/v$vv/vector_$vv-1_amd64.deb" &&
       echo "$vs  $tmp/vector.deb" | sha256sum -c --quiet - && dpkg --force-confold -i "$tmp/vector.deb" >/dev/null; then
      log "vector $vv installed"
    else
      err "vector $vv not installed: retrying next run"
    fi
  fi
  if command -v vector >/dev/null; then
    printf '[Service]\nUser=root\nGroup=root\n' > "$tmp/vroot"
    unit vector.service.d/root.conf "$tmp/vroot" || true
    put vector /etc/vector/vector.yaml 0600 root:root || true
    put logs-password /etc/vector/secrets/password 0600 root:root || true
    systemctl is-enabled --quiet vector || systemctl enable vector >/dev/null 2>&1
    systemctl is-active --quiet vector || systemctl start vector || true
  fi
fi

# --- Per-run metrics: WireGuard handshakes, config hash, release ----------------------------
{
  echo "# HELP zitadel_ha_wg_peer_last_handshake_seconds Last WireGuard handshake per peer (0: never)."
  echo "# TYPE zitadel_ha_wg_peer_last_handshake_seconds gauge"
  wg show wg0 latest-handshakes 2>/dev/null | while read -r key ts; do
    peer=$(jq -r --arg k "$key" '.wg_peers[$k] // "unknown"' <<<"$node")
    echo "zitadel_ha_wg_peer_last_handshake_seconds{peer=\"$peer\"} $ts"
  done
  booted=$(md config-hash 2>/dev/null || true) desired=$(r desired_config_hash)
  echo "# HELP zitadel_ha_config_current 1 when this node booted with the configuration Terraform wants now."
  echo "# TYPE zitadel_ha_config_current gauge"
  if [ -n "$desired" ]; then
    echo "zitadel_ha_config_current{booted=\"${booted:0:12}\",desired=\"${desired:0:12}\"} $([ "$booted" = "$desired" ] && echo 1 || echo 0)"
  fi
  if [ -n "${tsha:-}" ]; then
    echo "# HELP zitadel_ha_release_state The wanted release's canary state here (1 on the current state)."
    echo "# TYPE zitadel_ha_release_state gauge"
    s=$(jq -r '.state // "none"' <<<"$(etcdctl get --print-value-only "/zitadel-ha/release/$tsha" 2>/dev/null || echo '{}')" 2>/dev/null || echo unknown)
    echo "zitadel_ha_release_state{release=\"${tsha:0:12}\",state=\"${s:-none}\"} 1"
    # setup ran for a release whose canary then failed: the shared schema is
    # ahead of the binaries that run (README "Upgrades").
    ahead=0
    if [ "${state:-}" = failed ] && [ -n "$(etcdctl get --print-value-only "/zitadel-ha/setup/$zsha" 2>/dev/null)" ] &&
       [ -s "$cur_json" ] && [ "$(jq -r .zitadel "$cur_json")" != "$(jq -r .zitadel "$tmp/target.json")" ]; then ahead=1; fi
    echo "# HELP zitadel_ha_schema_ahead 1 when setup ran for a release this node doesn't run because its canary failed."
    echo "# TYPE zitadel_ha_schema_ahead gauge"
    echo "zitadel_ha_schema_ahead $ahead"
    echo "zitadel_ha_release_running{release=\"$( [ -s "$cur_json" ] && sha_of "$cur_json" | cut -c1-12 )\"} $([ -s "$cur_json" ] && [ "$(sha_of "$cur_json")" = "$tsha" ] && echo 1 || echo 0)"
  fi
  # Maintenance holds left by a reboot (zitadel-reboot-gate): released by the
  # node once it serves again; one that stays means a node that didn't.
  if [ -n "$etcd_ok" ]; then
    echo "# HELP zitadel_ha_maintenance_hold_seconds Age of each reboot hold on the maintenance lock."
    echo "# TYPE zitadel_ha_maintenance_hold_seconds gauge"
    etcdctl get --prefix /zitadel-ha/maintenance/zz-reboot- 2>/dev/null | paste - - | while read -r k v; do
      echo "zitadel_ha_maintenance_hold_seconds{holder=\"${k##*/zz-reboot-}\"} $(( $(date +%s) - ${v%% *} ))"
    done
  fi
  echo "# HELP zitadel_ha_release_refused 1 when this run refused to start a release the runtime key doesn't allow (a rollback to a release no longer in images_previous, or one only etcd names)."
  echo "# TYPE zitadel_ha_release_refused gauge"
  echo "zitadel_ha_release_refused $([ -f "$tmp/refused" ] && echo 1 || echo 0)"
} > "$tmp/run.prom" && install -m 0644 "$tmp/run.prom" "$textfile/zitadel_run.prom"

systemctl is-enabled --quiet unattended-upgrades || systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
