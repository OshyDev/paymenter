#!/usr/bin/env bash
set -Eeuo pipefail

# Paymenter installer for Debian, Ubuntu and CentOS/RHEL
# Run as root: bash setup-paymenter.sh

PAYMENTER_DIR="/var/www/paymenter"
PAYMENTER_ARCHIVE="paymenter.tar.gz"

info() { printf '\033[1;32m[Paymenter]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[Warning]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[Error]\033[0m %s\n' "$*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  die "Run this installer as root (for example: sudo bash setup-paymenter.sh)."
fi

command -v curl >/dev/null 2>&1 || die "curl is required."

if [[ -r /etc/os-release ]]; then
  . /etc/os-release
else
  die "Could not detect the Linux distribution."
fi

OS_ID="${ID:-}"
OS_LIKE="${ID_LIKE:-}"

ask() {
  local prompt="$1" default="${2:-}" value=""
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " value
    printf '%s' "${value:-$default}"
  else
    read -r -p "$prompt: " value
    printf '%s' "$value"
  fi
}

ask_secret() {
  local prompt="$1" value=""
  read -r -s -p "$prompt: " value
  printf '\n' >&1
  printf '%s' "$value"
}

install_debian_dependencies() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates apt-transport-https curl gnupg lsb-release software-properties-common \
    mariadb-server nginx redis-server git unzip tar

  if apt-cache policy php8.3-fpm | grep -q "Candidate:"; then
    apt-get install -y php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip,intl,redis}
  else
    apt-get install -y -o Dpkg::Options::="--force-confold" software-properties-common
    add-apt-repository -y ppa:ondrej/php
    apt-get update
    apt-get install -y php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip,intl,redis}
  fi
}

install_centos_dependencies() {
  dnf -y install epel-release
  dnf -y install dnf-utils curl git unzip tar

  dnf -y install https://rpms.remirepo.net/enterprise/remi-release-$(rpm -E '%{rhel}').rpm
  dnf -y module reset php 2>/dev/null || true
  dnf -y module enable php:remi-8.3 2>/dev/null || true

  dnf -y install nginx mariadb-server redis \
    php php-common php-cli php-gd php-mysqlnd php-mbstring php-bcmath php-xml php-fpm \
    php-curl php-zip php-intl php-pecl-redis
}

case "$OS_ID" in
  debian|ubuntu)
    install_debian_dependencies
    PHP_FPM="php8.3-fpm"
    WEB_USER="www-data"
    FPM_SOCKET="/run/php/php8.3-fpm.sock"
    ENABLE_WEBSERVER="systemctl enable --now nginx"
    ;;
  centos|rhel|rocky|almalinux)
    install_centos_dependencies
    PHP_FPM="php-fpm"
    WEB_USER="nginx"
    FPM_SOCKET="/run/php-fpm/www.sock"
    ENABLE_WEBSERVER="systemctl enable --now nginx"
    ;;
  *)
    if [[ "$OS_LIKE" == *debian* || "$OS_LIKE" == *ubuntu* ]]; then
      install_debian_dependencies
      PHP_FPM="php8.3-fpm"
      WEB_USER="www-data"
      FPM_SOCKET="/run/php/php8.3-fpm.sock"
    elif [[ "$OS_LIKE" == *rhel* || "$OS_LIKE" == *fedora* ]]; then
      install_centos_dependencies
      PHP_FPM="php-fpm"
      WEB_USER="nginx"
      FPM_SOCKET="/run/php-fpm/www.sock"
    else
      die "Unsupported operating system: ${PRETTY_NAME:-$OS_ID}"
    fi
    ;;
esac

systemctl enable --now mariadb 2>/dev/null || true
systemctl enable --now redis 2>/dev/null || true
systemctl enable --now redis-server 2>/dev/null || true
systemctl enable --now "$PHP_FPM"

info "Preparing ${PAYMENTER_DIR}"
mkdir -p "$PAYMENTER_DIR"
cd "$PAYMENTER_DIR"

if [[ -f "$PAYMENTER_ARCHIVE" ]]; then
  rm -f "$PAYMENTER_ARCHIVE"
