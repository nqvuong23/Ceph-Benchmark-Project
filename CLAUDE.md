# LabStor — Monitored and Automated Ceph Storage Infrastructure for a Bioinformatics Lab

## Project Overview

| Item | Content |
|---|---|
| System name | LabStor |
| Problem | A bioinformatics lab of 8–15 people; sequencing data (FASTQ/BAM/h5ad) scattered across the local disks of individual servers and a single NAS; no quotas, no capacity alerting, no backups, and maintenance requires a full shutdown |
| Solution | A 3-node Ceph cluster on VMs providing CephFS (pipeline workspace), RBD (service volumes), and RGW (long-term storage); 3-layer monitoring; automation with Bash + Python |
| Environment | VMware Workstation Pro 17 on a computer |
| OS | All VMs: Ubuntu 24.04 LTS |
| Ceph version | Tentacle 20.2.x from `download.ceph.com/debian-tentacle` suite `noble`, deployed with cephadm (containers/podman) |
| Monitoring | Prometheus, Alertmanager, Grafana (hosted outside the Ceph cluster) |
| Languages | Ansible (provisioning + all host/cluster configuration), Bash (backup jobs, benchmark runners), Python 3 (admin CLI, exporters, probe, drills) |
| Control node | Ansible runs from **ops-01** |
| Deliverables | GitHub repo (Ansible playbooks/roles + tools + dashboard JSON + alert rules), drill reports, benchmark report, runbooks, ADRs, a 5–7 minute demo video |

---

## Goals & Acceptance Criteria

| # | Criterion | Results to collect | Pass threshold |
|---|---|---|---|
| A1 | Full rebuild from blank VMs | Time from `make up` to `HEALTH_OK` + monitoring running; number of manual commands | ≤ 3 commands, record the actual elapsed time. The one-time vmnet setup in the VMware Virtual Network Editor is a host prerequisite, counted and reported separately — not part of the 3 |
| A2 | Idempotency | `ansible-playbook site.yml` run twice; then a third run with `--check --diff` | Second run and the `--check` run both report **0 changed**; attach the recap line and the `--diff` output |
| A3 | Tolerating the loss of 1 node | Dataset checksums before/after; client I/O stall time (seconds); PG state | No data loss, client I/O continues |
| A4 | Alerting latency | Fault-injection timestamp vs. alert-received timestamp | ≤ 3 minutes |
| A5 | Project onboarding | Execution time of the single project-creation command | < 1 minute |
| A6 | Project isolation | Output of cross mount/read tests between two projects | `Permission denied` |
| A7 | Data recovery | Measured RPO and RTO for: CephFS snapshot, restic, RBD snapshot | Recovery succeeds, checksums match |
| A8 | Attack surface | `nmap` report from a host outside the allowlist + `ss -tulpn` on each node | No ports outside the allowlist |
| A9 | Performance baseline | Throughput, IOPS, p95/p99 latency in 3 states: normal / degraded / recovery | Complete figures, ≥ 3 runs |
| A10 | Resource limits | Actual RAM used per daemon (`ceph orch ps`), swap usage, OOM count | Cluster stable within 10.5 GB, no OOM |

Data to collect throughout:

- `docs/drills/` — a report per incident scenario: second-by-second timeline, client impact, deviations from the hypothesis, improvement actions
- `docs/benchmarks/` — measurement setup, parameters, number of runs, mean + deviation
- `docs/troubleshooting-log.md` — every error encountered, symptoms, diagnosis method, root cause, resolution
- `docs/adr/` — architecture decisions using the Context → Options → Decision → Consequences template

---

## System Architecture

### Diagram

### VM List

| VM | OS | vCPU | RAM | Disk | Services |
|---|---|---|---|---|---|
| ceph-01 | Ubuntu 24.04 LTS | 2 | 3 GB | 20 GB OS + 1 × 25 GB OSD | MON, MGR (active), OSD.0, MDS (active) |
| ceph-02 | Ubuntu 24.04 LTS | 2 | 3 GB | 20 GB OS + 1 × 25 GB OSD | MON, MGR (standby), OSD.1, MDS (standby) |
| ceph-03 | Ubuntu 24.04 LTS | 2 | 2 GB | 20 GB OS + 1 × 25 GB OSD | MON, OSD.2, RGW |
| ops-01 | Ubuntu 24.04 LTS | 2 | 2 GB | 20 GB OS + 15 GB backup | Prometheus, Alertmanager, Grafana, backup target, `labstor` CLI + `labstor-usage-exporter` |
| client-01 | Ubuntu 24.04 LTS | 1 | 512 MB | 20 GB OS | Compute node: mount CephFS, run synthetic probe |
| client-02 | Ubuntu 24.04 LTS | 1 | 512 MB | 20 GB OS | Compute node + "service VM" using RBD |

ceph-01..03 and ops-01 have a second disk; client-01/02 stay single-disk:

| Host | Second disk | Filesystem | Purpose |
|---|---|---|---|
| ceph-01..03 | 25 GB | **none — raw** | BlueStore OSD. cephadm requires a device with no partition table and no filesystem signature, so nothing may format it |
| ops-01 | 15 GB | ext4 on `/srv/backup` | restic repository: the off-cluster backup target, on a disk that is not part of Ceph |

The `.vmdk` files are created once on the host by
`vagrant-provision/create-vm-disks.ps1` into `.vm-disk/` (gitignored); the
`Vagrantfile` only attaches them, on a dedicated `scsi1` controller so nothing
depends on which controller the box uses for its OS disk.

Mandatory memory-limit configuration for the 10.5 GB plan:

