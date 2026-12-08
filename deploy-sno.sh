#!/bin/bash
# Deploy Single-Node OpenShift on libvirt/KVM (dual-stack, agent-based installer)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Overrides live next to the script, like every other file it reads, so the
# run does not depend on the working directory you launched it from.
[ -f "${SCRIPT_DIR}/.env" ] && source "${SCRIPT_DIR}/.env"

# Derive a stable, locally administered MAC (QEMU OUI) from an arbitrary seed,
# so repeated runs and parallel clusters on one host never collide.
stable_mac() {
  printf '52:54:00:%s\n' \
    "$(printf '%s' "$1" | sha256sum | sed 's/\(..\)\(..\)\(..\).*/\1:\2:\3/')"
}

# Derive an interface's IPv6 link-local from its MAC (EUI-64, U/L bit flipped).
mac_to_lla() {
  local m="${1//:/}" b0 b1 b2 b3 b4 b5
  b0=$((0x${m:0:2} ^ 2)); b1=$((0x${m:2:2})); b2=$((0x${m:4:2}))
  b3=$((0x${m:6:2}));     b4=$((0x${m:8:2})); b5=$((0x${m:10:2}))
  printf 'fe80::%x:%x:%x:%x\n' $(( (b0<<8)|b1 )) $(( (b2<<8)|0xff )) \
                               $(( 0xfe00|b3 ))  $(( (b4<<8)|b5 ))
}

# Derive an RFC 4193 ULA /64 from a seed: fd + 40-bit global ID + subnet 0,
# leaving the rest of the fdXX:XXXX:XXXX::/48 free for other subnets.
#
# RFC 4193 asks for a *randomly* generated global ID, and a hash satisfies the
# property that actually matters — that two sites picking independently will
# not collide. What it adds is reproducibility, which is not optional here: the
# prefix is written into the node's ignition at install time and cannot be
# changed afterwards without a re-IP, so re-rolling it on the next invocation
# would silently desync generate_configs from the running cluster. Seeded with
# BASE_DOMAIN for the same reason BRIDGE_MAC is: the prefix belongs to the
# network, and every cluster under one domain shares a bridge.
stable_ula() {
  local h
  h="$(printf '%s' "$1" | sha256sum)"
  printf 'fd%s:%s:%s:0000\n' "${h:0:2}" "${h:2:4}" "${h:6:4}"
}

# Derive a 64-bit interface identifier from a seed, as the low four groups of
# an address inside a /64.
#
# A fixed ::2 is only unique per prefix, and the prefix is seeded on
# BASE_DOMAIN while NETWORK_NAME is fixed — so two clusters under one domain
# share the bridge and the /64, and would both claim ::2. stable_mac already
# disambiguates them on CLUSTER_NAME.BASE_DOMAIN; this does the same for the
# address, which is the half that actually ends up in ignition.
#
# Three identifiers are not ours to hand out, so reseed rather than return
# them: all-zero is the subnet-router anycast address of every /64, ...::1 is
# the bridge, and RFC 2526 reserves the top 128 for subnet anycast. Each is
# unreachable in practice — the widest is 2^-57 — but a wrong address here
# surfaces as an unexplained install failure, not as a bad hash.
stable_iid() {
  local seed="$1" h iid
  while :; do
    h="$(printf '%s' "${seed}" | sha256sum)"
    # Clear the u/l bit. A hashed identifier is locally administered and must
    # not claim to carry a globally unique EUI-64.
    printf -v iid '%04x:%s:%s:%s' \
      "$(( 0x${h:0:4} & 0xfdff ))" "${h:4:4}" "${h:8:4}" "${h:12:4}"
    case "${iid}" in
      0000:0000:0000:0000|0000:0000:0000:0001|fdff:ffff:ffff:ff[89a-f]?)
        seed="${seed}#" ;;
      *)
        printf '%s\n' "${iid}"; return ;;
    esac
  done
}

# Whether the node should be given a ::/0 route (see IPV6_DEFAULT_ROUTE).
#
# A default route whose next hop is on-link is indistinguishable, from the
# node's side, from one that works: packets leave for the bridge and the host
# silently has nowhere to put them. Every IPv6-only destination then costs a
# full SYN timeout. With no ::/0 at all the kernel fails the connect() with
# ENETUNREACH immediately and getaddrinfo drops the AAAA candidates outright,
# so the IPv4 attempt happens first instead of last.
node_gets_ipv6_default_route() {
  case "${IPV6_DEFAULT_ROUTE}" in
    yes) return 0 ;;
    no)  return 1 ;;
    *)   [[ -n "$(ip -6 route show default 2>/dev/null)" ]] ;;
  esac
}

###############################################################################
# Configuration — adjust these to your environment
###############################################################################
CLUSTER_NAME="${CLUSTER_NAME:-ocp}"
BASE_DOMAIN="${BASE_DOMAIN:-vms.home.arpa}"

# IPv4 networking (routed via host to local network)
IPV4_SUBNET="${IPV4_SUBNET:-10.0.200}"
NODE_IPV4="${NODE_IPV4:-${IPV4_SUBNET}.10}"
GATEWAY_IPV4="${GATEWAY_IPV4:-${IPV4_SUBNET}.1}"      # host bridge IPv4
NETWORK_CIDR_V4="${NETWORK_CIDR_V4:-${IPV4_SUBNET}.0/24}"

