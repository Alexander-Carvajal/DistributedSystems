# Operación de caché y base de datos

## Caché del catálogo

El API expone una sola consulta cacheada: `GET /products/cheapest`. Su contrato está centralizado en el ConfigMap `store-api-config`:

| Variable | Valor de laboratorio | Uso |
| --- | --- | --- |
| `CATALOG_CACHE_KEY` | `store:products:cheapest:v1` | Clave compartida por el API y el worker. El sufijo `v1` permite invalidar claves antiguas al cambiar el formato del valor. |
| `CATALOG_CACHE_TTL_SECONDS` | `60` | Vigencia de la lista de los diez productos más baratos. |
| `CATALOG_CACHE_REFRESH_LOCK_TTL_SECONDS` | `30` | Caducidad de la exclusión mutua si no llega a retirarla el worker. |

En un cache miss, el API intenta crear `<CATALOG_CACHE_KEY>:refresh-lock` con `SET NX EX`. Solo quien adquiere el lock consulta MariaDB y llena la caché; las demás solicitudes esperan hasta tres segundos por ese resultado, en vez de consultar Galera en paralelo. Si el resultado no llega a tiempo, responden `503` para evitar una estampida contra la base. La liberación del lock comprueba su token para no borrar el lock de una solicitud nueva. El lock expira a los 30 segundos si el proceso que lo obtuvo deja de responder.

Antes de escribir, el API compara una generación de caché que cambia con cada invalidación. La comprobación, el guardado del valor y la liberación del lock ocurren en un script Lua atómico. Así, una consulta iniciada antes de `POST /cache/clear` no puede volver a guardar un resultado obsoleto después de la invalidación.

Cuando cambian datos de catálogo, el llamador debe emitir `POST /cache/clear` después de confirmar la escritura. El API incrementa la generación y elimina únicamente la clave del catálogo y su lock; responde una vez aplicada la invalidación. No depende de RabbitMQ para borrar la caché y no usa `FLUSHDB` ni `FLUSHALL`. El worker conserva el mismo mecanismo para eventos `catalog.changed` producidos por otros procesos.

Si Redis/Sentinel no está disponible, el API consulta MariaDB directamente y devuelve los productos sin intentar escribir en el cache. La configuración de Redis mantiene apagada la persistencia porque los valores son reconstruibles.

## Pool de MariaDB

- El API admite hasta cinco conexiones mediante `DB_POOL_LIMIT` (predeterminado `5`).
- El worker limita su pool a tres conexiones.
- Con una réplica de cada Deployment, el presupuesto de aplicación es de hasta ocho conexiones abiertas, además de las conexiones del operador/exporter y las tareas administrativas.
- Mantén límites explícitos si aumentas réplicas: `5 × réplicas del API + 3 × réplicas del worker` es el máximo aproximado de conexiones de aplicación.
- El dashboard **Store MariaDB Galera** muestra tamaño del clúster, disponibilidad, estado `Ready`, sincronización y cola de recepción. La alerta **MariaDB Galera metrics scrape incomplete** avisa si falta alguno de los tres exporters. El scrape mide telemetría; no sustituye la comprobación de salud del recurso MariaDB.

## Despliegue local

El laboratorio usa imágenes locales con `imagePullPolicy: Never`; Flux no construye imágenes desde el código fuente. Después de fusionar los cambios y cuando la RAM disponible permita una compilación segura:

```powershell
docker build -t store-api:phase3 -t store-api:phase4 .\application
docker build -t store-worker:phase3 .\worker
k3d image import store-api:phase3 store-api:phase4 store-worker:phase3 --cluster distributed-lab
kubectl --kubeconfig .tools/kubeconfig rollout restart deployment/store-api deployment/store-worker -n store-application
kubectl --kubeconfig .tools/kubeconfig rollout status deployment/store-api -n store-application --timeout=5m
kubectl --kubeconfig .tools/kubeconfig rollout status deployment/store-worker -n store-application --timeout=5m
```

El ConfigMap y los Deployment consumen estas variables mediante `envFrom`; el proceso solo lee los nuevos valores al iniciar. Por eso el rebuild/import y el reinicio deben hacerse juntos. No iniciar la compilación ni el rollout mientras Docker Desktop y Windows estén cerca del límite de memoria.

## Verificación funcional posterior al despliegue

1. Comprueba que `store-api` y `store-worker` estén `Ready` y que el worker indique que se conectó a RabbitMQ.
2. Llama `GET /products/cheapest` dos veces. La primera solicitud carga MariaDB bajo el lock distribuido; la siguiente debe reutilizar el resultado del cache durante 60 segundos.
3. Comprueba que `GET /products/cheapest` produzca eventos `hit`/`miss` en el contador `store_catalog_cache_requests_total` y que Grafana muestre la tasa de aciertos después de que haya solicitudes.
4. Tras una actualización de catálogo, ejecuta `POST /cache/clear`; la siguiente lectura debe refrescar la lista. El endpoint solo puede borrar la clave del catálogo y su lock.
5. Si Redis está caído, `/products/cheapest` debe consultar MariaDB sin persistir el resultado en Redis. No simules la caída del broker o la base de datos en el clúster del curso para esta prueba.

Las comprobaciones funcionales de estos pasos requieren una imagen actualizada del API y worker en k3d. Mientras la laptop tenga menos de 2.5 GiB de RAM libre, pospón el rebuild y el rollout; el código y la configuración se pueden revisar sin reiniciar los Pods.


## Resultados funcionales recientes

La última ejecución y sus límites están documentados en [resultados de pruebas funcionales](functional-smoke-tests.md).
