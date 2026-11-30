# Resultados de pruebas funcionales

Fecha de ejecución: 2026-11-29  
Entorno: clúster K3s local `distributed-lab`, namespaces `store-application`, `store-data` y `store-queue`.

## Alcance

Se probaron rutas HTTP de lectura, disponibilidad de las dependencias, la invalidación de caché y el estado de colas sobre los Pods existentes. No se reconstruyeron imágenes ni se reiniciaron Pods: la última medición disponible de RAM libre fue 0.63 GiB, por debajo del mínimo operativo de 2.5 GiB descrito en [la guía de caché y base de datos](cache-database-operations.md).

La imagen desplegada del API es `store-api:sha-5ec67fd22f1e47a0d620237c7546704fff708a49` (commit de la fase 8); el worker usa `store-worker:phase3`. Por tanto, las consultas validan las imágenes activas, no garantizan el comportamiento del código más reciente de `main`. La Kustomization `store-observability` seguía en reconciliación; `store-api` y `store-worker` reportaban su dependencia como no lista.

## Resultados

| Prueba | Resultado observado | Estado |
| --- | --- | --- |
| `GET /healthz` | HTTP 200, `status: alive` | Correcto |
| `GET /readyz` | HTTP 200, `status: ready`; MariaDB y MongoDB respondieron a sus comprobaciones | Correcto |
| `GET /health` | HTTP 200, `status: ok`, Redis reportado como disponible | Correcto |
| Lectura directa `SELECT COUNT(*) FROM products` | MariaDB contiene 12 productos | Correcto |
| `GET /products/ST-001/reviews` | HTTP 200, una reseña devuelta | Correcto |
| Redis | `PING` devolvió `PONG`; al terminar no existían la clave del catálogo ni el lock de refresco | Correcto como comprobación de disponibilidad |
| `GET /products/cheapest` | Seis solicitudes capturadas devolvieron HTTP 503 y `Catalog refresh is pending; retry shortly` | Fallido |
| `POST /cache/clear` | La imagen activa devolvió HTTP 202 y encoló un evento `catalog.changed`; el código de `main` devuelve HTTP 200 al aplicar la invalidación directamente | Desfase de versión |
| Colas RabbitMQ después de la prueba | Las colas `catalog.*` y `reviews.*` reportaron cero mensajes listos y cero sin confirmar | Sin mensajes de prueba pendientes |

El 503 indica que la imagen activa no encontró un resultado de caché antes de vencer su espera. MariaDB contenía productos, Redis respondía y, al inspeccionar después, no había clave ni lock. Con esa evidencia no se pudo determinar la causa exacta ni demostrar un `cache hit`; la lectura de catálogo queda pendiente de revalidación.

La diferencia en la respuesta de `POST /cache/clear` confirma que la imagen activa usa un contrato anterior al que está en `main`. La prueba encoló el evento correspondiente, y `rabbitmqctl list_queues` mostró cero mensajes listos y cero sin confirmar en las colas consultadas. No se escribieron productos ni reseñas en las bases de datos.

La ejecución previa del Job de migraciones `store-catalog-init-v4` terminó correctamente en K3s y aplicó las migraciones iniciales de MariaDB y MongoDB; el detalle está en [Validación en K3s de las migraciones](database-migrations.md#validación-en-k3s).

Los paquetes de API y worker no definen un script `test` en `package.json`; las comprobaciones anteriores fueron smoke tests manuales. No se probó el POST de reseñas porque dejaría datos durables, ni la entrega de webhook porque aún requiere configurar una URL/credencial real. No se ejecutaron pruebas de carga o caos.

## Revalidación pendiente

Cuando haya al menos 2.5 GiB de RAM libre y Flux haya reconciliado sus dependencias:

1. Construir e importar las imágenes desde el código actual y completar el rollout de API y worker.
2. Confirmar que `store-api`, `store-worker` y sus Kustomizations estén listos.
3. Repetir `GET /products/cheapest`: ambas solicitudes deben responder HTTP 200; comprobar TTL de 60 segundos y los contadores `hit`/`miss`.
4. Ejecutar `POST /cache/clear` y comprobar que la siguiente lectura vuelva a cargar el catálogo.
5. Configurar el webhook con credenciales reales en un secreto y hacer una entrega de prueba autorizada.

Las pruebas de webhook, carga y resiliencia quedan fuera de los resultados de esta ejecución.
