#!/bin/sh
# Restauración de prueba: descarga un respaldo, verifica su SHA-256 y lo carga en una BD de destino.
# Uso: restore.sh <nombre-del-archivo.dump>   (requiere TARGET_DATABASE_URL; nunca apuntar a producción)
set -eu
: "${S3_BUCKET:?Falta S3_BUCKET}"
: "${TARGET_DATABASE_URL:?Falta TARGET_DATABASE_URL}"
NAME="${1:?Indica el archivo .dump a restaurar}"
aws s3 cp "s3://${S3_BUCKET}/backups/${NAME}" "/tmp/${NAME}" --only-show-errors
aws s3 cp "s3://${S3_BUCKET}/backups/${NAME}.sha256" "/tmp/${NAME}.sha256" --only-show-errors
[ "$(sha256sum "/tmp/${NAME}" | awk '{print $1}')" = "$(cat "/tmp/${NAME}.sha256")" ] || { echo "Suma SHA-256 no coincide" >&2; exit 1; }
START=$(date +%s)
pg_restore --clean --if-exists --no-owner --no-privileges --dbname="$TARGET_DATABASE_URL" "/tmp/${NAME}"
echo "{\"level\":\"info\",\"msg\":\"RESTORE_OK\",\"file\":\"${NAME}\",\"seconds\":$(( $(date +%s) - START ))}"
