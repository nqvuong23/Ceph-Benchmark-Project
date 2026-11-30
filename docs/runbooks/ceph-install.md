# Cài đặt và cấu hình Ceph Tentacle trên ceph-01..03

Quy trình làm tay, chạy một lần để hiểu từng bước và lấy số liệu "before" cho
A1. Sau khi chạy xong và test đạt, toàn bộ phần này sẽ được chuyển thành ba role
Ansible: `cephadm_bootstrap`, `ceph_cluster`, `ceph_pools`.

| Hạng mục | Giá trị |
|---|---|
| Ceph | Tentacle 20.2.x (`rpm-tentacle/el9`, bản mới nhất khi viết: 20.2.4) |
| OS | Rocky Linux 9 trên cả 3 node |
| Container runtime | podman (cephadm yêu cầu >= 2.0.2) |
| Bootstrap node | ceph-01 (192.168.10.11), là node duy nhất có label `_admin` |
| Public network | 192.168.10.0/24, MTU 1500 |
| Cluster network | 192.168.20.0/24, MTU 9000 |
| OSD | 1 disk raw 25 GB mỗi node (`/dev/sdb`), BlueStore |

Ký hiệu: `[ceph-01]` = chạy trên ceph-01, `[all-ceph]` = chạy trên cả ba node,
`[ops-01]` = chạy trên ops-01.

---

## 0. Điều kiện trước khi bắt đầu

Phải xong hết, không bỏ qua bước nào:

1. **Ansible baseline đã chạy sạch** — `cd ansible && ansible-playbook site.yml`
   không còn lỗi, bảng trạng thái cuối run không có `WARN` ở cột `time`,
   `source` và `jumbo`. Ceph đặc biệt nhạy với lệch đồng hồ và với `/etc/hosts`
   không khớp hostname.

2. **Mỗi node ceph có disk thứ hai 25 GB còn trống.** Trigger tạo `.vmdk` trong
   `Vagrantfile` đang bị comment, nên mặc định **chưa có** — role `verify` sẽ
   cảnh báo. Thêm tay trong VMware Workstation: VM Settings → Add → Hard Disk →
   SCSI → 25 GB → *Store virtual disk as a single file*, rồi đặt disk mode là
   **Independent / Persistent** để snapshot VM không chụp dữ liệu OSD (`make
   revert` phục hồi OS, không phục hồi OSD — đúng thiết kế).

3. **Ceph node ra được Internet** để pull container image. Đường ra là adapter
   NAT mặc định của Vagrant (`eth0`), không phải hai adapter lab.

Kiểm tra nhanh trên từng node:

```bash
# [all-ceph]
lsblk -d -o NAME,SIZE,TYPE             # chờ thấy sda 20G + sdb 25G
getenforce                             # Enforcing — giữ nguyên, không tắt
systemctl is-active chronyd            # active
chronyc tracking | head -3             # Reference ID phải là 192.168.10.20
hostname                               # đúng ceph-0X, không có domain
ping -c2 -M do -s 8972 192.168.20.12   # jumbo frame qua cluster network
getent hosts download.ceph.com         # có đường ra Internet
```

### Tắt firewalld tạm thời

Dự án chưa có role `firewall`, và bento Rocky 9 bật `firewalld` sẵn — để nguyên
thì MON/OSD/MDS không nói chuyện được với nhau và cluster treo ở `HEALTH_WARN`
rất khó đoán nguyên nhân.

```bash
# [all-ceph]
sudo systemctl disable --now firewalld
systemctl is-enabled firewalld || echo "firewalld: off"
```

Đây là nợ kỹ thuật có chủ ý: ghi một dòng vào `docs/troubleshooting-log.md` và
đóng lại bằng role `firewall` (port allowlist trong `group_vars/all.yml`) trước
khi chạy A8.

### Gói phụ thuộc

```bash
# [all-ceph]
sudo dnf install -y podman lvm2 python3 chrony
podman --version                       # >= 2.0.2
python3 --version                      # >= 3.8 cho Tentacle
```

---

## 1. Cài cephadm trên ceph-01

Chỉ cần trên node bootstrap.

