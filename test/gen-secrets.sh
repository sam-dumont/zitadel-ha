#!/bin/bash
# Throwaway secrets, WireGuard keys and certificates for the test lab: the
# module's two etcd CAs (a peer CA with a peer cert per member; a CA with a
# server cert per member and the one client cert, so no member cert is an
# etcd client), a TLS cert for the lab's domain and both node names, and
# the S3 front's, from a test web CA. Written to out/
# (git-ignored). Never use these anywhere else.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
mkdir -p out/pki
P=out/pki
# WireGuard addresses (etcd and Patroni talk over wg0, as on Scaleway).
WG=10.77.0
pw() { openssl rand -hex "${1:-16}"; }
ca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=$2" -keyout "$P/$1.key" -out "$P/$1.crt" 2>/dev/null; }
cert() { # ca name eku san
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$2" -keyout "$P/$2.key" -out "$P/$2.csr" 2>/dev/null
  printf 'extendedKeyUsage=%s\nsubjectAltName=%s\n' "$3" "$4" > "$P/$2.ext"
  openssl x509 -req -in "$P/$2.csr" -CA "$P/$1.crt" -CAkey "$P/$1.key" -CAcreateserial -days 30 -extfile "$P/$2.ext" -out "$P/$2.crt" 2>/dev/null
}
ca etcd-ca test-etcd-ca
ca etcd-peer-ca test-etcd-peer-ca
for m in zitadel-a:11 zitadel-b:12 witness-1:21; do
  cert etcd-peer-ca "peer-${m%%:*}" serverAuth,clientAuth "IP:$WG.${m#*:}"
  cert etcd-ca "server-${m%%:*}" serverAuth "IP:$WG.${m#*:},IP:127.0.0.1"
done
cert etcd-ca etcd-client clientAuth "DNS:etcd-client"
ca web-ca test-web-ca
cert web-ca id.zitadel.test serverAuth "DNS:id.zitadel.test,DNS:zitadel-a.id.zitadel.test,DNS:zitadel-b.id.zitadel.test"
cert web-ca s3.zitadel.test serverAuth "DNS:s3.zitadel.test"
chmod 0644 "$P"/*.crt
chmod 0600 "$P"/*.key
jq -n --arg mk "$(pw 16)" \
  --arg ca "$(cat $P/etcd-ca.crt)" --arg pca "$(cat $P/etcd-peer-ca.crt)" \
  --argjson peer "$(for m in zitadel-a zitadel-b witness-1; do jq -n --arg m "$m" --arg c "$(cat $P/peer-$m.crt)" --arg k "$(cat $P/peer-$m.key)" '{($m): {crt: $c, key: $k}}'; done | jq -s add)" \
  --argjson server "$(for m in zitadel-a zitadel-b witness-1; do jq -n --arg m "$m" --arg c "$(cat $P/server-$m.crt)" --arg k "$(cat $P/server-$m.key)" '{($m): {crt: $c, key: $k}}'; done | jq -s add)" \
  --arg cc "$(cat $P/etcd-client.crt)" --arg ck "$(cat $P/etcd-client.key)" \
  --arg tc "$(cat $P/id.zitadel.test.crt)" --arg tk "$(cat $P/id.zitadel.test.key)" \
  --argjson wg "$(for k in a b witness; do p=$(wg genkey); printf '{"k":"%s","priv":"%s","pub":"%s"}\n' "$k" "$p" "$(echo "$p" | wg pubkey)"; done | jq -s 'map({(.k): {priv, pub}}) | add')" \
  '{secrets: {masterkey: $mk, login_cookie_secret: "'"$(pw 32)"'", admin_password: "Aa1!'"$(pw 8)"'",
     pg_superuser: "'"$(pw)"'", pg_replication: "'"$(pw)"'", pg_rewind: "'"$(pw)"'", pg_zitadel: "'"$(pw)"'",
     pg_audit: "'"$(pw)"'", patroni_rest: "'"$(pw)"'", pgbackrest_cipher: "'"$(pw 32)"'"},
    etcd_ca: $ca, etcd_peer_ca: $pca, etcd_peer_certs: $peer, etcd_server_certs: $server,
    etcd_client: {crt: $cc, key: $ck},
    tls: {crt: $tc, key: $tk}, wg: $wg}' > out/secrets.json
# The lab Garage's key, chosen here and imported (garage-setup.sh), so the
# render step can run before Garage is up.
jq -n --arg id "GK$(openssl rand -hex 12)" --arg s "$(openssl rand -hex 32)" '{access_key: $id, secret_key: $s}' > out/garage-key.json
echo "out/secrets.json written"
