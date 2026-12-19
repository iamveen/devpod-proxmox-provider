#!/usr/bin/env bash
# setup.sh — Configure Proxmox for the DevPod provider.
# Run as root on the Proxmox host.
#
# Usage:
#   bash setup.sh [options]
#
# Options:
#   --node          Proxmox node name          (default: pve)
#   --storage       Storage pool               (default: local-lvm)
#   --bridge        Network bridge             (default: vmbr0)
#   --vmid          Template VMID              (default: 9000)
#   --image         distro:version             (default: ubuntu:24.04)
#   --disk-format   raw | qcow2               (default: raw)
#                   raw  — required for LVM/Ceph storage
#                   qcow2 — use for directory-backed storage (local, NFS)
#   --template-name Override template name    (default: devpod-<distro>-<version>)
#   --memory        Template RAM in MB         (default: 2048)
#   --cores         Template vCPU cores        (default: 2)
#   --disk-size     Grow the template disk to this many GB (default: keep the image size)
#   --pool          Resource pool name. Enables least-privilege mode: a custom
#                   role is granted on /pool/<name> only (not on /vms), and the
#                   template gets the read/clone-only PVETemplateUser role. The
#                   template stays OUTSIDE the pool so it cannot be modified.
#                   Set PROXMOX_POOL in DevPod. VM size comes from the template.
#   --dry-run       Print what would be done without making any changes
#
# Example (run directly on the host):
#   sudo bash setup.sh --node pve --storage local-lvm --bridge vmbr0 --image ubuntu:24.04
#
# Example (pipe over SSH):
#   ssh user@proxmox-host 'sudo bash -s -- --node pve --storage local-lvm' < setup.sh
set -euo pipefail

# ── defaults ──────────────────────────────────────────────────────────────────
NODE="pve"
STORAGE="local-lvm"
BRIDGE="vmbr0"
VMID="9000"
IMAGE="ubuntu:24.04"
DISK_FORMAT="raw"
TEMPLATE_NAME=""
MEMORY="2048"
CORES="2"
DISK_SIZE=""
POOL=""
DRY_RUN=0

DEVPOD_USER="devpod@pve"
DEVPOD_TOKEN_NAME="devpod"
DEVPOD_TOKEN_ID="${DEVPOD_USER}!${DEVPOD_TOKEN_NAME}"

# ── helpers ───────────────────────────────────────────────────────────────────
die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { echo "    $*"; }
step() { echo ""; echo "==> $*"; }

# run: execute a command normally, or print it in dry-run mode.
run() {
    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] $*"
    else
        "$@"
    fi
}

usage() {
    sed -n '/^# Usage:/,/^[^#]/p' "$0" | grep '^#' | sed 's/^# \?//'
    exit 0
}

# ── argument parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --node)          NODE="$2";          shift 2 ;;
        --storage)       STORAGE="$2";       shift 2 ;;
        --bridge)        BRIDGE="$2";        shift 2 ;;
        --vmid)          VMID="$2";          shift 2 ;;
        --image)         IMAGE="$2";         shift 2 ;;
        --disk-format)   DISK_FORMAT="$2";   shift 2 ;;
        --template-name) TEMPLATE_NAME="$2"; shift 2 ;;
        --memory)        MEMORY="$2";        shift 2 ;;
        --cores)         CORES="$2";         shift 2 ;;
        --disk-size)     DISK_SIZE="$2";     shift 2 ;;
        --pool)          POOL="$2";          shift 2 ;;
        --dry-run)       DRY_RUN=1;          shift   ;;
        --help|-h)       usage ;;
        *) die "Unknown option: $1" ;;
    esac
done

# ── parse image ───────────────────────────────────────────────────────────────
DISTRO="${IMAGE%%:*}"
VERSION="${IMAGE##*:}"

[[ "$DISTRO" != "ubuntu" ]] && die "Unsupported distro '${DISTRO}'. Only 'ubuntu' is supported."

ubuntu_codename() {
    case "$1" in
        20.04) echo "focal"  ;;
        22.04) echo "jammy"  ;;
        24.04) echo "noble"  ;;
        25.04) echo "plucky" ;;
        *) die "Unsupported Ubuntu version: $1. Supported: 20.04, 22.04, 24.04, 25.04" ;;
    esac
}

CODENAME=$(ubuntu_codename "$VERSION")
VERSION_SLUG="${VERSION//./-}"

[[ -z "$TEMPLATE_NAME" ]] && TEMPLATE_NAME="devpod-${DISTRO}-${VERSION_SLUG}"

