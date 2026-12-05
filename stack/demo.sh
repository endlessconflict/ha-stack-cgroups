#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# demo.sh: guion ejecutable de la demo en vivo. Cada paso dice qué se va a ver y de dónde sale cada dato,
# muestra el comando antes de correrlo y espera Enter entre bloques.
# Uso: ./demo.sh             lista de pasos
#      ./demo.sh <n>         ejecuta el paso n (el 0 se corre antes de la demo)
#      ./demo.sh todo        todos los pasos en orden
source "$(dirname "$0")/comun.sh"
cd "$RAIZ"
URL=$URL_LB

explica() { printf '\n\033[1;36m▶ %s\033[0m\n' "$1"; shift; local l; for l in "$@"; do printf '  \033[36m%s\033[0m\n' "$l"; done; }
corre()   { printf '\033[1;33m$ %s\033[0m\n' "$*"; eval "$*"; }
pausa()   { if [[ -t 0 ]]; then read -rp $'\033[2m  [Enter para seguir]\033[0m ' _; fi; }

PASOS=(
  "Preparar (antes de la demo): stack arriba con 2 réplicas, caché caliente"
  "Arquitectura viva: contenedores, IP fijas y el LB repartiendo"
  "Módulo I: procesos e hilos de cada servicio (fijos y variables)"
  "Módulo II: presupuesto del kernel (cgroups v2) y protección ante el OOM"
  "Módulo III: dónde vive el dato y la page cache de los estáticos"
  "Crecimiento horizontal: de 1 a 3 réplicas con carga"
  "Falla 1: se detiene una réplica de la app"
  "Falla 2: se detiene el maestro Redis (Sentinel)"
  "Falla 3: se detiene el primario MySQL (vigía)"
  "Degradación vs muerte: memory.high y memory.max en Redis"
  "E/S: quién escribe en el disco bajo carga de escrituras"
  "Cierre: resumen de las mediciones"
)

