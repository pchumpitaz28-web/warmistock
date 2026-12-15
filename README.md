# WarmiStock: gestión de inventarios en la nube
**Acrílicos y Metales S.A.C., 2026**

Sistema web de inventarios para una empresa que fabrica piezas en fibra de vidrio: maniquíes Warmi, exhibidores de joyas, decoración, figuras y adornos navideños.

## Módulos (versión 2)
- **Pedidos:** cliente, cantidad, tipo de producto, modelo, color, características, detalles y foto de referencia (Supabase Storage, bucket privado `pedidos`). Estados: registrado → en producción → terminado → despachado.
- **Dos inventarios:** *materias primas e insumos* (fibra de vidrio, resina, siliconas, pintura duco, brochas, lijas, embalaje) y *productos terminados* (vitrina). Cada ítem guarda kardex y admite conteo físico.
- **Seguridad:** contraseñas fuertes con cambio obligatorio de la temporal, bloqueo tras 5 intentos, cierre por inactividad, administradores protegidos y respaldo diario cifrado gratis con GitHub. Ver **SEGURIDAD.md**.
- **Dinero:** costo de cada material (promedio de las compras), costo de fabricación y precio de venta de cada producto, precio acordado en cada pedido, valor de cada despacho y ganancia. En el inicio y en Reportes: ventas, ganancia, gastado en compras y pedidos por cobrar del periodo. Las ganancias solo las ven Administrador, Gerencia y Despacho.
- **Por reponer:** stock mínimo editable por material y cantidad sugerida de compra.
- **Mapa del almacén:** plano interactivo de estantes, vitrinas, área de despacho y zona de carga, coloreado según el stock.
- **Despacho:** cada salida de producto terminado genera un ticket `TKT-xxxxx` (producto, modelo, color, cantidad, destino) imprimible por bulto.
- **Control de carga:** checklist por vehículo; la salida solo se confirma cuando todos los bultos están cargados (lo valida la base de datos).
- **Usuarios:** no hay registro libre. El primer acceso crea al administrador; después solo el administrador crea cuentas.
- **Computadora y celular:** en PC menú lateral; en celular barra de navegación inferior, tablas convertidas en tarjetas y ventanas a pantalla completa. Se puede **instalar como app** (Android: menú ⋮ → *Instalar app*; iPhone: Compartir → *Agregar a inicio*). La instalación requiere HTTPS, como en el despliegue en AWS.

## Arquitectura
```
Usuarios ──HTTPS──► Application Load Balancer (AWS, sa-east-1)
                      ├── /        ► servicio ECS "web"  (Nginx + SPA)      ┐ Fargate, 1–4 tareas
                      └── /api/*   ► servicio ECS "api"  (Node.js 20)       ┘ autoescalado CPU / solicitudes
Navegador ──HTTPS + JWT──► Supabase (PostgreSQL + Auth + Realtime, PaaS)
EventBridge ─► tarea "alertas" (cada 30 min)   ─► webhook (Slack/Discord/Google Chat)
EventBridge ─► tarea "backup"  (diario 02:00)  ─► S3 cifrado, retención 35 días
CloudWatch: logs, Container Insights, alarmas (SNS email) y dashboard
GitHub Actions: pruebas ─► build + escaneo Trivy ─► ECR ─► CloudFormation (rolling + rollback)
```

## Estructura del repositorio
| Ruta | Contenido |
|---|---|
| `index.html`, `config.js`, `vendor/` | Aplicación web. supabase-js v2.119.2 está fijada y vendorizada; su SHA-256 está en `vendor/SHA256SUMS` |
| `supabase_schema.sql` | Base de datos: tablas, RLS, triggers, vistas y datos de ejemplo |
| `api/` | Servicio API (reportes, métricas, tarea de alertas) con 12 pruebas (`npm test`) |
| `docker/web`, `docker/api`, `docker/backup` | Dockerfiles, configuración de Nginx y scripts de respaldo y restauración |
| `docker-compose.yml` | Arquitectura multicontenedor local, con perfiles `jobs` y `monitoring` |
| `lambda/` | Despliegue gratuito en AWS Lambda: función, plantilla, script y 9 pruebas |
| `infra/ecr.yaml`, `infra/stack.yaml` | Infraestructura como código (CloudFormation) |
| `.github/workflows/ci-cd.yml` | Pipeline CI/CD |
| `tests/` | Pruebas de seguridad SQL que se ejecutan en CI |
| `loadtest/carga.py` | Prueba de carga: p50, p95, p99, throughput y errores |

