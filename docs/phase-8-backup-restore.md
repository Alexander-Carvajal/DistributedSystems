# Fase 8: plan de respaldo y restauración del laboratorio K3s

## Estado

El flujo ejecutable está preparado, pero **todavía no se ha creado ni restaurado un respaldo del clúster K3s**. El 28 de noviembre de 2026 había 1.35 GiB de RAM física libre; el respaldo exige al menos 1.5 GiB y el ensayo de restauración 2.5 GiB. Los scripts abortan antes de crear recursos si falta el margen. La restauración no se considera terminada hasta verificarla con datos restaurados.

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

`backup-phase8.ps1` crea respaldos lógicos MariaDB y MongoDB, exporta definiciones RabbitMQ, cifra los artefactos con el destinatario age de `.sops.yaml` y calcula SHA-256. Conserva el `Backup` CR y PVC lógico de MariaDB para poder probar `bootstrapFrom.backupRef` en el mismo clúster; el PVC temporal de MongoDB se elimina después de copiar el dump cifrado.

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

- [ ] Existe al menos un respaldo legible de MariaDB y MongoDB con checksum verificado.
- [ ] Los respaldos cifrados están copiados fuera del almacenamiento de la laptop, una vez configurado el destino externo.
- [ ] Una restauración de ensayo aislada recupera los datos y pasa las verificaciones de salud y conteo.
- [ ] La exportación/importación de definiciones RabbitMQ está validada y el reporte deja claro si se recuperaron mensajes.
- [ ] Se documentan frecuencia, retención, RPO y RTO acordados.
- [ ] La clave privada age y las credenciales de recuperación tienen copia segura fuera del repositorio.

## Referencias técnicas

- [MariaDB Operator 26.10.2: respaldos lógicos, `Backup`/`Restore` y limitaciones Galera](https://github.com/mariadb-operator/mariadb-operator/blob/v26.10.2/docs/logical_backup.md)
- [MongoDB: `mongodump` y consistencia con oplog](https://www.mongodb.com/docs/database-tools/mongodump/)
- [MongoDB: `mongorestore` y `--oplogReplay`](https://www.mongodb.com/docs/database-tools/mongorestore/)
- [RabbitMQ: exportación e importación de definiciones](https://www.rabbitmq.com/docs/definitions)
- [RabbitMQ: respaldo/restauración de datos de nodos y mensajes](https://www.rabbitmq.com/docs/backup)