paso0() {
  explica "${PASOS[0]}" "stack_up.sh es idempotente: lo que ya corre se conserva y lo que falta se crea." \
          "Después se recorren 20 páginas del catálogo para que Redis las tenga en caché."
  corre ./stack_up.sh --replicas 2
  corre "for p in \$(seq 0 19); do curl -s -o /dev/null $URL/api/catalogo?pagina=\$p; done; echo caché caliente"
}
paso1() {
  explica "${PASOS[1]}" "docker ps lista los contenedores; la IP sale de la red ha-net (comun.sh fija una por servicio)." \
          "Cada respuesta de la API trae 'instancia' (qué réplica respondió) y la cabecera X-Upstream que agrega nginx."
  corre "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | sort"
  corre "docker network inspect ha-net -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{\"\\n\"}}{{end}}' | sort"
  pausa
  corre "for i in 1 2 3 4; do curl -s -D - $URL/api/estado | grep -iE 'x-upstream|instancia' | tr -d '\r'; done"
}
paso2() {
  explica "${PASOS[2]}" "observa.sh placa lee /sys/fs/cgroup/.../cgroup.procs (procesos) y cgroup.threads (hilos) de cada contenedor," \
          "y agrupa por nombre de hilo lo que muestra ps -L (el nombre sale de /proc/<pid>/task/<tid>/comm)."
  corre ./observa.sh placa
  pausa
  explica "nginx: un master y un worker por CPU del presupuesto (worker_processes); no crea hilos por conexión."
  corre ./observa.sh hilos lb
  pausa
  explica "MySQL: hilos fijos de InnoDB y un hilo 'connection' por cada conexión. Ahora se mete carga 15 s y se vuelve a contar."
  corre "ps -L -o comm= -p \$(pid_de mysql-1) | sort | uniq -c | sort -rn | head -8"
  corre "hey -z 15s -c 64 $URL/api/pedido -m POST -T application/json -d '{\"cantidad\":1}' >/dev/null & sleep 10; ps -L -o comm= -p \$(pid_de mysql-1) | grep -c connection; wait"
}
paso3() {
  explica "${PASOS[3]}" "Docker traduce --cpus, --memory, --memory-reservation, --pids-limit y --oom-score-adj a archivos del cgroup." \
          "cpu.max '200000 100000' = 200 ms de CPU por cada periodo de 100 ms = 2 CPU. oom_score_adj y oom_score salen de /proc/<pid>/."
  corre ./observa.sh presupuesto
  pausa
  corre ./observa.sh cgroup app-1
  corre "systemctl show \$(basename \$(cg app-1)) -p CPUQuotaPerSecUSec -p MemoryMax -p TasksMax"
}
paso4() {
  explica "${PASOS[4]}" "El rootfs de cada contenedor es overlay (efímero); MySQL y Redis escriben en volúmenes ext4 de /dev/sda1." \
          "La page cache se mide con fincore (páginas de cada archivo en RAM) y con memory.stat 'file' del cgroup de assets."
  corre ./observa.sh disco
  pausa
  corre "sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; ./observa.sh cache"
  corre "N_ARCHIVOS=400 ./load.sh demo-assets '/grande/%d.bin' --wrk -c 16 -d 8 -r 1 | head -3"
  corre ./observa.sh cache
}
paso5() {
  explica "${PASOS[5]}" "Misma carga (hey, 64 conexiones, 10 s) con 1 y con 3 réplicas. load.sh mide req/s, p99 y lee cpu.stat de cada app:" \
          "thr% = tiempo que el kernel frenó al cgroup por agotar su cuota; psi_cpu% = tiempo con tareas esperando CPU."
  corre ./stack_up.sh --replicas 1 '|' tail -2
  corre ./load.sh demo-r1 /api/catalogo -c 64 -d 10 -r 1
  pausa
  corre ./stack_up.sh --replicas 3 '|' tail -2
  corre ./load.sh demo-r3 /api/catalogo -c 64 -d 10 -r 1
  corre ./stack_up.sh --replicas 2 '|' tail -1
}
paso6() {
  explica "${PASOS[6]}" "Tráfico de fondo con hey y sondeo.sh pidiendo cada 50 ms; a los 8 s docker stop app-2." \
          "nginx reintenta en la otra réplica (proxy_next_upstream): el cliente no debe ver errores."
  corre ./falla.sh app -r 1
}
paso7() {
  explica "${PASOS[7]}" "sondeo.sh incrementa un contador en Redis. Si después de la conmutación sigue desde el mismo número," \
          "la réplica tenía los datos (continuidad de la caché). Los eventos +sdown/+odown/+switch-master salen del log del Sentinel."
  corre ./falla.sh redis -r 1
}
paso8() {
  explica "${PASOS[8]}" "sondeo.sh escribe pedidos con id propio. Al final se cuentan en el primario nuevo: confirmados = hallados." \
          "El vigía es un servicio de systemd; su registro sale de journalctl -u ha-vigia-db."
  corre ./falla.sh db -r 1
}
paso9() {
  explica "${PASOS[9]}" "memory.high por debajo del uso: el kernel frena cada asignación (p99 y PSI suben, Redis sigue respondiendo)." \
          "memory.max por debajo del uso: el OOM killer del cgroup mata a redis-server; dmesg lo registra y Sentinel conmuta."
  corre ./falla.sh memoria
}
paso10() {
  explica "${PASOS[10]}" "Carga de escrituras: cada pedido hace fsync del redo log y del binlog (durabilidad), y la réplica confirma." \
          "iostat -dx da w/s, w_await y %util de sda; pidstat -d da kB escritos por proceso (mysqld, redis-server)."
  corre "hey -z 14s -c 32 -m POST -T application/json -d '{\"cantidad\":1}' $URL/api/pedido >/dev/null & sleep 3; ./observa.sh io 8; wait"
}
paso11() {
  explica "${PASOS[11]}" "Promedios de las repeticiones guardadas en mediciones/*.csv; las publicadas están en ../evidencia/mediciones."
  corre ./resumen.sh
}

case ${1:-} in
  "") for i in "${!PASOS[@]}"; do printf '%3d  %s\n' "$i" "${PASOS[$i]}"; done ;;
  todo) for i in "${!PASOS[@]}"; do "paso$i"; pausa; done ;;
  *) [[ $1 =~ ^[0-9]+$ ]] && declare -F "paso$1" >/dev/null || { echo "paso no válido: $1" >&2; exit 1; }; "paso$1" ;;
esac
