#!/usr/bin/env bash
# Cestia final portable backup (create mode runs as root on the instance).
#
# Usage:
#   archive-final-backup.sh --out DIR --passphrase-file FILE
#   archive-final-backup.sh --verify ARCHIVE [--passphrase-file FILE]
#
# Create mode writes an encrypted tarball that contains the database dump, a
# manifest with checksums and row counts, and restore instructions. It never
# uploads anything: copy the resulting archive to two independent media and
# verify each copy before destroying Lightsail.
#
# Verify mode is read-only and does not need root. It checks the archive
# checksum (when a sibling .sha256 exists), extracts it, re-checks every member,
# and asks pg_restore to list the dump. Run it on the machine that will keep the
# copy, not only on the instance that produced it.
#
# Stop cestia-api first so the archive is the last state of the application. A
# live app is refused unless CESTIA_ARCHIVE_ALLOW_LIVE=1 is set.
set -Eeuo pipefail

usage() {
  sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

mode="create"
out_arg=""
passphrase_file="${CESTIA_ARCHIVE_PASSPHRASE_FILE:-}"
source_archive=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)
      out_arg="${2:?--out needs a directory}"
      shift 2
      ;;
    --passphrase-file)
      passphrase_file="${2:?--passphrase-file needs a path}"
      shift 2
      ;;
    --verify)
      mode="verify"
      source_archive="${2:?--verify needs an archive path}"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "${mode}" = "create" ] && [[ "${EUID}" -ne 0 ]] && [ -z "${CESTIA_TEST_ALLOW_NONROOT:-}" ]; then
  echo "archive-final-backup.sh create mode must run as root" >&2
  exit 1
fi

PG_BIN="${CESTIA_PG_BIN:-/usr/lib/postgresql/17/bin}"
PG_RESTORE="${PG_BIN}/pg_restore"
[ -x "${PG_RESTORE}" ] || PG_RESTORE="pg_restore"
DB_NAME="${CESTIA_DB_NAME:-cestia}"
PG_RUNAS="${CESTIA_PG_RUNAS-postgres}"
LOCK_FILE="${CESTIA_LOCK_FILE:-/run/lock/cestia-maintenance.lock}"
LOCK_WAIT="${CESTIA_LOCK_WAIT:-300}"
OUT_DIR="${out_arg:-${CESTIA_ARCHIVE_OUT:-/opt/cestia/final-archive}}"
API_SERVICE="${CESTIA_API_SERVICE:-cestia-api.service}"
SYSTEMCTL="${CESTIA_SYSTEMCTL:-systemctl}"
RELEASE_LINK="${CESTIA_RELEASE_LINK:-/opt/cestia/current}"

work=""
cleanup() {
  if [ -n "${work}" ] && [ -d "${work}" ]; then
    rm -rf "${work}"
  fi
}
trap cleanup EXIT

need_gpg() {
  if ! command -v gpg >/dev/null 2>&1; then
    echo "gpg is required to encrypt or decrypt the archive" >&2
    exit 1
  fi
}

require_passphrase() {
  if [ -z "${passphrase_file}" ]; then
    echo "a passphrase file is required: use --passphrase-file or CESTIA_ARCHIVE_PASSPHRASE_FILE" >&2
    exit 1
  fi
  if [ ! -s "${passphrase_file}" ]; then
    echo "passphrase file is missing or empty: ${passphrase_file}" >&2
    exit 1
  fi
}

# A member of the tar is either plaintext or gpg-encrypted. Plaintext is only
# accepted for verification drills and tests.
is_encrypted() {
  case "$1" in
    *.gpg) return 0 ;;
    *) return 1 ;;
  esac
}

sha256_of() {
  sha256sum "$1" | awk '{print $1}'
}

pg_run() {
  if [ -n "${PG_RUNAS}" ]; then
    runuser -u "${PG_RUNAS}" -- "$@"
  else
    "$@"
  fi
}