# IPv6 networking. Defaults to a ULA derived from BASE_DOMAIN rather than a
# global prefix, because a GUA has to come from somewhere: either the
# documentation range 2001:db8::/32, which is not routable, or a slice of the
# ISP's delegation, which rotates — and machineNetwork is fixed at install
# time, so a rotation strands the node's IPv6 with no supported fix short of
# the Lifecycle Agent. A ULA is stable by construction and reaches the
# internet through the host's masquerade (see NETWORK_MODE).
IPV6_PREFIX="${IPV6_PREFIX:-$(stable_ula "${BASE_DOMAIN}")}"
NODE_IPV6="${NODE_IPV6:-${IPV6_PREFIX}:$(stable_iid "${CLUSTER_NAME}.${BASE_DOMAIN}")}"
GATEWAY_IPV6="${GATEWAY_IPV6:-${IPV6_PREFIX}::1}"         # host bridge IPv6
DNS_SERVERS="${DNS_SERVERS:-[\"${GATEWAY_IPV6}\", \"${GATEWAY_IPV4}\"]}"  # YAML flow list; host forwards (DNS64+NAT64 upstream)
NETWORK_CIDR_V6="${NETWORK_CIDR_V6:-${IPV6_PREFIX}::/64}"
NETWORK_PREFIX_V6="${NETWORK_PREFIX_V6:-64}"
# Does the node get a ::/0 route? 'auto' gives it one only when this host has
# an IPv6 default route to forward it to; 'yes'/'no' decide for us. Unlike
# IPV6_PREFIX this is not frozen at install time — the route lands in a
# NetworkManager keyfile and can be changed later with a MachineConfig.
IPV6_DEFAULT_ROUTE="${IPV6_DEFAULT_ROUTE:-auto}"   # auto | yes | no
NTP_SERVER="${NTP_SERVER:-pool.ntp.org}"                  # public NTP pool (IPv4+IPv6)

# Libvirt
NETWORK_NAME="${NETWORK_NAME:-ocp-net}"
NETWORK_MODE="${NETWORK_MODE:-nat}"     # 'nat' (host-only, no router setup) or 'route' (LAN-reachable)
BRIDGE_NAME="${BRIDGE_NAME:-virbr-ocp}"
BRIDGE_MAC="${BRIDGE_MAC:-$(stable_mac "${BASE_DOMAIN}")}"
GATEWAY_LLA="${GATEWAY_LLA:-$(mac_to_lla "${BRIDGE_MAC}")}"   # bridge link-local
NODE_MAC="${NODE_MAC:-$(stable_mac "${CLUSTER_NAME}.${BASE_DOMAIN}")}"
# Per cluster, because create_vm destroys and undefines whatever already
# answers to this name and deletes its disks. A constant default makes a
# second cluster eat the first one instead of merely failing. CLUSTER_NAME
# must be a DNS label, so this is always a valid libvirt domain name.
VM_NAME="${VM_NAME:-${CLUSTER_NAME}-sno}"
VM_VCPUS="${VM_VCPUS:-12}"
VM_RAM="${VM_RAM:-32768}"        # MiB  (minimum 16384, 32768+ recommended)
VM_DISK="${VM_DISK:-120}"        # GiB  (OS)
VM_DATA_DISK="${VM_DATA_DISK:-80}"   # GiB  (storage / LVMS)
LIBVIRT_IMAGES="/var/lib/libvirt/images"

# Cluster-internal networks (dual-stack: IPv4 first, then IPv6)
CLUSTER_NETWORK_CIDR_V4="10.128.0.0/14"
CLUSTER_HOST_PREFIX_V4=23
CLUSTER_NETWORK_CIDR_V6="fd01::/48"
CLUSTER_HOST_PREFIX_V6=64
SERVICE_NETWORK_CIDR_V4="172.30.0.0/16"
SERVICE_NETWORK_CIDR_V6="fd02::/112"

# Files (relative to script directory; SCRIPT_DIR is set at the top)
PULL_SECRET_FILE="${PULL_SECRET_FILE:-${SCRIPT_DIR}/pull-secrets.json}"
SSH_KEY="${SSH_KEY:-}"  # set via environment or paste here
CERT_FILE="${CERT_FILE:-${SCRIPT_DIR}/fullchain.pem}"
KEY_FILE="${KEY_FILE:-${SCRIPT_DIR}/privkey.pem}"
INSTALL_DIR="${SCRIPT_DIR}/ocp-sno-install"

###############################################################################
# Derived values
###############################################################################
API_DOMAIN="api.${CLUSTER_NAME}.${BASE_DOMAIN}"
APPS_DOMAIN="apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
NODE_IFACE="enp1s0"   # default virtio NIC name in KVM guests

