# Arquitectura

Son once contenedores y un servicio de systemd en una sola máquina. Todo se levanta con Bash y `docker run`, sin Compose ni orquestador, porque el objetivo del laboratorio era ver qué hace el kernel con cada servicio y una capa más habría tapado justo eso.

![Arquitectura del stack](diagramas/arquitectura-ha.drawio.png)

## El camino de una petición

El cliente solo conoce el balanceador, un nginx que publica el puerto 8080. Las rutas `/api/` van a las réplicas de la app en round robin y el resto va a otro nginx que sirve archivos estáticos.

La app es un proceso de Node que reparte conexiones entre dos workers. Para leer el catálogo consulta primero Redis y, si no está ahí, lo busca en MySQL y guarda una copia. Los pedidos se escriben directamente en MySQL. Si Redis no responde, los productos se sirven desde la base de datos, más lento pero sin error.

## Qué pasa cuando cae cada pieza

**Una réplica de la app.** Nginx la marca como caída al primer fallo y reintenta la petición en otra. También reintenta los `POST`, algo peligroso si la operación no es idempotente. Por eso, el cliente puede mandar un `id` propio en cada pedido, que es la clave primaria de la tabla, y repetirlo no crea un segundo pedido.

**El maestro de Redis.** Tres procesos Sentinel lo vigilan. Cuando dos coinciden en que no responde, eligen a uno de ellos para promover la réplica y avisar. La app está suscrita a ese aviso y se conecta al maestro nuevo.

**El primario de MySQL.** Aquí no usamos una herramienta existente. `db_vigia.sh` corre como servicio de systemd fuera de Docker, pregunta cada 0,3 segundos y, tras tres fallos seguidos, promueve la réplica. Antes de abrirla a escrituras espera a que aplique todo lo que había recibido.

![Secuencia de la conmutación de MySQL](diagramas/failover-mysql.drawio.png)

Esa espera tiene una razón. La replicación semisíncrona garantiza que la réplica *recibió* cada transacción confirmada al cliente, pero no que ya la haya *aplicado*. En una prueba de escritura la réplica llegó a ir 238 segundos atrasada. Por lo tanto, promoverla en ese momento habría borrado pedidos que el cliente ya daba por hechos. Preferimos tardar más en recuperarnos antes que perderlos.

## Decisiones que se podrían discutir

**IP fija para cada contenedor.** Sentinel y el vigía anuncian direcciones, y nginx resuelve los nombres una sola vez al arrancar. Con direcciones fijas, un contenedor que se recrea no deja a nadie apuntando al lugar equivocado. El costo es que la subred está escrita en los scripts.

**Los dos nodos de MySQL arrancan en solo lectura.** La configuración queda persistida en disco, de modo que un primario que se reinicia no puede volver aceptando escrituras por su cuenta. El vigía decide quién escribe.

**Dos workers de Node por réplica.** La cuota es de 2 CPU, y un proceso con un solo bucle de eventos no llega a usarla. Node 22 lee la cuota del cgroup y elige dos por su cuenta. Nginx con `worker_processes auto` cuenta las CPU de la máquina e ignora la cuota, así que ahí el número se fija a mano.

**Redis con un solo hilo de E/S.** Probamos con dos. El rendimiento quedó igual y el p99 de escritura subió de 1,93 a 2,63 ms.

**Los secretos se montan como archivos.** Las variables de entorno aparecen en `docker inspect`, y los argumentos de un comando, en `ps`.

## Lo que no cubre

- **La caída de la VM.** Las réplicas comparten máquina, disco y kernel. Para tolerarla harían falta al menos dos anfitriones y un tercero que desempate.
- **Un primario de MySQL congelado.** El vigía no puede apagar al nodo viejo antes de promover al otro. Si el primario se congela y despierta después, conserva `read_only=0` en memoria y por un momento pueden coexistir dos primarios. Lo detectamos leyendo el código y no lo hemos probado. La solución habitual es aislar al nodo viejo, por ejemplo con `docker kill`, antes de la promoción.
- **Un `POST` sin `id`.** La app genera uno al azar en cada intento. Si una réplica guarda el pedido y cae antes de contestar, nginx reintenta y el pedido se duplica.
- **El balanceador.** Hay uno solo. Docker lo reinicia si se cae, y mientras tanto no entra tráfico.
- **Las copias de seguridad.** Una réplica repite fielmente un `DELETE` equivocado, así que no sustituye a un respaldo.
