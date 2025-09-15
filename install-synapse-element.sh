#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# install-synapse-element.sh
# Interactive installer for Matrix Synapse + Element Web (Ubuntu 24.04)
# Run as root (or via sudo)

msg(){ echo -e "\n==> $*"; }
err(){ echo -e "\nERROR: $*" >&2; }

if [[ $EUID -ne 0 ]]; then
  err "Запустите скрипт от root или через sudo."
  exit 1
fi

read -rp "Домен для Synapse (например chat.example.com): " DOMAIN
if [[ -z "$DOMAIN" ]]; then err "Домен обязателен."; exit 1; fi

read -rp "Домен для Element (оставьте пустым, чтобы использовать тот же): " ELEMENT_DOMAIN
ELEMENT_DOMAIN="${ELEMENT_DOMAIN:-$DOMAIN}"

read -rp "Email для Let's Encrypt (уведомления, восстановления): " LETSENCRYPT_EMAIL
read -rp "Часовой пояс (например Europe/Moscow) [Europe/Moscow]: " TZVAL
TZVAL="${TZVAL:-Europe/Moscow}"

read -rp "Установить Element Web (статический сайт) вместе с Synapse? (y/N): " INS_ELEMENT
INS_ELEMENT="${INS_ELEMENT:-n}"

msg "Обновление системы и установка необходимых пакетов..."
export DEBIAN_FRONTEND=noninteractive
apt update
apt upgrade -y
apt install -y curl gnupg ca-certificates lsb-release apt-transport-https software-properties-common unzip

msg "Добавляем репозиторий matrix.org и устанавливаем matrix-synapse..."
# add matrix.org apt repo (official)
curl -fsSL https://packages.matrix.org/debian/matrix-org-archive-keyring.gpg | gpg --dearmor -o /usr/share/keyrings/matrix-org-archive-keyring.gpg 2>/dev/null || true
echo "deb [signed-by=/usr/share/keyrings/matrix-org-archive-keyring.gpg] https://packages.matrix.org/debian/ $(lsb_release -cs) main" \
  > /etc/apt/sources.list.d/matrix-org.list
apt update

msg "Устанавливаем matrix-synapse-py3 (установщик запросит server name при необходимости)..."
apt install -y matrix-synapse-py3 nginx certbot python3-certbot-nginx

msg "Устанавливаем systemd-tz"
timedatectl set-timezone "$TZVAL" || true

# ensure directories
mkdir -p /var/www/element
chown -R root:root /var/www/element

msg "Генерируем простой nginx конфиг для Synapse и (опционально) Element..."

SITES_DIR="/etc/nginx/sites-available"
CONF_SYNAPSE="${SITES_DIR}/${DOMAIN}.conf"
CONF_ELEMENT="${SITES_DIR}/${ELEMENT_DOMAIN}.conf"

# Synapse nginx config
cat > "$CONF_SYNAPSE" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }

    location /_matrix {
        proxy_pass http://localhost:8008;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Host \$host;
        proxy_buffering off;
    }

    location / {
        proxy_pass http://localhost:8008;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Host \$host;
        proxy_buffering off;
    }
}
EOF

mkdir -p /var/www/letsencrypt
ln -sf "$CONF_SYNAPSE" /etc/nginx/sites-enabled/

if [[ "$INS_ELEMENT" =~ ^[Yy] ]]; then
  # Element nginx config (serve static files)
  cat > "$CONF_ELEMENT" <<EOF
server {
    listen 80;
    server_name ${ELEMENT_DOMAIN};

    location /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }

    location / {
        root /var/www/element;
        index index.html;
        try_files \$uri \$uri/ /index.html;
    }
}
EOF
  ln -sf "$CONF_ELEMENT" /etc/nginx/sites-enabled/
fi

# disable default site
rm -f /etc/nginx/sites-enabled/default || true

msg "Перезапускаем nginx..."
nginx -t || true
systemctl restart nginx

# If Element requested — download latest element-web tarball from Github releases
if [[ "$INS_ELEMENT" =~ ^[Yy] ]]; then
  msg "Загружаем последнюю сборку Element Web и распаковываем в /var/www/element ..."
  TMPDIR="$(mktemp -d)"
  # common downloadable latest release URL (GitHub provides 'latest/download' endpoint)
  TARURL="https://github.com/vector-im/element-web/releases/latest/download/element-web.tar.gz"
  if curl -fsSL -o "${TMPDIR}/element-web.tar.gz" "$TARURL"; then
    tar -xzf "${TMPDIR}/element-web.tar.gz" -C /var/www/element --strip-components=1 || true
    chown -R www-data:www-data /var/www/element || true
    rm -rf "$TMPDIR"
    msg "Element Web размещён в /var/www/element"
  else
    err "Не удалось скачать element-web по ${TARURL}. Проверьте подключение к интернету и скачайте вручную."
  fi
fi

msg "Получаем TLS сертификаты через certbot (Let's Encrypt)..."
# certbot will edit nginx config automatically if using --nginx; we made plain http configs.
certbot --nginx -n --agree-tos --email "$LETSENCRYPT_EMAIL" -d "$DOMAIN" -d "$ELEMENT_DOMAIN" || \
  { err "Certbot не смог автоматически выписать сертификаты. Запусти:\n  sudo certbot --nginx -d $DOMAIN -d $ELEMENT_DOMAIN"; }

msg "Проверяем, что Synapse запущен..."
systemctl restart matrix-synapse
sleep 3
systemctl status matrix-synapse --no-pager

cat <<EOF

Установка завершена (или почти завершена). Что дальше:
 - Synapse config: /etc/matrix-synapse/homeserver.yaml
 - Если Synapse ещё не сгенерировал конфиг, пакет мог задать вопрос при установке; при проблемах посмотрите:
     journalctl -u matrix-synapse -b --no-pager
     tail -n 200 /var/log/matrix-synapse/homeserver.log || true

 - Чтобы создать администратора вручную:
     sudo register_new_matrix_user -c /etc/matrix-synapse/homeserver.yaml http://localhost:8008

 - Element: посещайте https://${ELEMENT_DOMAIN} (или https://${DOMAIN} если не делали отдельный)
 - Если у тебя IDN/кириллический домен — преобразуй его в punycode (xn--...) перед запуском certbot.

Если хочешь, я подготовлю README и инструкцию по созданию админа и по бэкапам, и помогу залить скрипт в GitHub.

EOF
