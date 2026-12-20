terraform {
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "0.267.0"
    }
  }
}

variable "ssh_ip" {
  description = "Внешний IPv4 для SSH без маски"
  type        = string

  validation {
    condition     = can(cidrnetmask("${var.ssh_ip}/32"))
    error_message = "Ожидается IPv4-адрес без маски."
  }
}

variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/iac_yc.pub"

  validation {
    condition     = can(regex("^(ssh-|ecdsa-)[^ ]+ [A-Za-z0-9+/=]+", file(pathexpand(var.ssh_public_key_path))))
    error_message = "Нужен файл открытого ключа OpenSSH."
  }
}

locals {
  ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))

  nodes = {
    control-plane = {
      zone   = "ru-central1-a"
      cidr   = "192.168.50.0/24"
      cores  = 2
      memory = 4
      disk   = { type = "network-ssd", size = 10 }
    }
    worker = {
      zone   = "ru-central1-d"
      cidr   = "192.168.51.0/24"
      cores  = 4
      memory = 4
      disk   = { type = "network-hdd", size = 20 }
    }
  }
}

data "yandex_compute_image" "debian" {
  family = "debian-12"
}

resource "yandex_vpc_network" "cluster" {
  name = "iac-network"
}

resource "yandex_vpc_subnet" "cluster" {
  for_each = local.nodes

  name           = "iac-${each.key}"
  network_id     = yandex_vpc_network.cluster.id
  zone           = each.value.zone
  v4_cidr_blocks = [each.value.cidr]
}

resource "yandex_vpc_security_group" "cluster" {
  name       = "iac-cluster"
  network_id = yandex_vpc_network.cluster.id

  ingress {
    protocol       = "TCP"
    port           = 22
    v4_cidr_blocks = ["${var.ssh_ip}/32"]
  }

  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
    from_port         = 0
    to_port           = 65535
  }

  egress {
    protocol       = "ANY"
    from_port      = 0
    to_port        = 65535
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_compute_instance" "node" {
  for_each = local.nodes

  name                      = each.key
  hostname                  = each.key
  zone                      = each.value.zone
  platform_id               = "standard-v3"
  allow_stopping_for_update = true

  resources {
    cores         = each.value.cores
    memory        = each.value.memory
    core_fraction = 20
  }

  boot_disk {
    auto_delete = true
    initialize_params {
      image_id = data.yandex_compute_image.debian.id
      type     = each.value.disk.type
      size     = each.value.disk.size
    }
  }

  network_interface {
    subnet_id          = yandex_vpc_subnet.cluster[each.key].id
    nat                = true
    security_group_ids = [yandex_vpc_security_group.cluster.id]
  }

  metadata = {
    ssh-keys = "debian:${local.ssh_public_key}"
  }

  lifecycle {
    ignore_changes = [
      boot_disk[0].initialize_params[0].image_id,
      metadata["serial-port-enable"]
    ]
  }
}

output "public_ips" {
  value = { for name, node in yandex_compute_instance.node : name => node.network_interface[0].nat_ip_address }
}

output "private_ips" {
  value = { for name, node in yandex_compute_instance.node : name => node.network_interface[0].ip_address }
}
