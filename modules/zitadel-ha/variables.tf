variable "name" {
  description = "Prefix for the servers, security groups and the pgBackRest stanza."
  type        = string
  default     = "zitadel"
}

variable "domain" {
  description = "ZITADEL's external domain (the issuer). Point an A and AAAA record per node at it."
  type        = string
}

variable "nodes" {
  description = <<-EOT
    Exactly two nodes, keyed by a short id ("a", "b"). Each in its own zone
    (two regions is fine: Postgres replicates synchronously, so keep the round
    trip under ~15 ms). wg_address is the node's address on the WireGuard
    network; its keys are yours to generate (wg genkey). One node is the
    canary: a new ZITADEL release runs there for canary_minutes before the
    other node takes it. reboot_days: systemd weekday list for the reboot
    gate, no day in common between the two nodes. wg_address: RFC 1918, and
    the two nodes' addresses differ in their low 16 bits (ZITADEL takes its
    ID generator's machine number from them).
  EOT
  type = map(object({
    zone           = string
    wg_address     = string
    wg_public_key  = string
    wg_private_key = string
    reboot_days    = string
    upgrade_time   = string
    canary         = optional(bool, false)
  }))
  validation {
    condition     = length(var.nodes) == 2
    error_message = "zitadel-ha runs exactly two nodes."
  }
  validation {
    condition     = length([for n in values(var.nodes) : n if n.canary]) == 1
    error_message = "Exactly one node is the canary."
  }
  validation {
    condition = alltrue(flatten([for n in values(var.nodes) : [
      for d in split(",", n.reboot_days) : contains(["mon", "tue", "wed", "thu", "fri", "sat", "sun"], lower(trimspace(d)))
    ]]))
    error_message = "reboot_days is a comma-separated list of Mon, Tue, Wed, Thu, Fri, Sat, Sun (no ranges, no '*')."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", n.upgrade_time))])
    error_message = "upgrade_time is HH:MM."
  }
  validation {
    condition     = length(distinct([for n in values(var.nodes) : n.upgrade_time])) == length(var.nodes)
    error_message = "The two nodes' upgrade_time must differ: an update that breaks something then reaches one node first."
  }
  validation {
    condition = length(setintersection([
      for n in values(var.nodes) : toset([for d in split(",", n.reboot_days) : lower(trimspace(d))])
    ]...)) == 0
    error_message = "The two nodes' reboot_days must not share a day: the gate never reboots both the same day."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : can(regex("^(10\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|192\\.168\\.)", n.wg_address))])
    error_message = "wg_address must be an RFC 1918 address."
  }
  validation {
    condition = length(distinct([
      for n in values(var.nodes) : (tonumber(split(".", n.wg_address)[2]) * 256 + tonumber(split(".", n.wg_address)[3]))
    ])) == 2
    error_message = "The nodes' wg_address must differ in their low 16 bits (ZITADEL's machine number)."
  }
}

variable "instance_type" {
  description = "Scaleway instance type. DEV1-S (2 vCPU, 2 GB) runs ZITADEL, the login UI, Postgres and etcd."
  type        = string
  default     = "DEV1-S"
}

variable "image" {
  description = "Debian trixie: the converge script installs PostgreSQL 17, Patroni 4.0, etcd 3.5 and pgBackRest from it."
  type        = string
  default     = "debian_trixie"
}

variable "root_volume_size_gb" {
  type    = number
  default = 20
}

variable "wireguard" {
  description = <<-EOT
    The private network. The two nodes always peer with each other; add the
    peers that reach the cluster ports (witnesses, monitoring, log receiver).
    nodes: which nodes get the peer (default both). A peer without endpoint
    dials in.
  EOT
  type = object({
    port   = optional(number, 51820)
    prefix = optional(number, 24)
    peers = optional(list(object({
      name        = string
      public_key  = string
      allowed_ips = list(string)
      endpoint    = optional(string)
      keepalive   = optional(number)
      nodes       = optional(list(string))
    })), [])
  })
  default = {}
}

