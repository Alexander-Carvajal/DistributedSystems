param(
    [string]$ClusterName = 'distributed-lab',
    [string]$Kubeconfig = ''
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$nodeContainer = "k3d-$ClusterName-server-0"
$policyPath = Join-Path $repoRoot 'infra/k3d/audit-policy.yaml'
$auditConfigPath = Join-Path $repoRoot 'infra/k3d/k3s-audit.yaml'

foreach ($path in @($policyPath, $auditConfigPath)) {
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Required audit configuration file not found: $path"
    }
}

$containerState = & docker inspect --format '{{.State.Running}}' $nodeContainer
if ($LASTEXITCODE -ne 0 -or $containerState.Trim() -ne 'true') {
    throw "The k3d server container is not running: $nodeContainer"
}

& docker exec $nodeContainer mkdir -p `
    /etc/rancher/k3s/config.yaml.d `
    /var/lib/rancher/k3s/server/logs
if ($LASTEXITCODE -ne 0) {
    throw 'Could not prepare the K3s audit directories.'
}

& docker exec $nodeContainer chmod 700 /var/lib/rancher/k3s/server/logs
if ($LASTEXITCODE -ne 0) {
    throw 'Could not restrict permissions on the audit log directory.'
}

& docker cp $policyPath "${nodeContainer}:/var/lib/rancher/k3s/server/audit.yaml"
if ($LASTEXITCODE -ne 0) {
    throw 'Could not copy the K3s audit policy into the server node.'
}

& docker cp $auditConfigPath "${nodeContainer}:/etc/rancher/k3s/config.yaml.d/99-audit.yaml"
if ($LASTEXITCODE -ne 0) {
    throw 'Could not install the K3s audit configuration drop-in.'
}

& docker exec $nodeContainer chmod 600 `
    /var/lib/rancher/k3s/server/audit.yaml `
    /etc/rancher/k3s/config.yaml.d/99-audit.yaml
if ($LASTEXITCODE -ne 0) {
    throw 'Could not restrict permissions on the K3s audit configuration files.'
}

Write-Output 'Restarting the single K3s server node to load audit settings.'
& docker restart $nodeContainer | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw 'Could not restart the k3d server container.'
}

if (-not [string]::IsNullOrWhiteSpace($Kubeconfig)) {
    if (-not (Test-Path -LiteralPath $Kubeconfig)) {
        throw "Kubeconfig not found: $Kubeconfig"
    }
    $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $Kubeconfig).Path)
}
elseif (-not $env:KUBECONFIG) {
    $repoKubeconfig = Join-Path $repoRoot '.tools/kubeconfig'
    $k3dKubeconfig = Join-Path $env:USERPROFILE '.config/k3d/kubeconfig-distributed-lab.yaml'
    if (Test-Path -LiteralPath $repoKubeconfig) {
        $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $repoKubeconfig).Path)
    }
    elseif (Test-Path -LiteralPath $k3dKubeconfig) {
        $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $k3dKubeconfig).Path)
    }
    else {
        throw 'No kubeconfig found. Pass -Kubeconfig or set KUBECONFIG to verify recovery.'
    }
}
else {
    $kubectlArgs = @()
}

$deadline = [DateTime]::UtcNow.AddMinutes(5)
$apiReady = $false
do {
    $readyz = & kubectl @kubectlArgs get --raw=/readyz 2>&1
    if ($LASTEXITCODE -eq 0 -and ($readyz -join "`n") -match 'ok') {
        $apiReady = $true
        break
    }
    Start-Sleep -Seconds 5
} while ([DateTime]::UtcNow -lt $deadline)

if (-not $apiReady) {
    $detail = ($readyz -join "`n").Trim()
    throw "Kubernetes API did not become ready after restarting K3s. $detail"
}

$node = & kubectl @kubectlArgs get node "k3d-$ClusterName-server-0" -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) {
    throw 'The Kubernetes API is ready but the k3d node could not be queried.'
}
$nodeReady = $node.status.conditions | Where-Object { $_.type -eq 'Ready' } | Select-Object -First 1
if ($nodeReady.status -ne 'True') {
    throw 'The Kubernetes API is ready but the k3d server node is not Ready.'
}

$startupLogs = & docker logs $nodeContainer 2>&1
if ($LASTEXITCODE -ne 0 -or ($startupLogs -join "`n") -notmatch 'audit-policy-file=/var/lib/rancher/k3s/server/audit.yaml') {
    throw 'K3s restarted but its startup log did not confirm the audit policy argument.'
}

& kubectl @kubectlArgs get nodes -o name | Out-Null
$auditLogSize = & docker exec $nodeContainer sh -c 'test -s /var/lib/rancher/k3s/server/logs/audit.log && wc -c < /var/lib/rancher/k3s/server/logs/audit.log'
if ($LASTEXITCODE -ne 0) {
    throw 'K3s restarted but the audit log has not been created yet.'
}

Write-Output "K3s API auditing is active; node Ready and audit log contains $($auditLogSize.Trim()) bytes."

