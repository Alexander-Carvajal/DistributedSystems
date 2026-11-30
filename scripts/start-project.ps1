[CmdletBinding()]
param(
    [switch]$NoBuild
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$labComposeFile = Join-Path $repoRoot 'resilience-lab\docker-compose.yml'
$prepareScript = Join-Path $PSScriptRoot 'prepare-local.ps1'
$envFile = Join-Path $repoRoot '.env'
$mongoKeyFile = Join-Path $repoRoot 'secrets\mongodb-keyfile'

function Invoke-ComposeWithRetry {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ComposeArguments,
        [int]$Attempts = 3
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        & docker compose @ComposeArguments
        if ($LASTEXITCODE -eq 0) { return }

        if ($attempt -lt $Attempts) {
            Write-Warning "Compose no terminó correctamente (intento $attempt de $Attempts). Reintentando en 5 segundos..."
            Start-Sleep -Seconds 5
        }
    }

    throw "Docker Compose falló después de $Attempts intentos. Revisa los logs con docker compose logs."
}

function Get-ComposeRows {
    param([string[]]$ComposePrefix = @())

    $dockerArguments = @('compose') + $ComposePrefix + @('ps', '--all', '--format', 'json')
    $output = & docker @dockerArguments
    if ($LASTEXITCODE -ne 0) {
        throw 'No se pudo consultar el estado de los contenedores de Compose.'
    }

    $lines = @($output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    if ($lines.Count -eq 0) { return @() }

    $joined = $lines -join [Environment]::NewLine
    if ($joined.TrimStart().StartsWith('[')) {
        return @(ConvertFrom-Json -InputObject $joined)
    }

    $rows = foreach ($line in $lines) {
        ConvertFrom-Json -InputObject $line
    }
    return @($rows)
}

function Wait-ComposeProject {
    param(
        [string[]]$ComposePrefix = @(),
        [string[]]$RequiredServices,
        [string[]]$HealthServices = @(),
        [string[]]$CompletedJobs = @(),
        [int]$TimeoutSeconds = 360,
        [string]$Description = 'Compose'
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $startedAt = Get-Date
    $lastMessage = ''
    $repairAttempted = $false

    do {
        $rows = @(Get-ComposeRows -ComposePrefix $ComposePrefix)
        $byService = @{}
        foreach ($row in $rows) {
            $byService[[string]$row.Service] = $row
        }

        $pending = [System.Collections.Generic.List[string]]::new()
        foreach ($service in $RequiredServices) {
            if (-not $byService.ContainsKey($service)) {
                $pending.Add("${service}: aún no creado")
                continue
            }

            $row = $byService[$service]
            if ([string]$row.State -ne 'running') {
                $pending.Add("${service}: $($row.State)")
                continue
            }

            if (($HealthServices -contains $service) -and [string]$row.Health -ne 'healthy') {
                $health = if ($row.Health) { [string]$row.Health } else { 'sin healthcheck' }
                $pending.Add("${service}: $health")
            }
        }

        foreach ($job in $CompletedJobs) {
            if (-not $byService.ContainsKey($job)) {
                $pending.Add("${job}: aún no creado")
                continue
            }

            $row = $byService[$job]
            if ([string]$row.State -ne 'exited' -or [int]$row.ExitCode -ne 0) {
                $pending.Add("${job}: $($row.State), código $($row.ExitCode)")
            }
        }

        if ($pending.Count -eq 0) { return }

        $message = $pending -join '; '
        if ($message -ne $lastMessage) {
            Write-Host "Esperando a que $Description esté listo: $message"
            $lastMessage = $message
        }

        if (-not $repairAttempted -and ((Get-Date) - $startedAt).TotalSeconds -ge 20 -and
            ($message -match ': created|aún no creado|: exited')) {
            Write-Warning "Algunos contenedores siguen sin arrancar. Reintentando docker compose up -d una vez para $Description..."
            $repairArguments = @('compose') + $ComposePrefix + @('up', '-d')
            & docker @repairArguments
            if ($LASTEXITCODE -ne 0) {
                Write-Warning 'Compose reportó otro error durante el reintento; se seguirá esperando y se mostrarán los servicios pendientes.'
            }
            $repairAttempted = $true
        }

        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)

    throw "Tiempo de espera agotado para $Description. Pendiente: $lastMessage"
}

Push-Location $repoRoot
try {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'No se encontró Docker CLI. Instala o inicia Docker Desktop y vuelve a ejecutar este script.'
    }

    & docker info --format '{{.ServerVersion}}' *> $null
    if ($LASTEXITCODE -ne 0) {
        throw 'Docker Engine no está disponible. Inicia Docker Desktop, espera a que quede listo y vuelve a ejecutar el script.'
    }

    $volumeNames = @(& docker volume ls --format '{{.Name}}')
    if ($LASTEXITCODE -ne 0) { throw 'No se pudieron revisar los volúmenes persistentes de Docker.' }
    $dataVolumes = @($volumeNames | Where-Object {
        $_ -match '^distributed-three-tier_(galera[123]-data|mongodb(-data|2-data|3-data)|redis-(primary|replica|sentinel[123])-data)$'
    })
    $mongoVolumes = @($dataVolumes | Where-Object { $_ -match '^distributed-three-tier_mongodb(-data|2-data|3-data)$' })
    $missingEnv = -not (Test-Path -LiteralPath $envFile)
    $missingMongoKey = -not (Test-Path -LiteralPath $mongoKeyFile)

    if ($dataVolumes.Count -gt 0 -and $missingEnv) {
        throw 'Hay datos persistentes, pero falta .env. Restaura el .env que se usó para inicializar las bases antes de arrancar; no generaré credenciales nuevas.'
    }
    if ($mongoVolumes.Count -gt 0 -and $missingMongoKey) {
        throw 'Hay datos de MongoDB, pero falta secrets/mongodb-keyfile. Restaura el keyfile original antes de arrancar el replica set.'
    }
    if ($dataVolumes.Count -gt 0 -and -not $missingEnv) {
        $placeholderKeys = @(Get-Content -LiteralPath $envFile | Where-Object {
            $_ -match '^(MARIADB_ROOT_PASSWORD|MARIADB_BACKUP_PASSWORD|CATALOG_DB_PASSWORD|MONGO_ROOT_PASSWORD|MONGO_APP_PASSWORD|REDIS_PASSWORD)=.*(change-this-|replace-me)'
        } | ForEach-Object { ($_ -split '=', 2)[0] })
        if ($placeholderKeys.Count -gt 0) {
            throw "Hay volúmenes con datos y .env conserva contraseñas de ejemplo para: $($placeholderKeys -join ', '). Restaura las credenciales usadas originalmente antes de arrancar."
        }
    }

    if ($missingEnv -or $missingMongoKey) {
        & $prepareScript
    } else {
        Write-Host 'Reutilizando .env y keyfile de MongoDB existentes.'
    }

    Write-Host 'Iniciando la pila principal...'
    $mainArguments = @('up', '-d')
    if (-not $NoBuild) { $mainArguments += '--build' }
    Invoke-ComposeWithRetry -ComposeArguments $mainArguments

    $mainServices = @(
        'presentation-lb-master', 'presentation-lb-backup', 'presentation-entry',
        'presentation-keepalived-master', 'presentation-keepalived-backup',
        'web1', 'web2', 'web3',
        'application-lb-master', 'application-lb-backup',
        'application-keepalived-master', 'application-keepalived-backup',
        'app1', 'app2', 'app3', 'database-proxy',
        'galera1', 'galera2', 'galera3',
        'mongodb1', 'mongodb2', 'mongodb3',
        'redis-primary', 'redis-replica', 'redis-sentinel1', 'redis-sentinel2', 'redis-sentinel3',
        'nagios'
    )
    $mainHealthServices = @(
        'galera1', 'galera2', 'galera3',
        'mongodb1', 'mongodb2', 'mongodb3',
        'redis-primary', 'redis-replica', 'redis-sentinel1', 'redis-sentinel2', 'redis-sentinel3'
    )
    Wait-ComposeProject -RequiredServices $mainServices -HealthServices $mainHealthServices `
        -CompletedJobs @('mongo-init', 'catalog-init') -TimeoutSeconds 360 -Description 'la pila principal'

    try {
        $health = Invoke-RestMethod -Uri 'http://localhost/api/health' -TimeoutSec 5
        if ($health.status -ne 'ok' -or $health.cache -ne 'available') {
            throw "La API no está lista: status=$($health.status), cache=$($health.cache)"
        }
    } catch {
        throw "La pila principal inició sus contenedores, pero la API todavía no está lista: $($_.Exception.Message)"
    }

    Write-Host 'Iniciando el laboratorio de pruebas...'
    $labArguments = @('-f', $labComposeFile, 'up', '-d')
    if (-not $NoBuild) { $labArguments += '--build' }
    Invoke-ComposeWithRetry -ComposeArguments $labArguments

    $labServices = @('ab', 'siege', 'jmeter', 'chaosmonkey', 'dashboard')
    Wait-ComposeProject -ComposePrefix @('-f', $labComposeFile) -RequiredServices $labServices `
        -TimeoutSeconds 120 -Description 'el laboratorio de pruebas'

    $dashboardReady = $false
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        try {
            $null = Invoke-WebRequest -Uri 'http://localhost:8090/' -UseBasicParsing -TimeoutSec 4
            $dashboardReady = $true
            break
        } catch {
            Start-Sleep -Seconds 2
        }
    }
    if (-not $dashboardReady) {
        throw 'Los contenedores iniciaron, pero el dashboard no respondió en http://localhost:8090/.'
    }

    Write-Host ''
    Write-Host 'Proyecto iniciado correctamente.' -ForegroundColor Green
    Write-Host 'Tienda y API: http://localhost/'
    Write-Host 'Pruebas:      http://localhost:8090/'
    Write-Host 'Nagios:       http://localhost:8088/'
} finally {
    Pop-Location
}

