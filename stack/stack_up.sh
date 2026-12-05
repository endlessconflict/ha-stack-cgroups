#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# stack_up.sh: despliegue completo sin pasos manuales.
#   LB nginx -> app (Node, N réplicas) -> MySQL (primario + réplica) + Redis (maestro + réplica + 3 Sentinel)
#   y nginx de estáticos detrás del mismo LB.
# Es idempotente: lo que ya corre se conserva. Con --replicas N escala la app y recarga el LB sin cortar tráfico.
# Uso: ./stack_up.sh [--replicas 1|2|3] [--rehacer lb|assets|app] [--recrear]
source "$(dirname "$0")/comun.sh"
REPLICAS=2; REHACER=""; RECREAR=""
while (( $# )); do
  case $1 in
    --replicas) REPLICAS=$2; shift 2 ;;
    --rehacer)  REHACER=$2; shift 2 ;;
    --recrear)  RECREAR=--recrear; shift ;;
    *) sed -n '3,8p' "$0"; exit 1 ;;
  esac
done
(( REPLICAS >= 1 && REPLICAS <= 3 )) || { echo "--replicas va de 1 a 3" >&2; exit 1; }
GEN="$RAIZ/.gen"; mkdir -p "$GEN/lb" "$GEN/assets" "$MEDICIONES"
cargar_secretos

titulo "Imágenes"
for i in "$IMG_NGINX" "$IMG_REDIS" "$IMG_MYSQL" "$IMG_NODE"; do
  docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i"
done
if [[ -n $RECREAR ]] || ! docker image inspect "$IMG_APP" >/dev/null 2>&1; then
  # --network host: el DNS del Default Switch de Hyper-V no responde a consultas que salen de la red bridge de Docker
  docker build --network host -q -t "$IMG_APP" "$RAIZ/app"
fi
docker image ls --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | grep -E 'nginx:1.27|redis:7.4|mysql:8.4|ha-app'

docker network inspect "$RED" >/dev/null 2>&1 || docker network create --subnet "$SUBRED" "$RED" >/dev/null
if [[ -n $RECREAR ]]; then docker rm -f lb assets app-1 app-2 app-3 >/dev/null 2>&1 || true; fi
if [[ -n $REHACER ]]; then
  case $REHACER in app) docker rm -f app-1 app-2 app-3 >/dev/null 2>&1 || true ;; *) docker rm -f "$REHACER" >/dev/null 2>&1 || true ;; esac
fi

# ---------------- Estáticos ----------------
titulo "Estáticos (nginx)"
WWW="$RAIZ/assets/www"
if [[ ! -f $WWW/.listo ]]; then
  echo "generando contenido: 50 imágenes de 32 KiB y 400 archivos de 256 KiB (100 MiB)"
  mkdir -p "$WWW/img" "$WWW/grande"
  printf '<!doctype html><html lang="es"><meta charset="utf-8"><title>Tienda HA</title>\n<h1>Tienda HA</h1><p>Servido por el nginx de estáticos.</p></html>\n' > "$WWW/index.html"
  for i in $(seq 1 50);  do head -c 32768  /dev/urandom > "$WWW/img/$i.bin"; done
  for i in $(seq 1 400); do head -c 262144 /dev/urandom > "$WWW/grande/$i.bin"; done
  touch "$WWW/.listo"
fi
sed "s/__WORKERS__/$ASSETS_WORKERS/" "$RAIZ/conf/assets.conf" > "$GEN/assets/nginx.conf"
if ! docker inspect assets >/dev/null 2>&1; then
  # shellcheck disable=SC2046
  docker run -d --name assets --hostname assets --network "$RED" --ip "${IP[assets]}" --restart unless-stopped \
    $(limites assets) \
    -v "$WWW:/usr/share/nginx/html:ro" -v "$GEN/assets:/etc/nginx/ha:ro" \
    --health-cmd 'wget -qO- http://127.0.0.1/salud >/dev/null' --health-interval 2s --health-retries 15 \
    "$IMG_NGINX" nginx -c /etc/nginx/ha/nginx.conf -g 'daemon off;' >/dev/null
else docker start assets >/dev/null; fi
esperar_salud assets
echo "assets: worker_processes=$ASSETS_WORKERS memory.max=$ASSETS_MEM"

# ---------------- Caché y base de datos ----------------
"$RAIZ/cache_up.sh" $RECREAR
"$RAIZ/db_up.sh" $RECREAR