IMG_URL="https://cloud-images.ubuntu.com/${CODENAME}/current/${CODENAME}-server-cloudimg-amd64.img"
IMG_PATH="/tmp/${CODENAME}-server-cloudimg-amd64.img"
VENDOR_YAML="/var/lib/vz/snippets/${TEMPLATE_NAME}-vendor.yaml"

# ── preflight ─────────────────────────────────────────────────────────────────
[[ "$EUID" -ne 0 ]] && die "Must be run as root. Try: sudo bash $0"
command -v pveum &>/dev/null || die "pveum not found — run this script on a Proxmox VE host"
command -v qm    &>/dev/null || die "qm not found — run this script on a Proxmox VE host"

[[ "$DISK_FORMAT" != "raw" && "$DISK_FORMAT" != "qcow2" ]] && \
    die "Invalid --disk-format '${DISK_FORMAT}'. Use 'raw' or 'qcow2'."

step "Configuration"
log "Node:          ${NODE}"
log "Storage:       ${STORAGE}"
log "Bridge:        ${BRIDGE}"
log "VMID:          ${VMID}"
log "Image:         ${IMAGE} (codename: ${CODENAME})"
log "Disk format:   ${DISK_FORMAT}"
log "Template name: ${TEMPLATE_NAME}"
log "Template size: ${MEMORY} MB, ${CORES} cores${DISK_SIZE:+, disk ${DISK_SIZE}G}"
log "Pool:          ${POOL:-<none: legacy /vms grant>}"
[[ $DRY_RUN -eq 1 ]] && log "Mode:          dry-run (no changes will be made)"

# ── phase 1: service account ──────────────────────────────────────────────────
step "Phase 1: Service account (${DEVPOD_USER})"

# User
if pveum user list --output-format json 2>/dev/null | grep -q "\"userid\":\"${DEVPOD_USER}\""; then
    log "User ${DEVPOD_USER} already exists"
else
    run pveum user add "${DEVPOD_USER}" --comment "DevPod service account"
    [[ $DRY_RUN -eq 0 ]] && log "Created user ${DEVPOD_USER}"
fi

# Token
TOKEN_VALUE=""
if pveum user token list "${DEVPOD_USER}" --output-format json 2>/dev/null | grep -q "\"tokenid\":\"${DEVPOD_TOKEN_NAME}\""; then
    log "Token ${DEVPOD_TOKEN_ID} already exists"
else
    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] pvesh create /access/users/${DEVPOD_USER}/token/${DEVPOD_TOKEN_NAME} --expire 0 --privsep 1"
    else
        TOKEN_VALUE=$(pvesh create "/access/users/${DEVPOD_USER}/token/${DEVPOD_TOKEN_NAME}" \
            --expire 0 --privsep 1 --output-format json \
            | grep -o '"value":"[^"]*"' | cut -d'"' -f4)
        log "Created token ${DEVPOD_TOKEN_ID}"
    fi
fi

# grant: apply one role to both the user and the token. privsep=1 makes the
# effective permission the intersection of both, so they need identical grants.
grant() {  # grant <path> <role>
    run pvesh set /access/acl --path "$1" --roles "$2" --users  "${DEVPOD_USER}"
    run pvesh set /access/acl --path "$1" --roles "$2" --tokens "${DEVPOD_TOKEN_ID}"
}

if [[ -n "$POOL" ]]; then
    # Least-privilege mode: custom role, granted only on the pool.
    # PVE 9 dropped VM.Monitor in favour of VM.GuestAgent.Audit (agent IP lookup).
    PVE_MAJOR=$(pveversion 2>/dev/null | sed -E 's|^pve-manager/([0-9]+).*|\1|')
    [[ "$PVE_MAJOR" =~ ^[0-9]+$ ]] || die "Could not determine Proxmox major version from pveversion"
    if (( PVE_MAJOR >= 9 )); then GUEST_PRIV="VM.GuestAgent.Audit"; else GUEST_PRIV="VM.Monitor"; fi
    ROLE="DevPodVM"
    # No VM.Clone (cloning is allowed only from the template, via PVETemplateUser) and no
    # VM.Config.{CPU,Memory,Disk}: every VM gets the size set in the template.
    PRIVS="Pool.Allocate VM.Allocate VM.Audit VM.PowerMgmt VM.Config.Network VM.Config.Cloudinit VM.Config.Options ${GUEST_PRIV}"

    if pveum role list --output-format json 2>/dev/null | grep -q "\"roleid\":\"${ROLE}\""; then
        run pveum role modify "${ROLE}" --privs "${PRIVS}"
        log "Updated role ${ROLE}"
    else
        run pveum role add "${ROLE}" --privs "${PRIVS}"
        log "Created role ${ROLE}"
    fi

    if pveum pool list --output-format json 2>/dev/null | grep -q "\"poolid\":\"${POOL}\""; then
        log "Pool ${POOL} already exists"
    else
        run pveum pool add "${POOL}" --comment "DevPod workspaces"
        log "Created pool ${POOL}"
    fi

    grant "/pool/${POOL}"        "${ROLE}"
    grant "/vms/${VMID}"         "PVETemplateUser"
    grant "/storage/${STORAGE}"  "PVEDatastoreUser"
    grant "/sdn/zones"           "PVESDNUser"
    [[ $DRY_RUN -eq 0 ]] && log "ACL grants applied on /pool/${POOL}, /vms/${VMID} (template, clone-only), /storage/${STORAGE}, /sdn/zones"
