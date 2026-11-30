# Migraciones de base de datos

MariaDB y MongoDB mantienen un historial independiente de migraciones. El servicio `catalog-init` las aplica antes de iniciar la API en Compose; en K3s, Flux espera a que termine el Job `store-catalog-init-v4` antes de reconciliar la API.

## Estado inicial

- MariaDB registra las versiones en `schema_migrations`. `0001_create_products_table.sql` crea la tabla de productos si aún no existe, por lo que también adopta una base existente sin reemplazar su tabla.
- MongoDB registra las versiones en la colección `schema_migrations` de `MONGO_DB`. `0001_product_review_indexes.js` crea los índices de reseñas que antes se creaban durante cada arranque.
- Los checksums SHA-256 detectan cambios o eliminación de archivos ya aplicados. No edites ni borres una migración aplicada; agrega otra versión para corregir o ampliar el esquema.
- Los productos de muestra permanecen en `application/database/catalog-seed.sql`. Se insertan con `INSERT IGNORE`, igual que antes, y no forman parte del historial de esquema.

## Agregar una migración

1. Usa el próximo número en orden y un nombre descriptivo en minúsculas, por ejemplo `0002_add_product_status.sql` o `0002_add_review_flag.js`.
2. MariaDB: guarda SQL en `application/migrations/mariadb/`. MongoDB: guarda un módulo en `application/migrations/mongodb/` que exporte `async function up(database)`.
3. Mantén cada cambio seguro ante reintentos. MariaDB confirma automáticamente muchas operaciones DDL, así que un proceso interrumpido puede repetir una migración que alcanzó a modificar el esquema, pero aún no registró la versión. MongoDB registra la versión solo después de que `up` termina.
4. Conserva las migraciones anteriores en Git. El inicializador falla si un checksum ya registrado cambió, si falta el archivo aplicado o si no puede adquirir el bloqueo de migración.

El runner serializa ejecuciones: usa una fila de bloqueo con lease renovable en MariaDB (replicada por Galera) y otro bloqueo con lease renovable en MongoDB. Los historiales de ambos motores no pueden actualizarse en una sola transacción. Si MariaDB termina y MongoDB falla, al repetir el inicializador MariaDB se omite y MongoDB reanuda desde su propio historial.

No hay migraciones de reversión automáticas. Para revertir un cambio de esquema, prepara una nueva migración compatible o restaura un respaldo según el [procedimiento de recuperación](phase-8-backup-restore.md). Prefiere cambios aditivos que funcionen con la versión anterior de la aplicación durante un despliegue gradual.

## Ejecutar

En Compose, reconstruye y levanta la pila; `catalog-init` termina antes que los nodos de API:

```powershell
docker compose up -d --build
docker compose logs catalog-init
```

Para el clúster local de K3s, construye e importa la imagen que contiene el runner y las migraciones, luego aplica el overlay y espera el nuevo Job:

```powershell
docker build -t store-api:phase4 ./application
\.tools\k3d.exe image import store-api:phase4 --cluster distributed-lab --mode direct
kubectl apply -k deploy/overlays/dev/catalog-init
kubectl wait job/store-catalog-init-v4 -n store-application --for=condition=Complete --timeout=10m
```

La migración modifica únicamente las bases de datos a las que se conecta ese entorno; no copia datos entre Compose y K3s.

## Validación en K3s

En el clúster local `distributed-lab`, el 2026-11-29, el Job `store-catalog-init-v4` terminó correctamente después de importar `store-api:phase4` al nodo. Sus logs confirmaron la aplicación de `0001_create_products_table` en MariaDB y `0001_product_review_indexes` en MongoDB, además de la inicialización del catálogo y las reseñas de muestra. Flux reportó como exitosos `store-catalog-init` y `store-api`; los Pods de API y worker quedaron `Running` y listos.

La primera reconciliación no llegó a ejecutar el inicializador porque `imagePullPolicy: Never` y la imagen `store-api:phase4` aún no estaba importada (`ErrImageNeverPull`). Tras construir e importar la imagen, se recreó únicamente el Job fallido y la reconciliación terminó correctamente.