verify_archive() {
  local archive="$1"
  local decrypted="" bundle="" member
  local -a members=()

  if [ ! -f "${archive}" ]; then
    echo "archive not found: ${archive}" >&2
    exit 1
  fi

  if [ -f "${archive}.sha256" ]; then
    echo "checking ${archive}.sha256"
    (cd "$(dirname "${archive}")" && sha256sum -c --quiet "$(basename "${archive}").sha256")
  else
    echo "warning: no sibling checksum at ${archive}.sha256; only the inner checksums will be enforced" >&2
  fi

  work="$(mktemp -d)"

  if is_encrypted "${archive}"; then
    need_gpg
    require_passphrase
    decrypted="${work}/archive.tar.gz"
    echo "decrypting archive"
    gpg --batch --yes --no-symkey-cache --pinentry-mode loopback \
      --passphrase-file "${passphrase_file}" \
      --decrypt --output "${decrypted}" "${archive}" >/dev/null 2>&1 || {
      echo "decryption failed: wrong passphrase or corrupted archive (${archive})" >&2
      exit 1
    }
  else
    echo "warning: verifying a plaintext archive; production archives must be encrypted" >&2
    decrypted="${archive}"
  fi

  tar -xzf "${decrypted}" -C "${work}"

  mapfile -t members < <(find "${work}" -mindepth 1 -maxdepth 1 -type d -name 'cestia-final-*')
  if [ "${#members[@]}" -ne 1 ]; then
    echo "expected exactly one cestia-final-* directory in the archive" >&2
    exit 1
  fi
  bundle="${members[0]}"

  for member in cestia.dump manifest.json SHA256SUMS RESTORE.md; do
    if [ ! -f "${bundle}/${member}" ]; then
      echo "archive is missing ${member}" >&2
      exit 1
    fi
  done

  (cd "${bundle}" && sha256sum -c --quiet SHA256SUMS)

  if ! "${PG_RESTORE}" --list "${bundle}/cestia.dump" >/dev/null 2>&1; then
    echo "pg_restore cannot read the dump in the archive" >&2
    exit 1
  fi

  local dump_sha manifest_sha
  dump_sha="$(sha256_of "${bundle}/cestia.dump")"
  manifest_sha="$(jq -r .sha256 "${bundle}/manifest.json")"
  if [ "${dump_sha}" != "${manifest_sha}" ]; then
    echo "manifest checksum does not match the dump" >&2
    exit 1
  fi

  echo "archive verified: ${archive}"
  jq -r '"  created_at: \(.created_at)\n  deploy_release: \(.deploy_release)\n  schema_migration_version: \(.schema_migration_version)\n  database_size_bytes: \(.database_size_bytes)\n  sha256: \(.sha256)"' \
    "${bundle}/manifest.json"
  echo "keep this copy only after a full restore drill succeeds from the other copy"
}

create_archive() {
  local stamp base bundle dump_file encrypted plain_archive
  local sha database_size migration_version server_version deploy_release created_at table_counts tables verify_steps
  local count_expr table_name

  if command -v "${SYSTEMCTL}" >/dev/null 2>&1 && [ -z "${CESTIA_ARCHIVE_ALLOW_LIVE:-}" ]; then
    if "${SYSTEMCTL}" is-active --quiet "${API_SERVICE}"; then
      echo "${API_SERVICE} is running. Stop it first so the archive is the final state:" >&2
      echo "  systemctl stop ${API_SERVICE}" >&2
      echo "Use CESTIA_ARCHIVE_ALLOW_LIVE=1 only for a disposable environment." >&2
      exit 1
    fi
  fi

  if [ ! -x "${PG_BIN}/pg_dump" ]; then
    echo "pg_dump not found at ${PG_BIN}/pg_dump" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "jq is required to write the manifest" >&2
    exit 1
  fi

  if [ -z "${passphrase_file}" ] && [ -z "${CESTIA_ARCHIVE_ALLOW_PLAINTEXT:-}" ]; then
    echo "refusing to write a plaintext archive: pass --passphrase-file" >&2
    exit 1
  fi
  if [ -n "${passphrase_file}" ]; then
    need_gpg
    require_passphrase
  fi

  install -d -m 0755 "$(dirname "${LOCK_FILE}")"
  exec 7>"${LOCK_FILE}"
  if ! flock -w "${LOCK_WAIT}" 7; then
    echo "another maintenance operation is running; archive skipped" >&2
    exit 1
  fi

  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  created_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  base="cestia-final-${stamp}"
  work="$(mktemp -d)"
  bundle="${work}/${base}"
  if [ -n "${PG_RUNAS}" ] && [ -z "${CESTIA_TEST_ALLOW_NONROOT:-}" ]; then
    chown "${PG_RUNAS}:${PG_RUNAS}" "${work}"
  fi
  install -d -m 0750 "${bundle}"
  if [ -n "${PG_RUNAS}" ] && [ -z "${CESTIA_TEST_ALLOW_NONROOT:-}" ]; then
    chown "${PG_RUNAS}:${PG_RUNAS}" "${bundle}"
  fi

  dump_file="${bundle}/cestia.dump"
  echo "dumping ${DB_NAME}"
  pg_run "${PG_BIN}/pg_dump" \
    -Fc --no-owner --no-privileges -d "${DB_NAME}" -f "${dump_file}"

  sha="$(sha256_of "${dump_file}")"
  database_size="$(pg_run "${PG_BIN}/psql" -tAc "SELECT pg_database_size('${DB_NAME}')" -d "${DB_NAME}")"
  server_version="$(pg_run "${PG_BIN}/psql" -tAc "SHOW server_version" -d "${DB_NAME}")"
  migration_version="$(pg_run "${PG_BIN}/psql" -tAc \
    "SELECT COALESCE((SELECT version FROM schema_migrations WHERE version <> '000000_schema_migrations' ORDER BY version DESC LIMIT 1), '000000_schema_migrations')" \
    -d "${DB_NAME}")"

  if [ -e "${RELEASE_LINK}" ]; then
    deploy_release="$(basename "$(readlink -f "${RELEASE_LINK}")")"
  else
    deploy_release="unknown"
  fi

  tables="$(pg_run "${PG_BIN}/psql" -tAc \
    "SELECT relname FROM pg_stat_user_tables WHERE schemaname = 'public' ORDER BY relname" \
    -d "${DB_NAME}")"
  count_expr="'{}'::jsonb"
  while IFS= read -r table_name; do
    [ -n "${table_name}" ] || continue
    count_expr="${count_expr} || jsonb_build_object('${table_name}', (SELECT count(*) FROM public.\"${table_name}\"))"
  done <<<"${tables}"
  table_counts="$(pg_run "${PG_BIN}/psql" -tAc "SELECT ${count_expr}" -d "${DB_NAME}")"

  jq -n \
    --arg database "${DB_NAME}" \
    --argjson database_size_bytes "${database_size}" \
    --arg server_version "${server_version}" \
    --arg schema_migration_version "${migration_version}" \
    --arg deploy_release "${deploy_release}" \
    --arg sha256 "${sha}" \
    --arg created_at "${created_at}" \
    --argjson table_counts "${table_counts}" \
    '{
      database: $database,
      format: "pg_dump custom (pg_restore)",
      database_size_bytes: $database_size_bytes,
      server_version: $server_version,
      schema_migration_version: $schema_migration_version,
      deploy_release: $deploy_release,
      sha256: $sha256,
      created_at: $created_at,
      table_counts: $table_counts
    }' >"${bundle}/manifest.json"

  if [ -n "${passphrase_file}" ]; then
    verify_steps="sha256sum -c ${base}.tar.gz.gpg.sha256
