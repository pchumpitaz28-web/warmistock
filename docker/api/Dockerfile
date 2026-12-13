# Contenedor "api": reportes del servidor, métricas y tarea de alertas.
# Etapa 1: ejecuta las pruebas; si fallan, la imagen no se construye.
FROM node:20-alpine AS test
WORKDIR /app
COPY api/package.json ./
COPY api/src ./src
COPY api/test ./test
RUN npm test

# Etapa 2: imagen final mínima, sin pruebas y con usuario no root.
FROM node:20-alpine
LABEL org.opencontainers.image.title="warmistock-api"
ENV NODE_ENV=production PORT=3000
WORKDIR /app
COPY --from=test /app/package.json ./
COPY --from=test /app/src ./src
USER node
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=3s --retries=3 CMD wget -qO- http://127.0.0.1:3000/health || exit 1
CMD ["node", "src/server.js"]
