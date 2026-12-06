# aap-proxmox-lxc

Proxmox VE provisioning scripts and an Ansible wrapper playbook to deploy **Red Hat Ansible Automation Platform (AAP) 2.7** with the containerized installer (`ansible.containerized_installer`) onto **Proxmox LXC containers** instead of KVM VMs. Each CT is a RHEL 9 host running AAP's services as rootless Podman containers.

> **Disclaimer / Supportability:** Red Hat does not support running AAP inside LXC containers. This repository is strictly for homelab exploration, density experiments, and Proxmox LXC testing.

## How It Works

The AAP 2.7 containerized installer (`ansible.containerized_installer.install`) manages ~15+ interdependent services (`automationgateway`, `automationcontroller`, `automationhub`, `automationeda`, `postgresql`, `redis`, `receptor`, etc.) connected over `network: host`, `127.0.0.1`, shared Unix sockets, Podman secrets, and `systemd --user` units.

Targeting RHEL 9 LXC hosts keeps the stock installer lifecycle intact. All Proxmox/LXC workarounds live in:
1. Proxmox host & CT preparation ([`proxmox/`](./proxmox/)).
2. A pre-install wrapper playbook ([`ansible/playbooks/install-lxc.yml`](./ansible/playbooks/install-lxc.yml)) and variable overrides ([`ansible/vars/lxc-overrides.yml`](./ansible/vars/lxc-overrides.yml)) that run *before* `import_playbook: ansible.containerized_installer.install` without modifying upstream installer code.

See [`DESIGN.md`](./DESIGN.md) for each installer constraint, where it is enforced, and how it is handled in LXC.

## Repository Layout

```text
.
├── README.md
├── DESIGN.md
├── proxmox/
│   ├── pve-host-prep.sh        # Proxmox host sysctls + /etc/subuid & /etc/subgid setup
│   ├── create-aap-lxc.sh       # Provision a single RHEL 9.x LXC CT (ubi9/ubi-init or vztmpl)
│   ├── build-seed-ct.sh        # Build reusable golden RHEL 9.x Proxmox LXC template (e.g. VMID 399)
│   ├── cluster.example.conf    # Declarative multi-node AAP topology (2x GW, 2x Ctrl, Hub, EDA, DB)
│   ├── registry.example.conf   # registry.redhat.io credentials template (copy to registry.conf, gitignored)
│   ├── provision-cluster.sh    # Clone seed into new PVE pool + generate Ansible inventory
│   └── check-lxc-readiness.sh  # Validate LXC guest prerequisites before running AAP installer
└── ansible/
    ├── ansible.cfg
    ├── inventory.example       # Sample AAP 2.7 growth inventory with LXC overrides
    ├── vars/
    │   └── lxc-overrides.yml   # LXC-specific variable overrides (-e @vars/lxc-overrides.yml)
    └── playbooks/
        └── install-lxc.yml     # LXC preflight/prep play + import_playbook containerized installer
```

## Tested With

- Proxmox VE 9.3.1 (kernel 7.0.14-30-pve, cgroup v2, ZFS rootfs), unprivileged CTs from `ubi9/ubi-init` (RHEL 9.9)
- AAP 2.7 containerized setup `2.7-12` (online), ansible-core 2.14 on the control node
- Topology: 1 gateway + 1 controller (hybrid) + 1 managed database, `redis_mode=standalone`, `automationmetrics_skip_install=true`
- Result: installer `failed=0` on all nodes, gateway UI/API up, Demo Job Template ran successfully in the default EE

Hub, EDA, Redis cluster mode, and separate execution/hop nodes are supported by the scripts but not yet validated.

## Quick Start

### 1. Prepare the Proxmox VE Host (as `root` on PVE)

```bash
# Preview changes first
./proxmox/pve-host-prep.sh --dry-run

# Apply /etc/sysctl.d/99-aap-lxc.conf and extended subuid/subgid mappings
./proxmox/pve-host-prep.sh
```

### 2. Provision LXC Host(s): Multi-Node Cluster or Single CT

#### Multi-Node AAP Cluster (Seed Template + Clone + Pool)

1. Build a reusable RHEL 9.x seed template once (installs `sudo`, `openssh-server`, `ansible-core`, `podman`, `crun`, `slirp4netns`, `fuse-overlayfs`, `polkit`, `python3-cryptography`, `python3-psycopg2`, creates the `aap` user, scrubs `machine-id` / RHSM, and converts to a Proxmox template):

```bash
./proxmox/build-seed-ct.sh --vmid 399 --rootfs Storage:30 --ssh-key ~/.ssh/id_ed25519.pub \
  --nameserver <dns-ip> --activation-key <key> --org <org-id>   # add --vlan <tag> if needed
```

2. Copy [`proxmox/cluster.example.conf`](./proxmox/cluster.example.conf) to `proxmox/cluster.conf`, adjust node counts (`GW_COUNT=2`, `CONTROLLER_COUNT=2`, `HUB_COUNT=1`, `EDA_COUNT=2`, `DB_COUNT=1`, etc.), `VLAN_TAG`, and `IP_MODE` (`static`, `dhcp`, or `dhcp-to-static` to boot via DHCP and pin each leased IP as static), optionally point `REGISTRY_CONF` at a `registry.conf` (see [`registry.example.conf`](./proxmox/registry.example.conf)) so registry credentials land in the inventory, then provision the fleet and generate `ansible/inventory`:

