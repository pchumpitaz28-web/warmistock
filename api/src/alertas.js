// Tarea programada (EventBridge → ECS RunTask): revisa el stock mínimo y notifica.
// Usa la clave service_role SOLO en el servidor (nunca en el navegador).
import { pathToFileURL } from 'node:url';

export async function revisarStock({ env = process.env, fetchImpl = fetch, logger = console } = {}) {
  const url = (env.SUPABASE_URL || '').replace(/\/+$/, '');
  const key = env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error('Faltan SUPABASE_URL o SUPABASE_SERVICE_ROLE_KEY');
  const res = await fetchImpl(`${url}/rest/v1/v_stock_bajo?select=codigo,nombre,unidad,stock_actual,stock_minimo&order=codigo`, {
    headers: { apikey: key, Authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(10000),
  });
  if (!res.ok) throw new Error(`Supabase respondió ${res.status}`);
  const items = await res.json();
  logger.log(JSON.stringify({ level: 'info', msg: 'ALERTAS_OK', itemsBajoMinimo: items.length }));
  if (items.length && env.ALERT_WEBHOOK_URL) {
    const texto = `WarmiStock: ${items.length} ítem(s) en o bajo el stock mínimo\n` +
      items.map(i => `• ${i.codigo} ${i.nombre}: ${i.stock_actual} ${i.unidad} (mín. ${i.stock_minimo})`).join('\n');
    // "text" lo usan Slack y Google Chat; "content" lo usa Discord.
    const r = await fetchImpl(env.ALERT_WEBHOOK_URL, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ text: texto, content: texto }) });
    if (!r.ok) throw new Error(`El webhook respondió ${r.status}`);
  }
  return items;
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  revisarStock().then(() => process.exit(0)).catch(e => { console.error(JSON.stringify({ level: 'error', msg: 'ALERTAS_ERROR', error: e.message })); process.exit(1); });
}
