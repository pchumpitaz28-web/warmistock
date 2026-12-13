# Contenedor "web": sirve la aplicación (SPA) con Nginx sin privilegios de root.
FROM nginxinc/nginx-unprivileged:1.27-alpine

LABEL org.opencontainers.image.title="warmistock-web" \
      org.opencontainers.image.description="Frontend de WarmiStock (Acrílicos y Metales S.A.C.)"

COPY docker/web/nginx.conf /etc/nginx/conf.d/default.conf
COPY docker/web/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY --chmod=0755 docker/web/40-warmistock-config.sh /docker-entrypoint.d/40-warmistock-config.sh
COPY index.html /usr/share/nginx/html/index.html
COPY vendor/ /usr/share/nginx/html/vendor/
COPY manifest.webmanifest sw.js /usr/share/nginx/html/
COPY icons/ /usr/share/nginx/html/icons/

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --retries=3 CMD wget -qO- http://127.0.0.1:8080/health || exit 1
