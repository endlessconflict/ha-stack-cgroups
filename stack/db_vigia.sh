#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# db_vigia.sh: vigía de conmutación de MySQL. Lo ejecuta systemd como servicio transitorio ha-vigia-db
# (lo crea db_up.sh con systemd-run y Restart=always). Cada 0,3 s:
#   1. Si el primario no responde 3 veces seguidas, promueve la réplica después de aplicar todo lo recibido.
#   2. Si el otro nodo está vivo y no replica del primario, lo reincorpora como réplica, salvo que tenga
#      transacciones que el primario no tiene (errantes): ese nodo hay que reconstruirlo, no reincorporarlo.
# Registro: journalctl -u ha-vigia-db -o short-precise
source "$(dirname "$0")/comun.sh"
set +e                    # un bucle de supervisión no debe morir por un comando fallido
cargar_secretos
SQL_TIMEOUT=2             # un nodo congelado (docker pause) no debe colgar al vigía
INTERVALO=0.3
FALLOS_MAX=3
fallos=0; vuelta=0; aviso=""

log() { echo "$(date +%T.%3N) $*"; }
vivo() { corriendo "$1" && timeout 1 docker exec "$1" mysqladmin ping --silent >/dev/null 2>&1; }
otro() { [[ $1 == mysql-1 ]] && echo mysql-2 || echo mysql-1; }
gtid() { sql "$1" 'SELECT @@global.gtid_executed' | tr -d '\n'; }
avisar() { [[ $aviso != "$*" ]] && log "$*"; aviso="$*"; }   # no repetir el mismo aviso en cada vuelta

promover() {
  local r=$1 t0 recibido; t0=$(ms)
  log "primario $ultimo sin respuesta $fallos veces seguidas: promuevo $r"
  sql "$r" 'STOP REPLICA IO_THREAD'
  # Con semisync AFTER_SYNC todo COMMIT confirmado al cliente ya está en el relay log de la réplica, pero puede no
  # estar aplicado: bajo escrituras intensas la réplica llegó a ir 223 s atrasada (79 mil transacciones). RESET
  # REPLICA ALL borra el relay log, así que se espera a que el hilo SQL aplique TODO lo recibido, sin plazo corto:
  # más MTTR antes que perder datos confirmados. Si en 10 min no termina (p. ej. el hilo SQL se detuvo por un
  # error), no se promueve y queda para intervención manual.
  recibido=$(sql "$r" 'SELECT RECEIVED_TRANSACTION_SET FROM performance_schema.replication_connection_status' | tr -d '\n')
  if [[ -n $recibido ]]; then
    local pend; pend=$(sql "$r" "SELECT GTID_SUBTRACT('$recibido', @@global.gtid_executed)" | tr -d '\n')
    [[ -n $pend ]] && log "$r tiene transacciones recibidas sin aplicar: ${pend:0:90}; se espera a que las aplique"
    until [[ "$(SQL_TIMEOUT=12 sql "$r" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$recibido', 10)")" == 0 ]]; do
      (( $(ms) - t0 > 600000 )) && { log "ERROR: $r no terminó de aplicar en 10 min; no se promueve"; return 1; }
    done
    log "$r aplicó todo lo recibido en $(( $(ms) - t0 )) ms"
  fi
  sql "$r" 'STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only = OFF; SET GLOBAL read_only = OFF;'
  log "promovido $r en $(( $(ms) - t0 )) ms; gtid_executed=$(gtid "$r")"
  ultimo=$r
}

reincorporar() {  # reincorporar <nodo en solo lectura> <primario>
  local n=$1 p=$2 errantes
  errantes=$(sql "$p" "SELECT GTID_SUBTRACT('$(gtid "$n")', @@global.gtid_executed)" | tr -d '\n')
  if [[ -n $errantes ]]; then
    avisar "AVISO: $n tiene transacciones que $p no tiene ($errantes); no se reincorpora, hay que reconstruirlo"
    return
  fi
  sql "$n" "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='${IP[$p]}', SOURCE_PORT=3306, SOURCE_USER='repl',
            SOURCE_PASSWORD='$REPL_PASS', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1,
            SOURCE_CONNECT_RETRY=1, SOURCE_RETRY_COUNT=86400; START REPLICA;"
  log "$n reincorporado como réplica de $p"
}

replica_de() {  # "<host> <estado>" del canal de replicación del nodo (vacío si no replica)
  sql "$1" "SELECT CONCAT(c.HOST, ' ', s.SERVICE_STATE) FROM performance_schema.replication_connection_configuration c
            JOIN performance_schema.replication_connection_status s USING (CHANNEL_NAME)"
}

ultimo=$(db_primario)
log "vigía iniciado; primario actual: ${ultimo:-ninguno}"
while true; do
  [[ -z $ultimo ]] && ultimo=$(db_primario)
  if [[ -n $ultimo ]]; then
    if vivo "$ultimo"; then
      fallos=0
      r=$(otro "$ultimo")
      if (( vuelta++ % 4 == 0 )); then                     # cada ~1,2 s se revisan los roles
        if [[ "$(sql "$ultimo" 'SELECT @@global.read_only')" == 1 ]]; then
          # El último primario volvió de un reinicio en solo lectura (cercado). Si nadie más escribe, se reabre.
          if [[ "$(sql "$r" 'SELECT @@global.read_only')" == 0 ]]; then ultimo=$r; continue; fi
          log "$ultimo volvió en solo lectura y no hay otro primario: se reabre a escrituras"
          sql "$ultimo" 'STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only = OFF; SET GLOBAL read_only = OFF;'
        fi
        if vivo "$r"; then
          estado=$(replica_de "$r")
          [[ $estado == "${IP[$ultimo]} ON" || $estado == "${IP[$ultimo]} CONNECTING" ]] || reincorporar "$r" "$ultimo"
        fi
      fi
    else
      fallos=$(( fallos + 1 ))
      if (( fallos >= FALLOS_MAX )); then
        r=$(otro "$ultimo")
        if vivo "$r"; then promover "$r"; fallos=0; else avisar "sin nodos MySQL vivos"; fi
      fi
    fi
  fi
  sleep "$INTERVALO"
done