```bash
# Prompts for a new Proxmox resource pool name (verifies it doesn't already exist),
# clones all nodes into that pool, and generates ansible/inventory
./proxmox/provision-cluster.sh --config proxmox/cluster.conf --out-inventory ansible/inventory
```

#### Single-Node All-in-One CT

On Proxmox VE 9.1+ (with `skopeo` installed), [`create-aap-lxc.sh`](./proxmox/create-aap-lxc.sh) defaults to pulling `registry.access.redhat.com/ubi9/ubi-init:latest` directly into `vztmpl` storage and sets `--cmode tty --console 1 --tty 2` so the Web UI Console provides a normal `login:` prompt:

```bash
# Dry-run using ubi9/ubi-init + unprivileged lxc.idmap (recommended)
./proxmox/create-aap-lxc.sh --dry-run \
  --vmid 300 \
  --hostname aap-lxc-01 \
  --rootfs Storage:60 \
  --ip 192.168.1.50/24 \
  --gw 192.168.1.1

# Or use a prebuilt RHEL 9.6+ vztmpl tarball (required on PVE 8.x)
./proxmox/create-aap-lxc.sh --vmid 300 --template local:vztmpl/rhel-9.6-rootfs.tar.zst --rootfs local-zfs:60
```

### 3. Bootstrap and Verify Inside the LXC Guest

Seeds built with `build-seed-ct.sh` already include everything below. For a hand-built single CT (`pct enter <vmid>` as `root`):
- `systemctl unmask --now systemd-logind` (ubi-init masks it; the installer needs `loginctl enable-linger` and `systemctl --user`).
- Register/enable RHEL repos (`subscription-manager register`), disable `/etc/yum.repos.d/ubi.repo`, install `sudo`, `openssh-server`, and `ansible-core` (`2.14` on RHEL 9 / `2.16` on RHEL 10, as required by the AAP 2.7 installer), enable `sshd`, and create a non-root sudo user (e.g. `aap`).
- Run the readiness probe as the `aap` user (seeds install it as `/usr/local/bin/check-lxc-readiness`; otherwise `pct push` [`check-lxc-readiness.sh`](./proxmox/check-lxc-readiness.sh) into the CT):

```bash
check-lxc-readiness
```

#### What the provisioning scripts configure on each CT (and why)

| Setting | Why |
|---|---|
| `net0: ...,host-managed=1` (OCI images, PVE 9.1+) | `ubi9/ubi-init` has no NetworkManager/dhclient and PVE only auto-enables host-managed networking for non-`/sbin/init` images, so without it the CT never gets an IP. |
| `features: nesting=1,fuse=1,keyctl=1` | Nested rootless Podman, `fuse-overlayfs` fallback, and `crun` session keyrings (`keyctl` is unprivileged-only). |
| `lxc.idmap` CT `100000..165535` → host `200000..265535` | Rootless Podman sub-UIDs for the `aap` user. |
| `dev0: path=/dev/net/tun,mode=0666` | Controller EE jobs run with `--network slirp4netns` (and EDA DEs use rootless networking), which needs `/dev/net/tun`. |
| `systemd-firstboot` masked, `systemd-logind` unmasked (edited in the rootfs before first boot) | ubi-init ships an empty `machine-id`, so first boot otherwise blocks forever on the interactive firstboot wizard; logind is needed for lingering / `systemctl --user`. |
| Persisted unique `/etc/machine-id` per clone (`systemd-machine-id-setup --commit`) | The installer derives each controller/EDA node UUID from `machine-id` when DMI `product_uuid` is unreadable (unprivileged CTs). |

**Access:** `root` and `aap` have no passwords (locked). Use `pct enter <vmid>` from the PVE host, or SSH with the key passed via `--ssh-key` / `SSH_KEY_FILE` (as `aap`, then passwordless `sudo`). To use the Proxmox web console login, set one with `pct exec <vmid> -- passwd root` (do it on the seed before `pct template` to inherit it in clones).

Network-namespace sysctls (`somaxconn`, `tcp_max_syn_backlog`, `ip_unprivileged_port_start`) are **not** pre-set: Proxmox rejects `lxc.sysctl.*` keys in CT configs. The installer sets them itself inside the CT's netns, which works in unprivileged CTs.

### 4. Run the Wrapper Playbook

**Control node:** the installer's first play asserts `ansible-core` **2.14 or 2.16 on the machine running `ansible-playbook`** (`roles/preflight/tasks/core.yml`), so a Fedora workstation with a newer `ansible-core` will fail. Run from a RHEL 9 host — the simplest option is the first gateway CT (`ssh aap@aap-gw1`), which already has `ansible-core` 2.14 from the seed. That node needs an SSH private key whose public half is in `SSH_KEY_FILE`, so it can reach every CT as `aap`.

**Collections:** extract the AAP 2.7 containerized setup tarball and copy its `collections/` directory to `ansible/collections/` (it bundles `ansible.containerized_installer` plus pinned dependencies such as `ansible.posix`, `containers.podman`, `community.crypto`, `community.postgresql`, `ansible.controller`, `ansible.platform`, `ansible.hub`). For a bundle (offline) install, also set `bundle_install=true` and `bundle_dir=<extracted-bundle>/bundle` in the inventory.

Copy [`ansible/inventory.example`](./ansible/inventory.example) (or the inventory generated by `provision-cluster.sh`) to `ansible/inventory`, fill in passwords and RHN registry credentials, and run:

```bash
cd ansible
ansible-playbook -i inventory -e @vars/lxc-overrides.yml playbooks/install-lxc.yml
```