variable "cluster_sources" {
  description = "Source CIDRs (arriving over WireGuard) allowed to the etcd client and peer ports, Patroni's REST API and the metrics ports. The other node is always allowed."
  type        = list(string)
  default     = []
}

variable "etcd" {
  description = <<-EOT
    The etcd cluster Patroni uses. The two nodes are members; add witnesses in
    external_members (name => address on the WireGuard side) for an odd count:
    three members tolerate one loss, five tolerate two. Certificates, from two
    CAs so a member's certificate is never an etcd client (README "etcd"):
    peer_ca_crt signs member_certs (the peer port, 2380: serverAuth +
    clientAuth, IP SAN = the member's address); ca_crt signs server_certs
    (the client port, 2379: serverAuth only, IP SAN = the address and
    127.0.0.1) and the client cert (clientAuth only: Patroni, etcdctl, the
    converge script). All keyed by member name. generation: bump
    it only to build a brand-new etcd cluster, when a MAJORITY of members is
    lost (README "etcd"). bootstrap: true only while a generation forms for
    the first time; a member that can't reach the cluster otherwise refuses
    to start rather than found a new one. It is runtime: flipping it
    replaces no node. image: an etcd image by digest
    (quay.io/coreos/etcd:vX@sha256:...) whose etcd and etcdctl replace
    Debian's on the nodes, so the nodes run the same build as members
    outside the module; null keeps Debian's. A change replaces the nodes.
  EOT
  type = object({
    generation       = optional(number, 1)
    external_members = optional(map(string), {})
    ca_crt           = string
    peer_ca_crt      = string
    member_certs     = map(object({ crt = string, key = string }))
    server_certs     = map(object({ crt = string, key = string }))
    client           = object({ crt = string, key = string })
    heartbeat_ms     = optional(number, 250)
    election_ms      = optional(number, 2500)
    bootstrap        = optional(bool, false)
    image            = optional(string)
  })
}

variable "images" {
  description = "Images with tag and digest: the release. Runtime: a change rolls canary first, never replaces a node."
  type = object({
    zitadel = string
    login   = string
    caddy   = string
  })
  validation {
    condition     = alltrue([for i in values(var.images) : can(regex("@sha256:[0-9a-f]{64}$", i))])
    error_message = "Every image carries its digest (name:tag@sha256:...): the nodes run nothing else."
  }
}

variable "images_previous" {
  description = <<-EOT
    Earlier releases the nodes may still run: the way back from a failed
    canary, and what a node rebuilt while a release is failed starts. A node
    runs only a release listed here or in images (the runtime key Terraform
    writes), never one that only etcd names: write access to etcd is not
    code execution on the nodes. Keep the release before the current one
    here when you bump images (README "Upgrades").
  EOT
  type = list(object({
    zitadel = string
    login   = string
    caddy   = string
  }))
  default = []
  validation {
    condition     = alltrue([for r in var.images_previous : alltrue([for i in values(r) : can(regex("@sha256:[0-9a-f]{64}$", i))])])
    error_message = "Every image carries its digest (name:tag@sha256:...)."
  }
}

variable "secrets" {
  description = "Generate once and keep them somewhere safer than the state (they land in it anyway, see README \"What's in the state\"). The masterkey is exactly 32 characters and can never change."
  type = object({
    masterkey           = string
    login_cookie_secret = string
    admin_password      = string
    pg_superuser        = string
    pg_replication      = string
    pg_rewind           = string
    pg_zitadel          = string
    pg_audit            = string
    patroni_rest        = string
    pgbackrest_cipher   = string
  })
  sensitive = true
  validation {
    condition     = length(var.secrets.masterkey) == 32
    error_message = "ZITADEL's masterkey is 32 characters."
  }
  # ZITADEL's default password complexity policy (8+ characters, upper,
  # lower, digit, symbol) applies to the first admin too: a password
  # without a symbol passes init and then fails setup at its first-instance
  # step (Errors.User.PasswordComplexityPolicy.HasSymbol) on every retry,
  # so no instance and no login token, after the certificate (2026-12-11).
  validation {
    condition = alltrue([
      length(var.secrets.admin_password) >= 8,
      can(regex("[A-Z]", var.secrets.admin_password)),
      can(regex("[a-z]", var.secrets.admin_password)),
      can(regex("[0-9]", var.secrets.admin_password)),
      can(regex("[^A-Za-z0-9]", var.secrets.admin_password)),
    ])
    error_message = "admin_password must meet ZITADEL's default password policy: 8+ characters with an uppercase letter, a lowercase letter, a digit and a symbol."
  }
}

variable "first_instance" {
  description = "The first instance's org and human admin (password from secrets.admin_password, changed at first login)."
  type = object({
    org_name       = optional(string, "admin")
    admin_username = optional(string, "bootstrap-admin")
  })
  default = {}
}

variable "certificate" {
  description = <<-EOT
    How each node gets its certificate. acme: the node gets its own with lego
    by HTTP-01, for the domain and its own name (<name>-a.<domain>), once
    acme_enabled is true; Caddy serves the challenges on port 80 and hands a
    token it doesn't have to the peer over WireGuard (both nodes answer the
    domain). No DNS key on the nodes. static: a certificate you renew
    yourself, with both node names in it (fixed at boot: a new one means new
    nodes). Exactly one.
  EOT
  type = object({
    acme = optional(object({
      email  = optional(string, "")
      server = optional(string, "https://acme-v02.api.letsencrypt.org/directory")
    }))
    static = optional(object({ crt = string, key = string }))
  })
  sensitive = true
  validation {
    condition     = (var.certificate.acme == null) != (var.certificate.static == null)
    error_message = "Set exactly one of certificate.acme and certificate.static."
  }
}