## 1. Base de datos (Supabase)
1. Crea un proyecto en supabase.com, en la región **South America (São Paulo)**.
2. En **SQL Editor**, ejecuta `supabase_schema.sql`.
3. En **Authentication → Sign In / Providers**, deja activo "Allow new users to sign up" (la base de datos rechaza cualquier registro que el administrador no haya autorizado) y desactiva "Confirm email" para que las cuentas creadas por el administrador queden listas.
4. Abre la aplicación: como no hay usuarios, aparece "Configuración inicial" para crear al administrador.

## 2. Ejecutar en local con Docker
```bash
cp .env.example .env        # completar valores
docker compose up -d --build
# web: http://localhost:8080   api: http://localhost:3000/health
docker compose --profile jobs run --rm alertas
docker compose --profile monitoring up -d   # Prometheus en http://localhost:9090
```

## 3. Desplegar en AWS gratis (Lambda)
Una sola función Lambda sirve la web y la API con HTTPS. No usa S3, Fargate, EC2 ni balanceador, y cabe en el cupo mensual gratuito de Lambda (1 millón de solicitudes y 400 000 GB-segundos).

1. Entra a la consola de AWS y abre **CloudShell** en la región **us-east-1**.
2. Ejecuta:
   ```bash
   git clone https://github.com/pchumpitaz28-web/warmistock.git && cd warmistock
   bash lambda/deploy.sh
   ```
3. Escribe el correo que recibirá el aviso si el consumo del mes supera 0,01 USD. Al final se muestra la dirección de la aplicación.

Para actualizar, ejecuta `git pull` y otra vez `bash lambda/deploy.sh`. Para eliminar todo: `bash lambda/deploy.sh borrar`.
Las tareas `alertas` y `backup` no se incluyen en este modo; el respaldo sigue en GitHub Actions.

## 4. Desplegar en AWS con contenedores (con costo)
1. Crea los repositorios de imágenes: `aws cloudformation deploy --stack-name warmistock-ecr --template-file infra/ecr.yaml`.
2. Crea un secreto en Secrets Manager con un JSON que tenga las claves `SUPABASE_SERVICE_ROLE_KEY`, `DATABASE_URL`, `ALERT_WEBHOOK_URL` y `METRICS_TOKEN`.
3. En GitHub, ve a **Settings → Secrets and variables → Actions** y configura:
   - **Secrets:** `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` (solo para AWS Academy) y `SECRETS_ARN`.
   - **Variables:** `AWS_REGION`, `VPC_ID`, `PUBLIC_SUBNET_IDS` (dos subredes separadas por coma), `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `ALARM_EMAIL` y `EXISTING_ROLE_ARN`. Esta última solo se usa en AWS Academy: allí va el ARN de `LabRole` y la región debe ser `us-east-1`.
4. Haz push a `main`. El pipeline prueba, construye, escanea, publica y despliega. Al final imprime la URL del balanceador.
5. Confirma la suscripción al correo de alarmas que te envía SNS.

## 5. Pruebas y evidencias
```bash
cd api && npm test                                   # 12 pruebas del servicio API
psql ... -f tests/auth_stub.sql -f supabase_schema.sql -f tests/security_tests.sql   # 17 pruebas de seguridad (P1–P17)
python3 loadtest/carga.py --url http://<alb>/health --usuarios 50 --segundos 300 --rampa 60 --csv carga.csv
```
Mientras corre la prueba de carga, revisa en el dashboard `warmistock` de CloudWatch cómo aumentan las tareas.

## 6. Respaldo y recuperación
- **Respaldo:** se ejecuta todos los días a las 02:00 (hora de Lima) con `pg_dump` en formato custom más una suma SHA-256. Se guarda en S3 cifrado durante 35 días. Si en 24 horas no se registra un respaldo exitoso, se dispara una alarma.
- **Restauración de prueba:** `restore.sh <archivo.dump>` con `TARGET_DATABASE_URL` apuntando a una base de datos de pruebas. Primero verifica la suma SHA-256.
- **Limitación:** el respaldo incluye el esquema `public`. Los usuarios de `auth` deben existir en el destino; para una recuperación completa se recomienda el plan Pro de Supabase con PITR.

## Roles
| Rol | Permisos |
|---|---|
| Administrador | Todo, incluida la creación de usuarios |
| Almacén | Ítems, entradas, salidas, conteo físico, importación, despacho y carga |
| Producción | Salidas de materiales, ingreso de producción terminada y estado de pedidos |
| Despacho | Pedidos, despacho con ticket y control de carga |
| Gerencia | Consulta, reportes y auditoría |
