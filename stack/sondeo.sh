#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# sondeo.sh: sonda de disponibilidad vista desde el cliente. Hace una petición cada 50 ms al LB y anota
# código HTTP, latencia, réplica de la app que respondió (cabecera X-Upstream) y nodo de datos que la atendió.
# Uso: ./sondeo.sh <lectura|cache|escritura> <segundos> <archivo.log>
#      ./sondeo.sh --resumir <archivo.log> [t_fallo_ms]
#   lectura   GET  /api/producto/<id>  (Redis y, si Redis no responde, MySQL)
#   cache     GET  /api/cache          (INCR en el maestro Redis: si el contador sigue, la caché tuvo continuidad)
#   escritura POST /api/pedido         (id propio por petición; falla.sh verifica después que ninguno se perdió)
# Formato del log: t_ms codigo latencia_ms upstream nodo dato
source "$(dirname "$0")/comun.sh"

p99() { sort -n | awk '{a[NR]=$1} END {i=int(NR*0.99+0.999); if (i<1) i=1; print a[i]+0}'; }   # percentil 99 (rango más cercano)

resumir() {  # resumir <log> [t_fallo]: una petición está "afectada" si falló o tardó más de 1 s
  awk -v tf="${2:-0}" -v p99="$(awk '{print $3}' "$1" | p99)" '
    { n++; t[n]=$1; cod[n]=$2; lat[n]=$3; nodo[n]=$5
      if ($2 ~ /^2/) ok++; else err++
      if ($3 > max) max = $3
      if (tf > 0 && $1 < tf && $2 ~ /^2/) antes = $5 }
    END {
      af = 0; mttr = 0; conm = -1
      for (i = 1; i <= n; i++) {
        if (tf > 0 && t[i] + lat[i] >= tf) {
          if (cod[i] !~ /^2/ || lat[i] > 1000) { af++; fin = t[i] + lat[i] - tf; if (fin > mttr) mttr = fin }
          if (conm < 0 && cod[i] ~ /^2/ && antes != "" && nodo[i] != antes && nodo[i] != "-") conm = t[i] + lat[i] - tf
        }
      }
      printf "peticiones=%d ok=%d errores=%d p99=%d ms max=%d ms", n, ok, err+0, p99, max
      if (tf > 0) printf " afectadas=%d MTTR=%.2f s conmutacion=%s", af, mttr/1000, (conm < 0 ? "-" : sprintf("%.2f s", conm/1000))
      if (tf > 0 && antes != "") printf " nodo_antes=%s", antes
      printf "\n" }' "$1"
}

[[ ${1:-} == --resumir ]] && { resumir "$2" "${3:-0}"; exit; }
(( $# == 3 )) || { sed -n '3,11p' "$0"; exit 1; }
tipo=$1 dur=$2 log=$3
URL=$URL_LB
cuerpo=$(mktemp)
trap 'rm -f "$cuerpo"' EXIT
fin=$(( $(ms) + dur * 1000 ))
: > "$log"
while (( $(ms) < fin )); do
  t=$(ms); dato=-
  case $tipo in
    lectura)   dato=$(( RANDOM % 1000 + 1 )); args=("$URL/api/producto/$dato") ;;
    cache)     args=("$URL/api/cache") ;;
    escritura) dato=$(</proc/sys/kernel/random/uuid)
               args=(-H 'Content-Type: application/json' -d "{\"id\":\"$dato\",\"producto\":7,\"cantidad\":1}" "$URL/api/pedido") ;;
    *) echo "tipo desconocido: $tipo" >&2; exit 1 ;;
  esac
  out=$(curl -s -m 20 -o "$cuerpo" -w '%{http_code} %{time_total} %header{x-upstream}' "${args[@]}" || true)
  read -r cod lat ups <<<"$out"
  b=$(<"$cuerpo")
  nodo=-
  [[ $tipo != lectura && $b =~ \"(db|redis)\":\"([^\"]*)\" ]] && nodo=${BASH_REMATCH[2]}
  [[ $tipo == cache && $b =~ \"valor\":([0-9]+) ]] && dato=${BASH_REMATCH[1]}
  lat=${lat:-0}; lat_us=$(( 10#${lat/[.,]/} ))
  ups=${ups// /}
  echo "$t ${cod:-000} $(( lat_us / 1000 )) ${ups:--} $nodo $dato" >> "$log"
  resto=$(( t + 50 - $(ms) ))
  (( resto > 0 )) && sleep "$(printf '0.%03d' "$resto")"
done
resumir "$log"
