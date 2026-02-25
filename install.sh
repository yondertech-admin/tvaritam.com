#!/usr/bin/env bash
# ============================================================
#  TVARITAM.COM – Full-stack SIP Server + Web GUI Installer
#  Kamailio 5.8 + MariaDB/MySQL + Flask + Nginx + Certbot
#
#  Supports:
#   • Debian 10 / 11 / 12
#   • Ubuntu 20.04 / 22.04 / 24.04
#   • Rocky Linux 8 / 9
#   • AlmaLinux 8 / 9
#   • RHEL 8 / 9
#   • CentOS Stream 9
#   • Fedora 38+
#   • openSUSE Leap 15 / Tumbleweed
# ============================================================
set -euo pipefail
IFS=$'\n\t'

# ── colours ──────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

LOG=/var/log/tvaritam_install.log
exec > >(tee -a "$LOG") 2>&1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── helpers ───────────────────────────────────────────────────
info()    { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
ok()      { echo -e "${GREEN}[ OK ]${NC}  $*"; }
section() { echo -e "\n${CYAN}${BOLD}══ $* ══${NC}"; }
step()    { echo -e "  ${BOLD}→${NC} $*"; }

banner() {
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

# ── root check ───────────────────────────────────────────────
[[ $EUID -ne 0 ]] && err "Run as root: sudo bash install.sh"
banner

# ╔══════════════════════════════════════════════════════════╗
# ║  1. DETECT OS & PACKAGE MANAGER                         ║
# ╚══════════════════════════════════════════════════════════╝
section "Detecting Operating System"

PKG_FAMILY=""   # deb | rpm | suse
PKG_MGR=""
WEB_USER=""
CODENAME=""
OS_ID=""
OS_VER=""
DB_SERVICE=""

detect_os() {
  [[ -f /etc/os-release ]] || err "Cannot detect OS: /etc/os-release missing."
  # shellcheck disable=SC1091
  source /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_ID_LIKE="${ID_LIKE:-}"
  OS_VER="${VERSION_ID:-0}"
  OS_PRETTY="${PRETTY_NAME:-$OS_ID $OS_VER}"

  info "OS: ${OS_PRETTY}"

  if command -v apt-get &>/dev/null; then
    PKG_FAMILY="deb"
    PKG_MGR="apt-get"
    # Prefer UBUNTU_CODENAME (set on Ubuntu), then VERSION_CODENAME (set on Debian/Ubuntu)
    CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
    # Fallback: derive from version
    if [[ -z "$CODENAME" ]]; then
      case "$OS_VER" in
        10) CODENAME="buster"   ;;
        11) CODENAME="bullseye" ;;
        12) CODENAME="bookworm" ;;
        20.04) CODENAME="focal"  ;;
        22.04) CODENAME="jammy"  ;;
        24.04) CODENAME="noble"  ;;
        *)  CODENAME="bookworm" ;;
      esac
      warn "Could not read codename from os-release, guessing: $CODENAME"
    fi
    WEB_USER="www-data"
    NGINX_SITES_DIR="/etc/nginx/sites-available"
    NGINX_CONF_DEST="/etc/nginx/sites-available/tvaritam"
    NGINX_ENABLED_LINK="/etc/nginx/sites-enabled/tvaritam"

  elif command -v dnf &>/dev/null; then
    PKG_FAMILY="rpm"; PKG_MGR="dnf"
    WEB_USER="nginx"
    NGINX_CONF_DEST="/etc/nginx/conf.d/tvaritam.conf"

  elif command -v yum &>/dev/null; then
    PKG_FAMILY="rpm"; PKG_MGR="yum"
    WEB_USER="nginx"
    NGINX_CONF_DEST="/etc/nginx/conf.d/tvaritam.conf"

  elif command -v zypper &>/dev/null; then
    PKG_FAMILY="suse"; PKG_MGR="zypper"
    WEB_USER="nginx"
    NGINX_CONF_DEST="/etc/nginx/conf.d/tvaritam.conf"

  else
    err "No supported package manager found (apt/dnf/yum/zypper)."
  fi

  ok "Package family: $PKG_FAMILY | Web user: $WEB_USER | Codename: ${CODENAME:-n/a}"
}

detect_os

# ╔══════════════════════════════════════════════════════════╗
# ║  2. PRE-FLIGHT CHECKS                                   ║
# ╚══════════════════════════════════════════════════════════╝
section "Pre-flight Checks"

