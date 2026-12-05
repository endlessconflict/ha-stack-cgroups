#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# load.sh: carga reproducible con hey (una ruta) o wrk (rutas al azar) y >= 3 repeticiones.
# Por repetición registra req/s, latencia media, p99 y errores, y lo que el kernel vio durante la corrida:
# cpu.stat (uso y throttling), memory.current y pids.current máximos, PSI e io.stat de cada contenedor,
# más iostat -dx del disco. El generador corre en su propio scope de systemd con CPU y memoria limitadas.
# Uso: ./load.sh <escenario> <ruta> [-c 64] [-d 20] [-r 3] [-m GET|POST] [-q qps_por_worker] [--wrk]
#   ./load.sh escala-r2 /api/catalogo -c 64 -d 20 -r 3
#   ./load.sh escritura-r2 /api/pedido -m POST -c 32
#   N_ARCHIVOS=400 ./load.sh assets-256m '/grande/%d.bin' --wrk        (con --wrk, %d va de 1 a N_ARCHIVOS)
# Resultados: mediciones/<escenario>.csv y mediciones/<escenario>_cgroups.csv
source "$(dirname "$0")/comun.sh"
uso() { sed -n '3,12p' "$0"; exit 1; }
(( $# >= 2 )) || uso
ESC=$1; RUTA=$2; shift 2
C=64; D=20; R=3; M=GET; Q=0; HERR=hey; DISCO=${DISCO:-sda}
while (( $# )); do
  case $1 in
    -c) C=$2; shift 2 ;; -d) D=$2; shift 2 ;; -r) R=$2; shift 2 ;;
    -m) M=$2; shift 2 ;; -q) Q=$2; shift 2 ;; --wrk) HERR=wrk; shift ;; --redis) HERR=redis; shift ;; *) uso ;;
  esac
done
mkdir -p "$MEDICIONES"

# --redis: redis-benchmark contra un Redis aislado con el mismo presupuesto que redis-1/2 (sin persistencia),
# para comparar io-threads 1 y 2 sin tocar la caché en producción. Ej.: REDIS_IO_THREADS=1 ./load.sh redis-io1 - --redis
if [[ $HERR == redis ]]; then
  docker rm -f redis-banco >/dev/null 2>&1 || true
  # shellcheck disable=SC2046
  docker run -d --name redis-banco --network "$RED" $(limites redis-1) "$IMG_REDIS" redis-server --save "" --appendonly no \
    --maxmemory 96mb --maxmemory-policy allkeys-lru --io-threads "$REDIS_IO_THREADS" --io-threads-do-reads yes >/dev/null
  sleep 1
  titulo "$ESC: redis-benchmark -c $C, SET y GET de 256 B, io-threads $REDIS_IO_THREADS, $R repeticiones"
  echo "hilos de redis-banco: $(ps -L -o comm= -p "$(pid_de redis-banco)" | sort | uniq -c | awk '{printf "%s(%s) ", $2, $1}')"
  for rep in $(seq 1 "$R"); do
    docker run --rm --network "$RED" --cpus 2 "$IMG_REDIS" redis-benchmark -h redis-banco -c "$C" -n 300000 -r 100000 -d 256 \
      -t set,get --threads 2 --csv 2>/dev/null | tr -d '"' | awk -F, -v esc="$ESC" -v rep="$rep" -v c="$C" -v dir="$MEDICIONES" -v f="$(date -Is)" '
        NR > 1 { t = tolower($1); csv = dir "/" esc "-" t ".csv"
                 if ((getline l < csv) <= 0) print "fecha,escenario,rep,herramienta,ruta,metodo,c,dur_s,rps,lat_media_ms,p99_ms,peticiones,errores,disco_r_s,disco_w_s,disco_r_await_ms,disco_w_await_ms,disco_util_pct" > csv
                 close(csv)
                 printf "%s,%s-%s,%s,redis-benchmark,%s,-,%s,0,%s,%s,%s,300000,0,0,0,0,0,0\n", f, esc, t, rep, $1, c, $2, $3, $7 >> csv
                 printf "rep %d  %-4s req/s=%9s  media=%s ms  p99=%s ms\n", rep, $1, $2, $3, $7 }'
    sleep 2
  done
  docker rm -f redis-banco >/dev/null
  for t in set get; do tail -n "$R" "$MEDICIONES/$ESC-$t.csv" | awk -F, -v t="$t" '{ n++; r += $9; p += $11 } END { printf "\033[1;32mpromedio %s: req/s=%.0f  p99=%.3f ms\033[0m\n", toupper(t), r/n, p/n }'; done
  exit 0
