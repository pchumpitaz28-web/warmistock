// WarmiStock en AWS Lambda: una sola función sirve la web y la API (Function URL con HTTPS).
// Hace el mismo trabajo que los contenedores "web" (Nginx) y "api" (Node.js), sin servidores encendidos.
import http from 'node:http';
import { createHash } from 'node:crypto';
import { gzipSync } from 'node:zlib';
import { readdirSync, readFileSync } from 'node:fs';
import { extname, join, relative, sep } from 'node:path';
import { createApp, loadConfig } from './api/app.js';

const PUBLIC_DIR = join(import.meta.dirname, 'public');

const TIPOS = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.webmanifest': 'application/manifest+json; charset=utf-8',
  '.png': 'image/png',
};

// Mismas cabeceras que docker/web/security-headers.conf
const SEGURIDAD = {
  'x-content-type-options': 'nosniff',
  'x-frame-options': 'DENY',
  'referrer-policy': 'strict-origin-when-cross-origin',
  'permissions-policy': 'camera=(self), microphone=(), geolocation=()',
  'strict-transport-security': 'max-age=31536000',
  'cross-origin-opener-policy': 'same-origin',
  'content-security-policy': "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src https://fonts.gstatic.com; connect-src 'self' https://*.supabase.co wss://*.supabase.co; img-src 'self' data: blob: https://*.supabase.co; worker-src 'self'; manifest-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'",
};

function recurso(cuerpo, tipo, cache) {
  return {
    cuerpo,
    gzip: tipo.startsWith('image/') ? null : gzipSync(cuerpo),
    tipo,
    cache,
    etag: `"${createHash('sha256').update(cuerpo).digest('hex').slice(0, 32)}"`,
  };
}

function configJs(env) {
  const valor = nombre => {
    const v = env[nombre] || '';
    if (!/^[A-Za-z0-9_.:/-]*$/.test(v)) throw new Error(`Valor de configuración inválido: ${nombre}`);
    return v;
  };
  const cfg = { supabaseUrl: valor('SUPABASE_URL'), supabaseAnonKey: valor('SUPABASE_ANON_KEY'), apiEnabled: true };
  return Buffer.from(`window.WARMISTOCK_CONFIG = ${JSON.stringify(cfg)};\n`);
}

// Solo se sirven los archivos cargados aquí al iniciar: no se arma ninguna ruta de disco con datos del visitante.
function cargarArchivos(env) {
  const archivos = new Map();
  for (const f of readdirSync(PUBLIC_DIR, { recursive: true, withFileTypes: true })) {
    const tipo = TIPOS[extname(f.name)];
    if (!f.isFile() || !tipo) continue;
    const completa = join(f.parentPath, f.name);
    const ruta = '/' + relative(PUBLIC_DIR, completa).split(sep).join('/');
    const cache = /^\/(vendor|icons)\//.test(ruta) ? 'public, max-age=604800' : 'no-cache';
    archivos.set(ruta, recurso(readFileSync(completa), tipo, cache));
  }
  archivos.set('/config.js', recurso(configJs(env), TIPOS['.js'], 'no-store'));
  return archivos;
}

const archivos = cargarArchivos(process.env);

// La API existente se reutiliza sin cambios: escucha solo dentro de la función.
const { server } = createApp(loadConfig());
const puerto = new Promise((resolve, reject) => {
  server.once('error', reject);
  server.listen(0, '127.0.0.1', () => resolve(server.address().port));
});

async function llamarApi(metodo, ruta, query, headers, ip) {
  const port = await puerto;
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1', port, method: metodo, agent: false,
      path: ruta + (query ? `?${query}` : ''),
      // La IP la informa AWS; no se confía en un x-forwarded-for enviado por el visitante.
      headers: { 'x-forwarded-for': ip, ...(headers.authorization ? { authorization: headers.authorization } : {}) },
    }, res => {
      const partes = [];
      res.on('data', p => partes.push(p));
      res.on('error', reject);
      res.on('end', () => {
        const { connection, 'keep-alive': _k, 'transfer-encoding': _t, date, ...h } = res.headers;
        resolve({ statusCode: res.statusCode, headers: { ...SEGURIDAD, ...h }, body: Buffer.concat(partes).toString('base64'), isBase64Encoded: true });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

const texto = (statusCode, body, extra = {}) => ({ statusCode, headers: { ...SEGURIDAD, 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store', ...extra }, body });

export async function handler(event) {
  const metodo = event.requestContext?.http?.method || 'GET';
  const ruta = event.rawPath || '/';
  const headers = event.headers || {};

  if (ruta === '/health') return texto(200, 'ok\n');
  if (ruta.startsWith('/api/')) return llamarApi(metodo, ruta, event.rawQueryString, headers, event.requestContext?.http?.sourceIp || '');
  if (metodo !== 'GET' && metodo !== 'HEAD') return texto(405, 'Método no permitido\n', { allow: 'GET, HEAD' });

  const r = archivos.get(ruta === '/' ? '/index.html' : ruta);
  if (!r) return texto(404, 'No encontrado\n');

  const salida = { ...SEGURIDAD, 'content-type': r.tipo, 'cache-control': r.cache, etag: r.etag, vary: 'Accept-Encoding' };
  if (headers['if-none-match']?.includes(r.etag)) return { statusCode: 304, headers: salida, body: '' };

  const comprimir = r.gzip && /\bgzip\b/.test(headers['accept-encoding'] || '');
  if (comprimir) salida['content-encoding'] = 'gzip';
  return { statusCode: 200, headers: salida, body: metodo === 'HEAD' ? '' : (comprimir ? r.gzip : r.cuerpo).toString('base64'), isBase64Encoded: true };
}