preflight() {
  local fail=0

  # RAM check (min 900 MB)
  local ram_mb
  ram_mb=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
  if (( ram_mb < 900 )); then
    warn "Low RAM: ${ram_mb}MB (1 GB recommended for Kamailio + MySQL + Flask)"
  else
    ok "RAM: ${ram_mb}MB"
  fi

  # Disk check (min 4 GB free on /)
  local disk_gb
  disk_gb=$(df -BG / | awk 'NR==2{gsub("G","");print $4}')
  if (( disk_gb < 4 )); then
    warn "Low disk space: ${disk_gb}GB free on / (4 GB recommended)"
  else
    ok "Disk: ${disk_gb}GB free"
  fi

  # Internet connectivity
  if curl -fsSL --connect-timeout 8 https://deb.kamailio.org &>/dev/null \
  || wget -q --timeout=8 --spider https://deb.kamailio.org &>/dev/null; then
    ok "Internet: reachable"
  else
    warn "Cannot reach kamailio.org – check internet connectivity"
  fi

  # systemd
  systemctl --version &>/dev/null || err "systemd is required but not available."
  ok "systemd: available"

  # Python 3.8+
  if python3 -c "import sys; sys.exit(0 if sys.version_info>=(3,8) else 1)" 2>/dev/null; then
    ok "Python: $(python3 --version 2>&1 | awk '{print $2}')"
  else
    err "Python 3.8+ required. Current: $(python3 --version 2>&1). Install it and retry."
  fi

  # Ports 5060 / 80 in use?
  for port in 80 5060; do
    if ss -tulnp 2>/dev/null | grep -q ":${port} " || \
       netstat -tulnp 2>/dev/null | grep -q ":${port} "; then
      warn "Port $port is already in use – check for conflicts after install."
    fi
  done

  return $fail
}

preflight

# ╔══════════════════════════════════════════════════════════╗
# ║  3. INPUT COLLECTION & VALIDATION                       ║
# ╚══════════════════════════════════════════════════════════╝
section "Configuration"

validate_ip_or_host() {
  local v="$1"
  [[ "$v" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$|^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$ ]] \
    || { warn "Invalid IP/hostname: $v"; return 1; }
  return 0
}

validate_domain() {
  [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?\.[a-zA-Z]{2,}$ ]] \
    || { warn "Invalid domain: $1 (expected format: sip.example.com)"; return 1; }
  return 0
}

validate_pass() {
  (( ${#1} >= 8 )) || { warn "Password must be at least 8 characters."; return 1; }
  return 0
}

read_required() {
  # read_required VARNAME "Prompt" [validator_fn]
  local varname="$1" prompt="$2" fn="${3:-}" val=""
  while true; do
    read -rp "  $prompt: " val
    [[ -n "$val" ]] || { warn "Value cannot be empty."; continue; }
    if [[ -n "$fn" ]]; then
      "$fn" "$val" && break || continue
    else
      break
    fi
  done
  printf -v "$varname" '%s' "$val"
}

read_secret() {
  local varname="$1" prompt="$2" fn="${3:-}" val=""
  while true; do
    read -rsp "  $prompt: " val; echo
    [[ -n "$val" ]] || { warn "Value cannot be empty."; continue; }
    if [[ -n "$fn" ]]; then
      "$fn" "$val" && break || continue
    else
      break
    fi
  done
  printf -v "$varname" '%s' "$val"
}

read_required SRV_IP      "Server public IP or hostname     " validate_ip_or_host
read_required SIP_DOMAIN  "SIP domain (e.g. sip.domain.com)" validate_domain
read_secret   MYSQL_ROOT  "MySQL root password (min 8 chars)" validate_pass
read_secret   KAM_DB_PASS "Kamailio DB password (min 8 chars)" validate_pass
read_secret   ADMIN_PASS  "Admin web GUI password (min 8 ch)" validate_pass

read -rp "  Enable SIP TLS/SRTP? [y/N]: " USE_TLS;  USE_TLS="${USE_TLS,,}"
read -rp "  Request Let's Encrypt SSL cert? [y/N]: " USE_CERT; USE_CERT="${USE_CERT,,}"

read_required WEB_DOMAIN "Nginx web domain (e.g. gui.sip.com)" validate_domain

echo
info "Configuration collected – starting installation."

# ╔══════════════════════════════════════════════════════════╗
# ║  4. PACKAGE MANAGER ABSTRACTION                         ║
# ╚══════════════════════════════════════════════════════════╝
pkg_update() {
  case "$PKG_FAMILY" in
    deb)  export DEBIAN_FRONTEND=noninteractive; apt-get update -qq ;;
    rpm)  $PKG_MGR check-update -q || true ;;     # exits non-zero if updates exist
    suse) zypper refresh -q ;;
  esac
}

