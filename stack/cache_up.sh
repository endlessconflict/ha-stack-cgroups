#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# cache_up.sh: Redis en alta disponibilidad. redis-1 (maestro) -> redis-2 (réplica) y tres Sentinel
# que promueven la réplica si el maestro cae. Idempotente: lo que ya corre no se toca.
# Uso: ./cache_up.sh [--recrear]
source "$(dirname "$0")/comun.sh"
[[ ${1:-} == --recrear ]] && docker rm -fv redis-1 redis-2 sentinel-1 sentinel-2 sentinel-3 >/dev/null 2>&1 || true
docker network inspect "$RED" >/dev/null 2>&1 || docker network create --subnet "$SUBRED" "$RED" >/dev/null

redis_nodo() {  # redis_nodo <nombre> [argumentos extra de redis-server]
  local n=$1; shift
  docker inspect "$n" >/dev/null 2>&1 && { docker start "$n" >/dev/null; return; }
  # shellcheck disable=SC2046
  docker run -d --name "$n" --hostname "$n" --network "$RED" --ip "${IP[$n]}" --restart unless-stopped \
    $(limites "$n") \
    -v "$n-datos:/data" \
    -v "$RAIZ/conf/redis.conf:/usr/local/etc/redis/redis.conf:ro" \
    --health-cmd 'redis-cli ping | grep -q PONG' --health-interval 2s --health-retries 15 \
    "$IMG_REDIS" redis-server /usr/local/etc/redis/redis.conf \
      --io-threads "$REDIS_IO_THREADS" --replica-announce-ip "${IP[$n]}" "$@" >/dev/null
}

titulo "Redis: maestro y réplica"
redis_nodo redis-1
esperar_salud redis-1
redis_nodo redis-2 --replicaof "${IP[redis-1]}" 6379
esperar_salud redis-2

titulo "Sentinel x3 (quórum 2)"
for s in sentinel-1 sentinel-2 sentinel-3; do
  if docker inspect "$s" >/dev/null 2>&1; then docker start "$s" >/dev/null; continue; fi
  # Sentinel reescribe su archivo al conmutar: se copia a una ruta escribible solo la primera vez.
  # shellcheck disable=SC2046
  docker run -d --name "$s" --hostname "$s" --network "$RED" --ip "${IP[$s]}" --restart unless-stopped \
    $(limites "$s") \
    -v "$RAIZ/conf/sentinel.conf:/conf/sentinel.conf:ro" \
    --health-cmd 'redis-cli -p 26379 ping | grep -q PONG' --health-interval 2s --health-retries 15 \
    "$IMG_REDIS" sh -c '[ -f /data/sentinel.conf ] || cp /conf/sentinel.conf /data/sentinel.conf; exec redis-server /data/sentinel.conf --sentinel' >/dev/null
done
for s in sentinel-1 sentinel-2 sentinel-3; do esperar_salud "$s"; done

# Los Sentinel se descubren entre sí por el canal __sentinel__:hello del maestro; se espera a que se vean los tres.
for _ in $(seq 30); do
  [[ "$(docker exec sentinel-1 redis-cli -p 26379 SENTINEL master mymaster | awk 'p{print;exit} /^num-other-sentinels$/{p=1}')" == 2 ]] && break
  sleep 1
done
# redis-2 arranca con --replicaof redis-1 aunque Sentinel lo hubiera promovido antes de apagar la VM. En ese caso el
# maestro que anuncian los Sentinel vuelve como réplica, nadie acepta escrituras y Sentinel no encuentra a quién
# promover (no-good-slave). Se devuelve el rol a ese nodo y se espera a que el otro replique de él.
for _ in $(seq 60); do
  m=$(redis_maestro)
  estado=$(redis "$m" INFO replication | tr -d '\r')
  grep -q '^role:master' <<<"$estado" && grep -q 'state=online' <<<"$estado" && break
  if grep -q '^role:slave' <<<"$estado"; then echo "$m arrancó como réplica: REPLICAOF NO ONE"; redis "$m" REPLICAOF NO ONE >/dev/null; fi
  sleep 1
done
m=$(redis_maestro)
echo "maestro: $m ($(redis_maestro_ip))"
redis "$m" INFO replication | grep -E '^(role|connected_slaves|slave0)'
docker exec sentinel-1 redis-cli -p 26379 SENTINEL master mymaster | paste - - | grep -E '^(ip|num-slaves|num-other-sentinels|quorum)\s'
