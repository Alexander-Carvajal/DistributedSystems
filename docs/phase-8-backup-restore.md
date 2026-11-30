# Fase 8: plan de respaldo y restauración del laboratorio K3s

## Estado

El PR #30 está fusionado en GitHub (merge commit `5ec67fd22f1e47a0d620237c7546704fff708a49`). El 28 de noviembre de 2026 se creó un respaldo lógico de MariaDB y se exportaron las definiciones de RabbitMQ. Los artefactos locales están cifrados con age. MongoDB y la restauración aislada de MariaDB siguen pendientes por el margen de memoria disponible; no se declaran como completados.

### Evidencia del ejercicio — 2026-11-28

- Clúster `k3d-distributed-lab`: nodo `Ready`; los Pods de MariaDB, MongoDB, RabbitMQ y Flux estaban operativos durante el ejercicio.
- Memoria física libre medida antes de continuar: **1.90 GiB**. Espacio libre en `C:`: **57.57 GiB**.
- MariaDB: `Backup/phase8-20261128t184609z` terminó con `Complete=True`, `JobComplete`. El PVC `phase8-20261128t184609z-mariadb-data` se conserva para el ensayo aislado. El archivo cifrado `mariadb-backup.zip.age` mide 545,365 bytes y su SHA-256 es `F29467A35FD9165D65BBC4AE6C4359FBD1751F0903646AB21313D0BF259D92E0`.
- RabbitMQ: se exportaron las definiciones a JSON y se cifraron en `rabbitmq-definitions.json.age` (3,785 bytes; SHA-256 `A2864EE9F2A7BF046058BFD907B7A69ADD97BC7ED1A8EC7EF25EF349A5DD1FDB`). Este archivo **no contiene mensajes**. La exportación se guardó temporalmente en el volumen escribible del Pod porque `/tmp` está montado como solo lectura; el archivo temporal se retiró después de copiarlo.
- MongoDB: **no ejecutado**. El dumper tiene un límite de 512 MiB y, con 1.90 GiB libres, podría dejar menos de 1.5 GiB para Windows y Docker Desktop. Se conserva ese margen y se pospone el proceso.
- Restauración aislada de MariaDB: **no ejecutada**. El script exige 2.5 GiB de memoria física libre y solo había 1.90 GiB. No se creó ninguna instancia de restauración.
- Los artefactos solo existen en el disco local; aún no hay destino externo configurado. El hash confirma el archivo cifrado local, pero no sustituye una copia fuera de la laptop ni una restauración verificada.

La carpeta de evidencia se encuentra bajo `backups/phase-8/phase8-20261128t184609z/` y está excluida de Git. El manifiesto de esa carpeta registra ambos artefactos, tamaños, hashes y componentes pendientes.

### Operación y límites actuales

- El destino de respaldo disponible por ahora es únicamente el disco local de la laptop. La pérdida del equipo también perdería los artefactos y, si no existe copia independiente, la clave privada age necesaria para descifrarlos.
- La memoria física disponible más recientemente en el registro de esta sesión fue 1.74 GiB. No se ejecutan MongoDB ni la restauración aislada por debajo de sus umbrales (2.5 GiB para restore y, ahora, también 2.5 GiB por defecto para el flujo completo).
- `backup-phase8.ps1` permite `-SkipMongo` para capturar MariaDB y RabbitMQ cuando MongoDB deba posponerse. El manifiesto marca MongoDB como omitido; el script no presenta esa ejecución parcial como respaldo completo.
- Para Windows, los archivos de MariaDB se empaquetan dentro del Pod con un nombre estable antes de copiarlos, evitando nombres Linux con `:`. Las definiciones RabbitMQ se exportan bajo `/var/lib/rabbitmq`, porque `/tmp` es de solo lectura en ese Pod.
- Cada ejecución conserva el `Backup` CR y su PVC de MariaDB para habilitar la restauración aislada. Cada respaldo retenido ocupa un PVC adicional de hasta 4 GiB; la limpieza manual es necesaria para respetar la retención definida abajo.
- La frecuencia se definió como semanal y antes de cambios importantes. No hay tarea programada: la ejecución depende de que la laptop esté encendida y supere los umbrales de memoria y disco.