pkg_install() {
  case "$PKG_FAMILY" in
    deb)  export DEBIAN_FRONTEND=noninteractive
          apt-get install -y --no-install-recommends "$@" ;;
    rpm)  $PKG_MGR install -y "$@" ;;
    suse) zypper install -y "$@" ;;
  esac
}

pkg_install_if_missing() {
  local pkg="$1"
  case "$PKG_FAMILY" in
    deb)  dpkg -s "$pkg" &>/dev/null || pkg_install "$pkg" ;;
    rpm)  rpm -q "$pkg" &>/dev/null  || pkg_install "$pkg" ;;
    suse) rpm -q "$pkg" &>/dev/null  || pkg_install "$pkg" ;;
  esac
}

# ╔══════════════════════════════════════════════════════════╗
# ║  5. SYSTEM PACKAGES                                     ║
# ╚══════════════════════════════════════════════════════════╝
section "Installing System Packages"

pkg_update

case "$PKG_FAMILY" in
  deb)
    pkg_install \
      gnupg2 curl wget lsb-release ca-certificates apt-transport-https \
      build-essential git unzip net-tools dnsutils iproute2 \
      python3 python3-pip python3-venv python3-dev \
      mariadb-server libmariadb-dev libmariadb-dev-compat \
      nginx certbot python3-certbot-nginx \
      sngrep tcpdump
    ;;
  rpm)
    # Enable EPEL on RHEL-family
    if [[ "$OS_ID" =~ ^(centos|rhel|rocky|almalinux)$ ]] || \
       [[ "$OS_ID_LIKE" =~ rhel ]] || [[ "$OS_ID_LIKE" =~ centos ]]; then
      pkg_install epel-release || true
      # Enable CodeReady Builder (CRB) / PowerTools for extra packages
      $PKG_MGR config-manager --set-enabled crb        2>/dev/null || \
      $PKG_MGR config-manager --set-enabled powertools  2>/dev/null || \
      $PKG_MGR config-manager --set-enabled codeready-builder-for-rhel-"${OS_VER%%.*}"-rhui-rpms 2>/dev/null || true
    fi
    pkg_install \
      gnupg2 curl wget ca-certificates \
      gcc make git unzip net-tools bind-utils iproute \
      python3 python3-pip python3-devel \
      mariadb-server mariadb-devel \
      nginx \
      tcpdump
    # python3-venv equivalent on RPM
    pkg_install python3-virtualenv 2>/dev/null || \
      python3 -m pip install --quiet virtualenv
    # certbot (may need snap on older RHEL)
    pkg_install certbot python3-certbot-nginx 2>/dev/null || \
      pkg_install certbot 2>/dev/null || \
      warn "certbot not available via $PKG_MGR – install via snap if needed: snap install --classic certbot"
    ;;
  suse)
    zypper addrepo -f \
      "https://download.opensuse.org/repositories/network:telephony/openSUSE_Leap_${OS_VER}/" \
      telephony 2>/dev/null || true
    zypper refresh -q || true
    pkg_install \
      gpg2 curl wget ca-certificates \
      gcc make git unzip net-tools bind-utils iproute2 \
      python3 python3-pip python3-virtualenv \
      mariadb mariadb-devel \
      nginx \
      tcpdump
    ;;
esac

ok "Base system packages installed."

# ╔══════════════════════════════════════════════════════════╗
# ║  6. KAMAILIO REPOSITORY + PACKAGES                      ║
# ╚══════════════════════════════════════════════════════════╝
section "Adding Kamailio 5.8 Repository"

