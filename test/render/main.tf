# Renders every node file for the test lab with the module's own render
# step (the same templates and inputs a real node gets): every boot key a
# node's metadata serves, and its runtime key. The Docker network
# (192.0.2.0/24) stands in for the internet, wg0 (10.77.0.0/24) runs as on
# Scaleway. Run from test/run.sh.
terraform {
  required_providers {
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

variable "db_generation" {
  type    = number
  default = 1
}

variable "etcd_generation" {
  type    = number
  default = 1
}

variable "etcd_bootstrap" {
  type    = bool
  default = true
}

variable "login_pat" {
  type      = string
  default   = ""
  sensitive = true
}

# The release, so run.sh can roll a broken one (canary test).
variable "caddy_image" {
  type    = string
  default = "docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
}

# The releases a node may still start besides the target (the way back).
variable "images_previous" {
  type    = list(object({ zitadel = string, login = string, caddy = string }))
  default = []
}

variable "repos" {
  description = "Which backup repos the nodes get: both, or only one (full-rebuild tests)."
  type        = list(string)
  default     = ["s3", "private"]
}

locals {
  s   = jsondecode(file("${path.module}/../out/secrets.json"))
  key = jsondecode(file("${path.module}/../out/garage-key.json"))
  net = "192.0.2"
  wg  = "10.77.0"
  all_repos = {
    # repo1: an HTTPS S3 (the lab Garage behind a TLS front, the test CA trusted).
    s3 = { name = "s3", endpoint = "s3.zitadel.test", region = "us-east-1", bucket = "repo1", access_key = local.key.access_key, secret_key = local.key.secret_key }
    # repo2: plain HTTP on the private network, through Caddy's loopback TLS.
    private = { name = "private", endpoint = "${local.net}.50", port = 9000, plain_http = true, region = "us-east-1", bucket = "repo2", access_key = local.key.access_key, secret_key = local.key.secret_key }
  }
}

variable "same_reboot_day" {
  description = "Both nodes on Tuesday: the module must refuse it."
  type        = bool
  default     = false
}

module "render" {
  source = "../../modules/zitadel-ha/render"
  name   = "zitadel"
  domain = "id.zitadel.test"
  nodes = {
    a = { zone = "lab-1", wg_address = "${local.wg}.11", wg_public_key = local.s.wg.a.pub, wg_private_key = local.s.wg.a.priv, reboot_days = "Tue", upgrade_time = "05:00", canary = true }
    b = { zone = "lab-2", wg_address = "${local.wg}.12", wg_public_key = local.s.wg.b.pub, wg_private_key = local.s.wg.b.priv, reboot_days = var.same_reboot_day ? "Tue" : "Wed", upgrade_time = "07:00" }
  }
  endpoints = { a = "${local.net}.11", b = "${local.net}.12" }
  wireguard = {
    peers = [{ name = "witness", public_key = local.s.wg.witness.pub, allowed_ips = ["${local.wg}.21/32"], endpoint = "${local.net}.21:51820" }]
  }
  cluster_sources = ["${local.wg}.0/24"]
  etcd = {
    generation       = var.etcd_generation
    bootstrap        = var.etcd_bootstrap
    external_members = { "witness-1" = "${local.wg}.21" }
    ca_crt           = local.s.etcd_ca
    peer_ca_crt      = local.s.etcd_peer_ca
    member_certs     = local.s.etcd_peer_certs
    server_certs     = local.s.etcd_server_certs
    client           = local.s.etcd_client
    # Docker on one laptop: LAN timings are fine.
    heartbeat_ms = 100
    election_ms  = 1000
  }
  images = {
    # renovate: datasource=docker depName=ghcr.io/zitadel/zitadel
    zitadel = "ghcr.io/zitadel/zitadel:v4.22.0@sha256:03f2e7d52ca60eee277cc8938b2fe65c4d72c19fe86fa9bfc43710e92939d322"
    # renovate: datasource=docker depName=ghcr.io/zitadel/zitadel-login
    login = "ghcr.io/zitadel/zitadel-login:v4.22.0@sha256:15f547506223991daf840057ab5e220e528e53576a8ce01f7178902901250d8f"
    # renovate: datasource=docker depName=docker.io/library/caddy
    caddy = var.caddy_image
  }
  images_previous        = var.images_previous
  host                   = { instance_type = "LAB", image = "lab-node", root_volume_size_gb = 20 }
  secrets                = local.s.secrets
  certificate            = { static = local.s.tls }
  login_pat              = var.login_pat
  admin_access           = { cidrs = ["${local.net}.60/32"] }
  backup_repos           = [for r in var.repos : local.all_repos[r]]
  archive_push_queue_max = "64MiB"
  db                     = { generation = var.db_generation }
  audit_enabled          = true
  # repo2 is plain HTTP on the lab network (192.0.2.50:9000), not over wg0
  # as on a real setup: the lab opens its port.
  egress_tcp_ports = [465, 587, 9000]
}

resource "local_sensitive_file" "node" {
  # Keys aren't secret, the contents are.
  for_each        = toset(nonsensitive(flatten([for k, files in module.render.user_data : [for f, c in files : "${k}/${f}"]])))
  filename        = "${path.module}/../out/node-${each.key}"
  content         = module.render.user_data[split("/", each.key)[0]][split("/", each.key)[1]]
  file_permission = "0644"
}

resource "local_sensitive_file" "runtime" {
  for_each        = toset(["a", "b"])
  filename        = "${path.module}/../out/node-${each.key}/runtime"
  content         = module.render.runtime[each.key]
  file_permission = "0644"
}
