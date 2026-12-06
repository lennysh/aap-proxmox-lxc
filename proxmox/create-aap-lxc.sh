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
HOST_MANAGED_NET="auto"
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
  --host-managed-net MODE   auto (default) | 1 | 0. Let the PVE host configure eth0 IP/DHCP.
                            auto = 1 for OCI images (ubi-init ships no NetworkManager/dhclient),
                            0 for --template tarballs. Requires PVE 9.1+ when enabled.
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
    --host-managed-net) HOST_MANAGED_NET="${2:?}"; shift 2 ;;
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

if [[ "$HOST_MANAGED_NET" == "auto" ]]; then
  if [[ -z "$TEMPLATE" ]]; then HOST_MANAGED_NET=1; else HOST_MANAGED_NET=0; fi
elif [[ "$HOST_MANAGED_NET" != "0" && "$HOST_MANAGED_NET" != "1" ]]; then
  echo "Error: --host-managed-net must be 'auto', '1', or '0'." >&2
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

NET0="name=eth0,bridge=${BRIDGE}"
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
if [[ "$HOST_MANAGED_NET" == "1" ]]; then
  NET0="${NET0},host-managed=1"
fi

UNPRIV="1"
FEATURES="nesting=1,fuse=1"
if [[ "$MODE" == "privileged" ]]; then
  UNPRIV="0"
else
  # crun creates a session keyring per container; unprivileged CTs otherwise get ENOSYS for keyctl().
  FEATURES="${FEATURES},keyctl=1"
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
  --features "$FEATURES"
  --cmode tty
  --console 1
  --tty 2
  --net0 "$NET0"
  # Rootless Podman EE/DE containers use slirp4netns/pasta networking, which needs /dev/net/tun.
  --dev0 "path=/dev/net/tun,mode=0666"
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

# Note: Proxmox rejects lxc.sysctl.* keys in CT configs, so net.* sysctls are left to the AAP installer,
# which sets them inside the CT's own network namespace.

echo "==> Appending LXC config lines to ${CONF_FILE}"
if [[ $DRY_RUN -eq 1 ]]; then
  for line in "${EXTRA_LINES[@]}"; do
    echo "DRY-RUN: append '${line}' -> ${CONF_FILE}"
  done
else
  for line in "${EXTRA_LINES[@]}"; do
    printf '%s\n' "$line" >> "$CONF_FILE"
  done
fi

# Fix up systemd units in the rootfs before first boot:
# - systemd-firstboot: ubi-init ships an empty /etc/machine-id, so first boot runs the interactive
#   firstboot wizard on the console, which blocks the whole boot transaction indefinitely.
# - systemd-logind: masked in ubi-init, but required for `loginctl enable-linger` / `systemctl --user`.
echo "==> Masking systemd-firstboot and unmasking systemd-logind in CT ${VMID} rootfs"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "DRY-RUN: pct mount ${VMID}; ln -sfn /dev/null etc/systemd/system/systemd-firstboot.service; rm masked etc/systemd/system/systemd-logind.service; pct unmount ${VMID}"
else
  pct mount "$VMID" >/dev/null
  ROOTFS_DIR="/var/lib/lxc/${VMID}/rootfs"
  (
    set -e
    UNIT_DIR="${ROOTFS_DIR}/etc/systemd/system"
    [[ -d "$UNIT_DIR" ]] || exit 0
    ln -sfn /dev/null "${UNIT_DIR}/systemd-firstboot.service"
    if [[ "$(readlink "${UNIT_DIR}/systemd-logind.service" 2>/dev/null)" == "/dev/null" ]]; then
      rm -f "${UNIT_DIR}/systemd-logind.service"
    fi
  ) || { pct unmount "$VMID"; exit 1; }
  pct unmount "$VMID"
fi

if [[ $START_CT -eq 1 ]]; then
  echo "==> Starting CT ${VMID}"
  run_cmd pct start "$VMID"
fi

echo "==> Done. Next: pct enter ${VMID},"
echo "    register RHEL, install sudo/openssh-server/ansible-core, create 'aap' user, and run check-lxc-readiness.sh."
echo "    (build-seed-ct.sh automates all of this.)"
