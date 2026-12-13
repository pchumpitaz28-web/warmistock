// Pruebas automatizadas del servicio API (se ejecutan en el pipeline CI con `npm test`).
// Se levanta un Supabase simulado en memoria para no depender de la red.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { createApp, loadConfig, resumenStock } from '../src/app.js';
import { revisarStock } from '../src/alertas.js';

const PRODUCTOS = [
  { id: 1, codigo: 'MP-RES-001', nombre: 'Resina poliéster de uso general', tipo: 'materia_prima', categoria: 'Resina', unidad: 'kg', stock_actual: 88, stock_minimo: 100, costo_unitario: 16.8, ubicacion: 'A-R2', activo: true },
  { id: 2, codigo: 'PT-NAV-001', nombre: 'Bastón navideño 3 m', tipo: 'producto_terminado', categoria: 'Navidad', unidad: 'und', stock_actual: 8, stock_minimo: 6, costo_unitario: 650, ubicacion: 'PT-Z4', activo: true },
  { id: 3, codigo: 'IN-OLD-001', nombre: 'Ítem inactivo', tipo: 'insumo', categoria: 'X', unidad: 'und', stock_actual: 5, stock_minimo: 1, costo_unitario: 10, ubicacion: '', activo: false },
];
const MOVS = [
  { area: 'Moldeado (fibra y resina)', cantidad: 30, producto_id: 1 },
  { area: 'Despacho', cantidad: 6, producto_id: 2 },
];

let supa, api, base, webhookBodies = [];
const VALID = 'token.valido.usuario';

before(async () => {
  supa = http.createServer((req, res) => {
    if (req.url.startsWith('/webhook')) {
      let b = ''; req.on('data', c => (b += c)); req.on('end', () => { webhookBodies.push(JSON.parse(b)); res.end('ok'); });
      return;
    }
    const auth = req.headers.authorization;
    if (auth !== `Bearer ${VALID}` && auth !== 'Bearer service-role-key') { res.writeHead(401); return res.end('{}'); }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    if (req.url.startsWith('/rest/v1/productos?select=id')) return res.end(JSON.stringify(PRODUCTOS.map(({ id, costo_unitario }) => ({ id, costo_unitario }))));
    if (req.url.startsWith('/rest/v1/productos')) return res.end(JSON.stringify(PRODUCTOS));
    if (req.url.startsWith('/rest/v1/v_movimientos')) return res.end(JSON.stringify(MOVS));
    if (req.url.startsWith('/rest/v1/v_stock_bajo')) return res.end(JSON.stringify(PRODUCTOS.filter(p => p.activo && p.stock_actual <= p.stock_minimo)));
    res.writeHead(404); res.end('[]');
  }).listen(0);
  const supaUrl = `http://127.0.0.1:${supa.address().port}`;
  const config = loadConfig({ SUPABASE_URL: supaUrl, SUPABASE_ANON_KEY: 'anon', RATE_LIMIT_PER_MINUTE: '20', METRICS_TOKEN: 'm3tr1cs' });
  api = createApp(config, { logger: { log() {}, error() {} } }).server.listen(0);
  base = `http://127.0.0.1:${api.address().port}`;
  process.env.TEST_SUPA_URL = supaUrl;
});
after(() => { api.close(); supa.close(); });

const get = (path, headers = {}) => fetch(base + path, { headers });

test('GET /health responde 200 (usado por el balanceador)', async () => {
  const r = await get('/health');
  assert.equal(r.status, 200);
  assert.equal((await r.json()).status, 'ok');
});

test('los reportes exigen token de sesión (401 sin token)', async () => {
  assert.equal((await get('/api/reportes/stock')).status, 401);
  assert.equal((await get('/api/reportes/stock', { Authorization: 'Bearer <script>' })).status, 401);
});

