#!/usr/bin/env bash
# Clone a golden RHEL 9.x LXC seed template into a multi-node AAP 2.7 LXC cluster
# and generate a matching Ansible inventory file for ansible/playbooks/install-lxc.yml.
set -euo pipefail

DRY_RUN=0
CONFIG_FILE=""
OUT_INVENTORY=""
NO_START=0

# Defaults (overridden by --config and/or CLI flags)
SEED_VMID=399
VMID_START=310
TARGET_STORAGE="Storage"
FULL_CLONE=1
POOL_NAME=""
BRIDGE="vmbr0"
VLAN_TAG=""
DOMAIN="lab.local"
IP_MODE="dhcp"            # "static" | "dhcp" | "dhcp-to-static"
SUBNET_PREFIX="10.35.10"
IP_START_OCTET=150
NETMASK="24"
GATEWAY=""
NAMESERVER=""
AAP_USER="aap"
SSH_KEY_FILE=""            # File path or inline public key (e.g. "ssh-ed25519 AAAA...")
SSH_PUBLIC_KEY=""          # Optional alias for SSH_KEY_FILE
RHSM_ACTIVATION_KEY=""
RHSM_ORG=""
REGISTRY_CONF=""         # Optional file with USERNAME=/PASSWORD= for registry.redhat.io

GW_COUNT=2
CONTROLLER_COUNT=2
HUB_COUNT=1
EDA_COUNT=2
DB_COUNT=1
EXEC_COUNT=0
HOP_COUNT=0
METRICS_COUNT=0

GW_MEM=16384;         GW_CORES=4
CONTROLLER_MEM=16384; CONTROLLER_CORES=4
HUB_MEM=16384;        HUB_CORES=4
EDA_MEM=16384;        EDA_CORES=4
DB_MEM=16384;         DB_CORES=4
EXEC_MEM=16384;       EXEC_CORES=4
HOP_MEM=4096;         HOP_CORES=2
METRICS_MEM=16384;    METRICS_CORES=4
HUB_SHARED_DATA_PATH=""

usage() {
  cat <<'EOF'
Usage: provision-cluster.sh [--config cluster.conf] [options]

Clones SEED_VMID into the requested AAP 2.7 LXC nodes and generates an Ansible inventory.

Options:
  -c, --config FILE         Load cluster topology config file
  -o, --out-inventory PATH  Write generated Ansible inventory (default: ./inventory.generated)
      --pool NAME           New Proxmox resource pool name (prompted if omitted; must not exist)
      --seed-vmid ID        Override SEED_VMID
      --vmid-start ID       Override VMID_START
      --storage NAME        Override TARGET_STORAGE
      --vlan TAG            Optional VLAN tag (1-4094) for eth0
      --gw N                Number of automationgateway CTs
      --controller N        Number of automationcontroller CTs
      --hub N               Number of automationhub CTs
      --eda N               Number of automationeda CTs
      --db N                Number of managed database CTs (0 or 1)
      --exec N              Number of execution_nodes (execution) CTs
      --hop N               Number of execution_nodes (hop) CTs
      --metrics N           Number of automationmetrics CTs
      --registry-conf FILE  File with USERNAME=... and PASSWORD=... for registry.redhat.io
                            (written into the generated inventory as registry_username/password)
      --no-start            Clone and configure CTs without starting them
  -n, --dry-run             Print pct commands and preview generated inventory
  -h, --help                Show this help
EOF
}

# Pre-scan for --config so CLI flags can override config file values
ARGS=("$@")
for ((i=0; i<${#ARGS[@]}; i++)); do
  if [[ "${ARGS[$i]}" == "-c" || "${ARGS[$i]}" == "--config" ]]; then
    CONFIG_FILE="${ARGS[$((i+1))]:?missing config path}"
    if [[ ! -r "$CONFIG_FILE" ]]; then
      echo "Error: config file not readable: $CONFIG_FILE" >&2
      exit 2
    fi
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
  fi
done

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config) shift 2 ;;
    -o|--out-inventory) OUT_INVENTORY="${2:?}"; shift 2 ;;
    --pool) POOL_NAME="${2:?}"; shift 2 ;;
    --seed-vmid) SEED_VMID="${2:?}"; shift 2 ;;
    --vmid-start) VMID_START="${2:?}"; shift 2 ;;
    --storage) TARGET_STORAGE="${2:?}"; shift 2 ;;
    --vlan) VLAN_TAG="${2:?}"; shift 2 ;;
    --gw) GW_COUNT="${2:?}"; shift 2 ;;
    --controller) CONTROLLER_COUNT="${2:?}"; shift 2 ;;
    --hub) HUB_COUNT="${2:?}"; shift 2 ;;
    --eda) EDA_COUNT="${2:?}"; shift 2 ;;
    --db) DB_COUNT="${2:?}"; shift 2 ;;
    --exec) EXEC_COUNT="${2:?}"; shift 2 ;;
    --hop) HOP_COUNT="${2:?}"; shift 2 ;;
    --metrics) METRICS_COUNT="${2:?}"; shift 2 ;;
    --registry-conf) REGISTRY_CONF="${2:?}"; shift 2 ;;
    --no-start) NO_START=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
  echo "Run as root on the Proxmox VE host (or use --dry-run)." >&2
  exit 1
