# ---------------------------------------------------------------------------
# Tidszone paa VM'en
#
# Admin-panelet gemmer tider (valid_from/valid_until) som dansk tid uden
# tidszone, og lockdin-access sammenligner med datetime.now(). VM'en skal
# derfor koere dansk tid, ellers er alle tider en time forskudt (UTC).
#
# Koeres over SSH (ikke cloud-init), saa VM'en IKKE genskabes. Koerer igen
# automatisk, hvis VM'en genskabes eller var.timezone aendres.
# Python, MariaDB og PHP laeser tidszonen ved opstart -> de genstartes.
# ---------------------------------------------------------------------------

variable "timezone" {
  description = "Tidszone paa VM'en (systemd, MariaDB, PHP og lockdin-access)"
  type        = string
  default     = "Europe/Copenhagen"
}

locals {
  timezone_install = <<-BASH
    #!/bin/bash
    set -euo pipefail
    timedatectl set-timezone '${var.timezone}'

    # PHP bruger date.timezone fra php.ini (standard UTC), ikke systemets tidszone
    for d in /etc/php/*/apache2/conf.d /etc/php/*/cli/conf.d; do
      if [ -d "$d" ]; then
        printf 'date.timezone = %s\n' '${var.timezone}' > "$d/99-timezone.ini"
      fi
    done

    systemctl restart mariadb
    systemctl restart apache2 || true
    systemctl restart lockdin-access lockdin-face-enroll || true
    timedatectl status | grep 'Time zone'
  BASH
}

resource "terraform_data" "timezone" {
  # Servicene skal findes, foer de kan genstartes
  depends_on = [terraform_data.access_service]

  triggers_replace = [
    azurerm_linux_virtual_machine.vm.id,
    sha256(local.timezone_install),
  ]

  connection {
    type        = "ssh"
    host        = azurerm_public_ip.pip.ip_address
    user        = var.admin_username
    private_key = var.ssh_private_key_path != "" ? file(pathexpand(var.ssh_private_key_path)) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "5m"
  }

  provisioner "file" {
    content     = local.timezone_install
    destination = "/tmp/set_timezone.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "sudo cloud-init status --wait > /dev/null || true", # exit 2 = kun advarsler
      "sudo bash /tmp/set_timezone.sh; rc=$?; rm -f /tmp/set_timezone.sh; exit $rc",
    ]
  }
}
