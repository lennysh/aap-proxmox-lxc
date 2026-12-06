#!/usr/bin/env bash
# Provision a RHEL 9.6+ Proxmox LXC container configured for Option A (AAP 2.7 containerized installer).
# Either pulls an OCI systemd image (default: registry.access.redhat.com/ubi9/ubi-init:latest)
# via skopeo on PVE 9.1+, or uses a prebuilt vztmpl tarball (--template).
set -euo pipefail

DRY_RUN=0
MODE="unprivileged-idmap"   # or "privileged"
VMID=""
HOSTNAME="aap-lxc-01"
IMAGE="registry.access.redhat.com/ubi9/ubi-init:latest"
TEMPLATE=""
TEMPLATE_STORAGE=""
ROOTFS="local-zfs:60"
MEMORY="16384"
SWAP="4096"
CORES="4"
BRIDGE="vmbr0"
VLAN_TAG=""
IP_CIDR="dhcp"
GW=""
NAMESERVER=""
SEARCHDOMAIN=""
OSTYPE="centos"
SSH_KEYS=""
NESTED_UID_START="200000"
NESTED_UID_COUNT="65536"
START_CT=0

usage() {
  cat <<'EOF'
Usage: create-aap-lxc.sh --vmid ID [options]

Required:
  --vmid ID                 Proxmox CT VMID (e.g. 300)

Image / Template source (defaults to --image registry.access.redhat.com/ubi9/ubi-init:latest):
  --image REF               OCI image to pull via skopeo on PVE 9.1+
  --template-storage STORE  vztmpl storage (dir/nfs/cifs) for OCI pull (auto-detected if 1 exists)
  --template VOLID          Use an existing vztmpl tarball instead of pulling an OCI image
                            (e.g. nfs-isos:vztmpl/rhel-9.6-rootfs.tar.zst)

Options:
  --mode MODE               unprivileged-idmap (default) | privileged
  --hostname NAME           CT hostname (default: aap-lxc-01)
  --rootfs SPEC             Proxmox rootfs spec (default: local-zfs:60, e.g. Storage:60)
  --memory MB               RAM in MB; >= 15000 required by AAP preflight (default: 16384)
  --swap MB                 Swap in MB (default: 4096)
  --cores N                 CPU cores (default: 4)
  --bridge IFACE            Proxmox bridge (default: vmbr0)
  --vlan TAG                Optional VLAN tag (1-4094) for eth0
  --ip CIDR|dhcp            IPv4 config for eth0 (default: dhcp)
  --gw IP                   Default gateway IPv4 (optional)
  --nameserver IPS          DNS servers, space-separated (optional)
  --searchdomain DOM        DNS search domain (optional)
  --ostype TYPE             pct ostype (default: centos; or unmanaged)
  --ssh-keys PATH           Host path to authorized_keys file (optional)
  --nested-start UID        Host start UID/GID for CT 100000..165535 (default: 200000)
  --start                   Start CT after creation
  -n, --dry-run             Print commands and conf additions without executing
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vmid) VMID="${2:?}"; shift 2 ;;
    --hostname) HOSTNAME="${2:?}"; shift 2 ;;
    --image) IMAGE="${2:?}"; shift 2 ;;
    --template) TEMPLATE="${2:?}"; shift 2 ;;
    --template-storage) TEMPLATE_STORAGE="${2:?}"; shift 2 ;;
    --rootfs) ROOTFS="${2:?}"; shift 2 ;;
    --mode) MODE="${2:?}"; shift 2 ;;
    --memory) MEMORY="${2:?}"; shift 2 ;;
    --swap) SWAP="${2:?}"; shift 2 ;;
    --cores) CORES="${2:?}"; shift 2 ;;
    --bridge) BRIDGE="${2:?}"; shift 2 ;;
    --vlan) VLAN_TAG="${2:?}"; shift 2 ;;
    --ip) IP_CIDR="${2:?}"; shift 2 ;;
    --gw) GW="${2:?}"; shift 2 ;;
    --nameserver) NAMESERVER="${2:?}"; shift 2 ;;
    --searchdomain) SEARCHDOMAIN="${2:?}"; shift 2 ;;
    --ostype) OSTYPE="${2:?}"; shift 2 ;;
    --ssh-keys) SSH_KEYS="${2:?}"; shift 2 ;;
    --nested-start) NESTED_UID_START="${2:?}"; shift 2 ;;
    --start) START_CT=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ -z "$VMID" ]]; then
  echo "Error: --vmid is required." >&2
  usage
  exit 2
