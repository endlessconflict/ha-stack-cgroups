#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# preparar_vm.sh: convierte una Ubuntu 24.04 limpia en la VM del proyecto y deja el stack arriba.
#   Instala Docker y las herramientas de medición, copia stack/ a ~/proyecto-ha y corre stack_up.sh.
#   Sirve en cualquier hipervisor o nube (x86-64 o ARM64). Es idempotente: se puede correr dos veces.
# Uso, dentro de la VM, con un usuario que tenga sudo:  bash preparar_vm.sh [ruta/a/stack]
set -euo pipefail
AQUI=$(dirname "$(readlink -f "$0")")
ORIGEN=${1:-}
if [[ -z $ORIGEN ]]; then
  for c in "$AQUI/../stack" "$HOME/stack" "$HOME/proyecto-ha"; do [[ -f $c/stack_up.sh ]] && { ORIGEN=$c; break; }; done
fi
[[ -n $ORIGEN && -f $ORIGEN/stack_up.sh ]] || { echo "no encuentro stack/; pásala como argumento" >&2; exit 1; }
DESTINO=$HOME/proyecto-ha

. /etc/os-release
[[ $VERSION_ID == 24.04 ]] || echo "aviso: el proyecto se probó en Ubuntu 24.04 y esta es $PRETTY_NAME" >&2
[[ -f /sys/fs/cgroup/cgroup.controllers ]] || { echo "hace falta cgroups v2 (Ubuntu 22.04 o posterior)" >&2; exit 1; }
(( $(nproc) >= 2 )) || echo "aviso: con $(nproc) CPU el stack arranca, pero las mediciones no se parecen a las de evidencia/" >&2

echo "== paquetes"
sudo apt-get update -q
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
  docker.io docker-buildx hey wrk sysstat util-linux-extra time jq curl
sudo systemctl enable --now docker >/dev/null

echo "== usuario $USER"
sudo usermod -aG docker "$USER"
# Los scripts llaman a sudo (systemd-run, nsenter, drop_caches); sin contraseña para que corran solos.
if [[ ! -f /etc/sudoers.d/90-proyecto-ha ]]; then
  echo "$USER ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/90-proyecto-ha >/dev/null
  sudo chmod 440 /etc/sudoers.d/90-proyecto-ha
  sudo visudo -cf /etc/sudoers.d/90-proyecto-ha >/dev/null
fi

echo "== scripts en $DESTINO"
if [[ $(readlink -f "$ORIGEN") != $(readlink -f "$DESTINO") ]]; then
  mkdir -p "$DESTINO"
  cp -r "$ORIGEN"/. "$DESTINO"/
fi
sed -i 's/\r$//' "$DESTINO"/*.sh "$DESTINO"/conf/* "$DESTINO"/app/* "$DESTINO"/carga/*   # por si pasó por Windows
# Permisos normales: copiar desde Windows (multipass transfer, carpetas compartidas) deja todo en 777, y MySQL
# ignora un .cnf que cualquiera puede escribir. .secretos, .gen y assets los crean los scripts con sus permisos.
find "$DESTINO" \( -path "$DESTINO/.secretos" -o -path "$DESTINO/.gen" -o -path "$DESTINO/assets" \) -prune -o -type d -exec chmod 755 {} +
find "$DESTINO" \( -path "$DESTINO/.secretos" -o -path "$DESTINO/.gen" -o -path "$DESTINO/assets" \) -prune -o -type f -exec chmod 644 {} +
chmod 755 "$DESTINO"/*.sh

echo "== stack"
# sg aplica el grupo docker recién agregado sin tener que cerrar la sesión.
sg docker -c "cd '$DESTINO' && ./stack_up.sh"
IP=$(hostname -I | awk '{print $1}')
echo
echo "Listo. LB en http://$IP:8080/api/estado"
echo "Para trabajar: cd ~/proyecto-ha && source ps1.sh && ./demo.sh"