fi
CSV="$MEDICIONES/$ESC.csv"; CSVC="$MEDICIONES/${ESC}_cgroups.csv"
[[ -f $CSV ]]  || echo "fecha,escenario,rep,herramienta,ruta,metodo,c,dur_s,rps,lat_media_ms,p99_ms,peticiones,errores,disco_r_s,disco_w_s,disco_r_await_ms,disco_w_await_ms,disco_util_pct" > "$CSV"
[[ -f $CSVC ]] || echo "escenario,rep,contenedor,cpu_pct,throttled_pct,nr_throttled,mem_max_mb,pids_max,psi_cpu_pct,psi_mem_pct,psi_io_pct,io_r_mb,io_w_mb" > "$CSVC"

mapfile -t CONT < <(docker ps --filter "network=$RED" --format '{{.Names}}' | grep -E '^(lb|assets|app-[0-9]|redis-[0-9]|mysql-[0-9])$' | sort)
declare -A CGP
for c in "${CONT[@]}"; do CGP[$c]=$(cg "$c"); done
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

generador() {
  local cmd
  if [[ $HERR == hey ]]; then
    cmd=(hey -z "${D}s" -c "$C")
    (( Q > 0 )) && cmd+=(-q "$Q")
    [[ $M == POST ]] && cmd+=(-m POST -T application/json -d '{"cantidad":1}')
    cmd+=("$URL_LB$RUTA")
  else
    cmd=(wrk -t 2 -c "$C" -d "${D}s" --latency -s "$RAIZ/carga/aleatorio.lua" "$URL_LB")
  fi
  # Scope propio: 1 CPU y 512 MiB como techo, y oom_score_adj 1000 (si la VM se queda sin memoria, muere primero la carga).
  sudo env PATRON="$RUTA" N_ARCHIVOS="${N_ARCHIVOS:-400}" systemd-run --scope --quiet --unit="carga-$$-$1" \
    -p CPUQuota=100% -p MemoryMax=512M choom -n 1000 -- "${cmd[@]}"
}

foto() {  # contenedor uso_usec nr_throttled throttled_usec psi_cpu psi_mem psi_io rbytes wbytes
  local c
  for c in "${CONT[@]}"; do
    awk -v c="$c" '
      FILENAME ~ /cpu\.stat$/ { if ($1=="usage_usec") u=$2; if ($1=="nr_throttled") n=$2; if ($1=="throttled_usec") t=$2 }
      FILENAME ~ /cpu\.pressure$/    && $1=="some" { split($5,a,"="); pc=a[2] }
      FILENAME ~ /memory\.pressure$/ && $1=="some" { split($5,a,"="); pm=a[2] }
      FILENAME ~ /io\.pressure$/     && $1=="some" { split($5,a,"="); pi=a[2] }
      FILENAME ~ /io\.stat$/ { for (i=2; i<=NF; i++) { split($i,a,"="); if (a[1]=="rbytes") rb+=a[2]; if (a[1]=="wbytes") wb+=a[2] } }
      END { print c, u+0, n+0, t+0, pc+0, pm+0, pi+0, rb+0, wb+0 }' \
      "${CGP[$c]}/cpu.stat" "${CGP[$c]}/cpu.pressure" "${CGP[$c]}/memory.pressure" "${CGP[$c]}/io.pressure" "${CGP[$c]}/io.stat"
  done
}

muestreo() {  # máximo de memory.current y pids.current de cada contenedor, una lectura por segundo
  local fin=$(( $(ms) + D * 1000 )) c m p
  declare -A mm pp
  while (( $(ms) < fin )); do
    for c in "${CONT[@]}"; do
      m=$(<"${CGP[$c]}/memory.current"); p=$(<"${CGP[$c]}/pids.current")
      (( m > ${mm[$c]:-0} )) && mm[$c]=$m
      (( p > ${pp[$c]:-0} )) && pp[$c]=$p
    done
    sleep 1
  done
  for c in "${CONT[@]}"; do echo "$c ${mm[$c]:-0} ${pp[$c]:-0}"; done
}

a_ms() { awk -v v="$1" 'BEGIN { if (v ~ /us$/) print v/1000; else if (v ~ /ms$/) print v+0; else if (v ~ /s$/) print v*1000; else print v+0 }'; }

