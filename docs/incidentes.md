# Incidentes

Estos fallos no estaban en el plan. Aparecieron mientras armábamos y probábamos el stack, y varios explican valores de la configuración que de otro modo parecerían arbitrarios.

## La réplica de MySQL murió al cargar los datos

**Qué pasó.** En la carga inicial de 200 000 productos, el kernel mató a `mysqld` en la réplica. Al volver no replicaba, y le faltaba justo la última transacción.

**Causa.** Toda la carga iba en una sola transacción, que produjo un binlog de 72 MB. La réplica la aplicó de una vez y llegó a los 640 MiB de su `memory.max`. Tenía `oom_score_adj` en −800, pero ese ajuste solo ayuda cuando hay otro proceso a quien elegir, y `mysqld` estaba solo en su cgroup.

**Arreglo.** La carga se divide en 20 transacciones de 10 000 filas, en [`esquema.sql`](../stack/conf/esquema.sql). La salida del kernel está en [00_incidente_oom_replica.txt](../evidencia/salidas/00_incidente_oom_replica.txt).

## El maestro y la réplica de Redis murieron en el mismo segundo

**Qué pasó.** Al llenar Redis con una prueba de carga, los dos nodos cayeron a las 09:36:27. No quedó nadie a quien promover.

**Causa.** `maxmemory` estaba en 128 MB y `memory.max` en 192 MiB, y el margen parecía suficiente. Sin embargo, `maxmemory` solo cuenta los datos. En el mismo cgroup caen también las páginas que se duplican cuando Redis hace `fork` para reescribir el AOF, la page cache de ese archivo, la fragmentación y el búfer de salida hacia la réplica, que por defecto puede llegar a 256 MB. Subir el límite a 256 MiB no bastó, y volvió a pasar por culpa del búfer.

**Arreglo.** `maxmemory` bajó a 96 MB, el búfer de réplica quedó acotado a 64 MB y `memory.max` se mantuvo en 256 MiB.

Dos réplicas con la misma configuración y la misma carga tienden a fallar juntas. Protegen de una avería en un nodo, y no de un límite mal calculado que los dos comparten. La evidencia es [00_incidente_oom_redis.txt](../evidencia/salidas/00_incidente_oom_redis.txt).

## Un OOM que en realidad era una fuga

**Qué pasó.** Con 64 conexiones, el kernel empezó a matar workers de Node. Nginx dio por caídas las dos réplicas y respondió 502 en 100 161 de 113 983 peticiones.

**Primera explicación, incompleta.** Node 22 calcula el tamaño máximo del heap a partir del límite del cgroup. Cada réplica tiene tres procesos, y cada uno suponía que todo el presupuesto era suyo. Fijamos el heap por proceso y el kernel dejó de matar. En su lugar, V8 empezó a abortar con unos 88 MB vivos, demasiados para lo que hacía la app.

**Causa.** Una función ponía un límite de 3 segundos a las consultas con `Promise.race`, pero no cancelaba el temporizador cuando la consulta terminaba antes. Cada petición dejaba unos 45 KB retenidos durante esos 3 segundos, y a miles de peticiones por segundo eso son cientos de megas.

**Arreglo.** Un `clearTimeout` en [`app.js`](../stack/app/app.js), el heap de cada worker acotado y 384 MiB para el contenedor. La misma prueba terminó sin errores, con unos 108 MB por réplica. Subir la memoria desde el principio habría escondido la fuga un rato más.

## La réplica de MySQL iba cuatro minutos atrás

**Qué pasó.** Después de las pruebas de escritura, la réplica llevaba entre 223 y 238 segundos de atraso. El primario confirmaba unas 1100 transacciones por segundo y la réplica aplicaba 377.

**Por qué importaba.** La primera versión del vigía esperaba 30 segundos como máximo antes de promover. `RESET REPLICA ALL` borra las transacciones recibidas que aún no se han aplicado. Una caída del primario en ese momento habría perdido pedidos ya confirmados.

**Arreglo.** El vigía espera a que la réplica aplique todo lo recibido. Si no termina en 10 minutos, no promueve y lo deja en el registro para que alguien lo revise. El análisis está en [00_atraso_replica.txt](../evidencia/salidas/00_atraso_replica.txt).

## Un worker se quedó sin Redis para siempre

**Qué pasó.** En un ensayo, después de conmutar Redis, algunas peticiones a `/api/cache` devolvían 503 y no se recuperaban solas.

**Causa.** Si el aviso de maestro nuevo llegaba justo mientras `ioredis` consultaba a un Sentinel, el cliente pasaba al estado `end`, desde el que la biblioteca ya no reintenta. Dependía de una coincidencia de milisegundos, y por eso las tres repeticiones medidas no lo mostraron.

**Arreglo.** La app escucha ese estado, vuelve a conectarse y repite la orden que quedó cortada.

## Redis sin maestro después de reiniciar la VM

**Qué pasó.** Al reiniciar la VM cuando `redis-2` era el maestro, ningún nodo aceptaba escrituras.

**Causa.** El contenedor `redis-2` se creó con la opción de replicar de `redis-1` y la vuelve a aplicar en cada arranque. Los Sentinel, en cambio, recordaban a `redis-2` como maestro. Los dos nodos terminaban de réplicas y Sentinel no encontraba candidato.

**Arreglo.** `cache_up.sh` comprueba que el maestro que anuncian los Sentinel lo sea de verdad y, si no, le devuelve el rol. Hay que correrlo después de un reinicio, y `./demo.sh 0` ya lo hace.

## El despliegue se colgaba solo en una terminal

**Qué pasó.** `db_up.sh` funcionaba desde otro script y se quedaba detenido al correrlo a mano.

**Causa.** `timeout` pone al comando en un grupo de procesos en segundo plano. `docker exec -i` intentaba leer la terminal desde ahí, y el kernel lo detenía con `SIGTTIN`. En `ps` aparecía en estado `T`, sin ningún mensaje de error.

**Arreglo.** Quitar `-i`, que no hacía falta para una consulta que va como argumento.

## La app solo arrancaba en nuestra VM

**Qué pasó.** Al preparar esta versión pública, la integración continua desplegó el stack en una máquina ajena por primera vez. Todo subió menos la app, que se reiniciaba con `EACCES` al leer su contraseña de MySQL.

**Causa.** El archivo del secreto solo lo puede leer el usuario que despliega. Dentro del contenedor la app corre con el UID 1000, que casualmente era el de nuestro usuario en la VM. En GitHub el usuario tiene otro número.

**Arreglo.** `stack_up.sh` arranca la app con el UID de quien despliega. Ahora cada cambio en el repositorio pasa por un despliegue desde cero y por los fallos de la demo.
