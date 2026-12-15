output "ipv4" {
  description = "Each node's public IPv4 (reserved: kept across a rebuild). A records for the domain."
  value       = { for k in local.ids : local.names[k] => scaleway_instance_ip.v4[k].address }
}

output "ipv6" {
  description = "Each node's public IPv6: <its reserved /64>::1, which the node adds itself (SLAAC's address changes with a rebuilt node's MAC). AAAA records for the domain."
  value       = { for k in local.ids : local.names[k] => cidrhost("${scaleway_instance_ip.v6[k].address}/64", 1) }
}

output "server_ids" {
  description = "Scaleway server IDs (zone/id): terminate one of these to rebuild that node."
  value       = { for k in local.ids : local.names[k] => scaleway_instance_server.node[k].id }
}

output "etcd_members" {
  description = "Every etcd member, name => address: the initial cluster witnesses need."
  value       = local.etcd_members
}

output "config_hashes" {
  description = "Per node: desired (what this configuration would boot) and booted (what the node was created with). They differ: replace that node, one at a time (README, Changes)."
  value = { for k in local.ids : local.names[k] => {
    desired = nonsensitive(module.render.config_hash[k])
    booted  = try(one([for t in scaleway_instance_server.node[k].tags : trimprefix(t, "zitadel-ha-config=") if startswith(t, "zitadel-ha-config=")]), "")
    id      = k
    ipv4    = scaleway_instance_ip.v4[k].address
    wg      = var.nodes[k].wg_address
    canary  = var.nodes[k].canary
  } }
}
