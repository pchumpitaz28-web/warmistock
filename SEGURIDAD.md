# Seguridad de WarmiStock (todo gratuito)

Ningún sistema es 100 % invulnerable, pero con estas capas un atacante necesitaría
una cuenta válida **y** los permisos de su rol para ver o cambiar algo.

## 1. Lo que ya trae el sistema

| Capa | Qué protege |
|---|---|
| Row Level Security en todas las tablas | La clave pública no da acceso a nada sin un usuario válido; cada rol solo lee y cambia lo que le corresponde. |
| Registro cerrado | Solo el administrador crea cuentas; un trigger rechaza cualquier registro no autorizado. |
| Administradores protegidos | Desde la aplicación nadie puede quitarles el rol ni desactivarlos (prueba P20). |
| Contraseñas | Mínimo 10 caracteres con letras y números; la contraseña temporal se cambia obligatoriamente en el primer ingreso. |
| Intentos de ingreso | Bloqueo de 5 minutos tras 5 intentos fallidos (además del límite propio de Supabase). |
| Inactividad | Aviso a los 25 minutos y cierre de sesión a los 30. |
| Datos íntegros | El kardex y los tickets no se pueden borrar ni modificar; los cambios quedan en Auditoría. |
| Navegador | Cabeceras de seguridad (CSP, anti-iframe, HTTPS estricto) en `_headers` y en Nginx; todo texto se limpia antes de mostrarse. |
| Fotos | Bucket privado; se ven solo con enlaces que vencen en una hora. |
| Pruebas | 20 pruebas automáticas de seguridad (P1–P20) en `tests/security_tests.sql`. |

## 2. Ajustes gratuitos en el panel de Supabase (hazlos una vez)

1. **Asesor de seguridad**: menú *Advisors → Security Advisor* → *Rerun linter*. No debe haber errores (en rojo).
   El aviso "Leaked password protection disabled" se puede ignorar: esa función es solo del plan de pago.
2. **Contraseñas**: *Authentication → Sign In / Providers → Email*:
   - *Minimum password length*: **10**.
   - *Password requirements*: **Letters and digits** (letras y números).
3. **Dirección del sitio**: *Authentication → URL Configuration → Site URL*: la dirección donde publiques la app.
4. **Claves**: nunca compartas la *Secret key* (ni la antigua *service_role*). Solo la clave **publishable** va en la app.
   Si alguna se filtró: *Project Settings → API Keys* → genera una nueva y elimina la anterior.
5. **Contraseña de la base de datos**: *Project Settings → Database → Reset database password* si alguien más la conoce.
6. **Doble verificación (2FA) en las cuentas de los dueños**: activa 2FA en tu cuenta de Supabase
   (*Account → Security*) y en GitHub (*Settings → Password and authentication*). Si roban esas cuentas,
   roban todo; es la medida gratuita más importante.

## 3. Respaldo diario gratuito (el plan gratuito de Supabase no hace copias)

El archivo `.github/workflows/respaldo-supabase.yml` copia la base de datos cada día a las 3:00 a. m.,
la **cifra con AES-256** y la guarda 30 días en GitHub (gratis: ~1 minuto de Actions al día).

Configuración, una sola vez:
1. Sube el proyecto a un repositorio **privado** de GitHub.
2. En Supabase pulsa **Connect** → **Session pooler** y copia la URI (GitHub no puede usar la conexión directa).
   Cambia `[YOUR-PASSWORD]` por la contraseña de la base de datos.
3. En GitHub: *Settings → Secrets and variables → Actions → New repository secret*:
   - `SUPABASE_DB_URL` = la URI del paso 2.
   - `BACKUP_PASSPHRASE` = una frase larga que solo conozca el administrador (guárdala en un lugar seguro; sin ella no se puede restaurar).
4. *Actions → Respaldo diario de Supabase → Run workflow* para probarlo. Debe terminar en verde.

Para restaurar (solo si se perdió información):
```bash
gpg -d -o warmistock.dump warmistock_AAAA-MM-DD.dump.gpg      # pide la frase
pg_restore --no-owner --clean --if-exists -d "URI_DE_SUPABASE" warmistock.dump
```
Las fotos de los pedidos (Storage) no van en el respaldo; descárgalas de vez en cuando desde *Storage → pedidos*.

## 4. Publicar la app gratis con HTTPS

Netlify o Cloudflare Pages (planes gratuitos) publican la carpeta del proyecto con HTTPS y aplican
automáticamente las cabeceras de seguridad del archivo `_headers`.

## 5. Buenas prácticas del equipo

- Una cuenta por persona; nunca compartir usuarios.
- Cuando alguien deja la empresa: **Administración → Usuarios → Desactivado** el mismo día.
- Revisar **Administración → Auditoría** una vez por semana.
- No abrir la app en computadoras públicas; cerrar sesión al terminar.
