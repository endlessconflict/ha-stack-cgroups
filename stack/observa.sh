#!/usr/bin/env bash
# ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
# observa.sh: evidencias a nivel del SO, leídas directo de /proc y /sys/fs/cgroup.
# Uso: ./observa.sh placa                 procesos e hilos de cada servicio (cgroup.procs / cgroup.threads / ps -L)
#      ./observa.sh hilos <contenedor>    ps -L completo y /proc/<pid>/task de un servicio
#      ./observa.sh top <contenedor>      top -H en modo batch (hilos y su CPU)
#      ./observa.sh presupuesto           cpu.max, cpu.weight, memory.max/low, pids.max y oom_score_adj de todos
#      ./observa.sh cgroup <contenedor>   todos los archivos del presupuesto y su uso (cpu.stat, memory.*, pids.*, PSI, io.stat)
#      ./observa.sh disco                 df -h / df -i, volúmenes vs capa overlay, dónde vive el dato de cada servicio
#      ./observa.sh mem                   free -h, /proc/meminfo y page cache por cgroup
#      ./observa.sh io [segundos]         iostat -dx y pidstat -d de los procesos que tocan el disco
#      ./observa.sh cache                 cuánto del conjunto de assets está en la page cache (fincore)
source "$(dirname "$0")/comun.sh"
SERVICIOS=(lb assets app-1 app-2 app-3 redis-1 redis-2 sentinel-1 sentinel-2 sentinel-3 mysql-1 mysql-2)
activos() { local s; for s in "${SERVICIOS[@]}"; do corriendo "$s" && echo "$s"; done; }
procs_de() { paste -sd, "$(cg "$1")/cgroup.procs"; }

case ${1:-} in
placa)
  printf '%-11s %8s %5s %6s %5s  %s\n' servicio pid_host proc hilos pids "hilos por nombre (ps -L)"
  for s in $(activos); do
    d=$(cg "$s")
    printf '%-11s %8s %5s %6s %5s  %s\n' "$s" "$(pid_de "$s")" "$(wc -l < "$d/cgroup.procs")" "$(wc -l < "$d/cgroup.threads")" \
      "$(<"$d/pids.current")" "$(ps -L -o comm= -p "$(procs_de "$s")" | sort | uniq -c | sort -rn | awk '{printf "%s%s(%d)", (NR>1?" ":""), $2, $1}' | cut -c1-110)"
  done ;;
hilos)
  c=${2:?contenedor}; p=$(pid_de "$c")
  echo "PID principal en el host: $p   /proc/$p/task: $(ls /proc/"$p"/task | wc -l) hilos   Threads: $(awk '/^Threads/ {print $2}' /proc/"$p"/status)"
  ps -L -o pid,tid,ppid,comm,psr,stat,pcpu,rss -p "$(procs_de "$c")" ;;
top)
  c=${2:?contenedor}
  top -H -b -n 1 -w 140 -p "$(procs_de "$c" | cut -d, -f1-20)" | sed -n '1,4p;7,32p' ;;
presupuesto)
  printf '%-11s %-15s %6s %9s %9s %9s %5s %5s %6s %5s\n' servicio cpu.max weight memory.max mem.low mem.cur pids max oom_adj score
  for s in $(activos); do
    d=$(cg "$s"); p=$(pid_de "$s")
    mx=$(<"$d/memory.max"); [[ $mx != max ]] && mx="$(( mx / 1048576 ))M"
    lo=$(<"$d/memory.low"); lo="$(( lo / 1048576 ))M"
    printf '%-11s %-15s %6s %9s %9s %8sM %5s %5s %6s %5s\n' "$s" "$(<"$d/cpu.max")" "$(<"$d/cpu.weight")" "$mx" "$lo" \
      "$(( $(<"$d/memory.current") / 1048576 ))" "$(<"$d/pids.current")" "$(<"$d/pids.max")" "$(<"/proc/$p/oom_score_adj")" "$(<"/proc/$p/oom_score")"
  done ;;