###############################################################################
# Preflight checks
###############################################################################
preflight() {
  echo "==> Preflight checks"
  local missing=()
  command -v openshift-install &>/dev/null || missing+=("openshift-install")
  command -v virsh            &>/dev/null || missing+=("virsh")
  command -v virt-install     &>/dev/null || missing+=("virt-install")
  command -v oc               &>/dev/null || missing+=("oc (openshift-client)")
  command -v nmstatectl       &>/dev/null || missing+=("nmstatectl (nmstate)")
  [[ -f "${PULL_SECRET_FILE}" ]] || missing+=("pull-secret (${PULL_SECRET_FILE})")
  [[ -n "${SSH_KEY}" ]]           || missing+=("SSH_KEY not set")
  if (( ${#missing[@]} )); then
    echo "ERROR: missing prerequisites: ${missing[*]}" >&2; exit 1
  fi
  echo "    all OK"

  # Verify TLS certificate covers the cluster domains
  if [[ -f "${CERT_FILE}" ]]; then
    echo "==> Verifying TLS certificate against cluster domains"
    local sans
    sans=$(openssl x509 -in "${CERT_FILE}" -noout -ext subjectAltName 2>/dev/null \
           | grep -oP 'DNS:[^,]+' | sed 's/DNS://g' || true)
    local warn=0
    # Check *.CLUSTER.DOMAIN (covers api.CLUSTER.DOMAIN)
    if ! echo "${sans}" | grep -qF "*.${CLUSTER_NAME}.${BASE_DOMAIN}"; then
      echo "    WARNING: cert does not cover *.${CLUSTER_NAME}.${BASE_DOMAIN} (needed for API)"
      warn=1
    fi
    # Check *.apps.CLUSTER.DOMAIN (covers app routes)
    if ! echo "${sans}" | grep -qF "*.${APPS_DOMAIN}"; then
      echo "    WARNING: cert does not cover *.${APPS_DOMAIN} (needed for routes)"
      warn=1
    fi
    if (( warn == 0 )); then
      echo "    cert OK"
    fi
  fi
}

###############################################################################
# Step 1 — Libvirt network
###############################################################################
create_network() {
  echo "==> Creating libvirt network '${NETWORK_NAME}' (forward mode: ${NETWORK_MODE})"
  if sudo virsh net-info "${NETWORK_NAME}" &>/dev/null; then
    echo "    network already exists, skipping"
    return
  fi

  # NAT masquerades IPv4 only unless asked otherwise, which would strand the
  # IPv6 side — a ULA prefix has no path off the host without NAT66.
  local forward_xml
  case "${NETWORK_MODE}" in
    route) forward_xml="<forward mode='route'/>" ;;
    nat)   forward_xml="<forward mode='nat'><nat ipv6='yes'/></forward>" ;;
    *) echo "ERROR: NETWORK_MODE must be 'route' or 'nat' (got '${NETWORK_MODE}')" >&2
       return 1 ;;
  esac

  local net_xml
  net_xml=$(mktemp /tmp/ocp-net-XXXXXX.xml)
  cat > "${net_xml}" <<XMLEOF
<network xmlns:dnsmasq='http://libvirt.org/schemas/network/dnsmasq/1.0'>
  <name>${NETWORK_NAME}</name>
  ${forward_xml}
  <bridge name='${BRIDGE_NAME}' stp='on' delay='0'/>
  <mac address='${BRIDGE_MAC}'/>
  <dns>
    <host ip='${NODE_IPV4}'>
      <hostname>sno.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
      <hostname>api.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
      <hostname>api-int.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
    </host>
    <host ip='${NODE_IPV6}'>
      <hostname>sno.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
      <hostname>api.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
      <hostname>api-int.${CLUSTER_NAME}.${BASE_DOMAIN}</hostname>
    </host>
  </dns>
  <ip address='${GATEWAY_IPV4}' netmask='255.255.255.0'/>
  <ip family='ipv6' address='${GATEWAY_IPV6}' prefix='${NETWORK_PREFIX_V6}'/>
  <dnsmasq:options>
    <dnsmasq:option value='listen-address=${GATEWAY_IPV4}'/>
    <dnsmasq:option value='listen-address=${GATEWAY_IPV6}'/>
    <dnsmasq:option value='address=/apps.${CLUSTER_NAME}.${BASE_DOMAIN}/${NODE_IPV4}'/>
    <dnsmasq:option value='address=/apps.${CLUSTER_NAME}.${BASE_DOMAIN}/${NODE_IPV6}'/>
    <dnsmasq:option value='local=/${CLUSTER_NAME}.${BASE_DOMAIN}/'/>
  </dnsmasq:options>
</network>
XMLEOF

  sudo virsh net-define "${net_xml}"
  sudo virsh net-start "${NETWORK_NAME}"
  sudo virsh net-autostart "${NETWORK_NAME}"
  rm -f "${net_xml}"

  setup_dns
  echo "    done"
}

###############################################################################
# Configure host DNS resolution via systemd-resolved (transient, re-runnable)
###############################################################################
setup_dns() {
  echo "==> Configuring host DNS resolution for ${BASE_DOMAIN}"
  sudo resolvectl dns "${BRIDGE_NAME}" "${GATEWAY_IPV4}" "${GATEWAY_IPV6}"
  sudo resolvectl domain "${BRIDGE_NAME}" "~${BASE_DOMAIN}"
  sudo resolvectl default-route "${BRIDGE_NAME}" false
  echo "    queries for *.${BASE_DOMAIN} routed to dnsmasq on ${BRIDGE_NAME}"
}

###############################################################################
# Step 2 — Generate install-config.yaml + agent-config.yaml
###############################################################################
generate_configs() {
  echo "==> Generating install configs in ${INSTALL_DIR}"
  rm -rf "${INSTALL_DIR}"
  mkdir -p "${INSTALL_DIR}"

  local pull_secret
  pull_secret=$(<"${PULL_SECRET_FILE}")

  # The node's default routes, built here rather than inline because the IPv6
  # one is conditional (see node_gets_ipv6_default_route).
  local routes_yaml
  routes_yaml="      - destination: 0.0.0.0/0
        next-hop-address: \"${GATEWAY_IPV4}\"
        next-hop-interface: ${NODE_IFACE}
        table-id: 254"
  if node_gets_ipv6_default_route; then
    routes_yaml+="
      - destination: \"::/0\"
        next-hop-address: \"${GATEWAY_LLA}\"
        next-hop-interface: ${NODE_IFACE}
        table-id: 254"
  else
    echo "    omitting ::/0 from the node (IPV6_DEFAULT_ROUTE=${IPV6_DEFAULT_ROUTE})"
  fi

  # --- install-config.yaml ---
  cat > "${INSTALL_DIR}/install-config.yaml" <<CFGEOF
apiVersion: v1
baseDomain: ${BASE_DOMAIN}
metadata:
  name: ${CLUSTER_NAME}
compute:
- architecture: amd64
  hyperthreading: Enabled
  name: worker
  replicas: 0
controlPlane:
  architecture: amd64
  hyperthreading: Enabled
  name: master
  replicas: 1
networking:
  networkType: OVNKubernetes
  clusterNetwork:
  - cidr: ${CLUSTER_NETWORK_CIDR_V4}
    hostPrefix: ${CLUSTER_HOST_PREFIX_V4}
  - cidr: ${CLUSTER_NETWORK_CIDR_V6}
    hostPrefix: ${CLUSTER_HOST_PREFIX_V6}
  serviceNetwork:
  - ${SERVICE_NETWORK_CIDR_V4}
  - ${SERVICE_NETWORK_CIDR_V6}
  machineNetwork:
  - cidr: ${NETWORK_CIDR_V4}
  - cidr: ${NETWORK_CIDR_V6}
platform:
  none: {}
pullSecret: '${pull_secret}'
sshKey: '${SSH_KEY}'
CFGEOF

  # --- agent-config.yaml ---
  cat > "${INSTALL_DIR}/agent-config.yaml" <<AGENTEOF
apiVersion: v1beta1
kind: AgentConfig
metadata:
  name: ${CLUSTER_NAME}
rendezvousIP: "${NODE_IPV6}"
additionalNTPSources:
- "${NTP_SERVER}"
hosts:
- hostname: sno.${CLUSTER_NAME}.${BASE_DOMAIN}
  role: master
  interfaces:
  - name: ${NODE_IFACE}
    macAddress: "${NODE_MAC}"
  rootDeviceHints:
    deviceName: /dev/vda
  networkConfig:
    interfaces:
    - name: ${NODE_IFACE}
      type: ethernet
      state: up
      ipv4:
        enabled: true
        dhcp: false
        address:
        - ip: "${NODE_IPV4}"
          prefix-length: 24
      ipv6:
        enabled: true
        autoconf: false
        dhcp: false
        address:
        - ip: "${NODE_IPV6}"
          prefix-length: ${NETWORK_PREFIX_V6}
    dns-resolver:
      config:
        server: ${DNS_SERVERS}
    routes:
      config:
${routes_yaml}
AGENTEOF

  # Keep a backup (openshift-install consumes the originals)
  cp "${INSTALL_DIR}/install-config.yaml" "${INSTALL_DIR}/install-config.yaml.bak"
  cp "${INSTALL_DIR}/agent-config.yaml"   "${INSTALL_DIR}/agent-config.yaml.bak"
  echo "    done"
}

