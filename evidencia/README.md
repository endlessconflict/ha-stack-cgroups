# Evidencia

Salidas de las pruebas, tal como salieron de la terminal, y los CSV que generaron los scripts. Las tablas de [resultados](../docs/resultados.md) se calcularon a partir de estos archivos.

| Carpeta | Contenido |
|---|---|
| `salidas/` | Texto de cada comando, numerado en el orden en que se ejecutó. Los tres archivos que empiezan con `00_` son incidentes. |
| `salidas/demo/` | Una corrida completa de `demo.sh`, un archivo por paso. |
| `mediciones/*.csv` | Una fila por repetición, con peticiones por segundo, latencias, errores y uso del disco. |
| `mediciones/*_cgroups.csv` | Lo que registró el cgroup de cada contenedor durante esa repetición. |
| `mediciones/falla_*.csv` | Resultado de cada fallo inyectado. |
| `mediciones/sondeo_*.log` | Todas las peticiones de la sonda: instante en ms, código HTTP, latencia en ms, réplica que atendió, nodo de datos y dato. |

Antes de publicar se sustituyó el prompt de la terminal, que llevaba los apellidos del equipo, por `[ha-lab]`. La hora que lo acompaña es la original. También se actualizó el encabezado de los scripts donde aparece en alguna salida. No se tocó ninguna cifra.

Las salidas son anteriores a los dos arreglos de Redis del 3 de diciembre que se cuentan en [incidentes](../docs/incidentes.md), y las rutas muestran `~/proyecto-ha`, que es donde quedan los scripts dentro de la VM.