fi

if [[ "$IP_MODE" != "static" && "$IP_MODE" != "dhcp" && "$IP_MODE" != "dhcp-to-static" ]]; then
  echo "Error: IP_MODE must be 'static', 'dhcp', or 'dhcp-to-static' (got '${IP_MODE}')." >&2
  exit 2
fi

if [[ "$IP_MODE" == "dhcp-to-static" && $NO_START -eq 1 ]]; then
  echo "Error: IP_MODE=dhcp-to-static requires starting CTs (cannot combine with --no-start)." >&2
  exit 2
fi

if [[ -n "$SSH_PUBLIC_KEY" && -z "$SSH_KEY_FILE" ]]; then
  SSH_KEY_FILE="$SSH_PUBLIC_KEY"
fi

resolve_ssh_pubkey() {
  local val="$1"
  [[ -z "$val" ]] && return 0
  if [[ ! "$val" =~ $'\n' ]]; then
    if [[ -r "$val" ]]; then
      cat "$val"
      return 0
    elif [[ -n "$CONFIG_FILE" && "$val" != /* && -r "$(dirname "$CONFIG_FILE")/${val}" ]]; then
      cat "$(dirname "$CONFIG_FILE")/${val}"
      return 0
    fi
  fi
  local line valid_lines=""
  while IFS= read -r line; do
    [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^[[:space:]]*(ssh-|ecdsa-sha2-|sk-) ]]; then
      valid_lines+="${line}"$'\n'
    else
      echo "Error: invalid SSH public key line in SSH_KEY_FILE: '${line}'" >&2
      exit 2
    fi
  done <<< "$val"
  if [[ -z "$valid_lines" ]]; then
    echo "Error: SSH_KEY_FILE '${val}' is neither a readable file nor valid public key(s)." >&2
    exit 2
  fi
  printf '%s' "$valid_lines"
}

REGISTRY_USERNAME="<your RHN username>"
REGISTRY_PASSWORD="<your RHN password>"
if [[ -n "$REGISTRY_CONF" ]]; then
  if [[ ! -r "$REGISTRY_CONF" && -n "$CONFIG_FILE" && "$REGISTRY_CONF" != /* && -r "$(dirname "$CONFIG_FILE")/${REGISTRY_CONF}" ]]; then
    REGISTRY_CONF="$(dirname "$CONFIG_FILE")/${REGISTRY_CONF}"
  fi
  if [[ ! -r "$REGISTRY_CONF" ]]; then
    echo "Error: registry conf not readable: ${REGISTRY_CONF}" >&2
    exit 2
  fi
  # Parse (not source) so credentials with shell metacharacters are taken literally.
  REGISTRY_USERNAME="$(sed -n 's/^[[:space:]]*USERNAME[[:space:]]*=[[:space:]]*//p' "$REGISTRY_CONF" | tail -n 1)"
  REGISTRY_PASSWORD="$(sed -n 's/^[[:space:]]*PASSWORD[[:space:]]*=[[:space:]]*//p' "$REGISTRY_CONF" | tail -n 1)"
  for v in REGISTRY_USERNAME REGISTRY_PASSWORD; do
    val="${!v}"
    val="${val%\"}"; val="${val#\"}"; val="${val%\'}"; val="${val#\'}"
    printf -v "$v" '%s' "$val"
  done
  if [[ -z "$REGISTRY_USERNAME" || -z "$REGISTRY_PASSWORD" ]]; then
    echo "Error: ${REGISTRY_CONF} must define USERNAME= and PASSWORD=." >&2
    exit 2
  fi
  if [[ "$REGISTRY_PASSWORD" == *"'"* || "$REGISTRY_USERNAME" == *"'"* ]]; then
    echo "Error: registry credentials containing single quotes are not supported in the INI inventory." >&2
    exit 2
  fi
fi

SSH_KEY_DATA=""
if [[ -n "$SSH_KEY_FILE" ]]; then
  SSH_KEY_DATA="$(resolve_ssh_pubkey "$SSH_KEY_FILE")"
fi
if [[ -n "$VLAN_TAG" ]]; then
  if ! [[ "$VLAN_TAG" =~ ^[0-9]+$ ]] || (( VLAN_TAG < 1 || VLAN_TAG > 4094 )); then
    echo "Error: VLAN_TAG/--vlan must be an integer between 1 and 4094 (got '${VLAN_TAG}')." >&2
    exit 2
  fi
fi

# --- Validate AAP 2.7 topology constraints ---
if (( GW_COUNT < 1 )); then
  echo "Error: AAP 2.7 requires at least 1 automationgateway node." >&2
  exit 2
fi
if (( DB_COUNT > 1 )); then
  echo "Error: AAP 2.7 managed [database] supports at most 1 node (got DB_COUNT=${DB_COUNT})." >&2
  exit 2
fi
if (( HUB_COUNT > 1 )) && [[ -z "$HUB_SHARED_DATA_PATH" ]]; then
  echo "WARNING: HUB_COUNT=${HUB_COUNT} (>1) requires hub_shared_data_path (NFS) or S3/Azure in AAP preflight." >&2
fi

REDIS_NODE_COUNT=$(( GW_COUNT + HUB_COUNT + EDA_COUNT ))
if (( REDIS_NODE_COUNT >= 6 )); then
  REDIS_MODE="cluster"
else
  REDIS_MODE="standalone"
  echo "NOTE: GW+HUB+EDA = ${REDIS_NODE_COUNT} (< 6); configuring redis_mode=standalone (cluster requires >= 6 [redis] nodes)."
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

pool_exists() {
  local name="$1"
  command -v pvesh >/dev/null 2>&1 || return 1
  pvesh get "/pools/${name}" >/dev/null 2>&1
}

valid_pool_name() {
  [[ "$1" =~ ^[a-zA-Z0-9_.-]+$ ]]
}

if [[ -z "$POOL_NAME" ]]; then
  if [[ -t 0 ]]; then
    while true; do
      read -r -p "Enter a new Proxmox resource pool name for this AAP cluster: " POOL_NAME
      if [[ -z "$POOL_NAME" ]]; then
        echo "Pool name cannot be empty." >&2
        continue
      fi
      if ! valid_pool_name "$POOL_NAME"; then
        echo "Invalid pool name '${POOL_NAME}'. Use letters, digits, '.', '_', or '-'." >&2
        continue
      fi
      if pool_exists "$POOL_NAME"; then
        echo "Pool '${POOL_NAME}' already exists on Proxmox. Choose a new pool name." >&2
        continue
      fi
      break
    done
  else
    echo "Error: --pool NAME (or POOL_NAME in config) is required when running non-interactively." >&2
    exit 2
  fi
else
  if ! valid_pool_name "$POOL_NAME"; then
    echo "Error: invalid pool name '${POOL_NAME}'. Use letters, digits, '.', '_', or '-'." >&2
    exit 2
  fi
  if pool_exists "$POOL_NAME"; then
    echo "Error: Proxmox resource pool '${POOL_NAME}' already exists. Refusing to reuse an existing pool." >&2
    exit 1
  fi
fi

# Build a net0 string preserving clone-generated hwaddr, host-managed, type, and firewall flags.
build_net0() {
  local vmid="$1" ip_spec="$2" gw_spec="${3:-}"
  local cur="" parts=() out=("name=eth0" "bridge=${BRIDGE}")
  [[ -n "$VLAN_TAG" ]] && out+=("tag=${VLAN_TAG}")
  out+=("ip=${ip_spec}")
  [[ -n "$gw_spec" ]] && out+=("gw=${gw_spec}")

  if [[ $DRY_RUN -eq 0 ]] && command -v pct >/dev/null 2>&1; then
    cur="$(pct config "$vmid" 2>/dev/null | awk -F': ' '/^net0:/ {print $2; exit}')"
    if [[ -n "$cur" ]]; then
      IFS=',' read -r -a parts <<< "$cur"
      for kv in "${parts[@]}"; do
        case "$kv" in
          hwaddr=*|host-managed=*|type=*|firewall=*)
            out+=("$kv")
            ;;
        esac
      done
    fi
  fi
  local joined
  joined="$(IFS=','; echo "${out[*]}")"
  printf '%s\n' "$joined"
}

wait_for_dhcp_ipv4() {
  local vmid="$1"
  local line="" cidr="" gw="" dns=""
  for _ in $(seq 1 45); do
    line="$(pct exec "$vmid" -- ip -4 -o addr show dev eth0 scope global 2>/dev/null | head -n 1 || true)"
    if [[ -n "$line" ]]; then
      cidr="$(awk '{for(i=1;i<=NF;i++) if($i=="inet") {print $(i+1); exit}}' <<< "$line")"
      if [[ -n "$cidr" ]]; then
        gw="$(pct exec "$vmid" -- ip -4 route show default 2>/dev/null | awk '/^default/ {for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}' || true)"
        dns="$(pct exec "$vmid" -- sed -n 's/^nameserver[[:space:]]\+\([0-9.]\+\).*/\1/p' /etc/resolv.conf 2>/dev/null | paste -sd' ' - || true)"
        printf '%s|%s|%s\n' "$cidr" "$gw" "$dns"
        return 0
      fi
    fi
    sleep 2
  done
  return 1
}

# Build node plan: "group|hostname|mem|cores|extra_host_var"
NODES=()
add_tier() {
  local group="$1" prefix="$2" count="$3" mem="$4" cores="$5" extra="${6:-}"
  for ((n=1; n<=count; n++)); do
    NODES+=("${group}|${prefix}${n}|${mem}|${cores}|${extra}")
  done
}

add_tier "automationgateway"    "aap-gw"         "$GW_COUNT"         "$GW_MEM"         "$GW_CORES"
add_tier "automationcontroller" "aap-ctrl"       "$CONTROLLER_COUNT" "$CONTROLLER_MEM" "$CONTROLLER_CORES"
add_tier "automationhub"        "aap-hub"        "$HUB_COUNT"        "$HUB_MEM"        "$HUB_CORES"
add_tier "automationeda"        "aap-eda"        "$EDA_COUNT"        "$EDA_MEM"        "$EDA_CORES"
add_tier "automationmetrics"    "aap-metrics"    "$METRICS_COUNT"    "$METRICS_MEM"    "$METRICS_CORES"
add_tier "execution_nodes"      "aap-exec"       "$EXEC_COUNT"       "$EXEC_MEM"       "$EXEC_CORES"
add_tier "execution_nodes"      "aap-hop"        "$HOP_COUNT"        "$HOP_MEM"        "$HOP_CORES" "receptor_type='hop'"
add_tier "database"             "aap-db"         "$DB_COUNT"         "$DB_MEM"         "$DB_CORES"

echo "=== Planned AAP 2.7 LXC Topology (seed=${SEED_VMID}, pool=${POOL_NAME}, redis_mode=${REDIS_MODE}) ==="
run_cmd pvesh create /pools --poolid "$POOL_NAME" --comment "AAP 2.7 LXC cluster"
vmid="$VMID_START"
octet="$IP_START_OCTET"

INV_GW=()
INV_CTRL=()
INV_HUB=()
INV_EDA=()
INV_METRICS=()
INV_EXEC=()
INV_DB=()
INV_REDIS=()
DB_FQDN=""

for entry in "${NODES[@]}"; do
  IFS='|' read -r group host mem cores extra <<< "$entry"
  fqdn="${host}.${DOMAIN}"
  if [[ "$IP_MODE" == "static" ]]; then
    ip_addr="${SUBNET_PREFIX}.${octet}"
    init_ip_spec="${ip_addr}/${NETMASK}"
    init_gw="$GATEWAY"
    octet=$((octet + 1))
  else
    ip_addr="dhcp"
    init_ip_spec="dhcp"
    init_gw=""
  fi

  CLONE_ARGS=(pct clone "$SEED_VMID" "$vmid" --hostname "$host" --pool "$POOL_NAME" --full "$FULL_CLONE")
  [[ "$FULL_CLONE" == "1" && -n "$TARGET_STORAGE" ]] && CLONE_ARGS+=(--storage "$TARGET_STORAGE")

  run_cmd "${CLONE_ARGS[@]}"
  net0="$(build_net0 "$vmid" "$init_ip_spec" "$init_gw")"

  SET_ARGS=(pct set "$vmid" --memory "$mem" --cores "$cores" --net0 "$net0")
  [[ -n "$NAMESERVER" ]] && SET_ARGS+=(--nameserver "$NAMESERVER")
  [[ -n "$DOMAIN" ]] && SET_ARGS+=(--searchdomain "$DOMAIN")
  run_cmd "${SET_ARGS[@]}"

  if [[ $NO_START -eq 0 ]]; then
    run_cmd pct start "$vmid"
    if [[ $DRY_RUN -eq 0 ]]; then
      for _ in $(seq 1 20); do
        if pct exec "$vmid" -- test -d /run/systemd/system 2>/dev/null; then
          break
        fi
        sleep 1
      done
      # Persist a unique machine-id: the installer derives controller/EDA node UUIDs from it
      # (product_uuid is unreadable in unprivileged CTs), so it must not change across reboots.
      pct exec "$vmid" -- systemd-machine-id-setup >/dev/null
      pct exec "$vmid" -- systemd-machine-id-setup --commit >/dev/null 2>&1 || true
      if [[ -n "$SSH_KEY_DATA" ]]; then
        pct exec "$vmid" -- bash -c "
          mkdir -p /home/${AAP_USER}/.ssh
          chmod 0700 /home/${AAP_USER}/.ssh
          cat >> /home/${AAP_USER}/.ssh/authorized_keys
          sort -u -o /home/${AAP_USER}/.ssh/authorized_keys /home/${AAP_USER}/.ssh/authorized_keys
          chmod 0600 /home/${AAP_USER}/.ssh/authorized_keys
          chown -R ${AAP_USER}:${AAP_USER} /home/${AAP_USER}/.ssh
        " <<< "$SSH_KEY_DATA"
      fi
      if [[ -n "$RHSM_ACTIVATION_KEY" && -n "$RHSM_ORG" ]]; then
        pct exec "$vmid" -- subscription-manager register --activationkey="$RHSM_ACTIVATION_KEY" --org="$RHSM_ORG"
      fi
    else
      echo "DRY-RUN: pct exec ${vmid} -- systemd-machine-id-setup && systemd-machine-id-setup --commit"
    fi
  fi

  if [[ "$IP_MODE" == "dhcp-to-static" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      ip_addr="<dhcp-pinned-ip>"
      echo "DRY-RUN: wait for DHCP lease inside CT ${vmid}, pin net0 to static ip=<cidr>,gw=<gw>, pct reboot ${vmid}"
    else
      echo "    Waiting for DHCP lease on CT ${vmid} (${fqdn})..."
      lease="$(wait_for_dhcp_ipv4 "$vmid")" || {
        echo "Error: CT ${vmid} (${fqdn}) did not receive an IPv4 DHCP lease within 90s." >&2
        exit 1
      }
      IFS='|' read -r leased_cidr leased_gw leased_dns <<< "$lease"
      pin_gw="${GATEWAY:-$leased_gw}"
      pin_dns="${NAMESERVER:-$leased_dns}"
      ip_addr="${leased_cidr%%/*}"
      static_net0="$(build_net0 "$vmid" "$leased_cidr" "$pin_gw")"
      PIN_ARGS=(pct set "$vmid" --net0 "$static_net0")
      [[ -n "$pin_dns" ]] && PIN_ARGS+=(--nameserver "$pin_dns")
      echo "    Pinning CT ${vmid} (${fqdn}) from DHCP -> static ${leased_cidr} (gw=${pin_gw:-none})"
      "${PIN_ARGS[@]}"
      pct reboot "$vmid"
    fi
  fi

  if [[ "$ip_addr" == "dhcp" ]]; then
    host_entry="${fqdn}"
  else
    host_entry="${fqdn} ansible_host=${ip_addr}"
  fi
  [[ -n "$extra" ]] && host_entry="${host_entry} ${extra}"

  printf '  VMID %-4s %-22s %-18s %5sMB  %2sc  (%s)\n' "$vmid" "$fqdn" "$ip_addr" "$mem" "$cores" "$group"

  case "$group" in
    automationgateway)    INV_GW+=("$host_entry"); INV_REDIS+=("$fqdn") ;;
    automationcontroller) INV_CTRL+=("$host_entry") ;;
    automationhub)        INV_HUB+=("$host_entry"); INV_REDIS+=("$fqdn") ;;
    automationeda)        INV_EDA+=("$host_entry"); INV_REDIS+=("$fqdn") ;;
    automationmetrics)    INV_METRICS+=("$host_entry") ;;
    execution_nodes)      INV_EXEC+=("$host_entry") ;;
    database)             INV_DB+=("$host_entry"); DB_FQDN="$fqdn" ;;
  esac

  vmid=$((vmid + 1))
