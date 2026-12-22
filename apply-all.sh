#!/usr/bin/env bash
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true

# ==============================================================================
# Configuration (override via environment variables if needed)
# ==============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_NAME="${PROJECT_NAME:-wp-demo}"
TIME_ZONE="${TIME_ZONE:-Africa/Cairo}"
BUILD_DIR="${BUILD_DIR:-${SCRIPT_DIR}/build}"

WP_ZIP_URL="https://wordpress.org/latest.zip"
MYSQL_SOURCE_IMAGE="${MYSQL_SOURCE_IMAGE:-quay.io/sclorg/mysql-80-c9s:latest}"
PMA_BASE_IMAGE="${PMA_BASE_IMAGE:-docker.io/library/phpmyadmin:5.2.3-apache}"

# ==============================================================================
# Prerequisites & OpenShift Project
# ==============================================================================
for cmd in oc curl unzip openssl; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing tool: $cmd" >&2; exit 1; }
done

for f in \
  01-configmap.yaml \
  02-secret.yaml \
  03-imagestreams-builds.yaml \
  04-mysql.yaml \
  05-wordpress.yaml \
  06-phpmyadmin.yaml \
  07-access-window.yaml; do
  [[ -f "${SCRIPT_DIR}/${f}" ]] || { echo "ERROR: Missing manifest: ${SCRIPT_DIR}/${f}" >&2; exit 1; }
done

oc whoami >/dev/null 2>&1 || { echo "ERROR: Run 'oc login ...' first." >&2; exit 1; }

if oc get project "$PROJECT_NAME" >/dev/null 2>&1; then
  oc project "$PROJECT_NAME" >/dev/null
else
  oc new-project "$PROJECT_NAME" >/dev/null
fi
echo "==> Using OpenShift project: $PROJECT_NAME"

# ==============================================================================
# 1. ConfigMap & Secrets
# ==============================================================================
echo "==> Applying 01-configmap.yaml..."
oc apply -f "${SCRIPT_DIR}/01-configmap.yaml"

HAS_DB_SECRET=false
HAS_PMA_SECRET=false
oc get secret db-secret >/dev/null 2>&1 && HAS_DB_SECRET=true
oc get secret pma-secret >/dev/null 2>&1 && HAS_PMA_SECRET=true

DB_PASS="${DB_PASSWORD:-$(openssl rand -hex 12)}"
DB_ROOT_PASS="${DB_ROOT_PASSWORD:-$(openssl rand -hex 12)}"
BLOWFISH="$(openssl rand -hex 16)"

if [[ "$HAS_DB_SECRET" == "false" && "$HAS_PMA_SECRET" == "false" ]]; then
  echo "==> Generating and applying 02-secret.yaml..."
  SECRET_YAML="$(cat "${SCRIPT_DIR}/02-secret.yaml")"
  SECRET_YAML="${SECRET_YAML//__DB_PASSWORD__/$DB_PASS}"
  SECRET_YAML="${SECRET_YAML//__DB_ROOT_PASSWORD__/$DB_ROOT_PASS}"
  SECRET_YAML="${SECRET_YAML//__BLOWFISH_SECRET__/$BLOWFISH}"
  printf '%s\n' "$SECRET_YAML" | oc apply -f -
else
  if [[ "$HAS_DB_SECRET" == "false" ]]; then
    echo "==> Creating missing Secret/db-secret..."
    oc create secret generic db-secret \
      --from-literal=MYSQL_PASSWORD="$DB_PASS" \
      --from-literal=MYSQL_ROOT_PASSWORD="$DB_ROOT_PASS" \
      --from-literal=WORDPRESS_DB_PASSWORD="$DB_PASS"
  else
    echo "==> Secret/db-secret already exists; keeping existing passwords."
  fi

  if [[ "$HAS_PMA_SECRET" == "false" ]]; then
    echo "==> Creating missing Secret/pma-secret..."
    oc create secret generic pma-secret \
      --from-literal=config.secret.inc.php="<?php \$cfg['blowfish_secret'] = '${BLOWFISH}';"
  else
    echo "==> Secret/pma-secret already exists; keeping existing blowfish_secret."
  fi
fi

# ==============================================================================
# 2. ImageStreams, BuildConfigs & MySQL Import
# ==============================================================================
echo "==> Applying 03-imagestreams-builds.yaml..."
oc apply -f "${SCRIPT_DIR}/03-imagestreams-builds.yaml"

echo "==> Importing MySQL image into ImageStream/mysql:8.0..."
oc import-image mysql:8.0 --from="$MYSQL_SOURCE_IMAGE" --confirm

# ==============================================================================
# 3. Build WordPress (Download ZIP -> Unzip -> health.html -> Binary Build)
# ==============================================================================
WP_BUILD_DIR="${BUILD_DIR}/wordpress-build"
mkdir -p "$WP_BUILD_DIR"

