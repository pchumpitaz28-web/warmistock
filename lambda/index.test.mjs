// Pruebas de la función sobre el paquete ya armado:
//   bash lambda/deploy.sh build && node --test lambda/index.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { gunzipSync } from 'node:zlib';

process.env.SUPABASE_URL = 'https://ejemplo.supabase.co';
process.env.SUPABASE_ANON_KEY = 'sb_publishable_prueba';
const { handler } = await import('./dist/index.js');

const pedir = (rawPath, { method = 'GET', headers = {}, query = '' } = {}) =>
  handler({ rawPath, rawQueryString: query, headers, requestContext: { http: { method, sourceIp: '203.0.113.7' } } });
const cuerpo = r => Buffer.from(r.body, r.isBase64Encoded ? 'base64' : 'utf8');

test('la portada se sirve con cabeceras de seguridad', async () => {
  const r = await pedir('/');
  assert.equal(r.statusCode, 200);
  assert.match(r.headers['content-type'], /text\/html/);
  assert.match(r.headers['content-security-policy'], /frame-ancestors 'none'/);
  assert.match(cuerpo(r).toString(), /WarmiStock/);
});

test('comprime con gzip cuando el navegador lo acepta', async () => {
  const normal = await pedir('/index.html');
  const r = await pedir('/index.html', { headers: { 'accept-encoding': 'gzip, br' } });
  assert.equal(r.headers['content-encoding'], 'gzip');
  assert.deepEqual(gunzipSync(cuerpo(r)), cuerpo(normal));
});

test('responde 304 si el archivo no cambió', async () => {
  const { headers } = await pedir('/sw.js');
  const r = await pedir('/sw.js', { headers: { 'if-none-match': headers.etag } });
  assert.equal(r.statusCode, 304);
  assert.equal(r.body, '');
});

test('las imágenes llegan intactas', async () => {
  const r = await pedir('/icons/icon-192.png');
  assert.equal(r.headers['content-type'], 'image/png');
  assert.equal(cuerpo(r).subarray(1, 4).toString(), 'PNG');
});

test('config.js activa la API y no se guarda en caché', async () => {
  const r = await pedir('/config.js');
  assert.match(cuerpo(r).toString(), /"supabaseUrl":"https:\/\/ejemplo\.supabase\.co".*"apiEnabled":true/);
  assert.equal(r.headers['cache-control'], 'no-store');
});

test('no expone archivos internos ni permite salir de la carpeta pública', async () => {
  for (const ruta of ['/index.js', '/package.json', '/api.js', '/../index.js', '/%2e%2e/package.json', '/.env', '/metrics'])
    assert.equal((await pedir(ruta)).statusCode, 404, ruta);
});

test('la web solo acepta GET y HEAD', async () => {
  assert.equal((await pedir('/', { method: 'POST' })).statusCode, 405);
  assert.equal((await pedir('/', { method: 'HEAD' })).body, '');
});

test('la API exige sesión', async () => {
  const r = await pedir('/api/reportes/stock');
  assert.equal(r.statusCode, 401);
  assert.match(cuerpo(r).toString(), /token de sesión/);
});

test('el límite por IP no se evita falsificando x-forwarded-for', async () => {
  let ultimo;
  for (let i = 0; i < 65; i++) ultimo = await pedir('/api/reportes/stock', { headers: { 'x-forwarded-for': `10.0.0.${i}` } });
  assert.equal(ultimo.statusCode, 429);
});

test.after(() => setImmediate(() => process.exit()));
