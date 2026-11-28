param(
    [string]$Kubeconfig = ".tools/kubeconfig",
    [string]$BackupRoot = "backups/phase-8",
    [double]$MinimumFreeMemoryGiB = 2.5,
    [double]$MinimumFreeDiskGiB = 10,
    [switch]$SkipMongo
)

$ErrorActionPreference = 'Stop'

function Get-FreePhysicalMemoryGiB {
    if (-not ('Phase8MemoryStatus' -as [type])) {
        Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Phase8MemoryStatus {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public class MEMORYSTATUSEX {
        public uint dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    public static extern bool GlobalMemoryStatusEx([In, Out] MEMORYSTATUSEX status);
}
"@
    }
    $memory = [Phase8MemoryStatus+MEMORYSTATUSEX]::new()
    if (-not [Phase8MemoryStatus]::GlobalMemoryStatusEx($memory)) {
        throw 'Windows no permitió consultar la memoria física; se cancela antes de crear recursos.'
    }
    return [math]::Round($memory.ullAvailPhys / 1GB, 2)
}

function Invoke-Kubectl {
    param([Parameter(Mandatory)][string[]]$Arguments)
    & kubectl --kubeconfig $script:ResolvedKubeconfig @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Falló kubectl $($Arguments -join ' ')" }
}

function Protect-BackupFile {
    param([Parameter(Mandatory)][string]$Path)
    $encryptedPath = "$Path.age"
    & age -r $script:AgeRecipient -o $encryptedPath $Path
    if ($LASTEXITCODE -ne 0) { throw "No se pudo cifrar el respaldo: $Path" }
    Remove-Item -LiteralPath $Path -Force
    return $encryptedPath
}

if (-not (Test-Path -LiteralPath $Kubeconfig)) { throw "No se encontró kubeconfig: $Kubeconfig" }
$script:ResolvedKubeconfig = (Resolve-Path -LiteralPath $Kubeconfig).Path
$freeMemory = Get-FreePhysicalMemoryGiB
if ($freeMemory -lt $MinimumFreeMemoryGiB) {
    throw "RAM física libre: $freeMemory GiB; se requieren al menos $MinimumFreeMemoryGiB GiB. No se creó ningún recurso."
}
$systemDrive = [System.IO.DriveInfo]::new($env:SystemDrive + '\')
$freeDiskGiB = [math]::Round($systemDrive.AvailableFreeSpace / 1GB, 2)
if ($freeDiskGiB -lt $MinimumFreeDiskGiB) {
    throw "Espacio libre en $env:SystemDrive`: $freeDiskGiB GiB; se requieren al menos $MinimumFreeDiskGiB GiB. No se creó ningún recurso."
}

$ageCommand = Get-Command age -ErrorAction SilentlyContinue
if (-not $ageCommand) { throw 'No se encontró age.exe; no se guardarán respaldos con datos en claro.' }
$tarCommand = Get-Command tar -ErrorAction SilentlyContinue
if (-not $tarCommand) { throw 'No se encontró tar.exe; se cancela antes de crear recursos de respaldo.' }
$sopsConfig = Join-Path (Get-Location) '.sops.yaml'
if (-not (Test-Path -LiteralPath $sopsConfig)) { throw 'No se encontró .sops.yaml para obtener el destinatario age del repositorio.' }
$recipientMatch = Select-String -LiteralPath $sopsConfig -Pattern '^\s+age:\s*(age1[0-9a-z]+)\s*$' | Select-Object -First 1
if (-not $recipientMatch) { throw 'No se pudo leer el destinatario age desde .sops.yaml.' }
$script:AgeRecipient = $recipientMatch.Matches[0].Groups[1].Value

$timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ').ToLowerInvariant()
$backupName = "phase8-$timestamp"
$dataVolumeName = "$backupName-mariadb-data"
$mongoVolumeName = "$backupName-mongo-data"
$mongoRunnerName = "$backupName-mongo"
$mariaReaderName = "$backupName-mariadb-reader"
$queuePodName = 'store-queue-server-0'
$resolvedRoot = Join-Path (Get-Location) $BackupRoot
$runDirectory = Join-Path $resolvedRoot $backupName
$stageDirectory = Join-Path $runDirectory 'stage'
New-Item -ItemType Directory -Path $stageDirectory -Force | Out-Null

$createdResources = [System.Collections.Generic.List[string]]::new()
try {
    $context = (& kubectl --kubeconfig $ResolvedKubeconfig config current-context).Trim()
    if ($LASTEXITCODE -ne 0 -or $context -ne 'k3d-distributed-lab') {
        throw "El contexto debe ser k3d-distributed-lab; contexto actual: $context. No se creó ningún recurso."
    }
    Invoke-Kubectl -Arguments @('get', 'crd', 'backups.k8s.mariadb.com') | Out-Null
    Invoke-Kubectl -Arguments @('get', 'secret', 'store-mongodb-backup-user', '-n', 'store-data') | Out-Null
    $nodeState = (Invoke-Kubectl -Arguments @('get', 'nodes', '-o', "jsonpath={.items[0].status.conditions[?(@.type=='Ready')].status}")).Trim()
    if ($nodeState -ne 'True') { throw 'El nodo K3s no está Ready; no se inician respaldos.' }

    $mariaReady = (Invoke-Kubectl -Arguments @('get', 'mariadb', 'store-mariadb', '-n', 'store-data', '-o', "jsonpath={.status.conditions[?(@.type=='Ready')].status}")).Trim()
    if ($mariaReady -ne 'True') { throw 'store-mariadb no está Ready; no se inicia el respaldo.' }
    $mongoPhase = (Invoke-Kubectl -Arguments @('get', 'mongodbcommunity', 'store-mongodb', '-n', 'store-data', '-o', 'jsonpath={.status.phase}')).Trim()
    if ($mongoPhase -ne 'Running') { throw "store-mongodb no está Running (estado: $mongoPhase)." }
    $rabbitReady = (Invoke-Kubectl -Arguments @('get', 'rabbitmqcluster', 'store-queue', '-n', 'store-queue', '-o', "jsonpath={.status.conditions[?(@.type=='AllReplicasReady')].status}")).Trim()
    if ($rabbitReady -ne 'True') { throw 'store-queue no tiene todas sus réplicas Ready.' }

    $manifestDirectory = Join-Path $runDirectory 'manifests'
    New-Item -ItemType Directory -Path $manifestDirectory -Force | Out-Null

    $mariaPvc = @"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $dataVolumeName
  namespace: store-data
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: local-path
  resources:
    requests:
      storage: 4Gi
"@
    $mariaBackup = @"
apiVersion: k8s.mariadb.com/v1alpha1
kind: Backup
metadata:
  name: $backupName
  namespace: store-data
spec:
  mariaDbRef:
    name: store-mariadb
  compression: gzip
  storage:
    volume:
      persistentVolumeClaim:
        claimName: $dataVolumeName
"@
    $mariaPvcPath = Join-Path $manifestDirectory 'mariadb-backup-pvc.yaml'
    $mariaBackupPath = Join-Path $manifestDirectory 'mariadb-backup.yaml'
    Set-Content -LiteralPath $mariaPvcPath -Value $mariaPvc -Encoding utf8
    Set-Content -LiteralPath $mariaBackupPath -Value $mariaBackup -Encoding utf8
    Invoke-Kubectl -Arguments @('apply', '-f', $mariaPvcPath) | Out-Null
    $createdResources.Add("pvc/$dataVolumeName -n store-data")
    Invoke-Kubectl -Arguments @('apply', '-f', $mariaBackupPath) | Out-Null
    $createdResources.Add("backup/$backupName -n store-data")
    Invoke-Kubectl -Arguments @('wait', "backup/$backupName", '-n', 'store-data', '--for=condition=Complete', '--timeout=20m') | Out-Null

    $mariaReader = @"
apiVersion: v1
kind: Pod
metadata:
  name: $mariaReaderName
  namespace: store-data
spec:
  restartPolicy: Never
  containers:
    - name: reader
      image: busybox:1.36
      command: ["/bin/sh", "-ec", "sleep 3600"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          cpu: 100m
          memory: 64Mi
      volumeMounts:
        - name: backup
          mountPath: /backup
          readOnly: true
  volumes:
    - name: backup
      persistentVolumeClaim:
        claimName: $dataVolumeName
"@
    $mariaReaderPath = Join-Path $manifestDirectory 'mariadb-backup-reader.yaml'
    Set-Content -LiteralPath $mariaReaderPath -Value $mariaReader -Encoding utf8
    Invoke-Kubectl -Arguments @('apply', '-f', $mariaReaderPath) | Out-Null
    $createdResources.Add("pod/$mariaReaderName -n store-data")
    Invoke-Kubectl -Arguments @('wait', "pod/$mariaReaderName", '-n', 'store-data', '--for=condition=Ready', '--timeout=5m') | Out-Null
    $mariaStage = Join-Path $stageDirectory 'mariadb'
    New-Item -ItemType Directory -Path $mariaStage -Force | Out-Null
    # MariaDB backup filenames may contain ':' from Linux timestamps, which is
    # not valid in Windows filenames. Package the PVC contents under a stable
    # name inside the pod before copying it to the Windows host.
    Invoke-Kubectl -Arguments @('exec', '-n', 'store-data', $mariaReaderName, '--', 'tar', '-czf', '/tmp/mariadb-backup.tar.gz', '-C', '/backup', '.') | Out-Null
    $mariaTar = Join-Path $runDirectory 'mariadb-backup.tar.gz'
    $mariaTarRelative = [System.IO.Path]::GetRelativePath((Get-Location).Path, $mariaTar)
    Invoke-Kubectl -Arguments @('cp', '-n', 'store-data', "${mariaReaderName}:/tmp/mariadb-backup.tar.gz", $mariaTarRelative) | Out-Null
    tar -xzf $mariaTar -C $mariaStage
    if ($LASTEXITCODE -ne 0 -or -not (Get-ChildItem -LiteralPath $mariaStage -File -Recurse)) { throw 'No se pudo extraer o validar el respaldo MariaDB copiado.' }
    Remove-Item -LiteralPath $mariaTar -Force
    Invoke-Kubectl -Arguments @('delete', 'pod', $mariaReaderName, '-n', 'store-data', '--wait=true') | Out-Null
    $createdResources.Remove("pod/$mariaReaderName -n store-data") | Out-Null
    $mariaArchive = Join-Path $runDirectory 'mariadb-backup.zip'
    Compress-Archive -Path (Join-Path $mariaStage '*') -DestinationPath $mariaArchive -CompressionLevel Optimal
    $mariaEncrypted = Protect-BackupFile -Path $mariaArchive

    $mongoEncrypted = $null
    if (-not $SkipMongo) {
    $mongoPvc = @"
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $mongoVolumeName
  namespace: store-data
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: local-path
  resources:
    requests:
      storage: 4Gi
"@
    $mongoPvcPath = Join-Path $manifestDirectory 'mongodb-backup-pvc.yaml'
    Set-Content -LiteralPath $mongoPvcPath -Value $mongoPvc -Encoding utf8
    Invoke-Kubectl -Arguments @('apply', '-f', $mongoPvcPath) | Out-Null
    $createdResources.Add("pvc/$mongoVolumeName -n store-data")

    $mongoUri = (Invoke-Kubectl -Arguments @('get', 'mongodbcommunity', 'store-mongodb', '-n', 'store-data', '-o', 'jsonpath={.status.mongoUri}')).Trim()
    $mongoPod = @"
apiVersion: v1
kind: Pod
metadata:
  name: $mongoRunnerName
  namespace: store-data
spec:
  restartPolicy: Never
  containers:
    - name: mongodump
      image: mongo:8.0.0
      command: ["/bin/sh", "-ec"]
      args:
        - >-
          mongodump --uri="$MONGO_URI" --username=store_backup --password="$MONGO_PASSWORD"
          --authenticationDatabase=admin --oplog --gzip --archive=/backup/mongodb.archive.gz;
          touch /backup/.complete; sleep 3600
      env:
        - name: MONGO_URI
          value: "$mongoUri"
        - name: MONGO_PASSWORD
          valueFrom:
            secretKeyRef:
              name: store-mongodb-backup-user
              key: password
      resources:
        requests:
          cpu: 100m
          memory: 128Mi
        limits:
          cpu: 500m
          memory: 512Mi
      volumeMounts:
        - name: backup
          mountPath: /backup
  volumes:
    - name: backup
      persistentVolumeClaim:
        claimName: $mongoVolumeName
"@
    $mongoPodPath = Join-Path $manifestDirectory 'mongodb-backup-pod.yaml'
    Set-Content -LiteralPath $mongoPodPath -Value $mongoPod -Encoding utf8
    Invoke-Kubectl -Arguments @('apply', '-f', $mongoPodPath) | Out-Null
    $createdResources.Add("pod/$mongoRunnerName -n store-data")
    Invoke-Kubectl -Arguments @('wait', "pod/$mongoRunnerName", '-n', 'store-data', '--for=condition=Ready', '--timeout=10m') | Out-Null
    $mongoDone = $false
    for ($attempt = 0; $attempt -lt 120; $attempt++) {
        & kubectl --kubeconfig $ResolvedKubeconfig exec -n store-data $mongoRunnerName -- test -f /backup/.complete 2>$null
        if ($LASTEXITCODE -eq 0) { $mongoDone = $true; break }
        Start-Sleep -Seconds 5
        $phase = (Invoke-Kubectl -Arguments @('get', 'pod', $mongoRunnerName, '-n', 'store-data', '-o', 'jsonpath={.status.phase}')).Trim()
        if ($phase -in @('Failed', 'Succeeded')) { break }
    }
    if (-not $mongoDone) {
        Invoke-Kubectl -Arguments @('logs', $mongoRunnerName, '-n', 'store-data')
        throw 'mongodump no terminó correctamente; conserva los recursos para investigar el error.'
    }
    $mongoArchive = Join-Path $runDirectory 'mongodb.archive.gz'
    $mongoArchiveRelative = [System.IO.Path]::GetRelativePath((Get-Location).Path, $mongoArchive)
    Invoke-Kubectl -Arguments @('cp', '-n', 'store-data', "${mongoRunnerName}:/backup/mongodb.archive.gz", $mongoArchiveRelative) | Out-Null
    Invoke-Kubectl -Arguments @('delete', 'pod', $mongoRunnerName, '-n', 'store-data', '--wait=true') | Out-Null
    $createdResources.Remove("pod/$mongoRunnerName -n store-data") | Out-Null
    $mongoEncrypted = Protect-BackupFile -Path $mongoArchive
    Invoke-Kubectl -Arguments @('delete', 'pvc', $mongoVolumeName, '-n', 'store-data', '--wait=true') | Out-Null
    $createdResources.Remove("pvc/$mongoVolumeName -n store-data") | Out-Null
    }

    # /tmp is read-only in this hardened broker pod; use its writable data volume.
    $rabbitTemporaryPath = "/var/lib/rabbitmq/$backupName-definitions.json"
    $rabbitArchive = Join-Path $runDirectory 'rabbitmq-definitions.json'
    try {
        Invoke-Kubectl -Arguments @('exec', '-n', 'store-queue', $queuePodName, '--', 'rabbitmqctl', 'export_definitions', $rabbitTemporaryPath) | Out-Null
        Invoke-Kubectl -Arguments @('cp', '-n', 'store-queue', "${queuePodName}:$rabbitTemporaryPath", $rabbitArchive) | Out-Null
    }
    finally {
        & kubectl --kubeconfig $ResolvedKubeconfig exec -n store-queue $queuePodName -- rm -f $rabbitTemporaryPath 2>$null | Out-Null
    }
    $rabbitEncrypted = Protect-BackupFile -Path $rabbitArchive

    $files = @($mariaEncrypted, $rabbitEncrypted)
    if ($mongoEncrypted) { $files += $mongoEncrypted }
    $manifest = [ordered]@{
        createdAtUtc = [DateTime]::UtcNow.ToString('o')
        clusterContext = (& kubectl --kubeconfig $ResolvedKubeconfig config current-context).Trim()
        mariadbBackup = $backupName
        mariadbBackupPvc = $dataVolumeName
        mongodbBackupPvc = if ($mongoEncrypted) { $mongoVolumeName } else { $null }
        skippedComponents = if ($SkipMongo) { @('mongodb') } else { @() }
        artifacts = @($files | ForEach-Object {
            $file = Get-Item -LiteralPath $_
            [ordered]@{ name = $file.Name; bytes = $file.Length; sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash }
        })
        rabbitmqDefinitionsOnly = $true
        rabbitmqMessagesIncluded = $false
    }
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $runDirectory 'manifest.json') -Encoding utf8
    Remove-Item -LiteralPath $stageDirectory -Recurse -Force
    Write-Output "Respaldo cifrado listo: $runDirectory"
    Write-Output "MariaDB Backup CR/PVC retenidos para el ensayo de restauración: store-data/$backupName y store-data/$dataVolumeName"
    if ($SkipMongo) { Write-Warning 'MongoDB se omitió por solicitud; el manifiesto registra el componente pendiente.' }
    Write-Output 'Los artefactos RabbitMQ contienen definiciones, no mensajes. Los respaldos cifrados siguen solo en este disco.'
}
catch {
    Write-Error $_
    if ($createdResources.Count -gt 0) {
        Write-Warning "No se borraron recursos de respaldo para evitar perder evidencia: $($createdResources -join '; ')"
    }
    throw
}

