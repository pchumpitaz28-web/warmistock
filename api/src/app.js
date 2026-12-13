// Servicio API de WarmiStock (contenedor "api").
// Sin dependencias externas: solo módulos nativos de Node.js 20.
// Responsabilidades:
//   - Reportes consolidados generados en el servidor (respetando RLS: se reenvía el JWT del usuario).
//   - Endpoints de salud y métricas para el balanceador y el monitoreo.
import http from 'node:http';
import { createMetrics } from './metrics.js';
import { createSupabaseClient } from './supabase.js';

const TIPOS = { materia_prima: 'Materia prima', insumo: 'Insumo', producto_terminado: 'Producto terminado' };

export function loadConfig(env = process.env) {
  return {
    port: Number(env.PORT || 3000),
    supabaseUrl: (env.SUPABASE_URL || '').replace(/\/+$/, ''),
    supabaseAnonKey: env.SUPABASE_ANON_KEY || '',
    allowedOrigin: env.ALLOWED_ORIGIN || '',
    metricsToken: env.METRICS_TOKEN || '',
    rateLimitPerMinute: Number(env.RATE_LIMIT_PER_MINUTE || 60),
    version: env.APP_VERSION || 'dev',
  };
}

function json(res, status, body, extra = {}) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', ...extra });
  res.end(JSON.stringify(body));
}