fi

if [[ "$MODE" != "unprivileged-idmap" && "$MODE" != "privileged" ]]; then
  echo "Error: --mode must be 'unprivileged-idmap' or 'privileged'." >&2
  exit 2
fi

if (( MEMORY < 15000 )); then
  echo "WARNING: AAP 2.7 preflight requires ansible_memtotal_mb >= 15000 (requested: ${MEMORY})." >&2
fi

if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
  echo "Run as root on the Proxmox VE host (or use --dry-run)." >&2
  exit 1
fi

run_cmd() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf 'DRY-RUN:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

pick_vztmpl_storage() {
  local stores
  stores="$(pvesm status --content vztmpl 2>/dev/null | awk '$2 ~ /^(dir|nfs|cifs)$/ && $3 == "active" {print $1}')"
  local count
  count="$(printf '%s\n' "$stores" | sed '/^$/d' | wc -l)"
  if [[ "$count" -eq 1 ]]; then
    printf '%s\n' "$stores"
    return 0
  elif [[ "$count" -eq 0 ]]; then
    echo "Error: no active dir/nfs/cifs storage with 'vztmpl' content found." >&2
    exit 1
  else
    echo "Error: multiple vztmpl storages found (${stores//$'\n'/, }); pass --template-storage." >&2
    exit 1
  fi
}

