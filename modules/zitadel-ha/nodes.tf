module "render" {
  source          = "./render"
  name            = var.name
  domain          = var.domain
  nodes           = var.nodes
  wireguard       = var.wireguard
  cluster_sources = var.cluster_sources
  etcd            = var.etcd
  images          = var.images
  images_previous = var.images_previous
  host = {
    instance_type       = var.instance_type
    image               = var.image
    root_volume_size_gb = var.root_volume_size_gb
  }
  secrets                = var.secrets
  first_instance         = var.first_instance
  certificate            = var.certificate
  lego_image             = var.lego_image
  login_pat              = var.login_pat
  acme_enabled           = var.acme_enabled
  egress_tcp_ports       = var.egress_tcp_ports
  admin_access           = var.admin_access
  public_paths           = var.public_paths
  rate_limit             = var.rate_limit
  backup_repos           = var.backup_repos
  archive_push_queue_max = var.archive_push_queue_max
  db                     = var.db
  logs                   = var.logs
  vector                 = var.vector
  audit_enabled          = var.audit_enabled
  zitadel_env            = var.zitadel_env
  debug_ssh              = var.debug_ssh
  endpoints              = { for k in local.ids : k => scaleway_instance_ip.v4[k].address }
}

locals {
  ids          = sort(keys(var.nodes))
  names        = module.render.names
  etcd_members = module.render.etcd_members
}

# One security group per node, its rules as that node booted: they change
# only when the node is replaced (the roll), like the rest of its
# configuration. A plain apply leaves them alone (ignore_changes), and the
# plan guard fails one that would touch them.
resource "scaleway_instance_security_group" "node" {
  for_each                = var.nodes
  name                    = local.names[each.key]
  zone                    = each.value.zone
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"
  # Scaleway blocks outbound SMTP (25, 465, 587) on every instance unless
  # this is off; ZITADEL's mails then time out on the dial (2026-12-11:
  # Errors.SMTP.CouldNotDialTLS to the TEM relay on 465). The nodes' own
  # nftables still let only egress_tcp_ports out.
  enable_default_security = false
  # The rules belong to scaleway_instance_security_group_rules.node. Without
  # the ignore, the group reads them back as inline rules and plans to delete
  # them (public 443 and the 51820 wg-id); the 2026-12-11 plan guard caught it.
  lifecycle {
    ignore_changes = [inbound_rule, outbound_rule]
  }
}

resource "scaleway_instance_security_group_rules" "node" {
  for_each          = var.nodes
  security_group_id = scaleway_instance_security_group.node[each.key].id

  dynamic "inbound_rule" {
    for_each = ["0.0.0.0/0", "::/0"]
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 443
      ip_range = inbound_rule.value
    }
  }
  # Port 80: the ACME HTTP-01 challenges (nftables hands them to Caddy's
  # 8880), and a redirect to HTTPS for anything else. The lab has no
  # security group, so it never caught that this was missing (2026-12-11).
  dynamic "inbound_rule" {
    for_each = ["0.0.0.0/0", "::/0"]
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 80
      ip_range = inbound_rule.value
    }
  }
  # WireGuard: peers may sit behind dynamic addresses.
  dynamic "inbound_rule" {
    for_each = ["0.0.0.0/0", "::/0"]
    content {
      action   = "accept"
      protocol = "UDP"
      port     = var.wireguard.port
      ip_range = inbound_rule.value
    }
  }
  dynamic "inbound_rule" {
    for_each = var.debug_ssh.enabled ? [var.debug_ssh.from_cidr] : []
    content {
      action   = "accept"
      protocol = "TCP"
      port     = 22
      ip_range = inbound_rule.value
    }
  }

  lifecycle {
    ignore_changes       = [inbound_rule]
    replace_triggered_by = [scaleway_instance_server.node[each.key].id]
  }
}

# Reserved addresses: a rebuilt node keeps them, so DNS and every
# WireGuard peer's endpoint stay valid.
resource "scaleway_instance_ip" "v4" {
  for_each = var.nodes
  type     = "routed_ipv4"
  zone     = each.value.zone
}

resource "scaleway_instance_ip" "v6" {
  for_each = var.nodes
  type     = "routed_ipv6"
  zone     = each.value.zone
}

resource "scaleway_instance_server" "node" {
  for_each          = var.nodes
  name              = local.names[each.key]
  type              = var.instance_type
  image             = var.image
  zone              = each.value.zone
  security_group_id = scaleway_instance_security_group.node[each.key].id
  # The boot configuration's hash, as the node was created: the roll
  # compares it with module.render's (outputs config_hashes).
  tags   = concat(["zitadel-ha", "zitadel-ha-config=${module.render.config_hash[each.key]}"], var.tags)
  ip_ids = [scaleway_instance_ip.v4[each.key].id, scaleway_instance_ip.v6[each.key].id]

  root_volume {
    size_in_gb  = var.root_volume_size_gb
    volume_type = "l_ssd"
  }

  # Boot keys, read once by the node (user_data needs a privileged source
  # port: root on the host only, not the containers, which run without
  # capabilities).
  user_data = module.render.user_data[each.key]

  lifecycle {
    # Scaleway refused a 16th user_data key on a server (2026-12-11, an
    # undocumented limit): five keys today, at most 8 (render/main.tf).
    # The size cap holds each key under 64 KiB.
    precondition {
      condition     = length(module.render.user_data_sizes[each.key]) + 1 <= local.user_data_max_keys
      error_message = "A node would get ${length(module.render.user_data_sizes[each.key]) + 1} user_data keys (runtime included): Scaleway refuses a server's 16th key and we keep it at ${local.user_data_max_keys}. Group new boot files into boot-scripts, boot-config or boot-secrets (render/main.tf)."
    }
    precondition {
      condition     = alltrue([for n, b in module.render.user_data_sizes[each.key] : b <= local.user_data_max_bytes])
      error_message = "A user_data key is over ${local.user_data_max_bytes} bytes: ${jsonencode(module.render.user_data_sizes[each.key])}. Split the group (render/main.tf)."
    }
    # Immutable nodes: a configuration change never touches a running node
    # and never replaces one in a plain apply. The roll replaces them one at
    # a time (`terraform apply -replace=...`, README "Changes"); the runtime
    # key below carries what may move on a running node.
    ignore_changes = [user_data, tags, image, type, root_volume]
  }
}

# What may move on a running node: the release (images), the login UI's
# token, etcd's bootstrap switch and the desired configuration hash.
resource "scaleway_instance_user_data" "runtime" {
  for_each  = var.nodes
  server_id = scaleway_instance_server.node[each.key].id
  zone      = each.value.zone
  key       = "runtime"
  value     = module.render.runtime[each.key]
}

locals {
  # Margin under Scaleway's undocumented 15-key limit (seen 2026-12-11).
  user_data_max_keys  = 8
  user_data_max_bytes = 65536
}