fi

curl -fL --retry 3 -o "$PAYMENTER_ARCHIVE" \
  https://github.com/paymenter/paymenter/releases/latest/download/paymenter.tar.gz

tar -xzf "$PAYMENTER_ARCHIVE"
rm -f "$PAYMENTER_ARCHIVE"

chmod -R 755 storage bootstrap/cache 2>/dev/null || true

if [[ ! -f .env ]]; then
  cp .env.example .env
  php artisan key:generate --force
fi

DOMAIN=$(ask "Enter the domain name, without https://" "billing.example.com")
DB_PASSWORD=$(ask_secret "Enter a password for the Paymenter MariaDB user")

while [[ -z "$DB_PASSWORD" ]]; do
  warn "The database password cannot be empty."
  DB_PASSWORD=$(ask_secret "Enter a password for the Paymenter MariaDB user")
done

mysql <<SQL
CREATE DATABASE IF NOT EXISTS paymenter CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'paymenter'@'127.0.0.1' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER 'paymenter'@'127.0.0.1' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON paymenter.* TO 'paymenter'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

sed -i "s/^APP_URL=.*/APP_URL=http:\/\/${DOMAIN}/" .env
sed -i "s/^DB_CONNECTION=.*/DB_CONNECTION=mysql/" .env
sed -i "s/^DB_HOST=.*/DB_HOST=127.0.0.1/" .env
sed -i "s/^DB_PORT=.*/DB_PORT=3306/" .env
sed -i "s/^DB_DATABASE=.*/DB_DATABASE=paymenter/" .env
sed -i "s/^DB_USERNAME=.*/DB_USERNAME=paymenter/" .env
sed -i "s/^DB_PASSWORD=.*/DB_PASSWORD=${DB_PASSWORD}/" .env

php artisan migrate --force
php artisan storage:link 2>/dev/null || true
php artisan view:cache
php artisan config:cache

if [[ "$OS_ID" == debian || "$OS_ID" == ubuntu ]]; then
  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
  NGINX_CONF=/etc/nginx/sites-available/paymenter
  rm -f /etc/nginx/sites-enabled/default
else
  mkdir -p /etc/nginx/conf.d
  NGINX_CONF=/etc/nginx/conf.d/paymenter.conf
fi

cat > "$NGINX_CONF" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};
    root ${PAYMENTER_DIR}/public;
    index index.php;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ ^/index\.php(/|\$) {
        include fastcgi_params;
        fastcgi_pass unix:${FPM_SOCKET};
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
    }

    location ~ \.php\$ {
        return 404;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
NGINX

if [[ "$OS_ID" == debian || "$OS_ID" == ubuntu ]]; then
  ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/paymenter
fi

chown -R "$WEB_USER":"$WEB_USER" "$PAYMENTER_DIR"
chmod -R 755 "$PAYMENTER_DIR/storage" "$PAYMENTER_DIR/bootstrap/cache"

nginx -t
systemctl enable --now nginx
systemctl restart nginx
systemctl restart "$PHP_FPM"

CRON_ENTRY="* * * * * cd ${PAYMENTER_DIR} && php artisan schedule:run >> /dev/null 2>&1"
(crontab -l 2>/dev/null | grep -Fv "cd ${PAYMENTER_DIR}"; printf '%s\n' "$CRON_ENTRY") | crontab -

cat > /etc/systemd/system/paymenter-worker.service <<SERVICE
[Unit]
Description=Paymenter queue worker
After=network.target mariadb.service redis.service

[Service]
User=${WEB_USER}
WorkingDirectory=${PAYMENTER_DIR}
ExecStart=/usr/bin/php artisan queue:work --sleep=3 --tries=3 --max-time=3600
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable --now paymenter-worker.service

info "Paymenter has been installed in ${PAYMENTER_DIR}."
info "Open http://${DOMAIN} to complete any remaining web setup."
info "Create an administrator with: cd ${PAYMENTER_DIR} && php artisan app:user:create"
warn "Keep your database password secure."
warn "Configure HTTPS with Certbot or another TLS certificate provider before production use."
