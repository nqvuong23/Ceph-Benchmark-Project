# LabStor — initial host configuration

Ansible project that brings the six lab VMs to a common starting state. It is
the first slice only: hostname, `/etc/hosts`, chrony, and a set of read-only
checks. No firewall, no Ceph, no monitoring yet.

## Where it runs

The control node is **ops-01**. `/vagrant` is disabled in the `Vagrantfile`, so
the repository is not inside the VM automatically — get it there first:

```bash
vagrant ssh ops-01
sudo apt-get update && sudo apt-get install -y ansible git
git clone <this-repo> ~/labstor && cd ~/labstor/ansible
ansible-playbook site.yml
```

Run from this directory: `roles_path` in `ansible.cfg` is relative.

Connectivity comes from `vagrant-provision/bootstrap.sh`, which installs
`ansible-key.pub` for the `vagrant` user on every VM and drops the private key
at `/home/vagrant/.ssh/ansible-key` on ops-01. ops-01 manages itself over the
local connection instead of looping back through SSH.

## What it does

| Step | Where | Detail |
|---|---|---|
| Hostname | all | Set from the inventory name (`ceph-01` … `client-02`) and asserted afterwards |
| `/etc/hosts` | all | Rendered from the inventory: every public IP as a short name, plus `<node>-cluster` for the 192.168.20.0/24 addresses |
| chrony | ops-01 | Takes the time from `pool.ntp.org` over the vmnet8 NAT uplink, serves 192.168.10.0/24 + 192.168.20.0/24, `local stratum 10` so an offline lab still agrees on one clock |
| chrony | ceph-\*, client-\* | Single source: `server 192.168.10.20 iburst prefer`. `systemd-timesyncd` is masked |
| Checks | all | Name resolution, ping mesh on both networks, MTU 9000 across the cluster network, clock sync, disk count |

## Checks: what fails and what only warns

Hard failures — nothing downstream can work without them:

- a lab hostname that does not resolve, or resolves to the wrong address
- a peer unreachable on 192.168.10.0/24, or a Ceph peer unreachable on 192.168.20.0/24

Warnings, because the fix is a host-side or design action done by hand:

- **disk count** — expected is `1 OS disk + extra_disks` from the inventory
  (Ceph nodes 2, ops-01 2, clients 1). The disk triggers are currently
  commented out in the `Vagrantfile`, so the Ceph nodes and ops-01 are expected
  to warn until the `.vmdk`s are attached.
- **MTU 9000** — `ping -M do -s 8972` across the cluster network. If it fails,
  the project rule is to drop the cluster network to MTU 1500 and record an ADR,
  not to silently leave a broken MTU.
- **clock not synchronised** within `chrony_sync_retries × chrony_sync_delay`
  (60 s by default), or a client whose reference is not ops-01.

A per-host status table is printed at the end of the run.

## Layout

```
ansible.cfg                  inventory path, smart fact gathering, SSH tuning
inventory/hosts.yml          single source of truth: IPs, groups, expected disks
group_vars/all.yml           networks, NTP topology, disk expectations
group_vars/ops.yml           ops-01 is the chrony server
group_vars/{RedHat,Debian}.yml  package/service/config-path differences
site.yml                     group_by os_family -> baseline -> verify
playbooks/baseline.yml       roles/baseline
playbooks/verify.yml         roles/verify + the status table
roles/baseline/              hostname.yml, hosts.yml, chrony.yml
roles/verify/                resolution.yml, ping.yml, time.yml, disks.yml
```

Nothing hard-codes an IP: everything reads `inventory/hosts.yml`.

## Useful invocations

```bash
ansible-playbook site.yml                      # everything
ansible-playbook site.yml --check --diff       # A2 evidence, must be 0 changed
ansible-playbook site.yml --tags chrony        # time sync only
ansible-playbook site.yml --tags verify        # checks only, changes nothing
ansible-playbook site.yml --tags disks         # re-check disks after attaching
ansible-playbook site.yml --limit ceph         # one group
```

Collections: none. Every module used is `ansible.builtin`, so plain
`ansible-core` from the Ubuntu repository is enough.
