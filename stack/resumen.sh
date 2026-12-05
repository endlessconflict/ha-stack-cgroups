#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# resumen.sh: consolida mediciones/*.csv. Por escenario de carga: repeticiones, promedio y desviación de req/s
# y de p99, errores y disco; por tipo de fallo: errores, peticiones afectadas, MTTR y conmutación.
# Uso: ./resumen.sh [patrón]     (p. ej. ./resumen.sh escala)
source "$(dirname "$0")/comun.sh"
pat=${1:-.}
titulo "Carga: promedio ± desviación de las repeticiones"
printf '%-20s %3s %9s %7s %8s %8s %6s %6s %7s %6s\n' escenario n req/s ±sd media_ms p99_ms ±sd err w_await %util
# shellcheck disable=SC2010   # se necesita el orden por fecha, y los nombres los pone load.sh
for f in $(ls -tr "$MEDICIONES"/*.csv 2>/dev/null | grep -vE '_cgroups\.csv$|/falla_' | grep -E "$pat"); do
  awk -F, 'NR > 1 { n++; r += $9; r2 += $9*$9; m += $10; p += $11; p2 += $11*$11; e += $13; wa += $17; u += $18; esc = $2 }
    END { if (!n) exit
          sr = (n > 1) ? sqrt((r2 - r*r/n) / (n-1)) : 0; sp = (n > 1) ? sqrt((p2 - p*p/n) / (n-1)) : 0
          printf "%-20s %3d %9.1f %7.1f %8.2f %8.2f %6.2f %6d %7.2f %6.1f\n", esc, n, r/n, sr, m/n, p/n, sp, e, wa/n, u/n }' "$f"
done
if ls "$MEDICIONES"/falla_*.csv >/dev/null 2>&1; then
  titulo "Fallos inyectados con tráfico en curso"
  printf '%-8s %3s %10s %8s %9s %10s %10s %13s %13s\n' tipo n peticiones errores afectadas "MTTR prom" "MTTR máx" "conmut. prom" "errores fondo"
  for f in "$MEDICIONES"/falla_*.csv; do
    awk -F, 'NR > 1 { n++; pe += $7; e += $8; a += $9; m += $12; if ($12 > mx) mx = $12; t = $2
                      c = $13; sub(/ s$/, "", c); if (c != "-") { cn++; cs += c }; fe += $15 }
      END { if (n) printf "%-8s %3d %10d %8d %9d %8.2f s %8.2f s %11s %13d\n", t, n, pe, e, a, m/n, mx, (cn ? sprintf("%.2f s", cs/cn) : "-"), fe }' "$f"
  done
fi
