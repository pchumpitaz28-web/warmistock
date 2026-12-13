// Cliente mínimo para la API REST de Supabase (PostgREST).
export function createSupabaseClient(config, fetchImpl = fetch) {
  async function request(path, { token, key = config.supabaseAnonKey, method = 'GET', body } = {}) {
    if (!config.supabaseUrl) throw new Error('SUPABASE_URL no configurada');
    const res = await fetchImpl(`${config.supabaseUrl}/rest/v1/${path}`, {
      method,
      headers: { apikey: key, Authorization: `Bearer ${token || key}`, 'Content-Type': 'application/json' },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) { const e = new Error(`Supabase respondió ${res.status}`); e.status = res.status; throw e; }
    return res.json();
  }
  return { get: (path, token) => request(path, { token }), request };
}