```bash
# [ceph-01]
CEPH_RELEASE=tentacle
curl --silent --remote-name --location \
  "https://download.ceph.com/rpm-${CEPH_RELEASE}/el9/noarch/cephadm"
chmod +x cephadm

sudo ./cephadm add-repo --release "${CEPH_RELEASE}"
sudo ./cephadm install
which cephadm                          # /usr/sbin/cephadm

# ceph CLI trên host, để không phải vào `cephadm shell` mỗi lần
sudo cephadm install ceph-common
ceph -v                                # ceph version 20.2.x tentacle
```

Không có gói `cephadm` trong repo Rocky 9 — tài liệu Ceph chỉ liệt kê đường
distro-package cho Ubuntu, CentOS Stream, Fedora và SUSE. Với Rocky thì
`add-repo` + `install` như trên là đường chính thức. Hai cách (tải script vs.
gói distro) loại trừ nhau, đừng trộn.

---

## 2. Bootstrap cluster

```bash
# [ceph-01]
sudo cephadm bootstrap \
  --mon-ip 192.168.10.11 \
  --cluster-network 192.168.20.0/24 \
  --skip-monitoring-stack \
  --skip-dashboard \
  --log-to-file
```

Vì sao từng cờ:

- `--mon-ip` — IP public của MON đầu tiên. Bắt buộc.
- `--cluster-network` — tách traffic replication/recovery sang 192.168.20.0/24.
  Đặt ngay ở bootstrap, trước khi có OSD, để không phải restart OSD sau.
- `--skip-monitoring-stack` — Prometheus/Grafana/Alertmanager nằm **ngoài**
  cluster, trên ops-01. Để cephadm tự dựng là vừa trùng lặp vừa ăn RAM trong
  ngân sách 10.5 GB.
- `--skip-dashboard` — cũng để tiết kiệm RAM; thao tác đi qua `labstor` CLI.
- `--log-to-file` — có log để dán vào `docs/troubleshooting-log.md` khi lỗi.

Trang install của docs.ceph.com không liệt kê hai cờ `--skip-*`, nên xác nhận
lại bằng `cephadm bootstrap -h` trên bản bạn vừa tải trước khi chạy.

Bootstrap làm những việc sau — nắm để hiểu tại sao các bước sau hoạt động được:
dựng MON + MGR trên ceph-01; sinh SSH key và thêm vào `authorized_keys` của
`root`; ghi `/etc/ceph/ceph.pub`, `/etc/ceph/ceph.conf` và
`/etc/ceph/ceph.client.admin.keyring`; gắn label `_admin` cho ceph-01.

```bash
# [ceph-01]
sudo ceph -s          # 1 mon, 1 mgr, 0 osd — HEALTH_WARN ở bước này là bình thường
sudo ceph fsid
```

Keyring là 0600 của root nên mọi lệnh `ceph` đều cần `sudo`. Nếu thấy bất tiện:
`sudo -i` rồi làm tiếp trong shell root.

---

## 3. Cấu hình giới hạn RAM — làm TRƯỚC khi tạo OSD

Thứ tự quan trọng: đặt `osd_memory_target` sau khi OSD đã chạy thì phải restart
OSD, đặt trước thì OSD sinh ra đã đúng ngân sách.

```bash
# [ceph-01]
sudo ceph config set global public_network  192.168.10.0/24
sudo ceph config set global cluster_network 192.168.20.0/24

sudo ceph config set global osd_memory_target_autotune false
sudo ceph config set osd    osd_memory_target      1073741824   # 1 GiB
sudo ceph config set mds    mds_cache_memory_limit 268435456    # 256 MiB

sudo ceph config dump
```

Autotune phải tắt: nó chia RAM của máy cho các OSD và sẽ xin nhiều hơn 1 GiB,
trong khi ceph-03 chỉ có 2 GB cho cả MON + OSD + RGW.

### Bật mgr module

```bash
# [ceph-01]
sudo ceph mgr module enable prometheus       # metrics L2, ops-01 scrape :9283
sudo ceph mgr module enable snap_schedule    # snapshot CephFS theo giờ/ngày
sudo ceph mgr module ls | grep -E "prometheus|snap_schedule|orchestrator"
```

---

## 4. Thêm ceph-02 và ceph-03 vào cluster

cephadm điều khiển node khác bằng SSH vào `root` với key của chính nó, nên phải
đưa `/etc/ceph/ceph.pub` vào `/root/.ssh/authorized_keys` của hai node kia.

