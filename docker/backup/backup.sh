#!/bin/sh
# Respaldo: pg_dump (formato custom, comprimido) + suma SHA-256 -> S3 con cifrado del lado del servidor.
set -eu
: "${DATABASE_URL:?Falta DATABASE_URL}"
: "${S3_BUCKET:?Falta S3_BUCKET}"
SCHEMAS="${BACKUP_SCHEMAS:-public}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
FILE="/tmp/warmistock-${STAMP}.dump"

ARGS=""
for s in $SCHEMAS; do ARGS="$ARGS --schema=$s"; done
# shellcheck disable=SC2086
pg_dump --format=custom --compress=6 --no-owner --no-privileges $ARGS --file="$FILE" "$DATABASE_URL"
sha256sum "$FILE" | awk '{print $1}' > "$FILE.sha256"
SIZE=$(wc -c < "$FILE")

aws s3 cp "$FILE"        "s3://${S3_BUCKET}/backups/$(basename "$FILE")"        --sse AES256 --only-show-errors
aws s3 cp "$FILE.sha256" "s3://${S3_BUCKET}/backups/$(basename "$FILE").sha256" --sse AES256 --only-show-errors
rm -f "$FILE" "$FILE.sha256"
# Línea estructurada: CloudWatch la cuenta con un filtro de métricas (alarma si no aparece en 24 h)
echo "{\"level\":\"info\",\"msg\":\"BACKUP_OK\",\"file\":\"$(basename "$FILE")\",\"bytes\":${SIZE}}"