function csvCell(v) {
  const s = String(v ?? '');
  return /[;"\n]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}

// Limitador simple por IP (ventana fija de 60 s). Mitiga abuso y protege la cuota de Supabase.
function createRateLimiter(limit) {
  const hits = new Map();
  return ip => {
    const now = Date.now();
    const w = hits.get(ip);
    if (!w || now - w.start >= 60_000) { hits.set(ip, { start: now, count: 1 }); return true; }
    w.count += 1;
    return w.count <= limit;
  };
}

export function resumenStock(productos) {
  const activos = productos.filter(p => p.activo !== false);
  const porTipo = {};
  let valorTotal = 0;
  const bajoMinimo = [];
  for (const p of activos) {
    const valor = Number(p.stock_actual) * Number(p.costo_unitario);
    valorTotal += valor;
    porTipo[p.tipo] = (porTipo[p.tipo] || 0) + valor;
    if (Number(p.stock_actual) <= Number(p.stock_minimo)) bajoMinimo.push(p.codigo);
  }
  return {
    items: activos.length,
    valorTotal: Math.round(valorTotal * 100) / 100,
    valorPorTipo: Object.fromEntries(Object.entries(porTipo).map(([k, v]) => [k, Math.round(v * 100) / 100])),
    bajoMinimo,
  };
}

export function createApp(config, { fetchImpl = fetch, logger = console } = {}) {
  const metrics = createMetrics();
  const allow = createRateLimiter(config.rateLimitPerMinute);
  const supa = createSupabaseClient(config, fetchImpl);

  const securityHeaders = {
    'X-Content-Type-Options': 'nosniff',
    'Cache-Control': 'no-store',
    ...(config.allowedOrigin ? { 'Access-Control-Allow-Origin': config.allowedOrigin, Vary: 'Origin' } : {}),
  };

  async function route(req, res, url) {
    if (req.method === 'OPTIONS') {
      res.writeHead(204, { ...securityHeaders, 'Access-Control-Allow-Headers': 'Authorization', 'Access-Control-Allow-Methods': 'GET' });
      return res.end();
    }
    if (req.method !== 'GET') return json(res, 405, { error: 'Método no permitido' }, securityHeaders);

    if (url.pathname === '/health') return json(res, 200, { status: 'ok', version: config.version, uptime: Math.round(process.uptime()) }, securityHeaders);

    if (url.pathname === '/metrics') {
      if (config.metricsToken && req.headers.authorization !== `Bearer ${config.metricsToken}`) return json(res, 401, { error: 'No autorizado' }, securityHeaders);
      res.writeHead(200, { 'Content-Type': 'text/plain; version=0.0.4' });
      return res.end(metrics.render());
    }

    if (!url.pathname.startsWith('/api/')) return json(res, 404, { error: 'No encontrado' }, securityHeaders);

    const ip = (req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').split(',')[0].trim();
    if (!allow(ip)) { metrics.inc('rate_limited_total'); return json(res, 429, { error: 'Demasiadas solicitudes, intenta en un minuto' }, { ...securityHeaders, 'Retry-After': '60' }); }

    const auth = req.headers.authorization || '';
    if (!/^Bearer [A-Za-z0-9._-]+$/.test(auth)) return json(res, 401, { error: 'Falta el token de sesión' }, securityHeaders);
    const token = auth.slice(7);

    if (url.pathname === '/api/reportes/stock') {
      // Se consulta con el token del usuario: la política RLS decide qué puede ver.
      const productos = await supa.get('productos?select=codigo,nombre,tipo,categoria,unidad,stock_actual,stock_minimo,costo_unitario,ubicacion,activo&order=codigo', token);
      if (url.searchParams.get('formato') === 'csv') {
        const rows = [['Código', 'Nombre', 'Tipo', 'Categoría', 'Unidad', 'Stock', 'Mínimo', 'Costo unit.', 'Valor', 'Ubicación'],
          ...productos.filter(p => p.activo !== false).map(p => [p.codigo, p.nombre, TIPOS[p.tipo] || p.tipo, p.categoria, p.unidad, p.stock_actual, p.stock_minimo, p.costo_unitario, (p.stock_actual * p.costo_unitario).toFixed(2), p.ubicacion])];
        res.writeHead(200, { ...securityHeaders, 'Content-Type': 'text/csv; charset=utf-8', 'Content-Disposition': 'attachment; filename="stock.csv"' });
        return res.end('﻿' + rows.map(r => r.map(csvCell).join(';')).join('\r\n'));
      }
      return json(res, 200, resumenStock(productos), securityHeaders);
    }

    if (url.pathname === '/api/reportes/consumo') {
      const desde = url.searchParams.get('desde'), hasta = url.searchParams.get('hasta');
      const iso = /^\d{4}-\d{2}-\d{2}$/;
      if (!iso.test(desde || '') || !iso.test(hasta || '')) return json(res, 400, { error: 'Parámetros desde/hasta con formato AAAA-MM-DD' }, securityHeaders);
      const movs = await supa.get(`v_movimientos?select=area,cantidad,producto_id&tipo=eq.salida&creado_en=gte.${desde}T00:00:00&creado_en=lte.${hasta}T23:59:59`, token);
      const productos = await supa.get('productos?select=id,costo_unitario', token);
      const costo = Object.fromEntries(productos.map(p => [p.id, Number(p.costo_unitario)]));
      const porArea = {};
      for (const m of movs) porArea[m.area || 'Sin área'] = (porArea[m.area || 'Sin área'] || 0) + Number(m.cantidad) * (costo[m.producto_id] || 0);
      return json(res, 200, { desde, hasta, porArea }, securityHeaders);
    }

    return json(res, 404, { error: 'No encontrado' }, securityHeaders);
  }

  const server = http.createServer(async (req, res) => {
    const start = process.hrtime.bigint();
    const url = new URL(req.url, 'http://localhost');
    try {
      await route(req, res, url);
    } catch (err) {
      // Nunca se expone el detalle interno al cliente (OWASP A10).
      logger.error(JSON.stringify({ level: 'error', msg: err.message, path: url.pathname }));
      if (!res.headersSent) json(res, err.status === 401 ? 401 : 502, { error: err.status === 401 ? 'Sesión inválida o expirada' : 'Error al consultar la base de datos' }, securityHeaders);
    } finally {
      const seconds = Number(process.hrtime.bigint() - start) / 1e9;
      metrics.observe(url.pathname.startsWith('/api/') ? url.pathname : url.pathname === '/health' || url.pathname === '/metrics' ? url.pathname : 'otro', res.statusCode, seconds);
      logger.log(JSON.stringify({ level: 'info', method: req.method, path: url.pathname, status: res.statusCode, ms: Math.round(seconds * 1000) }));
    }
  });
  return { server, metrics };
}