add_kamailio_repo_deb() {
  # Validate/map codename to one supported by the Kamailio repo
  local cn="$CODENAME"
  case "$cn" in
    buster|bullseye|bookworm|focal|jammy) ;;
    noble)
      warn "Ubuntu Noble (24.04) – using jammy Kamailio packages as fallback"
      cn="jammy" ;;
    *)
      warn "Codename '$cn' not in Kamailio repo – using bookworm"
      cn="bookworm" ;;
  esac

  local KEY_URL="https://deb.kamailio.org/kamailiodebkey.gpg"
  local TMP_KEY; TMP_KEY=$(mktemp /tmp/kamailio-key.XXXXXX)
  local KEY_OK=0

  if curl -fsSL --connect-timeout 15 --retry 3 "$KEY_URL" -o "$TMP_KEY" 2>/dev/null; then
    KEY_OK=1
  elif wget -qO "$TMP_KEY" "$KEY_URL" 2>/dev/null; then
    KEY_OK=1
  fi

  if (( KEY_OK )); then
    # Handle both armored and binary GPG keys
    if file "$TMP_KEY" 2>/dev/null | grep -q "PGP public key"; then
      cp "$TMP_KEY" /usr/share/keyrings/kamailio.gpg
    else
      gpg --batch --no-tty --dearmor \
        -o /usr/share/keyrings/kamailio.gpg "$TMP_KEY" 2>/dev/null \
        || cp "$TMP_KEY" /usr/share/keyrings/kamailio.gpg
    fi
    ok "Kamailio GPG key installed"
  else
    warn "Could not fetch Kamailio GPG key – packages may fail to verify."
    touch /usr/share/keyrings/kamailio.gpg
  fi
  rm -f "$TMP_KEY"

  echo "deb [signed-by=/usr/share/keyrings/kamailio.gpg] \
https://deb.kamailio.org/kamailio58 ${cn} main" \
    > /etc/apt/sources.list.d/kamailio.list
  apt-get update -qq 2>/dev/null || warn "Kamailio repo update failed – will use distro packages."
}

add_kamailio_repo_rpm() {
  local ver_major="${OS_VER%%.*}"
  local os_tag

  case "$OS_ID" in
    fedora)                          os_tag="fedora";;
    centos|rhel|rocky|almalinux)    os_tag="el";;
    *)                               os_tag="el";;
  esac

  local REPO_URL="https://rpm.kamailio.org/stable/kamailio-5.8-${os_tag}${ver_major}.repo"
  step "Fetching: $REPO_URL"

  if curl -fsSL --connect-timeout 15 --retry 3 \
       "$REPO_URL" -o /etc/yum.repos.d/kamailio.repo 2>/dev/null || \
     wget -qO /etc/yum.repos.d/kamailio.repo "$REPO_URL" 2>/dev/null; then
    ok "Kamailio RPM repo configured"
    $PKG_MGR check-update -q || true
  else
    warn "Could not fetch Kamailio RPM repo – will try distro packages."
  fi
}

case "$PKG_FAMILY" in
  deb)  add_kamailio_repo_deb ;;
  rpm)  add_kamailio_repo_rpm ;;
  suse) : ;;   # already added telephony repo above
esac

section "Installing Kamailio 5.8"

case "$PKG_FAMILY" in
  deb)
    pkg_install \
      kamailio kamailio-mysql-modules kamailio-tls-modules \
      kamailio-websocket-modules kamailio-presence-modules \
      kamailio-utils-modules kamailio-json-modules \
      kamailio-outbound-modules kamailio-extra-modules
    ;;
  rpm)
    # RPM package names differ: no -modules suffix, shorter names
    pkg_install \
      kamailio kamailio-mysql kamailio-tls \
      kamailio-websocket kamailio-presence \
      kamailio-utils kamailio-json \
      kamailio-outbound kamailio-extras 2>/dev/null || \
    pkg_install kamailio kamailio-mysql kamailio-tls || \
      err "Failed to install Kamailio. Check repo: /etc/yum.repos.d/kamailio.repo"
    ;;
  suse)
    pkg_install \
      kamailio kamailio-mysql kamailio-tls \
      kamailio-websocket kamailio-presence || \
      err "Failed to install Kamailio on SUSE – add telephony repo manually."
    ;;
esac

command -v kamdbctl &>/dev/null || err "kamdbctl not found after Kamailio install – check package installation."
ok "Kamailio installed: $(kamailio -v 2>&1 | head -1 | tr -d '\n')"

# ╔══════════════════════════════════════════════════════════╗
# ║  7. DATABASE SETUP                                      ║
# ╚══════════════════════════════════════════════════════════╝
section "Configuring MariaDB / MySQL"

# Start DB service – try common service names
start_db_service() {
  for svc in mariadb mysql mysqld; do
    if systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -q "${svc}"; then
      systemctl enable --now "$svc" 2>/dev/null && { DB_SERVICE="$svc"; return 0; }
    fi
  done
  err "Could not start MariaDB/MySQL service. Install mariadb-server and retry."
}

start_db_service
ok "Database service: $DB_SERVICE"

# Wait up to 30 s for MariaDB to be ready
info "Waiting for database to be ready..."
RETRIES=30
until mysqladmin ping --silent 2>/dev/null; do
  (( RETRIES-- > 0 )) || err "Database did not become ready in 30 seconds."
  sleep 1
done
ok "Database is responding"

