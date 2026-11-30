# Observabilidad local

El stack de desarrollo reúne Grafana, Loki, Tempo, Prometheus y el receptor OTLP en `grafana/otel-lgtm`. Prometheus ocupa el lugar de Mimir en este laboratorio de una sola laptop. El colector OpenTelemetry agente lee logs de los pods y métricas del nodo; el gateway añade atributos de Kubernetes y deriva métricas RED de las trazas.

Grafana está disponible en `http://grafana.localhost:8081`. Antes de sincronizar Flux, define `GRAFANA_ADMIN_PASSWORD` en `.env` y ejecuta:

```powershell
.\scripts\setup-phase6-secrets.ps1
```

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

La instrumentación del navegador captura la carga inicial y las llamadas `fetch`. Nginx exporta spans del proxy y recibe los spans del navegador en `/v1/traces`. El API y el worker exportan spans HTTP, de base de datos y de RabbitMQ al gateway OTLP con propagación de contexto W3C; Tempo almacena las trazas. Grafana incluye tableros RED del API y salud del clúster, además de alertas de latencia p95 y consumo rápido o sostenido del presupuesto de error. La guía [operativa](../../../docs/observability-operations.md) explica cómo buscar trazas. Las alertas se consultan en Grafana; todavía no tienen un receptor externo de notificaciones.

El tablero RED muestra la tasa de aciertos y fallos de Redis mediante el contador `store_catalog_cache_requests_total`. El tablero de colas obtiene profundidad y mensajes sin confirmar del endpoint Prometheus de RabbitMQ; sus alertas de backlog y DLQ se provisionan con la fase 3. El tablero de MariaDB Galera muestra tamaño del clúster, preparación y sincronización por nodo, disponibilidad del scrape y cola de recepción. El operador crea el exporter; el Collector lo sondea por cada pod.

Consulta [el runbook operativo](../../../docs/observability-operations.md) para revisar la reconciliación, la salud del backend, los scrapes y la respuesta a alertas. El panel de aciertos de caché solo tendrá datos después de que el endpoint de catálogo reciba solicitudes; no muestra `0%` cuando aún no existe ninguna muestra.

El chart upstream todo en uno y esta configuración están pensados para laboratorio. El límite de memoria de Grafana/LGTM es 2 GiB y su PVC local es de 10 GiB. Para despliegues compartidos hay que separar los backends, usar Mimir y almacenamiento de objetos, y completar autenticación, TLS, retención, alertas y respaldos.

