# Resultados

## Cómo se midió

Las pruebas se hicieron el 28 de noviembre de 2026 en una VM de Hyper-V con Ubuntu 24.04.5, kernel 6.8, 4 vCPU, 2,8 GiB de RAM sin swap y Docker 29.1.3. El anfitrión es un portátil con un Ryzen 7 8840U.

Cada escenario tiene tres repeticiones. Las de carga duran 20 segundos y se reportan como media ± desviación estándar. El generador corre en la misma VM, limitado a 1 CPU y 512 MiB. Por lo tanto, compite con el stack por la CPU. **Los números sirven para comparar configuraciones entre sí.** No indican cuánto rendiría el stack en servidores dedicados.

El tráfico va directo a la IP del balanceador. Por `127.0.0.1:8080` pasa antes por `docker-proxy`, y eso bastaba para bajar de 5404 a 4707 peticiones por segundo.

## Antes y después de cada ajuste

| Cambio | Antes | Después | Evidencia |
|---|---|---|---|
| Keepalive de nginx hacia la app (0 → 32) | 3140,0 ± 47,2 req/s, p99 51,17 ms | 5412,7 ± 167,2 req/s, p99 34,73 ms | [14a](../evidencia/salidas/14a_lb_sin_keepalive.txt), [14b](../evidencia/salidas/14b_lb_keepalive.txt) |
| Workers de Node por réplica (1 → 2) | 4331,4 ± 115,4 req/s, p99 36,33 ms | 5244,5 ± 234,2 req/s, p99 37,87 ms | [15a](../evidencia/salidas/15a_app_1_worker.txt), [15b](../evidencia/salidas/15b_app_2_workers.txt) |
| Memoria de los estáticos (32 → 256 MiB) | 1135,6 ± 21,3 req/s, p99 45,23 ms | 3100,7 ± 391,1 req/s, p99 21,53 ms | [16a](../evidencia/salidas/16a_assets_32m.txt), [16b](../evidencia/salidas/16b_assets_256m.txt) |
| Buffer pool de MySQL (32 → 256 MB) | 7599,7 ± 385,4 req/s, p99 16,09 ms | 9549,3 ± 37,4 req/s, p99 10,83 ms | [18a](../evidencia/salidas/18a_mysql_bp_32m.txt), [18b](../evidencia/salidas/18b_mysql_bp_256m.txt) |
| Hilos de E/S de Redis (1 → 2), con `SET` | 72 012 req/s, p99 1,93 ms | 71 979 req/s, p99 2,63 ms | [17](../evidencia/salidas/17_redis_io_threads.txt) |

Sin keepalive, el balanceador acumulaba 16 384 conexiones en `TIME_WAIT`, que era el tope del kernel. Con keepalive quedaron 398.

En los estáticos el cambio se explica por la page cache. Con 32 MiB el kernel tenía que expulsar archivos para cargar otros, y el disco hacía unas 1600 lecturas por segundo. Con 256 MiB caben los 100 MiB y no se lee nada del disco.

El segundo hilo de Redis no aportó nada y empeoró el p99, así que se quedó en uno.

## De una a tres réplicas

| Réplicas | Lectura | p99 de lectura | Escritura | p99 de escritura |
|---|---|---|---|---|
| 1 | 4232,3 ± 106,1 req/s | 29,47 ms | 703,2 ± 279,0 req/s | 160,23 ms |
| 2 | 5357,9 ± 96,4 req/s | 35,53 ms | 1114,2 ± 62,7 req/s | 93,00 ms |
| 3 | 5333,9 ± 161,4 req/s | 40,57 ms | 1146,2 ± 79,6 req/s | 97,70 ms |

En lectura, la segunda réplica dio 27 % más porque la primera estaba contra su cuota de CPU. La tercera no cambió el rendimiento y subió la latencia, ya que las mismas 4 vCPU se reparten entre más procesos.

En escritura el disco estuvo ocupado entre el 78 y el 88 % del tiempo, mientras la app no pasaba del 35 % de una CPU. Cada pedido obliga a un `fsync` del redo log y otro del binlog, y la réplica repite el trabajo en el mismo disco. La fila de una réplica tiene una dispersión enorme (279 sobre 703), así que el salto de 1 a 2 hay que leerlo con cuidado.