# Set root password safely.
# Handle three cases: (1) no root password yet, (2) root uses unix_socket plugin, (3) password already set
set_root_password() {
  local pass="$1"

  # Case 1: passwordless root (fresh MariaDB install on Debian/Ubuntu)
  if mysql -u root --connect-timeout=5 -e "SELECT 1;" &>/dev/null 2>&1; then
    info "Setting MySQL root password..."
    mysql -u root <<SQL
ALTER USER IF EXISTS 'root'@'localhost' IDENTIFIED BY '${pass}';
UPDATE mysql.user SET authentication_string=PASSWORD('${pass}'),plugin='mysql_native_password'
  WHERE User='root' AND Host='localhost' AND authentication_string='';
FLUSH PRIVILEGES;
SQL
    ok "MySQL root password set"
    return
  fi

  # Case 2: password already matches
  if mysql -u root -p"${pass}" --connect-timeout=5 -e "SELECT 1;" &>/dev/null 2>&1; then
    ok "MySQL root password already configured"
    return
  fi

  # Case 3: unix_socket / auth_socket (newer Debian/Ubuntu MariaDB)
  if sudo -u root mysql --connect-timeout=5 -e "SELECT 1;" &>/dev/null 2>&1; then
    info "Setting MySQL root password via unix socket..."
    sudo -u root mysql <<SQL
ALTER USER IF EXISTS 'root'@'localhost' IDENTIFIED BY '${pass}';
FLUSH PRIVILEGES;
SQL
    ok "MySQL root password set via unix socket"
    return
  fi

  warn "Could not configure MySQL root password automatically."
  warn "Run manually: mysql -u root -e \"ALTER USER 'root'@'localhost' IDENTIFIED BY 'yourpass';\""
}

set_root_password "$MYSQL_ROOT"

# Create Kamailio DB + user (idempotent)
mysql -u root -p"${MYSQL_ROOT}" --connect-timeout=10 <<SQL
CREATE DATABASE IF NOT EXISTS kamailio
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'kamailio'@'localhost'
  IDENTIFIED BY '${KAM_DB_PASS}';
GRANT ALL PRIVILEGES ON kamailio.* TO 'kamailio'@'localhost';
FLUSH PRIVILEGES;
SQL
ok "Database 'kamailio' and user ready"

# ╔══════════════════════════════════════════════════════════╗
# ║  8. KAMAILIO DATABASE SCHEMA                            ║
# ╚══════════════════════════════════════════════════════════╝
section "Initialising Kamailio Database Schema"

# Check if schema already exists
SCHEMA_EXISTS=0
mysql -u kamailio -p"${KAM_DB_PASS}" kamailio \
  -e "SHOW TABLES LIKE 'subscriber';" 2>/dev/null | grep -q subscriber \
  && SCHEMA_EXISTS=1

if (( SCHEMA_EXISTS )); then
  ok "Schema already present – skipping import."
else
  # Find SQL scripts directory
  SCRIPTS_DIR=""
  for d in \
    /usr/share/kamailio/mysql \
    /usr/share/kamailio/db_mysql \
    /usr/lib/kamailio/kamdbctl \
    /usr/share/doc/kamailio; do
    [[ -f "$d/standard-create.sql" ]] && { SCRIPTS_DIR="$d"; break; }
  done

  if [[ -n "$SCRIPTS_DIR" ]]; then
    info "Importing schema from $SCRIPTS_DIR ..."
    mysql -u kamailio -p"${KAM_DB_PASS}" kamailio < "${SCRIPTS_DIR}/standard-create.sql"
    # Import optional module tables
    for mod in presence dialog dispatcher auth_db usrloc acc permissions; do
      sql="${SCRIPTS_DIR}/${mod}-create.sql"
      [[ -f "$sql" ]] && \
        mysql -u kamailio -p"${KAM_DB_PASS}" kamailio < "$sql" 2>/dev/null || true
    done
    ok "Schema imported from SQL files"
  else
    # Fall back to kamdbctl (writes its own temp config)
    info "Falling back to kamdbctl create ..."
    TMPCONF=$(mktemp)
    cat > "$TMPCONF" <<EOF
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
    KAMDBCTL_MYCONFIG="$TMPCONF" kamdbctl create <<< "yes" 2>/dev/null \
      && ok "Schema created via kamdbctl" \
      || warn "kamdbctl failed – schema may need manual import."
    rm -f "$TMPCONF"
  fi
fi

# ╔══════════════════════════════════════════════════════════╗
# ║  9. DIRECTORIES                                         ║
# ╚══════════════════════════════════════════════════════════╝
section "Creating TVARITAM Directories"
INSTALL_DIR=/opt/tvaritam
mkdir -p "${INSTALL_DIR}"/{gui,config,logs,ssl}
mkdir -p /etc/kamailio
ok "Directories: $INSTALL_DIR"