###############################################################################
# Step 3 — Generate agent ISO (cached by config hash)
###############################################################################
generate_iso() {
  local cache_dir="${SCRIPT_DIR}/.iso-cache"
  local hash
  hash=$(cat "${INSTALL_DIR}/install-config.yaml.bak" \
             "${INSTALL_DIR}/agent-config.yaml.bak" \
         | sha256sum | cut -d' ' -f1)
  # include openshift-install version in the hash
  hash=$(echo "${hash}-$(openshift-install version | head -1)" | sha256sum | cut -d' ' -f1)

  local cached_prefix="${cache_dir}/${hash}"

  if [[ -f "${cached_prefix}.iso" && -d "${cached_prefix}.auth" ]]; then
    echo "==> Using cached agent ISO (hash: ${hash:0:12}…)"
    ln -sf "${cached_prefix}.iso" "${INSTALL_DIR}/agent.x86_64.iso"
    cp "${cached_prefix}.state.json" "${INSTALL_DIR}/.openshift_install_state.json"
    cp -r "${cached_prefix}.auth" "${INSTALL_DIR}/auth"
  else
    echo "==> Generating agent ISO (this may take a few minutes)"
    openshift-install --dir "${INSTALL_DIR}" agent create image
    mkdir -p "${cache_dir}"
    cp "${INSTALL_DIR}/agent.x86_64.iso" "${cached_prefix}.iso"
    cp "${INSTALL_DIR}/.openshift_install_state.json" "${cached_prefix}.state.json"
    cp -r "${INSTALL_DIR}/auth" "${cached_prefix}.auth"
    echo "    cached as ${cached_prefix}.iso"
  fi
  echo "    ISO: ${INSTALL_DIR}/agent.x86_64.iso"
}

###############################################################################
# Step 4 — Create and boot the VM
###############################################################################
create_vm() {
  echo "==> Creating VM '${VM_NAME}'"

  # Destroy any previous VM with the same name
  if sudo virsh dominfo "${VM_NAME}" &>/dev/null; then
    echo "    destroying existing VM '${VM_NAME}'"
    sudo virsh destroy  "${VM_NAME}" 2>/dev/null || true
    sudo virsh undefine "${VM_NAME}" --nvram 2>/dev/null || true
  fi
  sudo rm -f "${LIBVIRT_IMAGES}/${VM_NAME}.qcow2" \
              "${LIBVIRT_IMAGES}/${VM_NAME}-data.qcow2"

  # Copy the agent ISO into the libvirt images dir. qemu already has
  # access there (correct ownership + SELinux labels), so this avoids
  # granting the qemu user traverse permission on the project directory.
  # Skip the copy if an identical ISO is already there (same size+mtime);
  # cp -p preserves the source mtime so the check holds across runs.
  local vm_iso="${LIBVIRT_IMAGES}/${VM_NAME}.iso"
  local src_iso="${INSTALL_DIR}/agent.x86_64.iso"
  if [[ -f "${vm_iso}" ]] \
     && [[ "$(stat -Lc '%s %Y' "${src_iso}")" == "$(sudo stat -c '%s %Y' "${vm_iso}")" ]]; then
    echo "    agent ISO unchanged, reusing ${vm_iso}"
  else
    echo "    copying agent ISO to ${vm_iso}"
    sudo cp -Lp "${src_iso}" "${vm_iso}"
  fi

  sudo virt-install \
    --name "${VM_NAME}" \
    --memory "${VM_RAM}" \
    --vcpus "${VM_VCPUS}" \
    --cpu host-passthrough \
    --os-variant fedora-coreos-stable \
    --disk "path=${LIBVIRT_IMAGES}/${VM_NAME}.qcow2,size=${VM_DISK},bus=virtio,format=qcow2,cache=writeback" \
    --disk "path=${LIBVIRT_IMAGES}/${VM_NAME}-data.qcow2,size=${VM_DATA_DISK},bus=virtio,format=qcow2,cache=writeback" \
    --network "network=${NETWORK_NAME},mac=${NODE_MAC},model=virtio" \
    --cdrom "${vm_iso}" \
    --boot uefi \
    --graphics vnc,listen=:: \
    --check disk_size=off \
    --noautoconsole

  echo "    VM started. Console: sudo virsh console ${VM_NAME}"
  echo "    VNC:     virsh vncdisplay ${VM_NAME}"
}

