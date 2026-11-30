# Runbook operativo de observabilidad

## Alcance del laboratorio

La observabilidad del laboratorio usa el stack `grafana/otel-lgtm` en el namespace `observability`. Incluye Grafana, Prometheus, Loki, Tempo y dos OpenTelemetry Collectors. Flux administra los manifiestos desde `deploy/platform/observability`.

La laptop tiene un solo nodo K3s. El PVC de LGTM es de 10 GiB y usa `local-path`, por lo que los datos no sobreviven a la pérdida del equipo. Las alertas de Grafana se envían al webhook HTTPS definido localmente en `.env`; su URL y token se aplican al clúster con `scripts/setup-phase6-secrets.ps1` y no se guardan en Git. El Pod LGTM requiere ese Secret para arrancar; si no existe, Grafana no estará disponible hasta provisionarlo. La política agrupa por alerta, servicio y severidad, espera 30 segundos antes del primer envío, agrupa cambios durante 5 minutos y repite cada 4 horas. El Collector obtiene métricas del nodo Linux de k3d, no sustituye una medición directa de la memoria física de Windows.

## Acceso

- Grafana: `http://grafana.localhost:8081`
- Usuario: `admin`; la contraseña y el webhook se provisionan desde `.env` con `scripts/setup-phase6-secrets.ps1`. No guardes contraseñas, URL con token ni tokens en este runbook.
- Dashboards: **Store API RED**, **Store Cluster Health**, **Store RabbitMQ Queues** y **Store MariaDB Galera**.
- Reglas: en Grafana abre **Alerting → Alert rules**, carpeta **Store Platform**.

## Chequeo de salud

Ejecuta estos comandos desde la raíz del repositorio:

```powershell
kubectl --kubeconfig .tools/kubeconfig get kustomization store-observability -n flux-system
kubectl --kubeconfig .tools/kubeconfig get pods -n observability -o wide
kubectl --kubeconfig .tools/kubeconfig get pvc -n observability
kubectl --kubeconfig .tools/kubeconfig exec -n observability otel-lgtm-0 -- curl -fsS http://127.0.0.1:9090/-/ready
kubectl --kubeconfig .tools/kubeconfig exec -n observability otel-lgtm-0 -- curl -fsS http://127.0.0.1:9090/-/healthy
```

Resultado esperado:

- `store-observability` está `READY=True` y `STATUS=Applied`.
- `otel-lgtm-0`, el DaemonSet agente y el Deployment gateway tienen todos sus contenedores `Ready`.
- `data-otel-lgtm-0` está `Bound`.
- Las comprobaciones de Prometheus `/-/ready` y `/-/healthy` responden HTTP 200.

En **Grafana → Explore → Prometheus**, consulta `up{job="observability/mariadb-galera"}`. Deben aparecer tres series con valor `1`. `up{job="observability/rabbitmq-queues"}` debe mostrar valor `1`. Las métricas de MariaDB usan el job `observability/mariadb-galera`.

## Buscar y seguir trazas

1. En Grafana abre **Explore** y elige **Tempo**. Ajusta el intervalo de tiempo al momento de la solicitud.
2. Filtra por `service.name`: `store-web`, `store-api` o `store-worker`. Abre una traza reciente para ver su cascada y duración por span.
3. Para generar una solicitud desde el navegador, abre la página del catálogo. La carga inicial crea spans de documento y `fetch`; las llamadas atraviesan Nginx y llegan al API. Las operaciones del API pueden añadir spans de MariaDB, MongoDB y Redis según la ruta y el resultado de caché.
4. Para observar el salto asíncrono, usa **Clear Redis catalog cache** en la página. El API publica `catalog.changed` y el worker procesa el evento; busca los spans de publicación y consumo en el intervalo correspondiente.

El navegador y Nginx propagan contexto W3C en las solicitudes HTTP. El API y el worker usan la instrumentación automática de Node.js para HTTP, clientes de base de datos y `amqplib` (RabbitMQ); el contexto de publicación/consumo se transporta en los metadatos del mensaje. Los spans se exportan por OTLP al gateway y luego a Tempo. El header sintético `X-Request-Trace` ya no se emite: consulta el identificador de traza de OpenTelemetry en Grafana.

Esta ruta instrumentada corresponde al despliegue K3s. Docker Compose no inicia Collector ni backend de trazas, así que esa demo local no produce spans para Tempo.

## Alertas y respuesta