| Parameter | Value | Applies to |
|---|---|---|
| `osd_memory_target_autotune` | `false` | global |
| `osd_memory_target` | 1 GiB (`1073741824`) | osd |
| `mds_cache_memory_limit` | 256 MiB (`268435456`) | mds |
| `cephadm bootstrap` | `--skip-monitoring-stack --skip-dashboard` | — |
| Prometheus | `scrape_interval: 30s`, 7d retention, container `mem_limit` | ops-01 |
| Swapfile | 1 GB on the local OS disk (never on CephFS, so it cannot pollute Ceph measurements) | client-01, client-02 |
| `node_exporter` | `--collector.disable-defaults` + only `cpu,meminfo,vmstat,loadavg,filesystem,diskstats,netdev,textfile,timex` | client-01, client-02 |
| `vm.swappiness` | `10` — swap is an OOM safety net, not a working tier | client-01, client-02 |

The two client VMs have 512 MB and 1 vCPU. That is a deliberate constraint: tooling is chosen to fit inside it, and every benchmark below is sized so that **it completes and is reproducible**, not so that it loads the cluster as hard as possible. A run that OOMs produces no data point.

### Network Design

| Network | Subnet | VMware vmnet | Guest adapter | MTU | Traffic |
|---|---|---|---|---|---|
| Public / Mgmt | 192.168.10.0/24 | `vmnet8` (NAT, has a gateway, Internet access to pull container images), DHCP disabled | e1000e | 1500 | SSH, client <--> MON/OSD/MDS/RGW, metrics scraping |
| Cluster | 192.168.20.0/24 | `vmnet2` (Host-only, custom, no gateway, DHCP disabled) | vmxnet3 | 9000 | Replication, recovery, backfill between OSDs |

IP assignment:

| Host | Public | Cluster |
|---|---|---|
| ceph-01 | 192.168.10.11 | 192.168.20.11 |
| ceph-02 | 192.168.10.12 | 192.168.20.12 |
| ceph-03 | 192.168.10.13 | 192.168.20.13 |
| ops-01 | 192.168.10.20 | — |
| client-01 | 192.168.10.21 | — |
| client-02 | 192.168.10.22 | — |

Configuration items:

- vmnet setup is a one-time host step (Virtual Network Editor needs Administrator): set `vmnet8` NAT to 192.168.10.0/24 and turn its DHCP off, create `vmnet2` as Host-only on 192.168.20.0/24 with DHCP off. The `vmware_network` role drives `vnetlib64.exe` where it can and otherwise asserts the expected state and fails with the manual steps; record whichever path worked in an ADR, since this is the one step `make up` cannot fully own.
- Static IPs via netplan on every VM — all six are Ubuntu 24.04, so there is one mechanism instead of two. VMware Workstation has no cloud-init datasource, so each VM gets a NoCloud seed ISO (`user-data` + `meta-data`) attached as a CD-ROM — built by the `vmware_vm` role. Until that role exists the `Vagrantfile` writes `/etc/netplan/60-vagrant.yaml` directly, matching interfaces by MAC address.
- Name resolution: `/etc/hosts` templated from the Ansible inventory by the `baseline` role, consistent hostnames (use either FQDN or short names throughout, never a mix)
- NTP: chrony on every node, the same upstream source, synchronized before bootstrapping Ceph
- MTU 9000 verification: `ping -M do -s 8972 <peer-cluster-ip>`. The cluster NIC must be **vmxnet3** — the e1000e emulation does not carry jumbo frames reliably on a vmnet switch. This check is a hard gate: if it fails, drop the cluster network to MTU 1500, record it in an ADR, and report C2 as "not measurable" rather than leaving a silently broken MTU.
- Diagnostic tools preinstalled: `ss`, `tcpdump`, `mtr`, `iperf3`, `nmap`

---

### Ceph Design

| Component | Count | Placement | Configuration |
|---|---|---|---|
| MON | 3 | ceph-01, ceph-02, ceph-03 | `ceph orch apply mon --placement="ceph-01,ceph-02,ceph-03"` |
| MGR | 2 | ceph-01 (active), ceph-02 (standby) | Enabled modules: `prometheus`, `snap_schedule`, `orchestrator` |
| OSD | 3 | 1/node, BlueStore on a raw disk | `osd_memory_target=1GiB`, spec YAML using `paths` |
| MDS | 2 | ceph-01 (active), ceph-02 (standby) | `mds_cache_memory_limit=256MiB`, fs `labfs` |
| RGW | 1 | ceph-03 | Default realm/zone, port 8080 (TLS covered in the Security section) |

CRUSH and pools:

| Pool | Type | size / min_size | Failure domain | Used for |
|---|---|---|---|---|
| `cephfs.labfs.meta` | replicated | 3 / 2 | host | CephFS metadata |
| `cephfs.labfs.data` | replicated | 3 / 2 | host | Project data, workspaces, scratch |
| `rbd-services` | replicated | 3 / 2 | host | Service VM volumes |
| `.rgw.root`, `default.rgw.*` | replicated | 3 / 2 | host | S3 archive |
| `ec-archive-test` | erasure 2+1 | k=2, m=1, min_size=3 | host | Experimental pool, used only for the EC comparison scenario |

- PGs: leave `pg_autoscaler` in `on` mode and record the PG value it picks for each pool
- Failure domain = `host` for every pool
- The `ec-archive-test` pool is temporary; delete it once the EC comparison scenario is complete
Data layout on CephFS (fs `labfs`):

| Path | Type | Quota | Snapshot | Backup |
|---|---|---|---|---|
| `/volumes/projects/<project>/` | subvolume (group `projects`) | per project | Yes (hourly + daily) | Yes |
| `/volumes/shared/reference/` | subvolume | fixed | No | No (store only checksums + source URLs) |
| `/volumes/scratch/` | subvolume | fixed | No | No |

Client access:

