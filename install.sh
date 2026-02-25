#!/usr/bin/env bash
# ============================================================
#  TVARITAM.COM – Full-stack SIP Server + Web GUI Installer
#  Kamailio 5.8 + MySQL + Flask + Nginx + Certbot
# ============================================================
set -euo pipefail

# ── colours ─────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

LOG=/var/log/tvaritam_install.log
exec > >(tee -a "$LOG") 2>&1

banner(){
  echo -e "${CYAN}${BOLD}"
  cat <<'EOF'
  ████████╗██╗   ██╗ █████╗ ██████╗ ██╗████████╗ █████╗ ███╗   ███╗
     ██╔══╝██║   ██║██╔══██╗██╔══██╗██║╚══██╔══╝██╔══██╗████╗ ████║
     ██║   ██║   ██║███████║██████╔╝██║   ██║   ███████║██╔████╔██║
     ██║   ╚██╗ ██╔╝██╔══██║██╔══██╗██║   ██║   ██╔══██║██║╚██╔╝██║
     ██║    ╚████╔╝ ██║  ██║██║  ██║██║   ██║   ██║  ██║██║ ╚═╝ ██║
     ╚═╝     ╚═══╝  ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝   ╚═╝   ╚═╝  ╚═╝╚═╝     ╚═╝
                          TVARITAM.COM  –  SIP Infrastructure Platform
EOF
  echo -e "${NC}"
}

