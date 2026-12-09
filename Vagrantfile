# -*- mode: ruby -*-
# vi: set ft=ruby :

require "yaml"

UBUNTU_BOX            = "bento/ubuntu-24.04"
UBUNTU_BOX_VERSION    = "202510.26.0"
PROVIDER              = "vmware_desktop"

BOOTSTRAP_SCRIPT_PATH = "vagrant-provision/bootstrap.sh"
PUBLIC_KEY_PATH       = "vagrant-provision/ansible-key.pub"
PUBLIC_KEY_TMP_PATH   = "/tmp/ansible-key.pub"
PRIVATE_KEY_PATH      = "vagrant-provision/ansible-key"
PRIVATE_KEY_TMP_PATH  = "/tmp/ansible-key"
PRIVATE_KEY_DEST_PATH = "/home/vagrant/.ssh/ansible-key"

NETMASK               = "255.255.255.0"
IPV4_CIDR             = 24
MAC_PREFIX            = "00:50:56"
CONTROL_NAME          = "ops-01"

DISK_CONTROLLER       = "scsi1"

ZONES = [
  { name: "public",  subnet: "192.168.10.0/24", mtu: 1500 },
  { name: "cluster", subnet: "192.168.20.0/24", mtu: 9000 },
]

NODES = [
  { name: "ceph-01", mem: 3072, cpus: 2,
    ips: ["192.168.10.11", "192.168.20.11"],
    disk: { path: ".vm-disk/ceph-01-osd.vmdk", size: "25GB", fs: nil } },

  { name: "ceph-02", mem: 3072, cpus: 2,
    ips: ["192.168.10.12", "192.168.20.12"],
    disk: { path: ".vm-disk/ceph-02-osd.vmdk", size: "25GB", fs: nil } },

  { name: "ceph-03", mem: 2048, cpus: 2,
    ips: ["192.168.10.13", "192.168.20.13"],
    disk: { path: ".vm-disk/ceph-03-osd.vmdk", size: "25GB", fs: nil } },

  { name: "ops-01", mem: 2048, cpus: 2,
    ips: ["192.168.10.20"],
    disk: { path: ".vm-disk/ops-01-backup.vmdk", size: "15GB",
            fs: "ext4", mount: "/srv/backup", label: "labstor-backup" } },

  { name: "client-01", mem: 512, cpus: 1,
    ips: ["192.168.10.21"] },

  { name: "client-02", mem: 512, cpus: 1,
    ips: ["192.168.10.22"] },
]

def get_subnet_by_ip(ip)
  "#{ip.split('.')[0, 3].join('.')}.0/#{IPV4_CIDR}"
end

def get_zone_by_ip(ip)
  zone = ZONES.find { |z| z[:subnet] == get_subnet_by_ip(ip) }
  raise "#{ip} belongs to no zone declared in ZONES" if zone.nil?
  zone
end

def get_zone_index_by_ip(ip)
  ZONES.index(get_zone_by_ip(ip))
end

def get_mac_address(ip, idx)
  format("#{MAC_PREFIX}:%02x:%02x:%02x", idx, get_zone_index_by_ip(ip), ip.split(".").last.to_i)
end

def get_netplan_template(ips)
  ethernets = {}
  ips.each_with_index do |ip, i|
    ethernets["interface#{i}"] = {
      "match"     => { "macaddress" => get_mac_address(ip, i) },
      "dhcp4"     => false,
      "dhcp6"     => false,
      "addresses" => ["#{ip}/#{IPV4_CIDR}"],
      "mtu"       => get_zone_by_ip(ip)[:mtu],
    }
  end
  { "network" => { "version" => 2, "ethernets" => ethernets } }.to_yaml
end

