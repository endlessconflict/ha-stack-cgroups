#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# stack_down.sh: baja el stack. Por defecto conserva los volúmenes (datos de MySQL y Redis), la red y los secretos.
# Uso: ./stack_down.sh [--todo]   (--todo borra también volúmenes, red, imagen de la app, secretos y assets generados)
source "$(dirname "$0")/comun.sh"
sudo systemctl stop ha-vigia-db >/dev/null 2>&1 || true
docker rm -fv lb assets app-1 app-2 app-3 sentinel-1 sentinel-2 sentinel-3 redis-1 redis-2 mysql-1 mysql-2 2>/dev/null | wc -l | xargs echo "contenedores eliminados:"
if [[ ${1:-} == --todo ]]; then
  docker volume rm mysql-1-datos mysql-2-datos redis-1-datos redis-2-datos 2>/dev/null || true
  docker network rm "$RED" 2>/dev/null || true
  docker rmi "$IMG_APP" 2>/dev/null || true
  rm -rf "$RAIZ/.secretos" "$RAIZ/.gen" "$RAIZ/assets/www"
  echo "volúmenes, red, imagen, secretos y assets eliminados"
fi
