# ---------------------------------------------------------------------------
# Adgangskontrol-database (MariaDB på VM'en)
#
# Skemaet står direkte her i Terraform og køres på den eksisterende VM over
# SSH. Det er med vilje IKKE en cloud-init-part: en ændring i custom_data
# tvinger Terraform til at genskabe hele VM'en.
#
# Køres igen automatisk, hvis SQL'en eller VM'en ændres (triggers_replace).
# Alle statements er idempotente (IF NOT EXISTS / INSERT IGNORE / OR REPLACE),
# så det er sikkert at køre igen - men det betyder også, at nye kolonner på
# en EKSISTERENDE tabel kræver en ALTER TABLE herunder.
#
# Model (rollebaseret adgang):
#   users --role_id--> roles --role_door_access--> doors
#   users --> user_faces   (ansigts-embeddings til genkendelse)
#   access_log             (alle forsøg: metode, resultat, årsag, svartid)
# ---------------------------------------------------------------------------

locals {
  access_db_schema = <<-SQL
    CREATE DATABASE IF NOT EXISTS `${var.access_db_name}`
      CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

    USE `${var.access_db_name}`;

    -- Roller (Receptionist, Bankrådgiver, ...)
    CREATE TABLE IF NOT EXISTS roles (
      id    INT          NOT NULL AUTO_INCREMENT,
      name  VARCHAR(50)  NOT NULL,
      PRIMARY KEY (id),
      UNIQUE KEY uq_roles_name (name)
    ) ENGINE=InnoDB;

    -- Alle døre - en række pr. dør/enhed
    CREATE TABLE IF NOT EXISTS doors (
      id          INT          NOT NULL AUTO_INCREMENT,
      name        VARCHAR(100) NOT NULL,
      location    VARCHAR(100),
      device_id   VARCHAR(64)  NOT NULL,
      is_active   BOOLEAN      NOT NULL DEFAULT TRUE,
      PRIMARY KEY (id),
      UNIQUE KEY uq_doors_name (name),
      UNIQUE KEY uq_doors_device_id (device_id)
    ) ENGINE=InnoDB;

    -- Hvilke roller må åbne hvilke døre (mange-til-mange)
    CREATE TABLE IF NOT EXISTS role_door_access (
      role_id  INT NOT NULL,
      door_id  INT NOT NULL,
      PRIMARY KEY (role_id, door_id),
      CONSTRAINT fk_rda_role FOREIGN KEY (role_id)
        REFERENCES roles(id) ON DELETE CASCADE,
      CONSTRAINT fk_rda_door FOREIGN KEY (door_id)
        REFERENCES doors(id) ON DELETE CASCADE
    ) ENGINE=InnoDB;

    -- Brugere. card_uid er NULL indtil et kort er udstedt. pin_hash er en
    -- bcrypt-hash - PIN gemmes ALDRIG i klartekst.
    -- Midlertidige kort (gæster/glemt kort): is_temporary + valid_until.
    -- Fratrådt medarbejder: is_active = FALSE (bevarer loggen).
    CREATE TABLE IF NOT EXISTS users (
      id                   INT          NOT NULL AUTO_INCREMENT,
      name                 VARCHAR(100) NOT NULL,
      role_id              INT          NOT NULL,
      card_uid             VARCHAR(64)  NULL,
      pin_hash             VARCHAR(255) NULL,
      face_opt_out         BOOLEAN      NOT NULL DEFAULT FALSE,
      is_active            BOOLEAN      NOT NULL DEFAULT TRUE,
      is_temporary         BOOLEAN      NOT NULL DEFAULT FALSE,
      valid_from           DATETIME     NULL,
      valid_until          DATETIME     NULL,
      failed_pin_attempts  INT          NOT NULL DEFAULT 0,
      locked_until         DATETIME     NULL,
      created_at           DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (id),
      UNIQUE KEY uq_users_card_uid (card_uid),
      CONSTRAINT fk_users_role FOREIGN KEY (role_id)
        REFERENCES roles(id) ON DELETE RESTRICT
    ) ENGINE=InnoDB;

    -- Ansigtsdata: kun embeddingen (128 floats fra face_recognition) gemmes,
    -- ikke selve billedet - mindre data og bedre GDPR.
    CREATE TABLE IF NOT EXISTS user_faces (
      id          INT          NOT NULL AUTO_INCREMENT,
      user_id     INT          NOT NULL,
      embedding   BLOB         NOT NULL,
      image_path  VARCHAR(255) NULL,
      created_at  DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (id),
      KEY idx_user_faces_user (user_id),
      CONSTRAINT fk_user_faces_user FOREIGN KEY (user_id)
        REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB;

    -- Log over alle adgangsforsøg.
    --   user_id / card_uid er NULL ved ukendt kort eller support-åbning uden kort
    --   method: face_rfid (primær), rfid_pin (alternativ), support (fjernsupport)
    --   reason: hvorfor der blev afvist (fx no_permission, unknown_card,
    --           face_mismatch, wrong_pin, expired, locked, inactive)
    --   response_ms: svartid til ydeevne-målingerne i rapporten
    -- RESTRICT på door_id: en dør med historik kan ikke slettes (sæt
    -- is_active = FALSE i stedet). SET NULL på user_id: loggen bevares.
    CREATE TABLE IF NOT EXISTS access_log (
      id                BIGINT       NOT NULL AUTO_INCREMENT,
      door_id           INT          NOT NULL,
      user_id           INT          NULL,
      card_uid          VARCHAR(64)  NULL,
      method            ENUM('face_rfid','rfid_pin','support','unknown') NOT NULL,
      granted           BOOLEAN      NOT NULL,
      reason            VARCHAR(64)  NULL,
      support_operator  VARCHAR(100) NULL,
      response_ms       INT          NULL,
      `timestamp`       DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
      PRIMARY KEY (id),
      KEY idx_access_log_door_time (door_id, `timestamp`),
      KEY idx_access_log_user_time (user_id, `timestamp`),
      CONSTRAINT fk_access_log_door FOREIGN KEY (door_id)
        REFERENCES doors(id) ON DELETE RESTRICT,
      CONSTRAINT fk_access_log_user FOREIGN KEY (user_id)
        REFERENCES users(id) ON DELETE SET NULL
    ) ENGINE=InnoDB;

    -- Tilføjet til adgangs-servicen (services/access_service). ALTER med
    -- IF NOT EXISTS, fordi tabellerne allerede findes på den kørende VM.
    --   doors.last_seen/is_online: heartbeat fra dør-enheden (MQTT .../status)
    --   access_log.note: fritekst ved support-åbning ("glemt kort, genkendt")
    ALTER TABLE doors
      ADD COLUMN IF NOT EXISTS last_seen DATETIME NULL,
      ADD COLUMN IF NOT EXISTS is_online BOOLEAN  NOT NULL DEFAULT FALSE;
    ALTER TABLE access_log
      ADD COLUMN IF NOT EXISTS note VARCHAR(255) NULL AFTER support_operator;

    -- Kommandoer fra admin-siden til en dør. Servicen poller rækker med
    -- processed_at IS NULL og sender dem til døren over MQTT (.../command).
    --   open:        fjernåbning fra support (logges i access_log som 'support')
    --   enroll_face: udgået (ansigter tilmeldes kun i panelet). Bliver i
    --                ENUM'en, så gamle rækker stadig er gyldige
    --   snapshot:    support beder om et kamerabillede (svar i door_snapshots)
    CREATE TABLE IF NOT EXISTS door_commands (
      id            INT          NOT NULL AUTO_INCREMENT,
      door_id       INT          NOT NULL,
      action        ENUM('open','enroll_face','snapshot') NOT NULL,
      user_id       INT          NULL,
      requested_by  VARCHAR(100) NOT NULL,
      reason        VARCHAR(255) NULL,
      created_at    DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      processed_at  DATETIME     NULL,
      result        VARCHAR(64)  NULL,
      PRIMARY KEY (id),
      KEY idx_door_commands_pending (processed_at, id),
      CONSTRAINT fk_door_commands_door FOREIGN KEY (door_id)
        REFERENCES doors(id) ON DELETE CASCADE,
      CONSTRAINT fk_door_commands_user FOREIGN KEY (user_id)
        REFERENCES users(id) ON DELETE SET NULL
    ) ENGINE=InnoDB;

    -- Ny handling på en eksisterende tabel -> MODIFY (idempotent)
    ALTER TABLE door_commands
      MODIFY action ENUM('open','enroll_face','snapshot') NOT NULL;

    -- Kamerabilleder fra døren til supportsiden (command 'snapshot').
    -- Een række pr. kommando; image er NULL, hvis døren svarede med en fejl.
    -- Servicen sletter billeder ældre end SNAPSHOT_KEEP_MINUTES (10), så
    -- der ikke opbygges et videoarkiv. Hvem der bad om billedet, står i
    -- door_commands.requested_by.
    CREATE TABLE IF NOT EXISTS door_snapshots (
      id            INT          NOT NULL AUTO_INCREMENT,
      command_id    INT          NOT NULL,
      door_id       INT          NOT NULL,
      image         MEDIUMBLOB   NULL,
      error         VARCHAR(32)  NULL,
      taken_at      DATETIME     NULL,
      received_at   DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (id),
      UNIQUE KEY uq_door_snapshots_command (command_id),
      KEY idx_door_snapshots_received (received_at),
      CONSTRAINT fk_door_snapshots_command FOREIGN KEY (command_id)
        REFERENCES door_commands(id) ON DELETE CASCADE,
      CONSTRAINT fk_door_snapshots_door FOREIGN KEY (door_id)
        REFERENCES doors(id) ON DELETE CASCADE
    ) ENGINE=InnoDB;

    -- Ansigtsbilleder uploadet i admin-panelet (min. 5 ad gangen). Filen
    -- ligger i /var/lib/lockdin-faces, til face-enroll-workeren
    -- (services/face_enroll) har lavet en embedding i user_faces - derefter
    -- slettes billedet, og kun rækken med status bevares.
    --   ok:             præcis et ansigt -> embedding gemt
    --   no_face:        intet ansigt fundet
    --   multiple_faces: flere ansigter - vi ved ikke hvilket
    --   error:          kunne ikke læse billedet
    CREATE TABLE IF NOT EXISTS face_images (
      id            INT          NOT NULL AUTO_INCREMENT,
      user_id       INT          NOT NULL,
      file_name     VARCHAR(100) NOT NULL,
      status        ENUM('pending','ok','no_face','multiple_faces','error')
                                 NOT NULL DEFAULT 'pending',
      uploaded_by   VARCHAR(100) NOT NULL,
      created_at    DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      processed_at  DATETIME     NULL,
      PRIMARY KEY (id),
      KEY idx_face_images_status (status, id),
      CONSTRAINT fk_face_images_user FOREIGN KEY (user_id)
        REFERENCES users(id) ON DELETE CASCADE
    ) ENGINE=InnoDB;

    -- Logins til admin-panelet (webadmin.tf). password_hash er PHP's
    -- password_hash(). Efter 5 forkerte logins låses kontoen i 15 min.
    -- Den første konto oprettes af webadmin.tf ud fra terraform.tfvars.
    CREATE TABLE IF NOT EXISTS admin_users (
      id             INT          NOT NULL AUTO_INCREMENT,
      username       VARCHAR(50)  NOT NULL,
      password_hash  VARCHAR(255) NOT NULL,
      failed_logins  INT          NOT NULL DEFAULT 0,
      locked_until   DATETIME     NULL,
      last_login     DATETIME     NULL,
      created_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (id),
      UNIQUE KEY uq_admin_users_username (username)
    ) ENGINE=InnoDB;

    -- Hvem må åbne hvilken dør LIGE NU (aktiv bruger, gyldig periode,
    -- aktiv dør, rollen har adgang). Backend slår op her på card_uid +
    -- device_id; PIN/ansigt/låst konto tjekkes bagefter i backend.
    CREATE OR REPLACE VIEW v_current_access AS
      SELECT u.id AS user_id, u.name AS user_name, u.card_uid, u.pin_hash,
             u.face_opt_out, u.locked_until,
             r.name AS role_name, d.id AS door_id, d.device_id
      FROM users u
      JOIN roles r             ON r.id = u.role_id
      JOIN role_door_access ra ON ra.role_id = r.id
      JOIN doors d             ON d.id = ra.door_id
      WHERE u.is_active
        AND d.is_active
        AND (u.valid_from  IS NULL OR u.valid_from  <= NOW())
        AND (u.valid_until IS NULL OR u.valid_until >  NOW());

    -- Startdata: roller, døre og rolle->dør-matrix fra casen.
    -- Kun hoveddør og økonomiafdeling er med i proof of concept (aktive).
    -- Navnene vises i panelet og staves med æ, ø og å (utf8mb4).
    -- Tidligere udrulninger brugte oe/ae/aa: omdøb dem først, så INSERT
    -- IGNORE nedenfor ikke laver dubletter. Døre findes via device_id.
    UPDATE roles SET name = 'Bankrådgiver'        WHERE name = 'Bankraadgiver';
    UPDATE roles SET name = 'Økonomimedarbejder'  WHERE name = 'Oekonomimedarbejder';
    UPDATE roles SET name = 'Gæst'                WHERE name = 'Gaest';
    UPDATE doors SET name = 'Hoveddør'            WHERE device_id = 'door-hoveddoer';
    UPDATE doors SET name = 'Rådgivning'          WHERE device_id = 'door-raadgivning';
    UPDATE doors SET name = 'Økonomiafdeling'     WHERE device_id = 'door-oekonomi';
    UPDATE doors SET location = 'Kælder'          WHERE device_id = 'door-serverrum' AND location = 'Kaelder';

    INSERT IGNORE INTO roles (name) VALUES
      ('Receptionist'), ('Bankrådgiver'), ('Økonomimedarbejder'),
      ('IT-ansvarlig'), ('Gæst');

    INSERT IGNORE INTO doors (name, location, device_id, is_active) VALUES
      ('Hoveddør',        'Indgang',    'door-hoveddoer',  TRUE),
      ('Reception',       'Stueetage',  'door-reception',  FALSE),
      ('Rådgivning',      'Stueetage',  'door-raadgivning', FALSE),
      ('Økonomiafdeling', 'Separat bygning', 'door-oekonomi', TRUE),
      ('Serverrum',       'Kælder',     'door-serverrum',  FALSE);

    INSERT IGNORE INTO role_door_access (role_id, door_id)
      SELECT r.id, d.id FROM roles r JOIN doors d ON
           (r.name = 'Receptionist'       AND d.name IN ('Hoveddør','Reception'))
        OR (r.name = 'Bankrådgiver'       AND d.name IN ('Hoveddør','Reception','Rådgivning'))
        OR (r.name = 'Økonomimedarbejder' AND d.name IN ('Økonomiafdeling'))
        OR (r.name = 'IT-ansvarlig')
        OR (r.name = 'Gæst'               AND d.name IN ('Hoveddør'));

    -- PoC: økonomiafdelingen ligger i en separat bygning, så
    -- økonomimedarbejderen har IKKE adgang til hoveddøren/receptionen.
    -- (INSERT IGNORE fjerner ikke rækker fra en tidligere udrulning.)
    DELETE ra FROM role_door_access ra
      JOIN roles r ON r.id = ra.role_id
      JOIN doors d ON d.id = ra.door_id
     WHERE r.name = 'Økonomimedarbejder' AND d.name IN ('Hoveddør','Reception');
    UPDATE doors SET location = 'Separat bygning' WHERE device_id = 'door-oekonomi';

    -- Applikationsbruger til backend/dør-enheder: kun data, ingen DDL
    CREATE USER IF NOT EXISTS '${var.access_db_username}'@'${var.access_db_host}'
      IDENTIFIED BY '${var.access_db_password}';
    ALTER USER '${var.access_db_username}'@'${var.access_db_host}'
      IDENTIFIED BY '${var.access_db_password}';
    GRANT SELECT, INSERT, UPDATE, DELETE
      ON `${var.access_db_name}`.* TO '${var.access_db_username}'@'${var.access_db_host}';

    -- Dashboard-brugeren (oprettet i install_lamp.sh med SELECT ON *.*) får
    -- skåret ned til det den bruger: Grafana læser `security` og
    -- adgangskontrol-databasen, mysqld_exporter skal bruge PROCESS og
    -- REPLICATION CLIENT. Rettes her og ikke i install_lamp.sh, fordi en
    -- cloud-init-ændring genskaber VM'en.
    -- GRANT før REVOKE gør det idempotent (REVOKE fejler, hvis grant mangler).
    GRANT SELECT ON *.* TO '${var.dashboard_db_username}'@'${var.dashboard_db_host}';
    REVOKE SELECT ON *.* FROM '${var.dashboard_db_username}'@'${var.dashboard_db_host}';
    GRANT PROCESS, REPLICATION CLIENT ON *.*
      TO '${var.dashboard_db_username}'@'${var.dashboard_db_host}';
    GRANT SELECT ON `security`.*
      TO '${var.dashboard_db_username}'@'${var.dashboard_db_host}';
    GRANT SELECT ON `${var.access_db_name}`.*
      TO '${var.dashboard_db_username}'@'${var.dashboard_db_host}';
    GRANT SELECT ON `performance_schema`.*
      TO '${var.dashboard_db_username}'@'${var.dashboard_db_host}';

    FLUSH PRIVILEGES;
  SQL
}

resource "terraform_data" "access_db_schema" {
  # Kør igen hvis skemaet ændres, eller hvis VM'en bliver genskabt
  triggers_replace = [
    azurerm_linux_virtual_machine.vm.id,
    sha256(local.access_db_schema),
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

  # Upload SQL'en (indeholder app-passwordet, så kun admin må læse den)
  provisioner "file" {
    content     = local.access_db_schema
    destination = "/tmp/access_db_schema.sql"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod 600 /tmp/access_db_schema.sql",
      # På en helt ny VM skal cloud-init (LAMP-installationen) være færdig først
      "sudo cloud-init status --wait > /dev/null || true", # exit 2 = kun advarsler
      "MYSQL_PWD='${var.db_root_password}' mysql --user=root --default-character-set=utf8mb4 < /tmp/access_db_schema.sql; rc=$?; rm -f /tmp/access_db_schema.sql; exit $rc",
    ]
  }
}
