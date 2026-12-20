# Access plane: LAN VIP, `ext.esselius.dev`, split DNS and ingress

**Status:** direction agreed 2026-12-18; **not implemented yet**. Host-side
tracking: beads epic `homelab-akq` (`homelab-akq.1`–`homelab-akq.8`).
Workload/dev side:
[`nix-workloads/docs/access-plane.md`](https://github.com/esselius/nix-workloads/blob/main/docs/access-plane.md),
epic `nix-workloads-lat`.

This document is the canonical record of why the access plane is changing.
The current config is described in the README; this document describes the
target and the decisions already made.

## Goals

- **Split internal service discovery from client access.**
  `int.esselius.dev` is for workloads and hosts only;
  `ext.esselius.dev` is the client-facing namespace (VPN/LAN only) and every
  name points at one entrypoint.
- **Only one LAN entrypoint is reachable from VPN:** a keepalived VRRP VIP
  carrying the ingress and the access resolver. The internal workload
  backplane (`incusbr-vpn`, `incusbr0`) is not routed from VPN.
- **No duplicated DNS facts.** Generate both zones from one source instead of
  running Incus AXFR plus static `cache`/`monitoring`/SRV records, and remove
  the `rpi5-4gb` → `rpi5-8gb` forwarding dependency.
- **Dev parity.** Keep Colima as the dev host, but serve the same split zones
  and resolve `ext.dev.esselius.dev` through a macOS scoped resolver instead of
  the `/etc/hosts` block.
- **Make migration less client-visible.** Clients only use access names and
  the VIP; moving a workload changes internal plumbing, not client config.

## Non-goals / explicit decisions

- **No WireGuard VIP.** Keepalived owns a **LAN** address on `end0`. The ASUS
  router's per-peer WireGuard `AllowedIPs` are static and cannot follow a
  moving WG address; a LAN VIP works because gratuitous ARP moves the router's
  next hop with the master. Keepalived health-checks the local ingress.
- **`ext.esselius.dev` is VPN/LAN only.** It is not publicly delegated and has
  no public records. Public `esselius.dev` remains the public/ACME zone.
  Public resolvers return NXDOMAIN for `ext`; clients must use the access
  resolver (VIP). A Let's Encrypt DNS-01 wildcard still works because the
  `_acme-challenge.ext` TXT record can live in the public `esselius.dev` zone
  at GoDaddy without delegating `ext`.
- **No new cluster.** Clustering remains out of scope (a two-node Cowsql/Raft
  cluster has no quorum tolerance). Autonomy/failover stays in beads
  `homelab-r01` / `nix-workloads-*`; this plan does not rely on it.
- **Keep Colima for dev.** No NixOS dev-host VM is required for this plan; the
  Colima resolver remains script-managed but is fed by the shared generator.

## Current state (why this exists)

As of 2026-12-18:

- `int.esselius.dev` is both the service-discovery zone and the external
  client-facing names. It is an Incus network zone managed by
  `nix-workloads/terraform/dns` from `inventory.nix`; Incus serves only AXFR, so
  `rpi5-8gb`'s Unbound (`modules/dns.nix`) is the secondary at
  `127.0.0.1:1053`, and `rpi5-4gb` forwards `int.esselius.dev` to `10.6.0.3`.
- Static `cache`/`monitoring` A records and the `_mqtt._tcp` SRV record live in
  `modules/site.nix` as Unbound `local-data`, duplicating service data from the
  zone.
- VPN clients use the host WireGuard addresses as DNS (`10.6.0.3` on
  `rpi5-8gb`, `10.6.0.5` on `rpi5-4gb`) and reach `10.43.0.0/24` and
  `10.43.1.0/24` directly because the router's per-peer `Allow IPs (Server)`
  includes those subnets and the host forwards `wg0` to the backplane.
- Each host has its own `incusbr-vpn` subnet (`10.43.0.0/24` on `rpi5-8gb`,
  `10.43.1.0/24` on `rpi5-4gb`) with `ipv4.nat = false` and an uplink-only
  masquerade to `end0`; a workload move changes its `10.43.x` address and the
  zone must follow `ipFor`.
- Dev runs `nix-workloads`' `dev-resolver-colima.sh` as a trial stopgap: Unbound
  in the Colima VM AXFRs the dev Incus zone from `127.0.0.1:1053`, and
  `dev-access` maps `*.dev.int.esselius.dev` to the VM address in a managed
  `/etc/hosts` block. There is no route from the Mac into the dev subnets.

## Target shape

```
VPN/LAN clients
   │  DNS = VIP; HTTP(S) = VIP
   ▼
<LAN VIP> on end0   (keepalived VRRP, active on one host)
   ├─ :53   access Unbound  -> ext.esselius.dev (* -> VIP), recursion
   └─ :443  host ingress    -> service.int.esselius.dev:<port>
                                   │
                              int.esselius.dev
                              (backplane only; 10.43.0.0/24, optionally shared VXLAN)
```

- The router never routes `10.42.x` or `10.43.x` to the Pis.
- Hosts and guests use the internal resolver; VPN/LAN clients use the access
  resolver on the VIP.
- `ext` is a wildcard; the ingress routes by Host/SNI. `int` is the actual
  service catalog.

### Zones

| Zone | Audience | Records | Delegation |
|------|----------|---------|------------|
| `int.esselius.dev` | workloads + hosts only | A for each service (`ipFor`), CNAME aliases (`idm` → `kanidm`, `cache` → `attic`), `_mqtt._tcp` SRV | none |
| `ext.esselius.dev` | VPN/LAN clients | wildcard `*` → VIP (optionally explicit names); SOA/NS | none (not public) |
| `esselius.dev` | public | public services/ACME only | existing public zone |

The access zone is intentionally almost empty: the ingress decides which
name maps to which internal service. There are no per-service `ext` A records
to update as workloads move, and no public records for `ext`.

### Resolvers

Run **two resolver roles** (either two Unbound instances on separate
addresses or one Unbound with views; pick during implementation and document
it):

- **Internal Unbound** binds the backplane address(es) + loopback, serves
  `int.esselius.dev` authoritatively and recurses for public names. ACL:
  backplane subnets and localhost only. No VPN access.
- **Access Unbound** binds the VIP + loopback, serves `ext.esselius.dev`
  (wildcard → VIP), recurses for public names, and explicitly refuses
  `int.esselius.dev`. ACL: LAN + WireGuard client subnet + loopback. Use
  `net.ipv4.ip_nonlocal_bind = 1` so the backup host can bind the VIP before
  failover.

Both hosts serve the generated zones independently, so either host answers
alone even if the other is down; there is **no AXFR** and no
`rpi5-4gb` → `rpi5-8gb` dependency. `systemd-resolved` keeps routing
`~int.esselius.dev` to the internal resolver; guests use the local host's
internal resolver (see `nix-workloads-93o`).

Once generated zones take over, turn off Incus's built-in DNS path
(`core.dns_address`, `dns.zone.forward`) and remove `terraform/dns` so there is
one authority.

### Data source of truth

- `int` is generated from the service catalog in
  `nix-workloads/inventory.nix` (service IP/last octet, DNS aliases,
  `https`), with the SRV record moved out of `modules/site.nix` into that
  catalog. `ext` is generated host-side from the VIP alone.
- **Do not copy service addresses into `modules/site.nix`.** The transport
  between repos is an implementation decision: either `nix-workloads` emits a
  generated zone/record artifact consumed by the hosts, or a shared site-data
  flake becomes the source (see the earlier site-extraction analysis).
- A deterministic SOA serial (for example a hash of the records) keeps the
  generated zone reproducible across hosts.

### LAN VIP and keepalived

- VIP: a LAN address on `end0`, outside the router's DHCP pool (`192.168.50.2`–
  `192.168.50.100`). A candidate is `192.168.50.110`; verify it is free and
  document the final address. Current static LAN addresses are `.150`/`.151`;
  the old `starbuck` keepalived VIP was `.200` (unused host).
