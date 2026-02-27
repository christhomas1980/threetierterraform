terraform {
  required_version = ">= 1.5.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}

provider "azurerm" {
  features {}
}

########################################
# Variables
########################################
variable "admin_username" {
  description = "Admin username for Linux VMs"
  type        = string
  default     = "azureadmin"
}

# Keeping this for flexibility, but not used now that we read from file().
# You can safely delete this variable if you prefer.
variable "ssh_public_key" {
  description = "SSH public key for VM admin"
  type        = string
  # default = "ssh-rsa AAAA..."
}

variable "web_vm_size" { default = "Standard_B2s" }
variable "app_vm_size" { default = "Standard_B2s" }
variable "db_vm_size" { default = "Standard_B2s" }

########################################
# Resource Group
########################################
resource "azurerm_resource_group" "rg" {
  name     = "rg-3tier-demo"
  location = "eastus"
}

########################################
# Virtual Network & Subnets
########################################
resource "azurerm_virtual_network" "vnet" {
  name                = "vnet-3tier-demo"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
}

# Required name for Azure Firewall subnet
resource "azurerm_subnet" "subnet_firewall" {
  name                 = "AzureFirewallSubnet"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.0.0/24"]
}

resource "azurerm_subnet" "subnet_web" {
  name                 = "snet-web"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.1.0/24"]
}

resource "azurerm_subnet" "subnet_app" {
  name                 = "snet-app"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.2.0/24"]
}

resource "azurerm_subnet" "subnet_db" {
  name                 = "snet-db"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.0.3.0/24"]
}

########################################
# Azure Firewall + Public IP
########################################
resource "azurerm_public_ip" "fw_pip" {
  name                = "pip-fw"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_firewall" "fw" {
  name                = "fw-3tier"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku_name            = "AZFW_VNet"
  sku_tier            = "Standard"

  ip_configuration {
    name                 = "fw-ipconfig"
    subnet_id            = azurerm_subnet.subnet_firewall.id
    public_ip_address_id = azurerm_public_ip.fw_pip.id
  }
}

########################################
# Route Table (UDR) forcing egress through Firewall
########################################
resource "azurerm_route_table" "rt_fw" {
  name                = "rt-fw"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
}

resource "azurerm_route" "route_default_to_fw" {
  name                   = "default-to-fw"
  resource_group_name    = azurerm_resource_group.rg.name
  route_table_name       = azurerm_route_table.rt_fw.name
  address_prefix         = "0.0.0.0/0"
  next_hop_type          = "VirtualAppliance"
  next_hop_in_ip_address = azurerm_firewall.fw.ip_configuration[0].private_ip_address
}

resource "azurerm_subnet_route_table_association" "web_rt" {
  subnet_id      = azurerm_subnet.subnet_web.id
  route_table_id = azurerm_route_table.rt_fw.id
}

resource "azurerm_subnet_route_table_association" "app_rt" {
  subnet_id      = azurerm_subnet.subnet_app.id
  route_table_id = azurerm_route_table.rt_fw.id
}

resource "azurerm_subnet_route_table_association" "db_rt" {
  subnet_id      = azurerm_subnet.subnet_db.id
  route_table_id = azurerm_route_table.rt_fw.id
}

########################################
# NSGs per Tier
########################################
resource "azurerm_network_security_group" "nsg_web" {
  name                = "nsg-web"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  # Allow HTTP/HTTPS from Internet (arrives via Firewall DNAT)
  security_rule {
    name                       = "Allow-HTTP-HTTPS"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["80", "443"]
    source_address_prefix      = "Internet"
    destination_address_prefix = "*"
  }

  # Azure Load Balancer health probes
  security_rule {
    name                       = "Allow-ALB-Probes"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_security_group" "nsg_app" {
  name                = "nsg-app"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  # Allow from Web subnet to app port 8080
  security_rule {
    name                       = "Allow-App-From-Web"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "8080"
    source_address_prefix      = azurerm_subnet.subnet_web.address_prefixes[0]
    destination_address_prefix = "*"
  }

  # Azure Load Balancer health probes
  security_rule {
    name                       = "Allow-ALB-Probes"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_security_group" "nsg_db" {
  name                = "nsg-db"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  # Allow from App subnet to DB port (SQL Server 1433)
  security_rule {
    name                       = "Allow-DB-From-App"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "1433"
    source_address_prefix      = azurerm_subnet.subnet_app.address_prefixes[0]
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "web_nsg" {
  subnet_id                 = azurerm_subnet.subnet_web.id
  network_security_group_id = azurerm_network_security_group.nsg_web.id
}

resource "azurerm_subnet_network_security_group_association" "app_nsg" {
  subnet_id                 = azurerm_subnet.subnet_app.id
  network_security_group_id = azurerm_network_security_group.nsg_app.id
}

resource "azurerm_subnet_network_security_group_association" "db_nsg" {
  subnet_id                 = azurerm_subnet.subnet_db.id
  network_security_group_id = azurerm_network_security_group.nsg_db.id
}

########################################
# INTERNAL Load Balancers
########################################

# Web ILB (Firewall DNAT will target this private IP)
resource "azurerm_lb" "web_ilb" {
  name                = "ilb-web"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                          = "web-fe"
    subnet_id                     = azurerm_subnet.subnet_web.id
    private_ip_address_allocation = "Static"
    private_ip_address            = "10.0.1.10"
  }
}

resource "azurerm_lb_backend_address_pool" "web_bepool" {
  name            = "web-bepool"
  loadbalancer_id = azurerm_lb.web_ilb.id
}

resource "azurerm_lb_probe" "web_probe_80" {
  name            = "web-probe-80"
  loadbalancer_id = azurerm_lb.web_ilb.id
  protocol        = "Tcp"
  port            = 80
}

resource "azurerm_lb_rule" "web_rule_80" {
  name                           = "web-rule-80"
  loadbalancer_id                = azurerm_lb.web_ilb.id
  protocol                       = "Tcp"
  frontend_port                  = 80
  backend_port                   = 80
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.web_bepool.id]
  frontend_ip_configuration_name = "web-fe"
  probe_id                       = azurerm_lb_probe.web_probe_80.id
}

# App ILB (Web tier calls the ILB on port 8080)
resource "azurerm_lb" "app_ilb" {
  name                = "ilb-app"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                          = "app-fe"
    subnet_id                     = azurerm_subnet.subnet_app.id
    private_ip_address_allocation = "Static"
    private_ip_address            = "10.0.2.10"
  }
}

resource "azurerm_lb_backend_address_pool" "app_bepool" {
  name            = "app-bepool"
  loadbalancer_id = azurerm_lb.app_ilb.id
}

resource "azurerm_lb_probe" "app_probe" {
  name            = "app-probe"
  loadbalancer_id = azurerm_lb.app_ilb.id
  protocol        = "Tcp"
  port            = 8080
}

resource "azurerm_lb_rule" "app_rule" {
  name                           = "app-rule"
  loadbalancer_id                = azurerm_lb.app_ilb.id
  protocol                       = "Tcp"
  frontend_port                  = 8080
  backend_port                   = 8080
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.app_bepool.id]
  frontend_ip_configuration_name = "app-fe"
  probe_id                       = azurerm_lb_probe.app_probe.id
}

########################################
# Firewall DNAT: Internet -> Web ILB (80)
########################################
resource "azurerm_firewall_nat_rule_collection" "dnat_web" {
  name                = "dnat-web"
  azure_firewall_name = azurerm_firewall.fw.name
  resource_group_name = azurerm_resource_group.rg.name
  priority            = 100
  action              = "Dnat"

  rule {
    name                  = "http-80"
    source_addresses      = ["*"]
    destination_addresses = [azurerm_public_ip.fw_pip.ip_address]
    destination_ports     = ["80"]
    protocols             = ["TCP"]
    translated_address    = azurerm_lb.web_ilb.frontend_ip_configuration[0].private_ip_address
    translated_port       = 80
  }
}

########################################
# Availability Sets (to spread VMs)
########################################
resource "azurerm_availability_set" "web_avset" {
  name                         = "as-web"
  location                     = azurerm_resource_group.rg.location
  resource_group_name          = azurerm_resource_group.rg.name
  platform_fault_domain_count  = 2
  platform_update_domain_count = 5
  managed                      = true
}

resource "azurerm_availability_set" "app_avset" {
  name                         = "as-app"
  location                     = azurerm_resource_group.rg.location
  resource_group_name          = azurerm_resource_group.rg.name
  platform_fault_domain_count  = 2
  platform_update_domain_count = 5
  managed                      = true
}

########################################
# WEB VMs (2)
########################################
resource "azurerm_network_interface" "web_nic" {
  count               = 2
  name                = "nic-web-${count.index}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.subnet_web.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_backend_address_pool_association" "web_assoc" {
  count                   = 2
  network_interface_id    = azurerm_network_interface.web_nic[count.index].id
  ip_configuration_name   = "ipconfig1"
  backend_address_pool_id = azurerm_lb_backend_address_pool.web_bepool.id
}

resource "azurerm_linux_virtual_machine" "web_vm" {
  count                 = 2
  name                  = "vm-web-${count.index}"
  location              = azurerm_resource_group.rg.location
  resource_group_name   = azurerm_resource_group.rg.name
  size                  = var.web_vm_size
  admin_username        = var.admin_username
  network_interface_ids = [azurerm_network_interface.web_nic[count.index].id]
  availability_set_id   = azurerm_availability_set.web_avset.id

  disable_password_authentication = true
  admin_ssh_key {
    username   = var.admin_username
    public_key = file(pathexpand("~/.ssh/id_rsa.pub"))
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  os_disk {
    name                 = "osdisk-web-${count.index}"
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  # Ensure HTTP answers for health probe
  custom_data = base64encode(<<-EOT
              #cloud-config
              packages:
                - nginx
              runcmd:
                - systemctl enable nginx
                - systemctl start nginx
              EOT
  )
}

########################################
# APP VMs (2)
########################################
resource "azurerm_network_interface" "app_nic" {
  count               = 2
  name                = "nic-app-${count.index}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.subnet_app.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_backend_address_pool_association" "app_assoc" {
  count                   = 2
  network_interface_id    = azurerm_network_interface.app_nic[count.index].id
  ip_configuration_name   = "ipconfig1"
  backend_address_pool_id = azurerm_lb_backend_address_pool.app_bepool.id
}

resource "azurerm_linux_virtual_machine" "app_vm" {
  count                 = 2
  name                  = "vm-app-${count.index}"
  location              = azurerm_resource_group.rg.location
  resource_group_name   = azurerm_resource_group.rg.name
  size                  = var.app_vm_size
  admin_username        = var.admin_username
  network_interface_ids = [azurerm_network_interface.app_nic[count.index].id]
  availability_set_id   = azurerm_availability_set.app_avset.id

  disable_password_authentication = true
  admin_ssh_key {
    username   = var.admin_username
    public_key = file(pathexpand("~/.ssh/id_rsa.pub"))
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  os_disk {
    name                 = "osdisk-app-${count.index}"
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  # Simple listener on 8080 for health probe/traffic
  custom_data = base64encode(<<-EOT
              #cloud-config
              packages:
                - python3
              runcmd:
                - nohup python3 -m http.server 8080 --bind 0.0.0.0 >/var/log/app-8080.log 2>&1 &
              EOT
  )
}

########################################
# DB VM (1)
########################################
resource "azurerm_network_interface" "db_nic" {
  name                = "nic-db"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.subnet_db.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_linux_virtual_machine" "db_vm" {
  name                  = "vm-db"
  location              = azurerm_resource_group.rg.location
  resource_group_name   = azurerm_resource_group.rg.name
  size                  = var.db_vm_size
  admin_username        = var.admin_username
  network_interface_ids = [azurerm_network_interface.db_nic.id]

  disable_password_authentication = true
  admin_ssh_key {
    username   = var.admin_username
    public_key = file(pathexpand("~/.ssh/id_rsa.pub"))
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  os_disk {
    name                 = "osdisk-db"
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }
}

########################################
# Outputs
########################################
output "firewall_public_ip" {
  value       = azurerm_public_ip.fw_pip.ip_address
  description = "Public IP of Azure Firewall (send HTTP traffic here)"
}

output "web_ilb_ip" {
  value       = azurerm_lb.web_ilb.frontend_ip_configuration[0].private_ip_address
  description = "Web ILB private IP"
}

output "app_ilb_ip" {
  value       = azurerm_lb.app_ilb.frontend_ip_configuration[0].private_ip_address
  description = "App ILB private IP"
}