info()   { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()    { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
section(){ echo -e "\n${CYAN}${BOLD}══ $* ══${NC}"; }

# ── privilege check ─────────────────────────────────────────
[[ $EUID -ne 0 ]] && err "Run as root: sudo bash install.sh"
banner

# ── detect OS ───────────────────────────────────────────────
if [[ -f /etc/os-release ]]; then
  source /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_VER="${VERSION_ID:-0}"
else
  err "Cannot detect OS."
fi
info "Detected: ${PRETTY_NAME:-$OS_ID $OS_VER}"

# ── gather input ─────────────────────────────────────────────
section "Configuration"
read -rp "  Server public IP/hostname     : " SRV_IP
read -rp "  SIP domain (e.g. sip.domain.com): " SIP_DOMAIN
read -rsp "  MySQL root password           : " MYSQL_ROOT; echo
read -rsp "  Kamailio DB password          : " KAM_DB_PASS; echo
read -rsp "  Admin web GUI password        : " ADMIN_PASS; echo
read -rp "  Enable TLS/SRTP? [y/N]        : " USE_TLS
read -rp "  Request Certbot SSL cert? [y/N]: " USE_CERT
read -rp "  Nginx web domain (e.g. gui.sip.com): " WEB_DOMAIN

USE_TLS=${USE_TLS,,}; USE_CERT=${USE_CERT,,}

# ── install packages ─────────────────────────────────────────
section "Installing System Packages"

apt_install(){
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    gnupg2 curl wget lsb-release ca-certificates \
    build-essential git unzip net-tools dnsutils \
    python3 python3-pip python3-venv \
    mariadb-server libmariadb-dev libmariadb-dev-compat \
    nginx certbot python3-certbot-nginx \
    sngrep tcpdump \
    "$@"
}

add_kamailio_repo(){
  local codename
  codename=$(lsb_release -cs 2>/dev/null || echo "bookworm")
  local KEY_URL="https://deb.kamailio.org/kamailiodebkey.gpg"
  local TMP_KEY
  TMP_KEY=$(mktemp /tmp/kamailio-key.XXXXXX)
  # Download key
  if curl -fsSL --connect-timeout 10 "$KEY_URL" -o "$TMP_KEY" 2>/dev/null || \
     wget -qO "$TMP_KEY" "$KEY_URL" 2>/dev/null; then
    # Try to dearmor; if it's already binary just copy it
    gpg --batch --no-tty --dearmor -o /usr/share/keyrings/kamailio.gpg \
      "$TMP_KEY" 2>/dev/null || cp "$TMP_KEY" /usr/share/keyrings/kamailio.gpg
  else
    warn "Could not fetch Kamailio GPG key – repo may fail."
  fi
  rm -f "$TMP_KEY"
  echo "deb [signed-by=/usr/share/keyrings/kamailio.gpg] \
https://deb.kamailio.org/kamailio58 ${codename} main" \
    > /etc/apt/sources.list.d/kamailio.list
  apt-get update -qq || true
}

add_kamailio_repo
apt_install \
  kamailio kamailio-mysql-modules kamailio-tls-modules \
  kamailio-websocket-modules kamailio-presence-modules \
  kamailio-utils-modules kamailio-json-modules \
  kamailio-outbound-modules kamailio-extra-modules

info "All packages installed."

# ── MySQL setup ──────────────────────────────────────────────
section "Configuring MySQL"

systemctl enable --now mysql 2>/dev/null || systemctl enable --now mariadb

mysql -u root <<SQL
ALTER USER IF EXISTS 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT}';
FLUSH PRIVILEGES;
SQL

mysql -u root -p"${MYSQL_ROOT}" <<SQL
CREATE DATABASE IF NOT EXISTS kamailio CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS 'kamailio'@'localhost'
  IDENTIFIED BY '${KAM_DB_PASS}';
GRANT ALL PRIVILEGES ON kamailio.* TO 'kamailio'@'localhost';
FLUSH PRIVILEGES;
SQL

# ── Kamailio DB schema ───────────────────────────────────────
section "Initialising Kamailio Database"

SCRIPTS_DIR=$(find /usr/share/kamailio -name 'mysql' -type d 2>/dev/null | head -1)
[[ -z "$SCRIPTS_DIR" ]] && SCRIPTS_DIR="/usr/share/kamailio/mysql"

KAM_DB_CFG=$(mktemp)
cat > "$KAM_DB_CFG" <<EOF
DBENGINE=MYSQL
DBHOST=localhost
DBPORT=3306
DBNAME=kamailio
DBRWUSER=kamailio
DBRWPW=${KAM_DB_PASS}
DBROUSER=kamailio
DBROPW=${KAM_DB_PASS}
DBROOTUSER=root
DBROOTPW=${MYSQL_ROOT}
EOF

kamdbctl create <<< "yes" 2>/dev/null || \
  mysql -u root -p"${MYSQL_ROOT}" kamailio \
    < "${SCRIPTS_DIR}/standard-create.sql" 2>/dev/null || \
  info "DB schema likely already present – continuing."

rm -f "$KAM_DB_CFG"

# ── directories ─────────────────────────────────────────────
section "Creating TVARITAM Directories"

INSTALL_DIR=/opt/tvaritam
mkdir -p "${INSTALL_DIR}"/{gui,config,logs,ssl}
mkdir -p /etc/kamailio

# ── Kamailio config ──────────────────────────────────────────
section "Writing Kamailio Configuration"

cp -f "$(dirname "$0")/kamailio/configs/kamailio.cfg" /etc/kamailio/kamailio.cfg
[[ "$USE_TLS" == "y" ]] && \
  cp -f "$(dirname "$0")/kamailio/configs/tls.cfg" /etc/kamailio/tls.cfg

# patch runtime values
sed -i \
  -e "s|__SRV_IP__|${SRV_IP}|g" \
  -e "s|__SIP_DOMAIN__|${SIP_DOMAIN}|g" \
  -e "s|__KAM_DB_PASS__|${KAM_DB_PASS}|g" \
  /etc/kamailio/kamailio.cfg

if [[ "$USE_TLS" == "y" ]]; then
  sed -i 's|#!define WITH_TLS||' /etc/kamailio/kamailio.cfg
  sed -i "s|__SRV_IP__|${SRV_IP}|g; s|__SIP_DOMAIN__|${SIP_DOMAIN}|g" \
    /etc/kamailio/tls.cfg 2>/dev/null || true
fi

chown -R kamailio:kamailio /etc/kamailio
systemctl enable --now kamailio

# ── Python venv + Flask app ──────────────────────────────────
section "Setting Up TVARITAM Web GUI"

python3 -m venv "${INSTALL_DIR}/venv"
source "${INSTALL_DIR}/venv/bin/activate"
pip install -q --upgrade pip
pip install -q flask flask-login flask-sqlalchemy \
  flask-wtf wtforms pymysql cryptography \
  gunicorn python-dotenv requests

deactivate

cp -rf "$(dirname "$0")/gui/"* "${INSTALL_DIR}/gui/"

# write .env
APP_SECRET=$(python3 -c "import secrets; print(secrets.token_hex(32))")
cat > "${INSTALL_DIR}/gui/.env" <<ENV
SECRET_KEY=${APP_SECRET}
DB_HOST=localhost
DB_PORT=3306
DB_NAME=kamailio
DB_USER=kamailio
DB_PASSWORD=${KAM_DB_PASS}
ADMIN_PASSWORD=${ADMIN_PASS}
SIP_DOMAIN=${SIP_DOMAIN}
SRV_IP=${SRV_IP}
ENV

chmod 600 "${INSTALL_DIR}/gui/.env"
chown -R www-data:www-data "${INSTALL_DIR}"

# ── systemd service ──────────────────────────────────────────
section "Creating systemd Service"

cat > /etc/systemd/system/tvaritam.service <<UNIT
[Unit]
Description=TVARITAM – Kamailio Web Management Interface
After=network.target mysql.service mariadb.service
Requires=network.target

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=${INSTALL_DIR}/gui
EnvironmentFile=${INSTALL_DIR}/gui/.env
ExecStart=${INSTALL_DIR}/venv/bin/gunicorn \
  --workers 4 \
  --bind 127.0.0.1:5000 \
  --timeout 120 \
  --access-logfile ${INSTALL_DIR}/logs/access.log \
  --error-logfile  ${INSTALL_DIR}/logs/error.log \
  app:app
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now tvaritam

# ── Nginx ────────────────────────────────────────────────────
section "Configuring Nginx"

cat > /etc/nginx/sites-available/tvaritam <<NGINX
server {
    listen 80;
    server_name ${WEB_DOMAIN} ${SRV_IP};

    client_max_body_size 16M;

    location / {
        proxy_pass         http://127.0.0.1:5000;
        proxy_set_header   Host              \$host;
        proxy_set_header   X-Real-IP         \$remote_addr;
        proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto \$scheme;
        proxy_read_timeout 120s;
    }

    location /static/ {
        alias ${INSTALL_DIR}/gui/static/;
        expires 7d;
        add_header Cache-Control "public, immutable";
    }
}
NGINX

ln -sf /etc/nginx/sites-available/tvaritam \
       /etc/nginx/sites-enabled/tvaritam
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx

# ── Certbot ──────────────────────────────────────────────────
if [[ "$USE_CERT" == "y" ]]; then
  section "Requesting SSL Certificate"
  certbot --nginx -d "${WEB_DOMAIN}" --non-interactive \
    --agree-tos -m "admin@${SIP_DOMAIN}" || \
    warn "Certbot failed – configure TLS manually."
fi

# ── firewall ─────────────────────────────────────────────────
section "Firewall Rules (ufw)"
if command -v ufw &>/dev/null; then
  ufw allow 22/tcp   comment "SSH"
  ufw allow 80/tcp   comment "HTTP"
  ufw allow 443/tcp  comment "HTTPS"
  ufw allow 5060/udp comment "SIP UDP"
  ufw allow 5060/tcp comment "SIP TCP"
  ufw allow 5061/tcp comment "SIP TLS"
  ufw allow 10000:20000/udp comment "RTP Media"
  ufw --force enable
  info "Firewall configured."
else
  warn "ufw not found – configure firewall manually."
fi

# ── summary ─────────────────────────────────────────────────
section "Installation Complete"
echo -e "${GREEN}${BOLD}"
echo "  ╔══════════════════════════════════════════════╗"
echo "  ║        TVARITAM.COM – Ready!                 ║"
echo "  ╠══════════════════════════════════════════════╣"
echo "  ║  Web GUI  : http://${WEB_DOMAIN}             "
echo "  ║  SIP UDP/TCP  : ${SRV_IP}:5060               "
[[ "$USE_TLS" == "y" ]] && \
echo "  ║  SIP TLS  : ${SRV_IP}:5061                   "
echo "  ║  Admin user   : admin                        "
echo "  ║  Install log  : ${LOG}                       "
echo "  ╚══════════════════════════════════════════════╝"
echo -e "${NC}"