- Both hosts run `services.keepalived` with **unicast** VRRP between their LAN
  addresses (`end0`), `rpi5-8gb` master (`priority = 150`), `rpi5-4gb` backup
  (`priority = 100`), `virtual_router_id = 51`, and a `vrrp_script` that checks
  the local ingress health endpoint.
- `services.keepalived.openFirewall` (or an explicit allow) permits VRRP
  between the hosts. The VIP is the only LAN address clients need for ingress
  and DNS.
- **Why not a WG VIP:** the router's WireGuard peer routes are static
  `AllowedIPs`; if the VIP moves between hosts the router's route does not.
  A LAN VIP moves through ARP.

### Ingress

- Run the ingress **on both hosts** (a host-level service, not a single
  workload instance), bound so it can answer on the VIP. Routing:
  `service.ext.esselius.dev` → `service.int.esselius.dev:<port>`, with backend
  names resolved at request time (not frozen at config load) and a local health
  endpoint for keepalived.
- TLS choice is still open; document one and use it consistently:
  - **Terminate** a `*.ext.esselius.dev` wildcard at the ingress and proxy to
    internal HTTP. A Let's Encrypt wildcard via DNS-01 through GoDaddy works
    without delegating `ext`; step-ca is the internal alternative. This avoids
    per-service `ext` certificates and makes the ingress the only TLS endpoint.
  - **SNI passthrough** like the dev `edge`: backends keep their own step-ca
    certificates and must present certificates valid for the `ext` names.