# ╔══════════════════════════════════════════════════════════╗
# ║  10. KAMAILIO CONFIGURATION                             ║
# ╚══════════════════════════════════════════════════════════╝
section "Writing Kamailio Configuration"

[[ -f "${SCRIPT_DIR}/kamailio/configs/kamailio.cfg" ]] \
  || err "kamailio.cfg not found in ${SCRIPT_DIR}/kamailio/configs/"

cp -f "${SCRIPT_DIR}/kamailio/configs/kamailio.cfg" /etc/kamailio/kamailio.cfg
[[ "$USE_TLS" == "y" ]] && \
  cp -f "${SCRIPT_DIR}/kamailio/configs/tls.cfg" /etc/kamailio/tls.cfg

sed -i \
  -e "s|__SRV_IP__|${SRV_IP}|g" \
  -e "s|__SIP_DOMAIN__|${SIP_DOMAIN}|g" \
  -e "s|__KAM_DB_PASS__|${KAM_DB_PASS}|g" \
  /etc/kamailio/kamailio.cfg

if [[ "$USE_TLS" == "y" ]]; then
  sed -i 's|#!define WITH_TLS||' /etc/kamailio/kamailio.cfg
  [[ -f /etc/kamailio/tls.cfg ]] && \
    sed -i \
      -e "s|__SRV_IP__|${SRV_IP}|g" \
      -e "s|__SIP_DOMAIN__|${SIP_DOMAIN}|g" \
      /etc/kamailio/tls.cfg
fi

# Ensure kamailio system user exists
id kamailio &>/dev/null \
  || useradd -r -M -s /usr/sbin/nologin -c "Kamailio SIP Server" kamailio

chown -R kamailio:kamailio /etc/kamailio

# Validate config syntax before starting
if kamailio -c -f /etc/kamailio/kamailio.cfg &>/dev/null; then
  ok "Kamailio config syntax OK"
else
  warn "Kamailio config has warnings – check: kamailio -c -f /etc/kamailio/kamailio.cfg"
fi

systemctl enable --now kamailio \
  && ok "Kamailio service started" \
  || warn "Kamailio failed to start – check: journalctl -u kamailio -n 50"

# ╔══════════════════════════════════════════════════════════╗
# ║  11. PYTHON VENV + FLASK APP                            ║
# ╚══════════════════════════════════════════════════════════╝
section "Setting Up TVARITAM Web GUI"

# Create virtual environment (handle distros without built-in venv)
if python3 -m venv --help &>/dev/null; then
  python3 -m venv "${INSTALL_DIR}/venv"
elif python3 -m virtualenv --help &>/dev/null; then
  python3 -m virtualenv "${INSTALL_DIR}/venv"
else
  pip3 install --quiet virtualenv
  python3 -m virtualenv "${INSTALL_DIR}/venv"
fi

# shellcheck disable=SC1090
source "${INSTALL_DIR}/venv/bin/activate"
pip install -q --upgrade pip setuptools wheel
pip install -q \
  flask flask-login flask-sqlalchemy \
  flask-wtf wtforms pymysql cryptography \
  gunicorn python-dotenv requests
deactivate

# Deploy app files
[[ -f "${SCRIPT_DIR}/gui/app.py" ]] \
  || err "gui/app.py not found in ${SCRIPT_DIR}/gui/"
cp -rf "${SCRIPT_DIR}/gui/"* "${INSTALL_DIR}/gui/"

# Generate .env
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

# Ensure web user exists
id "$WEB_USER" &>/dev/null \
  || useradd -r -M -s /usr/sbin/nologin "$WEB_USER" 2>/dev/null || true

chown -R "${WEB_USER}:${WEB_USER}" "${INSTALL_DIR}"
ok "Web GUI installed at $INSTALL_DIR"

# ╔══════════════════════════════════════════════════════════╗
# ║  12. SYSTEMD SERVICE                                    ║
# ╚══════════════════════════════════════════════════════════╝
section "Creating systemd Service"

DB_UNIT="mariadb.service"
[[ "$DB_SERVICE" == "mysql" ]] && DB_UNIT="mysql.service"

cat > /etc/systemd/system/tvaritam.service <<UNIT
[Unit]
Description=TVARITAM – Kamailio Web Management Interface
After=network.target ${DB_UNIT}
Requires=network.target

