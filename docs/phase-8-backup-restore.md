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
- Cada ejecución conserva el `Backup` CR y su PVC de MariaDB para habilitar la restauración aislada. Por ello, no se debe programar una ejecución periódica hasta definir retención y limpieza; cada respaldo retenido ocupa un PVC adicional de hasta 4 GiB en el clúster.
- Aún no se configuró una tarea programada. Se decidirá frecuencia y retención junto con el destino externo y los objetivos RPO/RTO, en lugar de aplicar una política arbitraria.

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

## Política por definir antes de automatizar

No se asignan valores arbitrarios a retención, frecuencia, RPO o RTO. Antes de programar respaldos, registrar:

| Decisión | Valor |
| --- | --- |
| Frecuencia de respaldo de MariaDB y MongoDB | Pendiente |
| Retención local y externa | Pendiente |
| RPO aceptable | Pendiente |
| RTO objetivo | Pendiente |
| Destino externo cifrado | Pendiente; por ahora el laboratorio no tiene bucket ni servicio remoto configurado |
| Política de mensajes RabbitMQ | Pendiente: confirmar si el proyecto necesita recuperar mensajes pendientes o solo recrear colas y bindings |

El destino externo debe estar fuera del disco de la laptop y el archivo debe cifrarse antes de almacenarlo allí. Mientras no exista ese destino, una copia local sirve para practicar restauraciones, pero no es recuperación ante pérdida del host.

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

La cuenta `store_backup` con rol MongoDB `backup` y su contraseña SOPS/age cifrada están declaradas en los manifiestos GitOps. Flux debe reconciliar esa configuración antes de ejecutar el script de respaldo. La restauración aislada automatizada cubre MariaDB; MongoDB todavía requiere una prueba de restore y RabbitMQ requiere acordar si se recuperan mensajes.

Los artefactos cifrados se guardan localmente bajo `backups/phase-8/` (ignorado por Git). No hay actualmente un destino externo: copiar esos archivos a otro medio y recuperar el host requiere guardar también una copia segura de la clave privada age. No se debe aplicar un manifiesto de restauración a los PVC activos de la aplicación.

### 3. Restauración de ensayo

1. Usar un namespace y nombres nuevos, o un clúster de ensayo desechable. Nunca probar restauración sobre los PVC activos.
2. Restaurar MariaDB en una instancia Galera nueva usando el procedimiento `Restore`/bootstrap del operador y las credenciales root que correspondan al respaldo. El operador advierte que las credenciales root deben coincidir con las guardadas en el respaldo.
3. Restaurar MongoDB en una instancia aislada a partir del dump completo con replay de oplog.
4. Importar las definiciones de RabbitMQ solo después de desplegar un broker aislado compatible. La recuperación del contenido de mensajes queda fuera de esta prueba hasta que se decida que es un requisito.
5. Verificar Pods/recursos listos, esquema y conteos de datos esperados, lectura/escritura de prueba y conectividad de la aplicación apuntando únicamente al entorno aislado.
6. Eliminar los recursos de ensayo solo después de guardar evidencias y confirmar que no se tocaron PVC activos.

### 4. Registro de evidencia

Por cada ciclo, registrar fecha UTC, commit de Git, versiones, nombres y tamaños de los artefactos, checksums, resultado de cada tarea, duración de respaldo/restauración, conteos antes/después y cualquier desviación. No incluir contraseñas, dumps SQL ni contenido sensible en el reporte versionado.

## Criterios de aceptación

- [ ] Existe un respaldo cifrado de MariaDB con checksum verificado; falta el respaldo de MongoDB y verificar legibilidad mediante restauración.
- [ ] Los respaldos cifrados están copiados fuera del almacenamiento de la laptop, una vez configurado el destino externo.
- [ ] Una restauración de ensayo aislada recupera los datos y pasa las verificaciones de salud y conteo. Bloqueada por el umbral de 2.5 GiB de RAM libre.
- [ ] La exportación de definiciones RabbitMQ está creada; falta probar la importación. El archivo no contiene mensajes.
- [ ] Se documentan frecuencia, retención, RPO y RTO acordados. Siguen pendientes; no se ha creado una programación automática.
- [ ] La clave privada age y las credenciales de recuperación tienen copia segura fuera del repositorio.

## Referencias técnicas

- [MariaDB Operator 26.10.2: respaldos lógicos, `Backup`/`Restore` y limitaciones Galera](https://github.com/mariadb-operator/mariadb-operator/blob/v26.10.2/docs/logical_backup.md)
- [MongoDB: `mongodump` y consistencia con oplog](https://www.mongodb.com/docs/database-tools/mongodump/)
- [MongoDB: `mongorestore` y `--oplogReplay`](https://www.mongodb.com/docs/database-tools/mongorestore/)
- [RabbitMQ: exportación e importación de definiciones](https://www.rabbitmq.com/docs/definitions)
- [RabbitMQ: respaldo/restauración de datos de nodos y mensajes](https://www.rabbitmq.com/docs/backup)

