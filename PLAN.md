# Option A Plan: AAP 2.7 Containerized Installer Inside Proxmox LXC

This document captures the technical findings from analyzing AAP 2.7's `aap-containerized-installer` and maps out the exact phases, overrides, and validation gates required to run AAP inside Proxmox LXC containers.

---

## Key Installer Constraints Mapped to Proxmox LXC

| Installer Requirement | Where Enforced (AAP 2.7) | Impact in Proxmox LXC | Option A Mitigation |
|---|---|---|---|
| **RHEL 9.6+ OS** | `roles/preflight/tasks/nodes.yml` (`ansible_distribution == 'RedHat'`, `>= 9.6`) | No stock Proxmox RHEL LXC template; clones (Alma/Rocky) fail the assert | Build/import a real RHEL 9.6+ rootfs tarball (`dnf --installroot` or RHEL UBI/container/qcow2 export) |
| **`ansible-core` 2.14 or 2.16** | `roles/preflight/tasks/core.yml` | Installing newer `ansible-core` (e.g. 2.17/2.18) aborts preflight | Install RHEL 9 AppStream `ansible-core` (2.14/2.16) or AAP RPM `ansible-core` |
| **>= 16 GB RAM** | `roles/preflight/tasks/nodes.yml` (`ansible_memtotal_mb >= 15000`) | LXC `lxcfs` reports CT `memory:` as `MemTotal` | Provision CT with `--memory 16384` (or `20480`+ for growth topology) |
| **Non-root SSH/local user** | `roles/preflight/tasks/nodes.yml` (`ansible_user_uid != 0`) | Default Proxmox LXC only has `root` | Create `aap` user with wheel/sudo inside the CT |
| **Host `kernel.*` / `fs.*` sysctls** | `roles/host_tuning/tasks/sysctl.yml` (`kernel.keys.maxkeys`, `kernel.keys.maxbytes`, `fs.inotify.*`) | `/proc/sys/kernel/*` and `fs.inotify.*` are host-global & read-only inside LXC | Set `tune_host_limits: false`; apply sysctls on the **Proxmox host** via [`pve-host-prep.sh`](./proxmox/pve-host-prep.sh); manage `nofile` ulimits + `podman` `pids_limit` in wrapper pre-play |
| **Network-namespace `sysctl`s** | `roles/automationgateway/tasks/config.yml`, `roles/automationcontroller/tasks/main.yml` (`somaxconn`, `tcp_max_syn_backlog`), `roles/*/tasks/nginx.yml` (`ip_unprivileged_port_start`) | `somaxconn`/`tcp_max_syn_backlog` run only if current `< 4096`/`2048`; `automationgateway/tasks/nginx.yml` **always** runs `sysctl` when `envoy_http_port` (80) or `envoy_https_port` (443) `< 1024` | Verified: the CT's own netns lets the installer write these (`nesting=1`). Proxmox rejects `lxc.sysctl.*` keys, so they are not pre-set. Fallback if CT netns blocks `sysctl`: set `envoy_http_port: 8080` / `envoy_https_port: 8443` or lower uWSGI queue sizes |
| **Rootless Podman `subuid`/`subgid`** | `roles/common/tasks/subids.yml` (`100000:65536`), `postgresql` & `redis` `uidmap`/`gidmap`, `userns: keep-id` | Standard unprivileged Proxmox LXC only maps CT `0..65535`, so CT `100000..165535` fails `newuidmap` | Either **unprivileged + extended `lxc.idmap`** (maps CT `0..65535` and `100000..165535` to distinct host ranges) or **privileged LXC** (`unprivileged: 0`, `nesting=1`) |
| **Podman overlay storage + `systemd --user`** | `roles/common/tasks/main.yml` (`loginctl enable-linger`, `polkit`), `roles/common/templates/storage.conf.j2` (`overlay`), `roles/common/tasks/executionplane.yml` (`podman.socket`) | ZFS-backed LXC rootfs often blocks kernel `overlay` inside userns; `systemd --user` requires cgroup v2 delegation | Enable `features: nesting=1,fuse=1`; probe `podman run` and configure `fuse-overlayfs` in `storage.conf` if kernel `overlay` fails |
| **`loginctl enable-linger` + `systemctl --user`** | `roles/common/tasks/main.yml`, `roles/common/tasks/executionplane.yml` (`podman.socket`, `scope: user`) | `ubi9/ubi-init` ships `systemd-logind.service` masked → `Could not enable linger` | Seed runs `systemctl unmask --now systemd-logind`; wrapper + readiness script assert it is active |
| **Container networking for EEs/DEs** | `roles/automationcontroller/templates/settings.py.j2` (`DEFAULT_CONTAINER_RUN_OPTIONS = ["--network", "slirp4netns:..."]`) | LXC CTs have no `/dev/net/tun` by default → job launches fail | `dev0: path=/dev/net/tun,mode=0666` |
| **Unique node UUID** | `roles/common/tasks/facts.yml` (`_system_uuid` = DMI `product_uuid`, else `machine-id`), used by `awx-manage provision_instance --uuid` and EDA queue names | Privileged CTs read the PVE host's `product_uuid` (same on every CT); unprivileged CTs fall back to `machine-id`, which must be unique and persistent | Prefer unprivileged CTs; seed truncates `machine-id`, clones run `systemd-machine-id-setup --commit`; wrapper asserts uniqueness |
| **First boot hangs** | n/a (systemd) | ubi-init has an empty `/etc/machine-id` → `ConditionFirstBoot` → interactive `systemd-firstboot` blocks boot on the console forever | `create-aap-lxc.sh` masks `systemd-firstboot.service` in the rootfs (`pct mount`) before first start |
| **CT networking from OCI image** | n/a (Proxmox) | `ubi-init` has no NetworkManager/dhclient; PVE only auto-enables `host-managed` for non-`/sbin/init` entrypoints, so the CT gets no IP | `create-aap-lxc.sh` sets `net0: ...,host-managed=1` for OCI images (PVE 9.1+) |
| **`[automationmetrics]` required with controller** | `roles/preflight/tasks/automationmetrics.yml` | Topologies with `METRICS_COUNT=0` fail preflight | `provision-cluster.sh` emits `automationmetrics_skip_install=true` when no metrics node is planned |
| **Control node `ansible-core` 2.14/2.16** | `roles/preflight/tasks/core.yml` (runs on `localhost`) | Running from a Fedora/newer-Ansible workstation aborts preflight | Run the wrapper from a RHEL 9 CT (e.g. first gateway) |

