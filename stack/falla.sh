#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# falla.sh: inyección de fallos con tráfico en curso; mide errores, latencia y MTTR desde el cliente.
# Uso: ./falla.sh app   [-r 3] [--modo stop|kill|pause]   detiene una réplica de la app (el LB debe rotar)
#      ./falla.sh redis [-r 3]                             detiene el maestro Redis (Sentinel promueve la réplica)
#      ./falla.sh db    [-r 3]                             detiene el primario MySQL (el vigía promueve la réplica)
#      ./falla.sh memoria                                  Redis sin memoria: memory.high degrada, memory.max mata
#      ./falla.sh alto                                     latencia que ve el cliente con memory.high bajo el uso de Redis
#      ./falla.sh pids                                     bomba de procesos dentro de app-1, contenida por pids.max
# En cada repetición corre tráfico de fondo (hey, ~200 req/s) y sondeo.sh; el fallo entra a los 8 s, el nodo
# caído vuelve a los 20 s y se espera a que el sistema quede sano antes de resumir. CSV en mediciones/falla_<tipo>.csv
source "$(dirname "$0")/comun.sh"
(( $# >= 1 )) || { sed -n '3,12p' "$0"; exit 1; }
TIPO=$1; shift
R=3; MODO=stop
while (( $# )); do
  case $1 in -r) R=$2; shift 2 ;; --modo) MODO=$2; shift 2 ;; *) sed -n '3,12p' "$0"; exit 1 ;; esac
done
URL=$URL_LB
mkdir -p "$MEDICIONES"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CSV="$MEDICIONES/falla_$TIPO.csv"
[[ -f $CSV ]] || echo "fecha,tipo,rep,modo,nodo_caido,nodo_nuevo,peticiones,errores,afectadas,p99_ms,max_ms,mttr_s,conmutacion_s,fondo_peticiones,fondo_errores,detalle" > "$CSV"

fondo() {  # fondo <segundos> <ruta> [POST]: 8 conexiones x 25 req/s
  local extra=()
  [[ ${3:-} == POST ]] && extra=(-m POST -T application/json -d '{"cantidad":1}')
  choom -n 1000 -- hey -z "${1}s" -c 8 -q 25 "${extra[@]}" "$URL$2" > "$TMP/fondo" 2>&1 &
}
fondo_resumen() {  # peticiones errores (no 2xx + errores de conexión) del tráfico de fondo
  awk '/^ *\[[0-9]+\][ \t]+[0-9]+ responses/ { gsub(/[][]/,"",$1); t+=$2; if ($1 !~ /^2/) e+=$2 }
       /^Error distribution:/ { d=1; next } d && /^ *\[[0-9]+\]/ { gsub(/[][]/,"",$1); e+=$1; t+=$1 }
       END { print t+0, e+0 }' "$TMP/fondo"
}
registrar() {  # registrar <rep> <caido> <nuevo> <resumen_sondeo> <detalle>
  local r=$4
  campo() { grep -o "$1=[^ ]*" <<<"$r" | head -1 | cut -d= -f2; }
  read -r ft fe < <(fondo_resumen)
  echo "$(date -Is),$TIPO,$1,$MODO,$2,$3,$(campo peticiones),$(campo errores),$(campo afectadas),$(campo p99),$(campo max),$(campo MTTR),$(campo conmutacion),$ft,$fe,$5" >> "$CSV"
  printf '\033[1;32mrep %s: %s | fondo hey: %s peticiones, %s errores\033[0m\n' "$1" "$r" "$ft" "$fe"
}
esperar() { local t=$1; while (( $(ms) < t )); do sleep 0.1; done; }   # hasta un instante absoluto (ms)
hora() { printf '%s.%03d' "$(date -d @$(( $1 / 1000 )) +%T)" $(( $1 % 1000 )); }   # ms epoch -> HH:MM:SS.mmm

case $TIPO in
# ---------------------------------------------------------------- réplica de la app
app)
  for rep in $(seq 1 "$R"); do
    v=app-2
    titulo "falla app ($MODO $v), repetición $rep/$R"
    t0=$(ms)
    "$RAIZ/sondeo.sh" lectura 34 "$TMP/sondeo.log" >/dev/null &
    fondo 34 /api/catalogo
    esperar $(( t0 + 8000 )); tf=$(ms)
    case $MODO in stop) docker stop -t 10 "$v" >/dev/null ;; kill) docker kill "$v" >/dev/null ;; pause) docker pause "$v" >/dev/null ;; esac
    echo "$(hora "$tf") $MODO $v (inyección)"
    esperar $(( t0 + 20000 ))
    case $MODO in pause) docker unpause "$v" >/dev/null ;; *) docker start "$v" >/dev/null ;; esac
    echo "$(date +%T.%3N) $v de vuelta"; esperar_salud "$v" 60
    wait
    reintentos=$(docker logs lb --since "$(( tf / 1000 - 1 ))" 2>&1 | grep -c 'upstream' || true)
    echo "nginx registró $reintentos avisos de upstream (conexiones fallidas que reintentó en otra réplica)"
    registrar "$rep" "$v" "-" "$("$RAIZ/sondeo.sh" --resumir "$TMP/sondeo.log" "$tf")" "avisos_lb=$reintentos"
    cp "$TMP/sondeo.log" "$MEDICIONES/sondeo_app_${MODO}_${rep}.log"
    sleep 3
  done ;;