else
    # Legacy mode: broad grants (kept for backwards compatibility).
    # /vms — VM operations (VM.Audit, VM.Clone, VM.Config.*, VM.PowerMgmt, etc.)
    grant "/vms"                 "PVEVMAdmin"
    # /nodes/${NODE} — node-level audit (Sys.Audit for network/storage listing)
    grant "/nodes/${NODE}"       "PVEAuditor"
    # /storage/${STORAGE} — disk allocation for clones and cloud-init drives
    grant "/storage/${STORAGE}"  "PVEDatastoreUser"
    # /sdn/zones — SDN.Use required when cloning onto a bridge managed by Proxmox SDN
    grant "/sdn/zones"           "PVESDNUser"
    [[ $DRY_RUN -eq 0 ]] && log "ACL grants applied on /vms, /nodes/${NODE}, /storage/${STORAGE}, and /sdn/zones"
fi

if [[ -n "$TOKEN_VALUE" ]]; then
    echo ""
    echo "  ┌─────────────────────────────────────────────────────────────────┐"
    echo "  │  New API token — add to your environment before using DevPod:  │"
    echo "  │                                                                 │"
    echo "  │    export PROXMOX_TOKEN=${DEVPOD_TOKEN_ID}=${TOKEN_VALUE}"
    echo "  │                                                                 │"
    echo "  └─────────────────────────────────────────────────────────────────┘"
    echo ""
fi

# ── phase 2: template ─────────────────────────────────────────────────────────
step "Phase 2: Template (${TEMPLATE_NAME}, VMID ${VMID})"

# Idempotency: fully-created template → done; partial VM → destroy and retry
if [[ $DRY_RUN -eq 0 ]] && qm list 2>/dev/null | grep -q "^[[:space:]]*${VMID}[[:space:]]"; then
    if qm config "${VMID}" 2>/dev/null | grep -q "^template:"; then
        log "Template VMID ${VMID} already exists — nothing to do"
        echo ""
        echo "✓ Setup complete"
        exit 0
    fi
    log "Found partial VM ${VMID} (not yet a template) — destroying to recreate"
    qm destroy "${VMID}" --purge
fi

# On error after VM creation: destroy the partial VM but keep the image
PARTIAL_VM_CREATED=0
cleanup_on_error() {
    local rc=$?
    if [[ $rc -ne 0 && $PARTIAL_VM_CREATED -eq 1 ]]; then
        echo "" >&2
        echo "  Setup failed — cleaning up partial VM ${VMID}..." >&2
        qm destroy "${VMID}" --purge 2>/dev/null || true
        echo "  Partial VM removed. Re-run to retry." >&2
    fi
}
trap cleanup_on_error EXIT

# Enable snippets on local storage for the vendor cloud-init config
run mkdir -p /var/lib/vz/snippets
LOCAL_CONTENT=$(pvesh get /storage/local --output-format json 2>/dev/null \
    | grep -o '"content":"[^"]*"' | cut -d'"' -f4 || echo "")
if [[ -z "$LOCAL_CONTENT" ]]; then
    log "Warning: could not read local storage content types"
    log "If cloud-init setup fails, manually enable snippets in:"
    log "  Datacenter → Storage → local → Edit → Content → add Snippets"
elif echo "$LOCAL_CONTENT" | grep -q snippets; then
    log "Snippets already enabled on local storage"