variable "acme_enabled" {
  description = "Runtime, no roll: whether the nodes may ask Let's Encrypt for their certificate (certificate.acme). False until the A/AAAA records for the domain and both node names exist, so neither Let's Encrypt nor a node looks a name up before it's there (a negative answer stays cached for the zone's minimum TTL). Failures back off: 10 minutes, doubling, 6 hours at most."
  type        = bool
  default     = false
}

variable "lego_image" {
  description = "lego, by digest (zitadel-acme runs it without capabilities)."
  type        = string
  # renovate: datasource=docker depName=goacme/lego
  default = "docker.io/goacme/lego:v5.9.0@sha256:25e4405a2a400f7d6a2b2802659b72972555805eb9b91a634def160cf69a47ef"
}

variable "login_pat" {
  description = "The login UI's token (machine user login-client), runtime. Empty at the first bring-up: ZITADEL's init writes it on the node that ran init; copy it here from that node (README \"First bring-up\") so the other node, and any rebuilt one, has it. Never kept in etcd."
  type        = string
  default     = ""
  sensitive   = true
}

variable "egress_tcp_ports" {
  description = "Extra outbound TCP ports, beyond DNS, HTTP(S) and the backup repos' ports: SMTP by default (465, 587)."
  type        = list(number)
  default     = [465, 587]
}

variable "admin_access" {
  description = <<-EOT
    Who reaches everything that isn't the login path (the console, the admin,
    management, auth and v2 APIs): CIDRs, plus DNS names each node resolves
    every minute (a dynamic home address). Everyone else gets 403 there; the
    login flow (OIDC, SAML, the login UI, IdP callbacks, branding assets)
    stays public. Your Terraform, your apps' service users and your browser
    for the console all need to come from here.
  EOT
  type = object({
    cidrs     = list(string)
    dns_names = optional(list(string), [])
  })
  validation {
    condition = alltrue([for cidr in var.admin_access.cidrs :
      can(cidrhost(cidr, 0)) && try(tonumber(split("/", cidr)[1]) > 0, false)
    ])
    error_message = "Use explicit admin CIDRs. A /0 would expose the admin endpoints to everyone."
  }
}

