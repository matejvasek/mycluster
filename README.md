# deploy-sno.sh

Deploy a Single-Node OpenShift (SNO) cluster on libvirt/KVM using the
agent-based installer. The script creates a dual-stack (IPv4 + IPv6) VM
with static networking behind a NAT'd libvirt network, applies custom
TLS certificates, and optionally installs LVM Storage and the internal
image registry.

Out of the box it needs nothing from your router: the node sits on a
private IPv4 subnet and a generated IPv6 ULA, and the host masquerades
both. That makes the cluster reachable only from the host — see
[Network routing](#network-routing) to put it on the LAN instead.

## Prerequisites

- `openshift-install` (download from [mirror.openshift.com](https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/))
- `oc` (OpenShift CLI)
- `virsh`, `virt-install` (libvirt/QEMU)
- `nmstatectl` (nmstate)
- A Red Hat pull secret at `./pull-secrets.json` ([cloud.redhat.com](https://console.redhat.com/openshift/install/pull-secret))
- TLS certificate and key at `./fullchain.pem` and `./privkey.pem` (optional)

### Network routing

By default the libvirt network uses `forward mode='nat'`: the host
masquerades the VM's traffic behind its own address, so the cluster
gets internet access with no router configuration at all. The cost is
that it is reachable **only from the host**, since nothing on the LAN
knows a route back to the VM subnet. Both address families are
masqueraded (`<nat ipv6='yes'/>`); libvirt NATs only IPv4 by default,
which would leave the ULA prefix with no path off the host.

This is the right default for a development or throwaway cluster, and
it pairs with the generated IPv6 ULA — neither depends on anything
outside this machine. If the cluster needs to be reachable from
elsewhere, you have two options.

**Forward the ports** (keeps NAT, no router changes) — see
[Exposing the cluster in NAT mode](#exposing-the-cluster-in-nat-mode)
below. Good when you only need the API and ingress.

**Or set `NETWORK_MODE=route`**, which makes the host a router for the
VM subnet rather than masquerading it. The node then has real,
directly-reachable addresses, but your router has to learn where they
live:

| Destination | Via (host machine) |
|-------------|-------------------|
| `10.0.200.0/24` | host's LAN IPv4 address |
| IPv6 prefix (`/64`) | host's link-local IPv6 address (`fe80::...`) |

Without those static routes, route mode leaves the VM with no internet
access *and* unreachable from the rest of the network — strictly worse
than the NAT default, so only switch if you can add them.

Route mode also wants a different `IPV6_PREFIX`. The default ULA is
reachable only on this host by design; to make the node addressable
from the LAN, override it with a prefix your network actually routes
(see [Configuration](#configuration)). Note that a prefix delegated by
an ISP will eventually rotate, and `machineNetwork` is fixed at install
time — see [Caveats](#caveats).

### Exposing the cluster in NAT mode

To reach the cluster from the LAN without giving up NAT, forward the
three public ports from the host to the node. Everything below is on
the **host**; the node needs no changes.

| Port | Serves |
|------|--------|
| `6443/tcp` | Kubernetes API (`api.<cluster>.<domain>`) |
| `443/tcp` | Ingress / routes |
| `80/tcp` | Ingress (redirects to 443) |

Pick the zone that holds your LAN interface, not the libvirt one:

```bash
ZONE=$(sudo firewall-cmd --get-zone-of-interface=eno1)   # your LAN NIC
```

`--add-forward-port` is IPv4-only, so IPv6 needs a rich rule:

```bash
for p in 6443 443 80; do
  sudo firewall-cmd --permanent --zone="$ZONE" \
    --add-forward-port="port=$p:proto=tcp:toaddr=10.0.200.10"
  sudo firewall-cmd --permanent --zone="$ZONE" \
    --add-rich-rule="rule family=ipv6 forward-port port=$p protocol=tcp to-port=$p to-addr=2001:db8::2"
done
```

DNAT alone is not enough. In NAT mode libvirt's own filter rules accept
only `RELATED,ESTABLISHED` traffic *into* the guest network and reject
everything else, so new inbound connections die after being
redirected — unlike route mode, which accepts them. Add a matching
allow (same `--direct` mechanism `restrict_vm_lan` uses):

```bash
sudo firewall-cmd --permanent --direct --add-rule ipv4 filter FORWARD 0 \
  -o virbr-ocp -d 10.0.200.10 -p tcp -m multiport --dports 80,443,6443 \
  -j ACCEPT
sudo firewall-cmd --permanent --direct --add-rule ipv6 filter FORWARD 0 \
  -o virbr-ocp -d 2001:db8::2 -p tcp -m multiport --dports 80,443,6443 \
  -j ACCEPT
sudo firewall-cmd --reload
```

Substitute your own node IPv6 for `2001:db8::2` above — with the
defaults it will be something like
`fdeb:5f2d:cc36:0000:d1f1:831a:7ea2:f7bc`. Run
`./deploy-sno.sh` with no arguments to see the resolved values, or
check `NODE_IPV6` in the generated `agent-config.yaml`.

Then point DNS at the **host**, not at the node — `api` and `*.apps`
must resolve to the host's LAN/public address, since that is the only
address the forwards listen on. (The DNS table in the next section
assumes route mode, where the node's own addresses are reachable.)
Ingress still routes correctly because this is plain L4 forwarding:
SNI, the `Host` header and the client's source address all survive.

Verify, from another machine:

```bash
curl -k -o /dev/null -w '%{http_code}\n' https://api.ocp.vms.home.arpa:6443/version
```

A `401` or `403` means the forward works (the API answered and refused
an unauthenticated caller); a hang or `Connection refused` means it did
not. To see what actually got installed:

```bash
sudo nft list table ip libvirt_network      # nftables backend (libvirt 10+)
sudo iptables -t nat -S | grep -- '--to-destination'
sudo iptables -S LIBVIRT_FWI                # iptables backend
```

Note that `firewall-cmd --reload` makes libvirt reinstall its own
rules, so re-check ordering after one.

### DNS

The libvirt network's dnsmasq automatically serves all required cluster
DNS records (`api`, `api-int`, `*.apps`). The `create_network` step also
configures systemd-resolved to route `*.BASE_DOMAIN` queries to dnsmasq,
so no external DNS setup is needed for the host to reach the cluster.

If other machines on the network need to resolve cluster names, point
these records at the node's IP addresses in your DNS server:

| Record | Example |
|--------|---------|
| `api.<cluster>.<domain>` | `api.ocp.vms.home.arpa` |
| `api-int.<cluster>.<domain>` | `api-int.ocp.vms.home.arpa` |
| `*.apps.<cluster>.<domain>` | `*.apps.ocp.vms.home.arpa` |

**Do not** create a `*.<cluster>.<domain>` wildcard record. The
installer queries `validateNoWildcardDNS.<cluster>.<domain>` and
expects NXDOMAIN; a wildcard makes it resolve and the installer refuses
to proceed. Even after installation, such a wildcard breaks pod DNS
resolution — with `ndots:5`, short names like `github.com` would
resolve as `github.com.<cluster>.<domain>` instead of falling through
to the real domain.

### TLS certificates

The certificate must include wildcard SANs for:
- `*.<cluster>.<domain>` (covers the API)
- `*.apps.<cluster>.<domain>` (covers application routes)

If no certificate files are present the script skips TLS configuration
and the cluster uses self-signed certificates.

## Configuration

All variables at the top of `deploy-sno.sh` can be overridden via
environment variables. Environment values take precedence over the
defaults in the script.

| Variable | Default | Description |
|----------|---------|-------------|
| `CLUSTER_NAME` | `ocp` | Cluster name |
| `BASE_DOMAIN` | `vms.home.arpa` | Base DNS domain |
| `IPV6_PREFIX` | ULA hashed from `BASE_DOMAIN` | IPv6 /64 prefix (node/gateway derived from this; see Notes) |
| `IPV6_DEFAULT_ROUTE` | `auto` | Give the node a `::/0` route? `auto` only if this host has one (see Notes) |
| `IPV4_SUBNET` | `10.0.200` | IPv4 /24 subnet (node/gateway derived from this) |
| `SSH_KEY` | *(empty)* | SSH public key for `core` user |
| `VM_VCPUS` | `12` | Virtual CPUs |
| `VM_RAM` | `32768` | Memory in MiB (minimum 16384) |
| `VM_DISK` | `120` | OS disk in GiB |
| `VM_DATA_DISK` | `80` | Data disk in GiB (for LVMS) |
| `NTP_SERVER` | `pool.ntp.org` | NTP server |
| `VM_NAME` | `<cluster>-sno` | Libvirt VM name (see Notes) |
| `NETWORK_NAME` | `ocp-net` | Libvirt network name |
| `NETWORK_MODE` | `nat` | Libvirt forward mode: `nat` or `route` (see Network routing) |
| `BRIDGE_MAC` | hashed from `BASE_DOMAIN` | Host bridge MAC (see Notes) |
| `NODE_MAC` | hashed from `CLUSTER_NAME.BASE_DOMAIN` | Node NIC MAC (see Notes) |

Example with environment overrides:

```bash
BASE_DOMAIN=example.com IPV6_PREFIX=2001:db8:1:2 SSH_KEY="$(cat ~/.ssh/id_ed25519.pub)" ./deploy-sno.sh
```

See the script header for the full list of variables (network CIDRs,
file paths, cluster-internal subnets, etc.).

### `.env` file

Rather than exporting variables on every invocation, put them in a
`.env` file next to the script. It is sourced (if present) before the
defaults are applied, which makes it the natural home for secrets and
host-specific values. It is listed in `.gitignore` and never committed.

```bash
# .env
SSH_KEY="$(cat ~/.ssh/id_ed25519.pub)"

BASE_DOMAIN='example.com'

IPV6_PREFIX="2001:0db8:8fcb:2cfe"
NODE_IPV6="${IPV6_PREFIX}:821b:f21e:0f82:c437"
GATEWAY_IPV6="${IPV6_PREFIX}:0739:388a:8839:36bd"
NETWORK_CIDR_V6="${IPV6_PREFIX}::/64"
NETWORK_PREFIX_V6="64"

NODE_IPV4="10.26.51.2"
GATEWAY_IPV4="10.26.51.1"
NETWORK_CIDR_V4="10.26.51.0/24"

# If GH login is desired
GITHUB_CLIENT_ID="xxx"
GITHUB_CLIENT_SECRET="$(secret-tool lookup name my-gh-secret)"
GITHUB_USERS="alice,bob"
```

Two things worth knowing:

- It is sourced as a shell script, so comments, quoting and command
  substitution all work. It is resolved **relative to the script**, like
  `pull-secrets.json` and the certificate files, so the working directory
  you launch from does not matter.
- A plain `VAR=value` in `.env` **overrides** a variable set on the
  command line, since `.env` is sourced first and the assignment
  clobbers the inherited value. Write `VAR="${VAR:-value}"` in `.env`
  instead if you want the command line to win.

## Usage

### Full deployment

```bash
./deploy-sno.sh
```

This runs all steps in order:

1. **preflight** -- check prerequisites, verify TLS SANs
2. **create_network** -- create a routed libvirt network with DNS host entries
3. **generate_configs** -- generate `install-config.yaml` and `agent-config.yaml`
4. **generate_iso** -- build the agent ISO (cached by config hash)
5. **create_vm** -- create and boot the VM (two disks, UEFI)
6. **wait_for_install** -- monitor the VM and wait for cluster completion
7. **apply_certs** -- apply custom TLS certificates to ingress and API server

### Individual steps

Any function can be run independently:

```bash
./deploy-sno.sh preflight
./deploy-sno.sh create_network
./deploy-sno.sh generate_configs
# ...
```

### Post-install optional steps

```bash
# Install LVM Storage operator (provides default StorageClass)
./deploy-sno.sh install_lvms

# Enable the internal image registry
./deploy-sno.sh enable_registry

# Create a developer user (non-admin, HTPasswd)
./deploy-sno.sh create_dev_user

# Create additional users
NEW_USER=alice NEW_USER_PASSWORD=s3cret ./deploy-sno.sh create_dev_user

# Or with a pre-hashed htpasswd entry (prompts for password)
NEW_USER_HTPASSWD="$(htpasswd -nB jdoe)" ./deploy-sno.sh create_dev_user

# Configure GitHub OAuth login (only listed users can log in)
GITHUB_CLIENT_ID=xxx GITHUB_CLIENT_SECRET=yyy GITHUB_USERS=alice,bob ./deploy-sno.sh setup_github_oauth

# Add more users later (existing mappings are preserved)
GITHUB_CLIENT_ID=xxx GITHUB_CLIENT_SECRET=yyy GITHUB_USERS=charlie ./deploy-sno.sh setup_github_oauth

# Re-apply host DNS routing after reboot (resolvectl settings are transient)
./deploy-sno.sh setup_dns

# Block the VM from reaching your LAN (keeps internet egress + inbound API)
./deploy-sno.sh restrict_vm_lan

# Apply to the running firewall only (transient, not persisted) — for testing
RESTRICT_PERMANENT=false ./deploy-sno.sh restrict_vm_lan

# Defaults block RFC1918 + IPv6 ULA (fc00::/7). Add your LAN's *global*
# IPv6 prefix too, since GUA is indistinguishable from the internet by range
RESTRICT_LAN_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7 2001:db8::/48" \
  ./deploy-sno.sh restrict_vm_lan

# Undo the restriction
./deploy-sno.sh unrestrict_vm_lan
```

## After deployment

```bash
export KUBECONFIG=./ocp-sno-install/auth/kubeconfig
oc get nodes
oc get clusterversion
oc get clusteroperators
```

The web console is available at `https://console-openshift-console.apps.<cluster>.<domain>`.

### Cluster lifecycle

```bash
# Shut down
sudo virsh shutdown ocp-sno

# Start
sudo virsh start ocp-sno

# Destroy and remove
sudo virsh destroy ocp-sno
sudo virsh undefine ocp-sno --nvram
sudo rm -f /var/lib/libvirt/images/ocp-sno.qcow2 \
           /var/lib/libvirt/images/ocp-sno-data.qcow2 \
           /var/lib/libvirt/images/ocp-sno.iso
sudo virsh net-destroy ocp-net
sudo virsh net-undefine ocp-net
```

The VM is named `<cluster>-sno`, so the commands above assume the
default `CLUSTER_NAME=ocp`. The network is *not* per cluster — leave it
alone if another cluster under the same `BASE_DOMAIN` is still using it.

## Caveats

- **Host memory**: Do not allocate more than roughly half of the host's
  RAM to the VM. For example, allocating 48 GiB on a 64 GiB host caused
  the OOM killer to terminate QEMU. The default 32 GiB leaves enough
  headroom for the host, libvirtd, and page cache.
- **Install timeout**: The first `wait-for install-complete` may time out
  (typically around 70% progress). This is normal for SNO. Re-running
  `./deploy-sno.sh wait_for_install` usually succeeds.
- **Host DNS after reboot**: The `setup_dns` resolvectl settings are
  transient and lost on reboot. Re-run `./deploy-sno.sh setup_dns` to
  restore host DNS routing for `*.BASE_DOMAIN` to the bridge dnsmasq.
- **Host DNS with VM off**: systemd-resolved won't route queries to the
  bridge dnsmasq when the bridge has no carrier (no VM connected). To
  work around this, attach a dummy interface to keep the bridge up:
  `ip link add dummy-ocp type dummy && ip link set dummy-ocp master virbr-ocp && ip link set dummy-ocp up`
  (also transient — lost on reboot).
- **Expired certificates after extended shutdown**: Kubelet client
  certificates (24h validity) expire if the VM is off for more than a
  day. On startup the kubelet falls back to `system:anonymous` and
  cannot register the node. Fix by approving the pending CSRs (may
  need two rounds):
  `oc get csr -o name | xargs oc adm certificate approve`
- **The IPv6 prefix is fixed at install time**: `machineNetwork` goes
  into `install-config.yaml` and the node's addresses are written
  statically into its ignition, so neither follows a prefix change.
  This is why the default is a ULA — it never rotates. If you override
  `IPV6_PREFIX` with a slice of an ISP delegation and that delegation
  later changes, the node keeps its old address on a bridge that no
  longer carries that prefix: IPv6 egress, IPv6 pod egress, and the
  node's IPv6 resolver all stop working. The cluster itself survives,
  because IPv4 is listed first in all three networks and so is the
  primary family — etcd, the API certs and the kubelet node IP key off
  the unchanged `10.x` address. Changing the IPv6 half back by hand is
  not supported; the supported path is the Lifecycle Agent's `IPConfig`
  CR, and the cheap path is a rebuild.
- **Firewall (VM to host)**: Firewalld's `libvirt-to-host` policy blocks
  traffic from the VM to services running on the host. If the VM needs
  to reach a host service, allow the port explicitly:
  `firewall-cmd --permanent --policy=libvirt-to-host --add-port=<port>/<proto>`
- **VM to LAN (lateral movement)**: `libvirt-to-host` only protects the
  host itself — the VM can still initiate connections to *other* devices
  on your LAN, in both forward modes. Masquerading does not contain it:
  that happens in `POSTROUTING`, after the `FORWARD` rules. If the cluster is exposed
  to the internet, run `./deploy-sno.sh restrict_vm_lan` to drop
  VM-initiated traffic to private ranges (internet egress and inbound
  connections such as the API still work). It installs firewalld direct
  rules; `RESTRICT_LAN_CIDRS` controls the blocked ranges (defaults cover
  RFC1918, CGNAT `100.64.0.0/10`, and IPv6 ULA `fc00::/7`). IPv6 LANs on
  *global* addresses can't be matched by range, so add your LAN's GUA
  prefix explicitly. Drop `100.64.0.0/10` if the node uses Tailscale.
- **Slow SSH to the node**: Fedora enables `GSSAPIAuthentication` by
  default. Because dnsmasq resolves `BASE_DOMAIN` to the node IP, the
  Kerberos library tries to reach a KDC on the node (port 88/udp),
  which gets silently dropped by the firewall — causing a multi-second
  timeout before SSH falls back to publickey. Fix by disabling GSSAPI
  in `~/.ssh/config`:
  ```
  Host *.vms.home.arpa
      GSSAPIAuthentication no
  ```

## Notes

- **MAC addresses**: Both MACs are hashed into the QEMU OUI (`52:54:00`)
  rather than hardcoded, and the seeds follow what each one identifies.
  `BRIDGE_MAC` comes from `BASE_DOMAIN`, because the bridge belongs to the
  network — every cluster under one domain shares the same bridge and so
  gets the same value. `NODE_MAC` comes from the full
  `CLUSTER_NAME.BASE_DOMAIN`, so each node on that shared bridge is
  distinct. The node MAC used to be a hardcoded `52:54:00:00:00:01`, which
  collided as soon as a second cluster existed — and since
  `agent-config.yaml` matches the node's interface *by MAC*, two identical
  MACs on one bridge fail in a confusing way. Pinning the *bridge* MAC
  matters for a different reason: the node's IPv6 default route points at
  the bridge's **link-local** address rather than at `GATEWAY_IPV6` —
  link-local survives the ISP rotating the delegated prefix, but it is
  EUI-64 of the bridge MAC, so letting libvirt regenerate that MAC on a
  `net-define` would silently leave the node without a default route.
  Neither value can be changed under a running cluster: a new `BRIDGE_MAC`
  invalidates the node's default-route next hop, and a new `NODE_MAC`
  stops `agent-config.yaml` matching the interface, so the node never gets
  its static addresses. Both are rebuild-time settings.
- **IPv6 prefix**: `IPV6_PREFIX` defaults to an RFC 4193 ULA —
  `fd` + a 40-bit global ID + subnet `0000`, leaving the rest of the
  `fdXX:XXXX:XXXX::/48` free. The global ID is hashed from `BASE_DOMAIN`
  for the same reason `BRIDGE_MAC` is: the prefix belongs to the network,
  which every cluster under one domain shares. RFC 4193 asks for a
  *randomly* generated global ID, and a hash gives the property that
  matters — two sites choosing independently will not collide — while
  adding one that `/dev/urandom` cannot: reproducibility. The prefix is
  written into the node's ignition at install time and cannot be changed
  afterwards without a re-IP, so re-rolling it on the next invocation
  would silently desync `generate_configs` from the running cluster.
  A ULA was chosen over a global prefix because a GUA has to come from
  somewhere, and both sources are bad defaults: `2001:db8::/32` is the
  documentation range and is not routable, while a slice of an ISP
  delegation eventually rotates. Override it for route mode.
- **Node address**: `NODE_IPV6` is `IPV6_PREFIX` plus a 64-bit interface
  identifier hashed from `CLUSTER_NAME.BASE_DOMAIN` — the same seed as
  `NODE_MAC`, and for the same reason. It used to be a fixed `::2`, which
  is unique only *within* a prefix, and the prefix is seeded on
  `BASE_DOMAIN` alone: two clusters under one domain share the bridge,
  share the `/64`, and would both claim `::2`. The hash is taken as a
  whole 64-bit identifier rather than a short host part because the host
  part is the only field left to vary once the prefix is fixed, and 64
  bits make a collision unmeetable instead of merely unlikely. Three
  identifiers are reseeded rather than used: the all-zero subnet-router
  anycast address, `::1` (the bridge), and the top 128 of the `/64` that
  RFC 2526 reserves for subnet anycast. Like the prefix, this lands in
  the node's ignition at install time, so an existing cluster installed
  on the old `::2` must pin `NODE_IPV6` in `.env` before the next run.
- **VM name**: `VM_NAME` is `<cluster>-sno`, derived rather than fixed
  because the script treats the name as a claim on the host. Creating the
  VM begins by destroying, undefining and deleting the disks of whatever
  already answers to it, so that re-running the script is a rebuild rather
  than an error. Under a constant name that is only true for one cluster:
  the second one silently eats the first. This is the one collision in
  this file that *succeeds* — a shared MAC or a shared address fails the
  install, which is recoverable. Unlike the other derived values the
  default is not hashed, because the name is something you type into
  `virsh console`, and `CLUSTER_NAME` already identifies the cluster. It
  keys on `CLUSTER_NAME` alone, so two clusters sharing a name under
  different domains still collide; override `VM_NAME` for that. With the
  default `CLUSTER_NAME=ocp` the value is `ocp-sno`, exactly what the name
  used to be hardcoded to, so nothing moves for a default install. If you
  already run a non-default `CLUSTER_NAME`, your VM is still called
  `ocp-sno` and the script will no longer find it — pin `VM_NAME` or
  `virsh domrename` it before the next run, or you will end up with two.
- **IPv6 default route**: `IPV6_DEFAULT_ROUTE=auto` gives the node a `::/0`
  only when this host has an IPv6 default route of its own to forward it to.
  The next hop is the bridge's link-local address, which is on-link, so a
  `::/0` pointing at a host that cannot forward is worse than no route at
  all: the node cannot tell the difference and every IPv6-only destination
  costs a full SYN timeout. With no `::/0` the kernel fails `connect()` with
  `ENETUNREACH` immediately and `getaddrinfo` drops the AAAA candidates, so
  IPv4 is tried first rather than last. Note this covers the node only —
  pods get their `::/0` from OVN-Kubernetes' CNI, pointing at the OVN
  gateway router, regardless of the host routing table. Unlike `IPV6_PREFIX`
  this is not frozen at install time: the route lands in a NetworkManager
  keyfile and can be changed later with a MachineConfig.
- **ISO caching**: The agent ISO is cached under `.iso-cache/` keyed by a
  hash of the install configs and the `openshift-install` version. Changing
  any config variable or upgrading the installer invalidates the cache.
- **VM auto-restart**: During installation RHCOS sometimes shuts off instead
  of rebooting. The script monitors the VM state and restarts it automatically.
- **Disk format**: Both disks use thin-provisioned qcow2 with `cache=writeback`.
  The OS disk size can exceed the host's free space thanks to `--check disk_size=off`.
- **LVMS**: The second data disk is used by LVM Storage for dynamic PV
  provisioning. The `install_lvms` function auto-detects the OCP version
  to select the correct operator channel.
- **Image registry**: Disabled by default on `platform: none`. The
  `enable_registry` function creates a 20 GiB RWO PVC (LVMS does not
  support RWX) and enables the registry with a single replica.

## File layout

```
.
├── deploy-sno.sh        # deployment script
├── .env                 # local configuration overrides (not committed)
├── pull-secrets.json    # Red Hat pull secret (not committed)
├── fullchain.pem        # TLS certificate chain (not committed)
├── privkey.pem          # TLS private key (not committed)
├── ocp-sno-install/     # generated install directory (not committed)
└── .iso-cache/          # cached agent ISOs (not committed)
```
