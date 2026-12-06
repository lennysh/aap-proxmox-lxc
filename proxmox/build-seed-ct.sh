#!/usr/bin/env bash
# Build a golden RHEL 9.x LXC seed template on Proxmox VE from ubi9/ubi-init.
# Installs all base + AAP 2.7 prerequisite RPMs, creates the non-root 'aap' user,
# scrubs machine-id / SSH host keys / RHSM identity, and runs `pct template`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN=0
VMID="399"
HOSTNAME="aap-rhel9-seed"
IMAGE="registry.access.redhat.com/ubi9/ubi-init:latest"
TEMPLATE=""
TEMPLATE_STORAGE=""
ROOTFS="Storage:30"
MODE="unprivileged-idmap"
BRIDGE="vmbr0"
VLAN_TAG=""
IP_CIDR="dhcp"
GW=""
NAMESERVER=""
SSH_KEY_FILE=""
AAP_USER="aap"
ACTIVATION_KEY=""
RHSM_ORG=""
RHSM_USER=""
KEEP_REGISTERED=0
NO_TEMPLATE=0

usage() {
  cat <<'EOF'
Usage: build-seed-ct.sh [options]

Builds a reusable RHEL 9.x Proxmox LXC template for cloning multi-node AAP clusters.

Options:
  --vmid ID                 Seed CT/Template VMID (default: 399)
  --hostname NAME           Temporary seed hostname (default: aap-rhel9-seed)
  --image REF               OCI image (default: registry.access.redhat.com/ubi9/ubi-init:latest)
  --template-storage STORE  vztmpl storage for OCI pull (auto-detected if 1 exists)
  --template VOLID          Existing vztmpl tarball instead of OCI pull
  --rootfs SPEC             Proxmox rootfs spec (default: Storage:30)
  --mode MODE               unprivileged-idmap (default) | privileged
  --bridge IFACE            Proxmox bridge (default: vmbr0)
  --vlan TAG                Optional VLAN tag (1-4094) for eth0
  --ip CIDR|dhcp            Temporary IPv4 for package install (default: dhcp)
  --gw IP                   Default gateway if static IP
  --nameserver IPS          DNS servers
  --ssh-key VALUE           Public key file path OR inline key string for root and aap user
  --aap-user USER           Non-root sudo user to create (default: aap)
  --activation-key KEY      RHSM activation key (requires --org)
  --org ORG_ID              RHSM organization ID
  --rhsm-user USER          RHSM username (reads password from RHSM_PASSWORD env var)
  --keep-registered         Do not unregister RHSM before converting to template
  --no-template             Leave as stopped CT instead of running `pct template`
  -n, --dry-run             Print planned commands without modifying Proxmox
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
    --bridge) BRIDGE="${2:?}"; shift 2 ;;
    --vlan) VLAN_TAG="${2:?}"; shift 2 ;;
    --ip) IP_CIDR="${2:?}"; shift 2 ;;
    --gw) GW="${2:?}"; shift 2 ;;
    --nameserver) NAMESERVER="${2:?}"; shift 2 ;;
    --ssh-key) SSH_KEY_FILE="${2:?}"; shift 2 ;;
    --aap-user) AAP_USER="${2:?}"; shift 2 ;;
    --activation-key) ACTIVATION_KEY="${2:?}"; shift 2 ;;
    --org) RHSM_ORG="${2:?}"; shift 2 ;;
    --rhsm-user) RHSM_USER="${2:?}"; shift 2 ;;
    --keep-registered) KEEP_REGISTERED=1; shift ;;
    --no-template) NO_TEMPLATE=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
  echo "Run as root on the Proxmox VE host (or use --dry-run)." >&2
  exit 1
fi

if [[ -n "$ACTIVATION_KEY" && -z "$RHSM_ORG" ]]; then
  echo "Error: --activation-key requires --org." >&2
  exit 2
fi

SSH_TEMP_KEY_FILE=""
cleanup_temp_key() {
  if [[ -n "$SSH_TEMP_KEY_FILE" && -f "$SSH_TEMP_KEY_FILE" ]]; then
    rm -f "$SSH_TEMP_KEY_FILE"
  fi
}
trap cleanup_temp_key EXIT

