#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# crear_vm.sh: crea desde cero la VM del proyecto con Multipass y deja el stack arriba (unos 10 minutos).
#   Funciona en Windows (Git Bash), macOS (Intel y Apple Silicon) y Linux. Mismos recursos que so-lab.
#   Copia stack/ y las mediciones de evidencia/ (las usa el paso 11 de demo.sh).
# Uso: ./crear_vm.sh [nombre]                    (por defecto so-lab)
#      IMAGEN=https://cloud-images.ubuntu.com/releases/noble/release/ubuntu-24.04-server-cloudimg-amd64.img ./crear_vm.sh
#        (si la descarga normal de Multipass va lenta; en macOS y Linux también sirve la ruta de un .img ya bajado)
set -euo pipefail
N=${1:-so-lab}
AQUI=$(cd "$(dirname "$0")" && pwd)
PROY=$AQUI/../stack
MED=$AQUI/../evidencia/mediciones
PREP=$AQUI/preparar_vm.sh
IMG=${IMAGEN:-24.04}
[[ -f $PROY/stack_up.sh ]] || { echo "no encuentro $PROY" >&2; exit 1; }
command -v multipass >/dev/null || { echo "instala Multipass: https://multipass.run/install" >&2; exit 1; }
if command -v cygpath >/dev/null; then   # Git Bash: rutas de Windows para multipass.exe y sin conversión automática
  export MSYS_NO_PATHCONV=1
  PROY=$(cygpath -w "$PROY"); MED=$(cygpath -w "$MED"); PREP=$(cygpath -w "$PREP")
  # Multipass 1.17 para Windows rechaza toda URL file:// y exige https://
  [[ $IMG == 24.04 || $IMG == https://* ]] || { echo "en Windows IMAGEN debe ser una URL https://" >&2; exit 1; }
elif [[ $IMG != 24.04 && $IMG != http* ]]; then
  IMG=file://$(cd "$(dirname "$IMG")" && pwd)/$(basename "$IMG")
fi

if ! multipass info "$N" >/dev/null 2>&1; then
  multipass launch "$IMG" --name "$N" --cpus 4 --memory 3G --disk 20G --timeout 900
fi
multipass transfer -r "$PROY" "$N:/home/ubuntu/"
[[ -d $MED ]] && multipass transfer -r "$MED" "$N:/home/ubuntu/stack/"
multipass transfer "$PREP" "$N:/home/ubuntu/preparar_vm.sh"
multipass exec "$N" -- bash /home/ubuntu/preparar_vm.sh /home/ubuntu/stack
echo
echo "Entrar:  multipass shell $N"
