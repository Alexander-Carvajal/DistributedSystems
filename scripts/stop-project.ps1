$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$mainComposeFile = Join-Path $repoRoot 'docker-compose.yml'
$labComposeFile = Join-Path $repoRoot 'resilience-lab\docker-compose.yml'
$dashboardUrl = 'http://localhost:8090'

function Invoke-DockerChecked {
    param([string[]]$DockerArguments)

    & docker @DockerArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Falló el comando: docker $($DockerArguments -join ' ')"
    }
}

function Get-LabRows {
    $output = & docker compose -f $labComposeFile ps --all --format json
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo consultar el laboratorio de pruebas.' }
    $lines = @($output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    if ($lines.Count -eq 0) { return @() }
    $joined = $lines -join [Environment]::NewLine
    if ($joined.TrimStart().StartsWith('[')) {
        return @(ConvertFrom-Json -InputObject $joined)
    }
    $rows = foreach ($line in $lines) { ConvertFrom-Json -InputObject $line }
    return @($rows)
}

function Stop-ActiveLabRuns {
    $rows = @(Get-LabRows)
    $dashboard = $rows | Where-Object { $_.Service -eq 'dashboard' -and $_.State -eq 'running' } | Select-Object -First 1
    if (-not $dashboard) { return }

    try {
        $runs = @(Invoke-RestMethod -Uri "$dashboardUrl/api/runs" -TimeoutSec 5)
    } catch {
        throw 'No puedo consultar las pruebas activas del dashboard. No apagaré los contenedores para evitar dejar un Chaos Monkey sin restaurar; verifica el dashboard y vuelve a ejecutar este script.'
    }

    $activeRuns = @($runs | Where-Object { $_.status -in @('running', 'stopping') })
    if ($activeRuns.Count -eq 0) { return }

    foreach ($run in $activeRuns) {
        if ($run.status -eq 'running') {
            try {
                $null = Invoke-RestMethod -Method Post -Uri "$dashboardUrl/api/runs/$($run.id)/stop" -TimeoutSec 5
                Write-Host "Solicitando el cierre seguro de la prueba $($run.tool) ($($run.id))..."
            } catch {
                Write-Warning "No se pudo solicitar la parada de $($run.id); comprobaré si termina por sí sola."
            }
        }
    }

    $deadline = (Get-Date).AddSeconds(60)
    do {
        $stillActive = [System.Collections.Generic.List[string]]::new()
        foreach ($run in $activeRuns) {
            try {
                $current = Invoke-RestMethod -Uri "$dashboardUrl/api/runs/$($run.id)" -TimeoutSec 5
                if ($current.status -in @('running', 'stopping')) { $stillActive.Add($run.id) }
            } catch {
                # A run that disappears from the dashboard is no longer executing there.
            }
        }

        if ($stillActive.Count -eq 0) { return }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    throw "Las pruebas $($stillActive -join ', ') no terminaron en 60 segundos. No apagaré los servicios; vuelve a intentarlo cuando finalicen."
}

Push-Location $repoRoot
try {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'No se encontró Docker CLI.'
    }
    & docker info --format '{{.ServerVersion}}' *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Docker Engine no está disponible; no hay contenedores que pueda apagar desde aquí.' }

    Stop-ActiveLabRuns

    $labRows = @(Get-LabRows)
    if ($labRows.Count -gt 0) {
        Write-Host 'Apagando el laboratorio de pruebas...'
        Invoke-DockerChecked -DockerArguments @('compose', '-f', $labComposeFile, 'down')
    } else {
        Write-Host 'El laboratorio de pruebas ya está apagado.'
    }

    Write-Host 'Apagando la pila principal; Galera puede tardar hasta un minuto por nodo...'
    Invoke-DockerChecked -DockerArguments @('compose', '-f', $mainComposeFile, 'down')

    Write-Host ''
    Write-Host 'Proyecto apagado correctamente. Los volúmenes de bases de datos y resultados se conservaron.' -ForegroundColor Green
} finally {
    Pop-Location
}