| Protocol | Client | Method |
|---|---|---|
| CephFS | client-01, client-02 | Kernel mount (read-write), per-project keyring |
| CephFS (backup) | ops-01 | Separate read-only kernel mount for restic |
| RBD | client-02 | `krbd` map + ext4/xfs, the "service VM" volume |
| S3 | client-01, external | `aws cli` / `s3cmd` / boto3, RGW endpoint |
| Ceph admin | ops-01 | `client.admin` keyring + `ceph.conf` for the `labstor` CLI and `labstor-usage-exporter` |

---

## Monitoring Design

Principle: the monitoring stack lives on ops-01, outside the Ceph cluster; every alert carries a `runbook_url` pointing into `docs/runbooks/`.

Three collection layers:

| Layer | Source | Port | What it collects |
|---|---|---|---|
| L1 — Host | `node_exporter` on every VM | 9100 | CPU, load, RAM, swap, disk usage/IO, NIC errors/drops, `node_timex_offset_seconds`, uptime |
| L2 — Ceph | ceph-mgr `prometheus` module | 9283 | `ceph_health_status`, `ceph_osd_up/in`, PG states, `ceph_cluster_total_used_bytes`, OSD latency (commit/apply), recovery throughput, number of MONs in quorum, pool stats |
| L3 — User experience (CephFS) | `labstor-probe --target cephfs` on client-01, Python **stdlib only** (no boto3 — keeps RSS under ~25 MB on a 512 MB VM) | 9101 | `labstor_probe_success{target="cephfs"}`, `labstor_probe_duration_seconds`, 60s cycle, each cycle: write → read → delete one small file |
| L3 — User experience (S3) | `labstor-probe --target s3` on ops-01 (boto3 lives here, where there is RAM for it) | 9101 | `labstor_probe_success{target="s3"}`, `labstor_probe_duration_seconds`, 60s cycle, each cycle: PUT → GET → DELETE one small object |
| L3b — Project capacity | `labstor-usage-exporter` (Python), running on ops-01 | 9102 | `labstor_project_used_bytes`, `labstor_project_quota_bytes`, `labstor_rgw_user_used_bytes` per project |
| L4 — Backup | Textfile collector written by the backup job on ops-01 | 9100 | `labstor_backup_last_success_timestamp`, `labstor_backup_duration_seconds`, `labstor_restore_test_success` |

Alert set:

| Alert | Condition | For | Severity |
|---|---|---|---|
| CephHealthError | `ceph_health_status == 2` | 1m | critical |
| CephHealthWarn | `ceph_health_status == 1` | 10m | warning |
| CephOSDDown | `ceph_osd_up == 0` | 2m | critical |
| CephMonQuorumAtRisk | number of MONs in quorum < 3 | 2m | critical |
| CephPGUnavailable | a PG exists in state `inactive`/`incomplete`/`down` | 1m | critical |
| CephPGDegraded | a PG exists in state `degraded`/`undersized` | 15m | warning |
| CephCapacityNearFull | `used/total > 0.75` | 10m | warning |
| CephCapacityForecast | `predict_linear(ceph_cluster_total_used_bytes[6h], 7*86400) > 0.85 * ceph_cluster_total_bytes` | 30m | warning |
| ProjectQuotaNearLimit | `labstor_project_used_bytes / labstor_project_quota_bytes > 0.9` | 15m | warning |
| ClockSkew | `abs(node_timex_offset_seconds) > 0.05` | 5m | warning |
| NodeDiskRootFull | rootfs available < 15% | 10m | warning |
| NodeSwapInUse | swap used > 30% on a Ceph node or ops-01; > 70% on client-01/client-02 (they are expected to touch swap) | 10m | warning |
| NodeOOMKill | increase in `node_vmstat_oom_kill` | 1m | warning |
| ProbeFailed | `labstor_probe_success == 0` | 2m | critical |
| ProbeSlow | p95 `labstor_probe_duration_seconds` > 3 × baseline | 10m | warning |
| BackupStale | `time() - labstor_backup_last_success_timestamp > 36h` | 1m | warning |
| RestoreTestFailed | `labstor_restore_test_success == 0` | 1m | critical |
| TargetDown | `up == 0` | 3m | warning |

Alertmanager:

- Receivers: Telegram (critical, sent immediately), batched Telegram group (warning, `repeat_interval: 30m`)
- `group_by: [alertname, instance]`, `group_wait: 30s`
- `inhibit_rules`: `CephHealthError` suppresses `CephHealthWarn`, `CephPGDegraded`, `ProbeSlow`; a node's `TargetDown` suppresses that node's L1 alerts
- Silences created automatically through the API by `labstor-maint` during maintenance
Grafana dashboards (JSON in git, provisioned automatically):

| Dashboard | Main panels |
|---|---|
| Cluster Overview | Health status, OSD up/in, PG state breakdown, capacity + forecast line, client throughput/IOPS, recovery throughput |
| Projects | Used vs. quota per project, top 5 fastest-growing, S3 capacity per user |
| User Experience | Probe success rate, CephFS/S3 latency over time, annotations for drill/incident times |
| Node | CPU, RAM, swap, disk IO, network errors, clock offset |
| Backup | Last successful backup time, duration, restore-test result |

Monitoring system evaluation criteria:

| Criterion | How it is measured | Threshold |
|---|---|---|
| Time to detect (MTTD) | Fault-injection timestamp → alert firing timestamp | ≤ 3 minutes for critical |
| Coverage | Every drill scenario must match ≥ 1 alert | 100% of scenarios D1–D11 |
| Alert noise ratio | Alerts fired / real incidents in one scenario | No child alerts once inhibition is in place |
| False positives | Alerts fired across 7 days of normal operation | 0 |
| Early capacity warning | Interval from the forecast alert → reaching 85% | ≥ 7 days |
| Silent maintenance | Critical alerts during scenario D11 | 0 |

---

## Automation (Ansible + Bash + Python)

Division of labour — this is the rule that decides where new code goes:

| Layer | Owner | Scope |
|---|---|---|
| Provisioning + configuration | **Ansible** | Anything that brings a host or the cluster to a desired state: VMs, networks, OS baseline, hardening, Ceph deployment, pools, clients, monitoring stack, systemd units and timers |
| Runtime jobs and runners | **Bash** | Work performed *after* the system is built: backup, restore-test, benchmark runs. Ansible installs these scripts and their timers; it never performs their work |
| Interactive operations | **Python** | The `labstor` CLI and long-lived services: project lifecycle, exporters, probe, maintenance mode, drills, restore |

A task belongs to Ansible if the answer to "would I want to re-run this to correct drift?" is yes. It belongs to Bash/Python if it is an action taken at a point in time (take a backup, run a benchmark, inject a fault, restore a file).

Ansible principles:

- Single source of truth: the Ansible inventory `ansible/inventories/hosts.yml` plus `inventories/group_vars/` (names, public/cluster IPs, roles, extra disks, per-VM vCPU/RAM, `.vmx` path, vmnet assignment); never hard-code IPs. There is one inventory and Ansible reads it natively.
- Idempotency comes from using real modules, not from `command` with a hand-rolled guard. Where `command`/`shell` is unavoidable (`cephadm`, `ceph orch`, `radosgw-admin`, `vmrun`), it carries `creates:`/`removes:` or a `changed_when:` driven by parsed `-f json` output, plus `check_mode:` support.
- `ansible-playbook --check --diff` must be clean on a converged cluster. That is the A2 evidence, so no task may be allowed to report `changed` on every run.
- Single distro: every VM is Ubuntu 24.04, so there are no `ansible_os_family` conditionals, no `group_by` play and no `group_vars/{RedHat,Debian}.yml`. `inventories/group_vars/all.yml` records exactly which values would have to split again if a RHEL-family host were ever added back, so the simplification is reversible rather than baked in.
- Secrets (cephx keys, S3 credentials, Telegram token, Grafana admin password) live in `ansible-vault`-encrypted `group_vars/*/vault.yml`; the vault password file is never committed.
- Roles are the unit of reuse; playbooks only compose roles and set `serial:` where a rolling change is required.

Bash principles: `set -euo pipefail`, meaningful exit codes, timestamped logs.

Python principles: invoke Ceph commands with `-f json` and parse JSON (never parse text), every subprocess has a timeout, support `--dry-run`.

Quality: `ansible-lint` + `yamllint`, `shellcheck`, `ruff`, `pytest`, `gitleaks` run in GitHub Actions. CI also runs `ansible-playbook --syntax-check` and a `--check` dry run against a throwaway inventory.

Repository structure:

```
labstor/
├── ansible/
│   ├── ansible.cfg
│   ├── inventories/hosts.yml        single source of truth (YAML inventory)
│   ├── inventories/group_vars/      all.yml, ceph.yml, ops.yml, clients.yml,
│   │                                */vault.yml
│   ├── inventories/host_vars/
│   ├── site.yml                     full build: provision → baseline → ceph → monitoring → clients
│   ├── playbooks/                   provision.yml, baseline.yml, ceph.yml, monitoring.yml,
│   │                                clients.yml, labstor.yml, patch.yml, destroy.yml
│   └── roles/
│       ├── vmware_network/          vmnet8 / vmnet2 assertion and setup (localhost)
│       ├── vmware_vm/               .vmx + .vmdk + NoCloud seed ISO, power on (localhost)
│       ├── baseline/                timezone, chrony, /etc/hosts, ops user, sysctl, swapfile,
│       │                            podman, lvm2, python3, jq, security updates
│       ├── firewall/                ufw, rules generated from the port allowlist
│       ├── ssh_hardening/           key-only, no password auth, sshd_config.d
│       ├── node_exporter/           binary + unit + textfile dir + per-group collector set
│       ├── cephadm_bootstrap/       bootstrap, add hosts, labels, RAM-limit config, mgr modules
│       ├── ceph_cluster/            service specs (mon/mgr/osd/mds/rgw) via `ceph orch apply -i`
│       ├── ceph_pools/              fs labfs, rbd-services, subvolume groups, EC test pool
│       ├── ceph_client/             ceph-common, keyring, ceph.conf, CephFS fstab, krbd, aws cli
│       ├── monitoring_stack/        compose file, prometheus + rules, alertmanager, grafana,
│       │                            dashboards JSON
│       ├── labstor_tools/           deploy tools/labstor, probe + usage-exporter units
│       └── backup_jobs/             deploy backup/ scripts, restic repo, systemd timers
├── tools/labstor/       project.py, usage_exporter.py, probe.py, maint.py, drill.py,
│                        backup.py, restore.py, cephcli.py, vmware.py
├── backup/              backup-cephfs.sh, backup-rbd.sh, restore-test.sh
├── bench/               run-fio.sh, rados-bench.sh, run-pipeline.sh
├── docs/                adr/, runbooks/, drills/, benchmarks/, troubleshooting-log.md
└── Makefile             up / ceph / monitoring / clients / backup / drill / bench / test /
                         check / snapshot / revert / destroy  — thin wrappers over
                         ansible-playbook, so `make up` stays one command
```

Ceph service specs, Prometheus alert rules and Grafana dashboard JSON stay declarative files in git — they simply live inside the role that ships them (`ceph_cluster/files/specs/`, `monitoring_stack/templates/rules/`, `monitoring_stack/files/dashboards/`) instead of in top-level directories.

Group 1 — Building the system (Ansible roles, composed by `site.yml`):