[Service]
Type=simple
User=${WEB_USER}
Group=${WEB_USER}
WorkingDirectory=${INSTALL_DIR}/gui
EnvironmentFile=${INSTALL_DIR}/gui/.env
ExecStart=${INSTALL_DIR}/venv/bin/gunicorn \\
  --workers 4 \\
  --bind 127.0.0.1:5000 \\
  --timeout 120 \\
  --access-logfile ${INSTALL_DIR}/logs/access.log \\
  --error-logfile  ${INSTALL_DIR}/logs/error.log \\
  app:app
Restart=always
RestartSec=5
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now tvaritam \
  && ok "TVARITAM service started" \
  || warn "TVARITAM failed to start – check: journalctl -u tvaritam -n 50"

# ╔══════════════════════════════════════════════════════════╗
# ║  13. NGINX                                              ║
# ╚══════════════════════════════════════════════════════════╝
section "Configuring Nginx"

systemctl enable --now nginx

NGINX_VHOST="server {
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
        proxy_connect_timeout 10s;
    }

    location /static/ {
        alias ${INSTALL_DIR}/gui/static/;
        expires 7d;
        add_header Cache-Control \"public, immutable\";
    }
}"

# Write config to the appropriate location for this distro
echo "$NGINX_VHOST" > "$NGINX_CONF_DEST"

# Debian/Ubuntu: enable via symlink and disable default
if [[ "$PKG_FAMILY" == "deb" ]]; then
  mkdir -p /etc/nginx/sites-enabled
  ln -sf "$NGINX_CONF_DEST" "${NGINX_ENABLED_LINK}"
  rm -f /etc/nginx/sites-enabled/default
else
  # RPM/SUSE: remove default.conf if it has a default server block
  if [[ -f /etc/nginx/conf.d/default.conf ]]; then
    mv /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.bak
    info "Renamed default.conf to default.conf.bak"
  fi
fi

# On SELinux systems, allow Nginx to proxy to local ports
if command -v setsebool &>/dev/null; then
  setsebool -P httpd_can_network_connect 1 2>/dev/null \
    && ok "SELinux: httpd_can_network_connect enabled" || true
fi

nginx -t && systemctl reload nginx \
  && ok "Nginx configured and reloaded" \
  || warn "Nginx config test failed – check: nginx -t"

# ╔══════════════════════════════════════════════════════════╗
# ║  14. SSL CERTIFICATE (OPTIONAL)                         ║
# ╚══════════════════════════════════════════════════════════╝
if [[ "$USE_CERT" == "y" ]]; then
  section "Requesting Let's Encrypt SSL Certificate"

  if ! command -v certbot &>/dev/null; then
    warn "certbot not found. Attempting snap install..."
    if command -v snap &>/dev/null; then
      snap install core 2>/dev/null || true
      snap refresh core 2>/dev/null || true
      snap install --classic certbot 2>/dev/null \
        && ln -sf /snap/bin/certbot /usr/bin/certbot \
        && snap set certbot trust-plugin-with-root=ok 2>/dev/null || true
    else
      warn "snap not available. Install certbot manually and re-run certbot --nginx -d ${WEB_DOMAIN}"
    fi
  fi

  if command -v certbot &>/dev/null; then
    certbot --nginx -d "${WEB_DOMAIN}" --non-interactive \
      --agree-tos -m "admin@${SIP_DOMAIN}" \
      && ok "SSL certificate installed for ${WEB_DOMAIN}" \
      || warn "Certbot failed. Run manually: certbot --nginx -d ${WEB_DOMAIN}"
  fi
fi

# ╔══════════════════════════════════════════════════════════╗
# ║  15. FIREWALL                                           ║
# ╚══════════════════════════════════════════════════════════╝
section "Configuring Firewall"

open_ports_ufw() {
  ufw allow 22/tcp   comment "SSH"    2>/dev/null || ufw allow 22/tcp
  ufw allow 80/tcp   comment "HTTP"   2>/dev/null || ufw allow 80/tcp
  ufw allow 443/tcp  comment "HTTPS"  2>/dev/null || ufw allow 443/tcp
  ufw allow 5060/udp comment "SIP-UDP" 2>/dev/null || ufw allow 5060/udp
  ufw allow 5060/tcp comment "SIP-TCP" 2>/dev/null || ufw allow 5060/tcp
  ufw allow 5061/tcp comment "SIP-TLS" 2>/dev/null || ufw allow 5061/tcp
  ufw allow 10000:20000/udp comment "RTP" 2>/dev/null || ufw allow 10000:20000/udp
  ufw --force enable
  ok "ufw rules applied"
}

