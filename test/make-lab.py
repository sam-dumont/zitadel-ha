#!/usr/bin/env python3
"""Writes the test lab: out/md/<address>/ (each node's metadata, the boot
keys and the runtime key, as the render step made them) and
out/compose.lab.yaml: the metadata server, two systemd nodes that boot the
way a Scaleway instance does (cloud-init's zitadel-sync units, then the
module's own scripts), a witness behind its own WireGuard, Garage behind an
HTTPS front and Garage plain, and two clients (one inside the admin
allowlist, one outside). Run by run.sh; `make-lab.py md` only refreshes the
metadata."""
import base64, gzip, json, os, shutil, sys, yaml

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "out")
NET, WG = "192.0.2", "10.77.0"
NODES = {"a": f"{NET}.11", "b": f"{NET}.12"}
GARAGE = "dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013"
ETCD = "quay.io/coreos/etcd:v3.5.36@sha256:f3c241cc04cc5bf88c5ded7a6d8dbab12de3783bbe0f699ece745feb5ad8e336"
BUSYBOX = "docker.io/library/busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478"
CURL = "docker.io/curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40"
NODE_IMAGE = "zitadel-ha-test-node"


def w(path, content, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(content)
    os.chmod(path, mode)


def md():
    """out/node-<id>/* (the render) -> out/md/<address>/ (what the metadata
    server answers that node)."""
    for n, ip in NODES.items():
        src, dst = os.path.join(OUT, f"node-{n}"), os.path.join(OUT, "md", ip)
        os.makedirs(dst, exist_ok=True)
        # A key the render no longer makes must not linger in the metadata.
        for f in set(os.listdir(dst)) - set(os.listdir(src)):
            os.remove(os.path.join(dst, f))
        for f in os.listdir(src):
            tmp = os.path.join(dst, f".{f}")
            shutil.copyfile(os.path.join(src, f), tmp)
            os.replace(tmp, os.path.join(dst, f))


def boot(n, name):
    """A boot file, unpacked from its group the way the node does."""
    for g in ("boot-config", "boot-scripts", "boot-secrets"):
        files = json.loads(gzip.decompress(base64.b64decode(open(os.path.join(OUT, f"node-{n}", g)).read())))
        if name in files:
            return files[name]
    raise KeyError(name)


md()
if sys.argv[1:] == ["md"]:
    sys.exit(0)

# cloud-init's files, as a Scaleway node gets them from the rendered
# cloud-init (only write_files: the lab image already has the packages).
ci = yaml.safe_load(open(os.path.join(OUT, "node-a", "cloud-init")).read() if os.path.exists(os.path.join(OUT, "node-a", "cloud-init")) else "{}")
assert ci, "no rendered cloud-init (out/node-a/cloud-init)"
for f in ci["write_files"]:
    w(os.path.join(OUT, "lab", "cloud-init", os.path.basename(f["path"])), f["content"], 0o755)
# The lab's seams: the metadata URL and the test CA.
w(os.path.join(OUT, "lab", "lab-setup.sh"), f"""#!/bin/bash
# Lab-only first boot (cloud-init's part on Scaleway): the test CA, the
# zitadel-sync units, the metadata server's address.
set -euo pipefail
# Docker's embedded resolver (127.0.0.11) lives on NAT rules the node's
# own nftables ruleset replaces: resolve directly, as on Scaleway.
umount /etc/resolv.conf 2>/dev/null || true
echo 'nameserver 9.9.9.9' > /etc/resolv.conf
cp /lab/pki/web-ca.crt /usr/local/share/ca-certificates/lab-web-ca.crt && update-ca-certificates >/dev/null 2>&1
install -m 0700 /lab/cloud-init/zitadel-sync /usr/local/sbin/zitadel-sync
install -m 0644 /lab/cloud-init/zitadel-sync.service /lab/cloud-init/zitadel-sync.timer /etc/systemd/system/
install -d /etc/systemd/system/zitadel-sync.service.d
printf '[Service]\\nEnvironment=ZITADEL_HA_MD_URL=http://{NET}.5/user_data\\n' > /etc/systemd/system/zitadel-sync.service.d/lab.conf
systemctl daemon-reload
systemctl enable --now zitadel-sync.timer
""", 0o755)

s = json.load(open(os.path.join(OUT, "secrets.json")))
services, volumes = {}, {}
for n, ip in NODES.items():
    services[f"node-{n}"] = {
        "image": NODE_IMAGE,
        "hostname": f"zitadel-{n}",
        "privileged": True,
        "cgroup": "private",
        "sysctls": {"net.ipv4.ip_unprivileged_port_start": "1024"},
        # A DEV1-S: 2 vCPU, 2 GB.
        "cpus": 2, "mem_limit": "2g", "memswap_limit": "2g",
        "tmpfs": ["/run", "/run/lock", "/tmp"],
        "dns": ["9.9.9.9"],
        "networks": {"lab": {"ipv4_address": ip}},
        "extra_hosts": [f"s3.zitadel.test:{NET}.51"],
        "volumes": [f"{OUT}/pki/web-ca.crt:/lab/pki/web-ca.crt:ro",
                    f"{OUT}/lab/cloud-init:/lab/cloud-init:ro",
                    f"{OUT}/lab/lab-setup.sh:/lab/lab-setup.sh:ro",
                    f"varlib-{n}:/var/lib"],
        "depends_on": ["md"],
    }
    volumes[f"varlib-{n}"] = {}

services["md"] = {"image": NODE_IMAGE, "command": ["python3", "/md-server.py", "/md"],
                  "networks": {"lab": {"ipv4_address": f"{NET}.5"}},
                  "volumes": [f"{HERE}/md-server.py:/md-server.py:ro", f"{OUT}/md:/md:ro"]}

# The witness: its WireGuard in a holder container, etcd in its namespace.
wit = f"""[Interface]
Address = {WG}.21/24
ListenPort = 51820
PrivateKey = {s['wg']['witness']['priv']}

[Peer]
PublicKey = {s['wg']['a']['pub']}
AllowedIPs = {WG}.11/32
Endpoint = {NET}.11:51820
PersistentKeepalive = 25

[Peer]
PublicKey = {s['wg']['b']['pub']}
AllowedIPs = {WG}.12/32
Endpoint = {NET}.12:51820
PersistentKeepalive = 25
"""
w(os.path.join(OUT, "lab", "witness-wg0.conf"), wit, 0o600)
services["witness-net"] = {"image": NODE_IMAGE, "privileged": True,
                           "command": ["bash", "-c", "cp /wg0.conf /etc/wireguard/wg0.conf && wg-quick up wg0 && exec sleep infinity"],
                           "networks": {"lab": {"ipv4_address": f"{NET}.21"}},
                           "volumes": [f"{OUT}/lab/witness-wg0.conf:/wg0.conf:ro"]}
services["busybox"] = {"image": BUSYBOX, "command": ["cp", "/bin/busybox", "/work/busybox"], "volumes": ["busybox:/work"]}
volumes["busybox"] = {}
# The witness's peer cert (2380) and server cert (2379, serverAuth only):
# nothing it holds is an etcd client.
WL = os.path.join(OUT, "lab", "witness-1")
pt, st = s["etcd_peer_certs"]["witness-1"], s["etcd_server_certs"]["witness-1"]
w(f"{WL}/tls/peer.crt", pt["crt"]); w(f"{WL}/tls/peer.key", pt["key"])
w(f"{WL}/tls/server.crt", st["crt"]); w(f"{WL}/tls/server.key", st["key"])
w(f"{WL}/tls/ca.crt", s["etcd_ca"]); w(f"{WL}/tls/peer-ca.crt", s["etcd_peer_ca"])
a = json.loads(boot("a", "node"))
rt = json.loads(open(os.path.join(OUT, "node-a", "runtime")).read())
members = [m for m in boot("a", "etcd").splitlines() if m.startswith("ETCD_INITIAL_CLUSTER=")][0]
gen = a["etcd_generation"]
w(f"{WL}/etcd.env", "\n".join([
    "ETCD_NAME=witness-1", f"ETCD_DATA_DIR=/var/lib/etcd/zitadel-g{gen}",
    f"ETCD_LISTEN_PEER_URLS=https://{WG}.21:2380", f"ETCD_LISTEN_CLIENT_URLS=https://{WG}.21:2379",
    "ETCD_LISTEN_METRICS_URLS=http://0.0.0.0:2381",
    f"ETCD_ADVERTISE_CLIENT_URLS=https://{WG}.21:2379", f"ETCD_INITIAL_ADVERTISE_PEER_URLS=https://{WG}.21:2380",
    members, f"ETCD_INITIAL_CLUSTER_TOKEN=zitadel-etcd-g{gen}",
    "ETCD_HEARTBEAT_INTERVAL=100", "ETCD_ELECTION_TIMEOUT=1000", "ETCD_CLIENT_CERT_AUTH=true",
    "ETCD_TRUSTED_CA_FILE=/etc/etcd-tls/ca.crt", "ETCD_CERT_FILE=/etc/etcd-tls/server.crt", "ETCD_KEY_FILE=/etc/etcd-tls/server.key",
    "ETCD_PEER_CLIENT_CERT_AUTH=true", "ETCD_PEER_TRUSTED_CA_FILE=/etc/etcd-tls/peer-ca.crt",
    "ETCD_PEER_CERT_FILE=/etc/etcd-tls/peer.crt", "ETCD_PEER_KEY_FILE=/etc/etcd-tls/peer.key", ""]))
services["witness-1"] = {
    "image": ETCD, "entrypoint": ["/work/busybox", "sh", "/scripts/etcd-run"],
    "network_mode": "service:witness-net",
    "environment": {"JOIN_ALLOW_NEW": "1" if rt["etcd_bootstrap"] else "0"},
    "volumes": ["busybox:/work", f"{WL}/etcd.env:/env/etcd:ro", f"{WL}/tls:/etc/etcd-tls:ro",
                f"{HERE}/etcd-run.sh:/scripts/etcd-run:ro", "witness-1:/var/lib/etcd"],
    "depends_on": {"busybox": {"condition": "service_completed_successfully"}, "witness-net": {"condition": "service_started"}},
    "restart": "always",
}
volumes["witness-1"] = {}
w(f"{OUT}/lab/garage.toml", f"""metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "[::]:3901"
rpc_public_addr = "{NET}.50:3901"
rpc_secret = "{'0' * 64}"
[s3_api]
s3_region = "us-east-1"
api_bind_addr = "[::]:9000"
root_domain = ".s3.zitadel.test"
[admin]
api_bind_addr = "[::]:3903"
""")
services["garage"] = {"image": GARAGE, "networks": {"lab": {"ipv4_address": f"{NET}.50"}},
                      "volumes": [f"{OUT}/lab/garage.toml:/etc/garage.toml:ro", "garage:/var/lib/garage"]}
volumes["garage"] = {}
w(f"{OUT}/lab/s3-front.caddy", "{\n\tadmin off\n\tauto_https off\n}\ns3.zitadel.test:443 {\n\ttls /pki/s3.zitadel.test.crt /pki/s3.zitadel.test.key\n\treverse_proxy http://" + NET + ".50:9000\n}\n")
services["s3-front"] = {"image": rt["images"]["caddy"] if "busybox" not in rt["images"]["caddy"] else "docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0",
                        "networks": {"lab": {"ipv4_address": f"{NET}.51"}},
                        "volumes": [f"{OUT}/lab/s3-front.caddy:/etc/caddy/Caddyfile:ro", f"{OUT}/pki/s3.zitadel.test.crt:/pki/s3.zitadel.test.crt:ro",
                                    f"{OUT}/pki/s3.zitadel.test.key:/pki/s3.zitadel.test.key:ro"]}
for cname, ip in (("client-admin", f"{NET}.60"), ("client-public", f"{NET}.61")):
    services[cname] = {"image": CURL, "entrypoint": ["sleep", "infinity"], "networks": {"lab": {"ipv4_address": ip}},
                       "volumes": [f"{OUT}/pki/web-ca.crt:/pki/web-ca.crt:ro", f"{HERE}/login-loop.sh:/test/login-loop.sh:ro"]}
compose = {"name": "zitadel-ha-test", "services": services, "volumes": volumes,
           "networks": {"lab": {"ipam": {"config": [{"subnet": f"{NET}.0/24"}]}}}}
w(os.path.join(OUT, "compose.lab.yaml"), yaml.safe_dump(compose, sort_keys=False))
print("out/compose.lab.yaml written")