Tài liệu Ceph hướng dẫn `ssh-copy-id -f -i /etc/ceph/ceph.pub root@ceph-02`,
nhưng **cách đó không chạy trong lab này**: box bento không cho login `root`
bằng password. Thay vào đó đẩy key qua user `vagrant` (có sudo không cần
password) từ ops-01 — nơi duy nhất giữ private key của Ansible.

```bash
# [ops-01]
KEY=~/.ssh/ansible-key

ssh -i "$KEY" -o StrictHostKeyChecking=accept-new vagrant@192.168.10.11 \
  'sudo cat /etc/ceph/ceph.pub' > /tmp/ceph.pub
test -s /tmp/ceph.pub && head -c 40 /tmp/ceph.pub && echo

for ip in 192.168.10.12 192.168.10.13; do
  scp -i "$KEY" -o StrictHostKeyChecking=accept-new \
    /tmp/ceph.pub "vagrant@$ip:/tmp/ceph.pub"
  ssh -i "$KEY" "vagrant@$ip" 'sudo bash -s' <<'REMOTE'
set -euo pipefail
install -d -m 700 /root/.ssh
touch /root/.ssh/authorized_keys
grep -qF -f /tmp/ceph.pub /root/.ssh/authorized_keys \
  || cat /tmp/ceph.pub >> /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
restorecon -R /root/.ssh
rm -f /tmp/ceph.pub
REMOTE
done
rm -f /tmp/ceph.pub
```

`restorecon` là bắt buộc trên Rocky: file key ghi bằng tay không có context
`ssh_home_t`, sshd sẽ từ chối mà không báo gì hữu ích ở phía client — đúng cái
bẫy mà `vagrant-provision/bootstrap.sh` đã xử lý cho user `vagrant`.

Đăng ký host. Luôn truyền IP tường minh — không có IP thì cephadm phải nhờ DNS,
còn lab này chỉ có `/etc/hosts`. Tên host phải khớp đúng output của `hostname`
trên máy đó, và dùng tên ngắn.

```bash
# [ceph-01]
sudo ceph orch host add ceph-02 192.168.10.12 --labels mon,mgr,mds,osd
sudo ceph orch host add ceph-03 192.168.10.13 --labels mon,osd,rgw

for l in mon mgr mds osd; do sudo ceph orch host label add ceph-01 "$l"; done

sudo ceph orch host ls                 # 3 host, ceph-01 có thêm _admin
```

**Chỉ ceph-01 có `_admin`** — tức `ceph.conf` + `client.admin.keyring` chỉ được
phân phối tới đó (và tới ops-01 bằng tay, cho `labstor` CLI). Tài liệu Ceph
khuyên gắn `_admin` cho ít nhất hai host để còn đường vào khi mất node; dự án cố
ý không làm vậy vì nguyên tắc least-privilege. Hệ quả cần nhớ: khi ceph-01 chết
(D3 worst case), chạy lệnh `ceph` từ **ops-01**, không phải từ ceph-02. Ghi hệ
quả này vào ADR.

---

## 5. Apply service specs

Khai báo dạng file để sau này copy thẳng vào `roles/ceph_cluster/files/specs/`.

```bash
# [ceph-01]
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
      - /dev/sdb
  objectstore: bluestore
SPEC

sudo ceph orch apply -i ~/specs/cluster.yaml
```

Dùng `paths:` thay cho `all-available-devices` là có chủ ý: spec tường minh thì
không bao giờ có chuyện cephadm "ăn" mất một disk vừa cắm thêm cho việc khác.

MGR chỉ 2 bản (ceph-01 active, ceph-02 standby) vì ceph-03 còn phải gánh RGW
trong 2 GB RAM.

Theo dõi đến khi đủ 3 MON và 3 OSD:

```bash
# [ceph-01]
watch -n5 'sudo ceph -s; sudo ceph orch ps --refresh'
sudo ceph orch device ls               # cả 3 /dev/sdb chuyển sang Available=No
sudo ceph osd tree                     # 3 host, mỗi host 1 osd, up/in
```

---

## 6. CephFS, pool và subvolume

### CephFS `labfs`

```bash
# [ceph-01]
sudo ceph fs volume create labfs
```

Lệnh này tạo luôn hai pool `cephfs.labfs.meta`, `cephfs.labfs.data` và tự đặt
MDS ở đâu đó. Ghim lại đúng ceph-01 + ceph-02 bằng spec:

```bash
# [ceph-01]
cat > ~/specs/mds.yaml <<'SPEC'
---
service_type: mds
service_id: labfs
placement:
  hosts:
    - ceph-01
    - ceph-02
SPEC

sudo ceph orch apply -i ~/specs/mds.yaml
sudo ceph fs status labfs              # 1 active + 1 standby
```

Giữ `max_mds = 1` (mặc định): 1 active trên ceph-01, 1 standby trên ceph-02 —
đúng cấu hình mà kịch bản D10 (MDS active chết) cần để đo failover.

### Pool RBD

```bash
# [ceph-01]
sudo ceph osd pool create rbd-services
sudo rbd pool init rbd-services
```

### Ép size/min_size và kiểm tra failure domain

Mặc định đã là 3/2 nhưng đặt tường minh để không phụ thuộc default của bản build:

```bash
# [ceph-01]
for p in cephfs.labfs.meta cephfs.labfs.data rbd-services; do
  sudo ceph osd pool set "$p" size 3
  sudo ceph osd pool set "$p" min_size 2
done

sudo ceph osd pool ls detail
sudo ceph osd crush rule dump replicated_rule | grep -A3 chooseleaf   # type: host
```

`failure domain = host` là điều kiện để mất 1 node mà không mất dữ liệu (A3):
với 3 host và size 3, mỗi host giữ đúng 1 bản copy.

### Subvolume group và subvolume

```bash
# [ceph-01]
sudo ceph fs subvolumegroup create labfs projects
sudo ceph fs subvolumegroup create labfs shared

sudo ceph fs subvolume create labfs reference --group_name shared --size 5368709120
sudo ceph fs subvolume create labfs scratch --size 5368709120

sudo ceph fs subvolume getpath labfs reference --group_name shared
sudo ceph fs subvolume getpath labfs scratch
sudo ceph fs subvolumegroup ls labfs
```

Một chỗ lệch với bảng thiết kế trong `CLAUDE.md` cần biết trước: đường dẫn thật
của subvolume là `/volumes/<group>/<subvol>/<uuid>`, nên `scratch` nằm ở
`/volumes/_nogroup/scratch/<uuid>` chứ không phải `/volumes/scratch/`. Luôn lấy
đường dẫn bằng `subvolume getpath` thay vì hardcode — client mount, cleanup
timer và `labstor-usage-exporter` đều phải đi qua lệnh này. Nếu muốn đúng y bảng
thiết kế thì tạo thêm subvolumegroup `scratch`; chọn hướng nào cũng được, nhưng
ghi vào ADR.

### Pool EC dùng cho thí nghiệm

```bash
# [ceph-01]
sudo ceph osd erasure-code-profile set ec-2-1 k=2 m=1 crush-failure-domain=host
sudo ceph osd pool create ec-archive-test erasure ec-2-1
sudo ceph osd pool set ec-archive-test min_size 3
sudo ceph osd pool application enable ec-archive-test rgw
sudo ceph osd erasure-code-profile get ec-2-1
```

Pool này **làm PG inactive khi mất 1 host** (k=2, m=1, min_size=3 trên đúng 3
host) — đó chính là thứ D8 muốn đo, không phải lỗi cấu hình. Xóa sau khi xong
D8 và C4:

```bash
sudo ceph config set mon mon_allow_pool_delete true
sudo ceph osd pool delete ec-archive-test ec-archive-test --yes-i-really-really-mean-it
sudo ceph config set mon mon_allow_pool_delete false
```

### RGW trên ceph-03

```bash
# [ceph-01]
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

sudo ceph orch apply -i ~/specs/rgw.yaml
sudo ceph orch ps --daemon-type rgw
```

Chưa có TLS ở bước này — HTTPS bằng CA nội bộ thuộc phần Security, làm sau.

### Snapshot theo lịch

```bash
# [ceph-01]
sudo ceph fs snap-schedule add /volumes/projects 1h --fs labfs
sudo ceph fs snap-schedule add /volumes/projects 1d --fs labfs
sudo ceph fs snap-schedule retention add /volumes/projects h 24 --fs labfs
sudo ceph fs snap-schedule retention add /volumes/projects d 7  --fs labfs
sudo ceph fs snap-schedule activate /volumes/projects --fs labfs
sudo ceph fs snap-schedule status /volumes/projects --fs labfs
```

