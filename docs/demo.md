# Guía de la demo

Los comandos se escriben dentro de la VM, uno a la vez, y se espera a que vuelva el prompt antes de seguir. La demo se puede repetir cuantas veces haga falta. Los tiempos y porcentajes cambian un poco en cada corrida, y lo que debe mantenerse es el comportamiento descrito aquí.

## Antes de empezar

```bash
cd ~/proyecto-ha && source ps1.sh
export MEDICIONES=/tmp/demo
./demo.sh 0
```

La variable `MEDICIONES` manda los CSV de la demo a otra carpeta, para no mezclarlos con los de `mediciones/`. El paso 0 levanta lo que falte y calienta la caché. **Hay que correrlo cada vez que se enciende la VM**, porque el vigía de MySQL es un servicio transitorio de systemd que no sobrevive al reinicio, y sin él nadie promueve la réplica.

Para confirmar que todo está listo:

```bash
systemctl is-active ha-vigia-db; db_primario; redis_maestro
docker ps | grep -c healthy
```

Debe salir `active`, el nombre de un nodo de MySQL, el de uno de Redis y el número `11`.

## 1. Los límites están en el kernel

```bash
./observa.sh presupuesto
cat $(cg app-1)/{cpu.max,memory.max,pids.max}
```

El primer comando muestra el presupuesto de los once contenedores. El segundo lee directamente los archivos del cgroup de `app-1`:

```text
200000 100000
402653184
128
```

Son 200 ms de CPU por cada periodo de 100 ms (2 CPU), 384 MiB y 128 tareas. Docker solo escribió esos archivos al crear el contenedor.

## 2. Bomba de procesos

Conviene abrir dos terminales más y dejar un monitor en cada una:

```bash
./monitor.sh bomba
./monitor.sh pids
```

En la terminal principal se lanza la bomba, que tarda unos 25 segundos:

```bash
./falla.sh pids
```

El script pide 300 procesos `sleep` dentro de `app-1`. Cuando el contenedor llega a su tope, el shell recibe `can't fork: Resource temporarily unavailable`. En las corridas registradas nacieron 105, porque la app ya usaba 22 tareas y el shell que lanza la bomba también cuenta. La línea que más importa es la de la app, que sigue respondiendo por el balanceador. A los 20 segundos los `sleep` terminan y el contador vuelve a su valor inicial.

`pids.events` es acumulado. Si ya se hizo la prueba antes, no empieza en cero y hay que fijarse en cuánto sube.

## 3. Degradar o matar

```bash
./falla.sh alto
```

Baja `memory.high` del maestro de Redis por debajo de lo que está usando. El kernel frena cada asignación de memoria, la latencia sube y no hay errores. Al final se restaura el límite y Redis contesta `PONG`.

```bash
./falla.sh memoria
```

Esta prueba dura varios minutos. Repite la presión con `memory.high` y después baja `memory.max`, que es un límite duro. El contenedor muere con `OOMKilled=true ExitCode=137`, Sentinel promueve la réplica y el script devuelve el nodo caído a su sitio.

## 4. Caídas con tráfico

```bash
./falla.sh app -r 1
./falla.sh redis -r 1
./falla.sh db -r 1
```

Cada una dura alrededor de un minuto. El fallo entra a los 8 segundos y el nodo vuelve a los 20. Al final hay una línea verde con el resumen de la sonda, donde `errores` debe ser 0 y `MTTR` es el tiempo que tardó el servicio en volver a la normalidad para el cliente.

En la de Redis hay que comparar `contador_antes` con `contador_despues`. Si el segundo sigue al primero, la réplica tenía el dato. En la de MySQL se comparan los pedidos confirmados al cliente con los que existen en el primario nuevo, y `perdidos` debe ser 0.

## 5. De una a tres réplicas

```bash
./demo.sh 5
```

Corre la misma carga con una y con tres réplicas de la app. Con una, el límite es su cuota de 2 CPU, y `thr%` indica el tiempo que el kernel la tuvo frenada. Con tres desaparece el freno y sube `psi_cpu%`, porque ahora todos compiten por las 4 vCPU de la VM.

## Los demás pasos

`./demo.sh` sin argumentos lista los doce pasos, que también cubren procesos e hilos, page cache y escritura a disco. `./demo.sh <n>` ejecuta uno. Para ver el resumen de las mediciones publicadas, desde un clon del repositorio:

```bash
MEDICIONES=$PWD/evidencia/mediciones ./stack/resumen.sh
```

## Si algo no sale

| Síntoma | Qué hacer |
|---|---|
| `docker ps` muestra menos de 11 contenedores sanos | Repetir `./demo.sh 0`. Conserva lo que ya corre y crea lo que falta. |
| La caída de MySQL no termina | Revisar el vigía con `systemctl is-active ha-vigia-db` y su registro con `journalctl -u ha-vigia-db`. |
| `/api/cache` devuelve 503 después de reiniciar la VM | Correr `./cache_up.sh`, que repara el caso en que Redis arranca sin maestro. |
| Hay que empezar de cero | `./stack_down.sh --todo && ./stack_up.sh`. Borra también los datos. |
