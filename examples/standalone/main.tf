# zitadel-ha on its own: two nodes and a third etcd member on a small VPS,
# so the cluster keeps a majority through one node down. Bring your own
# domain (HTTP-01) and an S3 bucket per backup repo.
#
#   See "First bring-up" in the README before the first apply.
#   then A/AAAA records for var.domain on both nodes' addresses.
terraform {
  required_version = ">= 1.10"
  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = ">= 2.40"
    }
  }
}

provider "scaleway" {
  zone   = "fr-par-1"
  region = "fr-par"
}

variable "domain" {
  type = string
}

variable "secrets" {
  description = "See modules/zitadel-ha variables.tf: generate once, keep them out of git (SOPS, a vault)."
  type        = any
  sensitive   = true
}

variable "wg" {
  description = "WireGuard keys: { a = { private, public }, b = { private, public }, witness_public = string }."
  type        = any
  sensitive   = true
}

variable "etcd_pki" {
  description = "Two CAs (README \"etcd\"): { ca_crt, peer_ca_crt, peers = { zitadel-a = { crt, key }, zitadel-b = ..., witness = ... }, servers = { same names }, client = { crt, key } }"
  type        = any
  sensitive   = true
}

variable "etcd_bootstrap" {
  description = "Only enable this to form a new etcd cluster. Turn it off once the members have joined."
  type        = bool
  default     = false
  validation {
    condition     = !var.etcd_bootstrap || var.login_pat == ""
    error_message = "Turn off etcd_bootstrap when setting the login token."
  }
}

variable "acme_enabled" {
  description = "False until the A/AAAA records for the domain and both node names exist (README \"First bring-up\"); then true, no roll."
  type        = bool
  default     = false
}

variable "login_pat" {
  description = "Empty for the first apply; then the token init wrote (README \"First bring-up\")."
  type        = string
  default     = ""
  sensitive   = true
}

variable "backup_repo" {
  description = "One S3 bucket for pgBackRest (endpoint, region, bucket, access_key, secret_key)."
  type        = any
  sensitive   = true
}

variable "admin_cidrs" {
  description = "Where your browser, Terraform and service users come from."
  type        = list(string)
}

module "zitadel" {
  source = "../../modules/zitadel-ha"

  domain = var.domain
  nodes = {
    a = { zone = "fr-par-1", wg_address = "10.77.0.11", wg_public_key = var.wg.a.public, wg_private_key = var.wg.a.private, reboot_days = "Tue,Thu,Sat", upgrade_time = "03:10", canary = true }
    b = { zone = "fr-par-2", wg_address = "10.77.0.12", wg_public_key = var.wg.b.public, wg_private_key = var.wg.b.private, reboot_days = "Wed,Fri,Sun", upgrade_time = "03:40" }
  }

  # The witness dials both nodes (no endpoint here).
  wireguard = {
    peers = [{ name = "witness", public_key = var.wg.witness_public, allowed_ips = ["10.77.0.21/32"] }]
  }
  cluster_sources = ["10.77.0.21/32"]

  etcd = {
    # true for the first apply only (README "etcd").
    bootstrap        = var.etcd_bootstrap
    external_members = { witness = "10.77.0.21" }
    ca_crt           = var.etcd_pki.ca_crt
    peer_ca_crt      = var.etcd_pki.peer_ca_crt
    member_certs     = var.etcd_pki.peers
    server_certs     = var.etcd_pki.servers
    client           = var.etcd_pki.client
  }

  images = {
    # renovate: datasource=docker depName=ghcr.io/zitadel/zitadel
    zitadel = "ghcr.io/zitadel/zitadel:v4.22.0@sha256:03f2e7d52ca60eee277cc8938b2fe65c4d72c19fe86fa9bfc43710e92939d322"
    # renovate: datasource=docker depName=ghcr.io/zitadel/zitadel-login
    login = "ghcr.io/zitadel/zitadel-login:v4.22.0@sha256:15f547506223991daf840057ab5e220e528e53576a8ce01f7178902901250d8f"
    # renovate: datasource=docker depName=docker.io/library/caddy
    caddy = "docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
  }

  secrets      = var.secrets
  certificate  = { acme = {} }
  acme_enabled = var.acme_enabled
  login_pat    = var.login_pat
  admin_access = { cidrs = var.admin_cidrs }
  backup_repos = [merge(var.backup_repo, { name = "s3" })]
}

output "ipv4" {
  value = module.zitadel.ipv4
}

output "ipv6" {
  value = module.zitadel.ipv6
}

# The witness: any small box with WireGuard to both nodes and etcd 3.5, with
# its peer and server certificates only (README "A witness").
output "etcd_members" {
  value = module.zitadel.etcd_members
}