---

## Phased Execution Plan

### Phase 1: Proxmox Host Preparation
- [ ] Review and run [`proxmox/pve-host-prep.sh`](./proxmox/pve-host-prep.sh) on the target Proxmox node:
  - Writes `/etc/sysctl.d/99-aap-lxc.conf` (`kernel.keys.maxkeys`, `kernel.keys.maxbytes`, `fs.inotify.max_user_instances`, `fs.inotify.max_user_watches`, `net.core.somaxconn`, `net.ipv4.tcp_max_syn_backlog`).
  - Ensures `/etc/subuid` and `/etc/subgid` on PVE include both the standard CT range (`100000:65536`) and the nested-Podman range (`200000:65536`+) for `root`.
- [ ] Verify Proxmox host kernel >= 6.x (`uname -r`) and cgroup v2 unified hierarchy (`stat -fc %T /sys/fs/cgroup` = `cgroup2fs`).

### Phase 2: Seed a RHEL 9.6+ LXC Template (PVE 9.1+ OCI or `vztmpl` Tarball)
Because Proxmox only ships Alma/Rocky/CentOS templates and AAP 2.7 preflight enforces `ansible_distribution == 'RedHat'` >= `9.6`:
- [ ] **On Proxmox 9.1+ (easiest):** Let [`proxmox/create-aap-lxc.sh`](./proxmox/create-aap-lxc.sh) pull `registry.access.redhat.com/ubi9/ubi-init:latest` via `skopeo` (`ID="rhel"`, `VERSION_ID="9.9"`, includes `systemd`, `dnf`, `subscription-manager`, `python3`, `iproute`).
- [ ] **On Proxmox 8.x (or offline):** Build a minimal RHEL 9.6+ rootfs tarball on an existing subscribed RHEL 9 host (e.g., via `dnf --installroot`), copy to `vztmpl` storage, and pass `--template <store>:vztmpl/<file>.tar.zst`.

