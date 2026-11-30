param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$Username,

    [string]$Kubeconfig = ''
)

$ErrorActionPreference = 'Stop'

$kubectlArgs = @()
if (-not [string]::IsNullOrWhiteSpace($Kubeconfig)) {
    if (-not (Test-Path -LiteralPath $Kubeconfig)) {
        throw "Kubeconfig not found: $Kubeconfig"
    }
    $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $Kubeconfig).Path)
}
elseif (-not $env:KUBECONFIG) {
    $repoKubeconfig = Join-Path $PSScriptRoot '..\.tools\kubeconfig'
    $k3dKubeconfig = Join-Path $env:USERPROFILE '.config\k3d\kubeconfig-distributed-lab.yaml'
    if (Test-Path -LiteralPath $repoKubeconfig) {
        $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $repoKubeconfig).Path)
    }
    elseif (Test-Path -LiteralPath $k3dKubeconfig) {
        $kubectlArgs = @('--kubeconfig', (Resolve-Path -LiteralPath $k3dKubeconfig).Path)
    }
}

$namespaceResult = & kubectl @kubectlArgs get namespace store-web -o name --request-timeout=10s 2>&1
if ($LASTEXITCODE -ne 0 -or ($namespaceResult -join "`n") -notmatch 'namespace/store-web') {
    $detail = ($namespaceResult -join "`n").Trim()
    throw "Could not reach the intended Kubernetes cluster or namespace store-web. Start k3d and pass -Kubeconfig if needed. $detail"
}

$credential = Get-Credential -UserName $Username -Message 'Enter the password for the local Store site'
if ($null -eq $credential) {
    throw 'No credential was supplied.'
}

$passwordPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($credential.Password)
try {
    $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordPointer)
    $hashLine = $plainPassword | docker run --rm -i httpd:2.4-alpine htpasswd -niB $Username
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($hashLine)) {
        throw 'Could not generate a password hash. Confirm Docker Desktop is running.'
    }

    $hashLine = ($hashLine | Select-Object -First 1).Trim()
    $manifest = & kubectl @kubectlArgs create secret generic store-web-auth `
        --namespace store-web `
        --from-literal "users=$hashLine" `
        --dry-run=client -o yaml
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not generate the store-web-auth Secret manifest.'
    }

    $manifest | & kubectl @kubectlArgs apply -f -
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not apply the store-web-auth Secret. Confirm the intended cluster is reachable.'
    }

    Write-Host 'The store-web-auth Secret is ready.'
}
finally {
    if ($passwordPointer -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordPointer)
    }
    $plainPassword = $null
    $hashLine = $null
}