| Alerta | Revisión inicial |
| --- | --- |
| `Store API fast error-budget burn` o `Store API sustained error-budget burn` | Abre el dashboard RED; revisa errores por operación, traces recientes y salud de API, MariaDB y MongoDB. |
| `Store API p95 latency above 500ms` | Compara p95 por servicio y span; inspecciona traces lentos y estado del router de MariaDB. |
| `Store queue backlog above 100` | Revisa consumidores del worker y mensajes listos. La alerta incluye colas principales y retry. |
| `Store dead-letter queue is not empty` | Inspecciona motivo y payload del mensaje antes de decidir un replay. No borres la DLQ como primera respuesta. |
| `RabbitMQ metrics scrape unavailable` | Revisa `store-queue` y el endpoint `store-queue:15692`; consulta los logs del Pod agente. Mientras esté activa, los gráficos de colas pueden estar incompletos. |
| `MariaDB Galera metrics scrape incomplete` | Revisa que los tres Pods MariaDB estén listos y el Service `store-mariadb-metrics` alcance al exporter. No interpretes un scrape parcial como clúster sano. |

Las alertas provisionadas usan el contacto `store-alert-webhook`. Tras crear `grafana-alerting-webhook` con el script, abre **Alerting → Contact points** y envía una prueba controlada desde Grafana. El webhook recibe un JSON con el estado y las etiquetas/anotaciones de cada alerta; conserva tanto las notificaciones `firing` como `resolved`.

Si actualizas la URL o el token en `.env`, vuelve a ejecutar `scripts/setup-phase6-secrets.ps1`. En un clúster ya sincronizado, las variables de entorno del Pod no cambian hasta recrearlo; comprueba primero la memoria disponible según la sección de abajo y entonces aplica `kubectl --kubeconfig .tools/kubeconfig rollout restart statefulset/otel-lgtm -n observability`.

Si una alerta no se resuelve, captura el nombre, hora, consulta PromQL y estado de los Pods antes de reiniciar componentes. No apliques cambios sobre los PVC de datos para corregir un problema de telemetría.

## Límites de señales

- El porcentaje de CPU y memoria del dashboard se calcula con las métricas `system_cpu_time_seconds_total` y `system_memory_usage_bytes` del nodo k3d.
- El contador `store_catalog_cache_requests_total` se crea solo cuando se consulta `/products/cheapest`. Si el panel de caché no tiene datos, primero comprueba que haya tráfico de ese endpoint; ausencia de muestras no equivale a una tasa de aciertos de cero.
- Las definiciones de RabbitMQ y su profundidad de cola no respaldan los mensajes. La exportación de definiciones no incluye contenido de colas.
- Prometheus conserva hasta 7 días o 2 GiB de métricas, lo que ocurra primero; Loki conserva 7 días; Tempo conserva 7 días.
- La retención limita el crecimiento local, pero no crea una copia externa. Las señales y la configuración de Grafana siguen en el PVC `local-path` de 10 GiB y se pierden si se pierde el equipo. Revisa el uso del PVC antes de aumentar carga; falta definir una alerta de capacidad y un destino de respaldo externo.
- Nagios comprueba conectividad TCP de MariaDB, MongoDB, Redis, Sentinel y el proxy de base de datos, además de disponibilidad HTTP de los balanceadores, nodos web y API. Estas sondas validan puerto/HTTP, no autenticación ni consistencia de réplica.

## Operación con memoria limitada

En la última comprobación del laboratorio, Windows tenía **1.76 GiB de RAM física libre (88% de uso)**. El clúster y los tres componentes de observabilidad estaban listos, pero ese margen no justifica reiniciar ni escalar LGTM. Antes de cualquier cambio que reinicie pods, comprueba memoria física libre y pospónlo si no hay al menos 2.5 GiB libres. No despliegues otra instancia de LGTM para probar alertas en esta laptop.

Para liberar recursos cuando no necesites el laboratorio, detén el clúster completo con `k3d cluster stop distributed-lab`; al reanudarlo, repite el chequeo de salud de esta guía. Esto detiene también las aplicaciones y los exporters hasta que K3s vuelva a iniciar.

## Estado verificado — 2026-11-29

- `store-observability`: `Ready=True`, revisión `main@sha1:7fc0867ee3e91dce147ac20c7183913e2adaf5a3`.
- LGTM, agente y gateway: `1/1 Ready`; PVC de LGTM `Bound`.
- En Prometheus, `up{job="observability/mariadb-galera"}` devolvió tres series con valor `1`; `up{job="observability/rabbitmq-queues"}` devolvió una serie con valor `1`.
- Las expresiones nuevas de CPU, memoria y conteo de Pods se ejecutaron sin error y devolvieron series. La expresión de uso de memoria devolvió 44.7% para el nodo k3d durante la consulta.
- Las consultas corregidas de backlog de RabbitMQ devolvieron las seis colas esperadas con cero mensajes listos; la consulta de DLQ devolvió cero.
- `kubectl kustomize deploy/platform/observability` y `git diff --check` finalizaron correctamente.
- Las consultas validan las métricas y expresiones corregidas contra Prometheus. El contenido versionado de dashboards y alertas coincide con `main`, y Flux reporta esa misma revisión aplicada. La carga de reglas en Grafana no se comprobó desde su interfaz; se verificaron las expresiones PromQL contra Prometheus.
- El contador de caché no tenía muestras en la consulta realizada; se documenta como dependiente del tráfico al endpoint.