###############################################################################
# Step 5 — Wait for install to complete
###############################################################################
wait_for_install() {
  echo "==> Waiting for installation to complete ..."
  echo "    (this typically takes 30-50 minutes)"

  # Monitor VM state — RHCOS reboots (and sometimes shuts off) during install
  _ensure_vm_running() {
    while true; do
      sleep 15
      local state
      state=$(sudo virsh domstate "${VM_NAME}" 2>/dev/null || echo "unknown")
      if [[ "${state}" == "shut off" ]]; then
        echo "    VM is shut off — restarting ..."
        sudo virsh start "${VM_NAME}" 2>/dev/null || true
      fi
    done
  }
  _ensure_vm_running &
  local vm_monitor_pid=$!

  openshift-install --dir "${INSTALL_DIR}" agent wait-for bootstrap-complete \
    --log-level=info || { kill "${vm_monitor_pid}" 2>/dev/null; return 1; }
  echo "==> Bootstrap complete, waiting for cluster install ..."
  openshift-install --dir "${INSTALL_DIR}" agent wait-for install-complete \
    --log-level=info || { kill "${vm_monitor_pid}" 2>/dev/null; return 1; }

  kill "${vm_monitor_pid}" 2>/dev/null || true
  echo ""
  echo "==> Installation finished!"
  echo "    kubeconfig : ${INSTALL_DIR}/auth/kubeconfig"
  echo "    kubeadmin pw: $(cat "${INSTALL_DIR}/auth/kubeadmin-password")"
  echo "    console URL : https://console-openshift-console.${APPS_DOMAIN}"
}

###############################################################################
# Step 6 — Apply custom TLS certificates (post-install)
###############################################################################
apply_certs() {
  echo "==> Applying custom TLS certificates"
  if [[ ! -f "${CERT_FILE}" ]] || [[ ! -f "${KEY_FILE}" ]]; then
    echo "    WARNING: cert/key files not found, skipping"
    return
  fi

  export KUBECONFIG="${INSTALL_DIR}/auth/kubeconfig"

  # Wait for cluster operators to settle
  echo "    waiting for cluster operators to stabilize ..."
  oc wait clusteroperators --all --for=condition=Available=True  --timeout=300s || true
  oc wait clusteroperators --all --for=condition=Progressing=False --timeout=300s || true

  # --- Ingress controller cert ---
  echo "    creating ingress TLS secret"
  oc create secret tls custom-ingress-cert \
    --cert="${CERT_FILE}" \
    --key="${KEY_FILE}" \
    -n openshift-ingress \
    --dry-run=client -o yaml | oc apply -f -

  echo "    patching default IngressController"
  oc patch ingresscontroller.operator/default \
    --type=merge \
    -p '{"spec":{"defaultCertificate":{"name":"custom-ingress-cert"}}}' \
    -n openshift-ingress-operator

  # --- API server cert ---
  echo "    creating API server TLS secret"
  oc create secret tls custom-api-cert \
    --cert="${CERT_FILE}" \
    --key="${KEY_FILE}" \
    -n openshift-config \
    --dry-run=client -o yaml | oc apply -f -

  echo "    patching APIServer"
  oc patch apiserver/cluster --type=merge -p \
    "{\"spec\":{\"servingCerts\":{\"namedCertificates\":[{\"names\":[\"${API_DOMAIN}\"],\"servingCertificate\":{\"name\":\"custom-api-cert\"}}]}}}"

  # Update kubeconfig to trust the new cert (Let's Encrypt is publicly trusted)
  echo "    updating kubeconfig to use system CA trust"
  sed -i '/^\s*certificate-authority-data:/d' "${INSTALL_DIR}/auth/kubeconfig"

  echo "    certificates applied — API servers will roll out (~5 min for SNO)"
}

###############################################################################
# Optional — Install LVM Storage operator (run: ./deploy-sno.sh install_lvms)
###############################################################################
install_lvms() {
  echo "==> Installing LVM Storage operator"
  export KUBECONFIG="${INSTALL_DIR}/auth/kubeconfig"

  local ocp_minor
  ocp_minor=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' | cut -d. -f1-2)
  echo "    detected OCP ${ocp_minor}, using channel stable-${ocp_minor}"

  oc apply -f - <<MANIFEST
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-storage
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-storage-og
  namespace: openshift-storage
spec:
  targetNamespaces:
  - openshift-storage
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: lvms-operator
  namespace: openshift-storage
spec:
  channel: stable-${ocp_minor}
  installPlanApproval: Automatic
  name: lvms-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
MANIFEST

  echo "    waiting for operator deployment ..."
  local found=0
  for i in $(seq 1 36); do
    if oc get deployment lvms-operator -n openshift-storage &>/dev/null; then
      oc wait deployment lvms-operator -n openshift-storage \
        --for=condition=Available --timeout=180s
      found=1
      break
    fi
    sleep 5
  done
  if (( ! found )); then
    echo "    ERROR: lvms-operator deployment not found after 3 minutes" >&2; return 1
  fi

  echo "    waiting for LVMCluster CRD ..."
  found=0
  for i in $(seq 1 36); do
    if oc get crd lvmclusters.lvm.topolvm.io &>/dev/null; then
      found=1
      break
    fi
    sleep 5
  done
  if (( ! found )); then
    echo "    ERROR: LVMCluster CRD not registered after 3 minutes" >&2; return 1
  fi

  echo "    creating LVMCluster"
  oc apply -f - <<'MANIFEST'
apiVersion: lvm.topolvm.io/v1alpha1
kind: LVMCluster
metadata:
  name: lvmcluster
  namespace: openshift-storage
spec:
  storage:
    deviceClasses:
    - name: vg1
      default: true
      thinPoolConfig:
        name: thin-pool-1
        sizePercent: 90
        overprovisionRatio: 10
MANIFEST

  echo "    waiting for StorageClass ..."
  found=0
  for i in $(seq 1 30); do
    if oc get storageclass lvms-vg1 &>/dev/null; then
      echo "    StorageClass lvms-vg1 is available"
      oc annotate storageclass lvms-vg1 \
        storageclass.kubernetes.io/is-default-class=true --overwrite
      echo "    lvms-vg1 set as default StorageClass"
      found=1
      break
    fi
    sleep 5
  done
  if (( ! found )); then
    echo "    ERROR: StorageClass lvms-vg1 not created after 2.5 minutes" >&2; return 1
  fi
}

