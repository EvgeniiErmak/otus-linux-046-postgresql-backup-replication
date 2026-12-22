# -*- mode: ruby -*-
# vi: set ft=ruby :

Vagrant.configure("2") do |config|
  config.vm.box = "bento/ubuntu-24.04"
  config.vm.box_version = "202510.26.0"
  config.vm.box_check_update = false

  config.vm.boot_timeout = 600
  config.vm.synced_folder ".", "/vagrant", disabled: true

  nodes = {
    "node1" => {
      ip: "192.168.56.141",
      ssh_port: 24641
    },
    "node2" => {
      ip: "192.168.56.142",
      ssh_port: 24642
    },
    "node3" => {
      ip: "192.168.56.143",
      ssh_port: 24643
    },
    "barman" => {
      ip: "192.168.56.144",
      ssh_port: 24644
    }
  }

  nodes.each do |name, node|
    config.vm.define name do |machine|
      machine.vm.hostname = name

      machine.vm.network "private_network",
        ip: node[:ip],
        netmask: "255.255.255.0",
        virtualbox__intnet: "otus-pg046"

      machine.vm.network "forwarded_port",
        guest: 22,
        host: node[:ssh_port],
        host_ip: "127.0.0.1",
        id: "ssh",
        auto_correct: false

      machine.vm.provider "virtualbox" do |vb|
        vb.name = "otus-pg046-#{name}"
        vb.memory = 4096
        vb.cpus = 4
        vb.gui = false
      end
    end
  end
end
