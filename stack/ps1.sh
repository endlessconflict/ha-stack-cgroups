# shellcheck shell=bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# ps1.sh: prompt del laboratorio (source ./ps1.sh). Muestra la hora en que terminó el comando anterior.
# También carga comun.sh para tener a mano sql, cg, pid_de, db_primario y redis_maestro en la demo.
export PS1='\[\e[1;33m\][ha-lab]\[\e[0m\] \[\e[36m\]\t\[\e[0m\]\n\[\e[1;32m\]\u@\h\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
cd "$(dirname "${BASH_SOURCE[0]}")" || true
source ./comun.sh
