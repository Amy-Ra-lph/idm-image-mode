#!/bin/bash
# scripts/setup-kvm-hypervisor.sh — Turn a bare-metal host into a KVM hypervisor
# and deploy IdM Image Mode VMs (primary, replica, client) from bootc images.
#
# Usage:
#   scp -r idm-image-mode/ root@<beaker-host>:/root/
#   ssh root@<beaker-host> /root/idm-image-mode/scripts/setup-kvm-hypervisor.sh
#   # ... wait for primary firstboot (~5-10 min) ...
#   ssh root@<beaker-host> /root/idm-image-mode/scripts/setup-kvm-hypervisor.sh --dependents
#
# Expects: RHEL 10 or Fedora 44 host with ≥32GB RAM, ≥200GB disk, HVM support.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEPENDENTS_ONLY=false
[[ "${1:-}" == "--dependents" ]] && DEPENDENTS_ONLY=true

# ── Configuration ───────────────────────────────────────────────────
IDM_DOMAIN="demo.local"
IDM_REALM="DEMO.LOCAL"
IDM_ADMIN_PASSWORD="Secret123!"
IDM_DS_PASSWORD="Secret123!"
IDM_DNS_FORWARDER="8.8.8.8"

NETWORK_NAME="idm-net"
NETWORK_BRIDGE="virbr-idm"
NETWORK_SUBNET="10.99.0"

VM_DIR="/var/lib/libvirt/images/idm-image-mode"
CLOUDINIT_DIR="/tmp/idm-cloudinit"

SERVER_IMAGE="localhost/idm-image-mode-server-fedora:latest"
CLIENT_IMAGE="localhost/idm-image-mode-client-fedora:latest"
SERVER_QCOW2="${VM_DIR}/server-base.qcow2"
CLIENT_QCOW2="${VM_DIR}/client-base.qcow2"

declare -A VM_NAMES=( [primary]="idm1" [replica]="idm2" [client]="idm3" )
declare -A VM_IPS=( [primary]="10.99.0.10" [replica]="10.99.0.11" [client]="10.99.0.12" )
declare -A VM_RAM=( [primary]=6144 [replica]=6144 [client]=4096 )
declare -A VM_VCPUS=( [primary]=4 [replica]=4 [client]=2 )
declare -A VM_FQDNS=( [primary]="idm1.${IDM_DOMAIN}" [replica]="idm2.${IDM_DOMAIN}" [client]="idm3.${IDM_DOMAIN}" )

# ── Logging ─────────────────────────────────────────────────────────
_B='\033[1m'; _G='\033[0;32m'; _R='\033[0;31m'; _Y='\033[0;33m'; _N='\033[0m'
log_section() { echo -e "\n${_B}════ $* ════${_N}"; }
log_info()    { echo -e "[INFO] $*"; }
log_ok()      { echo -e "${_G}[ OK ]${_N} $*"; }
log_err()     { echo -e "${_R}[ERR ]${_N} $*" >&2; }
log_warn()    { echo -e "${_Y}[WARN]${_N} $*"; }

# ── Functions ───────────────────────────────────────────────────────

