#!/bin/sh
# Genera /tmp/config.js a partir de variables de entorno al iniciar el contenedor.
# Así la misma imagen sirve para desarrollo, pruebas y producción (12-factor).
set -eu
valid() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_.:/-]*$'; }
for v in "${SUPABASE_URL:-}" "${SUPABASE_ANON_KEY:-}"; do
  valid "$v" || { echo "Valor de configuración inválido" >&2; exit 1; }
done
case "${API_ENABLED:-false}" in true) API=true ;; *) API=false ;; esac
cat > /tmp/config.js <<CFG
window.WARMISTOCK_CONFIG = { supabaseUrl: "${SUPABASE_URL:-}", supabaseAnonKey: "${SUPABASE_ANON_KEY:-}", apiEnabled: ${API} };
CFG
echo "config.js generado (apiEnabled=${API})"