# ---------------------------------------------------------------- maestro Redis
redis)
  for rep in $(seq 1 "$R"); do
    v=$(redis_maestro)
    titulo "falla redis (stop del maestro $v), repetición $rep/$R"
    redis "$v" INFO replication | grep -E '^(role|connected_slaves)' | tr '\n' ' '; echo
    t0=$(ms)
    "$RAIZ/sondeo.sh" cache 36 "$TMP/sondeo.log" >/dev/null &
    fondo 36 /api/producto/42
    esperar $(( t0 + 8000 )); tf=$(ms)
    docker stop -t 10 "$v" >/dev/null & pstop=$!; echo "$(hora "$tf") docker stop $v (inyección)"
    until [[ "$(redis_maestro)" != "$v" ]]; do sleep 0.1; done
    nuevo=$(redis_maestro); echo "$(date +%T.%3N) Sentinel anuncia nuevo maestro: $nuevo (+$(( $(ms) - tf )) ms)"
    esperar $(( t0 + 20000 ))
    wait "$pstop"; docker start "$v" >/dev/null; esperar_salud "$v" 60
    until redis "$v" INFO replication | grep -q 'master_link_status:up'; do sleep 0.5; done
    echo "$(date +%T.%3N) $v volvió como réplica de $nuevo"
    wait
    docker logs sentinel-1 --since "$(( tf / 1000 - 1 ))" 2>&1 | grep -E '\+sdown|\+odown|\+switch-master|\+promoted|\+elected|\+failover-end' | cut -c1-150
    # continuidad: último valor del contador antes del fallo y primero después de la conmutación
    cont=$(awk -v tf="$tf" '$2 ~ /^2/ { if ($1 < tf) a=$6; else if (!d) { d=$6 } } END { print "contador_antes=" a " contador_despues=" d }' "$TMP/sondeo.log")
    echo "$cont"
    registrar "$rep" "$v" "$nuevo" "$("$RAIZ/sondeo.sh" --resumir "$TMP/sondeo.log" "$tf")" "${cont// /;}"
    cp "$TMP/sondeo.log" "$MEDICIONES/sondeo_redis_$rep.log"
    sleep 3
  done ;;
