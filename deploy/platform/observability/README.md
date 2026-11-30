# Observabilidad local

El stack de desarrollo reúne Grafana, Loki, Tempo, Prometheus y el receptor OTLP en `grafana/otel-lgtm`. Prometheus ocupa el lugar de Mimir en este laboratorio de una sola laptop. El colector OpenTelemetry agente lee logs de los pods y métricas del nodo; el gateway añade atributos de Kubernetes y deriva métricas RED de las trazas.

Grafana está disponible en `http://grafana.localhost:8081`. Antes de sincronizar Flux, define en `.env` `GRAFANA_ADMIN_PASSWORD`, `GRAFANA_ALERT_WEBHOOK_URL` (HTTPS) y `GRAFANA_ALERT_WEBHOOK_TOKEN` (Bearer). Mantén el token fuera del repositorio y ejecuta:

```powershell
.\scripts\setup-phase6-secrets.ps1
```

El StatefulSet de LGTM consume el Secret `grafana-alerting-webhook` como requisito de arranque. Sin él, el Pod no inicia; configura los valores locales y ejecuta el script antes de reconciliar.

La API local usa `store-api:phase3` y el Job de migraciones usa `store-api:phase4`; ambas usan `imagePullPolicy: Never`. Antes de sincronizar los cambios en la laptop, constrúyelas e impórtalas al clúster:


```powershell
docker build -t store-api:phase3 -t store-api:phase4 .\application
k3d image import store-api:phase3 store-api:phase4 --cluster distributed-lab
```

El overlay usa la imagen web `store-web-site1:phase6.1`; constrúyela e impórtala también:

```powershell
docker build --build-arg SITE=site1 -t store-web-site1:phase6.1 .\web
k3d image import store-web-site1:phase6.1 --cluster distributed-lab
```

La instrumentación del navegador captura la carga inicial y las llamadas `fetch`. Nginx exporta spans del proxy y recibe los spans del navegador en `/v1/traces`. El API y el worker exportan spans HTTP, de base de datos y de RabbitMQ al gateway OTLP con propagación de contexto W3C; Tempo almacena las trazas. Grafana incluye tableros RED del API y salud del clúster, además de alertas de latencia p95 y consumo rápido o sostenido del presupuesto de error. El contacto y la política HTTPS están provisionados; la entrega requiere el Secret local y una prueba controlada. La guía [operativa](../../../docs/observability-operations.md) explica cómo buscar trazas y comprobar alertas.

El tablero RED muestra la tasa de aciertos y fallos de Redis mediante el contador `store_catalog_cache_requests_total`. El tablero de colas obtiene profundidad y mensajes sin confirmar del endpoint Prometheus de RabbitMQ; sus alertas de backlog y DLQ se provisionan con la fase 3. El tablero de MariaDB Galera muestra tamaño del clúster, preparación y sincronización por nodo, disponibilidad del scrape y cola de recepción. El operador crea el exporter; el Collector lo sondea por cada pod.

Consulta [el runbook operativo](../../../docs/observability-operations.md) para revisar la reconciliación, la salud del backend, los scrapes y la respuesta a alertas. El panel de aciertos de caché solo tendrá datos después de que el endpoint de catálogo reciba solicitudes; no muestra `0%` cuando aún no existe ninguna muestra.

Prometheus conserva como máximo 7 días o 2 GiB de métricas; Loki y Tempo conservan 7 días. La retención limita el consumo de disco, pero el almacenamiento sigue en el PVC local de 10 GiB y no sustituye un respaldo externo. La política del webhook permite salida TCP 443 desde LGTM.

El chart upstream todo en uno y esta configuración están pensados para laboratorio. El límite de memoria de Grafana/LGTM es 2 GiB y su PVC local es de 10 GiB. Para despliegues compartidos hay que separar los backends, usar Mimir y almacenamiento de objetos, y completar autenticación, TLS, retención, alertas y respaldos.

