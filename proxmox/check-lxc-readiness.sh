#!/usr/bin/env bash
# Validate Proxmox LXC guest prerequisites before running the AAP 2.7 containerized installer.
# Run INSIDE the LXC container as the non-root AAP user (with sudo available).
set -euo pipefail

PASS=0
WARN=0
FAIL=0

ok()   { echo "  [PASS] $*"; PASS=$((PASS + 1)); }
warn() { echo "  [WARN] $*"; WARN=$((WARN + 1)); }
fail() { echo "  [FAIL] $*"; FAIL=$((FAIL + 1)); }

echo "=== AAP 2.7 LXC Guest Readiness Check ==="
echo "User: $(id -un) (uid=$(id -u))  Host: $(hostname -f 2>/dev/null || hostname)"

if [[ "$(id -u)" -eq 0 ]]; then
  fail "Running as root; AAP 2.7 preflight requires a non-root user (ansible_user_uid != 0)."
else
  ok "Non-root user ($(id -un), uid=$(id -u))."
fi

if sudo -n true 2>/dev/null; then
  ok "Passwordless sudo is working."
else
  warn "Passwordless sudo not configured (use -K with ansible-playbook if sudo prompts)."
fi

echo
echo "--- 1. OS & Ansible-Core ---"
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  source /etc/os-release
  if [[ "${ID:-}" == "rhel" ]]; then
    ok "OS ID is 'rhel' (VERSION_ID=${VERSION_ID:-unknown})."
  else
    fail "OS ID is '${ID:-unknown}', expected 'rhel' >= 9.6 (preflight asserts ansible_distribution == 'RedHat')."
  fi
  if python3 -c "import sys; v=tuple(int(x) for x in '${VERSION_ID:-0}'.split('.')[:2]); sys.exit(0 if v >= (9,6) else 1)" 2>/dev/null; then
    ok "RHEL version ${VERSION_ID} >= 9.6."
  else
    fail "RHEL version '${VERSION_ID:-unknown}' is < 9.6."
  fi
else
  fail "/etc/os-release missing."
fi

if command -v ansible-playbook >/dev/null 2>&1; then
  av="$(ansible-playbook --version | awk 'NR==1{print $NF}' | tr -d '[]')"
  if [[ "$av" == 2.14.* || "$av" == 2.16.* ]]; then
    ok "ansible-core version ${av} matches supported 2.14 / 2.16."
  else
    warn "ansible-core version ${av} detected; AAP 2.7 preflight asserts 2.14 or 2.16 on the control node."
  fi
else
  warn "ansible-playbook not installed on this host (OK if running Ansible from a separate control node)."
fi

echo
echo "--- 2. Memory & Systemd ---"
MEM_MB="$(awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
if (( MEM_MB >= 15000 )); then
  ok "MemTotal is ${MEM_MB} MB (>= 15000 MB required)."
else
  fail "MemTotal is ${MEM_MB} MB (< 15000 MB required by AAP preflight)."
fi

if [[ "$(ps -p 1 -o comm=)" == "systemd" ]]; then
  ok "PID 1 is systemd."
else
  fail "PID 1 is not systemd ($(ps -p 1 -o comm=))."
fi

logind_state="$(systemctl is-active systemd-logind.service 2>/dev/null || true)"
if [[ "$logind_state" == "active" ]]; then
  ok "systemd-logind is active."
else
  fail "systemd-logind is '${logind_state:-unknown}' (ubi-init masks it): sudo systemctl unmask --now systemd-logind"
fi

if [[ -s /etc/machine-id ]] && ! findmnt -n /etc/machine-id >/dev/null 2>&1; then
  ok "/etc/machine-id is populated and persistent ($(cat /etc/machine-id))."
else
  fail "/etc/machine-id is empty or transient; run: sudo systemd-machine-id-setup --commit"
fi

if systemctl --user status >/dev/null 2>&1 || loginctl show-user "$(id -un)" >/dev/null 2>&1; then
  ok "systemd-logind / user session reachable."
