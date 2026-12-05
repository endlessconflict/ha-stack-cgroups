#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# comun.sh: configuración compartida del stack HA. Los demás scripts la cargan con `source`.
# Aquí está el presupuesto de recursos de cada servicio; es la única fuente de verdad del proyecto.
[[ $- == *i* ]] || set -euo pipefail   # en una shell interactiva (demo) solo se cargan las funciones

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RED=ha-net
SUBRED=172.30.0.0/24
PUERTO_LB=8080
MEDICIONES=${MEDICIONES:-$RAIZ/mediciones}

# Versiones fijas: el mismo script levanta lo mismo hoy y dentro de un año.
IMG_NGINX=nginx:1.27-alpine
IMG_NODE=node:22-alpine
IMG_APP=ha-app:1
IMG_REDIS=redis:7.4-alpine
IMG_MYSQL=mysql:8.4

# IP fija por servicio. Sentinel y el vigía de MySQL anuncian direcciones, y nginx resuelve
# sus upstream una sola vez al arrancar; con IP fija nadie depende del DNS interno de Docker.
declare -A IP=(
  [lb]=172.30.0.10 [assets]=172.30.0.11
  [app-1]=172.30.0.21 [app-2]=172.30.0.22 [app-3]=172.30.0.23
  [redis-1]=172.30.0.31 [redis-2]=172.30.0.32
  [sentinel-1]=172.30.0.41 [sentinel-2]=172.30.0.42 [sentinel-3]=172.30.0.43
  [mysql-1]=172.30.0.51 [mysql-2]=172.30.0.52
)
# Los clientes de prueba (hey, wrk, sondeo) van directo a la IP del LB. Por 127.0.0.1:8080 el tráfico local
# pasa por docker-proxy, un proxy en espacio de usuario que suma CPU y latencia que no son del stack.
URL_LB=${URL_LB:-http://${IP[lb]}}

# Presupuesto del kernel por tipo de servicio (cgroups v2 que crea Docker con el driver systemd):
#   cpus  -> cpu.max      (cuota CFS: microsegundos de CPU por cada periodo de 100 ms)
#   peso  -> cpu.weight   (--cpu-shares; solo cuenta cuando hay contención)
#   mem   -> memory.max   (límite duro: al superarlo actúa el OOM killer del cgroup)
#   res   -> memory.low   (--memory-reservation: memoria protegida de la recuperación)
#   pids  -> pids.max     (procesos + hilos)
#   oom   -> oom_score_adj (orden de sacrificio ante un OOM global de la VM)
#             cpus  peso  mem   res   pids  oom
P_lb=(        2     2048  64m   0     64    -900)
P_assets=(    1     1024  256m  0     64     200)
P_app=(       2     1024  384m  0     128    500)
P_redis=(     2     1024  256m  0     64     100)
P_sentinel=(  0.25  512   32m   0     32    -500)
P_mysql=(     2     2048  640m  384m  256   -800)

# Hilos/trabajadores configurables (antes/después se cambian por variable de entorno)
LB_WORKERS=${LB_WORKERS:-2}            # = cpus del LB
LB_KEEPALIVE=${LB_KEEPALIVE:-32}       # conexiones ociosas reutilizables hacia la app (0 = sin keepalive)
ASSETS_WORKERS=${ASSETS_WORKERS:-1}    # = cpus de assets
ASSETS_MEM=${ASSETS_MEM:-${P_assets[2]}}
APP_WORKERS=${APP_WORKERS:-auto}       # auto = os.availableParallelism(), que en Node 22 lee cpu.max
APP_THREADPOOL=${APP_THREADPOOL:-4}    # UV_THREADPOOL_SIZE (hilos de libuv)
# Node 22 fija el heap de V8 con el límite del cgroup (384m -> ~387 MB), pero cada proceso del cluster cree que el
# presupuesto entero es suyo. Se reparte: 2 workers x (96 MB old space + 2x8 MB young) + no-heap + primario < 384m.
APP_HEAP_MB=${APP_HEAP_MB:-96}
APP_DB_POOL=${APP_DB_POOL:-8}          # conexiones por worker hacia el primario
REDIS_IO_THREADS=${REDIS_IO_THREADS:-1}   # 2 se midió y no mejoró (ver conf/redis.conf)
MYSQL_BUFFER_POOL=${MYSQL_BUFFER_POOL:-256M}

tipo_de() { local s=$1; echo "${s%-[0-9]}"; }   # app-2 -> app, mysql-1 -> mysql

# Traduce el presupuesto a banderas de docker run.
limites() {
  # shellcheck disable=SC2155
  local -n p="P_$(tipo_de "$1")"
  local mem=${p[2]}
  [[ $1 == assets ]] && mem=$ASSETS_MEM
  local f=(--cpus "${p[0]}" --cpu-shares "${p[1]}" --memory "$mem" --memory-swap "$mem"
           --pids-limit "${p[4]}" --oom-score-adj "${p[5]}")
  [[ ${p[3]} != 0 ]] && f+=(--memory-reservation "${p[3]}")
  echo "${f[@]}"
}

# Ruta del cgroup v2 de un contenedor (Docker con driver systemd crea un scope por contenedor).
cg() { echo "/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' "$1").scope"; }
pid_de() { docker inspect -f '{{.State.Pid}}' "$1"; }
corriendo() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }

