# Presupuesto del kernel

Un cgroup es un grupo de procesos al que el kernel le mide y le limita recursos. Docker crea uno por contenedor y traduce las banderas de `docker run` a archivos dentro de `/sys/fs/cgroup`. A partir de ahí Docker no interviene, y quien frena, rechaza o mata es el kernel.

## De la bandera al archivo

| Bandera de `docker run` | Archivo | Valor leído |
|---|---|---|
| `--cpus 2` | `cpu.max` | `200000 100000` |
| `--cpu-shares 2048`, `1024`, `512` | `cpu.weight` | `174`, `100`, `59` |
| `--memory 384m` | `memory.max` | `402653184` |
| `--memory-reservation 384m` | `memory.low` | `402653184` |
| `--pids-limit 128` | `pids.max` | `128` |
| `--oom-score-adj 500` | `/proc/<pid>/oom_score_adj` | `500` |

Los pesos corresponden a Docker 29.1.3, cuya conversión de `cpu-shares` no es lineal. Con otra versión pueden salir distintos.

Los valores de todos los servicios se definen en un solo lugar, las variables `P_*` de [`stack/comun.sh`](../stack/comun.sh).

| Servicio | CPU | Peso | `memory.max` | `pids.max` | `oom_score_adj` | Por qué |
|---|---|---|---|---|---|---|
| `lb` | 2 | 174 | 64M | 64 | −900 | Usa entre 7 y 18 MB. Sin él no entra nadie. |
| `assets` | 1 | 100 | 256M | 64 | 200 | Los 100 MiB de archivos caben en page cache. |
| `app-N` | 2 | 100 | 384M | 128 | 500 | Dos workers con el heap de V8 acotado a 120 MB. |
| `redis-N` | 2 | 100 | 256M | 64 | 100 | 96 MB de datos, más el fork y los búferes. |
| `sentinel-N` | 0,25 | 59 | 32M | 32 | −500 | Solo vigila y usa entre 3 y 6 MB. |
| `mysql-N` | 2 | 174 | 640M | 256 | −800 | Buffer pool de 256 MB. Es el único con `memory.low`, de 384M. |

Con dos réplicas de la app, los `memory.max` suman 2976 MiB y la VM tiene 2907. Es intencional, porque son techos y no reservas y casi nunca se llenan todos a la vez. A cambio hay que decidir de antemano quién muere si ocurre.

## Qué hace el kernel en cada límite

**CPU: frena.** Al gastar sus 200 ms, los procesos del contenedor se quedan detenidos hasta que empieza el siguiente periodo. `cpu.stat` cuenta cuántas veces pasó (`nr_throttled`) y cuánto tiempo sumó (`throttled_usec`). El peso es distinto y solo interviene cuando varios contenedores compiten por la CPU.

**Tareas: rechaza.** Al llegar a `pids.max`, `fork` y `clone` devuelven `EAGAIN`. Los procesos que ya existían siguen trabajando. El límite cuenta procesos e hilos, y por eso la app ocupa 22 tareas con solo 4 procesos.

**Memoria, límite blando: degrada.** Al superar `memory.high` el kernel intenta recuperar memoria y demora a quien la pide. Con Redis en esa situación, el p99 que veía el cliente pasó de 31 a 2008 ms y no hubo errores.

**Memoria, límite duro: mata.** Si se alcanza `memory.max` y no queda nada que recuperar, el OOM killer termina un proceso del cgroup con `SIGKILL`. Docker lo registra como `OOMKilled=true` y código de salida 137, es decir, 128 más la señal 9.

![Umbrales de memoria de la prueba con Redis](diagramas/memoria-umbrales.drawio.png)

## Quién muere primero

Si se acaba la memoria de toda la VM, el kernel elige al proceso con mayor `oom_score`, que combina la memoria que ocupa con su `oom_score_adj`. Estos son los valores medidos:

| `app` | `assets` | `redis` | `sentinel` | `mysql` | `lb` |
|---|---|---|---|---|---|
| 1000 | 800 | 735 | 336 | 230 | 68 |

La app va primero porque tiene otra réplica y no guarda datos. Antes que ella caen los generadores de carga, que corren con `oom_score_adj` en 1000.

Sin embargo, ese orden solo vale entre contenedores. Cuando uno llega a *su propio* `memory.max`, el kernel solo busca víctimas dentro de ese cgroup. Lo aprendimos cuando la réplica de MySQL murió con −800 puesto: `mysqld` era el único proceso del grupo y no había otro a quien elegir. Está contado en [incidentes](incidentes.md#la-réplica-de-mysql-murió-al-cargar-los-datos).

Con −1000 el proceso queda exento incluso dentro de su cgroup. No lo usamos en MySQL, porque un servidor sin memoria que no puede morir se queda trabado, y preferimos que caiga y entre la réplica.

## Frenado o en espera

Un servicio lento por CPU puede estar en dos situaciones que se arreglan de forma distinta. `cpu.stat` indica si agotó su cuota. `cpu.pressure` (PSI) indica cuánto tiempo hubo tareas listas esperando CPU por cualquier motivo, la cuota incluida.

| Réplicas | CPU de cada app | Tiempo frenada | PSI de CPU | Qué la limita |
|---|---|---|---|---|
| 1 | 178–181 % | 0,6–1,1 % | 15–16 % | Su cuota de 200 % |
| 2 | 116–122 % | 0 | 25–26 % | Ya no es la cuota |
| 3 | 79–86 % | 0 | 30–33 % | Las 4 vCPU de la VM |

En la primera fila ayuda subir la cuota o agregar una réplica. En la última ninguna de las dos cosas sirve y hacen falta más CPU.

## Comprobarlo

```bash
cd ~/proyecto-ha && source ps1.sh
./observa.sh presupuesto         # todos los servicios
./observa.sh cgroup app-1        # un cgroup completo, con cpu.stat y PSI
systemctl show $(basename $(cg app-1)) -p CPUQuotaPerSecUSec -p MemoryMax -p TasksMax
```

El último comando da los mismos números por otro camino. Con el driver `systemd`, cada contenedor es un scope de systemd.
