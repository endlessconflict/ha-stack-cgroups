#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# db_up.sh: MySQL con replicación primario -> réplica (GTID, semisíncrona AFTER_SYNC) y conmutación automática.
# Los dos nodos arrancan siempre en super_read_only; el vigía (db_vigia.sh, servicio ha-vigia-db de systemd)
# decide cuál acepta escrituras. Así un primario que vuelve tras una caída no puede crear un segundo primario.
# Uso: ./db_up.sh [--recrear]   (--recrear borra los nodos y sus volúmenes de datos)
source "$(dirname "$0")/comun.sh"
cargar_secretos

if [[ ${1:-} == --recrear ]]; then
  sudo systemctl stop ha-vigia-db 2>/dev/null || true
  docker rm -f mysql-1 mysql-2 >/dev/null 2>&1 || true
  docker volume rm mysql-1-datos mysql-2-datos >/dev/null 2>&1 || true
fi
docker network inspect "$RED" >/dev/null 2>&1 || docker network create --subnet "$SUBRED" "$RED" >/dev/null

mysql_nodo() {  # mysql_nodo <nombre> <server_id>
  local n=$1 id=$2
  docker inspect "$n" >/dev/null 2>&1 && { docker start "$n" >/dev/null; return; }
  # shellcheck disable=SC2046
  docker run -d --name "$n" --hostname "$n" --network "$RED" --ip "${IP[$n]}" --restart unless-stopped \
    $(limites "$n") \
    -e MYSQL_ROOT_PASSWORD_FILE=/run/secrets/mysql_root \
    -v "$SECRETOS/mysql_root:/run/secrets/mysql_root:ro" \
    -v "$SECRETOS/cliente.cnf:/root/.my.cnf:ro" \
    -v "$n-datos:/var/lib/mysql" \
    -v "$RAIZ/conf/mysql.cnf:/etc/mysql/conf.d/ha.cnf:ro" \
    --health-cmd 'mysqladmin ping --silent' --health-interval 2s --health-retries 150 \
    "$IMG_MYSQL" --server-id="$id" --report-host="${IP[$n]}" --innodb-buffer-pool-size="$MYSQL_BUFFER_POOL" >/dev/null
}

nuevo=0
docker volume inspect mysql-1-datos >/dev/null 2>&1 || nuevo=1
titulo "MySQL: nodos"
mysql_nodo mysql-1 1
mysql_nodo mysql-2 2
esperar_salud mysql-1 300
esperar_salud mysql-2 300

if (( nuevo )); then
  titulo "Inicialización (solo la primera vez)"
  # El entrypoint de la imagen dejó transacciones propias en cada nodo; se borran para que el historial GTID
  # empiece igual en los dos y una conmutación futura no encuentre transacciones "errantes".
  for n in mysql-1 mysql-2; do sql "$n" 'RESET BINARY LOGS AND GTIDS'; done
  sql mysql-1 "CREATE USER 'repl'@'172.30.0.%' IDENTIFIED BY '$REPL_PASS';
               GRANT REPLICATION SLAVE ON *.* TO 'repl'@'172.30.0.%';
               CREATE USER 'app'@'172.30.0.%' IDENTIFIED BY '$(<"$SECRETOS/app_db")';
               GRANT SELECT, INSERT, UPDATE, DELETE ON tienda.* TO 'app'@'172.30.0.%';"
  echo "cargando esquema y 200 000 productos en mysql-1..."
  docker exec -i mysql-1 mysql < "$RAIZ/conf/esquema.sql"
  sql mysql-2 "CHANGE REPLICATION SOURCE TO SOURCE_HOST='${IP[mysql-1]}', SOURCE_PORT=3306, SOURCE_USER='repl',
               SOURCE_PASSWORD='$REPL_PASS', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1,
               SOURCE_CONNECT_RETRY=1, SOURCE_RETRY_COUNT=86400; START REPLICA;"
  g=$(sql mysql-1 'SELECT @@global.gtid_executed' | tr -d '\n')
  [[ "$(sql mysql-2 "SELECT WAIT_FOR_EXECUTED_GTID_SET('$g', 300)")" == 0 ]] || { echo "ERROR: la réplica no alcanzó al primario" >&2; exit 1; }
  # Cercado (fencing): read_only persistido en mysqld-auto.cnf. Todo reinicio arranca en solo lectura.
  for n in mysql-1 mysql-2; do sql "$n" 'SET PERSIST read_only = ON; SET PERSIST super_read_only = ON;'; done
  sql mysql-1 'SET GLOBAL super_read_only = OFF; SET GLOBAL read_only = OFF;'   # solo en memoria
fi

# Si nadie acepta escrituras (p. ej. tras reiniciar la VM), se promueve el nodo con el historial GTID más completo.
if [[ -z "$(db_primario)" ]]; then
  g1=$(sql mysql-1 'SELECT @@global.gtid_executed' | tr -d '\n')
  g2=$(sql mysql-2 'SELECT @@global.gtid_executed' | tr -d '\n')
  p=mysql-1
  [[ "$(sql mysql-1 "SELECT GTID_SUBSET('$g1', '$g2') AND NOT GTID_SUBSET('$g2', '$g1')")" == 1 ]] && p=mysql-2
  sql "$p" 'STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only = OFF; SET GLOBAL read_only = OFF;'
  echo "primario elegido: $p"
fi

titulo "Vigía de conmutación (systemd)"
sudo systemctl stop ha-vigia-db >/dev/null 2>&1 || true
sudo systemctl reset-failed ha-vigia-db >/dev/null 2>&1 || true
sudo systemd-run --quiet --unit=ha-vigia-db --description="Vigia de conmutacion MySQL (proyecto HA)" \
  --property=Restart=always --property=RestartSec=1 /bin/bash "$RAIZ/db_vigia.sh"

# El vigía reincorpora a la réplica si hace falta; se espera a que replique.
p=$(db_primario); r=mysql-2; [[ $p == mysql-2 ]] && r=mysql-1
for _ in $(seq 60); do
  [[ "$(sql "$r" "SELECT SERVICE_STATE FROM performance_schema.replication_applier_status")" == ON ]] && break
  sleep 1
done
echo "primario: $p   réplica: $r"
sql "$r" "SELECT CONCAT('réplica de ', c.HOST, ': conexión ', s.SERVICE_STATE) FROM performance_schema.replication_connection_configuration c
          JOIN performance_schema.replication_connection_status s USING (CHANNEL_NAME)"
sql "$p" "SHOW GLOBAL STATUS WHERE Variable_name IN ('Rpl_semi_sync_source_status','Rpl_semi_sync_source_clients')" | tr '\t' ' '
systemctl is-active ha-vigia-db