# ---------------------------------------------------------------- primario MySQL
db)
  for rep in $(seq 1 "$R"); do
    v=$(db_primario)
    titulo "falla db (stop del primario $v), repetición $rep/$R"
    antes=$(sql "$v" 'SELECT COUNT(*) FROM tienda.pedidos')
    t0=$(ms)
    "$RAIZ/sondeo.sh" escritura 36 "$TMP/sondeo.log" >/dev/null &
    fondo 36 /api/pedido POST
    esperar $(( t0 + 8000 )); tf=$(ms)
    docker stop -t 30 "$v" >/dev/null & pstop=$!; echo "$(hora "$tf") docker stop $v (inyección)"
    until [[ -n "$(db_primario)" && "$(db_primario)" != "$v" ]]; do sleep 0.1; done
    nuevo=$(db_primario); echo "$(date +%T.%3N) primario nuevo: $nuevo (+$(( $(ms) - tf )) ms)"
    esperar $(( t0 + 20000 ))
    wait "$pstop"; echo "$(date +%T.%3N) $v terminó de apagarse"; docker start "$v" >/dev/null; esperar_salud "$v" 120
    wait
    # El vigía reincorpora al caído como réplica; se espera a que alcance al primario.
    for _ in $(seq 60); do [[ "$(sql "$v" 'SELECT SERVICE_STATE FROM performance_schema.replication_applier_status')" == ON ]] && break; sleep 1; done
    g=$(sql "$nuevo" 'SELECT @@global.gtid_executed' | tr -d '\n')
    sql "$v" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$g', 60)" >/dev/null
    sudo journalctl -u ha-vigia-db --since "@$(( tf / 1000 - 1 ))" -o cat | tail -n 5
    # 0 pérdida: cada pedido que el cliente vio confirmado (201) tiene que estar en el primario nuevo
    awk '$2 == 201 { print $6 }' "$TMP/sondeo.log" > "$TMP/ok_ids"
    acked=$(wc -l < "$TMP/ok_ids")
    lista=$(sed "s/.*/'&'/" "$TMP/ok_ids" | paste -sd,)
    hallados=$(sql "$nuevo" "SELECT COUNT(*) FROM tienda.pedidos WHERE id IN ($lista)")
    en_replica=$(sql "$v" "SELECT COUNT(*) FROM tienda.pedidos WHERE id IN ($lista)")
    despues=$(sql "$nuevo" 'SELECT COUNT(*) FROM tienda.pedidos')
    read -r ft fe < <(fondo_resumen)
    ok_fondo=$(awk '/\[201\]/ { print $2 }' "$TMP/fondo"); ok_fondo=${ok_fondo:-0}
    echo "sondeo: $acked confirmados, $hallados en $nuevo, $en_replica en $v (réplica) -> perdidos: $(( acked - hallados ))"
    echo "filas nuevas en pedidos: $(( despues - antes )); confirmadas al cliente (sondeo + hey): $(( acked + ok_fondo ))"
    echo "gtid_executed $nuevo: $g"; echo "gtid_executed $v: $(sql "$v" 'SELECT @@global.gtid_executed' | tr -d '\n')"
    registrar "$rep" "$v" "$nuevo" "$("$RAIZ/sondeo.sh" --resumir "$TMP/sondeo.log" "$tf")" \
      "confirmados=$acked;hallados=$hallados;perdidos=$(( acked - hallados ));filas_nuevas=$(( despues - antes ));confirmadas_total=$(( acked + ok_fondo ))"
    cp "$TMP/sondeo.log" "$MEDICIONES/sondeo_db_$rep.log"
    sleep 3
  done ;;
# ---------------------------------------------------------------- 5.3 degradación vs muerte
memoria)
  v=$(redis_maestro); CG=$(cg "$v"); ipm=${IP[$v]}
  banco() {  # redis-benchmark desde su propio contenedor (otro cgroup): 5000 SET y 5000 GET, acotado a 120 s
    local out
    out=$(timeout 120 docker run --rm --network "$RED" --cpus 1 "$IMG_REDIS" redis-benchmark -h "$ipm" -c 20 -n 5000 \
          -r 2000000 -d 400 -t set,get --csv 2>/dev/null | tr -d '"' || true)
    [[ $(wc -l <<<"$out") -ge 2 ]] || { echo "no terminó en 120 s"; return; }
    awk -F, 'NR > 1 { printf "%s: req/s=%s media=%s ms p99=%s ms   ", $1, $2, $3, $7 }' <<<"$out"; echo
  }
  psi() { awk '$1=="some" { split($5,a,"="); print a[2] }' "$CG/memory.pressure"; }
  anon() { awk '$1=="anon" { print $2 }' "$CG/memory.stat"; }
  estado() {
    printf '  memory.current=%d MiB (anon %d MiB)  memory.high=%s  memory.max=%s\n  memory.events: %s\n  %s\n' \
      $(( $(<"$CG/memory.current") / 1048576 )) $(( $(anon) / 1048576 )) "$(<"$CG/memory.high")" "$(<"$CG/memory.max")" \
      "$(grep -E '^(high|max|oom_kill) ' "$CG/memory.events" | tr '\n' ' ')" "PSI memoria: $(head -1 "$CG/memory.pressure")"
  }
  medir() { local i p0; for i in 1 2 3; do p0=$(psi); printf 'rep %d  %s' "$i" "$(banco)"; echo "         stall de memoria en la corrida: $(( ($(psi) - p0) / 1000 )) ms"; done; }
  titulo "Redis maestro $v: llenado hasta maxmemory (96 MB) con claves al azar"
  docker run --rm --network "$RED" --cpus 1 "$IMG_REDIS" redis-benchmark -h "$ipm" -q -c 20 -n 300000 -r 2000000 -d 400 -t set 2>&1 |
    tr '\r' '\n' | grep -v '^ *$' | tail -1 || true
  redis "$v" INFO memory | grep -E '^(used_memory_human|used_memory_rss_human|mem_fragmentation_ratio|maxmemory_human)' | tr '\r\n' '  '; echo
  redis "$v" INFO stats | grep -E '^evicted_keys' | tr -d '\r'
  estado
  titulo "Fase A: sin presión (memory.high=max), 3 repeticiones"
  medir
  alto=$(( $(anon) * 98 / 100 ))
  titulo "Fase B: memory.high=$(( alto / 1048576 ))M, 2 % por debajo de la memoria anónima -> el kernel frena las asignaciones"
  echo "$alto" | sudo tee "$CG/memory.high" >/dev/null
  medir
  estado
  echo max | sudo tee "$CG/memory.high" >/dev/null
  tope=$(( $(anon) - 16 * 1048576 ))
  titulo "Fase C: memory.max=$(( tope / 1048576 ))M, por debajo de la memoria anónima -> OOM killer del cgroup"
  docker update --restart no "$v" >/dev/null           # que Docker no lo reinicie: la caché la sostiene Sentinel
  tk=$(date '+%F %T')
  echo "$tope" | sudo tee "$CG/memory.max" >/dev/null || true
  for _ in $(seq 50); do corriendo "$v" || break; sleep 0.2; done
  docker inspect -f '  {{.Name}}: estado={{.State.Status}} OOMKilled={{.State.OOMKilled}} ExitCode={{.State.ExitCode}}' "$v"
  sudo journalctl -k --since "$tk" -o short-precise | grep -E 'invoked oom-killer|Killed process' | head -4 | cut -c17-196
  until [[ "$(redis_maestro)" != "$v" ]]; do sleep 0.2; done
  echo "Sentinel promovió a $(redis_maestro); la app sigue: $(curl -s "$URL/api/cache")"
  docker update --restart unless-stopped "$v" >/dev/null
  docker start "$v" >/dev/null; esperar_salud "$v" 60
  until redis "$v" INFO replication | grep -q 'master_link_status:up'; do sleep 0.5; done
  echo "$v arrancó con su presupuesto original (memory.max=$(<"$(cg "$v")/memory.max")) y volvió como réplica" ;;