else
  warn "systemctl --user not active yet (try: sudo loginctl enable-linger $(id -un) && re-login)."
fi

echo
echo "--- 3. Kernel & Network Sysctls ---"
check_sysctl_min() {
  local key="$1" min_val="$2" scope="$3"
  local path="/proc/sys/${key//./\/}"
  if [[ -r "$path" ]]; then
    local val
    val="$(<"$path")"
    if (( val >= min_val )); then
      ok "${key} = ${val} (>= ${min_val}) [${scope}]"
    else
      if [[ "$scope" == "host-global" ]]; then
        fail "${key} = ${val} (< ${min_val}). Set on Proxmox host via pve-host-prep.sh."
      else
        warn "${key} = ${val} (< ${min_val}). Installer will try sysctl inside LXC netns."
      fi
    fi
  else
    warn "Cannot read ${path}."
  fi
}

check_sysctl_min "kernel.keys.maxkeys" 4096 "host-global"
check_sysctl_min "kernel.keys.maxbytes" 409600 "host-global"
check_sysctl_min "fs.inotify.max_user_instances" 8192 "host-global"
check_sysctl_min "fs.inotify.max_user_watches" 524288 "host-global"
check_sysctl_min "net.core.somaxconn" 4096 "netns"
check_sysctl_min "net.ipv4.tcp_max_syn_backlog" 4096 "netns"

if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
  ups="$(</proc/sys/net/ipv4/ip_unprivileged_port_start)"
  if (( ups <= 80 )); then
    ok "net.ipv4.ip_unprivileged_port_start = ${ups} (<= 80)"
  else
    warn "net.ipv4.ip_unprivileged_port_start = ${ups} (> 80); testing sysctl write capability..."
  fi
  if sudo -n sysctl -w "net.ipv4.ip_unprivileged_port_start=${ups}" >/dev/null 2>&1; then
    ok "net.ipv4.ip_unprivileged_port_start is writable inside this LXC netns."
  else
    warn "Cannot write net.ipv4.ip_unprivileged_port_start inside LXC (set envoy_http_port/envoy_https_port >= 1024 if needed)."
  fi
fi

echo
echo "--- 4. User Namespace & Rootless Podman ---"
if [[ -r /proc/self/uid_map ]]; then
  echo "  /proc/self/uid_map:"
  sed 's/^/    /' /proc/self/uid_map
fi

USER_NAME="$(id -un)"
if grep -q "^${USER_NAME}:" /etc/subuid 2>/dev/null && grep -q "^${USER_NAME}:" /etc/subgid 2>/dev/null; then
  ok "/etc/subuid and /etc/subgid have entries for ${USER_NAME}."
else
  warn "No /etc/subuid or /etc/subgid entry for ${USER_NAME} yet (AAP installer subids role adds 100000:65536)."
fi

if command -v podman >/dev/null 2>&1; then
  if podman unshare id >/dev/null 2>&1; then
    ok "podman unshare id succeeded."
  else
    fail "podman unshare id failed — check lxc.idmap (need CT UIDs 100000..165535 mapped) or use privileged LXC."
  fi
  if [[ -c /dev/net/tun ]]; then
    ok "/dev/net/tun present (slirp4netns/pasta for execution & decision environments)."
  else
    fail "/dev/net/tun missing — EE jobs use slirp4netns; on PVE: pct set <vmid> --dev0 path=/dev/net/tun,mode=0666"
  fi
  if [[ -c /dev/fuse ]]; then
    ok "/dev/fuse present (fuse-overlayfs available if ZFS blocks kernel overlay)."
  else
    warn "/dev/fuse not present (enable features: fuse=1 on Proxmox CT if using ZFS rootfs)."
  fi
else
  warn "podman not installed yet (installer installs crun, podman, slirp4netns, fuse-overlayfs)."
fi

echo
echo "=== Summary: ${PASS} passed, ${WARN} warnings, ${FAIL} failed ==="
if (( FAIL > 0 )); then
  exit 1
fi