generate_cloudinit() {
    local role=$1
    local dir="${CLOUDINIT_DIR}/${role}"
    mkdir -p "${dir}"

    local hostname="${VM_FQDNS[$role]}"

    cat > "${dir}/meta-data" <<META
instance-id: idm-image-mode-${role}
local-hostname: ${hostname}
META

    local hosts_block=""
    for r in primary replica client; do
        hosts_block+="${VM_IPS[$r]} ${VM_FQDNS[$r]} ${VM_NAMES[$r]}\n"
    done

    local config_env
    if [[ "$role" == "primary" ]]; then
        config_env="IDM_ROLE=primary
IDM_DOMAIN=${IDM_DOMAIN}
IDM_REALM=${IDM_REALM}
IDM_ADMIN_PASSWORD=${IDM_ADMIN_PASSWORD}
IDM_DS_PASSWORD=${IDM_DS_PASSWORD}
IDM_HOSTNAME=${hostname}
IDM_SETUP_DNS=yes
IDM_DNS_FORWARDER=${IDM_DNS_FORWARDER}
IDM_NO_REVERSE=yes
IDM_SETUP_ADTRUST=no
IDM_USE_THINCA=no"
    elif [[ "$role" == "replica" ]]; then
        config_env="IDM_ROLE=replica
IDM_DOMAIN=${IDM_DOMAIN}
IDM_REALM=${IDM_REALM}
IDM_ADMIN_PASSWORD=${IDM_ADMIN_PASSWORD}
IDM_DS_PASSWORD=${IDM_DS_PASSWORD}
IDM_HOSTNAME=${hostname}
IDM_SERVER_FQDN=${VM_FQDNS[primary]}
IDM_SERVER_IP=${VM_IPS[primary]}
IDM_REPLICA_SETUP_DNS=yes
IDM_DNS_FORWARDER=${IDM_DNS_FORWARDER}
IDM_REPLICA_SETUP_CA=yes
IDM_SKIP_CONNCHECK=no
IDM_USE_THINCA=no"
    else
        config_env="IDM_ROLE=client
IDM_DOMAIN=${IDM_DOMAIN}
IDM_REALM=${IDM_REALM}
IDM_ADMIN_PASSWORD=${IDM_ADMIN_PASSWORD}
IDM_DS_PASSWORD=${IDM_DS_PASSWORD}
IDM_HOSTNAME=${hostname}
IDM_SERVER_FQDN=${VM_FQDNS[primary]}
IDM_SERVER_IP=${VM_IPS[primary]}"
    fi

    cat > "${dir}/user-data" <<USERDATA
#cloud-config
hostname: ${hostname}
fqdn: ${hostname}
manage_etc_hosts: false

write_files:
  - path: /etc/idm-image-mode/config.env
    owner: root:root
    permissions: '0600'
    content: |
$(echo "$config_env" | sed 's/^/      /')

  - path: /etc/hosts
    append: true
    content: |
$(echo -e "$hosts_block" | sed 's/^/      /')

runcmd:
  - hostnamectl set-hostname ${hostname}
USERDATA

    genisoimage -output "${CLOUDINIT_DIR}/${role}-cidata.iso" \
        -volid cidata -joliet -rock \
        "${dir}/meta-data" "${dir}/user-data" 2>/dev/null
    log_ok "cloud-init ISO: ${role}-cidata.iso"
}

create_vm() {
    local role=$1
    local vm_name="${VM_NAMES[$role]}"
    local ram="${VM_RAM[$role]}"
    local vcpus="${VM_VCPUS[$role]}"
    local mac base_qcow2
    local cidata="${CLOUDINIT_DIR}/${role}-cidata.iso"

    case "$role" in
        primary) mac="52:54:00:99:00:10"; base_qcow2="${SERVER_QCOW2}" ;;
        replica) mac="52:54:00:99:00:11"; base_qcow2="${SERVER_QCOW2}" ;;
        client)  mac="52:54:00:99:00:12"; base_qcow2="${CLIENT_QCOW2}" ;;
    esac

    if virsh dominfo "${vm_name}" &>/dev/null; then
        log_warn "VM ${vm_name} already exists — skipping"
        return
    fi

    local vm_disk="${VM_DIR}/${vm_name}.qcow2"
    cp "${base_qcow2}" "${vm_disk}"
    qemu-img resize "${vm_disk}" 30G

    virt-install \
        --name "${vm_name}" \
        --memory "${ram}" \
        --vcpus "${vcpus}" \
        --disk "path=${vm_disk},format=qcow2,bus=virtio" \
        --disk "path=${cidata},device=cdrom,readonly=on" \
        --network "network=${NETWORK_NAME},mac=${mac},model=virtio" \
        --os-variant "fedora-unknown" \
        --graphics none \
        --console pty,target_type=serial \
        --import \
        --noautoconsole \
        --boot uefi

    log_ok "VM ${vm_name} created (${vcpus} vCPU, ${ram}MB RAM, ${VM_IPS[$role]})"
}