def get_disk_setup_script(disk)
  <<~SHELL
    set -eu

    LABEL="#{disk[:label]}"
    MOUNT="#{disk[:mount]}"
    FSTYPE="#{disk[:fs]}"

    if ! blkid -L "$LABEL" >/dev/null 2>&1; then
      target=""
      for sys in /sys/block/*; do
        name=$(basename "$sys")
        case "$name" in loop*|sr*|ram*|dm-*|zram*|md*|fd*) continue ;; esac
        dev="/dev/$name"
        [ -b "$dev" ] || continue
        # has partitions -> this is the OS disk
        if ls -d "$sys/$name"* >/dev/null 2>&1; then continue; fi
        # already carries a filesystem -> not ours to format
        if blkid "$dev" >/dev/null 2>&1; then continue; fi
        target="$dev"
        break
      done

      if [ -z "$target" ]; then
        echo "[disk] no empty second disk found -- is #{disk[:path]} attached?" >&2
        exit 1
      fi

      echo "[disk] creating $FSTYPE labelled $LABEL on $target"
      mkfs."$FSTYPE" -q -L "$LABEL" "$target"
    fi

    mkdir -p "$MOUNT"
    if ! grep -q "LABEL=$LABEL" /etc/fstab; then
      printf 'LABEL=%s  %s  %s  defaults,nofail  0  2\\n' \\
        "$LABEL" "$MOUNT" "$FSTYPE" >> /etc/fstab
    fi
    mountpoint -q "$MOUNT" || mount "$MOUNT"
    df -h "$MOUNT" | tail -1
  SHELL
end

Vagrant.configure("2") do |config|
  config.vm.synced_folder ".", "/vagrant", disabled: true
  config.vm.box = UBUNTU_BOX
  config.vm.box_version = UBUNTU_BOX_VERSION

  NODES.each do |node|
    config.vm.define node[:name] do |m|
      m.vm.hostname = node[:name]

      node[:ips].each_with_index do |ip, i|
        m.vm.network "private_network",
          ip:          ip,
          netmask:     NETMASK,
          adapter:     i + 1,
          mac:         get_mac_address(ip, i).delete(":"),
          auto_config: false
      end

      m.vm.provider PROVIDER do |v|
        v.vmx["displayName"]          = node[:name]
        v.vmx["memsize"]              = node[:mem].to_s
        v.vmx["numvcpus"]             = node[:cpus].to_s
        v.vmx["cpuid.coresPerSocket"] = "2"

        if node[:disk]
          disk_path = File.expand_path(node[:disk][:path], __dir__).tr("\\", "/")
          v.vmx["#{DISK_CONTROLLER}.present"]       = "TRUE"
          v.vmx["#{DISK_CONTROLLER}.virtualDev"]    = "lsilogic"
          v.vmx["#{DISK_CONTROLLER}:0.present"]     = "TRUE"
          v.vmx["#{DISK_CONTROLLER}:0.deviceType"]  = "disk"
          v.vmx["#{DISK_CONTROLLER}:0.fileName"]    = disk_path
        end

        v.gui          = false
        v.linked_clone = true
      end

      macs = node[:ips].each_with_index.map { |ip, i| get_mac_address(ip, i) }.join(" ")
      netplan_b64 = [get_netplan_template(node[:ips])].pack("m0")

      m.vm.provision "shell", name: "network", inline: <<~SHELL
        set -eu

        # rm -f /etc/netplan/50-vagrant.yaml
        printf '%s' '#{netplan_b64}' | base64 -d > "/etc/netplan/88-vagrant.yaml"
        chmod 600 /etc/netplan/88-vagrant.yaml

        for path in /sys/class/net/*; do
          [ -e "$path/address" ] || continue
          addr=$(cat "$path/address")
          case " #{macs} " in
            *" $addr "*) ip link set "$(basename "$path")" down ;;
          esac
        done

        netplan apply
        sleep 2
      SHELL

      if node[:disk] && node[:disk][:fs]
        m.vm.provision "shell",
          name:   "disk",
          inline: get_disk_setup_script(node[:disk])
      end

      m.vm.provision "file",
        source:      PUBLIC_KEY_PATH,
        destination: PUBLIC_KEY_TMP_PATH

      m.vm.provision "shell", name: "bootstrap", path: BOOTSTRAP_SCRIPT_PATH

      if node[:name] == CONTROL_NAME
        m.vm.provision "file",
          source:      PRIVATE_KEY_PATH,
          destination: PRIVATE_KEY_TMP_PATH

        m.vm.provision "shell", name: "ansible-key", inline: <<~SHELL
          set -eu

          install -m 600 -o vagrant -g vagrant "#{PRIVATE_KEY_TMP_PATH}" "#{PRIVATE_KEY_DEST_PATH}"
          rm -f "#{PRIVATE_KEY_TMP_PATH}"
        SHELL
      end
    end
  end
end