| Role | Runs on | Function | Multi-distro handling |
|---|---|---|---|
| `vmware_network` | localhost | Assert/configure `vmnet8` (NAT, 192.168.10.0/24) and `vmnet2` (Host-only, 192.168.20.0/24), both with DHCP off; drives `vnetlib64.exe` where possible, otherwise fails with the exact Virtual Network Editor steps to perform. Ansible has no VMware Workstation module, so this role is `command:` tasks with explicit `changed_when:` | — |
| `vmware_vm` | localhost | `template:` the `.vmx` per host from inventory, create OS and OSD disks with `vmware-vdiskmanager` (`creates:` guard), build the NoCloud `seed.iso` (`oscdimg`/`genisoimage`) from templated `user-data` + `meta-data`, boot with `vmrun start <vmx> nogui`, then `wait_for_connection`. Data disks stay in the **default (dependent)** snapshot mode: Workstation greys out snapshots of a running VM that owns an independent disk, and `labstor drill` has to snapshot a running VM | — |
| `baseline` | all VMs | Timezone, chrony, `/etc/hosts` from inventory, ops user + sudo, sysctl (incl. `vm.swappiness`), 1 GB swapfile on clients, podman, lvm2, python3, jq, security updates | Single distro, so no conditionals; asserts AppArmor is enabled |
| `firewall` | all VMs | Default-deny inbound, rules generated from the port allowlist table in `group_vars/all.yml` — the allowlist is data, not duplicated prose | `community.general.ufw` on every host |
| `ssh_hardening` | all VMs | Key-only auth, `PasswordAuthentication no`, `PermitRootLogin prohibit-password` | Drop-in under `sshd_config.d` on both families |
| `node_exporter` | all VMs | Binary, systemd unit, textfile collector directory; the restricted collector set applies only to the `clients` group | — |
| `cephadm_bootstrap` | ceph-01 | `cephadm bootstrap --skip-monitoring-stack --skip-dashboard`, add hosts + labels, set the RAM-limit config, enable mgr modules. Guarded by a `ceph -s -f json` probe so a second run is a no-op | — |
| `ceph_cluster` | ceph-01 | `ceph orch apply -i` the mon/mgr/osd/mds/rgw specs; `changed_when:` from the orchestrator's own JSON output | — |
| `ceph_pools` | ceph-01 | fs `labfs`, `rbd-services`, subvolume groups, the experimental EC pool | — |
| `ceph_client` | clients, ops-01 | Install `ceph-common`, write keyring + `ceph.conf`, CephFS mount via `ansible.posix.mount`, map RBD, configure the `aws cli` endpoint. ops-01 gets the read-only backup mount and the admin keyring; clients get a per-project keyring only | Single distro: `ceph-common` comes from `download.ceph.com/debian-tentacle` (`noble`) on every host that needs it, so the client and the Ceph nodes share one package source |
| `monitoring_stack` | ops-01 | Compose file, Prometheus config + rules, Alertmanager config, Grafana provisioning and dashboard JSON; handlers reload rather than restart where the service supports it | — |
| `labstor_tools` | ops-01, clients | Deploy `tools/labstor` and `bench/`, install the `labstor-probe` and `labstor-usage-exporter` units per host role, install the `scratch/` cleanup timer on client-01, install fio/minimap2/samtools on the clients | — |
| `backup_jobs` | ops-01 | Deploy `backup/*.sh`, initialise the restic repo, install the systemd timers | — |

VM lifecycle at runtime (power, snapshot, revert) is **not** an Ansible job — it is an action, not a state. It lives in `tools/labstor/vmware.py`, which wraps `vmrun` and is used by `labstor drill` and by `make snapshot` / `make revert`. `labstor drill` therefore runs on the WSL control node, not on ops-01: it needs both `vmrun.exe` and SSH into the VMs.

Group 2 — Operations (Python CLI `labstor`):

| Command | Function | Underlying operations |
|---|---|---|
| `labstor project create <name> --quota --s3-quota` | Create a project in one command | `ceph fs subvolume create` + quota, `ceph fs authorize` restricted to the path, `radosgw-admin user create` + `quota set/enable`, export a connection bundle (keyring, mount command, S3 credentials) with mode 0600 |
| `labstor project list` | List projects with usage, quota, and percent used | `ceph fs subvolume info -f json`, `radosgw-admin user stats` |
| `labstor project delete <name>` | Reclaim a project, requires confirmation | Delete the subvolume, `ceph auth rm`, `radosgw-admin user rm` |
| `labstor-usage-exporter` | systemd service on ops-01 exporting per-project capacity metrics | Scan subvolumes + RGW users, expose HTTP :9102 |
| `labstor-probe --target {cephfs,s3}` | systemd service: CephFS probe on client-01 (stdlib only), S3 probe on ops-01 (boto3) | I/O runs in a subprocess with a timeout (to avoid hanging in state D), exposes HTTP :9101 |
| `labstor maint enter <host>` | Enter maintenance mode safely | Check `ceph health`, `ceph osd ok-to-stop`, create a silence via the Alertmanager API, `ceph orch host maintenance enter` |
| `labstor maint exit <host>` | Exit and wait for recovery | `maintenance exit`, poll until `HEALTH_OK`, remove the silence |

Group 3 — Backup / Recovery automation (Bash + Python; the `backup_jobs` role installs the scripts, units and timers, but never performs a backup itself):

| Command / Script | Type | Function | Trigger |
|---|---|---|---|
| `ceph mgr module enable snap_schedule` + `ceph fs snap-schedule add` | Ceph native | Hourly/daily CephFS snapshots with retention | Ceph mgr |
| `backup-cephfs.sh` | Bash + restic | Back up `/volumes/projects/` from a snapshot (never the live tree) to a repo on ops-01's dedicated disk; write textfile metrics | Daily systemd timer |
| `backup-rbd.sh` | Bash | `rbd snap create` → incremental `rbd export-diff` (periodic full) → ops-01 disk; prune old snapshots | Daily systemd timer |
| `labstor backup status` | Python | Summarize the last backup time, repo size, snapshot count, and restore-test result | CLI / dashboard |
| `labstor restore file <path> --at <time>` | Python | Find the matching CephFS snapshot under `.snap/`, copy the file to a destination, compare checksums | Manual |
| `labstor restore project <name> --from restic` | Python | `restic restore` into a temporary subvolume, verify, swap | Manual |
| `labstor restore rbd <image> --snap <name>` | Python | `rbd snap rollback`, or import-diff into a new image | Manual |
| `restore-test.sh` | Bash | Pick N random files from the restic repo, restore them into a temp directory, compare checksums against the source, export the `labstor_restore_test_success` metric, clean up | Weekly systemd timer |
| `labstor drill <scenario>` | Python | Verify the `HEALTH_OK` precondition before running, inject a controlled fault, record timestamps (fault injected / probe fail / alert firing / probe recovered / `HEALTH_OK`), generate a markdown report into `docs/drills/` | Manual |