###############################################################################
# Optional — Enable internal image registry (run: ./deploy-sno.sh enable_registry)
###############################################################################
enable_registry() {
  echo "==> Enabling internal image registry"
  export KUBECONFIG="${INSTALL_DIR}/auth/kubeconfig"

  # SNO only needs one replica with Recreate strategy (RWO volume)
  oc patch configs.imageregistry.operator.openshift.io cluster --type merge \
    --patch '{"spec":{"managementState":"Managed","rolloutStrategy":"Recreate","replicas":1,"storage":{"pvc":{"claim":"image-registry-storage"}}}}'

  # Create RWO PVC (LVMS does not support RWX)
  oc apply -f - <<'MANIFEST'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: image-registry-storage
  namespace: openshift-image-registry
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 20Gi
  storageClassName: lvms-vg1
MANIFEST

  echo "    waiting for registry pod ..."
  local found=0
  for i in $(seq 1 60); do
    if oc get deployment image-registry -n openshift-image-registry &>/dev/null; then
      oc wait deployment image-registry -n openshift-image-registry \
        --for=condition=Available --timeout=180s
      echo "    image registry is running"
      found=1
      break
    fi
    sleep 5
  done
  if (( ! found )); then
    echo "    ERROR: image-registry deployment not found after 5 minutes" >&2; return 1
  fi
}