# ── --dependents: skip to replica + client ──────────────────────────
if [[ "${DEPENDENTS_ONLY}" == true ]]; then
    log_section "Phase 6b: Create dependent VMs (replica + client)"

    log_info "Checking primary IPA is ready..."
    if ! ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 root@"${VM_IPS[primary]}" \
        "test -f /var/lib/idm-image-mode/.firstboot-complete" 2>/dev/null; then
        log_err "Primary firstboot not complete — wait for it first:"
        log_err "  ssh root@${VM_IPS[primary]} journalctl -fu idm-firstboot"
        exit 1
    fi
    log_ok "Primary firstboot complete"

    create_vm replica
    log_info "Replica booting — firstboot takes ~10-15 min (client enroll + replica promote)"

    create_vm client
    log_info "Client booting — firstboot takes ~3-5 min (client enroll)"

    log_section "Dependent VMs Started"
    echo ""
    echo "Monitor progress:"
    echo "  virsh console idm2    (replica)"
    echo "  virsh console idm3    (client)"
    echo ""
    echo "Or via SSH after boot:"
    echo "  ssh root@${VM_IPS[replica]} journalctl -fu idm-firstboot"
    echo "  ssh root@${VM_IPS[client]} journalctl -fu idm-firstboot"
    exit 0
fi

# ── Phase 1: Install packages ──────────────────────────────────────
log_section "Phase 1: Install KVM/libvirt/podman"

dnf install -y \
    qemu-kvm libvirt virt-install libguestfs-tools \
    podman buildah skopeo \
    genisoimage \
    git curl 2>&1 | tail -1

systemctl enable --now libvirtd
log_ok "libvirtd running"

if [[ ! -e /dev/kvm ]]; then
    log_err "/dev/kvm not found — hardware virtualization not available"
    exit 1
fi
log_ok "KVM available"

# ── Phase 2: Build bootc container images ───────────────────────────
log_section "Phase 2: Build bootc container images"

cd "${REPO_DIR}"

if ! podman image exists "${SERVER_IMAGE}"; then
    log_info "Building server image (Containerfile.server-fedora-vm)..."
    podman build -t "${SERVER_IMAGE}" -f Containerfile.server-fedora-vm .
    log_ok "Server image built"
else
    log_ok "Server image exists"
fi

if ! podman image exists "${CLIENT_IMAGE}"; then
    log_info "Building client image (Containerfile.client-fedora-vm)..."
    podman build -t "${CLIENT_IMAGE}" -f Containerfile.client-fedora-vm .
    log_ok "Client image built"
else
    log_ok "Client image exists"
fi

# ── Phase 3: Convert to qcow2 ──────────────────────────────────────
log_section "Phase 3: Convert container images to qcow2"

mkdir -p "${VM_DIR}"

if [[ ! -f "${SERVER_QCOW2}" ]]; then
    log_info "Converting server image to qcow2 (takes several minutes)..."
    sudo podman run --rm -it --privileged --pull=newer \
        --security-opt label=type:unconfined_t \
        -v "${VM_DIR}":/output \
        -v /var/lib/containers/storage:/var/lib/containers/storage \
        quay.io/centos-bootc/bootc-image-builder:latest \
        --type qcow2 --rootfs ext4 \
        "${SERVER_IMAGE}"
    mv "${VM_DIR}/qcow2/disk.qcow2" "${SERVER_QCOW2}"
    rm -rf "${VM_DIR}/qcow2"
    log_ok "Server qcow2: ${SERVER_QCOW2} ($(du -h "${SERVER_QCOW2}" | cut -f1))"
else
    log_ok "Server qcow2 exists"
fi