echo "==> Downloading and unzipping WordPress..."
curl -fSL -o "${WP_BUILD_DIR}/wordpress.zip" "$WP_ZIP_URL"
rm -rf "${WP_BUILD_DIR}/wordpress"
unzip -q "${WP_BUILD_DIR}/wordpress.zip" -d "$WP_BUILD_DIR"

cat <<'EOF' > "${WP_BUILD_DIR}/wordpress/health.html"
<!DOCTYPE html>
<html lang="en">
<head><meta charset="UTF-8"><title>WordPress Health Check</title></head>
<body><h1>OK</h1><p>WordPress is healthy.</p></body>
</html>
EOF

AUTH_KEY="$(openssl rand -hex 32)"
SECURE_AUTH_KEY="$(openssl rand -hex 32)"
LOGGED_IN_KEY="$(openssl rand -hex 32)"
NONCE_KEY="$(openssl rand -hex 32)"
AUTH_SALT="$(openssl rand -hex 32)"
SECURE_AUTH_SALT="$(openssl rand -hex 32)"
LOGGED_IN_SALT="$(openssl rand -hex 32)"
NONCE_SALT="$(openssl rand -hex 32)"

cat <<EOF > "${WP_BUILD_DIR}/wordpress/wp-config.php"
<?php
define('DB_NAME', getenv('WORDPRESS_DB_NAME') ?: 'wordpress');
define('DB_USER', getenv('WORDPRESS_DB_USER') ?: 'wpuser');
define('DB_PASSWORD', getenv('WORDPRESS_DB_PASSWORD') ?: '');
define('DB_HOST', getenv('WORDPRESS_DB_HOST') ?: 'mysql:3306');
define('DB_CHARSET', 'utf8mb4');
define('DB_COLLATE', '');

define('AUTH_KEY',         '${AUTH_KEY}');
define('SECURE_AUTH_KEY',  '${SECURE_AUTH_KEY}');
define('LOGGED_IN_KEY',    '${LOGGED_IN_KEY}');
define('NONCE_KEY',        '${NONCE_KEY}');
define('AUTH_SALT',        '${AUTH_SALT}');
define('SECURE_AUTH_SALT', '${SECURE_AUTH_SALT}');
define('LOGGED_IN_SALT',   '${LOGGED_IN_SALT}');
define('NONCE_SALT',       '${NONCE_SALT}');

\$table_prefix = 'wp_';
define('WP_DEBUG', false);

if (isset(\$_SERVER['HTTP_X_FORWARDED_PROTO']) && \$_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    \$_SERVER['HTTPS'] = 'on';
}

if (!defined('ABSPATH')) {
    define('ABSPATH', __DIR__ . '/');
}
require_once ABSPATH . 'wp-settings.php';
EOF

cat <<'EOF' > "${WP_BUILD_DIR}/.dockerignore"
wordpress.zip
EOF

cat <<'EOF' > "${WP_BUILD_DIR}/Dockerfile"
FROM php:8.2-apache

RUN docker-php-ext-install mysqli pdo_mysql \
    && a2enmod rewrite \
    && echo "ServerName localhost" >> /etc/apache2/apache2.conf \
    && sed -i 's/Listen 80/Listen 8080/g' /etc/apache2/ports.conf \
    && sed -i 's/<VirtualHost \*:80>/<VirtualHost *:8080>/g' /etc/apache2/sites-available/000-default.conf \
    && mkdir -p /var/run/apache2 /var/lock/apache2 /var/log/apache2

COPY wordpress/ /var/www/html/

RUN chgrp -R 0 /var/www/html /etc/apache2 /var/log/apache2 /var/run/apache2 /var/lock/apache2 \
    && chmod -R g=u /var/www/html /etc/apache2 /var/log/apache2 /var/run/apache2 /var/lock/apache2 \
    && chmod 444 /var/www/html/health.html

EXPOSE 8080
USER 1001
EOF

echo "==> Building WordPress image..."
oc start-build wordpress --from-dir="$WP_BUILD_DIR" --follow

# ==============================================================================
# 4. Build phpMyAdmin (health.html + Non-Root Dockerfile -> Binary Build)
# ==============================================================================
PMA_BUILD_DIR="${BUILD_DIR}/phpmyadmin-build"
mkdir -p "$PMA_BUILD_DIR"

cat <<'EOF' > "${PMA_BUILD_DIR}/health.html"
<!DOCTYPE html>
<html lang="en">
<head><meta charset="UTF-8"><title>phpMyAdmin Health Check</title></head>
<body><h1>OK</h1><p>phpMyAdmin is healthy.</p></body>
</html>
EOF

cat <<EOF > "${PMA_BUILD_DIR}/Dockerfile"
FROM ${PMA_BASE_IMAGE}

USER root

