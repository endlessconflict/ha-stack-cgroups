#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# monitor.sh: vista en vivo del cgroup de un contenedor, para tenerla abierta en otra terminal durante la demo.
# Lee los archivos desde el host y no entra al contenedor: con pids.max agotado, un shell de dentro no podría lanzar ni ps.
# Uso: ./monitor.sh bomba [contenedor]   procesos que viven en el cgroup y cuántos sleep lanzó ./falla.sh pids
#      ./monitor.sh pids  [contenedor]   pids.current contra pids.max y los forks rechazados (Ctrl+C para salir)
source "$(dirname "$0")/comun.sh"
set +e                    # un proceso puede morir entre que se lista y se lee
VISTA=${1:-}; C=${2:-app-1}
[[ $VISTA == bomba || $VISTA == pids ]] || { sed -n '3,6p' "$0"; exit 1; }
corriendo "$C" || { echo "$C no está corriendo" >&2; exit 1; }
CG=$(cg "$C")
rechazos() { awk '$1 == "max" { print $2 }' "$CG/pids.events"; }
R0=$(rechazos)

bomba() {
  local lista vivos
  lista=$(ps -o pid=,comm= -p "$(paste -sd, "$CG/cgroup.procs")" 2>/dev/null)
  vivos=$(grep -c ' sleep$' <<<"$lista")
  printf '\033[1;33mPROCESOS\033[0m  cgroup de %s   %s\n\n' "$C" "$(date +%T)"
  printf '\033[1;32mdel servicio\033[0m\n'; grep -v ' sleep$' <<<"$lista"
  printf '\n\033[1;31msleep de la bomba: %s\033[0m\n' "$vivos"
  grep ' sleep$' <<<"$lista" | awk '{ printf "%-8s", $1; if (NR % 9 == 0) print "" } END { print "" }'
}

pids() {
  local n m r ancho=50 lleno color=32
  n=$(<"$CG/pids.current"); m=$(<"$CG/pids.max"); r=$(rechazos)
  printf '\033[1;33mPIDS.MAX\033[0m  cgroup de %s   %s\n\n' "$C" "$(date +%T)"
  [[ $m == max ]] && { echo "sin límite; pids.current=$n"; return; }
  lleno=$(( n * ancho / m )); (( lleno > ancho )) && lleno=$ancho
  (( n >= m * 8 / 10 )) && color=31
  printf 'pids.max      %s\npids.current  \033[1;%sm%s\033[0m\n' "$m" "$color" "$n"
  printf 'pids.events   max %s   (+%s desde que se abrió el monitor)\n\n' "$r" $(( r - R0 ))
  printf '\033[1;%sm[%s%s] %s/%s\033[0m\n' "$color" "$(printf '%*s' "$lleno" '' | tr ' ' '#')" \
    "$(printf '%*s' $(( ancho - lleno )) '' | tr ' ' '.')" "$n" "$m"
}

trap 'printf "\033[?25h\n"; exit 0' INT TERM
printf '\033[?25l\033[2J'
while [[ -d $CG ]]; do
  cuadro=$("$VISTA" | sed $'s/$/\033[K/')        # se arma completo antes de pintarlo, para que no parpadee
  printf '\033[H%s\n\033[J' "$cuadro"
  sleep 0.5
done
printf '\033[?25h%s se detuvo\n' "$C"
