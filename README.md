# zitadel-ha

Two small Scaleway instances that run one [ZITADEL](https://zitadel.com)
together, with PostgreSQL under Patroni, an etcd majority you can spread
outside them, encrypted point-in-time backups to S3, and updates that land by
themselves one node at a time. A Terraform module, nothing to log into.

I built this for my homelab. If you want to see what happens when you
lose the PostgreSQL primary in the middle of a login, [the Docker lab](test/README.md)
lets you try that without a Scaleway account.

Before you apply [the standalone example](examples/standalone), decide where
you'll keep the [Terraform state](#whats-in-the-terraform-state) and a copy
of the keys you'll need if you lose access to that account. My second backup
wouldn't be much use to me if the only copy of the key to decrypt it were
in the first bucket.

## Design

```
              internet (443)
                    |
      +-------------+-------------+
      |                           |
   node a (canary)             node b             any two zones or regions
   Caddy -> ZITADEL + login, local first, peer over WireGuard
   Patroni + PG 17   <== sync ==>  Patroni + PG 17
   etcd member                    etcd member
      \                           /
       +---- WireGuard (yours) --+---- witnesses: extra etcd members
                                       (a VPS, a homelab, anything)
```

- **Both nodes serve.** Caddy sends a request to the local ZITADEL and to the
  peer's when the local one fails its health check, and says which answered
  (`X-Zitadel-Upstream`). ZITADEL's DSN lists both databases with
  `target_session_attrs=read-write`, so writes reach the leader from either
  side.
- **PostgreSQL 17 under Patroni**, synchronous replication without
  `synchronous_mode_strict`: with the replica gone, the leader keeps going
  alone. Failsafe mode keeps the leader while etcd has no majority and the two
  nodes still see each other.
- **etcd** runs on both nodes. Two members can't hold a majority through a
  loss, so add witnesses (`etcd.external_members`): one gives three members
  (one loss), three give five (two losses). A witness holds the whole etcd
  keyspace (Patroni's leader key and members, the release and setup records),
  not the database. etcd has no auth or RBAC here: the client certificate is
  the access, to all of it, so only the two nodes hold one. Two CAs:
  `peer_ca_crt` signs each member's peer certificate (port 2380), `ca_crt`
  signs each member's server certificate (2379, serverAuth only) and the one
  client certificate. A witness's certificates open nothing on the client
  port. And write access to etcd doesn't run code: a node starts only a
  release listed in its runtime key (`images` and `images_previous`, from
  Terraform), whatever etcd's records say. Patroni speaks etcd's JSON
  gateway, which calls its own member with a client certificate: so Patroni
  uses the two nodes' members only (`use_proxies`), and a node with one
  etcd down and the other node gone sees no etcd even while the witnesses
  hold quorum. Patroni also reads etcd's cluster version once, at start, to
  pick its API path, and a new etcd cluster stays at version 3.0 (a path
  etcd 3.5 doesn't serve) until every member has reported its version: so
  Patroni waits for 3.4 or newer before it starts, and a watchdog restarts
  one that has had 404s from etcd for 5 minutes once the version is right.
- **A health guard** on each node drops new HTTPS connections when that node
  can't serve, so clients move to the other address instead of hanging.
- **Admin paths are allowlisted.** The login flow is public (`public_paths`:
  OIDC, OAuth, SAML, the v2 login UI, IdP callbacks, and GET/HEAD on assets).
  The console, every other API and asset uploads answer only to
  `admin_access` (CIDRs, plus DNS names each node resolves every minute; a
  name that stops resolving keeps its addresses for 24 hours). Refusals are
  logged with `admin_refused`. The login app proxies a few paths of its own
  to the API (`/ui/v2/login/{assets,oauth,oidc,saml,.well-known,idps}/...`),
  which would skip that allowlist: Caddy answers them 404, in any case or
  spelling, and any login path with a `%` or `\` before its query
  (`login_proxy_refused` in the log).
- **Certificates**: each node gets its own with lego by HTTP-01
  (`certificate.acme`) for the domain and its own name (`<name>-a.<domain>`),
  renews it 30 days ahead and backs off after a failure (10 minutes,
  doubling, 6 hours at most). Two name sets, so Let's Encrypt's 5-a-week
  limit on identical sets counts per node. No DNS key on the nodes: Caddy
  serves the challenges on port 80 from lego's webroot, and since the domain
  names both nodes, a token one node doesn't have it fetches from the peer
  over WireGuard (marked: the peer answers from its own webroot, one hop).
  Nothing asks Let's Encrypt until `acme_enabled` (runtime, no roll): set it
  once the A/AAAA records exist. Until a node has a certificate, Caddy
  serves port 80 alone. A renewal while the other node is down can fail on
  the shared name; the 30-day margin covers the retries. A rebuild doesn't
  spend the limit: after each issue or renewal the node saves lego's account
  and certificate to the first HTTPS backup repo's bucket
  (`tls/<node>/lego.tar.enc`, aes-256-cbc with the pgBackRest cipher), and a
  node without a certificate restores that copy first, if it is for both
  names, matches its key and has more than 30 days left. Its log says which
  path it took ("restored ... no new issuance", or why it issues). Or hand in a static
  certificate (`certificate.static`, both node names in it). Caddy answers a
  node's own name from that node's ZITADEL and login UI only (discovery,
  keys, the login page): what an outside check of one node needs.
- **Backups**: pgBackRest, 1 to 4 S3 repos, encrypted client-side
  (aes-256-cbc). WAL archived from the leader to every repo, a full weekly
  and a differential nightly, `check` nightly, `verify` weekly. A repo on
  plain HTTP (Garage or MinIO on a private network) goes through Caddy as a
  local TLS shim, so Caddy starts before Patroni on every boot. A rebuilt
  replica restores from the repos before it asks the leader. A promotion
  (Patroni's `on_role_change`) triggers a backup from the new leader at the
  next converge, because WAL the old leader never pushed is a gap in the
  archive.
- **Updates**: unattended-upgrades with `-security` and `-updates`;
  needrestart holds Patroni, etcd, Docker and WireGuard for the reboot gate,
  which reboots one node at a time under a cluster-wide etcd lock, only when
  the peer is healthy (checked through its own Caddy), switching over first.
  Through the reboot the node keeps the lock with a hold that has no lease
  (`/zitadel-ha/maintenance/zz-reboot-<name>`) and deletes it once it serves
  again: no TTL to run out during a slow boot. Nothing else that takes the
  lock (a release restart, the other gate, the weekly etcd defrag) runs
  while another node's hold stands. PostgreSQL, etcd, Patroni and pgBackRest
  majors are pinned. The apt textfile collector (Debian's
  `prometheus-node-exporter-collectors`, every 15 minutes) exports
  `apt_upgrades_pending` and `node_reboot_required`, the flag the gate reads.
- **First boot**: cloud-init's `package_upgrade` installs what is newer than
  the image, a kernel included. When it leaves `/run/reboot-required`, the
  node reboots once after cloud-init finishes (`power_state`), before
  `zitadel-sync` first runs, instead of serving on the image's kernel until
  its gate day. A roll takes about a minute more per node for it.
- **Hardening**: containers run with every capability dropped,
  `no-new-privileges` and read-only root filesystems where they allow it;
  images by digest. The instance metadata is out of the containers' reach
  because Scaleway serves user_data only to privileged source ports and no
  container can bind one (no nftables rule involved). nftables rate-limits
  new connections per source, allows outbound only to DNS, NTP, 80/443, the
  repos' ports and `egress_tcp_ports` (SMTP by default), and logs drops at 6
  a minute. Secrets on the node live in root-only files; none go on a
  command line. The security group has `enable_default_security = false`:
  with Scaleway's default, outbound SMTP (25, 465, 587) is blocked on the
  instance and ZITADEL's mails fail with `Errors.SMTP.CouldNotDialTLS`;
  nftables still holds egress to the list above.
- **One etcd build**: `etcd.image` (an image by digest,
  `quay.io/coreos/etcd:vX@sha256:...`) puts that image's etcd and etcdctl
  over Debian's on the nodes (`dpkg-divert` keeps Debian's aside), so the
  nodes run the same build as witnesses outside the module. `null` keeps
  Debian's. A change replaces the nodes.
- **Audit feed**: `zitadel-audit` ships login checks (password, passkey,
  U2F, TOTP, OTP, recovery code, and Login v2's `session.<factor>.checked`,
  with the session's user and address), credential additions, verifications
  and removals, lockouts, new users and keys, and member changes. A type new
  to the list is backfilled once, 24 hours back up to the cursor (table
  `shipped_types` in its own database), so nothing goes out twice.

## Immutable nodes

A node reads its configuration once, at its first boot, and keeps it. A
plain `terraform apply` never rewrites a running node and never replaces
one: the server ignores changes to its user data. The user data is five
keys: `cloud-init`, `boot-scripts`, `boot-config` and `boot-secrets`
(gzipped, base64 JSON maps of file -> content) and `runtime`. Scaleway
refuses a server's 16th key, a limit it doesn't document, so the module
caps a node at 8 keys and 64 KiB per key, both checked at plan time. Two
things move on a running node:

- **The release**: `images` (ZITADEL, login, Caddy, each by digest:
  validated) travels in a separate metadata key, `runtime`, read every
  minute, with `images_previous` (the releases a node may still start: put
  the one you leave there, it's the way back). A new release: a differential
  backup (its label in `/zitadel-ha/pre-setup-backup/<sha1>`), `setup`
  (migrations) once per ZITADEL image on the leader, then the canary node
  runs it for `canary_minutes` (10), checked every minute. A restart runs
  under the maintenance lock and, when the node serves, only while the peer
  serves too: the module never takes the last serving node down. Three
  failed checks in a row: the canary goes back to the previous release
  (retried every minute until it answers) and the release is marked
  `failed` in etcd (`/zitadel-ha/release/<sha1 of the three images>`); the
  other node never takes it, and a node that boots meanwhile starts the
  previous one. A clean soak marks it `ok` and the other node follows.
  `zitadel_ha_release_state` exports it. To try a failed release again:
  `etcdctl del /zitadel-ha/release/<sha1>`. A failed `setup` backs off (10
  minutes, doubling, 6 hours at most). Images are pulled only when missing;
  the prune keeps every image in use or allowed.
- **The certificate**, renewed on the node.

**`setup` runs before the canary, against the one shared database.** The
canary tests the new binaries on the migrated schema; it can't test the
migrations, and a failed canary leaves both nodes on the old binaries over
the new schema (`zitadel_ha_schema_ahead` = 1: alert on it). ZITADEL's
migrations are additive as a rule, but nothing here proves an old release
runs on a new schema. The way back is the pre-setup backup: a new
`db.generation` restored to that label (`--set`), losing what was written
since. If that's not acceptable, gate minor and major bumps by hand.

The first release of a new cluster is current as soon as it answers (there's
nothing to compare it with); the way back from a failed canary is the
release's `prev` when that one was `ok`, else the cluster's current release.
A rebuilt canary starts its soak over.

A node that stops cleanly (a reboot, a replace) drains first
(`zitadel-drain.service`): Caddy stops, so clients get a refused connection
and use the other address, then, if it leads, a Patroni switchover moves the
database to the other node while both run. A hard power-off skips that, and
the other node takes over when the leader key expires (about 30 s), so a
roll shouldn't count on it: switch over yourself before replacing the
leader. Roll the replica first and the leader last: the leader then moves
once. Expect failed logins only around that move (`test/README.md`, roll).

The `runtime` key also carries `login_pat` (a changed token goes to the
canary's login UI first, under the lock, checked on its login page; the
other node takes it once that worked), `etcd.bootstrap` and the hash of the
boot configuration Terraform would give the node now: user data plus the
instance type, image and disk size. Each node exports
`zitadel_ha_config_current` (1: it booted with that hash). Any other change
makes the hashes differ (`config_hashes` output: `desired` against `booted`,
kept in a server tag). Roll it yourself, one node at a time, canary first:

```
# the replica first: check the other node serves on its own (discovery with
# X-Zitadel-Upstream 127.0.0.1:8080, Patroni /health 200), then
terraform apply -replace='module.zitadel.scaleway_instance_server.node["b"]' \
  -target='module.zitadel.scaleway_instance_server.node["b"]' \
  -target='module.zitadel.scaleway_instance_security_group_rules.node["b"]' \
  -target='module.zitadel.scaleway_instance_user_data.runtime["b"]'
# wait until b serves on its own address: discovery (X-Zitadel-Upstream
# 127.0.0.1:8080), the login page (X-Zitadel-Login-Upstream
# 127.0.0.1:3000), Patroni leader or sync standby. Then the leader:
# POST /switchover to Patroni (over WireGuard), wait for b to be primary,
# and the same apply for a.
```

A node whose new configuration doesn't work never serves (Caddy's config is
validated before anything starts, nftables rules are checked before they're
loaded), so a roll that waits for it stops at the first node. Security
group rules belong to their node and change only when it's replaced. A
pipeline should fail any plan that changes a server, a security group, its
rules or an address outside a roll, and any roll plan that touches more
than one node. Those checks belong in the pipeline that runs Terraform.
The module doesn't enforce them.

## Usage

`examples/standalone` is a full call with one witness. The inputs you bring:
two WireGuard key pairs (RFC 1918 addresses that differ in their low 16 bits:
ZITADEL takes its ID generator's machine number from them), the two etcd CAs
with a peer and a server cert per member and one client cert (see "Design" for the key usages each needs), the secrets in `variables.tf` (the
masterkey is 32 characters and never changes), the A/AAAA records and port 80 for the HTTP-01
certificate, and an S3 bucket per backup repo whose key can delete
(pgBackRest expires its own backups). Reboot days for the two nodes can't
share a day, and their `upgrade_time`s differ (validated).

### First bring-up

1. A CAA if you use one (`validationmethods=http-01`).
2. In the example, set `etcd_bootstrap = true` for a new cluster, with
   `login_pat` empty and `acme_enabled = false`. Run `terraform init`, review
   `terraform plan` and apply. Start the witness using the member addresses
   from the output. Before initializing a new database, both nodes need to
   confirm that every configured backup repository has no stanza yet.
   If a repository is unreachable or already has a stanza, check it before
   proceeding (see "Rebuild everything").
   A new etcd cluster stays at version 3.0 until its leader has heard every
   member's version, witnesses included, and Patroni (so ZITADEL) waits
   until then, saying why in its journal. If a witness can't reach the nodes
   yet but reaches the other witnesses, the version still rises once a
   witness leads: reboot the node holding the etcd leader until one does,
   then check the version again (it stays at 3.5 from then on).
3. A and AAAA records for the domain (both nodes) and each node's name
   (outputs `ipv4`, `ipv6`).
4. `acme_enabled = true` (runtime): each node gets its certificate. ZITADEL's
   init waits for it (nothing serves HTTPS before), then runs on the
   Patroni leader.
5. Init writes the login UI's token on the node that ran it
   (`/var/lib/zitadel/bootstrap/login-client.pat`). Put it in `login_pat`
   and set `etcd_bootstrap = false` in the example, then apply again.
   Both settings change at runtime without replacing either node.
   Do this before any change that replaces a node once the database holds
   data: a node replaced before has no token, and one replaced with
   bootstrap on could found a cluster of its own. The token never goes in
   etcd.

### A witness

Any box with WireGuard to both nodes and etcd 3.5, with its peer and server
certificates (no client certificate: it can't write etcd's keys). With an
empty data dir, start it with `ETCD_INITIAL_CLUSTER_STATE=new` only while a
generation forms, `existing` otherwise: etcd then refuses to start a member
that already ran, so a witness that lost its data never founds a cluster of
its own. To bring it back, replace its member from a node (`etcdctl member
remove`, `member add`, then start it empty).

etcd checks a peer certificate's IPs against the connection's source address.
A witness behind NAT (a Kubernetes pod, masqueraded to its node's address)
needs those source addresses in its peer certificate too, or the nodes refuse
it; on the witness itself, `--experimental-peer-skip-client-san-verification`
keeps the CA check and drops the address one.

## Failure modes

| What | What happens |
|---|---|
| One node down | the other serves; Patroni promotes it within ~30 s if it was the replica; release restarts and reboots wait for it |
| A rebooted node doesn't come back | its hold keeps every other restart off until it does, or someone deletes it |
| The witnesses unreachable | etcd loses its majority; failsafe keeps the leader while the nodes see each other; releases and reboots wait for the lock |
| The witnesses unreachable and the nodes split | the leader demotes itself: every login writes a session, so it's a full outage until a link returns |
| Both nodes down | down; rebuild from the backups |
| A backup repo unreachable | WAL queues on the node up to `archive_push_queue_max`, then is dropped for that repo (a PITR gap until the next backup) |
| A bad ZITADEL release | the canary fails its soak and goes back, the other node never takes it; if `setup` migrated, the schema stays ahead (`zitadel_ha_schema_ahead`) |
| etcd written by someone else | a node starts no release outside `images_allowed` (`zitadel_ha_release_refused`) |
| A bad configuration | the replaced node never serves; the roll stops there, the other node is untouched |
| etcd rebuilt, a node with an empty data dir | the scope guard refuses Patroni's `initdb` while any repo holds backups of the stanza |

## Rebuild

- **One node**: `terraform apply -replace=` that node. Its reserved
  addresses, WireGuard key and member name come back; etcd-join replaces the
  member; Patroni restores the replica from the repos.
- **etcd lost its majority** (members gone for good): first, on a node that
  still runs Postgres, take a full backup and check the archive caught up
  (the newest WAL in `pgbackrest info` = `pg_walfile_name(pg_current_wal_lsn())`),
  then stop its Patroni so no node holds the database. Bump `etcd.generation`
  AND `db.generation`, set `etcd.bootstrap = true`, restart the witnesses on
  the new generation (a new data dir, `<name>-g<n>`, nothing to wipe; delete
  the old dir later), then replace the nodes one at a time. The database
  comes back from that backup. How Patroni treats an old scope's
  `/failsafe` key in a reused etcd isn't verified; a new generation has
  none. `db.generation` has to move too: a fresh etcd
  has no Patroni cluster, so a fresh node would otherwise initdb an empty
  database (the scope guard refuses that while a repo has backups).
- **Both nodes lost, etcd fine**: bump `db.generation` (a new Patroni scope
  that bootstraps from the newest backup, first repo that has one, WAL
  replayed), replace both.
- **A witness**: restart it. Lost its data: replace its member from a node
  ("A witness"), then start it empty.

A data dir from another `db.generation` is never started under the current
one: a scope file next to it says which it belongs to.

## What's in the Terraform state

Everything: the masterkey, every password, the pgBackRest cipher and the
repos' keys, the WireGuard private keys, the etcd keys and the login token are in the user data. Treat the state like the secrets.
Anyone with permission to read the instance user data can get the same
secrets. Restrict access to both, encrypt state at rest and keep saved
plans and variable files out of Git. Keep a separate copy of the pgBackRest
cipher and ZITADEL masterkey somewhere you can get to without ZITADEL.

## Metrics

On the WireGuard side: node exporter (with the module's textfiles), Patroni
and etcd. The module's own series: `zitadel_ha_backup_last_timestamp_seconds`
(leader only; a repo that never had a backup reads 0),
`zitadel_ha_backup_step_ok`, `zitadel_ha_cert_expiry_seconds` (TLS and the
etcd certificates), `zitadel_ha_config_current`,
`zitadel_ha_release_state`, `zitadel_ha_schema_ahead`,
`zitadel_ha_release_refused`, `zitadel_ha_maintenance_hold_seconds`,
`zitadel_ha_guard_refusing`,
`zitadel_ha_wg_peer_last_handshake_seconds`, and the WAL archive's lag.
Alerting is yours.

## Costs

About €20 a month: two DEV1-S (2 vCPU, 2 GB, 0.008976 €/h, about €6.55 a
month each) and their two routed IPv4s (about €3.65 a month each; IPv6 is
free), plus the object storage (tens of MB of database, a few GB of WAL a
month) and wherever your witnesses run. See "Testing" for how much of the
2 GB a node uses.

## What's NOT covered

- More than two nodes, or read replicas.
- Any cloud but Scaleway.
- CrowdSec or other IP reputation; only the rate limit and ZITADEL's lockout.
- A failed login on a username that doesn't exist: ZITADEL writes no event
  for it, so the audit feed doesn't see it (Caddy's access log does).
- `archive_mode = always`: pgBackRest wants one archiver per repo, so only
  the leader archives. A failover can leave WAL unarchived; the backup taken
  after each promotion makes the newest state restorable again, but
  point-in-time recovery into that gap isn't possible.
- A Teleport (or other proxy) app for the console: the console's
  `environment.json` names the API by absolute URL, so its calls go straight
  to the domain.
- Migrating from ZITADEL Cloud: use ZITADEL's own export and import.
- Rotating the etcd certificates or CAs in place: possible with a dual-CA
  bundle in `ca_crt` / `peer_ca_crt` and two rolls, but nothing here makes
  the new set for you.
- Testing the migrations before they hit the shared database (see "Immutable
  nodes").

## Testing

See `test/README.md` for what the lab runs and the last results.

## License

MIT, see `LICENSE`. The module only orchestrates ZITADEL (AGPL-3.0),
PostgreSQL, Patroni, etcd, Caddy and the rest as separate packages and
container images; none of their code is in this repo.
