<#
.SYNOPSIS
    Helper de demonstration du TP (Windows / PowerShell).

.DESCRIPTION
    Enchaines les operations de demo sans retenir les commandes kubectl :
    verification, port-forwards, changement de regime, tir k6 court.

.EXAMPLE
    .\scripts\demo.ps1 check
    .\scripts\demo.ps1 forward
    .\scripts\demo.ps1 scenario nominal
    .\scripts\demo.ps1 run
    .\scripts\demo.ps1 ramp
    .\scripts\demo.ps1 reset
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('check', 'forward', 'scenario', 'run', 'ramp', 'reset')]
    [string]$Action,

    [ValidateSet('nominal', 'errors', 'tail', 'cpu')]
    [string]$Mode = 'nominal'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$BaseUrl = 'http://localhost:8080'
$Prom = 'http://localhost:9090'
$Grafana = 'http://localhost:3000'

function Test-Port([int]$Port) {
    $client = New-Object Net.Sockets.TcpClient
    try {
        $client.Connect('127.0.0.1', $Port)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-Api {
    try {
        $health = Invoke-RestMethod -Uri "$BaseUrl/healthz" -TimeoutSec 3
        return ($health.status -eq 'ok')
    } catch {
        return $false
    }
}

# Un port-forward kubectl est lie au pod choisi au demarrage : si le pod est
# recree (rollout), le port reste ouvert mais toutes les requetes echouent.
function Stop-ApiForward {
    Get-CimInstance Win32_Process |
        Where-Object { $_.Name -eq 'kubectl.exe' -and $_.CommandLine -match '8080:8000' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Start-ApiForward {
    Stop-ApiForward
    Start-Sleep -Seconds 1
    Start-Process kubectl -ArgumentList @('-n', 'perf-lab', 'port-forward', 'svc/order-api', '8080:8000') -WindowStyle Hidden
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-Api) { return $true }
    }
    return $false
}

function Ensure-Api {
    if (Test-Api) { return }
    Write-Host '  Port-forward API absent ou perime : redemarrage...'
    if (-not (Start-ApiForward)) {
        throw "API injoignable sur $BaseUrl/healthz. Verifier : kubectl -n perf-lab get pods"
    }
}

function Start-Forward([int]$Local, [string[]]$KubectlArgs, [string]$Label) {
    if (Test-Port $Local) {
        Write-Host "  $Label : deja ouvert sur $Local"
        return
    }
    Start-Process kubectl -ArgumentList $KubectlArgs -WindowStyle Hidden
    Write-Host "  $Label : port-forward demarre sur $Local"
}

function Query-Prom([string]$Expr) {
    try {
        $url = "$Prom/api/v1/query?query=" + [uri]::EscapeDataString($Expr)
        $result = Invoke-RestMethod -Uri $url -TimeoutSec 10
        $series = @($result.data.result)
        if ($series.Count -eq 0) { return $null }
        return [double]$series[0].value[1]
    } catch {
        return $null
    }
}

function Show-Summary([string]$File) {
    $path = Join-Path $Root $File
    if (-not (Test-Path $path)) {
        Write-Host "Pas de resume k6 dans $File"
        return
    }
    $m = (Get-Content $path -Raw | ConvertFrom-Json).metrics
    $failed = 0.0
    if ($null -ne $m.http_req_failed.value) { $failed = [double]$m.http_req_failed.value }
    $dropped = 0
    if ($null -ne $m.dropped_iterations.count) { $dropped = [int]$m.dropped_iterations.count }
    Write-Host ''
    Write-Host ('RESULTAT : {0:N2} RPS | moyenne {1:N2} ms | p50 {2:N2} ms | p95 {3:N2} ms | p99 {4:N2} ms | echecs {5:N2} % | abandonnees {6}' -f `
        $m.http_reqs.rate, $m.http_req_duration.avg, $m.http_req_duration.'p(50)', `
        $m.http_req_duration.'p(95)', $m.http_req_duration.'p(99)', (100 * $failed), $dropped)
}

function Convert-CpuToMilli([string]$Value) {
    if ($Value -match '^(\d+(?:\.\d+)?)m$') { return [int][double]$Matches[1] }
    if ($Value -match '^\d+(?:\.\d+)?$') { return [int]([double]$Value * 1000) }
    return -1
}

function Set-AppCpu([string]$Deployment, [string]$Container, [string]$Cpu) {
    $current = kubectl -n perf-lab get deployment $Deployment `
        -o jsonpath="{.spec.template.spec.containers[0].resources.limits.cpu}"
    # kubectl renvoie "1" pour 1000m : comparer en millicores.
    if ((Convert-CpuToMilli $current) -eq (Convert-CpuToMilli $Cpu)) {
        Write-Host "  $Deployment : limite CPU deja a $Cpu"
        return $false
    }
    $setArgs = @(
        '-n', 'perf-lab', 'set', 'resources', "deployment/$Deployment",
        "--containers=$Container", "--limits=cpu=$Cpu,memory=256Mi"
    )
    kubectl @setArgs | Out-Null
    Write-Host "  $Deployment : limite CPU $current -> $Cpu"
    return $true
}

function Invoke-Scenario([string]$Name) {
    $settings = @{
        nominal = @{ Env = @{ BASE_LATENCY_MS = '15'; JITTER_MS = '0'; TAIL_PERCENT = '0'; TAIL_LATENCY_MS = '600'; ERROR_RATE = '0'; CPU_BURN_MS = '0' }; Cpu = '500m' }
        errors  = @{ Env = @{ BASE_LATENCY_MS = '15'; JITTER_MS = '0'; TAIL_PERCENT = '0'; TAIL_LATENCY_MS = '600'; ERROR_RATE = '0.10'; CPU_BURN_MS = '0' }; Cpu = '500m' }
        tail    = @{ Env = @{ BASE_LATENCY_MS = '15'; JITTER_MS = '0'; TAIL_PERCENT = '5'; TAIL_LATENCY_MS = '600'; ERROR_RATE = '0'; CPU_BURN_MS = '0' }; Cpu = '500m' }
        cpu     = @{ Env = @{ BASE_LATENCY_MS = '5'; JITTER_MS = '0'; TAIL_PERCENT = '0'; TAIL_LATENCY_MS = '600'; ERROR_RATE = '0'; CPU_BURN_MS = '2' }; Cpu = '100m' }
    }
    $config = $settings[$Name]

    Write-Host "== Application du regime '$Name' =="
    # A doit garder de la marge : 50 RPS sur un seul pod Python sature 500m.
    $apiChanged = Set-AppCpu 'order-api' 'order-api' '1000m'

    $envArgs = @('-n', 'perf-lab', 'set', 'env', 'deployment/pricing-engine')
    foreach ($key in $config.Env.Keys) { $envArgs += "$key=$($config.Env[$key])" }
    & kubectl @envArgs | Out-Null
    Set-AppCpu 'pricing-engine' 'pricing-engine' $config.Cpu | Out-Null

    kubectl -n perf-lab rollout status deployment/pricing-engine --timeout=180s | Out-Null
    if ($apiChanged) {
        kubectl -n perf-lab rollout status deployment/order-api --timeout=180s | Out-Null
    }

    Write-Host "  Attente de la redecouverte Beyla et du scrape (20 s)..."
    Start-Sleep -Seconds 20
    Ensure-Api
    Write-Host "Regime '$Name' pret."
}

switch ($Action) {
    'forward' {
        Write-Host '== Ouverture des acces locaux =='
        Ensure-Api
        Write-Host '  API : port-forward actif sur 8080'
        Start-Forward -Local 3000 -KubectlArgs @('-n', 'monitoring', 'port-forward', 'svc/monitoring-grafana', '3000:80') -Label 'Grafana'
        Start-Forward -Local 9090 -KubectlArgs @('-n', 'monitoring', 'port-forward', 'svc/monitoring-kube-prometheus-prometheus', '9090:9090') -Label 'Prometheus'
        Start-Forward -Local 19090 -KubectlArgs @('-n', 'beyla', 'port-forward', 'ds/beyla', '19090:9090') -Label 'Beyla /metrics'
        Write-Host ''
        Write-Host "API        : $BaseUrl/order"
        Write-Host "Grafana    : $Grafana  (admin / admin)"
        Write-Host "Prometheus : $Prom"
        Write-Host "Beyla      : http://localhost:19090/metrics"
    }

    'check' {
        Write-Host '== Pods =='
        kubectl -n perf-lab get pods
        kubectl -n beyla get pods

        Write-Host ''
        Write-Host '== Acces locaux =='
        $apiState = if (Test-Api) { 'OK' } else { 'KO (lancer: .\scripts\demo.ps1 forward)' }
        Write-Host ("  {0,-10} {1}" -f 'API', $apiState)
        foreach ($entry in @(@(3000, 'Grafana'), @(9090, 'Prometheus'), @(19090, 'Beyla'))) {
            $state = if (Test-Port $entry[0]) { 'OK' } else { 'FERME (lancer: .\scripts\demo.ps1 forward)' }
            Write-Host (("  {0,-10} {1} ({2})" -f $entry[1], $state, $entry[0]))
        }

        Write-Host ''
        Write-Host '== Ressources de order-api (A) =='
        $cpuA = kubectl -n perf-lab get deployment order-api `
            -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}'
        Write-Host "  limite CPU : $cpuA (1000m recommande pour 50 RPS)"

        Write-Host ''
        Write-Host '== Cible Beyla dans Prometheus =='
        $up = Query-Prom 'up{job="beyla-metrics"}'
        if ($null -eq $up) { Write-Host '  ATTENTION : cible absente' } else { Write-Host "  up = $up" }

        Write-Host ''
        Write-Host '== Dashboard Grafana =='
        try {
            $pair = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('admin:admin'))
            $dash = Invoke-RestMethod -Uri "$Grafana/api/dashboards/uid/perf-lab-red-ebpf" `
                -Headers @{ Authorization = "Basic $pair" } -TimeoutSec 10
            Write-Host "  $($dash.dashboard.uid) : $($dash.dashboard.panels.Count) panneaux"
        } catch {
            Write-Host '  ATTENTION : dashboard non joignable'
        }
    }

    'scenario' {
        Invoke-Scenario $Mode
        $next = if ($Mode -eq 'cpu') { 'ramp' } else { 'run' }
        Write-Host "Lancer : .\scripts\demo.ps1 $next"
    }

    'reset' {
        Invoke-Scenario 'nominal'
        Write-Host 'Cluster remis en regime nominal.'
    }

    'run' {
        if (-not (Get-Command k6 -ErrorAction SilentlyContinue)) {
            throw 'k6 introuvable. Installer : winget install k6.k6'
        }
        Ensure-Api
        Push-Location $Root
        try {
            & k6 run --summary-export=results/k6-demo.json -e BASE_URL=$BaseUrl k6/demo-short.js
            $k6Exit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($k6Exit -ne 0) { Write-Warning "k6 a retourne le code $k6Exit" }
        Show-Summary 'results/k6-demo.json'
        Write-Host 'Grafana : dashboard perf-lab-red-ebpf, fenetre Last 15 minutes.'
    }

    'ramp' {
        if (-not (Get-Command k6 -ErrorAction SilentlyContinue)) {
            throw 'k6 introuvable. Installer : winget install k6.k6'
        }
        Ensure-Api
        Push-Location $Root
        try {
            & k6 run --summary-export=results/k6-demo-ramp.json -e BASE_URL=$BaseUrl k6/demo-ramp.js
            $k6Exit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($k6Exit -ne 0) { Write-Warning "k6 a retourne le code $k6Exit" }
        Show-Summary 'results/k6-demo-ramp.json'
        $throttle = Query-Prom '100 * sum(rate(container_cpu_cfs_throttled_periods_total{namespace="perf-lab",pod=~"pricing-engine-.*"}[1m])) / clamp_min(sum(rate(container_cpu_cfs_periods_total{namespace="perf-lab",pod=~"pricing-engine-.*"}[1m])), 1e-9)'
        $little = Query-Prom 'sum(rate(http_server_request_duration_seconds_count{namespace="perf-lab",service_name="pricing-engine"}[1m])) * (sum(rate(http_server_request_duration_seconds_sum{namespace="perf-lab",service_name="pricing-engine"}[1m])) / clamp_min(sum(rate(http_server_request_duration_seconds_count{namespace="perf-lab",service_name="pricing-engine"}[1m])), 1e-9))'
        if ($null -ne $throttle) { Write-Host (("Throttling CFS de B : {0:N1} %" -f $throttle)) }
        if ($null -ne $little) { Write-Host (("Concurrence L = lambda x W : {0:N1}" -f $little)) }
        Write-Host 'Grafana : debit plafonne, duree qui explose, panneau loi de Little.'
    }
}

exit 0