## Alcance actual

La topología que debe cubrir este procedimiento está declarada en los manifiestos del laboratorio:

| Componente | Estado/configuración actual | Tratamiento del respaldo |
| --- | --- | --- |
| MariaDB | `store-mariadb`, Galera de 3 miembros; PVC `local-path` de 2 GiB por miembro | Respaldo lógico mediante el CR `Backup` del operador fijado en 26.10.2. La restauración debe hacerse en una instancia aislada y vacía. |
| MongoDB | `store-mongodb`, replica set autenticado de 1 miembro, MongoDB 8.0.0 | Dump completo del replica set con el usuario limitado `store_backup` y `mongodump --oplog`; restaurar el dump completo con `mongorestore --oplogReplay`. |
| RabbitMQ | `store-queue`, 3 miembros, PVC `local-path` de 1 GiB por miembro | Exportar definiciones del broker. Esto conserva topología y configuración, pero **no** mensajes. La restauración de mensajes requiere un procedimiento separado y consistente para los datos de cada nodo. |
| Redis | Caché del catálogo | Tratarlo como dato desechable; reconstruir desde MariaDB. No incluirlo en la recuperación de datos de negocio. |
| GitOps y credenciales | Manifiestos versionados; secretos cifrados con SOPS | Respaldar el repositorio y conservar fuera de Git una copia segura de la clave privada age y de las credenciales locales necesarias para descifrar/recrear secretos. |

Las réplicas de Galera, MongoDB y RabbitMQ comparten la misma laptop y almacenamiento local. No protegen contra pérdida del host. Una copia guardada únicamente en un PVC de `local-path` tampoco es un respaldo ante pérdida de la laptop.

## Política de recuperación v1

Esta política está dimensionada para el laboratorio académico de una sola laptop. Sus objetivos son operativos, no un SLA de producción.

| Decisión | Política |
| --- | --- |
| Frecuencia de MariaDB y MongoDB | Un respaldo completo semanal, más uno antes de una migración, cambio de esquema o intervención importante en datos. Ejecutar ambos en la misma ventana y registrar la hora de cada uno. |
| Frecuencia de definiciones RabbitMQ | Exportarlas en cada respaldo semanal y antes de cambios en colas, exchanges o bindings. |
| Retención local | Conservar los dos conjuntos cifrados más recientes. En el clúster, conservar como máximo los dos `Backup` CR/PVC de MariaDB más recientes; borrar los anteriores después de verificar el archivo y la copia externa. |
| Retención fuera de la laptop | Conservar las últimas cuatro copias semanales y una copia de cada uno de los tres meses anteriores, hasta siete conjuntos distintos. Una misma copia puede contar como semanal y mensual. |
| RPO para MariaDB y MongoDB | Hasta 7 días desde el último respaldo completo exitoso. La meta solo se cumple si ambos respaldos semanales terminaron y sus archivos están legibles e íntegros. |
| RTO del laboratorio | Recuperar la aplicación y validar sus datos en un máximo de 8 horas desde que la laptop o el host de reemplazo está disponible. Es un objetivo aún no demostrado. |
| Destino externo | Unidad extraíble cifrada con age, guardada separada de la laptop. Copiar solo artefactos cifrados y verificar SHA-256 después de copiarlos. No existe todavía una unidad/destino configurado. |
| Clave privada age | Mantener una copia recuperable fuera de la laptop, separada de los respaldos y protegida con acceso equivalente al de una credencial administrativa. No guardar la clave en Git ni junto a la única copia de los archivos cifrados. |
| Redis | No se respalda. Se reconstruye como caché desde MariaDB. |
| Mensajes RabbitMQ | No se respaldan los mensajes. Se conservan las definiciones y el broker se recrea desde GitOps. Se acepta que una pérdida total del host pueda perder eventos `reviews.created` todavía no persistidos en MongoDB; el RPO de base de datos no cubre esos mensajes pendientes. |