done

if [[ -z "$OUT_INVENTORY" ]]; then
  OUT_INVENTORY="./inventory.generated"
fi

generate_inventory() {
  cat <<EOF
# Generated by aap-proxmox-lxc/proxmox/provision-cluster.sh
# Run with: ansible-playbook -i ${OUT_INVENTORY} -e @vars/lxc-overrides.yml playbooks/install-lxc.yml

[automationgateway]
$(printf '%s\n' "${INV_GW[@]}")

EOF
  if (( ${#INV_CTRL[@]} > 0 )); then
    printf '[automationcontroller]\n'
    printf '%s\n' "${INV_CTRL[@]}"
    printf '\n'
  fi
  if (( ${#INV_HUB[@]} > 0 )); then
    printf '[automationhub]\n'
    printf '%s\n' "${INV_HUB[@]}"
    printf '\n'
  fi
  if (( ${#INV_EDA[@]} > 0 )); then
    printf '[automationeda]\n'
    printf '%s\n' "${INV_EDA[@]}"
    printf '\n'
  fi
  if (( ${#INV_METRICS[@]} > 0 )); then
    printf '[automationmetrics]\n'
    printf '%s\n' "${INV_METRICS[@]}"
    printf '\n'
  fi
  if (( ${#INV_EXEC[@]} > 0 )); then
    printf '[execution_nodes]\n'
    printf '%s\n' "${INV_EXEC[@]}"
    printf '\n'
  fi
  if (( ${#INV_DB[@]} > 0 )); then
    printf '[database]\n'
    printf '%s\n' "${INV_DB[@]}"
    printf '\n'
  fi
  if [[ "$REDIS_MODE" == "cluster" ]]; then
    printf '[redis]\n'
    printf '%s\n' "${INV_REDIS[@]}"
    printf '\n'
  fi

  local pg_host="${DB_FQDN:-<external-db.example.org>}"
  cat <<EOF
[all:vars]
ansible_user=${AAP_USER}
ansible_connection=ssh

# Required for LXC
tune_host_limits=false

# Common AAP variables
postgresql_admin_username=postgres
postgresql_admin_password=<set your own>
registry_username='${REGISTRY_USERNAME}'
registry_password='${REGISTRY_PASSWORD}'
redis_mode=${REDIS_MODE}

# AAP Gateway
gateway_admin_password=<set your own>
gateway_pg_host=${pg_host}
gateway_pg_password=<set your own>

# AAP Controller
controller_admin_password=<set your own>
controller_pg_host=${pg_host}
controller_pg_password=<set your own>
controller_percent_memory_capacity=0.5

# AAP Automation Hub
hub_admin_password=<set your own>
hub_pg_host=${pg_host}
hub_pg_password=<set your own>
hub_seed_collections=false
EOF
  if [[ -n "$HUB_SHARED_DATA_PATH" ]]; then
    printf 'hub_shared_data_path=%s\n' "$HUB_SHARED_DATA_PATH"
  elif (( HUB_COUNT > 1 )); then
    printf '# hub_shared_data_path=<nfs-server:/exports/hub>  # REQUIRED when HUB_COUNT > 1\n'
  fi
  cat <<EOF

# AAP EDA Controller
eda_admin_password=<set your own>
eda_pg_host=${pg_host}
eda_pg_password=<set your own>

# AAP Automation Metrics Service
EOF
  if (( ${#INV_METRICS[@]} > 0 )); then
    cat <<EOF
automationmetrics_pg_host=${pg_host}
automationmetrics_pg_password=<set your own>
automationmetrics_controller_read_pg_host=${pg_host}
automationmetrics_controller_read_pg_password=<set your own>
EOF
  else
    # Preflight requires an [automationmetrics] host whenever [automationcontroller] exists, unless skipped.
    printf 'automationmetrics_skip_install=true\n'
  fi
}

echo
if [[ $DRY_RUN -eq 1 ]]; then
  echo "=== DRY-RUN: Inventory Preview (${OUT_INVENTORY}) ==="
  generate_inventory | sed "s/^registry_password=.*/registry_password=<redacted>/"
else
  generate_inventory > "$OUT_INVENTORY"
  echo "==> Wrote inventory to ${OUT_INVENTORY}"
fi