- Non-HTTP services (MQTT, etc.) need explicit TCP routers on the VIP or stay
  on the LAN/macvlan `eth1`; decide per service.
- The existing `*.x.esselius.dev` Incus UI/API names and the `:8443` exposure
  decision (`homelab-8ar.5`, closed as "LAN is trusted; reachable from LAN +
  VPN") are revisited as part of `homelab-akq.5` — either put the UI behind
  the VIP or keep it direct, deliberately.

### Router and firewall

- VPN client DNS = VIP (or the recorded fallback below); the access resolver
  answers `ext` and public names. `ext` is intentionally unreachable from
  clients using public DNS.
- Remove `10.42.0.0/24`, `10.42.1.0/24`, `10.43.0.0/24`, and `10.43.1.0/24`
  from the ASUS profile's per-peer **Allow IPs (Server)** (keep the host
  WireGuard `/32`s). On the Pis, stop trusting/forwarding `wg0` to the
  backplane (`incusbr0`, `incusbr-vpn`); keep intended host management ports
  and the VIP ports. Keep the existing per-host uplink masquerade for workload
  internet egress.
- **Prerequisite to verify first:** the ASUS VPN profile must accept a LAN
  address as client DNS and route the VIP to the Pis via **Access intranet**
  (`homelab-akq.1`). If it cannot, fall back to the host WireGuard resolver
  addresses (`10.6.0.3`/`10.6.0.5`) for DNS and keep the VIP for ingress only.
- **LAN exposure caveat:** ASUS "Access intranet" likely makes the whole LAN
  reachable from VPN clients, not just the VIP. The VIP firewall limits the
  VIP's own ports, but other LAN hosts remain reachable unless the router
  restricts them. If that is unacceptable, the alternative is a dedicated
  service VLAN; verify ASUS support before committing to that.
- Point the router's LAN DHCP DNS at the VIP (if supported) so LAN clients can
  resolve `ext`; otherwise configure the scoped resolver per client.

### Dev parity (Colima)

Keep Colima; the dev VIP is the Colima VM's address (the Mac already has a
connected route to it) and there is no VRRP in dev.

- Zones: `int.dev.esselius.dev` for dev guests and
  `ext.dev.esselius.dev` wildcard → dev VM address.
- `nix-workloads`' `dev-resolver-colima.sh` stops AXFRing the Incus zone and
  writes the generated `int.dev` and `ext.dev` zones instead; the bridge DHCP
  DNS points at the VM resolver. The access view refuses `int.dev`.
- The Mac uses a scoped resolver file
  (`/etc/resolver/ext.dev.esselius.dev` → VM address) instead of the managed
  `/etc/hosts` block; `dev-access-up`/`-down`/`-status` manage and verify it
  with `dig`. `int.dev` stays guest-only unless explicitly needed on the Mac.
- The dev `edge` ingress (a NixOS guest published on the VM address) routes
  `*.ext.dev.esselius.dev` to `*.int.dev.esselius.dev` with the same routing
  model/TLS choice as production where possible. The Mac still never routes
  into the dev subnets.
- Dev trust remains separate (`certs/dev/`, dev step-ca, dev-only age key).
- See `nix-workloads` `docs/access-plane.md` and epic `nix-workloads-lat`.

### Optional: shared VXLAN backplane

Only after the VIP/ingress path is live and the backplane is unrouted from
VPN, a shared internal L2 can span the hosts (e.g. an Incus bridge
`tunnel.*` VXLAN or a systemd-networkd VXLAN netdev) in `10.43.0.0/24`, never
routed from VPN. Because the router never sees `10.43.0.0/24`, there is no
multi-gateway VPN problem. Decide MTU (VXLAN over a 1500-byte LAN leaves
~1450), static guest configuration vs one DHCP server, and a single gateway
host vs a floating VRRP gateway. This gives stable internal service IPs and
removes cross-host WG routes; it is not required for the access plane.
Tracked as `homelab-akq.8`.