esperar_salud() {  # esperar_salud <contenedor> [segundos]
  local c=$1 lim=${2:-120} t=0
  until [[ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" == healthy ]]; do
    (( t++ >= lim )) && { echo "ERROR: $c no llegó a healthy en ${lim}s" >&2; docker logs --tail 20 "$c" >&2; return 1; }
    sleep 1
  done
}

# Secretos fuera del código y fuera de las variables de entorno (docker inspect las muestra):
# se generan una vez en .secretos/ (modo 700, archivos 600) y se montan como archivos de solo lectura.
SECRETOS="$RAIZ/.secretos"
cargar_secretos() {
  if [[ ! -f $SECRETOS/cliente.cnf ]]; then
    ( umask 077; mkdir -p "$SECRETOS"
      for s in mysql_root repl app_db; do [[ -f $SECRETOS/$s ]] || openssl rand -hex 16 > "$SECRETOS/$s"; done
      # cliente mysql de root dentro de cada nodo (/root/.my.cnf): la clave no aparece en `ps` ni en el historial
      printf '[client]\nuser=root\npassword=%s\nhost=127.0.0.1\n' "$(cat "$SECRETOS/mysql_root")" > "$SECRETOS/cliente.cnf" )
  fi
  REPL_PASS=$(<"$SECRETOS/repl")
}

# Consulta SQL como root dentro de un contenedor MySQL (credenciales en /root/.my.cnf montado).
# Sin -i: timeout pone al hijo en un grupo de procesos en segundo plano y, si leyera la TTY (docker exec -i),
# el kernel lo detendría con SIGTTIN. SQL_TIMEOUT=0 significa sin límite.
sql() { timeout "${SQL_TIMEOUT:-0}" docker exec "$1" mysql -N -s -r -e "$2" 2>/dev/null; }
redis() { local c=$1; shift; docker exec "$c" redis-cli "$@"; }

# Nodo MySQL que hoy acepta escrituras (read_only=0); vacío si no hay.
db_primario() {
  local n
  for n in mysql-1 mysql-2; do
    corriendo "$n" && [[ "$(sql "$n" 'SELECT @@global.read_only' || true)" == 0 ]] && { echo "$n"; return; }
  done
  return 0
}
# Maestro Redis según los Sentinel (IP), y su nombre de contenedor.
redis_maestro_ip() {
  local s
  for s in sentinel-1 sentinel-2 sentinel-3; do
    corriendo "$s" || continue
    docker exec "$s" redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster 2>/dev/null | head -1 && return
  done
}
redis_maestro() { local ip; ip=$(redis_maestro_ip); [[ $ip == "${IP[redis-1]}" ]] && echo redis-1 || echo redis-2; }

ms() { echo $(( ${EPOCHREALTIME/[.,]/} / 1000 )); }   # milisegundos desde epoch sin lanzar procesos
titulo() { printf '\n\033[1;33m== %s ==\033[0m\n' "$*"; }
