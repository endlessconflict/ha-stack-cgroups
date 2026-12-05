# ha-stack-cgroups

[![CI](https://github.com/endlessconflict/ha-stack-cgroups/actions/workflows/ci.yml/badge.svg)](https://github.com/endlessconflict/ha-stack-cgroups/actions/workflows/ci.yml)

Una tienda de ejemplo en alta disponibilidad que cabe en una VM de 3 GB. Tiene balanceador, réplicas de la aplicación, Redis con Sentinel y MySQL con réplica, y cada servicio corre con un presupuesto de CPU, memoria y tareas que hace cumplir el kernel. El repositorio trae los scripts para levantarla, romperla a propósito con tráfico encima y medir qué vio el cliente.

> **In English.** A small HA stack (nginx, Node, Redis Sentinel, MySQL semi-sync) on a single 3 GB VM, deployed with plain Bash and `docker run`. Every service has a cgroups v2 budget. The scripts inject failures under load and measure errors and recovery time from the client side. Documentation and script output are in Spanish.

![Arquitectura: el balanceador reparte entre las réplicas de la app, que leen de Redis y escriben en MySQL](docs/diagramas/arquitectura-ha.drawio.png)

## Qué se midió

Todas las cifras salen de una VM con Ubuntu 24.04, 4 vCPU y 2,8 GiB de RAM sin swap, con tres repeticiones por escenario. La salida original de cada prueba está en [`evidencia/`](evidencia/).

| Pregunta | Respuesta |
|---|---|
| ¿Qué ve el cliente si cae el maestro de Redis? | Ningún error. Una petición espera mientras Sentinel promueve la réplica, y el servicio se recupera en 4,18 s de promedio. |
| ¿Y si cae el primario de MySQL? | Ningún error y ningún pedido perdido. La recuperación tarda 2,06 s de promedio. |
| ¿Sirve agregar réplicas de la app? | La segunda dio 27 % más lecturas por segundo. La tercera no aportó nada, porque las 4 vCPU ya estaban ocupadas. |
| ¿Qué pasa si un contenedor lanza procesos sin control? | `pids.max` lo detiene en 128 tareas y la app sigue respondiendo. |
| ¿Qué ajuste rindió más? | Reutilizar conexiones entre nginx y la app: de 3140 a 5413 peticiones por segundo. |

Sin embargo, nueve fallos inyectados son pocos para hablar de disponibilidad en porcentaje. Sirven para comprobar el mecanismo de conmutación y tener una idea de cuánto tarda. El resto de las tablas está en [resultados](docs/resultados.md).

## Levantarlo

Hace falta una máquina con Ubuntu 24.04, cgroups v2 y `sudo` sin contraseña. Conviene que sea una VM desechable, porque el script de preparación instala paquetes y modifica `sudoers`.

Con [Multipass](https://multipass.run/install) instalado, este comando crea la VM `so-lab` y deja el stack corriendo:

```bash
git clone https://github.com/endlessconflict/ha-stack-cgroups.git
cd ha-stack-cgroups
./vm/crear_vm.sh
```

Si ya se tiene una VM limpia, se clona el repositorio dentro de ella y se corre `bash vm/preparar_vm.sh`. En los dos casos los scripts quedan en `~/proyecto-ha`.

Para comprobar que responde, desde la VM:

```bash
cd ~/proyecto-ha && source ps1.sh
curl -s $URL_LB/api/estado
```

Debe llegar un JSON con `db_primario`, `redis` y la `instancia` que atendió. Si se repite el comando, la instancia alterna entre `app-1` y `app-2`.

## Romperlo

```bash
./falla.sh pids         # bomba de procesos dentro de app-1
./falla.sh app -r 1     # detiene una réplica de la app
./falla.sh redis -r 1   # detiene el maestro de Redis
./falla.sh db -r 1      # detiene el primario de MySQL y cuenta los pedidos
```

Los tres últimos corren con unas 200 peticiones por segundo de fondo y una sonda que pregunta cada 50 ms. Al terminar, el script enciende el nodo caído y este vuelve como réplica. La integración continua repite estas cuatro pruebas en cada cambio y falla si el cliente ve un error o se pierde un pedido. El recorrido completo, con lo que debe salir en cada paso, está en la [guía de la demo](docs/demo.md).

## Documentación

| Documento | Para qué sirve |
|---|---|
| [Guía de la demo](docs/demo.md) | Seguir la demostración paso a paso y saber qué mirar. |
| [Arquitectura](docs/arquitectura.md) | Entender por qué está armado así y qué no cubre. |
| [Presupuesto del kernel](docs/presupuesto-kernel.md) | Ver cómo una bandera de Docker termina en un archivo del cgroup, y qué ocurre al llegar a cada límite. |
| [Resultados](docs/resultados.md) | Consultar las mediciones y las hipótesis que no se cumplieron. |
| [Incidentes](docs/incidentes.md) | Leer lo que se rompió sin querer mientras se armaba, con su causa y su arreglo. |

## Qué hay en cada carpeta

```text
stack/       scripts, aplicación y configuración de los servicios
  comun.sh     presupuesto, IP y versiones de todo el stack
  stack_up.sh  despliegue; llama a cache_up.sh y db_up.sh
  falla.sh     inyección de fallos
  load.sh      pruebas de carga
  observa.sh   lectura de /proc y /sys/fs/cgroup
  monitor.sh   vista en vivo de un cgroup
vm/          creación y preparación de la máquina virtual
docs/        documentación y diagramas (editables con draw.io)
evidencia/   salidas de terminal y CSV de las mediciones
```

## Límites conocidos

Es un laboratorio y no debería exponerse a Internet. Todo vive en una sola VM, así que tolera la caída de un contenedor pero no la de la máquina. Redis acepta conexiones sin contraseña dentro de su red de Docker, y el tráfico va sin TLS.

El vigía de MySQL tiene un caso sin resolver. Si el primario se congela en lugar de caerse, el vigía promueve la réplica, y cuando el nodo congelado despierta puede haber dos primarios por un momento. Lo encontramos leyendo el código y no lo hemos reproducido. Hay más detalle en [arquitectura](docs/arquitectura.md#lo-que-no-cubre).

Las contraseñas de MySQL se generan al azar en el primer despliegue, dentro de `stack/.secretos/`, que está fuera del control de versiones.

## Origen

Nació como proyecto final en equipo del curso de Sistemas Operativos de la Universidad Tecnológica de Panamá, en el segundo semestre de 2026. Esta versión está adaptada para publicarse y no incluye datos de los integrantes.
