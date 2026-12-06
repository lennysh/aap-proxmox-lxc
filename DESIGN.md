# Design Notes: AAP 2.7 Containerized Installer Inside Proxmox LXC

Where the AAP 2.7 containerized installer collides with Proxmox LXC, and how this repo works around each issue without modifying the installer. File references in the second column are relative to the `ansible.containerized_installer` collection.

---

## Installer Constraints vs. Proxmox LXC

| Installer Requirement | Where Enforced (AAP 2.7) | Impact in Proxmox LXC | Mitigation |
|---|---|---|---|
| **RHEL 9.6+ OS** | `roles/preflight/tasks/nodes.yml` (`ansible_distribution == 'RedHat'`, `>= 9.6`) | No stock Proxmox RHEL LXC template; clones (Alma/Rocky) fail the assert | PVE 9.1+ OCI support: pull `registry.access.redhat.com/ubi9/ubi-init` (`ID=rhel`, 9.9) as the CT template (default); or pass a RHEL 9.6+ rootfs tarball via `--template` |
| **`ansible-core` 2.14 or 2.16** | `roles/preflight/tasks/core.yml` | Installing newer `ansible-core` (e.g. 2.17/2.18) aborts preflight | Install RHEL 9 AppStream `ansible-core` (2.14/2.16) or AAP RPM `ansible-core` |
| **>= 16 GB RAM** | `roles/preflight/tasks/nodes.yml` (`ansible_memtotal_mb >= 15000`) | LXC `lxcfs` reports CT `memory:` as `MemTotal` | Provision CT with `--memory 16384` (or `20480`+ for growth topology) |
| **Non-root SSH/local user** | `roles/preflight/tasks/nodes.yml` (`ansible_user_uid != 0`) | Default Proxmox LXC only has `root` | Create `aap` user with wheel/sudo inside the CT |
| **Host `kernel.*` / `fs.*` sysctls** | `roles/host_tuning/tasks/sysctl.yml` (`kernel.keys.maxkeys`, `kernel.keys.maxbytes`, `fs.inotify.*`) | `/proc/sys/kernel/*` and `fs.inotify.*` are host-global & read-only inside LXC | Set `tune_host_limits: false`; apply sysctls on the **Proxmox host** via [`pve-host-prep.sh`](./proxmox/pve-host-prep.sh); manage `nofile` ulimits + `podman` `pids_limit` in wrapper pre-play |
| **Network-namespace `sysctl`s** | `roles/automationgateway/tasks/config.yml`, `roles/automationcontroller/tasks/main.yml` (`somaxconn`, `tcp_max_syn_backlog`), `roles/*/tasks/nginx.yml` (`ip_unprivileged_port_start`) | `somaxconn`/`tcp_max_syn_backlog` run only if current `< 4096`/`2048`; `automationgateway/tasks/nginx.yml` **always** runs `sysctl` when `envoy_http_port` (80) or `envoy_https_port` (443) `< 1024` | Verified: the CT's own netns lets the installer write these (`nesting=1`). Proxmox rejects `lxc.sysctl.*` keys, so they are not pre-set. Fallback if CT netns blocks `sysctl`: set `envoy_http_port: 8080` / `envoy_https_port: 8443` or lower uWSGI queue sizes |
| **Rootless Podman `subuid`/`subgid`** | `roles/common/tasks/subids.yml` (`100000:65536`), `postgresql` & `redis` `uidmap`/`gidmap`, `userns: keep-id` | Standard unprivileged Proxmox LXC only maps CT `0..65535`, so CT `100000..165535` fails `newuidmap` | Unprivileged CT with an extended `lxc.idmap` mapping CT `100000..165535` to host `200000..265535` (default), or `--mode privileged` |
| **Podman overlay storage + `systemd --user`** | `roles/common/tasks/main.yml` (`loginctl enable-linger`, `polkit`), `roles/common/templates/storage.conf.j2` (`overlay`), `roles/common/tasks/executionplane.yml` (`podman.socket`) | ZFS-backed LXC rootfs often blocks kernel `overlay` inside userns; `systemd --user` requires cgroup v2 delegation | `features: nesting=1,fuse=1,keyctl=1`. Native `overlay` was verified working on a ZFS rootfs (PVE 9.3); `fuse=1` keeps `fuse-overlayfs` available as a fallback |
| **`loginctl enable-linger` + `systemctl --user`** | `roles/common/tasks/main.yml`, `roles/common/tasks/executionplane.yml` (`podman.socket`, `scope: user`) | `ubi9/ubi-init` ships `systemd-logind.service` masked → `Could not enable linger` | `create-aap-lxc.sh` unmasks it in the rootfs before first boot; wrapper + readiness script assert it is active |
| **Container networking for EEs/DEs** | `roles/automationcontroller/templates/settings.py.j2` (`DEFAULT_CONTAINER_RUN_OPTIONS = ["--network", "slirp4netns:..."]`) | LXC CTs have no `/dev/net/tun` by default → job launches fail | `dev0: path=/dev/net/tun,mode=0666` |
| **Unique node UUID** | `roles/common/tasks/facts.yml` (`_system_uuid` = DMI `product_uuid`, else `machine-id`), used by `awx-manage provision_instance --uuid` and EDA queue names | Privileged CTs read the PVE host's `product_uuid` (same on every CT); unprivileged CTs fall back to `machine-id`, which must be unique and persistent | Prefer unprivileged CTs; seed truncates `machine-id`, clones run `systemd-machine-id-setup --commit`; wrapper asserts uniqueness |
| **First boot hangs** | n/a (systemd) | ubi-init has an empty `/etc/machine-id` → `ConditionFirstBoot` → interactive `systemd-firstboot` blocks boot on the console forever | `create-aap-lxc.sh` masks `systemd-firstboot.service` in the rootfs (`pct mount`) before first start |
| **CT networking from OCI image** | n/a (Proxmox) | `ubi-init` has no NetworkManager/dhclient; PVE only auto-enables `host-managed` for non-`/sbin/init` entrypoints, so the CT gets no IP | `create-aap-lxc.sh` sets `net0: ...,host-managed=1` for OCI images (PVE 9.1+) |
| **`[automationmetrics]` required with controller** | `roles/preflight/tasks/automationmetrics.yml` | Topologies with `METRICS_COUNT=0` fail preflight | `provision-cluster.sh` emits `automationmetrics_skip_install=true` when no metrics node is planned |
| **Control node `ansible-core` 2.14/2.16** | `roles/preflight/tasks/core.yml` (runs on `localhost`) | Running from a Fedora/newer-Ansible workstation aborts preflight | Run the wrapper from a RHEL 9 CT (e.g. first gateway) |

---

## Notes

- **Variable scoping:** `import_playbook` does not inherit play-level `vars:` from an earlier play in the same playbook. LXC overrides therefore live in `-e @vars/lxc-overrides.yml` and/or inventory `[all:vars]`, so they apply to every play inside `ansible.containerized_installer.install`.
- **Shared idmap range:** every CT created by these scripts maps its nested range (CT `100000..165535`) to the same host range (`200000..265535`). Containers in different CTs can therefore share host UIDs. That is acceptable for a lab; for stricter isolation, give each CT a distinct `--nested-start`.
- **Not yet validated:** Hub, EDA, Redis cluster mode (6+ `[redis]` nodes), separate execution/hop nodes, privileged CTs, and the PVE 8.x `vztmpl` tarball path.
