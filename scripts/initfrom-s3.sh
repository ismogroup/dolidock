#!/bin/bash
# Restores a new Dolibarr from the most recent backup of an S3 folder.
#
# Called by docker-run.sh at the first start only, when DOLI_INIT_FROM_S3 is true and the
# database is empty. The backup is a tar.xz holding one SQL dump (*.sql) and documents/, with
# an optional MANIFEST.json, encrypted by openssl when its name ends with .enc.
#
# Exits with a non-zero status at the first problem. docker-run.sh then stops the container
# instead of locking the installation, so that a missing backup or a wrong key shows as a
# failing pod, and not as an empty Dolibarr that looks healthy.
set -euo pipefail

FILESTOR_DIR=/var/www/dolidock/documents
# Present while a restore is running. A container killed halfway leaves a database that already
# answers queries: without this file, the next start would take it for a complete one.
MARKER=${FILESTOR_DIR}/.restore-in-progress
DOLI_DB_HOST_PORT=${DOLI_DB_HOST_PORT:-3306}

fail() { echo "[RESTORE] ERROR: $*" >&2; exit 1; }

# S3_REGION is not required: mc finds it by itself.
for name in DOLI_DB_HOST DOLI_DB_NAME MYSQL_ROOT_PASSWORD S3_BUCKET S3_ACCESS_KEY S3_SECRET_KEY S3_ENDPOINT S3_PATH; do
    [ -n "${!name:-}" ] || fail "$name is not set"
done

# The password goes through the environment: arguments are visible in the list of processes.
sql() { MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" mysql -h "${DOLI_DB_HOST}" -P "${DOLI_DB_HOST_PORT}" -u root "$@"; }

# The dump drops each table before creating it. Last protection against running this script on
# a database in use: tables are only accepted when they come from an interrupted restore.
tables=$(sql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DOLI_DB_NAME}'") || fail "could not connect to the database"
if [ "$tables" != 0 ] && [ ! -f "$MARKER" ]; then
    fail "the database ${DOLI_DB_NAME} already holds $tables tables, nothing was changed"
fi

# Everything is unpacked outside the volume, and removed whatever happens: it is the whole
# accounting in clear text.
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

mc alias set s3backup "${S3_ENDPOINT}" "${S3_ACCESS_KEY}" "${S3_SECRET_KEY}" >/dev/null || fail "S3 refused the connection"
BACKUP=${S3_DOLIDOCK_FILE:-}
if [ -z "$BACKUP" ]; then
    # Lines start with the date, so the last one is the newest object, whatever its name.
    # Sub-folders end with a slash and are ignored.
    BACKUP=$(mc ls "s3backup/${S3_BUCKET}/${S3_PATH}/" | { grep -v '/$' || true; } | sort | tail -n 1 | awk '{print $NF}')
fi
[ -n "$BACKUP" ] || fail "no backup in ${S3_BUCKET}/${S3_PATH}"
echo "[RESTORE] ${BACKUP}"
mc cp --quiet "s3backup/${S3_BUCKET}/${S3_PATH}/${BACKUP}" "${TMP_DIR}/archive" >/dev/null || fail "download failed"

if [ "${BACKUP##*.}" = enc ]; then
    [ -n "${CRYPTOKEN:-}" ] || fail "the backup is encrypted but CRYPTOKEN is not set"
    # Same parameters as the script that makes the backups: do not change one without the other.
    openssl aes-256-cbc -a -d -md sha256 -pass env:CRYPTOKEN -in "${TMP_DIR}/archive" -out "${TMP_DIR}/clear" 2>/dev/null || fail "decryption failed, wrong CRYPTOKEN?"
    mv "${TMP_DIR}/clear" "${TMP_DIR}/archive"
fi
mkdir "${TMP_DIR}/x"
tar -C "${TMP_DIR}/x" -xJf "${TMP_DIR}/archive" || fail "the archive is damaged"
rm -f "${TMP_DIR}/archive"

# Any name is accepted, as long as there is no doubt about which dump to load.
shopt -s nullglob
dumps=("${TMP_DIR}"/x/*.sql)
[ "${#dumps[@]}" = 1 ] || fail "expected one .sql file in the archive, found ${#dumps[@]}"
[ -d "${TMP_DIR}/x/documents" ] || fail "documents/ is missing from the archive"
# mysqldump writes this line last: without it, the dump was cut and tables are missing.
tail -n 3 "${dumps[0]}" | grep -q '^-- Dump completed' || fail "the SQL dump is incomplete"
if [ -f "${TMP_DIR}/x/MANIFEST.json" ]; then
    want=$(sed -n 's/.*"sql_sha256": *"\([0-9a-f]*\)".*/\1/p' "${TMP_DIR}/x/MANIFEST.json")
    [ -z "$want" ] || [ "$want" = "$(sha256sum "${dumps[0]}" | cut -d ' ' -f 1)" ] || fail "the SQL dump does not match MANIFEST.json"
fi

touch "$MARKER"
echo "[RESTORE] loading the database, this may take a while..."
# The dump names the database it comes from. These two statements are removed so that it goes
# to DOLI_DB_NAME, which may differ. They cannot match data: mysqldump writes line breaks of
# texts as \n, so a line never starts inside a value.
sed -e '/^CREATE DATABASE /d' -e '/^USE `/d' "${dumps[0]}" | sql "${DOLI_DB_NAME}" || fail "loading the database failed"

echo "[RESTORE] copying the documents..."
# "/." also takes hidden files, and works with an empty folder.
cp -r "${TMP_DIR}/x/documents/." "${FILESTOR_DIR}/"
# This script runs as root, after docker-run.sh has set the owners: without this, Dolibarr could
# not write into the restored folders until the next restart.
chown -R www-data:www-data "${FILESTOR_DIR}"
# The archive holds the lock of the original instance. docker-run.sh creates it again once the
# schema is up to date; keeping it here would skip that step if the container stopped now.
rm -f "${FILESTOR_DIR}/install.lock" "$MARKER"
echo "[RESTORE] done"
