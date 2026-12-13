#!/usr/bin/env python3
"""Prueba de carga de WarmiStock (solo librería estándar de Python 3.9+).

Simula usuarios concurrentes contra el balanceador y reporta latencia p50/p95/p99,
solicitudes por segundo y tasa de error. Guarda cada solicitud en un CSV para graficar.

Ejemplos:
  python3 carga.py --url http://<alb-dns>/health --usuarios 20 --segundos 120
  python3 carga.py --url http://<alb-dns>/ --usuarios 50 --segundos 300 --rampa 60 --csv resultados.csv
"""
import argparse, csv, statistics, threading, time, urllib.request, urllib.error


def percentil(valores, p):
    if not valores:
        return float('nan')
    v = sorted(valores)
    k = (len(v) - 1) * p / 100
    f, c = int(k), min(int(k) + 1, len(v) - 1)
    return v[f] + (v[c] - v[f]) * (k - f)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--url', required=True)
    ap.add_argument('--usuarios', type=int, default=10, help='usuarios concurrentes')
    ap.add_argument('--segundos', type=int, default=60, help='duración total')
    ap.add_argument('--rampa', type=int, default=0, help='segundos para llegar a todos los usuarios')
    ap.add_argument('--pausa', type=float, default=0.5, help='segundos entre solicitudes de un usuario')
    ap.add_argument('--token', default='', help='token Bearer (para /api/...)')
    ap.add_argument('--csv', default='')
    a = ap.parse_args()

    registros, lock = [], threading.Lock()
    fin = time.time() + a.segundos
    headers = {'User-Agent': 'warmistock-carga/1.0'}
    if a.token:
        headers['Authorization'] = f'Bearer {a.token}'

    def usuario(i):
        if a.rampa and a.usuarios > 1:
            time.sleep(a.rampa * i / (a.usuarios - 1))
        while time.time() < fin:
            t0 = time.perf_counter()
            estado = 0
            try:
                with urllib.request.urlopen(urllib.request.Request(a.url, headers=headers), timeout=10) as r:
                    r.read()
                    estado = r.status
            except urllib.error.HTTPError as e:
                estado = e.code
            except Exception:
                estado = -1
            ms = (time.perf_counter() - t0) * 1000
            with lock:
                registros.append((time.time(), i, estado, ms))
            time.sleep(a.pausa)

    hilos = [threading.Thread(target=usuario, args=(i,), daemon=True) for i in range(a.usuarios)]
    inicio = time.time()
    for h in hilos:
        h.start()
    for h in hilos:
        h.join()
    dur = time.time() - inicio

    lat = [r[3] for r in registros if 200 <= r[2] < 400]
    errores = sum(1 for r in registros if not (200 <= r[2] < 400))
    total = len(registros)
    print(f'Solicitudes: {total}  |  duración: {dur:.0f} s  |  throughput: {total / dur:.1f} req/s')
    print(f'Errores: {errores} ({100 * errores / max(total, 1):.2f} %)')
    if lat:
        print(f'Latencia (ms)  p50={percentil(lat, 50):.0f}  p95={percentil(lat, 95):.0f}  '
              f'p99={percentil(lat, 99):.0f}  media={statistics.mean(lat):.0f}  máx={max(lat):.0f}')
    if a.csv:
        with open(a.csv, 'w', newline='') as f:
            w = csv.writer(f)
            w.writerow(['timestamp', 'usuario', 'estado', 'latencia_ms'])
            w.writerows(registros)
        print(f'Detalle guardado en {a.csv}')


if __name__ == '__main__':
    main()