Las salidas son [19](../evidencia/salidas/19_escala_lectura_r1.txt) para lectura, [20](../evidencia/salidas/20_escala_escritura_r1.txt) para escritura y [22](../evidencia/salidas/22_resumen_escala.txt) para el resumen.

## Fallos con tráfico

Durante cada fallo había unas 200 peticiones por segundo de fondo y una sonda que preguntaba cada 50 ms. Una petición cuenta como afectada si falla o tarda más de un segundo. El MTTR va desde la inyección del fallo hasta que termina la última petición afectada.

| Fallo | Errores | MTTR en cada repetición | Promedio | Evidencia |
|---|---|---|---|---|
| Una réplica de la app | 0 | ver nota, 0 y 0 | ver nota | [25](../evidencia/salidas/25_falla_app.txt) |
| Maestro de Redis | 0 | 3,94, 4,21 y 4,40 s | 4,18 s | [26](../evidencia/salidas/26_falla_redis.txt) |
| Primario de MySQL | 0 | 1,70, 2,57 y 1,92 s | 2,06 s | [27](../evidencia/salidas/27_falla_db.txt) |

**Nota sobre la app.** En la primera repetición, dos peticiones tardaron alrededor de un segundo y la última terminó 9,96 s después del fallo. Nginx había vuelto a probar la réplica caída, esperó su `proxy_connect_timeout` de un segundo y reintentó en la otra. El CSV registra 9,96 s porque aplica la definición al pie de la letra, aunque el servicio no llegó a interrumpirse.

En las tres caídas de MySQL, todos los pedidos que el cliente vio confirmados aparecieron en el primario nuevo y en la réplica reincorporada. Las filas nuevas de la tabla coincidieron con las confirmaciones (7245, 7058 y 7222), sin pérdidas ni duplicados.

En Redis la conmutación tarda más porque Sentinel espera 2 segundos sin respuesta antes de sospechar. Bajar ese plazo la aceleraría, con más riesgo de promover por una pausa pasajera.

![Secuencia de la conmutación de Redis](diagramas/failover-redis.drawio.png)

## Memoria al límite en Redis

| Situación | Peticiones de la sonda | Errores | p99 | Máximo |
|---|---|---|---|---|
| Sin presión | 273 | 0 | 31 ms | 50 ms |
| `memory.high` por debajo del uso | 149 | 0 | 2008 ms | 2906 ms |

Con `memory.max` por debajo del uso, el proceso murió con código 137 y Sentinel promovió la réplica. Las salidas son [23](../evidencia/salidas/23_memoria_high_max.txt), [23b](../evidencia/salidas/23b_memory_high_cliente.txt) y [24](../evidencia/salidas/24_dmesg_oom.txt).

## Hipótesis

Las escribimos antes de medir. Dos no salieron como esperábamos.

| Hipótesis | Resultado |
|---|---|
| Los hilos de nginx y Redis no cambian con la carga, y los de MySQL sí. | Se cumplió. |
| De 1 a 3 réplicas, la lectura crece casi en proporción. | **A medias.** 27 % de 1 a 2, y nada de 2 a 3. |
| En escritura el cuello de botella es el disco y no la app. | Se cumplió. |
| `memory.high` degrada sin matar y `memory.max` mata. | Se cumplió. |
| Con fallos inyectados el cliente no ve errores y la recuperación tarda segundos. | Se cumplió en las 9 repeticiones. |
| Un segundo hilo de E/S mejora Redis. | **No se cumplió.** Mismo rendimiento y p99 un 36 % mayor. |

## Repetir una medición

```bash
cd ~/proyecto-ha
./stack_up.sh --replicas 2
./load.sh mi-prueba /api/catalogo -c 64 -d 20 -r 3
./resumen.sh mi-prueba
```

`load.sh` guarda un CSV con el resultado de cada repetición y otro con lo que registró el cgroup de cada contenedor. Los publicados están en [`evidencia/mediciones/`](../evidencia/mediciones/).