cgroup)
  c=${2:?contenedor}; d=$(cg "$c"); p=$(pid_de "$c")
  echo "$d"
  for f in cpu.max cpu.weight memory.max memory.high memory.low memory.current memory.peak pids.max pids.current; do
    printf '  %-15s %s\n' "$f" "$(<"$d/$f")"
  done
  echo "  cpu.stat:       $(tr '\n' ' ' < "$d/cpu.stat")"
  echo "  memory.events:  $(tr '\n' ' ' < "$d/memory.events")"
  echo "  memory.stat:    $(grep -E '^(anon|file|shmem|file_dirty|file_writeback|active_file|inactive_file) ' "$d/memory.stat" | awk '{printf "%s=%dM ", $1, $2/1048576}')"
  echo "  pids.events:    $(<"$d/pids.events")"
  for f in cpu.pressure memory.pressure io.pressure; do echo "  $f: $(head -1 "$d/$f")"; done
  echo "  io.stat:        $(<"$d/io.stat")"
  echo "  /proc/$p/oom_score_adj=$(<"/proc/$p/oom_score_adj")  oom_score=$(<"/proc/$p/oom_score")" ;;
disco)
  titulo "Sistemas de archivos del host"
  df -hT / /var/lib/docker 2>/dev/null | awk 'NR==1 || !seen[$1]++'
  df -i / | tail -1 | awk '{print "inodos de /: " $3 " usados de " $2 " (" $5 ")"}'
  titulo "Dónde vive el dato de cada servicio"
  printf '%-10s %-24s %-9s %-46s %s\n' servicio "ruta en el contenedor" fs origen tamaño
  for s in $(activos); do
    docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Destination}}|{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}}|{{.Source}}{{"\n"}}{{end}}' "$s" |
    while IFS='|' read -r tipo dest nom src; do
      [[ -z $tipo || $dest == /run/secrets/* || $dest == /root/.my.cnf || $dest == /etc/* || $dest == /usr/local/etc/* || $dest == /conf ]] && continue
      printf '%-10s %-24s %-9s %-46s %s\n' "$s" "$dest" "$tipo" "${nom:0:46}" "$(sudo du -sh "$src" 2>/dev/null | cut -f1)"
    done
    printf '%-10s %-24s %-9s %-46s %s\n' "$s" "/ (capa del contenedor)" overlay "escritura efímera" "$(docker inspect -s -f '{{.SizeRw}}' "$s" | numfmt --to=iec)"
  done
  titulo "Desde dentro: / es overlay, los volúmenes son ext4 del disco"
  docker exec mysql-1 df -hT / /var/lib/mysql | sed 's/^/  mysql-1  /'
  docker exec redis-1 df -hT /data | tail -1 | sed 's/^/  redis-1  /'
  docker exec assets df -hT /usr/share/nginx/html | tail -1 | sed 's/^/  assets   /'
  titulo "docker system df"
  docker system df ;;
mem)
  free -h
  grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Dirty|Writeback|AnonPages|Shmem|Active\(file\)|Inactive\(file\)):' /proc/meminfo | awk '{printf "  %-16s %8.0f MiB\n", $1, $2/1024}'
  titulo "Memoria por cgroup: anónima (heap, buffer pool) vs archivo (page cache)"
  for s in $(activos); do
    awk -v s="$s" '$1=="anon" {a=$2} $1=="file" {f=$2} $1=="shmem" {sh=$2} END {printf "  %-11s anon=%5.0fM  file=%5.0fM  shmem=%3.0fM\n", s, a/1048576, f/1048576, sh/1048576}' "$(cg "$s")/memory.stat"
  done ;;
io)
  n=${2:-5}
  pids=$(for s in mysql-1 mysql-2 redis-1 redis-2 assets; do corriendo "$s" && cat "$(cg "$s")/cgroup.procs"; done | paste -sd,)
  echo "planificador de E/S de sda: $(cat /sys/block/sda/queue/scheduler)"
  iostat -dxy -k sda 1 "$n" | awk 'NR<=3 || /^Device/ || /^sda/'
  # sudo: /proc/<pid>/io de procesos de otros usuarios (mysql 999, nginx 101) solo lo lee root; sin él da -1
  sudo pidstat -d -p "$pids" 1 "$n" | awk '/Average|Media/ || NR<=3' ;;
cache)
  f=$(ls "$RAIZ"/assets/www/grande/*.bin | wc -l)
  fincore "$RAIZ"/assets/www/grande/*.bin | awk -v f="$f" 'NR>1 { r+=$1; p+=$2 } END { printf "assets/grande: %d archivos, %d páginas en page cache (%.1f MiB)\n", f, p, p*4/1024 }'
  awk '$1=="file" {printf "memory.stat file del cgroup de assets: %.1f MiB\n", $2/1048576}' "$(cg assets)/memory.stat"
  grep -E '^Cached:' /proc/meminfo ;;
*) sed -n '3,12p' "$0"; exit 1 ;;
esac