Đây là layer 1 của chiến lược backup (RPO 1 giờ). Replication không phải
backup — layer 3 (restic sang disk riêng của ops-01) vẫn bắt buộc.

---

## 7. Test sau khi cài

Chạy hết mục này rồi mới coi là xong. Mỗi lệnh có kết quả **mong đợi** cụ thể —
"không báo lỗi" không phải là tiêu chí đạt.

### 7.1 Trạng thái cluster

```bash
# [ceph-01]
sudo ceph -s
sudo ceph health detail
sudo ceph orch host ls
sudo ceph orch ps
sudo ceph orch device ls
```

| Kiểm tra | Mong đợi |
|---|---|
| `ceph -s` → health | `HEALTH_OK` |
| `ceph -s` → mon | `3 daemons, quorum ceph-01,ceph-02,ceph-03` |
| `ceph -s` → mgr | `ceph-01(active), standbys: ceph-02` |
| `ceph -s` → osd | `3 osds: 3 up, 3 in` |
| `ceph -s` → mds | `1/1 daemons up, 1 standby` |
| `ceph orch ps` | Mọi daemon `running`, không có `error`/`starting` kéo dài |
| `ceph orch device ls` | 3 × `/dev/sdb`, `Available = No` (đã thành OSD) |

Nếu `HEALTH_WARN` vì `1 pool(s) do not have an application enabled` thì gán
application cho pool đó; nếu vì clock skew thì xem mục 8.

### 7.2 MON quorum

```bash
# [ceph-01]
sudo ceph mon stat
sudo ceph quorum_status -f json | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["quorum_names"])'
```

Mong đợi: `['ceph-01', 'ceph-02', 'ceph-03']`. Thiếu một MON là mất khả năng
chịu lỗi 1 node (A3) dù `ceph -s` vẫn có thể `HEALTH_OK`.

### 7.3 CRUSH, pool và PG

```bash
# [ceph-01]
sudo ceph osd tree
sudo ceph osd df
sudo ceph df
sudo ceph osd pool ls detail
sudo ceph osd pool autoscale-status
```

| Kiểm tra | Mong đợi |
|---|---|
| `osd tree` | 3 host, mỗi host đúng 1 OSD, weight ≈ 0.024 (25 GB) |
| `osd pool ls detail` | mọi pool replicated: `size 3 min_size 2` |
| `osd pool ls detail` | `ec-archive-test`: `erasure profile ec-2-1 min_size 3` |
| `osd df` | VAR gần 1.00 — dữ liệu phân bố đều ba OSD |

`autoscale-status` cho giá trị PG mà `pg_autoscaler` tự chọn. **Ghi lại bảng
này** vào `docs/benchmarks/` — thiết kế yêu cầu để autoscaler ở chế độ `on` và
báo cáo con số nó chọn, không phải tự đặt `pg_num`.

### 7.4 Cluster network có thực sự được dùng

Đây là chỗ dễ tưởng là xong mà chưa xong: config đặt rồi nhưng OSD vẫn bind sai
địa chỉ thì toàn bộ so sánh C1 và C2 vô nghĩa.

```bash
# [ceph-01]
sudo ceph config get osd cluster_network
sudo ceph osd dump | grep '^osd\.'
sudo ceph osd metadata 0 | grep -E 'addr|hostname'
```

Mong đợi: mỗi OSD có hai cặp địa chỉ — public `192.168.10.1X` và cluster
`192.168.20.1X`. Nếu cả hai đều là 192.168.10.x thì `cluster_network` chưa có
tác dụng: kiểm tra lại `ceph config dump`, rồi `sudo ceph orch restart osd`.

Xác nhận traffic đi đúng đường trong lúc có tải (chạy song song với 7.6):

```bash
# [ceph-02]
sudo ss -tnp | grep 192.168.20. | head
sudo tcpdump -ni any -c 20 net 192.168.20.0/24
```

### 7.5 RAM từng daemon (A10)

```bash
# [all-ceph]
free -m
cat /proc/pressure/memory 2>/dev/null
dmesg -T | grep -ic 'killed process'   # số lần OOM kill, mong đợi 0

# [ceph-01]
sudo ceph orch ps                      # cột MEM USE
```

| Kiểm tra | Mong đợi |
|---|---|
| OSD RSS | ≲ 1.2 GB mỗi OSD (target 1 GiB + overhead) |
| MDS RSS | ≲ 400 MB (cache limit 256 MiB) |
| Swap dùng | 0 trên cả ba node ceph |
| OOM kill | 0 |

