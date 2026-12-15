# The node files, from the inputs alone: no resources, so the test lab
# (test/) renders exactly what a node gets.
terraform {
  required_version = ">= 1.10"
}

locals {
  ids      = sort(keys(var.nodes))
  peer_of  = { for k in local.ids : k => one([for o in local.ids : o if o != k]) }
  names    = { for k in local.ids : k => "${var.name}-${k}" }
  stanza   = var.name
  wg_port  = var.wireguard.port
  canary   = one([for k, n in var.nodes : k if n.canary])
  textfile = "/var/lib/prometheus/node-exporter"

  etcd_members = merge(
    { for k in local.ids : local.names[k] => var.nodes[k].wg_address },
    var.etcd.external_members,
  )
  etcd_initial_cluster = join(",", [for n, ip in local.etcd_members : "${n}=https://${ip}:2380"])
  etcd_client_urls     = { for n, ip in local.etcd_members : n => "https://${ip}:2379" }
  # Patroni: the two nodes' members only, as proxies (no discovery of the
  # others). A witness holds no client certificate, so its JSON gateway,
  # the only API Patroni speaks, can't reach its own gRPC port; Patroni
  # gets the quorum's view through either node's member. The cost: with one
  # node down and the other's etcd stopped, Patroni there sees no etcd even
  # while the witnesses keep quorum (failsafe then needs the peer: it demotes).
  etcd_hosts = join(",", [for k in local.ids : "${var.nodes[k].wg_address}:2379"])

  # Patroni's scope: generation 1 keeps the plain name; a restore from the
  # backups (db.generation bumped) starts a fresh scope, so Patroni
  # bootstraps from pgBackRest instead of waiting for a leader that's gone.
  scope = var.db.generation == 1 ? var.name : "${var.name}-g${var.db.generation}"

  # pgBackRest repos: a plain-HTTP repo is reached through Caddy on
  # 127.0.0.1:3901+i (pgBackRest speaks HTTPS only).
  repos = [for i, r in var.backup_repos : merge(r, {
    index     = i + 1
    host      = r.plain_http ? "127.0.0.1" : r.endpoint
    host_port = r.plain_http ? 3901 + i : r.port
    verify    = !r.plain_http
    upstream  = r.plain_http ? "${r.endpoint}:${r.port}" : ""
  })]

  node_json = { for k in local.ids : k => jsonencode({
    name      = local.names[k]
    id        = k
    wg        = var.nodes[k].wg_address
    peer_name = local.names[local.peer_of[k]]
    peer_wg   = var.nodes[local.peer_of[k]].wg_address
    domain    = var.domain
    # This node's own name, in its certificate next to the domain: a
    # certificate per node (Let's Encrypt limits identical name sets to 5 a
    # week) and a name the outside checks can address it by (README
    # "Certificates").
    node_host       = "${local.names[k]}.${var.domain}"
    stanza          = local.stanza
    scope           = local.scope
    db_restore      = var.db.generation > 1
    canary          = k == local.canary
    canary_minutes  = 10
    reboot_days     = var.nodes[k].reboot_days
    upgrade_time    = var.nodes[k].upgrade_time
    audit_enabled   = var.audit_enabled
    logs_enabled    = var.logs != null
    vector          = var.vector
    etcd_generation = var.etcd.generation
    etcd_image      = var.etcd.image == null ? "" : var.etcd.image
    etcd_data_dir   = "/var/lib/etcd/${var.name}-g${var.etcd.generation}"
    etcd_peer_url   = "https://${var.nodes[k].wg_address}:2380"
    etcd_others     = join(",", [for n, u in local.etcd_client_urls : u if n != local.names[k]])
    etcd_all        = join(",", values(local.etcd_client_urls))
    # The members this node defragments: itself, and on the canary the
    # members outside this module too (one at a time, README "etcd").
    etcd_defrag = join(",", concat([local.etcd_client_urls[local.names[k]]],
    k == local.canary ? [for n, u in local.etcd_client_urls : u if !contains(values(local.names), n)] : []))
    etcd_member_count = length(local.etcd_members)
    repos             = [for r in local.repos : { index = r.index, name = r.name }]
    admin_cidrs       = var.admin_access.cidrs
    admin_dns_names   = var.admin_access.dns_names
    public_paths      = var.public_paths
    wg_peers = merge(
      { (var.nodes[local.peer_of[k]].wg_public_key) = local.names[local.peer_of[k]] },
      { for p in var.wireguard.peers : p.public_key => p.name if p.public_key != "" && (p.nodes == null ? true : contains(p.nodes, k)) },
    )
    textfile = local.textfile
  }) }

  nftables = { for k in local.ids : k => templatefile("${path.module}/../templates/nftables.conf", {
    name         = local.names[k]
    wg_port      = local.wg_port
    peer_wg      = var.nodes[local.peer_of[k]].wg_address
    sources      = var.cluster_sources
    rate         = var.rate_limit
    debug_from   = var.debug_ssh.enabled ? var.debug_ssh.from_cidr : ""
    egress_ports = distinct(concat([53, 80, 443], [for r in var.backup_repos : r.port if !r.plain_http], var.egress_tcp_ports))
  }) }

  wireguard = { for k in local.ids : k => join("\n", concat(
    [
      "[Interface]",
      "Address = ${var.nodes[k].wg_address}/${var.wireguard.prefix}",
      "ListenPort = ${local.wg_port}",
      "PrivateKey = ${var.nodes[k].wg_private_key}",
      "",
      "# The other node.",
      "[Peer]",
      "PublicKey = ${var.nodes[local.peer_of[k]].wg_public_key}",
      "Endpoint = ${var.endpoints[local.peer_of[k]]}:${local.wg_port}",
      "AllowedIPs = ${var.nodes[local.peer_of[k]].wg_address}/32",
      "PersistentKeepalive = 25",
    ],
    flatten([for p in var.wireguard.peers : concat(
      ["", "# ${p.name}", "[Peer]", "PublicKey = ${p.public_key}", "AllowedIPs = ${join(", ", p.allowed_ips)}"],
      p.endpoint == null ? [] : ["Endpoint = ${p.endpoint}"],
      p.keepalive == null ? [] : ["PersistentKeepalive = ${p.keepalive}"],
    ) if p.public_key != "" && (p.nodes == null ? true : contains(p.nodes, k))]),
    [""],
  )) }

  etcd_env = { for k in local.ids : k => <<-ENV
    # etcd member ${local.names[k]} (zitadel-ha). Debian's etcd.service reads
    # this; /etc/default/etcd.join (etcd-join) overrides the initial cluster
    # when this member joins a running cluster.
    ETCD_NAME=${local.names[k]}
    ETCD_DATA_DIR=/var/lib/etcd/${var.name}-g${var.etcd.generation}
    ETCD_LISTEN_PEER_URLS=https://${var.nodes[k].wg_address}:2380
    ETCD_LISTEN_CLIENT_URLS=https://${var.nodes[k].wg_address}:2379,https://127.0.0.1:2379
    ETCD_LISTEN_METRICS_URLS=http://${var.nodes[k].wg_address}:2381
    ETCD_ADVERTISE_CLIENT_URLS=https://${var.nodes[k].wg_address}:2379
    ETCD_INITIAL_ADVERTISE_PEER_URLS=https://${var.nodes[k].wg_address}:2380
    ETCD_INITIAL_CLUSTER=${local.etcd_initial_cluster}
    ETCD_INITIAL_CLUSTER_STATE=new
    ETCD_INITIAL_CLUSTER_TOKEN=${var.name}-etcd-g${var.etcd.generation}
    # Members across the internet: slower beats than a LAN's 100 ms / 1 s,
    # so a jittery link doesn't start elections.
    ETCD_HEARTBEAT_INTERVAL=${var.etcd.heartbeat_ms}
    ETCD_ELECTION_TIMEOUT=${var.etcd.election_ms}
    ETCD_AUTO_COMPACTION_RETENTION=1
    ETCD_QUOTA_BACKEND_BYTES=536870912
    # Two CAs: the client port trusts only the client CA, the peer port only
    # the peer CA, so a member's peer certificate (which must be serverAuth
    # and clientAuth) is never an etcd client.
    ETCD_CLIENT_CERT_AUTH=true
    ETCD_TRUSTED_CA_FILE=/etc/etcd-tls/ca.crt
    ETCD_CERT_FILE=/etc/etcd-tls/server.crt
    ETCD_KEY_FILE=/etc/etcd-tls/server.key
    # etcd's JSON gateway (/v3/..., the only API Patroni speaks) dials this
    # member's own gRPC port as a client: with the server certificate
    # serverAuth only, it needs the client certificate (a copy etcd can
    # read). Without it every gateway call is refused ("incompatible key
    # usage") and Patroni sees no etcd at all (lab, 2026-12-10).
    ETCD_CLIENT_CERT_FILE=/etc/etcd-tls/gateway.crt
    ETCD_CLIENT_KEY_FILE=/etc/etcd-tls/gateway.key
    ETCD_PEER_CLIENT_CERT_AUTH=true
    ETCD_PEER_TRUSTED_CA_FILE=/etc/etcd-tls/peer-ca.crt
    ETCD_PEER_CERT_FILE=/etc/etcd-tls/member.crt
    ETCD_PEER_KEY_FILE=/etc/etcd-tls/member.key
    ENV
  }

  etcd_tls = { for k in local.ids : k => jsonencode({
    ca         = var.etcd.ca_crt
    peer_ca    = var.etcd.peer_ca_crt
    member_crt = var.etcd.member_certs[local.names[k]].crt
    member_key = var.etcd.member_certs[local.names[k]].key
    server_crt = var.etcd.server_certs[local.names[k]].crt
    server_key = var.etcd.server_certs[local.names[k]].key
    client_crt = var.etcd.client.crt
    client_key = var.etcd.client.key
  }) }

  patroni = { for k in local.ids : k => templatefile("${path.module}/../templates/patroni.yml", {
    name                 = local.names[k]
    scope                = local.scope
    restore              = var.db.generation > 1
    stanza               = local.stanza
    wg                   = var.nodes[k].wg_address
    peer_wg              = var.nodes[local.peer_of[k]].wg_address
    etcd_hosts           = local.etcd_hosts
    patroni_rest         = var.secrets.patroni_rest
    pg_superuser         = var.secrets.pg_superuser
    pg_replication       = var.secrets.pg_replication
    pg_rewind            = var.secrets.pg_rewind
    shared_buffers       = var.db.shared_buffers
    effective_cache_size = var.db.effective_cache_size
  }) }

  pgbackrest = templatefile("${path.module}/../templates/pgbackrest.conf", {
    stanza    = local.stanza
    repos     = local.repos
    cipher    = var.secrets.pgbackrest_cipher
    queue_max = var.archive_push_queue_max
  })

  zitadel_env = { for k in local.ids : k => join("\n", concat([
    "ZITADEL_MASTERKEY=${var.secrets.masterkey}",
    # Both nodes in one DSN, read-write only: ZITADEL follows the Patroni
    # leader without a proxy. pgx's pool checks its connections every second
    # and dials with a 2 s timeout, so a leader change drops the connections
    # to the old primary within about a second (test/README.md, roll).
    "ZITADEL_DATABASE_POSTGRES_DSN=postgresql://zitadel:${urlencode(var.secrets.pg_zitadel)}@127.0.0.1:5432,${var.nodes[local.peer_of[k]].wg_address}:5432/zitadel?target_session_attrs=read-write&sslmode=disable&connect_timeout=2&pool_health_check_period=1s&pool_max_conn_idle_time=30s",
    "ZITADEL_EXTERNALDOMAIN=${var.domain}",
    "ZITADEL_EXTERNALPORT=443",
    "ZITADEL_EXTERNALSECURE=true",
    "ZITADEL_TLS_ENABLED=false",
    "ZITADEL_PORT=8080",
    "ZITADEL_LOGSTORE_ACCESS_STDOUT_ENABLED=false",
    "ZITADEL_FIRSTINSTANCE_ORG_NAME=${var.first_instance.org_name}",
    "ZITADEL_FIRSTINSTANCE_ORG_HUMAN_USERNAME=${var.first_instance.admin_username}",
    "ZITADEL_FIRSTINSTANCE_ORG_HUMAN_PASSWORD=${var.secrets.admin_password}",
    "ZITADEL_FIRSTINSTANCE_ORG_HUMAN_PASSWORDCHANGEREQUIRED=true",
    "ZITADEL_FIRSTINSTANCE_LOGINCLIENTPATPATH=/bootstrap/login-client.pat",
    "ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_MACHINE_USERNAME=login-client",
    "ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_MACHINE_NAME=Login UI",
    # The login UI's token: made once by the first setup, far out on
    # purpose. Its date is set at creation only: changing it here later
    # changes nothing (README "Secrets and tokens").
    "ZITADEL_FIRSTINSTANCE_ORG_LOGINCLIENT_PAT_EXPIRATIONDATE=2099-01-01T00:00:00Z",
    "ZITADEL_DEFAULTINSTANCE_FEATURES_LOGINV2_REQUIRED=true",
    "ZITADEL_DEFAULTINSTANCE_FEATURES_LOGINV2_BASEURI=https://${var.domain}/ui/v2/login/",
    "ZITADEL_OIDC_DEFAULTLOGINURLV2=https://${var.domain}/ui/v2/login/login?authRequest=",
    "ZITADEL_OIDC_DEFAULTLOGOUTURLV2=https://${var.domain}/ui/v2/login/logout?post_logout_redirect=",
    "ZITADEL_SAML_DEFAULTLOGINURLV2=https://${var.domain}/ui/v2/login/login?samlRequest=",
  ], [for key, v in var.zitadel_env : "${key}=${v}"], [""])) }

  # The same cookie secret on both nodes, or a login that starts on one and
  # ends on the other fails.
  login_env = "ZITADEL_SESSION_COOKIE_SECRET=${var.secrets.login_cookie_secret}\n"

  caddy_vars = { for k in local.ids : k => {
    name      = local.names[k]
    domain    = var.domain
    node_host = "${local.names[k]}.${var.domain}"
    peer_wg   = var.nodes[local.peer_of[k]].wg_address
    repos     = [for r in local.repos : r if r.plain_http]
  } }
  caddyfile = { for k in local.ids : k => templatefile("${path.module}/../templates/Caddyfile", local.caddy_vars[k]) }
  caddy_tls = { for k in local.ids : k => templatefile("${path.module}/../templates/Caddyfile-tls", local.caddy_vars[k]) }

  compose = templatefile("${path.module}/../templates/compose.yaml", {
    domain = var.domain
  })

  tls_store_repo = try([for r in local.repos : r if !r.plain_http][0], null)

  acme = var.certificate.acme == null ? jsonencode({
    mode = "static"
    crt  = var.certificate.static.crt
    key  = var.certificate.static.key
    }) : jsonencode({
    mode       = "acme"
    email      = var.certificate.acme.email
    server     = var.certificate.acme.server
    lego_image = var.lego_image
    # Where the node keeps its lego account and certificate between
    # rebuilds: the first HTTPS backup repo, under tls/<node>/, encrypted
    # with the pgBackRest cipher. A rebuilt node restores it instead of
    # asking Let's Encrypt again (5 identical name sets a week, and every
    # roll rebuilds both nodes). null: no HTTPS repo, every node issues.
    store = local.tls_store_repo == null ? null : {
      url        = local.tls_store_repo.uri_style == "path" ? "https://${local.tls_store_repo.host}:${local.tls_store_repo.host_port}/${local.tls_store_repo.bucket}" : "https://${local.tls_store_repo.bucket}.${local.tls_store_repo.host}:${local.tls_store_repo.host_port}"
      region     = local.tls_store_repo.region
      access_key = local.tls_store_repo.access_key
      secret_key = local.tls_store_repo.secret_key
      cipher     = var.secrets.pgbackrest_cipher
    }
  })

  vector = var.logs == null ? "" : yamlencode({
    data_dir = "/var/lib/vector"
    api      = { enabled = false }
    secret   = { logs = { type = "directory", path = "/etc/vector/secrets" } }
    sources  = { journal = { type = "journald" } }
    transforms = {
      mark = {
        type   = "remap"
        inputs = ["journal"]
        # kind tells the receiver what a line is: audit (zitadel-audit's
        # security events), access (Caddy), journald (everything else).
        source = <<-VRL
          id = string(.SYSLOG_IDENTIFIER) ?? ""
          .kind = if id == "zitadel-audit" { "audit" } else if id == "zitadel-caddy-1" && contains(string(.message) ?? "", "\"logger\":\"http.log.access") { "access" } else { "journald" }
          .ts = format_timestamp!(.timestamp, "%+")
          .node = get_hostname!()
          VRL
      }
    }
    sinks = {
      out = {
        type        = "http"
        inputs      = ["mark"]
        uri         = var.logs.url
        method      = "post"
        encoding    = { codec = "json" }
        framing     = { method = "newline_delimited" }
        compression = "gzip"
        auth        = { strategy = "basic", user = var.logs.user, password = "SECRET[logs.password]" }
        batch       = { max_events = 500, timeout_secs = 5 }
        healthcheck = { enabled = false }
        # An outage of the receiver delays lines, never drops them.
        buffer = { type = "disk", max_size = 268435488, when_full = "block" }
      }
    }
  })
}