###############################################################################
# Optional — Create developer user (run: ./deploy-sno.sh create_dev_user)
###############################################################################
create_dev_user() {
  echo "==> Creating developer user"
  export KUBECONFIG="${INSTALL_DIR}/auth/kubeconfig"

  local dev_user="${NEW_USER:-developer}"
  local dev_password="${NEW_USER_PASSWORD:-developer}"
  local dev_htpasswd_entry="${NEW_USER_HTPASSWD:-}"

  # Build htpasswd entry
  local htpasswd_entry
  if [[ -n "${dev_htpasswd_entry}" ]]; then
    htpasswd_entry="${dev_htpasswd_entry}"
    dev_user="${htpasswd_entry%%:*}"
    echo "    using provided htpasswd entry for '${dev_user}'"
  else
    if ! command -v htpasswd &>/dev/null; then
      echo "ERROR: htpasswd not found (install httpd-tools)" >&2; return 1
    fi
    htpasswd_entry=$(htpasswd -nbB "${dev_user}" "${dev_password}")
    echo "    created bcrypt hash for '${dev_user}'"
  fi

  # Read existing htpasswd data and append/update user
  local existing
  existing=$(oc get secret htpass-dev-secret -n openshift-config \
    -o jsonpath='{.data.htpasswd}' 2>/dev/null | base64 -d || true)

  local updated
  if [[ -n "${existing}" ]]; then
    # Remove existing entry for this user, then append
    updated=$(echo "${existing}" | grep -v "^${dev_user}:" || true)
    updated="${updated}"$'\n'"${htpasswd_entry}"
  else
    updated="${htpasswd_entry}"
  fi
  # Remove blank lines
  updated=$(echo "${updated}" | sed '/^$/d')

  # Create/update the secret
  echo "    updating htpasswd secret"
  oc create secret generic htpass-dev-secret \
    --from-literal=htpasswd="${updated}" \
    -n openshift-config \
    --dry-run=client -o yaml | oc apply -f -

  # Configure OAuth (only if not already set up)
  local existing_provider
  existing_provider=$(oc get oauth/cluster \
    -o jsonpath='{.spec.identityProviders[?(@.name=="dev-htpasswd")].name}' 2>/dev/null || true)

  if [[ "${existing_provider}" != "dev-htpasswd" ]]; then
    echo "    adding dev-htpasswd identity provider"
    local provider
    provider=$(jq -n '{
      name: "dev-htpasswd",
      mappingMethod: "claim",
      type: "HTPasswd",
      htpasswd: {
        fileData: { name: "htpass-dev-secret" }
      }
    }')

    oc get oauth/cluster -o json \
      | jq --argjson provider "${provider}" \
        '.spec.identityProviders = (.spec.identityProviders // []) + [$provider]' \
      | oc apply -f -

    echo "    waiting for OAuth server rollout ..."
    local found=0
    for i in $(seq 1 60); do
      local ready
      ready=$(oc get deployment oauth-openshift -n openshift-authentication \
              -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
      if [[ "${ready}" -ge 1 ]]; then
        found=1
        break
      fi
      sleep 5
    done
    if (( ! found )); then
      echo "    ERROR: OAuth server did not become ready after 5 minutes" >&2; return 1
    fi
    echo "    OAuth server ready"
  else
    echo "    OAuth identity provider already configured"
  fi

  echo ""
  echo "    User '${dev_user}' is ready."
  echo "    Log in:  oc login https://${API_DOMAIN}:6443 -u ${dev_user}"
  echo "    Console: https://console-openshift-console.${APPS_DOMAIN}"
}

###############################################################################
# Optional — GitHub OAuth (run: ./deploy-sno.sh setup_github_oauth)
#
# Uses mappingMethod: lookup — only pre-provisioned users can log in.
# Provide GITHUB_USERS as a comma-separated list of GitHub handles.
# The function resolves each handle to a numeric GitHub user ID (which is
# what the OAuth callback uses) and creates the User/Identity/
# UserIdentityMapping objects.  Re-running the function with additional
# handles is safe — existing mappings are preserved.
###############################################################################
setup_github_oauth() {
  echo "==> Configuring GitHub OAuth identity provider"
  export KUBECONFIG="${INSTALL_DIR}/auth/kubeconfig"

  local client_id="${GITHUB_CLIENT_ID:-}"
  local client_secret="${GITHUB_CLIENT_SECRET:-}"
  local users="${GITHUB_USERS:-}"

  if [[ -z "${client_id}" ]] || [[ -z "${client_secret}" ]]; then
    echo "ERROR: GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET must be set" >&2
    echo "" >&2
    echo "Create an OAuth App at https://github.com/settings/developers" >&2
    echo "  Homepage URL:     https://console-openshift-console.${APPS_DOMAIN}" >&2
    echo "  Callback URL:     https://oauth-openshift.${APPS_DOMAIN}/oauth2callback/github" >&2
    return 1
  fi

  if [[ -z "${users}" ]]; then
    echo "ERROR: GITHUB_USERS must be set (comma-separated GitHub handles)" >&2
    echo "  Example: GITHUB_USERS=alice,bob ./deploy-sno.sh setup_github_oauth" >&2
    return 1
  fi

  # Create the client secret
  echo "    creating GitHub OAuth secret"
  oc create secret generic github-oauth-secret \
    --from-literal=clientSecret="${client_secret}" \
    -n openshift-config \
    --dry-run=client -o yaml | oc apply -f -

  # Add GitHub identity provider if not already present
  local existing_provider
  existing_provider=$(oc get oauth/cluster \
    -o jsonpath='{.spec.identityProviders[?(@.name=="github")].name}' 2>/dev/null || true)

  if [[ "${existing_provider}" != "github" ]]; then
    echo "    adding GitHub identity provider (mappingMethod: lookup)"
    local provider
    provider=$(jq -n --arg cid "${client_id}" '{
      name: "github",
      mappingMethod: "lookup",
      type: "GitHub",
      github: {
        clientID: $cid,
        clientSecret: { name: "github-oauth-secret" }
      }
    }')

    oc get oauth/cluster -o json \
      | jq --argjson provider "${provider}" \
        '.spec.identityProviders = (.spec.identityProviders // []) + [$provider]' \
      | oc apply -f -

    echo "    waiting for OAuth server rollout ..."
    local found=0
    for i in $(seq 1 60); do
      local ready
      ready=$(oc get deployment oauth-openshift -n openshift-authentication \
              -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
      if [[ "${ready}" -ge 1 ]]; then
        found=1
        break
      fi
      sleep 5
    done
    if (( ! found )); then
      echo "    ERROR: OAuth server did not become ready after 5 minutes" >&2; return 1
    fi
  else
    echo "    GitHub identity provider already configured"
  fi

  # Provision user mappings
  echo "    provisioning users ..."
  IFS=',' read -ra user_array <<< "${users}"
  for handle in "${user_array[@]}"; do
    handle=$(echo "${handle}" | xargs)  # trim whitespace
    [[ -z "${handle}" ]] && continue

    # Resolve numeric GitHub user ID
    local github_id
    github_id=$(curl -sf "https://api.github.com/users/${handle}" | jq -r '.id') || true
    if [[ -z "${github_id}" ]] || [[ "${github_id}" == "null" ]]; then
      echo "    WARNING: could not resolve GitHub user '${handle}' — skipping" >&2
      continue
    fi
    echo "    ${handle} → github:${github_id}"

    # Create User (idempotent)
    if ! oc get user "${handle}" &>/dev/null; then
      oc create user "${handle}" >/dev/null
    fi

    # Create Identity (idempotent)
    local identity="github:${github_id}"
    if ! oc get identity "${identity}" &>/dev/null; then
      oc create identity "${identity}" >/dev/null
    fi

    # Create UserIdentityMapping (idempotent)
    if ! oc get useridentitymapping "${identity}" &>/dev/null; then
      oc create useridentitymapping "${identity}" "${handle}" >/dev/null
    fi
  done

  echo ""
  echo "    GitHub OAuth configured (lookup mapping)."
  echo "    Allowed users: ${users}"
  echo "    Console: https://console-openshift-console.${APPS_DOMAIN}"
}

###############################################################################
# Optional — Restrict VM→LAN routing (run: ./deploy-sno.sh restrict_vm_lan)
#
# The host forwards the VM's traffic (route mode, and nat mode too — masquerade
# happens in POSTROUTING, after FORWARD), so by default a compromised node could
# reach the host's LAN as well as the internet. This blocks
# VM-initiated traffic to private/LAN ranges (lateral movement) while keeping
# internet egress and replies to inbound connections (GitHub Actions, a LAN
# admin reaching the API) working.
#
# Ranges to block are set via RESTRICT_LAN_CIDRS (space-separated; entries
# containing ':' are treated as IPv6). The defaults cover the range-identifiable
# private space: RFC1918 + CGNAT/shared (RFC 6598) + link-local (v4) and ULA
# fc00::/7 + link-local (v6). IPv6 LANs that use *global* addresses are
# indistinguishable from the internet by range, so add your LAN's GUA prefix
# here explicitly if you want it blocked. (Note: Tailscale and some overlay
# networks use the CGNAT range 100.64.0.0/10 — drop it from the list if the
# node needs to reach such a network.)
# (The cluster's own fd01::/48 and fd02::/112 are inside fc00::/7 but never
# traverse the host FORWARD chain, so blocking ULA does not affect them.)
#
# Rules are persisted (survive reboot) by default. Set RESTRICT_PERMANENT=false
# to apply them to the running firewall only (transient — handy for testing).
# Undo with unrestrict_vm_lan (honours the same flag).
###############################################################################
RESTRICT_LAN_CIDRS="${RESTRICT_LAN_CIDRS:-10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 fc00::/7 fe80::/10}"

# Emit "ipv4 <cidr>" / "ipv6 <cidr>" for each configured range.
_lan_cidrs() {
  local cidr
  for cidr in ${RESTRICT_LAN_CIDRS}; do
    [[ "${cidr}" == *:* ]] && echo "ipv6 ${cidr}" || echo "ipv4 ${cidr}"
  done
}

# --permanent unless RESTRICT_PERMANENT=false (then runtime-only, transient).
_restrict_perm_flag() {
  [[ "${RESTRICT_PERMANENT:-true}" == "true" ]] && echo "--permanent"
}

restrict_vm_lan() {
  echo "==> Restricting VM→LAN routing on ${BRIDGE_NAME}"
  if ! command -v firewall-cmd &>/dev/null; then
    echo "ERROR: firewall-cmd not found (this helper requires firewalld)" >&2; return 1
  fi

  local perm
  perm=$(_restrict_perm_flag)

  # Add a direct FORWARD rule only if it isn't already present.
  _add_rule() {  # family priority args...
    local fam="$1" prio="$2"; shift 2
    if sudo firewall-cmd ${perm} --direct \
         --query-rule "${fam}" filter FORWARD "${prio}" "$@" &>/dev/null; then
      return 0
    fi
    sudo firewall-cmd ${perm} --direct \
      --add-rule "${fam}" filter FORWARD "${prio}" "$@" >/dev/null
  }

  # Priority 0: accept replies to LAN/internet-initiated connections into the
  # VM, so only NEW VM-initiated flows to the LAN get dropped below.
  local fam
  for fam in ipv4 ipv6; do
    _add_rule "${fam}" 0 -i "${BRIDGE_NAME}" \
      -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  done

  # Priority 10: drop new VM-initiated traffic to each LAN range.
  local cidr
  while read -r fam cidr; do
    _add_rule "${fam}" 10 -i "${BRIDGE_NAME}" -d "${cidr}" -j DROP
    echo "    block ${BRIDGE_NAME} → ${cidr}"
  done < <(_lan_cidrs)

  # Permanent rules need a reload to take effect; runtime rules apply at once.
  [[ -n "${perm}" ]] && sudo firewall-cmd --reload >/dev/null
  echo "    done — VM can reach the internet but not: ${RESTRICT_LAN_CIDRS}"
  [[ -z "${perm}" ]] && echo "    (runtime-only — lost on reboot or firewalld reload)"
  echo "    (undo with: ./deploy-sno.sh unrestrict_vm_lan)"
}

unrestrict_vm_lan() {
  echo "==> Removing VM→LAN restrictions on ${BRIDGE_NAME}"
  if ! command -v firewall-cmd &>/dev/null; then
    echo "ERROR: firewall-cmd not found (this helper requires firewalld)" >&2; return 1
  fi

  local perm
  perm=$(_restrict_perm_flag)

  local fam cidr
  while read -r fam cidr; do
    sudo firewall-cmd ${perm} --direct --remove-rule "${fam}" filter FORWARD 10 \
      -i "${BRIDGE_NAME}" -d "${cidr}" -j DROP 2>/dev/null || true
  done < <(_lan_cidrs)

  for fam in ipv4 ipv6; do
    sudo firewall-cmd ${perm} --direct --remove-rule "${fam}" filter FORWARD 0 \
      -i "${BRIDGE_NAME}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
  done

  [[ -n "${perm}" ]] && sudo firewall-cmd --reload >/dev/null
  echo "    done — VM→LAN routing restored"
}

###############################################################################
# Main
###############################################################################
main() {
  echo "========================================"
  echo " SNO Deployment: ${CLUSTER_NAME}.${BASE_DOMAIN}"
  echo " VM:             ${VM_NAME} (recreated from scratch if it exists)"
  echo " Node IPv4:      ${NODE_IPV4}"
  echo " Node IPv6:      ${NODE_IPV6}"
  node_gets_ipv6_default_route \
    || echo " IPv6 egress:    none — node gets no ::/0 (IPV6_DEFAULT_ROUTE)"
  if [[ "${NETWORK_MODE}" == "nat" ]]; then
    echo " Reachable from: this host only (NETWORK_MODE=nat)"
  else
    echo " Reachable from: the LAN, once routes point at this host"
  fi
  echo " API:            ${API_DOMAIN}"
  echo " Apps wildcard:  *.${APPS_DOMAIN}"
  echo "========================================"
  echo ""
  echo "DNS records (served by dnsmasq on ${BRIDGE_NAME}):"
  echo "  ${API_DOMAIN}  → ${NODE_IPV4} / ${NODE_IPV6}"
  echo "  api-int.${CLUSTER_NAME}.${BASE_DOMAIN}  → ${NODE_IPV4} / ${NODE_IPV6}"
  echo "  *.${APPS_DOMAIN}  → ${NODE_IPV4} / ${NODE_IPV6}"
  echo ""
  read -rp "Press Enter to continue (Ctrl-C to abort) ..."

  preflight
  create_network
  generate_configs
  generate_iso
  create_vm
  wait_for_install
  apply_certs

  echo ""
  echo "========================================"
  echo " Deployment complete!"
  echo "========================================"
  echo " export KUBECONFIG=${INSTALL_DIR}/auth/kubeconfig"
  echo " oc get nodes"
  echo " oc get clusterversion"
  echo "========================================"
}

# Allow running individual steps: ./deploy-sno.sh <function_name>
if [[ $# -gt 0 ]]; then
  "$@"
else
  main
fi
