# Install and setup

1. Run ansible playbook

2. Install necessary package on 3 ceph node 

```bash
sudo apt-get update
sudo apt-get install -y podman lvm2 python3 chrony
```

3. Install cephadm on ceph-01

```bash
curl --silent --remote-name --location https://download.ceph.com/rpm-20.2.5/el9/noarch/cephadm
chmod +x cephadm
sudo ./cephadm add-repo --release 20.2.5
sudo ./cephadm install
sudo cephadm install ceph-common # optional

# Confirm installation
which cephadm 
cephadm version
```

4. Bootstrap a New Cluster on ceph-01

Bootstrap is the process of creating new ceph cluster:
- Create FSID for cluster
- Creat first MON, MGR
- Create SSH key for Cephadm
- Create configuration and administrative permission

```bash
sudo cephadm bootstrap \
  --mon-ip 192.168.10.11 \
  --cluster-network 192.168.20.0/24 \
  --skip-monitoring-stack \
  --skip-dashboard \
  --log-to-file
```

5. Enable Ceph CLI

```bash
sudo cephadm shell

# Check
ceph status
ceph -v
```

6. Configure RAM limits on ceph-01

```bash
ceph config set global public_network  192.168.10.0/24
ceph config set global cluster_network 192.168.20.0/24

ceph config set global osd_memory_target_autotune false
ceph config set osd    osd_memory_target      1073741824   # 1 GiB
ceph config set mds    mds_cache_memory_limit 268435456    # 256 MiB

ceph config dump
```

7. Enable MGR module on ceph-01

```bash
ceph mgr module enable prometheus       # metrics L2, ops-01 scrape :9283
ceph mgr module enable snap_schedule    # snapshot CephFS theo giờ/ngày
ceph mgr module ls | grep -E "prometheus|snap_schedule|orchestrator"
```

8. Add ceph-02 and ceph-03 into cluster

- Get SSH public key of cluster on ceph-01:

```bash
sudo cat /etc/ceph/ceph.pub
```

- Copy SSH public key and move it into file `root/.ssh/authorized_keys` of ceph-02 and ceph-03.

- Add hosts into Ceph Orchestrator on ceph-01

```bash
ceph orch host add ceph-02 192.168.10.12 --labels mon,mgr,mds,osd
ceph orch host add ceph-03 192.168.10.13 --labels mon,osd,rgw

for l in mon mgr mds osd; do ceph orch host label add ceph-01 "$l"; done

ceph orch host ls               
```

9. Apply file yaml as a service specs to deploy MON, MGR and OSD for 3 ceph node. Implementing on ceph-01

- Caution: disk path of each ceph node is selected correctly. Use command `ceph orch device ls --wide` to check

```bash
mkdir -p ~/specs && cat > ~/specs/cluster.yaml <<'SPEC'
---
service_type: mon
placement:
  hosts:
    - ceph-01
    - ceph-02
    - ceph-03
---
service_type: mgr
placement:
  hosts:
    - ceph-01
    - ceph-02
---
service_type: osd
service_id: labstor_osd
placement:
  hosts:
    - ceph-01
    - ceph-02
    - ceph-03
spec:
  data_devices:
    paths:
      - /dev/sda
  objectstore: bluestore
SPEC

ceph orch apply -i ~/specs/cluster.yaml
```

- Tracking and check results

```bash
watch -n5 'ceph -s; ceph orch ps --refresh'
ceph orch device ls               # all 3 disk turn into "Available=No"
ceph osd tree                     # 3 host, 1 osd on every host, up/in
```

10. CephFS

- On ceph-01

```bash
ceph fs volume create labfs  # Create automatically 2 pool `cephfs.labfs.meta`, `cephfs.labfs.data`

###
cat > ~/specs/mds.yaml <<'SPEC'
---
service_type: mds
service_id: labfs
placement:
  hosts:
    - ceph-01
    - ceph-02
SPEC

ceph orch apply -i ~/specs/mds.yaml
ceph fs status labfs      # 1 active + 1 standby
```

11. RBD

- On ceph-01

```bash
ceph osd pool create rbd-services
rbd pool init rbd-services
```

12. Refine "size/min_size" and check failure domain

- On ceph-01

```bash
for p in cephfs.labfs.meta cephfs.labfs.data rbd-services; do
  ceph osd pool set "$p" size 3
  ceph osd pool set "$p" min_size 2
done

ceph osd pool ls detail
ceph osd crush rule dump replicated_rule | grep -A3 chooseleaf   # type: host
```

13. Subvolume group and subvolume

- On ceph-01

```bash
ceph fs subvolumegroup create labfs projects
ceph fs subvolumegroup create labfs shared

ceph fs subvolume create labfs reference --group_name shared --size 5368709120
ceph fs subvolume create labfs scratch --size 5368709120

ceph fs subvolume getpath labfs reference --group_name shared
ceph fs subvolume getpath labfs scratch
ceph fs subvolumegroup ls labfs
```

14. Pool EC used for experiment

- On ceph-01