gpg --decrypt ${base}.tar.gz.gpg > ${base}.tar.gz
tar -xzf ${base}.tar.gz"
  else
    verify_steps="sha256sum -c ${base}.tar.gz.sha256
tar -xzf ${base}.tar.gz"
  fi

  cat >"${bundle}/RESTORE.md" <<EOF
# Cestia final archive ${stamp}

Portable PostgreSQL backup taken before decommissioning Lightsail. It does not
include the generated database password, the AWS/SMTP credentials or the session
signing secret: those must be regenerated on any future restore. It does contain
application data, including password hashes and existing session rows, so treat
it as sensitive.

- Created: ${created_at}
- PostgreSQL server: ${server_version}
- Database size: ${database_size} bytes
- Deployed release: ${deploy_release}
- Last migration: ${migration_version}

## Verify

From the directory that holds the archive and its \`.sha256\`:

\`\`\`bash
${verify_steps}
cd ${base}
sha256sum -c SHA256SUMS
pg_restore --list cestia.dump | head
\`\`\`

## Restore

Use an empty PostgreSQL 17 instance, preferably disposable:

\`\`\`bash
psql -c "CREATE ROLE cestia_migrate LOGIN PASSWORD '<new-password>'"
psql -c "CREATE ROLE cestia_app LOGIN PASSWORD '<new-password>'"
createdb -O cestia_migrate cestia
pg_restore --no-owner --no-privileges -d cestia cestia.dump
\`\`\`

Then grant the application role access, run the release migrator if you deploy a
newer release, and compare table counts with \`manifest.json\`:

\`\`\`bash
psql -d cestia -c "GRANT CONNECT ON DATABASE cestia TO cestia_app"
psql -d cestia -c "GRANT USAGE ON SCHEMA public TO cestia_app"
psql -d cestia -c "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO cestia_app"
psql -d cestia -c "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO cestia_app"
\`\`\`
EOF

  (
    cd "${bundle}"
    sha256sum cestia.dump manifest.json RESTORE.md >SHA256SUMS
  )

  plain_archive="${work}/${base}.tar.gz"
  tar -czf "${plain_archive}" -C "${work}" "${base}"

  install -d -m 0700 "${OUT_DIR}"
  if [ -n "${passphrase_file}" ]; then
    encrypted="${OUT_DIR}/${base}.tar.gz.gpg"
    gpg --batch --yes --no-symkey-cache --pinentry-mode loopback \
      --passphrase-file "${passphrase_file}" \
      --symmetric --cipher-algo AES256 \
      --output "${encrypted}" "${plain_archive}" >/dev/null 2>&1
    (cd "${OUT_DIR}" && sha256sum "$(basename "${encrypted}")" >"$(basename "${encrypted}").sha256")
    echo "archive written: ${encrypted}"
  else
    encrypted="${OUT_DIR}/${base}.tar.gz"
    install -m 0600 "${plain_archive}" "${encrypted}"
    (cd "${OUT_DIR}" && sha256sum "$(basename "${encrypted}")" >"$(basename "${encrypted}").sha256")
    echo "warning: plaintext archive written to ${encrypted}" >&2
    echo "archive written: ${encrypted}"
  fi

  echo "checksum: $(sha256_of "${encrypted}")"
  echo "rows: $(jq -c .table_counts "${bundle}/manifest.json")"
  echo
  echo "Next: copy ${encrypted} and its .sha256 to two independent media, then run"
  echo "  archive-final-backup.sh --verify <archive> --passphrase-file <file>"
  echo "on a machine that did not produce it. Do not delete Lightsail until a full"
  echo "restore drill succeeds from one copy and the other copy verifies."
}

if [ "${mode}" = "verify" ]; then
  verify_archive "${source_archive}"
else
  create_archive
fi
