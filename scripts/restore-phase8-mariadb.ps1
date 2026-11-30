param(
    [Parameter(Mandatory)][string]$BackupName,
    [string]$Kubeconfig = ".tools/kubeconfig",
    [string]$RestoreName = "phase8-mariadb-restore",
    [double]$MinimumFreeMemoryGiB = 2.5
)

$ErrorActionPreference = 'Stop'

function Get-FreePhysicalMemoryGiB {
    if (-not ('Phase8RestoreMemoryStatus' -as [type])) {
        Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Phase8RestoreMemoryStatus {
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
    $memory = [Phase8RestoreMemoryStatus+MEMORYSTATUSEX]::new()
    if (-not [Phase8RestoreMemoryStatus]::GlobalMemoryStatusEx($memory)) {
        throw 'Windows no permitió consultar la memoria física; se cancela antes de crear recursos.'
    }
    return [math]::Round($memory.ullAvailPhys / 1GB, 2)
}

function Invoke-Kubectl {
    param([Parameter(Mandatory)][string[]]$Arguments)
    & kubectl --kubeconfig $script:ResolvedKubeconfig @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Falló kubectl $($Arguments -join ' ')" }
}

if ($RestoreName -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' -or $RestoreName.Length -gt 40) {
    throw 'RestoreName debe ser un nombre DNS de Kubernetes de hasta 40 caracteres.'
}
if (-not (Test-Path -LiteralPath $Kubeconfig)) { throw "No se encontró kubeconfig: $Kubeconfig" }
$script:ResolvedKubeconfig = (Resolve-Path -LiteralPath $Kubeconfig).Path
$freeMemory = Get-FreePhysicalMemoryGiB
if ($freeMemory -lt $MinimumFreeMemoryGiB) {
    throw "RAM física libre: $freeMemory GiB; la restauración requiere al menos $MinimumFreeMemoryGiB GiB. No se creó ningún recurso."
}

$context = (& kubectl --kubeconfig $ResolvedKubeconfig config current-context).Trim()
if ($LASTEXITCODE -ne 0 -or $context -ne 'k3d-distributed-lab') {
    throw "El contexto debe ser k3d-distributed-lab; contexto actual: $context. No se creó ningún recurso."
}
Invoke-Kubectl -Arguments @('get', "backup/$BackupName", '-n', 'store-data') | Out-Null
Invoke-Kubectl -Arguments @('get', 'secret', 'store-mariadb-root', '-n', 'store-data') | Out-Null
& kubectl --kubeconfig $ResolvedKubeconfig get "mariadb/$RestoreName" -n store-data *> $null
if ($LASTEXITCODE -eq 0) { throw "Ya existe store-data/$RestoreName; usa otro nombre para mantener el ensayo aislado." }

$manifestDirectory = Join-Path (Get-Location) 'backups/phase-8/restore-manifests'
New-Item -ItemType Directory -Path $manifestDirectory -Force | Out-Null
$mariaManifest = @"
apiVersion: k8s.mariadb.com/v1alpha1
kind: MariaDB
metadata:
  name: $RestoreName
  namespace: store-data
  labels:
    app.kubernetes.io/managed-by: phase8-restore-script
    app.kubernetes.io/component: isolated-restore-test
spec:
  image: mariadb:11.4
  rootPasswordSecretKeyRef:
    name: store-mariadb-root
    key: password
  replicas: 1
  galera:
    enabled: false
  storage:
    size: 2Gi
    storageClassName: local-path
    pvcRetentionPolicy:
      whenDeleted: Delete
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 768Mi
  bootstrapFrom:
    backupRef:
      name: $BackupName
    restoreJob:
      resources:
        requests:
          cpu: 100m
          memory: 128Mi
        limits:
          cpu: 500m
          memory: 768Mi
"@
$restorePath = Join-Path $manifestDirectory "$RestoreName.yaml"
Set-Content -LiteralPath $restorePath -Value $mariaManifest -Encoding utf8
Invoke-Kubectl -Arguments @('apply', '-f', $restorePath) | Out-Null

try {
    Invoke-Kubectl -Arguments @('rollout', 'status', "statefulset/$RestoreName", '-n', 'store-data', '--timeout=20m') | Out-Null
    $jobName = "$RestoreName-verify"
    $validationJob = @"
apiVersion: batch/v1
kind: Job
metadata:
  name: $jobName
  namespace: store-data
  labels:
    app.kubernetes.io/managed-by: phase8-restore-script
    app.kubernetes.io/component: isolated-restore-test
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 180
  template:
    metadata:
      labels:
        app.kubernetes.io/managed-by: phase8-restore-script
    spec:
      restartPolicy: Never
      containers:
        - name: verify
          image: mariadb:11.4
          command: ["/bin/sh", "-ec"]
          args:
            - |
              count=$(mariadb --host="$RestoreName" --user=root --batch --skip-column-names --execute='SELECT COUNT(*) FROM store.products;')
              test "$count" -gt 0
              printf 'restored_product_rows=%s\n' "$count"
          env:
            - name: MYSQL_PWD
              valueFrom:
                secretKeyRef:
                  name: store-mariadb-root
                  key: password
          resources:
            requests:
              cpu: 25m
              memory: 32Mi
            limits:
              cpu: 100m
              memory: 128Mi
"@
    $validationPath = Join-Path $manifestDirectory "$jobName.yaml"
    Set-Content -LiteralPath $validationPath -Value $validationJob -Encoding utf8
    Invoke-Kubectl -Arguments @('apply', '-f', $validationPath) | Out-Null
    Invoke-Kubectl -Arguments @('wait', "job/$jobName", '-n', 'store-data', '--for=condition=Complete', '--timeout=5m') | Out-Null
    Invoke-Kubectl -Arguments @('logs', "job/$jobName", '-n', 'store-data')
    Write-Output "Restauración aislada verificada en store-data/$RestoreName. No se cambió store-mariadb ni sus PVC."
    Write-Output "Los recursos de ensayo se conservaron para inspección. Al borrarlos, Kubernetes eliminará solo el PVC de esta instancia aislada por su política de retención. Limpieza posterior: kubectl --kubeconfig `"$ResolvedKubeconfig`" delete job/$jobName mariadb/$RestoreName -n store-data"
}
catch {
    Write-Error $_
    Write-Warning "El ensayo no se limpió automáticamente. Inspecciona store-data/$RestoreName antes de eliminarlo; los recursos originales no se modificaron."
    throw
}