```bash
ceph osd erasure-code-profile set ec-2-1 k=2 m=1 crush-failure-domain=host
ceph osd pool create ec-archive-test erasure ec-2-1
ceph osd pool set ec-archive-test min_size 3
ceph osd pool application enable ec-archive-test rgw
ceph osd erasure-code-profile get ec-2-1

ceph config set mon mon_allow_pool_delete true
ceph osd pool delete ec-archive-test ec-archive-test --yes-i-really-really-mean-it
ceph config set mon mon_allow_pool_delete false
```

15. RGW on ceph-03

- On ceph-01

```bash
cat > ~/specs/rgw.yaml <<'SPEC'
---
service_type: rgw
service_id: labstor
placement:
  hosts:
    - ceph-03
spec:
  rgw_frontend_port: 8080
SPEC

ceph orch apply -i ~/specs/rgw.yaml
ceph orch ps --daemon-type rgw
```

16. Scheduling for snapshot

- On ceph-01

```bash
ceph fs snap-schedule add /volumes/projects 1h --fs labfs
ceph fs snap-schedule add /volumes/projects 1d --fs labfs
ceph fs snap-schedule retention add /volumes/projects h 24 --fs labfs
ceph fs snap-schedule retention add /volumes/projects d 7  --fs labfs
ceph fs snap-schedule activate /volumes/projects --fs labfs
ceph fs snap-schedule status /volumes/projects --fs labfs
```

17. Final Testing. Run on ceph-01

- Cluster status

```bash
ceph -s
ceph health detail
ceph orch host ls
ceph orch ps
ceph orch device ls
```

- MON quorum

```bash
ceph mon stat
ceph quorum_status -f json | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["quorum_names"])'
```

- CRUSH, pool and PG

```bash
ceph osd tree
ceph osd df
ceph df
ceph osd pool ls detail
ceph osd pool autoscale-status
```

- Cluster networking

```bash
# [ceph-01]
ceph config get osd cluster_network
ceph osd dump | grep '^osd\.'
ceph osd metadata 0 | grep -E 'addr|hostname'

# [ceph-02]
sudo ss -tnp | grep 192.168.20. | head
sudo tcpdump -ni any -c 20 net 192.168.20.0/24
```

- RAM on each daemon

```bash
# [all-ceph]
free -m
cat /proc/pressure/memory 2>/dev/null
dmesg -T | grep -ic 'killed process'   # số lần OOM kill, mong đợi 0

# [ceph-01]
ceph orch ps                      # cột MEM USE
```

- Smoke test I/O

  - RADOS:

```bash
# [ceph-01]
rados bench -p rbd-services 10 write --no-cleanup -b 4M -t 8
rados bench -p rbd-services 10 seq -t 8
rados -p rbd-services cleanup
```

  - RBD:

```bash
# [ceph-01]
rbd create --size 1G rbd-services/smoke
rbd info rbd-services/smoke
rbd rm rbd-services/smoke
```

  - CephFS: real mount from ops-01

```bash
# [ops-01] -- thêm repo Ceph trước, archive Ubuntu chỉ có Squid 19.x
CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://download.ceph.com/keys/release.asc \
  | sudo gpg --dearmor -o /etc/apt/keyrings/ceph.gpg
sudo chmod 0644 /etc/apt/keyrings/ceph.gpg
echo "deb [signed-by=/etc/apt/keyrings/ceph.gpg] https://download.ceph.com/debian-tentacle/ ${CODENAME} main" \
  | sudo tee /etc/apt/sources.list.d/ceph.list
sudo apt-get update
sudo apt-get install -y ceph-common

sudo install -d -m 755 /etc/ceph
for f in ceph.conf ceph.client.admin.keyring; do
  ssh -i ~/.ssh/ansible-key vagrant@192.168.10.11 "sudo cat /etc/ceph/$f" \
    | sudo tee "/etc/ceph/$f" > /dev/null
done
sudo chmod 600 /etc/ceph/ceph.client.admin.keyring

sudo mkdir -p /mnt/labfs
sudo mount -t ceph admin@.labfs=/ /mnt/labfs
# nếu ceph-common của Ubuntu quá cũ cho cú pháp trên:
#   sudo mount -t ceph 192.168.10.11:6789:/ /mnt/labfs \
#     -o name=admin,secretfile=/etc/ceph/admin.secret
#   (tạo secretfile trước: sudo ceph auth get-key client.admin | sudo tee /etc/ceph/admin.secret)

sudo dd if=/dev/urandom of=/mnt/labfs/smoke.bin bs=1M count=64 oflag=direct
sha256sum /mnt/labfs/smoke.bin
sudo umount /mnt/labfs && sudo mount -t ceph admin@.labfs=/ /mnt/labfs
sha256sum /mnt/labfs/smoke.bin         # phải khớp checksum ở trên
sudo rm /mnt/labfs/smoke.bin && sudo umount /mnt/labfs
```

  - RGW:

```bash
# [ops-01]
curl -s http://192.168.10.13:8080 | head -c 200; echo
```

- Prometheus endpoint

```bash
# [ops-01]
curl -s http://192.168.10.11:9283/metrics | grep -c '^ceph_'
curl -s http://192.168.10.11:9283/metrics | grep '^ceph_health_status'
```