else
    run pvesm set local --content "${LOCAL_CONTENT},snippets"
    [[ $DRY_RUN -eq 0 ]] && log "Enabled snippets on local storage"
fi

# Write vendor cloud-init config (installs qemu-guest-agent on first boot)
if [[ $DRY_RUN -eq 1 ]]; then
    log "[dry-run] Would write ${VENDOR_YAML}"
else
    cat > "${VENDOR_YAML}" <<'EOF'
#cloud-config
runcmd:
    - apt-get update -qq
    - apt-get install -y -qq qemu-guest-agent
    - systemctl enable --now qemu-guest-agent
EOF
    log "Written ${VENDOR_YAML}"
fi

# Download cloud image and verify checksum
IMG_FILENAME="${CODENAME}-server-cloudimg-amd64.img"
CHECKSUMS_URL="https://cloud-images.ubuntu.com/${CODENAME}/current/SHA256SUMS"

if [[ $DRY_RUN -eq 1 ]]; then
    log "[dry-run] Would download ${IMG_URL} to ${IMG_PATH}"
    log "[dry-run] Would verify checksum from ${CHECKSUMS_URL}"
else
    log "Downloading ${IMG_URL} ..."
    wget -q -O "${IMG_PATH}" "${IMG_URL}"
    log "Image downloaded"

    log "Verifying checksum ..."
    EXPECTED=$(wget -q -O - "${CHECKSUMS_URL}" | grep "${IMG_FILENAME}" | awk '{print $1}')
    [[ -z "$EXPECTED" ]] && die "Could not retrieve checksum for ${IMG_FILENAME}"
    ACTUAL=$(sha256sum "${IMG_PATH}" | awk '{print $1}')
    [[ "$EXPECTED" == "$ACTUAL" ]] || die "Checksum mismatch — download is corrupt (expected ${EXPECTED}, got ${ACTUAL})"
    log "Checksum OK"
fi

# Create VM
run qm create "${VMID}" \
    --name "${TEMPLATE_NAME}" \
    --memory "${MEMORY}" \
    --cores "${CORES}" \
    --ostype l26 \
    --net0 "virtio,bridge=${BRIDGE}" \
    --agent 1 \
    --serial0 socket \
    --vga serial0
[[ $DRY_RUN -eq 0 ]] && PARTIAL_VM_CREATED=1

# Import disk
if [[ $DRY_RUN -eq 1 ]]; then
    log "[dry-run] qm importdisk ${VMID} ${IMG_PATH} ${STORAGE} --format ${DISK_FORMAT}"
else
    qm importdisk "${VMID}" "${IMG_PATH}" "${STORAGE}" --format "${DISK_FORMAT}" > /dev/null
fi

# Attach disk — read the volume name Proxmox assigned rather than guessing it
if [[ $DRY_RUN -eq 1 ]]; then
    DISK_VOL="${STORAGE}:vm-${VMID}-disk-0"
    log "[dry-run] qm set ${VMID} --scsihw virtio-scsi-pci --virtio0 ${DISK_VOL},discard=on"
else
    DISK_VOL=$(qm config "${VMID}" | awk -F': ' '/^unused0:/{print $2}')
    [[ -z "$DISK_VOL" ]] && die "Could not find imported disk in VM ${VMID} config (unused0 missing)"
    qm set "${VMID}" --scsihw virtio-scsi-pci --virtio0 "${DISK_VOL},discard=on"
fi
run qm set "${VMID}" --boot order=virtio0
run qm set "${VMID}" --scsi1 "${STORAGE}:cloudinit"
run qm set "${VMID}" --cicustom "vendor=local:snippets/${TEMPLATE_NAME}-vendor.yaml"
run qm set "${VMID}" --ciupgrade 0
[[ -n "$DISK_SIZE" ]] && run qm resize "${VMID}" virtio0 "${DISK_SIZE}G"

# Convert to template
run qm template "${VMID}"
PARTIAL_VM_CREATED=0

# Cleanup downloaded image
run rm -f "${IMG_PATH}"


echo ""
if [[ $DRY_RUN -eq 1 ]]; then
    echo "✓ Dry run complete — no changes were made"
else
    echo "✓ Setup complete"
    echo ""
    echo "  Template '${TEMPLATE_NAME}' (VMID ${VMID}) is ready."
    echo ""
    echo "  Set in your DevPod provider config:"
    echo "    PROXMOX_TEMPLATE=${TEMPLATE_NAME}"
    [[ -n "$POOL" ]] && echo "    PROXMOX_POOL=${POOL}"
fi
echo ""