ceph-03 là node cần nhìn kỹ nhất: MON + OSD + RGW trong 2 GB. Nếu swap bắt đầu
có số, đừng tăng RAM ngay — ghi lại rồi xem lại ngân sách, vì đó chính là dữ
liệu cho A10 và D12.

### 7.6 Smoke test I/O

RADOS (cũng là baseline thô cho B1 sau này):

```bash
# [ceph-01]
sudo rados bench -p rbd-services 10 write --no-cleanup -b 4M -t 8
sudo rados bench -p rbd-services 10 seq -t 8
sudo rados -p rbd-services cleanup
```

RBD:

```bash
# [ceph-01]
sudo rbd create --size 1G rbd-services/smoke
sudo rbd info rbd-services/smoke
sudo rbd rm rbd-services/smoke
```

CephFS — mount thật từ ops-01, vì MDS "up" không có nghĩa là client ghi được:

```bash
# [ops-01]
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

Checksum khớp sau khi umount/mount lại mới chứng minh dữ liệu đã nằm trên OSD,
không phải trong page cache của client.

RGW:

```bash
# [ops-01]
curl -s http://192.168.10.13:8080 | head -c 200; echo
```

Mong đợi: XML `ListAllMyBucketsResult` của anonymous user. Nếu connection
refused thì xem RGW daemon và firewalld trên ceph-03.

### 7.7 Prometheus endpoint (chuẩn bị cho monitoring)

```bash
# [ops-01]
curl -s http://192.168.10.11:9283/metrics | grep -c '^ceph_'
curl -s http://192.168.10.11:9283/metrics | grep '^ceph_health_status'
```

Mong đợi: vài trăm metric, `ceph_health_status 0`. Đây là nguồn L2 cho
Prometheus trên ops-01 — chưa scrape ở bước này, chỉ cần chứng minh nó trả dữ
liệu và đi được từ ops-01.

### 7.8 Số liệu cần ghi lại

Điền vào `docs/benchmarks/` và `docs/troubleshooting-log.md` ngay sau khi test,
đừng để sau:

| Số liệu | Dùng cho |
|---|---|
| Thời gian từ lệnh đầu đến `HEALTH_OK` | A1 (mốc "làm tay", để so với `make up`) |
| Số lệnh đã chạy bằng tay | A1 (mục tiêu ≤ 3 sau khi Ansible hóa) |
| `pg_num` autoscaler chọn cho từng pool | Thiết kế Ceph |
| RSS từng daemon + swap | A10 |
| Bandwidth/latency của `rados bench` | Baseline cho B1 |
| Mọi lỗi gặp phải + cách chẩn đoán | `docs/troubleshooting-log.md` |

---

## 8. Troubleshooting

Mỗi lỗi gặp phải đều phải vào `docs/troubleshooting-log.md` theo mẫu: triệu
chứng → cách chẩn đoán → nguyên nhân gốc → cách xử lý.

| Triệu chứng | Nguyên nhân thường gặp | Xử lý |
|---|---|---|
| `ceph orch device ls` báo `/dev/sdb` không Available | Còn partition / LVM / signature cũ | `sudo ceph orch device zap ceph-0X /dev/sdb --force`, hoặc khi chưa có cluster: `sudo wipefs -a /dev/sdb && sudo sgdisk --zap-all /dev/sdb` |
| `/dev/sdb` không tồn tại | Chưa gắn disk (trigger trong `Vagrantfile` đang comment) | Gắn disk trong VMware rồi `sudo udevadm trigger` hoặc reboot. Không dùng loop device để thay thế: số đo B1–B6 sẽ vô nghĩa |
| `ceph orch host add` lỗi SSH | Key chưa vào `/root/.ssh` hoặc thiếu SELinux context | Làm lại mục 4; kiểm tra `sudo ausearch -m avc -ts recent` trên node đích |
| `ceph orch host add` lỗi hostname mismatch | Tên truyền vào khác output `hostname` | Dùng tên ngắn đúng như `hostname`; chạy lại `ansible-playbook site.yml --tags hostname` |
| MON không lên quorum, OSD `down` lác đác | `firewalld` còn chạy | `sudo systemctl disable --now firewalld` trên cả 3 node |
| `HEALTH_WARN clock skew detected` | chrony chưa sync hoặc node lấy nguồn khác ops-01 | `chronyc tracking`, `chronyc sources`; `ansible-playbook site.yml --tags chrony` |
| OSD flapping sau khi có tải recovery | MTU 9000 không đi hết đường cluster | `ping -M do -s 8972` giữa các node; nếu fail thì hạ cluster network về MTU 1500, ghi ADR, và báo C2 là "not measurable" |
| `podman pull` fail / bootstrap treo ở pull image | Không có đường ra Internet hoặc DNS lỗi | `getent hosts quay.io`; kiểm tra adapter NAT `eth0` còn DHCP |
| OSD bị OOM kill | `osd_memory_target` + MON + RGW vượt RAM node | Giảm tải trên ceph-03 trước; ghi lại vì đây là dữ liệu cho A10/D12 |
| Lệnh `ceph` báo permission denied | keyring 0600 của root | Dùng `sudo ceph`, hoặc `sudo -i` |
| SELinux chặn container | Thiếu `container-selinux` | `sudo dnf install -y container-selinux`; **không** `setenforce 0` — xử lý bằng context/boolean rồi ghi ADR |
| Mất 1 OSD, cluster không tự về `HEALTH_OK` | 1 OSD/node + size 3 → không có chỗ để đặt bản copy thứ ba | Đúng như thiết kế (D1): cluster ở `degraded` cho tới khi thay disk |

Thu thập log khi cần mở rộng:

```bash
# [ceph-01]
sudo ceph log last 100
sudo cephadm logs --name osd.0 | tail -50
sudo journalctl -u ceph-$(sudo ceph fsid)@osd.0.service --no-pager | tail -50
```

---

## 9. Xóa và làm lại

Khi cần rebuild sạch mà không muốn `vagrant destroy` cả lab:

```bash
# [ceph-01] lấy fsid trước khi xóa
FSID=$(sudo ceph fsid); echo "$FSID"

