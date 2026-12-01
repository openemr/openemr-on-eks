#!/usr/bin/env bash
# =============================================================================
# OpenEMR MySQL TLS Client Integration Test (CI & Local)
# =============================================================================
# Verifies that the pinned OpenEMR container image (MariaDB 11.4+ client, which
# enables --ssl-verify-server-cert by default for non-loopback hosts) can
# connect over TLS to a MySQL 8.0 server using a private RDS-like CA bundle via:
#   1. The actual db-check-pod script extracted from k8s/deploy.sh
#   2. The /etc/my.cnf.d/rds-ssl.cnf + devtoolsLibrary.source setup from
#      k8s/deployment.yaml and scripts/clean-deployment.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
VERSIONS_FILE="${PROJECT_ROOT}/versions.yaml"
K8S_DEPLOY_SCRIPT="${PROJECT_ROOT}/k8s/deploy.sh"

show_help() {
  cat <<'EOF'
Usage: ./scripts/ci/test-openemr-mysql-tls.sh [OPTIONS]

Run a live container integration test verifying that the pinned OpenEMR
container image connects to a TLS-enforced MySQL 8.0 server signed by a
non-system CA (simulating Amazon RDS Aurora MySQL).

Options:
  -h, --help    Show this help message and exit
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      show_help >&2
      exit 1
      ;;
  esac
done

resolve_openemr_version() {
  if [[ -n "${OPENEMR_VERSION:-}" ]]; then
    printf '%s\n' "${OPENEMR_VERSION}"
    return 0
  fi
  if command -v yq >/dev/null 2>&1; then
    yq eval '.applications.openemr.current' "${VERSIONS_FILE}"
    return 0
  fi
  awk '
    $1 == "openemr:" { in_block = 1; next }
    in_block && $1 == "current:" {
      gsub(/"/, "", $2)
      print $2
      exit
    }
  ' "${VERSIONS_FILE}"
}

OPENEMR_VERSION="$(resolve_openemr_version)"
OPENEMR_IMAGE="openemr/openemr:${OPENEMR_VERSION}"
MYSQL_IMAGE="${MYSQL_IMAGE:-mysql:8.0}"

NET_NAME="openemr-rds-tls-ci-$$"
MYSQL_CONTAINER="rds-tls-sim-$$"
MYSQL_HOST_ALIAS="rds-tls-sim.local"
WORK_DIR="$(mktemp -d)"

cleanup() {
  docker rm -f "${MYSQL_CONTAINER}" >/dev/null 2>&1 || true
  docker network rm "${NET_NAME}" >/dev/null 2>&1 || true
  rm -rf "${WORK_DIR}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== Extracting db-check-pod script from k8s/deploy.sh ==="
awk '
  /^  - name: db-check$/ { in_pod = 1 }
  in_pod && /^    - \|$/ { in_script = 1; next }
  in_script && /^EOF$/ { exit }
  in_script {
    sub(/^      /, "")
    gsub(/\\\$/, "$")
    print
  }
' "${K8S_DEPLOY_SCRIPT}" | sed "s/\$OPENEMR_VERSION/${OPENEMR_VERSION}/g" > "${WORK_DIR}/db-check.sh"

if [[ ! -s "${WORK_DIR}/db-check.sh" ]]; then
  echo "ERROR: Failed to extract db-check-pod script from ${K8S_DEPLOY_SCRIPT}" >&2
  exit 1
fi
chmod +x "${WORK_DIR}/db-check.sh"

echo "=== Starting isolated MySQL 8.0 server (${MYSQL_IMAGE}) simulating RDS TLS ==="
docker network create "${NET_NAME}" >/dev/null
docker run -d \
  --name "${MYSQL_CONTAINER}" \
  --network "${NET_NAME}" \
  --network-alias "${MYSQL_HOST_ALIAS}" \
  --tmpfs /var/lib/mysql:rw,size=512m \
  -e MYSQL_ROOT_PASSWORD=testpass \
  -e MYSQL_USER=openemr \
  -e MYSQL_PASSWORD=testpass \
  "${MYSQL_IMAGE}" >/dev/null

mysql_ready=0
for _ in $(seq 1 60); do
  if docker logs "${MYSQL_CONTAINER}" 2>&1 | grep -q "port: 3306  MySQL Community Server" && \
     docker exec "${MYSQL_CONTAINER}" mysqladmin --protocol=tcp -h 127.0.0.1 -P 3306 -uroot -ptestpass ping >/dev/null 2>&1; then
    mysql_ready=1
    break
  fi
  sleep 1
done

if [[ "${mysql_ready}" -ne 1 ]]; then
  echo "ERROR: MySQL container failed to start within 60s" >&2
  docker logs "${MYSQL_CONTAINER}" >&2 || true
  exit 1
fi

echo "=== Configuring simulated Amazon RDS Root CA and require_secure_transport=ON ==="
docker exec -e MYSQL_HOST_ALIAS="${MYSQL_HOST_ALIAS}" "${MYSQL_CONTAINER}" sh -c '
  set -e
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout /tmp/rds-ca-key.pem -out /tmp/rds-ca.pem -days 1 \
    -subj "/CN=Amazon RDS Root CA Simulator" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes \
    -keyout /tmp/server-key.pem -out /tmp/server-req.pem \
    -subj "/CN=${MYSQL_HOST_ALIAS}" 2>/dev/null
  printf "subjectAltName=DNS:%s\n" "${MYSQL_HOST_ALIAS}" > /tmp/ext.cnf
  openssl x509 -req -in /tmp/server-req.pem \
    -CA /tmp/rds-ca.pem -CAkey /tmp/rds-ca-key.pem -CAcreateserial \
    -out /tmp/server-cert.pem -days 1 -extfile /tmp/ext.cnf 2>/dev/null
  cp /tmp/rds-ca.pem /var/lib/mysql/ca.pem
  cp /tmp/server-cert.pem /var/lib/mysql/server-cert.pem
  cp /tmp/server-key.pem /var/lib/mysql/server-key.pem
  chown mysql:mysql /var/lib/mysql/ca.pem /var/lib/mysql/server-cert.pem /var/lib/mysql/server-key.pem
  mysql --protocol=tcp -h 127.0.0.1 -P 3306 -uroot -ptestpass -e "
    ALTER INSTANCE RELOAD TLS;
    SET GLOBAL require_secure_transport = ON;
    GRANT ALL PRIVILEGES ON *.* TO '\''openemr'\''@'\''%'\'';
    FLUSH PRIVILEGES;
  "
'

docker exec "${MYSQL_CONTAINER}" cat /var/lib/mysql/ca.pem > "${WORK_DIR}/rds-ca.pem"
chmod 644 "${WORK_DIR}/rds-ca.pem"

echo "=== Running TLS verification inside ${OPENEMR_IMAGE} ==="
docker run --rm \
  --network "${NET_NAME}" \
  -v "${WORK_DIR}:/ci-work:ro" \
  -e MYSQL_HOST="${MYSQL_HOST_ALIAS}" \
  -e MYSQL_USER="openemr" \
  -e MYSQL_PASSWORD="testpass" \
  -e MYSQL_SSL_CA_FILE="/ci-work/rds-ca.pem" \
  "${OPENEMR_IMAGE}" sh -c '
    set -e

    echo "--- Step 1: Verify /swarm-pieces/ssl/certs/ca-certificates.crt exists in image ---"
    test -s /swarm-pieces/ssl/certs/ca-certificates.crt

    echo "--- Step 2: Confirm bare mysql fails without /etc/my.cnf.d/rds-ssl.cnf (reproduces issue) ---"
    if mysql -h "${MYSQL_HOST}" -u "${MYSQL_USER}" -p"${MYSQL_PASSWORD}" -e "SELECT 1;" 2>/tmp/bare.err; then
      echo "ERROR: Expected bare mysql without RDS CA to fail certificate verification" >&2
      exit 1
    fi
    grep -Eq "ERROR 2026|TLS/SSL error|certificate" /tmp/bare.err

    echo "--- Step 3: Execute extracted k8s/deploy.sh db-check-pod script with simulated RDS CA ---"
    /bin/sh /ci-work/db-check.sh | tee /tmp/db-check.out
    grep -Fq "Database check completed successfully" /tmp/db-check.out

    echo "--- Step 4: Verify TLS cipher and openemr database creation ---"
    cipher_out="$(mysql -h "${MYSQL_HOST}" -u "${MYSQL_USER}" -p"${MYSQL_PASSWORD}" -N -s -e "SHOW STATUS LIKE '\''Ssl_cipher'\'';")"
    echo "Active TLS cipher: ${cipher_out}"
    echo "${cipher_out}" | grep -Eq "TLS_|ECDHE"

    echo "--- Step 5: Verify k8s/deployment.yaml CA persistence across openemr.sh rsync and devtoolsLibrary.source ---"
    cat /root/certs/mysql/server/mysql-ca >> /swarm-pieces/ssl/certs/ca-certificates.crt
    rsync --owner --group --perms --delete --recursive --links /swarm-pieces/ssl /etc/
    if [ -f /root/devtoolsLibrary.source ]; then
      sed -i "s/ --skip-ssl//g" /root/devtoolsLibrary.source
      ! grep -Fq -- "--skip-ssl" /root/devtoolsLibrary.source
    fi
    mariadb -h "${MYSQL_HOST}" -u "${MYSQL_USER}" --password="${MYSQL_PASSWORD}" -e "USE openemr; SELECT 1;" >/dev/null
    mysqladmin -h "${MYSQL_HOST}" -u "${MYSQL_USER}" -p"${MYSQL_PASSWORD}" --ssl-ca=/root/certs/mysql/server/mysql-ca status >/dev/null
  '

echo "✅ OpenEMR MySQL TLS client integration test passed (${OPENEMR_IMAGE})"
