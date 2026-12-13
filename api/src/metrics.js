// Métricas en formato Prometheus (texto). Se exponen en /metrics.
const BUCKETS = [0.05, 0.1, 0.25, 0.5, 1, 2.5, 5];

export function createMetrics() {
  const counters = new Map();          // nombre -> valor
  const requests = new Map();          // `${ruta}|${status}` -> cantidad
  const hist = new Map();              // ruta -> { buckets[], sum, count }

  return {
    inc(name, by = 1) { counters.set(name, (counters.get(name) || 0) + by); },
    set(name, value) { counters.set(name, value); },
    observe(route, status, seconds) {
      const k = `${route}|${status}`;
      requests.set(k, (requests.get(k) || 0) + 1);
      const h = hist.get(route) || { buckets: BUCKETS.map(() => 0), sum: 0, count: 0 };
      BUCKETS.forEach((b, i) => { if (seconds <= b) h.buckets[i] += 1; });
      h.sum += seconds; h.count += 1; hist.set(route, h);
    },
    render() {
      const out = [];
      out.push('# HELP warmistock_http_requests_total Solicitudes HTTP atendidas', '# TYPE warmistock_http_requests_total counter');
      for (const [k, v] of requests) { const [route, status] = k.split('|'); out.push(`warmistock_http_requests_total{route="${route}",status="${status}"} ${v}`); }
      out.push('# HELP warmistock_http_request_duration_seconds Latencia de las solicitudes', '# TYPE warmistock_http_request_duration_seconds histogram');
      for (const [route, h] of hist) {
        BUCKETS.forEach((b, i) => out.push(`warmistock_http_request_duration_seconds_bucket{route="${route}",le="${b}"} ${h.buckets[i]}`));
        out.push(`warmistock_http_request_duration_seconds_bucket{route="${route}",le="+Inf"} ${h.count}`);
        out.push(`warmistock_http_request_duration_seconds_sum{route="${route}"} ${h.sum.toFixed(6)}`);
        out.push(`warmistock_http_request_duration_seconds_count{route="${route}"} ${h.count}`);
      }
      for (const [name, v] of counters) out.push(`# TYPE warmistock_${name} counter`, `warmistock_${name} ${v}`);
      out.push('# TYPE warmistock_process_uptime_seconds gauge', `warmistock_process_uptime_seconds ${Math.round(process.uptime())}`);
      return out.join('\n') + '\n';
    },
  };
}