locals {
  # Boot keys: read once by the node and fixed for its life. Their hash is
  # the node's configuration: a change makes a new hash, and the roll
  # replaces node by node (README "Changes").
  boot = { for k in local.ids : k => {
    cloud-init = templatefile("${path.module}/../templates/cloud-init.yaml", {
      name      = local.names[k]
      debug_ssh = var.debug_ssh
    })
    zitadel-ops     = file("${path.module}/../templates/zitadel-ops.sh")
    acme-script     = file("${path.module}/../templates/zitadel-acme.sh")
    acme            = local.acme
    etcd-join       = file("${path.module}/../templates/etcd-join.sh")
    reboot-gate     = file("${path.module}/../templates/reboot-gate.sh")
    zitadel-backup  = file("${path.module}/../templates/zitadel-backup.sh")
    zitadel-guard   = file("${path.module}/../templates/zitadel-guard.sh")
    zitadel-metrics = file("${path.module}/../templates/zitadel-metrics.sh")
    audit-script    = file("${path.module}/../templates/zitadel-audit.sh")
    pg-bootstrap    = file("${path.module}/../templates/pg-bootstrap.sh")
    pg-restore      = file("${path.module}/../templates/pg-restore.sh")
    caddy-allow     = file("${path.module}/../templates/caddy-allow.sh")
    patroni-wait    = file("${path.module}/../templates/patroni-wait.sh")
    node            = local.node_json[k]
    nftables        = local.nftables[k]
    wireguard       = local.wireguard[k]
    etcd            = local.etcd_env[k]
    etcd-tls        = local.etcd_tls[k]
    patroni         = local.patroni[k]
    pgbackrest      = local.pgbackrest
    patroni-secrets = "PATRONI_REST=${var.secrets.patroni_rest}\nPG_ZITADEL=${var.secrets.pg_zitadel}\nPG_AUDIT=${var.secrets.pg_audit}\n"
    compose         = local.compose
    zitadel-env     = local.zitadel_env[k]
    login-env       = local.login_env
    caddy           = local.caddyfile[k]
    caddy-tls       = local.caddy_tls[k]
    vector          = local.vector
    logs-password   = var.logs == null ? "" : var.logs.password
    audit-env       = "PGPASSWORD=${var.secrets.pg_audit}\n"
  } }
  # Not secret (a digest), but derived from secrets: nonsensitive, or every
  # output that shows it (the roll's config_hashes) is refused.
  config_hash = { for k in local.ids : k => nonsensitive(sha256(jsonencode(merge(local.boot[k], { host = var.host })))) }

  # The boot keys travel in three metadata keys, each a gzipped, base64 JSON
  # map of name -> content; the node unpacks them once (zitadel-ops md()).
  # Scaleway refused a 16th user_data key on a server (2026-12-11: both
  # servers came up with 15 of the 33 keys and the apply failed with 400),
  # so a node has five keys: cloud-init, these three, runtime. The limit
  # isn't documented: user_data_max_keys keeps half of it as margin.
  # Sizes (2026-12-11, the lab's render): boot-scripts 37 KB, boot-config
  # 10 KB, boot-secrets 6 KB, cloud-init 2 KB (flat, zitadel-ops alone was
  # 53 KB: 117 KB in all). user_data_max_bytes holds each key under 64 KiB.
  secret_keys = ["wireguard", "etcd-tls", "patroni-secrets", "zitadel-env", "login-env", "logs-password", "audit-env", "acme", "pgbackrest"]
  script_keys = ["zitadel-ops", "acme-script", "etcd-join", "reboot-gate", "zitadel-backup", "zitadel-guard", "zitadel-metrics", "audit-script", "pg-bootstrap", "pg-restore", "caddy-allow", "patroni-wait"]
  user_data = { for k in local.ids : k => {
    cloud-init   = local.boot[k].cloud-init
    boot-scripts = base64gzip(jsonencode({ for n, v in local.boot[k] : n => v if contains(local.script_keys, n) }))
    boot-secrets = base64gzip(jsonencode({ for n, v in local.boot[k] : n => v if contains(local.secret_keys, n) }))
    boot-config = base64gzip(jsonencode(merge(
      { for n, v in local.boot[k] : n => v if !contains(concat(local.script_keys, local.secret_keys, ["cloud-init"]), n) },
      { config-hash = local.config_hash[k] },
    )))
  } }

  # The runtime key: what moves on a running node.
  # images_allowed: the only releases a node starts (the target and the
  # ones before it), whatever etcd says. login_pat_sha256: the token's
  # change is visible in a plan without the token.
  runtime = { for k in local.ids : k => jsonencode({
    images              = var.images
    images_allowed      = concat([var.images], var.images_previous)
    desired_config_hash = local.config_hash[k]
    login_pat           = var.login_pat
    login_pat_sha256    = var.login_pat == "" ? "" : sha256(var.login_pat)
    acme_enabled        = var.acme_enabled
    etcd_bootstrap      = var.etcd.bootstrap
  }) }
}

output "user_data" {
  description = "Instance metadata keys per node."
  value       = local.user_data
  sensitive   = true
}

output "user_data_sizes" {
  description = "Each node's user_data key sizes, in bytes (not secret)."
  value       = { for k in local.ids : k => nonsensitive({ for n, v in local.user_data[k] : n => length(v) }) }
}

output "config_hash" {
  description = "Each node's boot configuration hash."
  value       = local.config_hash
}

output "runtime" {
  description = "Each node's runtime key."
  value       = local.runtime
  sensitive   = true
}

output "names" {
  value = local.names
}

output "etcd_members" {
  value = local.etcd_members
}