# ---------------- App ----------------
titulo "App x$REPLICAS (Node cluster)"
for i in $(seq 1 "$REPLICAS"); do
  n=app-$i
  if docker inspect "$n" >/dev/null 2>&1; then docker start "$n" >/dev/null; continue; fi
  # --init: tini como PID 1 reenvía SIGTERM al primario de Node y recoge procesos huérfanos.
  # --user: el secreto montado es 600 y de quien despliega; con el UID 1000 de la imagen solo se leería si coinciden.
  # shellcheck disable=SC2046
  docker run -d --name "$n" --hostname "$n" --network "$RED" --ip "${IP[$n]}" --restart unless-stopped --init --user "$(id -u):$(id -g)" \
    $(limites "$n") \
    -e APP_NOMBRE="$n" -e APP_WORKERS="$APP_WORKERS" -e UV_THREADPOOL_SIZE="$APP_THREADPOOL" -e DB_POOL="$APP_DB_POOL" \
    -e NODE_OPTIONS="--max-old-space-size=$APP_HEAP_MB --max-semi-space-size=8" \
    -e DB_NODOS="${IP[mysql-1]},${IP[mysql-2]}" -e SENTINELAS="${IP[sentinel-1]},${IP[sentinel-2]},${IP[sentinel-3]}" \
    -v "$SECRETOS/app_db:/run/secrets/app_db:ro" \
    "$IMG_APP" >/dev/null
done
for i in $(seq 1 "$REPLICAS"); do esperar_salud "app-$i"; done

# ---------------- LB ----------------
titulo "LB (nginx)"
ups=""
for i in $(seq 1 "$REPLICAS"); do ups+="        server ${IP[app-$i]}:3000 max_fails=1 fail_timeout=3s;"$'\n'; done
ka=""; (( LB_KEEPALIVE > 0 )) && ka="        keepalive $LB_KEEPALIVE;"
cat > "$GEN/lb/nginx.conf" <<EOF
# Generado por stack_up.sh: réplicas=$REPLICAS, keepalive=$LB_KEEPALIVE. No editar a mano.
worker_processes $LB_WORKERS;              # = cpus del LB (cpu.max)
worker_rlimit_nofile 8192;
pid /tmp/nginx.pid;
events { worker_connections 4096; }
http {
    access_log off;
    error_log /dev/stderr warn;
    upstream app {
$ups$ka
    }
    upstream assets {
        server ${IP[assets]}:80;
        keepalive 16;
    }
    server {
        listen 80;
        location = /salud { return 200 "ok\n"; }
        location /api/ {
            proxy_pass http://app;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_connect_timeout 1s;
            proxy_read_timeout 15s;
            # réplica caída o que corta la conexión: se reintenta en otra (también POST, que es idempotente)
            proxy_next_upstream error timeout non_idempotent;
            proxy_next_upstream_tries 3;
            proxy_next_upstream_timeout 15s;
            add_header X-Upstream \$upstream_addr always;
        }
        location / {
            proxy_pass http://assets;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
            proxy_max_temp_file_size 0;    # respuestas grandes sin archivos temporales en disco
        }
    }
}
EOF
if docker inspect lb >/dev/null 2>&1 && corriendo lb; then
  docker exec lb nginx -t -q -c /etc/nginx/ha/nginx.conf && docker exec lb nginx -s reload -c /etc/nginx/ha/nginx.conf
  echo "LB recargado con $REPLICAS réplicas (nginx -s reload: workers nuevos, los viejos terminan lo que tienen)"
else
  docker rm -f lb >/dev/null 2>&1 || true
  # shellcheck disable=SC2046
  docker run -d --name lb --hostname lb --network "$RED" --ip "${IP[lb]}" -p "$PUERTO_LB:80" --restart unless-stopped \
    $(limites lb) -v "$GEN/lb:/etc/nginx/ha:ro" \
    --health-cmd 'wget -qO- http://127.0.0.1/salud >/dev/null' --health-interval 2s --health-retries 15 \
    "$IMG_NGINX" nginx -c /etc/nginx/ha/nginx.conf -g 'daemon off;' >/dev/null
fi
esperar_salud lb

# Bajar réplicas sobrantes después de sacarlas del LB: ya no reciben tráfico nuevo.
for i in $(seq $(( REPLICAS + 1 )) 3); do
  if docker inspect "app-$i" >/dev/null 2>&1; then sleep 1; docker rm -f "app-$i" >/dev/null; echo "app-$i retirada"; fi
done

titulo "Estado"
docker ps --filter "network=$RED" --format '{{.Names}}\t{{.Status}}' | sort | column -t -s $'\t'
for _ in 1 2 3 4; do curl -s "http://127.0.0.1:$PUERTO_LB/api/estado"; echo; done
echo "listo: http://$(hostname -I | awk '{print $1}'):$PUERTO_LB/"