if [[ -n "$SSH_KEY_FILE" ]]; then
  if [[ -r "$SSH_KEY_FILE" && ! "$SSH_KEY_FILE" =~ $'\n' ]]; then
    :
  else
    SSH_TEMP_KEY_FILE="$(mktemp /tmp/aap-seed-sshkey.XXXXXX)"
    line_count=0
    while IFS= read -r line; do
      [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
      if [[ "$line" =~ ^[[:space:]]*(ssh-|ecdsa-sha2-|sk-) ]]; then
        printf '%s\n' "$line" >> "$SSH_TEMP_KEY_FILE"
        line_count=$((line_count + 1))
      else
        echo "Error: invalid SSH public key line in --ssh-key: '${line}'" >&2
        exit 2
      fi
    done <<< "$SSH_KEY_FILE"
    if (( line_count == 0 )); then
      echo "Error: --ssh-key '${SSH_KEY_FILE}' is neither a readable file nor valid public key(s)." >&2
      exit 2
    fi
    SSH_KEY_FILE="$SSH_TEMP_KEY_FILE"
  fi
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

CREATE_ARGS=(
  --vmid "$VMID"
  --hostname "$HOSTNAME"
  --rootfs "$ROOTFS"
  --memory 16384
  --swap 4096
  --cores 4
  --mode "$MODE"
  --bridge "$BRIDGE"
  --ip "$IP_CIDR"
  --image "$IMAGE"
  --start
)
[[ -n "$TEMPLATE" ]] && CREATE_ARGS+=(--template "$TEMPLATE")
[[ -n "$TEMPLATE_STORAGE" ]] && CREATE_ARGS+=(--template-storage "$TEMPLATE_STORAGE")
[[ -n "$VLAN_TAG" ]] && CREATE_ARGS+=(--vlan "$VLAN_TAG")
[[ -n "$GW" ]] && CREATE_ARGS+=(--gw "$GW")
[[ -n "$NAMESERVER" ]] && CREATE_ARGS+=(--nameserver "$NAMESERVER")
[[ -n "$SSH_KEY_FILE" ]] && CREATE_ARGS+=(--ssh-keys "$SSH_KEY_FILE")
[[ $DRY_RUN -eq 1 ]] && CREATE_ARGS+=(--dry-run)

echo "==> Step 1: Creating and starting seed CT ${VMID}"
"${SCRIPT_DIR}/create-aap-lxc.sh" "${CREATE_ARGS[@]}"

if [[ $DRY_RUN -eq 0 ]]; then
  echo "==> Step 2: Waiting for systemd & network inside CT ${VMID}"
  booted=0
  for _ in $(seq 1 60); do
    state="$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)"
    if [[ "$state" == "running" || "$state" == "degraded" ]]; then
      booted=1
      break
    fi
    sleep 2
  done
  if [[ $booted -eq 0 ]]; then
    echo "Error: CT ${VMID} did not finish booting within 120s (systemd state: '${state:-unknown}')." >&2
    pct exec "$VMID" -- systemctl list-jobs --no-pager >&2 || true
    exit 1
  fi
  for _ in $(seq 1 30); do
    pct exec "$VMID" -- getent hosts cdn.redhat.com >/dev/null 2>&1 && break
    sleep 2
  done
fi

echo "==> Step 3: Registering RHEL inside CT ${VMID}"
if [[ -n "$ACTIVATION_KEY" ]]; then
  run_cmd pct exec "$VMID" -- subscription-manager register --activationkey="$ACTIVATION_KEY" --org="$RHSM_ORG"
elif [[ -n "$RHSM_USER" ]]; then
  if [[ $DRY_RUN -eq 0 && -z "${RHSM_PASSWORD:-}" ]]; then
    echo "Error: set RHSM_PASSWORD env var when using --rhsm-user." >&2
    exit 1
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "DRY-RUN: pct exec ${VMID} -- subscription-manager register --username=${RHSM_USER} --password=<redacted>"
  else
    pct exec "$VMID" -- subscription-manager register --username="$RHSM_USER" --password="$RHSM_PASSWORD"
  fi
else
  echo "    No --activation-key or --rhsm-user supplied; assuming interactive or pre-configured RHSM."
  if [[ $DRY_RUN -eq 0 ]]; then
    pct exec "$VMID" -- subscription-manager status >/dev/null 2>&1 || pct exec "$VMID" -- subscription-manager register
  else
    echo "DRY-RUN: pct exec ${VMID} -- subscription-manager register"
  fi
fi

# ubi.repo would mix UBI content with the RHEL BaseOS/AppStream repos just enabled by RHSM.
if [[ $DRY_RUN -eq 1 ]]; then
  echo "DRY-RUN: pct exec ${VMID} -- disable /etc/yum.repos.d/ubi.repo"
else
  pct exec "$VMID" -- bash -c '[[ -f /etc/yum.repos.d/ubi.repo ]] && sed -i "s/^enabled[[:space:]]*=.*/enabled=0/" /etc/yum.repos.d/ubi.repo || true'
fi

PKGS=(
  sudo
  openssh-server
  ansible-core
  git
  podman
  crun
  slirp4netns
  fuse-overlayfs
  polkit
  python3-cryptography
  python3-psycopg2
  rsync
  gzip
  hostname
  iputils
  glibc-langpack-en
)

echo "==> Step 4: Installing prerequisite RPMs inside CT ${VMID}"
run_cmd pct exec "$VMID" -- dnf install -y "${PKGS[@]}"
run_cmd pct exec "$VMID" -- dnf clean all
run_cmd pct exec "$VMID" -- systemctl enable sshd

# ubi-init masks systemd-logind, which breaks `loginctl enable-linger` and `systemctl --user`
# (both required by the AAP installer for rootless Podman services).
echo "==> Step 4b: Unmasking systemd-logind inside CT ${VMID}"
run_cmd pct exec "$VMID" -- systemctl unmask systemd-logind.service
run_cmd pct exec "$VMID" -- systemctl start systemd-logind.service

echo "==> Step 4c: Installing check-lxc-readiness.sh as /usr/local/bin/check-lxc-readiness"
run_cmd pct push "$VMID" "${SCRIPT_DIR}/check-lxc-readiness.sh" /usr/local/bin/check-lxc-readiness --perms 0755

echo "==> Step 5: Creating non-root user '${AAP_USER}' with sudo access"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "DRY-RUN: create user '${AAP_USER}', add /etc/sudoers.d/${AAP_USER}, install SSH key"
else
  pct exec "$VMID" -- bash -c "
    set -euo pipefail
    id -u '${AAP_USER}' >/dev/null 2>&1 || useradd -m -s /bin/bash -G wheel '${AAP_USER}'
    printf '%s ALL=(ALL) NOPASSWD: ALL\n' '${AAP_USER}' > '/etc/sudoers.d/${AAP_USER}'
    chmod 0440 '/etc/sudoers.d/${AAP_USER}'
    mkdir -p '/home/${AAP_USER}/.ssh'
    chmod 0700 '/home/${AAP_USER}/.ssh'
    if [[ -f /root/.ssh/authorized_keys ]]; then
      cp /root/.ssh/authorized_keys '/home/${AAP_USER}/.ssh/authorized_keys'
      chmod 0600 '/home/${AAP_USER}/.ssh/authorized_keys'
    fi
    chown -R '${AAP_USER}:${AAP_USER}' '/home/${AAP_USER}/.ssh'
  "
fi

echo "==> Step 6: Scrubbing clone-unique state (machine-id, SSH host keys, RHSM)"
if [[ $KEEP_REGISTERED -eq 0 ]]; then
  run_cmd pct exec "$VMID" -- subscription-manager unregister || true
  run_cmd pct exec "$VMID" -- subscription-manager clean || true
fi
run_cmd pct exec "$VMID" -- rm -f /etc/ssh/ssh_host_*
# With an empty machine-id at boot, systemd bind-mounts a transient read-only one over /etc/machine-id.
run_cmd pct exec "$VMID" -- bash -c 'if findmnt -n /etc/machine-id >/dev/null; then umount /etc/machine-id; fi; truncate -s 0 /etc/machine-id'

echo "==> Step 7: Stopping CT ${VMID}"
run_cmd pct shutdown "$VMID" --timeout 60 || run_cmd pct stop "$VMID"

if [[ $NO_TEMPLATE -eq 0 ]]; then
  echo "==> Step 8: Converting CT ${VMID} into Proxmox template"
  run_cmd pct template "$VMID"
fi

echo "==> Seed build complete (VMID ${VMID}). Use provision-cluster.sh to clone your AAP topology."