# [all-ceph] chạy trên từng node
sudo cephadm rm-cluster --force --zap-osds --fsid "$FSID"
sudo wipefs -a /dev/sdb
```

`--zap-osds` xóa dữ liệu OSD, không có đường quay lại. Vì OSD disk là
*independent-persistent*, snapshot VM **không** chứa dữ liệu OSD — `make revert`
phục hồi OS chứ không phục hồi cluster.

---

## 10. Phần này sẽ thành Ansible như thế nào

Bảng dưới là hợp đồng giữa tài liệu này và code sẽ viết tiếp. Nguyên tắc phân
chia: việc đưa host/cluster về trạng thái mong muốn thì thuộc Ansible; việc xảy
ra tại một thời điểm (bench, drill, backup) thì thuộc Bash/Python.

| Bước ở trên | Role sẽ nhận | Ghi chú khi Ansible hóa |
|---|---|---|
| 0 — firewalld, podman, lvm2 | `baseline`, `firewall` | `firewall` thay chỗ "tắt firewalld" bằng port allowlist trong `group_vars/all.yml` |
| 1–3 — cài cephadm, bootstrap, config RAM, mgr module | `cephadm_bootstrap` | Guard bằng `ceph -s -f json` để lần chạy thứ hai là no-op (A2) |
| 4 — phân phối key, `orch host add` | `cephadm_bootstrap` | `changed_when` lấy từ `ceph orch host ls -f json`, không parse text |
| 5 — service specs | `ceph_cluster` | File spec chuyển vào `roles/ceph_cluster/files/specs/`, apply bằng `ceph orch apply -i` |
| 6 — fs, pool, subvolume, EC, RGW, snap-schedule | `ceph_pools` | `creates:`/`changed_when:` từ output `-f json` của từng lệnh |
| 7 — test | `verify` (mở rộng) + `docs/benchmarks/` | Phần kiểm tra trạng thái chuyển thành assert; phần đo số chuyển vào `bench/` |

Hai thứ phải giữ nguyên khi chuyển sang Ansible, vì chúng là lý do tài liệu này
tồn tại: **thứ tự** (giới hạn RAM đặt trước khi tạo OSD; `cluster_network` đặt
trước khi OSD bind) và **nguồn sự thật duy nhất** (mọi IP, hostname, tên disk
đọc từ `ansible/inventory/hosts.yml`, không hardcode lại trong spec).
