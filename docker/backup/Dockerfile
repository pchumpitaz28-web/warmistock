# Contenedor "backup": respaldo lógico diario de PostgreSQL (Supabase) hacia Amazon S3.
# La version mayor debe ser igual o superior a la del servidor (Supabase usa PostgreSQL 17).
FROM postgres:17-alpine
RUN apk add --no-cache aws-cli
COPY --chmod=0755 docker/backup/backup.sh docker/backup/restore.sh /usr/local/bin/
USER postgres
WORKDIR /tmp
ENTRYPOINT ["/usr/local/bin/backup.sh"]
