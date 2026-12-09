# ---------------------------------------------------------------------------
# phpMyAdmin på VM'en
#
# Installeres over SSH (ikke cloud-init), så VM'en ikke genskabes.
#
# Sikkerhed: port 80 er åben for alle og er ukrypteret HTTP. Derfor svarer
# phpMyAdmin KUN på forespørgsler fra VM'en selv (Require local), og man
# tilgår den gennem en SSH-tunnel (se outputtet phpmyadmin_tunnel). Så går
# DB-passwords krypteret gennem SSH, og kun dem der må SSH'e ind kan bruge den.
# ---------------------------------------------------------------------------

locals {
  phpmyadmin_install = <<-BASH
    #!/bin/bash
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    APT="apt-get -o DPkg::Lock::Timeout=300"

    # Svar på installationsspørgsmålene på forhånd:
    #  - konfigurer Apache automatisk
    #  - ingen dbconfig (phpMyAdmins egen kontroldatabase er ikke nødvendig)
    echo "phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2" | debconf-set-selections
    echo "phpmyadmin phpmyadmin/dbconfig-install boolean false" | debconf-set-selections

    $APT update -q
    $APT install -y -q phpmyadmin php-mbstring php-zip php-gd php-json

    # Kun adgang fra localhost (SSH-tunnel). Filnavnet starter med zz-, så det
    # indlæses EFTER pakkens egen phpmyadmin.conf og overskriver adgangen.
    cat > /etc/apache2/conf-available/zz-phpmyadmin-restrict.conf <<'EOF'
    <Directory /usr/share/phpmyadmin>
        Require local
    </Directory>
    EOF

    a2enconf -q phpmyadmin zz-phpmyadmin-restrict
    phpenmod mbstring
    apache2ctl configtest
    systemctl reload apache2
  BASH
}

resource "terraform_data" "phpmyadmin" {
  # Kør igen hvis scriptet ændres, eller hvis VM'en bliver genskabt
  triggers_replace = [
    azurerm_linux_virtual_machine.vm.id,
    sha256(local.phpmyadmin_install),
  ]

  connection {
    type = "ssh"
    host = azurerm_public_ip.pip.ip_address
    user = var.admin_username
    # Tom ssh_private_key_path = brug ssh-agent (kræves hvis nøglen har passphrase)
    private_key = var.ssh_private_key_path != "" ? file(pathexpand(var.ssh_private_key_path)) : null
    agent       = var.ssh_private_key_path == ""
    timeout     = "5m"
  }

  provisioner "file" {
    content     = local.phpmyadmin_install
    destination = "/tmp/install_phpmyadmin.sh"
  }

  provisioner "remote-exec" {
    inline = [
      # På en helt ny VM skal cloud-init (LAMP-installationen) være færdig først
      "sudo cloud-init status --wait > /dev/null || true", # exit 2 = kun advarsler
      "sudo bash /tmp/install_phpmyadmin.sh; rc=$?; rm -f /tmp/install_phpmyadmin.sh; exit $rc",
    ]
  }
}