RUN echo "ServerName localhost" >> /etc/apache2/apache2.conf \
    && sed -i 's/Listen 80/Listen 8080/g' /etc/apache2/ports.conf \
    && sed -i 's/<VirtualHost \*:80>/<VirtualHost *:8080>/g' /etc/apache2/sites-available/000-default.conf \
    && mkdir -p /sessions /var/www/html/tmp /var/run/apache2 /var/lock/apache2 /var/log/apache2 /etc/phpmyadmin

COPY health.html /var/www/html/health.html

RUN chgrp -R 0 /etc/phpmyadmin /etc/apache2 /sessions /var/www/html/tmp /var/run/apache2 /var/lock/apache2 /var/log/apache2 \
    && chmod -R g=u /etc/phpmyadmin /etc/apache2 /sessions /var/www/html/tmp /var/run/apache2 /var/lock/apache2 /var/log/apache2 \
    && chmod 444 /var/www/html/health.html

ENTRYPOINT ["apache2-foreground"]
EXPOSE 8080
USER 1001
EOF

echo "==> Building phpMyAdmin image..."
oc start-build phpmyadmin --from-dir="$PMA_BUILD_DIR" --follow

# ==============================================================================
# 5. Apply MySQL, WordPress (then Pause Rollout) & phpMyAdmin
# ==============================================================================
echo "==> Applying 04-mysql.yaml..."
oc apply -f "${SCRIPT_DIR}/04-mysql.yaml"
oc rollout status deployment/mysql --timeout=300s

echo "==> Applying 05-wordpress.yaml..."
WAS_PAUSED="$(oc get deployment wordpress -o jsonpath='{.spec.paused}' 2>/dev/null || echo "false")"
oc apply -f "${SCRIPT_DIR}/05-wordpress.yaml"
if [[ "$WAS_PAUSED" != "true" ]]; then
  echo "==> Waiting for initial WordPress rollout..."
  oc rollout status deployment/wordpress --timeout=300s
  echo "==> Pausing WordPress rollout..."
  oc rollout pause deployment/wordpress
else
  echo "==> WordPress rollout is already paused; changes wait until resumed."
fi

echo "==> Applying 06-phpmyadmin.yaml..."
oc apply -f "${SCRIPT_DIR}/06-phpmyadmin.yaml"
oc rollout status deployment/phpmyadmin --timeout=300s

# ==============================================================================
# 6. Apply 2:00 PM - 6:00 PM Access Window
# ==============================================================================
echo "==> Applying 07-access-window.yaml..."
oc apply -f "${SCRIPT_DIR}/07-access-window.yaml"

if ! oc get is cli -n openshift >/dev/null 2>&1; then
  echo "==> openshift/cli ImageStream not found; switching CronJobs to quay.io/openshift/origin-cli:latest"
  for cj in wp-allow-2pm wp-deny-6pm pma-allow-2pm pma-deny-6pm; do
    oc patch cronjob "$cj" --type=strategic \
      -p '{"spec":{"jobTemplate":{"spec":{"template":{"spec":{"containers":[{"name":"toggle","image":"quay.io/openshift/origin-cli:latest"}]}}}}}}'
  done
fi

CURRENT_HOUR=$((10#$(TZ="$TIME_ZONE" date +%H)))
ALLOW_PATCH='{"spec":{"ingress":[{"from":[{"namespaceSelector":{"matchLabels":{"network.openshift.io/policy-group":"ingress"}}}],"ports":[{"protocol":"TCP","port":8080}]}]}}'
if (( CURRENT_HOUR >= 14 && CURRENT_HOUR < 18 )); then
  WINDOW_STATE="OPEN (inside 14:00-18:00)"
  oc patch networkpolicy wordpress-access-window --type=merge -p "$ALLOW_PATCH"
  oc patch networkpolicy phpmyadmin-access-window --type=merge -p "$ALLOW_PATCH"
else
  WINDOW_STATE="CLOSED (outside 14:00-18:00)"
fi

# ==============================================================================
# Summary
# ==============================================================================
WP_HOST="$(oc get route wordpress -o jsonpath='{.spec.host}')"
PMA_HOST="$(oc get route phpmyadmin -o jsonpath='{.spec.host}')"

echo ""
echo "=================================================================="
echo "All OpenShift Manifests Applied"
echo "=================================================================="
echo "Project           : ${PROJECT_NAME}"
echo "WordPress URL     : https://${WP_HOST}"
echo "WordPress Health  : https://${WP_HOST}/health.html"
echo "phpMyAdmin URL    : https://${PMA_HOST}"
echo "phpMyAdmin Health : https://${PMA_HOST}/health.html"
echo "Access Window     : 14:00 - 18:00 (${TIME_ZONE}) | Current: ${WINDOW_STATE}"
echo "WordPress Rollout : PAUSED (HPA: 2-6 replicas @ 60% CPU)"
echo "MySQL / phpMyAdmin: Manual scale (1 replica each)"
echo "=================================================================="