Scheduled automation (systemd timers, all deployed by Ansible):

| Job | Frequency | Node | Deployed by |
|---|---|---|---|
| CephFS snapshots | Hourly (keep 24) + daily (keep 7) | Ceph mgr | `ceph_pools` role (`ceph fs snap-schedule`) |
| `backup-cephfs.sh` | Daily | ops-01 | `backup_jobs` |
| `backup-rbd.sh` | Daily | ops-01 | `backup_jobs` |
| `restore-test.sh` | Weekly | ops-01 | `backup_jobs` |
| Clean `scratch/` by mtime | Weekly | client-01 (ops-01 only has a read-only CephFS mount) | `labstor_tools` |
| Security updates | Weekly, rolling per node | All nodes | `playbooks/patch.yml` with `serial: 1`, which calls `labstor maint enter/exit` around each host |

---

## Security

| Item | Configuration | How it is verified |
|---|---|---|
| SSH | Key-only, `PasswordAuthentication no`, `PermitRootLogin prohibit-password`, a dedicated ops user with sudo | `ssh -o PreferredAuthentications=password` is rejected |
| Default firewall | Deny inbound, open only per source subnet | `ufw status verbose`, plus `nmap` from a host outside the allowlist |
| AppArmor | Keep enabled on every VM; resolve denials by adjusting the profile, never by disabling it, and record an ADR | `aa-status`, `journalctl -k -g apparmor` |
| cephx least privilege | One key per project, restricted to the correct subvolume path; `client.admin` only on the `_admin` node (ceph-01) and on ops-01 for the `labstor` CLI — never on client-01/client-02; the backup key is `r` only | Test A6 returns `Permission denied` |
| TLS | Self-created internal CA; HTTPS for RGW and Grafana; distribute the CA cert to clients | `openssl s_client`, `aws s3 ls` over HTTPS |
| Secrets | Keyrings, S3 keys, the Telegram token and the Grafana admin password live in `ansible-vault`-encrypted `group_vars/*/vault.yml`; the vault password file and any generated keyring are in `.gitignore`; `gitleaks` in CI; keyring files mode 0600; tasks handling them use `no_log: true` | CI passes, `find -perm`, `ansible-vault view` required to read anything sensitive in the repo |
| Containers | Ceph runs via podman under cephadm; no ad-hoc containers outside cephadm on Ceph nodes | `podman ps` |
| Patching | Rolling per-node updates via `labstor maint`, no service downtime | Logs, uptime, health during the update |
| Audit | Persistent `journald`, Ceph logs collected, ops user command history | Check `journalctl --disk-usage` |

Port allowlist:

| Port | Service | Allowed sources |
|---|---|---|
| 22 | SSH | Mgmt network 192.168.10.0/24 |
| 3300, 6789 | MON | 192.168.10.0/24 |
| 6800–7300 | OSD, MDS, MGR | 192.168.10.0/24 + 192.168.20.0/24 |
| 8080 / 443 | RGW (HTTP/HTTPS) | 192.168.10.0/24 |
| 9283 | ceph-mgr prometheus | 192.168.10.20 (ops-01) only |
| 9100, 9101, 9102 | node_exporter (all VMs), probe (client-01), usage exporter (ops-01) | 192.168.10.20 (ops-01) only |
| 3000 | Grafana | Mgmt network |
| 9090, 9093 | Prometheus, Alertmanager | ops-01 localhost only |

---

## Backup and Recovery

Principles: replication is not backup; every backup lives on a disk that is not part of Ceph; every mechanism must be proven with a real restore.

Layered strategy:

| Layer | Mechanism | Target | Frequency / Retention | Target RPO | Protects against |
|---|---|---|---|---|---|
| 1 | CephFS snapshots (`snap_schedule`) | `/volumes/projects/` | 1h keep 24, 1d keep 7 | 1 hour | Accidental deletion, accidental overwrite |
| 2 | RBD snapshots | Images in `rbd-services` | Daily, keep 7 | 1 day | Data corruption inside a service VM |
| 3 | restic → ops-01's dedicated disk | `/volumes/projects/` (read from a snapshot) | Daily, keep 7d/4w/6m | 1 day | Loss of the whole cluster, cluster-level operator error |
| 4 | Incremental `rbd export-diff` | RBD images | Daily + weekly full | 1 day | Loss of the RBD pool |

Excluded from backup:

- `/volumes/scratch/` — intermediate data, reproducible
- `/volumes/shared/reference/` — store only checksums + source download URLs
- S3 archive data within the lab's scope (store only user/quota metadata for rebuilding)
Recovery procedures:

| Situation | Procedure | RTO to measure |
|---|---|---|
| Accidentally deleted a file/directory | `labstor restore file <path> --at <time>` from `.snap/` | Minutes |
| Lost all data for one project | `labstor restore project <name> --from restic` into a temp subvolume → verify checksums → swap | Minutes–hours depending on size |
| Corrupted service VM data | `labstor restore rbd <image> --snap <name>` (rollback or import-diff into a new image) | Minutes |
| Lost 1 OSD | `ceph orch osd rm <id> --replace` → attach a new disk → the new OSD reuses the ID → backfill | Per the `osd-replace.md` runbook |
| Lost 1 node | `ansible-playbook site.yml --limit <host>` (re-creates the VM, re-applies baseline, re-adds the host to the cluster and re-applies the spec) | Measured in scenario D3 |
| Lost MON quorum (2/3) | Recover the node, or rebuild the monmap from the surviving MON per the `mon-recovery.md` runbook | Measured in scenario D4 |
| Lost the entire cluster | `make up` (`ansible-playbook site.yml`) to rebuild cluster, pools and monitoring → restic restore + rbd import-diff | Measured once, reported under A1/A7 |

Periodic verification:

- `restore-test.sh` weekly: restore a random sample, compare checksums, export the metric
- `RestoreTestFailed` alert at critical severity
- Run a full-cluster recovery drill at least once and record the results in `docs/drills/`
Incident drill scenarios (run via `labstor drill` on the WSL control node, which drives VM power state through `tools/labstor/vmware.py`):

Before a destructive drill, `labstor drill` takes a VMware snapshot of the affected VMs (`vmrun snapshot`) so a failed drill can be rolled back with `make revert` instead of a full rebuild. The data disks are in the default snapshot mode, so a snapshot **does** capture OSD data and `make revert` rolls the cluster back as a whole. That is the deliberate trade: Workstation refuses to snapshot a running VM that owns an independent disk, and a drill tool that cannot snapshot a running VM is useless. Two consequences follow. D9 (accidental deletion) must be recovered through CephFS snapshots and restic as designed and **never** by `make revert`, otherwise the drill measures nothing. And a revert of one node while the others keep running puts a stale OSD back into the cluster, so `make revert` is an all-nodes-or-nothing operation — `labstor drill` enforces this.

| # | Scenario | Fault injection | Figures to collect |
|---|---|---|---|
| D1 | Lose 1 OSD | `systemctl stop` the OSD daemon / detach the disk | Alert latency, PG state, whether the cluster returns to `HEALTH_OK` on its own (1 OSD/node → degraded until replacement) |
| D2 | Replace a failed disk | Remove the disk, attach a new one, `osd rm --replace` | Backfill time, the runbook steps |
| D3 | Lose 1 node | `vmrun stop <vmx> hard` on ceph-03 (MON + OSD.2 + RGW — mildest case); repeat on ceph-01 (MON + active MGR + OSD.0 + active MDS — worst case) | Client I/O stall time, which alerts fire, any superfluous alerts, dataset checksums; compare the two nodes |
| D4 | Lose MON quorum | `vmrun stop <vmx> hard` on 2 nodes | Client behavior (hangs, no data loss), recovery procedure, elapsed time |
| D5 | Clock skew | Stop chrony, set the clock off | Time to detect, `MON_CLOCK_SKEW` |
| D6 | Cluster network cut | Block 192.168.20.0/24 on one node | OSD behavior (down/flapping), `tcpdump`/`ss` results |
| D7 | Cluster nearly full | Write data past 85% | Forecast alert time vs. the time nearfull is reached, behavior at the full ratio |
| D8 | EC 2+1 on 3 hosts | Create the `ec-archive-test` pool, `vmrun stop <vmx> hard` on 1 node | Number of inactive PGs, comparison against the replicated pool |
| D9 | Accidental data deletion | `rm -rf` a project directory | RPO/RTO from the snapshot and from restic, checksums |
| D10 | Active MDS dies | Kill the MDS on ceph-01 (active); ceph-02 holds the standby | Failover time, how long CephFS clients hang |
| D11 | Planned maintenance | `labstor maint enter ceph-02` → reboot → `exit` (ceph-02 holds only standby MGR/MDS + OSD.1) | Number of critical alerts (0 expected), client I/O, comparison against D3 |
| D12 | Daemon OOM | Lower `osd_memory_target` too far, under control | Which daemon is killed first, the `NodeOOMKill` alert, the diagnosis method |

---

## Benchmark Scenarios

Measurement principles: `direct=1` for every fio job; ≥ 3 runs per configuration, reporting mean + deviation; document the VM configuration, host disk type, and parameters; run only one scenario at a time.

Sizing principle for the 512 MB / 1 vCPU clients: **a benchmark that completes is worth more than a benchmark that loads harder.** Parameters below are deliberately small — low `numjobs` because there is one vCPU, modest `iodepth` and `size` because there is 512 MB. Fewer, clean, repeatable data points beat a wide matrix full of OOM kills and timeouts. Every run records client peak RSS and swap used alongside the storage numbers, so it is visible whether the client or the cluster was the bottleneck; where the client is the limit, say so in the report instead of presenting the number as a Ceph result.

Platform baseline (measured before evaluating Ceph):

| Test | Tool | Parameters | Collect |
|---|---|---|---|
| Host disk | `fio` for Windows on the host, against a scratch file on the datastore that holds the VMs | `bs=4M rw=write`, `bs=4k rw=randread iodepth=32`, `--direct=1` | Hardware ceiling for throughput and IOPS |
| Public network | `iperf3` client-01 ↔ ceph-01 (192.168.10.x) | TCP, 30s | Mbps, retransmits |
| Cluster network | `iperf3` ceph-01 ↔ ceph-02 (192.168.20.x) | TCP, 30s, MTU 9000 | Mbps, compared against MTU 1500 |

Ceph benchmarks:

| # | Test | Tool | Parameters | Metrics collected |
|---|---|---|---|---|
| B1 | Raw RADOS | `rados bench` | `-p rbd-services 60 write/seq/rand -b 4M -t 8` | Bandwidth, avg/max latency |
| B2 | CephFS sequential | `fio` | `bs=4M numjobs=1 iodepth=4 size=2G direct=1 rw=write` then `rw=read` (buffers ≈ 16 MB) | MB/s, p95/p99 latency |
| B3 | CephFS random | `fio` | `bs=4k numjobs=2 iodepth=16 size=512M runtime=60 time_based direct=1 ioengine=libaio rw=randrw rwmixread=70` | IOPS, p95/p99 latency |
| B4 | RBD random | `fio` on the mapped block device | `bs=4k numjobs=2 iodepth=16 size=2G runtime=60 time_based direct=1 ioengine=libaio rw=randwrite` | IOPS, p99 latency |
| B5 | S3 object | boto3 script, **run on ops-01** | 4 MB and 64 KB objects, concurrency 2 | Requests/s, MB/s, latency |
| B6 | CephFS metadata | Shell/Python script | Create/stat/delete 20,000 small files in batches of 2,000 (`sync` + `echo 2 > drop_caches` between batches so the client dentry cache does not become the limit) | Ops/s, impact on MDS RAM |

Where each test runs: B1 and B5 on **ops-01** (admin keyring and boto3 live there, and it has 2 GB — keeping them off the 512 MB clients and off the Ceph nodes themselves); B2, B3, B6 on client-01; B4 on client-02 (the RBD service VM).

Before every client-side run: stop `labstor-probe` on client-01, confirm swap used is 0, and record client peak RSS (`/usr/bin/time -v` or a 1s `free -m` sampler) next to the result. Any run that touches swap or gets OOM-killed is discarded and re-run with the next size down, and that fact is recorded — it is a finding about the 512 MB envelope, not a failure to hide.

State matrix (B2 and B4 run in all 4 states — they are the two that carry the A9 claim; B1 runs in S1 and S3; B3, B5 and B6 run in S1 only, to keep the total run count achievable):

| State | How it is created | Comparison purpose |
|---|---|---|
| S1 — Normal | `HEALTH_OK` | Baseline |
| S2 — Degraded | One OSD down, backfill not started | Degradation from losing redundancy |
| S3 — Recovery | While backfill is running | Impact of recovery on clients |
| S4 — Throttled recovery | Switch the mclock profile to `high_client_ops` | Effectiveness of prioritizing clients |

Configuration benchmarks (A/B tests):

| # | Comparison | Held constant | Varied | Metrics |
|---|---|---|---|---|
| C1 | Separate cluster network | Everything else | Combined vs. separate networks | Client throughput and latency in S3 |
| C2 | MTU | Everything else | 1500 vs. 9000 on the cluster network | Backfill time, recovery bandwidth |
| C3 | mclock profile | Everything else | `balanced` vs. `high_client_ops` vs. `high_recovery_ops` | Client latency vs. recovery time |
| C4 | Replicated vs. EC | Everything else | 3x pool vs. EC 2+1 | Capacity consumed, write throughput, behavior when one host is lost |
| C5 | Cluster NIC emulation | Everything else | `vmxnet3` vs `e1000e` on the cluster network | Achievable MTU, iperf3 Mbps, host CPU cost per Gbit, backfill time |

C5 replaces the KSM comparison from the original design: KSM is a Linux/KVM feature and VMware Workstation exposes no equivalent knob, so there is nothing to A/B. The NIC emulation test is the VMware-side equivalent question and feeds directly into C2.

Real workload (scaled-down bioinformatics pipeline):

| Item | Configuration |
|---|---|
| Data | Simulated paired-end FASTQ, or downsampled public data — **200k read pairs per sample**, so one sample's BAM stays well under 100 MB |
| Reference genome | E. coli (~4.6 Mb) only, stored in `/volumes/shared/reference/`. Yeast (~12 Mb) is dropped: the larger index does not fit the 512 MB envelope alongside the sort buffer |
| Pipeline | `minimap2 -t 1` → `samtools sort -m 96M -@ 1` → `samtools index`. `bwa-mem2` is dropped — its index needs several GB of RAM |
| Input / Output | Read from `projects/<name>/raw/`, write BAM to `projects/<name>/results/` |
| Temp directory | `TMPDIR` points at `/volumes/scratch/`, so `samtools sort` spills onto CephFS (intentional — the spill I/O is part of what is being measured) |
| Sample count | 4 samples run sequentially on client-01. The "parallel" case is **one sample on client-01 and one on client-02 at the same time** — two 1-vCPU VMs, not two processes on one; this also makes it a genuine two-client concurrency test |
| RAM budget per sample | `minimap2` ~150 MB + `samtools sort -m 96M` ~110 MB, non-overlapping stages → peak ≈ 150 MB against 512 MB total. Verify with `/usr/bin/time -v` on the first run before trusting P1 |

| # | Pipeline scenario | Collect |
|---|---|---|
| P1 | Run the pipeline while the cluster is `HEALTH_OK` | Wall-clock per step, peak client RSS **and swap used**, read/write throughput observed on Ceph, number of temp files `samtools sort` creates |
| P2 | Run the pipeline while the cluster is recovering (S3) | Wall-clock compared to P1, slowdown ratio |
| P3 | `vmrun stop <vmx> hard` on one Ceph node mid-pipeline | Whether the pipeline completes or fails, hang duration, whether the BAM output is valid (`samtools quickcheck`) |
| P4 | Pipeline hits the project quota | Behavior when the quota is exhausted, the error message, whether `ProjectQuotaNearLimit` fired beforehand |

Required contents of the benchmark report:

- A full data table for each test × each state it was actually run in (see the state matrix — not every test runs in all four), with the runs that were discarded for OOM/swap listed explicitly
- Client peak RSS and swap used per run, so each number can be attributed to the cluster or to the 512 MB client
- Latency-over-time charts (exported from Grafana, annotated with state-transition times)
- Comparison against the platform baseline (Ceph's percentage overhead versus the host disk), noting where the 1 vCPU client caps the result before Ceph does
- Actual RAM used per daemon during the benchmark (`ceph orch ps`)