titulo "$ESC: $HERR $M $URL_LB$RUTA  c=$C  ${D}s x $R"
for rep in $(seq 1 "$R"); do
  foto > "$TMP/a"
  iostat -dxy -k "$DISCO" 1 "$D" > "$TMP/io" 2>/dev/null &
  muestreo > "$TMP/m" &
  t0=$(ms)
  generador "$rep" > "$TMP/out" 2>&1 || true
  t1=$(ms)
  wait
  foto > "$TMP/b"

  if [[ $HERR == hey ]]; then
    read -r rps media p99 total err < <(awk '
      /Requests\/sec:/ { rps=$2 } /Average:/ && !avg { avg=$2*1000 } /99% in/ { p99=$3*1000 }
      /^ *\[[0-9]+\][ \t]+[0-9]+ responses/ { gsub(/[][]/,"",$1); tot+=$2; if ($1 !~ /^2/) e+=$2 }
      /^Error distribution:/ { ed=1; next } ed && /^ *\[[0-9]+\]/ { gsub(/[][]/,"",$1); e+=$1; tot+=$1 }
      END { printf "%.1f %.2f %.2f %d %d\n", rps, avg, p99, tot, e }' "$TMP/out")
  else
    read -r rps media p99 total err < <(awk '
      /Latency / && $1=="Latency" && !l { l=$2 } /^ +99%/ { p=$2 } /requests in/ { tot=$1 }
      /Requests\/sec:/ { rps=$2 } /Non-2xx/ { e+=$NF }
      /Socket errors/ { gsub(/,/,""); e+=$4+$6+$8+$10 }
      END { print rps, l, p, tot, e+0 }' "$TMP/out")
    media=$(a_ms "$media"); p99=$(a_ms "$p99")
  fi
  # iostat -dx: columnas por nombre (r/s, w/s, r_await, w_await, %util), promedio de las D muestras
  read -r rs ws ra wa ut < <(awk -v d="$DISCO" '
    $1=="Device" { for (i=1; i<=NF; i++) col[$i]=i; next }
    $1==d { n++; rs+=$col["r/s"]; ws+=$col["w/s"]; ra+=$col["r_await"]; wa+=$col["w_await"]; ut+=$col["%util"] }
    END { if (n) printf "%.1f %.1f %.2f %.2f %.1f\n", rs/n, ws/n, ra/n, wa/n, ut/n; else print "0 0 0 0 0" }' "$TMP/io")
  echo "$(date -Is),$ESC,$rep,$HERR,$RUTA,$M,$C,$D,$rps,$media,$p99,$total,$err,$rs,$ws,$ra,$wa,$ut" >> "$CSV"

  printf '\033[1mrep %d/%d\033[0m  req/s=%s  media=%s ms  p99=%s ms  errores=%s/%s  | %s: r/s=%s w/s=%s r_await=%s w_await=%s %%util=%s\n' \
    "$rep" "$R" "$rps" "$media" "$p99" "$err" "$total" "$DISCO" "$rs" "$ws" "$ra" "$wa" "$ut"
  join <(sort "$TMP/a") <(sort "$TMP/b") | join - <(sort "$TMP/m") | awk -v w=$(( (t1 - t0) * 1000 )) -v esc="$ESC" -v rep="$rep" -v csv="$CSVC" '
    BEGIN { printf "  %-9s %7s %6s %7s %8s %5s %8s %8s %7s %7s\n", "cgroup", "cpu%", "thr%", "nr_thr", "mem_max", "pids", "psi_cpu%", "psi_io%", "io_r_MB", "io_w_MB" }
    { cpu=($10-$2)/w*100; thr=($12-$4)/w*100; nthr=$11-$3; pc=($13-$5)/w*100; pm=($14-$6)/w*100; pi=($15-$7)/w*100
      r=($16-$8)/1048576; wr=($17-$9)/1048576; mem=$18/1048576
      printf "  %-9s %7.1f %6.1f %7d %6.0fMB %5d %8.1f %8.1f %7.1f %7.1f\n", $1, cpu, thr, nthr, mem, $19, pc, pi, r, wr
      printf "%s,%s,%s,%.1f,%.1f,%d,%.0f,%d,%.1f,%.1f,%.1f,%.1f,%.1f\n", esc, rep, $1, cpu, thr, nthr, mem, $19, pc, pm, pi, r, wr >> csv }'
  (( rep < R )) && sleep 3
done

# Resumen: promedio y desviación estándar de las repeticiones de esta corrida
tail -n "$R" "$CSV" | awk -F, '{ n++; r+=$9; r2+=$9*$9; m+=$10; p+=$11; p2+=$11*$11; e+=$13 }
  END { sr=sqrt((r2-r*r/n)/(n>1?n-1:1)); sp=sqrt((p2-p*p/n)/(n>1?n-1:1))
        printf "\033[1;32mpromedio %d rep: req/s=%.1f ± %.1f  media=%.2f ms  p99=%.2f ± %.2f ms  errores=%d\033[0m\n", n, r/n, sr, m/n, p/n, sp, e }'
