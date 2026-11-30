# -*- mode: ruby -*-
# vi: set ft=ruby :

require "yaml"

UBUNTU_BOX            = "bento/ubuntu-24.04"
UBUNTU_BOX_VERSION    = "202510.26.0"
ROCKY_BOX             = "bento/rockylinux-9"
ROCKY_BOX_VERSION     = "202510.26.0"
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

NM_CONN_DIR           = "/etc/NetworkManager/system-connections"

ZONES = [
  { name: "public",  subnet: "192.168.10.0/24", mtu: 1500 },
  { name: "cluster", subnet: "192.168.20.0/24", mtu: 9000 },
]

NODES = [
  { name: "ceph-01", os: :rocky, mem: 3072, cpus: 2,
    ips: ["192.168.10.11", "192.168.20.11"],
    disks: [{ name: "osd", size: "25GB" }] },

  { name: "ceph-02", os: :rocky, mem: 3072, cpus: 2,
    ips: ["192.168.10.12", "192.168.20.12"],
    disks: [{ name: "osd", size: "25GB" }] },

  { name: "ceph-03", os: :rocky, mem: 2048, cpus: 2,
    ips: ["192.168.10.13", "192.168.20.13"],
    disks: [{ name: "osd", size: "25GB" }] },

  { name: "ops-01", os: :ubuntu, mem: 2048, cpus: 2,
    ips: ["192.168.10.20"],
    disks: [{ name: "backup", size: "15GB" }] },

  { name: "client-01", os: :ubuntu, mem: 512, cpus: 1,
    ips: ["192.168.10.21"] },

  { name: "client-02", os: :ubuntu, mem: 512, cpus: 1,
    ips: ["192.168.10.22"] },
]

# def lab_disk_path(node_name, disk_name)
#   File.join(DISK_DIR, "#{node_name}-#{disk_name}.vmdk")
# end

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

def get_box_type(node)
  node[:os] == :rocky ? ROCKY_BOX : UBUNTU_BOX
end

def get_box_version(node)
  node[:os] == :rocky ? ROCKY_BOX_VERSION : UBUNTU_BOX_VERSION
end

def get_netplan_template(ips)
  ethernets = {}
  ips.each_with_index do |ip, i|
    ethernets["lab#{i}"] = {
      "match"     => { "macaddress" => get_mac_address(ip, i) },
      "dhcp4"     => false,
      "dhcp6"     => false,
      "addresses" => ["#{ip}/#{IPV4_CIDR}"],
      "mtu"       => get_zone_by_ip(ip)[:mtu],
    }
  end
  { "network" => { "version" => 2, "ethernets" => ethernets } }.to_yaml
end

def nmconnections_config(ips)
  ips.each_with_index.map do |ip, i|
    <<~INI
      [connection]
      id=lab#{i}
      type=ethernet
      autoconnect=true
      autoconnect-priority=10

      [ethernet]
      mac-address=#{get_mac_address(ip, i)}
      mtu=#{get_zone_by_ip(ip)[:mtu]}

      [ipv4]
      method=manual
      address1=#{ip}/#{IPV4_CIDR}
      never-default=true
      may-fail=false

      [ipv6]
      method=disabled
    INI
  end
end