La ejecución será **manual semanal** mientras el laboratorio dependa de esta laptop. Antes de iniciar, exigir al menos 2.5 GiB de RAM física libre y 10 GiB de disco libre, los umbrales predeterminados del script. Si el respaldo se omite por recursos, el RPO objetivo ya no está cubierto: registrar la omisión y ejecutar en la primera ventana segura. No reducir los umbrales para cumplir el calendario.

La unidad externa y la copia externa de la clave age aún no están configuradas. Además, la restauración aislada automatizada usa el `Backup` CR/PVC de MariaDB, no el archivo cifrado archivado. Hasta validar la restauración desde artefactos fuera del clúster y completar un respaldo/restauración de MongoDB, la política está **definida pero no operativa ante pérdida total de la laptop**.

El respaldo de definiciones RabbitMQ no conserva mensajes. Para reducir pérdidas de reseñas ante fallos de broker, el cliente puede reintentar la misma solicitud con su `Idempotency-Key`; no existe una garantía de recuperación automática de eventos que estuvieran pendientes al perderse el host.

## Procedimiento previsto

### 1. Preparación

1. Confirmar que el clúster y los operadores estén sanos y que haya espacio libre suficiente para el dump, archivos temporales y una restauración aislada.
2. No iniciar respaldos o restauraciones pesadas cuando Windows o Docker Desktop estén cerca del límite de memoria. Registrar el espacio y la memoria disponibles al comenzar.
3. Crear una carpeta local ignorada por Git, por ejemplo `backups/phase-8/<fecha-UTC>/`. No guardar contraseñas en comandos, historial de PowerShell ni archivos versionados.
4. Registrar versiones de los operadores, servidores y herramientas usadas junto al respaldo.

### 2. Captura

1. **MariaDB:** crear un recurso `Backup` lógico del operador MariaDB 26.10.2. El operador excluye tablas internas de Galera que no se deben restaurar como datos ordinarios. Esperar el estado de éxito del recurso y conservar también su metadato y hora.
2. **MongoDB:** declarar un usuario `store_backup` con el rol incorporado `backup` en `admin`, con contraseña en Secret cifrado SOPS. Obtener un dump completo autenticado con `mongodump --oplog`, sin limitarlo con `--db` ni filtros de colección, y almacenar el archivo fuera del pod. `--oplog` captura las escrituras durante el dump; la restauración compatible requiere `--oplogReplay`.
3. **RabbitMQ:** exportar las definiciones desde un nodo sano a JSON. Tratar el archivo como sensible porque la exportación puede contener hashes de credenciales. Registrar explícitamente que no contiene mensajes.
4. Guardar el inventario de recursos GitOps y una copia protegida del material necesario para descifrar los Secrets, sin copiar valores secretos a los logs.
5. Calcular y guardar un SHA-256 para cada archivo de respaldo. Cifrar los artefactos antes de copiarlos a un destino externo.

El flujo ejecutable se invoca desde la raíz del repositorio:

```powershell
.\scripts\backup-phase8.ps1
.\scripts\restore-phase8-mariadb.ps1 -BackupName <nombre-del-backup>
```

`backup-phase8.ps1` crea respaldos lógicos MariaDB y MongoDB, exporta definiciones RabbitMQ, cifra los artefactos con el destinatario age de `.sops.yaml` y calcula SHA-256. Conserva el `Backup` CR y PVC lógico de MariaDB para poder probar `bootstrapFrom.backupRef` en el mismo clúster; el PVC temporal de MongoDB se elimina después de copiar el dump cifrado. El umbral predeterminado del flujo completo es 2.5 GiB de RAM libre y puede usarse `-SkipMongo` para registrar una ejecución parcial segura cuando MongoDB se posponga:

```powershell
.\scripts\backup-phase8.ps1 -SkipMongo
```

`-SkipMongo` no reduce el umbral predeterminado de 2.5 GiB. Si se decide ejecutar solo MariaDB y definiciones RabbitMQ con un umbral menor, este debe indicarse conscientemente, por ejemplo `-SkipMongo -MinimumFreeMemoryGiB 1.5`; no se recomienda hacerlo cuando Windows o Docker Desktop estén bajo presión de memoria. La restauración de MariaDB conserva por separado su umbral de 2.5 GiB.