if [[ -z "$TEMPLATE" ]]; then
  TAR_NAME="$(printf '%s' "${IMAGE##*/}" | tr ':/@' '_')-oci.tar"
  if [[ -z "$TEMPLATE_STORAGE" ]]; then
    if [[ $DRY_RUN -eq 1 ]] && ! command -v pvesm >/dev/null 2>&1; then
      TEMPLATE_STORAGE="<auto-vztmpl-storage>"
    else
      TEMPLATE_STORAGE="$(pick_vztmpl_storage)"
    fi
  fi
  TEMPLATE="${TEMPLATE_STORAGE}:vztmpl/${TAR_NAME}"
  if [[ $DRY_RUN -eq 1 ]] && ! command -v pvesm >/dev/null 2>&1; then
    TAR_PATH="/mnt/pve/${TEMPLATE_STORAGE}/template/cache/${TAR_NAME}"
  else
    TAR_PATH="$(pvesm path "$TEMPLATE" 2>/dev/null | tail -n 1)"
  fi

  echo "==> Preparing OCI template ${TEMPLATE} from docker://${IMAGE}"
  if [[ -n "$TAR_PATH" && -f "$TAR_PATH" ]]; then
    echo "    Reusing existing ${TAR_PATH}"
  else
    if [[ $DRY_RUN -eq 0 ]] && ! command -v skopeo >/dev/null 2>&1; then
      echo "Error: skopeo not found on PVE host (apt install skopeo) or pass --template." >&2
      exit 1
    fi
    TMP_TAR="${TAR_PATH}.tmp.$$"
    run_cmd skopeo copy "docker://${IMAGE}" "oci-archive:${TMP_TAR}"
    run_cmd mv -f "$TMP_TAR" "$TAR_PATH"
  fi
fi

NET0="name=eth0,bridge=${BRIDGE},host-managed=1"
if [[ -n "$VLAN_TAG" ]]; then
  if ! [[ "$VLAN_TAG" =~ ^[0-9]+$ ]] || (( VLAN_TAG < 1 || VLAN_TAG > 4094 )); then
    echo "Error: --vlan must be an integer between 1 and 4094 (got '${VLAN_TAG}')." >&2
    exit 2
  fi
  NET0="${NET0},tag=${VLAN_TAG}"
fi
NET0="${NET0},ip=${IP_CIDR}"
if [[ -n "$GW" && "$IP_CIDR" != "dhcp" ]]; then
  NET0="${NET0},gw=${GW}"
fi

UNPRIV="1"
if [[ "$MODE" == "privileged" ]]; then
  UNPRIV="0"
fi

PCT_ARGS=(
  pct create "$VMID" "$TEMPLATE"
  --hostname "$HOSTNAME"
  --rootfs "$ROOTFS"
  --memory "$MEMORY"
  --swap "$SWAP"
  --cores "$CORES"
  --ostype "$OSTYPE"
  --unprivileged "$UNPRIV"
  --features "nesting=1,fuse=1"
  --dev0 "path=/dev/net/tun,mode=0666"
  --cmode tty
  --console 1
  --tty 2
  --net0 "$NET0"
)

if [[ -n "$NAMESERVER" ]]; then
  PCT_ARGS+=(--nameserver "$NAMESERVER")
fi
if [[ -n "$SEARCHDOMAIN" ]]; then
  PCT_ARGS+=(--searchdomain "$SEARCHDOMAIN")
fi
if [[ -n "$SSH_KEYS" ]]; then
  PCT_ARGS+=(--ssh-public-keys "$SSH_KEYS")
fi

echo "==> Creating LXC CT ${VMID} (${HOSTNAME}, mode=${MODE})"
run_cmd "${PCT_ARGS[@]}"

CONF_FILE="/etc/pve/lxc/${VMID}.conf"
EXTRA_LINES=()

if [[ "$MODE" == "unprivileged-idmap" ]]; then
  EXTRA_LINES+=(
    "lxc.idmap: u 0 100000 65536"
    "lxc.idmap: g 0 100000 65536"
    "lxc.idmap: u 100000 ${NESTED_UID_START} ${NESTED_UID_COUNT}"
    "lxc.idmap: g 100000 ${NESTED_UID_START} ${NESTED_UID_COUNT}"
  )
fi

echo "==> Appending LXC idmap lines to ${CONF_FILE}"
if [[ $DRY_RUN -eq 1 ]]; then
  for line in "${EXTRA_LINES[@]}"; do
    echo "DRY-RUN: append '${line}' -> ${CONF_FILE}"
  done
  echo "DRY-RUN: pct mount ${VMID} -> mask systemd-firstboot.service, seed /etc/locale.conf & /etc/machine-id -> pct unmount ${VMID}"
else
  for line in "${EXTRA_LINES[@]}"; do
    printf '%s\n' "$line" >> "$CONF_FILE"
  done
  # Prevent interactive systemd-firstboot from blocking pts/0 & systemctl --wait on ubi9/ubi-init.
  pct mount "$VMID" >/dev/null
  rootfs_mnt="/var/lib/lxc/${VMID}/rootfs"
  mkdir -p "${rootfs_mnt}/etc/systemd/system"
  ln -sf /dev/null "${rootfs_mnt}/etc/systemd/system/systemd-firstboot.service"
  if [[ ! -s "${rootfs_mnt}/etc/locale.conf" ]]; then
    printf 'LANG=C.UTF-8\n' > "${rootfs_mnt}/etc/locale.conf"
  fi
  if [[ ! -s "${rootfs_mnt}/etc/machine-id" ]]; then
    systemd-id128 new > "${rootfs_mnt}/etc/machine-id"
  fi
  if [[ "$UNPRIV" == "1" ]]; then
    chown -h 100000:100000 "${rootfs_mnt}/etc/systemd/system/systemd-firstboot.service" \
      "${rootfs_mnt}/etc/locale.conf" "${rootfs_mnt}/etc/machine-id" 2>/dev/null || true
  fi
  pct unmount "$VMID" >/dev/null
fi

if [[ $START_CT -eq 1 ]]; then
  echo "==> Starting CT ${VMID}"
  run_cmd pct start "$VMID"
fi

echo "==> Done. Next: pct enter ${VMID}, register RHEL, install sudo/openssh-server/ansible-core, create 'aap' user, and run check-lxc-readiness.sh."