if [[ ! -f "${CLIENT_QCOW2}" ]]; then
    log_info "Converting client image to qcow2..."
    sudo podman run --rm -it --privileged --pull=newer \
        --security-opt label=type:unconfined_t \
        -v "${VM_DIR}":/output \
        -v /var/lib/containers/storage:/var/lib/containers/storage \
        quay.io/centos-bootc/bootc-image-builder:latest \
        --type qcow2 --rootfs xfs \
        "${CLIENT_IMAGE}"
    mv "${VM_DIR}/qcow2/disk.qcow2" "${CLIENT_QCOW2}"
    rm -rf "${VM_DIR}/qcow2"
    log_ok "Client qcow2: ${CLIENT_QCOW2} ($(du -h "${CLIENT_QCOW2}" | cut -f1))"
else
    log_ok "Client qcow2 exists"
fi

# ── Phase 4: Create libvirt network ─────────────────────────────────
log_section "Phase 4: Create libvirt network"

if virsh net-info "${NETWORK_NAME}" &>/dev/null; then
    log_ok "Network ${NETWORK_NAME} exists"
else
    cat > /tmp/idm-net.xml <<NETXML
<network>
  <name>${NETWORK_NAME}</name>
  <bridge name="${NETWORK_BRIDGE}"/>
  <forward mode="nat"/>
  <ip address="${NETWORK_SUBNET}.1" netmask="255.255.255.0">
    <dhcp>
      <host mac="52:54:00:99:00:10" name="${VM_FQDNS[primary]}" ip="${VM_IPS[primary]}"/>
      <host mac="52:54:00:99:00:11" name="${VM_FQDNS[replica]}" ip="${VM_IPS[replica]}"/>
      <host mac="52:54:00:99:00:12" name="${VM_FQDNS[client]}"  ip="${VM_IPS[client]}"/>
    </dhcp>
  </ip>
  <dns>
    <host ip="${VM_IPS[primary]}"><hostname>${VM_FQDNS[primary]}</hostname></host>
    <host ip="${VM_IPS[replica]}"><hostname>${VM_FQDNS[replica]}</hostname></host>
    <host ip="${VM_IPS[client]}"><hostname>${VM_FQDNS[client]}</hostname></host>
  </dns>
</network>
NETXML
    virsh net-define /tmp/idm-net.xml
    virsh net-start "${NETWORK_NAME}"
    virsh net-autostart "${NETWORK_NAME}"
    log_ok "Network ${NETWORK_NAME} created (${NETWORK_SUBNET}.0/24)"
fi

# ── Phase 5: Create cloud-init ISOs ─────────────────────────────────
log_section "Phase 5: Generate cloud-init configs"

mkdir -p "${CLOUDINIT_DIR}"
for role in primary replica client; do
    generate_cloudinit "$role"
done

# ── Phase 6: Create primary VM ──────────────────────────────────────
log_section "Phase 6: Create primary VM"

create_vm primary

log_info "Waiting for primary to boot and get IP..."
sleep 30

for i in $(seq 1 20); do
    if ping -c1 -W2 "${VM_IPS[primary]}" &>/dev/null; then
        log_ok "Primary reachable at ${VM_IPS[primary]}"
        break
    fi
    if [[ $i -eq 20 ]]; then
        log_err "Primary not reachable after 200s — check: virsh console idm1"
        exit 1
    fi
    sleep 10
done

log_section "Summary"
echo ""
echo "Primary VM created and booting. Firstboot (IPA install) takes ~5-10 min."
echo ""
echo "Monitor firstboot progress:"
echo "  virsh console idm1    (Ctrl+] to detach)"
echo "  ssh root@${VM_IPS[primary]} journalctl -fu idm-firstboot"
echo ""
echo "After primary firstboot completes, start replica + client:"
echo "  ${SCRIPT_DIR}/setup-kvm-hypervisor.sh --dependents"
echo ""
echo "Credentials:"
echo "  root / Secret123!     cloud-user / Secret123!"
echo "  IPA admin / ${IDM_ADMIN_PASSWORD}"
echo ""
for role in primary replica client; do
    printf "  %-8s  %-28s  %s\n" "${role}" "${VM_FQDNS[$role]}" "${VM_IPS[$role]}"
done
echo ""
