#!/usr/bin/env bash
# Prepare a Proxmox VE host to run rootless Podman AAP 2.7 inside LXC containers.
# Raises only kernel-global sysctls that are currently below AAP minimums (never lowers
# existing higher values) and ensures /etc/subuid & /etc/subgid cover the nested lxc.idmap range.
set -euo pipefail

DRY_RUN=0
SYSCTL_FILE="/etc/sysctl.d/99-aap-lxc.conf"
SUBID_RANGE_PRIMARY="100000:65536"
SUBID_RANGE_NESTED="200000:65536"

usage() {
  cat <<'EOF'
Usage: pve-host-prep.sh [--dry-run] [--nested-range START:COUNT]

Options:
  -n, --dry-run               Print intended changes without modifying the host
      --nested-range S:C      Extra subuid/subgid range for root on PVE (default: 200000:65536)
  -h, --help                  Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1; shift ;;
    --nested-range) SUBID_RANGE_NESTED="${2:?missing range}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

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

echo "==> Checking Proxmox cgroup hierarchy"
if [[ -d /sys/fs/cgroup ]]; then
  cg_type="$(stat -fc %T /sys/fs/cgroup || true)"
  echo "    /sys/fs/cgroup filesystem: ${cg_type}"
  if [[ "$cg_type" != "cgroup2fs" ]]; then
    echo "WARNING: cgroup2fs not detected; rootless Podman + systemd --user in LXC expects cgroup v2." >&2
  fi
fi

MEM_MB="$(awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
MAXKEYS="$(( MEM_MB / 100 + 100 ))"
if (( MAXKEYS < 4096 )); then MAXKEYS=4096; fi
MAXBYTES="$(( MAXKEYS * 100 ))"
if (( MAXBYTES < 409600 )); then MAXBYTES=409600; fi

# Only kernel-global sysctls that LXC guests cannot write inside their own namespace.
# Per-CT net.* sysctls (somaxconn, tcp_max_syn_backlog, ip_unprivileged_port_start) live in LXC conf.
DESIRED_SYSCTLS=(
  "kernel.keys.maxkeys:${MAXKEYS}"
  "kernel.keys.maxbytes:${MAXBYTES}"
  "fs.inotify.max_user_instances:8192"
  "fs.inotify.max_user_watches:524288"
)

SYSCTL_LINES=("# Managed by aap-proxmox-lxc (only raises kernel-global sysctls below AAP 2.7 minimums)")
NEEDS_SYSCTL=0

echo "==> Checking host kernel-global sysctls"
for spec in "${DESIRED_SYSCTLS[@]}"; do
  key="${spec%%:*}"
  target="${spec##*:}"
  current="$(sysctl -n "$key" 2>/dev/null || echo 0)"
  if (( current >= target )); then
    echo "    ${key} = ${current} (already >= ${target}; leaving untouched)"
  else
    echo "    ${key} = ${current} (< ${target}; will raise to ${target})"
    SYSCTL_LINES+=("${key} = ${target}")
    NEEDS_SYSCTL=1
  fi
done

if [[ $NEEDS_SYSCTL -eq 1 ]]; then
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "DRY-RUN: write ${SYSCTL_FILE}:"
    printf '    %s\n' "${SYSCTL_LINES[@]}"
  else
    printf '%s\n' "${SYSCTL_LINES[@]}" > "${SYSCTL_FILE}"
  fi
  run_cmd sysctl --system
else
  echo "    No host sysctl changes needed."
fi

range_covered() {
  local file="$1" want_start="$2" want_count="$3"
  local want_end=$(( want_start + want_count ))
  [[ -f "$file" ]] || return 1
  awk -F: -v ws="$want_start" -v we="$want_end" '
    /^[[:space:]]*(#|$)/ { next }
    $1 == "root" && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
      if ($2 <= ws && ($2 + $3) >= we) { found=1; exit 0 }
    }
    END { exit(found ? 0 : 1) }
  ' "$file"
}

ensure_subid_entry() {
  local file="$1"
  local range="$2"
  local start="${range%%:*}"
  local count="${range##*:}"
  local entry="root:${range}"
  if range_covered "$file" "$start" "$count"; then
    echo "    ${file}: root range ${range} is already covered"
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "DRY-RUN: append '${entry}' to ${file}"
  else
    touch "$file"
    printf '%s\n' "$entry" >> "$file"
    echo "    ${file}: added ${entry}"
  fi
}

echo "==> Ensuring Proxmox root subuid/subgid ranges for unprivileged nested LXC idmap"
for f in /etc/subuid /etc/subgid; do
  ensure_subid_entry "$f" "$SUBID_RANGE_PRIMARY"
  ensure_subid_entry "$f" "$SUBID_RANGE_NESTED"
done

echo "==> Done."