test('un token rechazado por Supabase devuelve 401 sin exponer detalles', async () => {
  const r = await get('/api/reportes/stock', { Authorization: 'Bearer token.invalido' });
  assert.equal(r.status, 401);
  assert.deepEqual(Object.keys(await r.json()), ['error']);
});

test('reporte de stock: excluye inactivos y calcula el valor total', async () => {
  const r = await get('/api/reportes/stock', { Authorization: `Bearer ${VALID}` });
  assert.equal(r.status, 200);
  const body = await r.json();
  assert.equal(body.items, 2);
  assert.equal(body.valorTotal, 88 * 16.8 + 8 * 650);
  assert.deepEqual(body.bajoMinimo, ['MP-RES-001']);
});

test('reporte de stock en CSV con separador ; y BOM para Excel', async () => {
  const r = await get('/api/reportes/stock?formato=csv', { Authorization: `Bearer ${VALID}` });
  assert.match(r.headers.get('content-type'), /text\/csv/);
  const bytes = Buffer.from(await r.arrayBuffer());
  assert.deepEqual([...bytes.subarray(0, 3)], [0xef, 0xbb, 0xbf]);   // BOM UTF-8 para que Excel lea las tildes
  const txt = bytes.subarray(3).toString('utf8');
  assert.ok(txt.startsWith('Código;Nombre'));
  assert.equal(txt.trim().split('\r\n').length, 3);
});

test('consumo por área valoriza las salidas y valida fechas', async () => {
  assert.equal((await get('/api/reportes/consumo?desde=ayer&hasta=hoy', { Authorization: `Bearer ${VALID}` })).status, 400);
  const r = await get('/api/reportes/consumo?desde=2026-11-01&hasta=2026-11-30', { Authorization: `Bearer ${VALID}` });
  const body = await r.json();
  assert.equal(body.porArea['Moldeado (fibra y resina)'], 30 * 16.8);
  assert.equal(body.porArea.Despacho, 6 * 650);
});

test('solo se permite GET', async () => {
  const r = await fetch(base + '/api/reportes/stock', { method: 'DELETE' });
  assert.equal(r.status, 405);
});

test('/metrics exige token y expone contadores Prometheus', async () => {
  assert.equal((await get('/metrics')).status, 401);
  const txt = await (await get('/metrics', { Authorization: 'Bearer m3tr1cs' })).text();
  assert.match(txt, /warmistock_http_requests_total\{route="\/health",status="200"\}/);
  assert.match(txt, /warmistock_http_request_duration_seconds_bucket/);
});

test('el limitador devuelve 429 al superar el límite por minuto', async () => {
  let last;
  for (let i = 0; i < 25; i++) last = await get('/api/reportes/stock', { Authorization: `Bearer ${VALID}`, 'X-Forwarded-For': '10.9.9.9' });
  assert.equal(last.status, 429);
  assert.equal(last.headers.get('retry-after'), '60');
});

test('resumenStock redondea a 2 decimales', () => {
  const r = resumenStock([{ codigo: 'A', tipo: 'insumo', stock_actual: 3, stock_minimo: 1, costo_unitario: 0.1, activo: true }]);
  assert.equal(r.valorTotal, 0.3);
});

test('tarea de alertas: detecta stock bajo y notifica al webhook', async () => {
  webhookBodies = [];
  const items = await revisarStock({
    env: { SUPABASE_URL: process.env.TEST_SUPA_URL, SUPABASE_SERVICE_ROLE_KEY: 'service-role-key', ALERT_WEBHOOK_URL: process.env.TEST_SUPA_URL + '/webhook' },
    logger: { log() {} },
  });
  assert.equal(items.length, 1);
  assert.equal(webhookBodies.length, 1);
  assert.match(webhookBodies[0].text, /MP-RES-001/);
});

test('tarea de alertas: falla de forma explícita si falta la clave de servicio', async () => {
  await assert.rejects(() => revisarStock({ env: { SUPABASE_URL: 'http://x' }, logger: { log() {} } }), /SUPABASE_SERVICE_ROLE_KEY/);
});