open_ports_firewalld() {
  systemctl enable --now firewalld
  firewall-cmd --permanent --add-service=ssh
  firewall-cmd --permanent --add-service=http
  firewall-cmd --permanent --add-service=https
  firewall-cmd --permanent --add-port=5060/udp
  firewall-cmd --permanent --add-port=5060/tcp
  firewall-cmd --permanent --add-port=5061/tcp
  firewall-cmd --permanent --add-port=10000-20000/udp
  firewall-cmd --reload
  ok "firewalld rules applied"
}

open_ports_iptables() {
  local ipt="iptables"
  command -v ip6tables &>/dev/null && IP6=1 || IP6=0
  for proto in tcp udp; do
    $ipt -C INPUT -p $proto --dport 22 -j ACCEPT 2>/dev/null \
      || $ipt -I INPUT -p $proto --dport 22 -j ACCEPT
  done
  $ipt -C INPUT -p tcp --dport 80 -j ACCEPT  2>/dev/null || $ipt -I INPUT -p tcp --dport 80 -j ACCEPT
  $ipt -C INPUT -p tcp --dport 443 -j ACCEPT 2>/dev/null || $ipt -I INPUT -p tcp --dport 443 -j ACCEPT
  $ipt -C INPUT -p udp --dport 5060 -j ACCEPT 2>/dev/null || $ipt -I INPUT -p udp --dport 5060 -j ACCEPT
  $ipt -C INPUT -p tcp --dport 5060 -j ACCEPT 2>/dev/null || $ipt -I INPUT -p tcp --dport 5060 -j ACCEPT
  $ipt -C INPUT -p tcp --dport 5061 -j ACCEPT 2>/dev/null || $ipt -I INPUT -p tcp --dport 5061 -j ACCEPT
  $ipt -C INPUT -p udp -m multiport --dports 10000:20000 -j ACCEPT 2>/dev/null \
    || $ipt -I INPUT -p udp -m multiport --dports 10000:20000 -j ACCEPT
  # Persist
  mkdir -p /etc/iptables
  iptables-save > /etc/iptables/rules.v4 2>/dev/null \
    || service iptables save 2>/dev/null \
    || true
  ok "iptables rules applied"
}

if command -v ufw &>/dev/null; then
  open_ports_ufw
elif command -v firewall-cmd &>/dev/null; then
  open_ports_firewalld
elif command -v iptables &>/dev/null; then
  open_ports_iptables
else
  warn "No firewall tool found. Open these ports manually:"
  warn "  TCP: 22, 80, 443, 5060, 5061"
  warn "  UDP: 5060, 10000-20000"
fi

# ╔══════════════════════════════════════════════════════════╗
# ║  16. FINAL VERIFICATION                                 ║
# ╚══════════════════════════════════════════════════════════╝
section "Verifying Services"

check_service() {
  local svc="$1" label="$2"
  if systemctl is-active --quiet "$svc"; then
    ok "${label}: running"
  else
    warn "${label}: not active – check: journalctl -u ${svc} -n 30"
  fi
}

sleep 2   # give services a moment to stabilise
check_service kamailio   "Kamailio"
check_service tvaritam   "TVARITAM GUI"
check_service nginx      "Nginx"
check_service "$DB_SERVICE" "Database ($DB_SERVICE)"

# ╔══════════════════════════════════════════════════════════╗
# ║  17. SUMMARY                                            ║
# ╚══════════════════════════════════════════════════════════╝
section "Installation Complete"
echo -e "${GREEN}${BOLD}"
echo "  ╔══════════════════════════════════════════════════════╗"
echo "  ║           TVARITAM.COM – Ready!                      ║"
echo "  ╠══════════════════════════════════════════════════════╣"
printf "  ║  Web GUI      : http://%-29s║\n" "${WEB_DOMAIN}"
printf "  ║  SIP UDP/TCP  : %-36s║\n" "${SRV_IP}:5060"
[[ "$USE_TLS" == "y" ]] && \
printf "  ║  SIP TLS      : %-36s║\n" "${SRV_IP}:5061"
printf "  ║  Admin login  : %-36s║\n" "admin"
printf "  ║  OS detected  : %-36s║\n" "${OS_PRETTY:0:36}"
printf "  ║  Install log  : %-36s║\n" "${LOG}"
echo "  ╚══════════════════════════════════════════════════════╝"
echo -e "${NC}"

info "Services managed by systemd: kamailio  tvaritam  nginx  ${DB_SERVICE}"
info "Status:    systemctl status tvaritam kamailio nginx ${DB_SERVICE}"
info "GUI logs:  journalctl -u tvaritam -f"
info "SIP logs:  journalctl -u kamailio -f"