### Phase 3: Provision & Validate the LXC Container
- [ ] Create the CT with [`proxmox/create-aap-lxc.sh`](./proxmox/create-aap-lxc.sh):
  - Uses `--mode unprivileged-idmap` by default (better host isolation) and `--cmode tty --console 1 --tty 2` so the Proxmox Web UI Console shows a normal `login:` prompt.
  - Ensure `--memory 16384` (or `24576`+ for all-in-one growth + EEs), `--cores 4+`, `--rootfs <storage>:60+`.
  - Features enabled: `nesting=1,fuse=1` (+ `keyctl=1` when unprivileged), `/dev/net/tun` passthrough, `host-managed=1` networking for OCI images.
- [ ] Inside the CT (`pct enter <vmid>` as `root`):
  - Subscribe (`subscription-manager register`), enable `rhel-9-for-x86_64-baseos-rpms` and `rhel-9-for-x86_64-appstream-rpms` (and AAP 2.7 repo if pulling installer RPM/collection).
  - Unmask `systemd-logind` (`systemctl unmask --now systemd-logind`).
  - Install missing base packages (`sudo`, `openssh-server`, `ansible-core` `2.14`, `git`, `podman`, `crun`, `slirp4netns`, `fuse-overlayfs`) and enable `sshd`.
  - Create non-root `aap` user with passwordless or prompted `sudo`.
- [ ] Inside the CT (as `aap` user), run [`proxmox/check-lxc-readiness.sh`](./proxmox/check-lxc-readiness.sh):
  - Confirm `loginctl enable-linger aap` and `systemctl --user status` succeed.
  - Confirm `podman unshare id` and `podman run --rm registry.access.redhat.com/ubi9/ubi-minimal true` succeed (switching to `fuse-overlayfs` if `overlay` fails on ZFS).
  - Confirm `sudo sysctl -n net.ipv4.ip_unprivileged_port_start` and writing `80` inside the CT netns works (or note if high ports are required).

### Phase 4: Wrapper Playbook & AAP 2.7 Installation
- [ ] Stage the `ansible.containerized_installer` collection under [`ansible/collections`](./ansible/) (from the AAP 2.7 containerized setup bundle or `ansible-galaxy collection install`).
- [ ] Copy [`ansible/inventory.example`](./ansible/inventory.example) to `ansible/inventory` and populate credentials.
- [ ] Run:
  ```bash
  cd ansible
  ansible-playbook -i inventory -e @vars/lxc-overrides.yml playbooks/install-lxc.yml
  ```
- [ ] Note on Ansible variable scoping: `import_playbook` does **not** inherit play-level `vars:` from an earlier play in the same wrapper playbook. Put LXC overrides in `-e @vars/lxc-overrides.yml` and/or `[all:vars]` in the inventory so they apply to all plays inside `ansible.containerized_installer.install`.

### Phase 5: Post-Install & Execution Environment (EE) Verification
- [ ] Verify all user systemd services (`systemctl --user list-units 'automation-*' 'postgresql*' 'redis*' 'receptor*'`).
- [ ] Verify `podman.socket` for `aap` (`systemctl --user status podman.socket`) and verify `receptor` + `automation-controller-task` can spawn an EE job via `podman-remote`.
- [ ] Access Automation Gateway UI/API (`https://<ct-ip>:443`, or `:8443` if unprivileged ports were overridden) and run a test job template against localhost/target.

---

## Future Expansion (Multi-CT Topology)
Once a single-node all-in-one LXC install succeeds:
- Split `database` + `redis` into one LXC CT (or use `pve-oci-compose` for external PostgreSQL/Redis CTs), `automationgateway` into another, `automationcontroller` + `execution_nodes` into others.
- Remember that if multiple unprivileged-idmap LXC CTs run on the same Proxmox host, assign **non-overlapping** `lxc.idmap` host ranges per CT (or intentionally share only if you accept cross-CT UID overlap).