`restore-phase8-mariadb.ps1` crea una MariaDB independiente, sin Galera, con un PVC propio en `store-data`, la inicializa desde el `Backup` CR y ejecuta una consulta de verificación de productos. Mantiene los recursos de ensayo para inspección y configura que el PVC de esa instancia se elimine al borrar el CR. No modifica `store-mariadb` ni sus PVC.

La cuenta `store_backup` con rol MongoDB `backup` y su contraseña SOPS/age cifrada están declaradas en los manifiestos GitOps. Flux debe reconciliar esa configuración antes de ejecutar el script de respaldo. La restauración aislada automatizada cubre MariaDB; MongoDB todavía requiere una prueba de restore. La política v1 acepta respaldar solo las definiciones de RabbitMQ, no su contenido de mensajes.

Los artefactos cifrados se guardan localmente bajo `backups/phase-8/` (ignorado por Git). No hay actualmente un destino externo: copiar esos archivos a otro medio y recuperar el host requiere guardar también una copia segura de la clave privada age. No se debe aplicar un manifiesto de restauración a los PVC activos de la aplicación.

### 3. Restauración de ensayo

1. Usar un namespace y nombres nuevos, o un clúster de ensayo desechable. Nunca probar restauración sobre los PVC activos.
2. Restaurar MariaDB en una instancia Galera nueva usando el procedimiento `Restore`/bootstrap del operador y las credenciales root que correspondan al respaldo. El operador advierte que las credenciales root deben coincidir con las guardadas en el respaldo.
3. Restaurar MongoDB en una instancia aislada a partir del dump completo con replay de oplog.
4. Importar las definiciones de RabbitMQ solo después de desplegar un broker aislado compatible. La recuperación del contenido de mensajes queda fuera de la política v1; el ensayo valida únicamente la topología del broker.
5. Verificar Pods/recursos listos, esquema y conteos de datos esperados, lectura/escritura de prueba y conectividad de la aplicación apuntando únicamente al entorno aislado.
6. Eliminar los recursos de ensayo solo después de guardar evidencias y confirmar que no se tocaron PVC activos.

### 4. Registro de evidencia

Por cada ciclo, registrar fecha UTC, commit de Git, versiones, nombres y tamaños de los artefactos, checksums, resultado de cada tarea, duración de respaldo/restauración, conteos antes/después y cualquier desviación. No incluir contraseñas, dumps SQL ni contenido sensible en el reporte versionado.

## Criterios de aceptación

- [ ] Existe un respaldo cifrado de MariaDB con checksum verificado; falta el respaldo de MongoDB y verificar legibilidad mediante restauración.
- [ ] Los respaldos cifrados se copian fuera del almacenamiento de la laptop y se verifica el checksum posterior a la copia. La unidad externa aún no está configurada.
- [ ] Una restauración aislada recupera MariaDB y MongoDB y pasa verificaciones de salud y conteo. Bloqueada por el umbral de 2.5 GiB de RAM libre y la falta de un ensayo de MongoDB.
- [ ] La exportación de definiciones RabbitMQ está creada; falta probar la importación. Por política, los mensajes no se respaldan.
- [x] Frecuencia semanal/manual, retención, RPO de 7 días, RTO objetivo de 8 horas y tratamiento de mensajes están definidos; falta automatizar o registrar cada ciclo.
- [ ] La clave privada age y las credenciales de recuperación tienen copia segura fuera de la laptop y del repositorio.

## Referencias técnicas

- [MariaDB Operator 26.10.2: respaldos lógicos, `Backup`/`Restore` y limitaciones Galera](https://github.com/mariadb-operator/mariadb-operator/blob/v26.10.2/docs/logical_backup.md)
- [MongoDB: `mongodump` y consistencia con oplog](https://www.mongodb.com/docs/database-tools/mongodump/)
- [MongoDB: `mongorestore` y `--oplogReplay`](https://www.mongodb.com/docs/database-tools/mongorestore/)
- [RabbitMQ: exportación e importación de definiciones](https://www.rabbitmq.com/docs/definitions)
- [RabbitMQ: respaldo/restauración de datos de nodos y mensajes](https://www.rabbitmq.com/docs/backup)
