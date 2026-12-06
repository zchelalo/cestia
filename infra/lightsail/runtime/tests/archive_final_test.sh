#!/usr/bin/env bash
# Exercises the packaged archive-final-backup.sh against a disposable PostgreSQL
# 17: creates an encrypted archive, verifies it, detects tampering, decrypts and
# restores it. It never touches AWS, Lightsail or production.
set -Eeuo pipefail

IMAGE="postgres:17"
CONTAINER="cestia-archive-test"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIVE_SCRIPT="${SCRIPT_DIR}/../scripts/archive-final-backup.sh"
LOCK="/tmp/cestia-archive-lock/maintenance.lock"
REMOTE_SCRIPT="/usr/local/sbin/cestia-archive-final.sh"

failures=0
cleanup() {
  docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

check() {
  local label="$1"
  shift
  if "$@"; then
    echo "ok   - ${label}"
  else
    echo "FAIL - ${label}" >&2
    failures=$((failures + 1))
  fi
}

sql() { docker exec -i -u postgres "${CONTAINER}" psql -v ON_ERROR_STOP=1 -q "$@"; }

run_archive() {
  docker exec \
    -e CESTIA_PG_RUNAS=postgres \
    -e CESTIA_LOCK_FILE="${LOCK}" \
    -e CESTIA_ARCHIVE_ALLOW_LIVE=1 \
    "${CONTAINER}" "${REMOTE_SCRIPT}" "$@"
}

echo "starting disposable PostgreSQL"
docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
docker run -d --name "${CONTAINER}" \
  -e POSTGRES_PASSWORD=test -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
  "${IMAGE}" >/dev/null
ready=0
for _ in $(seq 1 90); do
  if docker exec "${CONTAINER}" psql -U postgres -tAc "SELECT 1" >/dev/null 2>&1; then
    sleep 3
    if docker exec "${CONTAINER}" psql -U postgres -tAc "SELECT 1" >/dev/null 2>&1; then
      ready=1
      break
    fi
  fi
  sleep 1
done
if [ "${ready}" -ne 1 ]; then
  echo "PostgreSQL container did not become ready" >&2
  exit 1
fi

if ! docker exec "${CONTAINER}" sh -c 'command -v jq' >/dev/null 2>&1; then
  docker exec "${CONTAINER}" bash -c 'apt-get update -qq && apt-get install -y -qq jq' >/dev/null 2>&1
fi
if ! docker exec "${CONTAINER}" sh -c 'command -v gpg' >/dev/null 2>&1; then
  docker exec "${CONTAINER}" bash -c 'apt-get update -qq && apt-get install -y -qq gnupg' >/dev/null 2>&1
fi
if ! docker exec "${CONTAINER}" sh -c 'command -v jq && command -v gpg' >/dev/null 2>&1; then
  echo "could not install jq and gpg in the test container" >&2
  exit 1
fi

sql -c "CREATE ROLE cestia_migrate LOGIN PASSWORD 'migrate-secret'"
sql -c "CREATE DATABASE cestia OWNER cestia_migrate"
docker exec -i -u postgres "${CONTAINER}" psql -v ON_ERROR_STOP=1 -q -d cestia <<'SQL'
CREATE TABLE schema_migrations (version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());
INSERT INTO schema_migrations (version) VALUES ('000000_schema_migrations'), ('000004_concurrency_guards');
CREATE TABLE users (id int PRIMARY KEY, email text NOT NULL);
INSERT INTO users (id, email) VALUES (1, 'first@example.test'), (2, 'second@example.test');
CREATE TABLE purchases (id int PRIMARY KEY, total_cents bigint NOT NULL);
INSERT INTO purchases (id, total_cents) VALUES (1, 1299);
SQL

docker cp "${ARCHIVE_SCRIPT}" "${CONTAINER}:${REMOTE_SCRIPT}"
docker exec "${CONTAINER}" chmod 0750 "${REMOTE_SCRIPT}"
docker exec "${CONTAINER}" bash -c 'printf "%s\n" "archive-passphrase" > /tmp/pass && chmod 0600 /tmp/pass'

echo "scenario: create an encrypted archive"
check "archive creation succeeds" run_archive --out /tmp/out --passphrase-file /tmp/pass
check "archive exists" docker exec "${CONTAINER}" sh -c 'ls /tmp/out/*.tar.gz.gpg'
check "sibling checksum exists" docker exec "${CONTAINER}" sh -c 'ls /tmp/out/*.tar.gz.gpg.sha256'
check "plaintext tarball is not left behind" docker exec "${CONTAINER}" sh -c '! ls /tmp/out/*.tar.gz'
check "manifest records the latest migration and row counts" \
  docker exec "${CONTAINER}" bash -c '
    set -e
    rm -rf /tmp/inspect && mkdir /tmp/inspect
    gpg --batch --yes --pinentry-mode loopback --passphrase-file /tmp/pass \
      -d /tmp/out/*.tar.gz.gpg | tar -xz -C /tmp/inspect
    manifest="$(find /tmp/inspect -name manifest.json)"
    jq -e ".schema_migration_version == \"000004_concurrency_guards\"" "$manifest" >/dev/null
    jq -e ".table_counts.users == 2 and .table_counts.purchases == 1" "$manifest" >/dev/null
  '

echo "scenario: verify the archive from a separate directory"
docker exec "${CONTAINER}" bash -c 'mkdir -p /tmp/copy && cp /tmp/out/* /tmp/copy/'
check "archive verifies" docker exec "${CONTAINER}" \
  bash -c "${REMOTE_SCRIPT} --verify /tmp/copy/*.tar.gz.gpg --passphrase-file /tmp/pass"

echo "scenario: verify does not require root"
docker exec "${CONTAINER}" bash -c '
  cp /tmp/pass /tmp/pass-readable && chmod 644 /tmp/pass-readable
  cp /usr/local/sbin/cestia-archive-final.sh /tmp/archive-nonroot.sh && chmod 755 /tmp/archive-nonroot.sh
'
check "unprivileged verify succeeds" docker exec -u postgres -e HOME=/tmp "${CONTAINER}" \
  bash -c '/tmp/archive-nonroot.sh --verify /tmp/copy/*.tar.gz.gpg --passphrase-file /tmp/pass-readable'
if docker exec -u postgres -e HOME=/tmp "${CONTAINER}" \
  bash -c '/tmp/archive-nonroot.sh --out /tmp/nonroot --passphrase-file /tmp/pass-readable' >/tmp/nonroot.log 2>&1; then
  check "create still requires root" false
else
  check "create still requires root" grep -q 'create mode must run as root' /tmp/nonroot.log
fi

echo "scenario: a corrupted copy is rejected"
docker exec "${CONTAINER}" bash -c 'cp /tmp/copy/cestia-final-*.tar.gz.gpg /tmp/corrupt.tar.gz.gpg && printf "x" >> /tmp/corrupt.tar.gz.gpg'
if run_archive --verify /tmp/corrupt.tar.gz.gpg --passphrase-file /tmp/pass; then
  check "corrupted archive is rejected" false
else
  check "corrupted archive is rejected" true
fi

echo "scenario: the wrong passphrase is rejected"
docker exec "${CONTAINER}" bash -c 'printf "%s\n" "wrong-passphrase" > /tmp/wrong-pass'
if docker exec "${CONTAINER}" \
  bash -c "${REMOTE_SCRIPT} --verify /tmp/copy/*.tar.gz.gpg --passphrase-file /tmp/wrong-pass"; then
  check "wrong passphrase is rejected" false
else
  check "wrong passphrase is rejected" true
fi

echo "scenario: the archived dump restores with the expected rows"
docker exec "${CONTAINER}" bash -c '
  set -e
  gpg --batch --yes --pinentry-mode loopback --passphrase-file /tmp/pass \
    -d /tmp/copy/cestia-final-*.tar.gz.gpg > /tmp/restore.tar.gz
  tar -xzf /tmp/restore.tar.gz -C /tmp
  cd /tmp/cestia-final-*
  sha256sum -c --quiet SHA256SUMS
'
check "dump extracts and restores" docker exec -u postgres "${CONTAINER}" bash -c '
  set -e
  psql -q -c "CREATE DATABASE cestia_verify"
  pg_restore --no-owner --no-privileges -d cestia_verify /tmp/cestia-final-*/cestia.dump
'
users="$(docker exec -u postgres "${CONTAINER}" psql -tAc "SELECT count(*) FROM users" -d cestia_verify)"
total="$(docker exec -u postgres "${CONTAINER}" psql -tAc "SELECT total_cents FROM purchases WHERE id = 1" -d cestia_verify)"
check "restored archive keeps users" test "${users}" = "2"
check "restored archive keeps purchases" test "${total}" = "1299"

echo "scenario: a plaintext archive requires the explicit override"
if run_archive --out /tmp/plain-refused >/tmp/plain-refused.log 2>&1; then
  check "plaintext archive is refused" false
else
  check "plaintext archive is refused" grep -q 'refusing to write a plaintext archive' /tmp/plain-refused.log
fi

echo "scenario: the explicit plaintext archive is verifiable"
check "plaintext archive creation succeeds" \
  docker exec -e CESTIA_PG_RUNAS=postgres -e CESTIA_LOCK_FILE="${LOCK}" \
    -e CESTIA_ARCHIVE_ALLOW_LIVE=1 -e CESTIA_ARCHIVE_ALLOW_PLAINTEXT=1 \
    "${CONTAINER}" "${REMOTE_SCRIPT}" --out /tmp/plain
check "plaintext archive verifies" \
  docker exec "${CONTAINER}" bash -c "${REMOTE_SCRIPT} --verify /tmp/plain/cestia-final-*.tar.gz"

echo
if [ "${failures}" -ne 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