### Migration

Clients only use `ext` names and the VIP, so a workload move no longer changes
anything client-visible. Internal names may change (unless the VXLAN backplane
keeps IPs stable); the ingress resolves them at request time. The intrusive
parts of a move remain the instance/volume copy, Terraform state and guest SSH
key/sops re-key if the instance is recreated. A copy-based migration preserves
the rootfs, SSH host key, sops age key and service state; automate the snapshot,
copy, placement/state update and verification. See `nix-workloads-4xa`. A
two-node cluster remains deferred (no quorum tolerance).

## Rollout order

1. **Verify the ASUS prerequisite** — LAN VIP as VPN DNS and routed via Access
   intranet (`homelab-akq.1`).
2. **Generate `int` and `ext` zones** from one source, moving SRV into the
   service catalog and removing static bootstrap duplicates (`homelab-akq.2`).
3. **Split Unbound** into internal and access resolvers on both hosts
   (`homelab-akq.3`).
4. **Dev parity** — generated dev zones, scoped resolver, `ext.dev` edge
   ingress (`nix-workloads-lat.1`, `.2`). Can run alongside steps 2–3 and is
   the lowest-risk way to validate the split.
5. **Keepalived LAN VIP** (`homelab-akq.4`) and **host-level ingress**
   (`homelab-akq.5`); put one HTTP service behind `ext`.
6. **Remove the workload subnets from the VPN path** and update router/firewall
   (`homelab-akq.6`); verify direct internal access is gone.
7. **Checks and host test coverage** (`homelab-akq.7`).
8. **Optional shared VXLAN** and migration follow-ups (`homelab-akq.8`,
   `nix-workloads-4xa`).

## Verification checklist

- `dig @<VIP> service.ext.esselius.dev` → VIP;
  `dig @<VIP> int.esselius.dev` → refused; `dig @<VIP> example.com` resolves.
- From a guest/host: `dig @<internal> service.int.esselius.dev` resolves;
  `dig @<internal> service.ext...` is not the internal use case.
- From a VPN client: HTTP(S) to a service's `ext` name works;
  `ping 10.43.0.x` / `10.43.1.x` and `ssh` to workload addresses fail; host
  management access follows the accepted policy.
- `ip -4 addr show end0` shows the VIP on the master only; stopping the local
  ingress (health script) or keepalived moves the VIP to the backup; clients
  keep reaching services.
- `nix flake check` / eval checks for generated zones, resolver ACLs,
  keepalived config and firewall rules pass; `task verify` covers live checks.
- Dev: `dig @<VM> service.ext.dev.esselius.dev` resolves; the Mac resolves it
  through the scoped resolver with no `/etc/hosts` dev block; dev guests
  resolve `int.dev.esselius.dev`; `task dev-check`/`dev-status` pass.

## Open decisions

- Final VIP address and the ASUS LAN DNS/route result; whether broad LAN
  reachability from VPN is acceptable or a dedicated service VLAN is needed.
- TLS termination vs SNI passthrough at the ingress, and wildcard certificate
  source (Let's Encrypt DNS-01 vs step-ca).
- Which non-HTTP services need VPN access; disposition of the Incus UI/API.
- Zone data transport between `nix-workloads` and `nix-homelab-hosts`.
- Whether the router's LAN DHCP advertises the VIP as DNS.
- If the optional VXLAN is pursued: MTU, DHCP vs static guests, gateway design.

## Tracking

- Host epic: `homelab-akq` — `homelab-akq.1` ASUS verification,
  `.2` zone generation, `.3` split resolvers, `.4` keepalived VIP, `.5` ingress,
  `.6` VPN/backplane removal, `.7` checks + tests, `.8` optional VXLAN.
- Workload epic: `nix-workloads-lat` — `.1` dev split DNS, `.2` scoped resolver
  and `ext.dev` ingress.
- Related existing issues: `homelab-7dg.9` (host DNS survives default-host
  loss), `homelab-7dg.6` (host/workload contract), `homelab-8ar.5` (Incus
  exposure), `nix-workloads-93o` (guest resolver wiring),
  `nix-workloads-mqk` (networking docs), `nix-workloads-4xa` (stateful move).