# ---------------------------------------------------------------- memory.high visto por el cliente
alto)
  v=$(redis_maestro); CG=$(cg "$v"); ipm=${IP[$v]}
  anon() { awk '$1=="anon" { print $2 }' "$CG/memory.stat"; }
  psi() { awk '$1=="some" { split($5,a,"="); print a[2] }' "$CG/memory.pressure"; }
  fase() {  # fase <etiqueta>: 15 s de sondeo de la caché (INCR vía la app) con escrituras de fondo que obligan a asignar memoria
    local p0; p0=$(psi)
    docker run -d --rm --name escritor --network "$RED" --cpus 0.5 "$IMG_REDIS" \
      redis-benchmark -h "$ipm" -q -c 2 -n 100000000 -r 2000000 -d 400 -t set >/dev/null
    printf '%-26s' "$1"; "$RAIZ/sondeo.sh" cache 15 "$TMP/$1.log"
    docker rm -f escritor >/dev/null
    echo "                          stall de memoria en la ventana: $(( ($(psi) - p0) / 1000 )) ms; memory.events: $(grep -E '^high ' "$CG/memory.events")"
  }
  titulo "Redis maestro $v (anon $(( $(anon) / 1048576 )) MiB): latencia que ve el cliente, sin y con memory.high"
  fase "sin presión"
  alto=$(( $(anon) * 98 / 100 )); echo "$alto" | sudo tee "$CG/memory.high" >/dev/null
  fase "memory.high=$(( alto / 1048576 ))M"
  echo max | sudo tee "$CG/memory.high" >/dev/null
  echo "memory.high vuelve a max; Redis sigue vivo: $(redis "$v" PING)" ;;
# ---------------------------------------------------------------- pids.max
pids)
  CG=$(cg app-1)
  titulo "pids.max de app-1: $(<"$CG/pids.max") tareas; en uso: $(<"$CG/pids.current")"
  echo "bomba: un shell dentro de app-1 lanza 300 procesos sleep en segundo plano"
  docker exec app-1 sh -c 'n=0; while [ $n -lt 300 ]; do sleep 20 & n=$((n+1)); done' 2>&1 | tail -2 || true
  echo "pids.current=$(<"$CG/pids.current") de pids.max=$(<"$CG/pids.max")   pids.events: $(cat "$CG/pids.events")"
  echo "sleep vivos dentro del cgroup: $(for p in $(cat "$CG/cgroup.procs"); do cat /proc/$p/comm 2>/dev/null; done | grep -c '^sleep$')"
  echo "la app sigue respondiendo por el LB: $(curl -s -m 3 "$URL/api/estado" | cut -c1-110)"
  sleep 21
  echo "21 s después (los sleep terminaron): pids.current=$(<"$CG/pids.current")" ;;
*) sed -n '3,12p' "$0"; exit 1 ;;
esac