Vagrant.configure("2") do |config|
  config.vm.synced_folder ".", "/vagrant", disabled: true

  NODES.each do |node|
    config.vm.define node[:name] do |m|
      m.vm.box = get_box_type(node)
      version  = get_box_version(node)
      m.vm.box_version = version if version
      m.vm.hostname = node[:name]

      node[:ips].each_with_index do |ip, i|
        m.vm.network "private_network",
          ip:          ip,
          netmask:     NETMASK,
          adapter:     i + 1,
          mac:         get_mac_address(ip, i).delete(":"),
          auto_config: false
      end

      # Create the backing .vmdk on the host before the VM boots, and reclaim it on
      # destroy so `vagrant destroy && vagrant up` is a genuinely clean rebuild (A1).
      # (node[:disks] || []).each do |disk|
      #   path = lab_disk_path(node[:name], disk[:name])

      #   m.trigger.before :up do |t|
      #     t.name = "create disk #{disk[:name]}"
      #     t.ruby do |_env, _machine|
      #       next if File.exist?(path)
      #       require "fileutils"
      #       FileUtils.mkdir_p(DISK_DIR)
      #       # -t 0 = single growable file, so a 25 GB disk only costs what it uses
      #       system(VDISKMANAGER, "-c", "-s", disk[:size], "-a", "lsilogic", "-t", "0", path) ||
      #         raise("vmware-vdiskmanager failed to create #{path}")
      #     end
      #   end

      #   m.trigger.after :destroy do |t|
      #     t.name = "remove disk #{disk[:name]}"
      #     t.ruby do |_env, _machine|
      #       Dir.glob("#{path.sub(/\.vmdk\z/, '')}*.vmdk").each { |f| File.delete(f) }
      #     end
      #   end
      # end

      m.vm.provider PROVIDER do |v|
        v.vmx["displayName"]          = node[:name]
        v.vmx["memsize"]              = node[:mem].to_s
        v.vmx["numvcpus"]             = node[:cpus].to_s
        v.vmx["cpuid.coresPerSocket"] = "1"

        # Attach the extra disks created by the trigger above. independent-persistent
        # keeps them out of VM snapshots: a `make revert` restores the OS, not OSD data.
        # (node[:disks] || []).each_with_index do |disk, i|
        #   unit = DISK_FIRST_UNIT + i
        #   dev  = "#{DISK_CONTROLLER}:#{unit}"
        #   v.vmx["#{dev}.present"]    = "TRUE"
        #   v.vmx["#{dev}.deviceType"] = "disk"
        #   v.vmx["#{dev}.fileName"]   = lab_disk_path(node[:name], disk[:name]).tr("\\", "/")
        #   v.vmx["#{dev}.mode"]       = "independent-persistent"
        # end

        v.gui          = false
        v.linked_clone = true
      end

      macs = node[:ips].each_with_index.map { |ip, i| get_mac_address(ip, i) }.join(" ")

      if node[:os] == :rocky
        nm_payload = nmconnections_config(node[:ips]).each_with_index.map do |ini, i|
          "lab#{i}.nmconnection #{[ini].pack('m0')}"
        end.join("\n")

        m.vm.provision "shell", name: "network", inline: <<~SHELL
          set -eu

          for path in /sys/class/net/*; do
            [ -e "$path/address" ] || continue
            addr=$(cat "$path/address")
            case " #{macs} " in
              *" $addr "*)
                dev=$(basename "$path")
                nmcli -t -f NAME,DEVICE connection show \
                  | awk -F: -v d="$dev" '$2 == d { print $1 }' \
                  | while IFS= read -r conn; do
                      nmcli connection delete "$conn" >/dev/null 2>&1 || true
                    done
                ;;
            esac
          done

          printf '%s\\n' '#{nm_payload}' | while read -r name b64; do
            printf '%s' "$b64" | base64 -d > "#{NM_CONN_DIR}/$name"
            chown root:root "#{NM_CONN_DIR}/$name"
            chmod 600 "#{NM_CONN_DIR}/$name"
          done

          restorecon -F "#{NM_CONN_DIR}" 2>/dev/null || true

          nmcli connection reload
          printf '%s\\n' '#{nm_payload}' | while read -r name _; do
            nmcli connection up "${name%.nmconnection}" >/dev/null
          done
        SHELL
      else
        netplan_b64 = [get_netplan_template(node[:ips])].pack("m0")

        m.vm.provision "shell", name: "network", inline: <<~SHELL
          set -eu

          rm -f /etc/netplan/50-vagrant.yaml
          printf '%s' '#{netplan_b64}' | base64 -d > "/etc/netplan/60-vagrant.yaml"
          chmod 600 /etc/netplan/60-vagrant.yaml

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
