param(
    [string]$Kubeconfig = ".tools/kubeconfig",
    [string]$EnvironmentFile = ".env"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $Kubeconfig)) {
    throw "No se encontró el kubeconfig: $Kubeconfig"
}
if (-not (Test-Path -LiteralPath $EnvironmentFile)) {
    throw "No se encontró el archivo de entorno: $EnvironmentFile"
}

$values = @{}
foreach ($line in Get-Content -LiteralPath $EnvironmentFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
        $value = $matches[2].Trim()
        if ($value.Length -ge 2 -and $value[0] -eq $value[-1] -and $value[0] -in @("'", '"')) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $values[$matches[1]] = $value
    }
}

if (-not $values.ContainsKey("GRAFANA_ADMIN_PASSWORD") -or $values.GRAFANA_ADMIN_PASSWORD.Length -lt 16) {
    throw "Define GRAFANA_ADMIN_PASSWORD con al menos 16 caracteres en $EnvironmentFile"
}
if (-not $values.ContainsKey("GRAFANA_ALERT_WEBHOOK_URL") -or -not $values.ContainsKey("GRAFANA_ALERT_WEBHOOK_TOKEN")) {
    throw "Define GRAFANA_ALERT_WEBHOOK_URL y GRAFANA_ALERT_WEBHOOK_TOKEN en $EnvironmentFile"
}
if ($values.GRAFANA_ALERT_WEBHOOK_TOKEN.Length -lt 16) {
    throw "Define GRAFANA_ALERT_WEBHOOK_TOKEN con al menos 16 caracteres en $EnvironmentFile"
}
$webhookUri = $null
if (-not [Uri]::TryCreate($values.GRAFANA_ALERT_WEBHOOK_URL, [UriKind]::Absolute, [ref]$webhookUri) -or $webhookUri.Scheme -ne "https") {
    throw "GRAFANA_ALERT_WEBHOOK_URL debe ser una URL HTTPS absoluta"
}
if ($webhookUri.DnsSafeHost -eq "alerts.example.invalid" -or $values.GRAFANA_ALERT_WEBHOOK_TOKEN -eq "change-this-webhook-token") {
    throw "Reemplaza los valores de ejemplo del webhook antes de provisionar las alertas"
}

$env:KUBECONFIG = (Resolve-Path -LiteralPath $Kubeconfig).Path
$namespace = & kubectl create namespace observability --dry-run=client -o yaml
if ($LASTEXITCODE -ne 0) { throw "No se pudo generar el namespace observability" }
$namespace | & kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "No se pudo preparar el namespace observability" }

$grafanaPasswordBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($values.GRAFANA_ADMIN_PASSWORD))
$secret = @"
apiVersion: v1
kind: Secret
metadata:
  name: grafana-credentials
  namespace: observability
type: Opaque
data:
  admin-password: $grafanaPasswordBase64
"@
$secret | & kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "No se pudo aplicar el secreto de Grafana" }

Write-Output "Secreto grafana-credentials aplicado en observability."

$webhookUrlBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($values.GRAFANA_ALERT_WEBHOOK_URL))
$webhookTokenBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($values.GRAFANA_ALERT_WEBHOOK_TOKEN))
$webhookSecret = @"
apiVersion: v1
kind: Secret
metadata:
  name: grafana-alerting-webhook
  namespace: observability
type: Opaque
data:
  webhook-url: $webhookUrlBase64
  webhook-token: $webhookTokenBase64
"@
$webhookSecret | & kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "No se pudo aplicar el secreto del webhook de alertas" }

Write-Output "Secreto grafana-alerting-webhook aplicado en observability."