variable "public_paths" {
  description = "Paths open to everyone. The default is what browsers and relying parties need on v4 with the login UI v2."
  type        = list(string)
  default = [
    "/.well-known/*",
    "/oauth/v2/*",
    "/oidc/v1/*",
    "/saml/v2/*",
    "/idps/callback",
    "/idps/callback/*",
    "/assets/v1/*",
  ]
}

variable "rate_limit" {
  description = "New HTTPS connections per source address (nftables meter). A burst past it is dropped; ZITADEL's lockout policy is the real brute-force guard."
  type = object({
    per_second = optional(number, 50)
    burst      = optional(number, 200)
  })
  default = {}
}

variable "backup_repos" {
  description = <<-EOT
    pgBackRest repositories (1 to 4), all encrypted client-side with
    secrets.pgbackrest_cipher. WAL goes to every repo; a full backup weekly
    and a differential daily from the Patroni leader. A repo on plain HTTP
    (a Garage or MinIO on a private network) goes through a local TLS
    tunnel: pgBackRest only speaks HTTPS. Restore and replica creation try
    the repos in order.
  EOT
  type = list(object({
    name           = string
    endpoint       = string
    port           = optional(number, 443)
    plain_http     = optional(bool, false)
    region         = string
    bucket         = string
    access_key     = string
    secret_key     = string
    uri_style      = optional(string, "path")
    path           = optional(string, "/zitadel-ha")
    retention_days = optional(number, 30)
  }))
  sensitive = true
  validation {
    condition     = length(var.backup_repos) >= 1 && length(var.backup_repos) <= 4
    error_message = "One to four backup repositories."
  }
}

variable "archive_push_queue_max" {
  description = "WAL pgBackRest keeps on the node while a repo is unreachable. Past it, the WAL is dropped for that outage (Postgres keeps running, point-in-time recovery has a gap until the next backup). Size it against the disk."
  type        = string
  default     = "3GiB"
}

variable "db" {
  description = "generation: bump it to restore the whole database from the backups (both nodes lost); see README \"Rebuild everything\"."
  type = object({
    generation           = optional(number, 1)
    shared_buffers       = optional(string, "256MB")
    effective_cache_size = optional(string, "768MB")
  })
  default = {}
}

variable "logs" {
  description = "Optional: ship the journal (host, containers, security events, access log) with Vector to an HTTP endpoint, newline-delimited JSON, basic auth."
  type = object({
    url      = string
    user     = string
    password = string
  })
  default   = null
  sensitive = true
}

variable "vector" {
  description = "Vector's .deb, pinned by version and sha256 (the release's SHA256SUMS line for vector_<version>-1_amd64.deb)."
  type = object({
    version = string
    sha256  = string
  })
  default = {
    # renovate: datasource=github-releases depName=vectordotdev/vector extractVersion=^v(?<version>.+)$
    version = "0.63.0"
    sha256  = "e895864f73aecf91aa0dd568715cbe7baa95746cd04480200e66157a832a1bcd"
  }
}

variable "audit_enabled" {
  description = "Ship ZITADEL's security events (logins, lockouts, admin grants, keys) as JSON lines to the journal. Turn on after any bulk import: it starts at the event store's head."
  type        = bool
  default     = false
}

variable "zitadel_env" {
  description = "Extra ZITADEL_* settings for every node (SMTP is set in the console)."
  type        = map(string)
  default     = {}
}

variable "debug_ssh" {
  description = "Off in normal life: the nodes are rebuilt, never logged into. On, it keeps openssh and adds a 'debug' user, port 22 from from_cidr only. cloud-init runs at first boot: flipping it means a rebuild."
  type = object({
    enabled    = bool
    from_cidr  = optional(string, "")
    public_key = optional(string, "")
  })
  default = { enabled = false }
}

variable "tags" {
  type    = list(string)
  default = []
}
