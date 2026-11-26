# Lanza los procesos de OVMS que no esten en marcha, cada uno en su ventana con supervisor.
#   -Detach        vuelve enseguida sin esperar a que los modelos carguen; los supervisores van
#                  sin ventana y escriben en logs\<proceso>.supervisor.log
#   -Profile gpu   sirve Whisper en GPU en vez de NPU (metas de latencia no garantizadas)
#   -Instancia <nombre> -Puerto <n>   instancia propia de una demo (main en n, stt en n+1); ver Use-Instancia
param([switch]$Detach, [ValidateSet('npu', 'gpu')][string]$Profile = 'npu', [string]$Instancia, [int]$Puerto)

. (Join-Path $PSScriptRoot 'common.ps1')

if (-not (Test-Path (Join-Path $Root 'config_main.json'))) {
    Write-Host '[ovms] El servidor no esta instalado. Ejecuta install.bat primero.' -ForegroundColor Red
    exit 1
}
Assert-NoForeignOvms
if ($Instancia) {
    if (-not $Puerto) { Write-Host '[ovms] -Instancia necesita -Puerto.' -ForegroundColor Red; exit 1 }
    Use-Instancia $Instancia $Puerto
}
$propios = $Versions.processes.main.port, $Versions.processes.stt.port
$otras = @(Get-CimInstance Win32_Process -Filter "Name='ovms.exe'" |
    Where-Object { $_.CommandLine -match '--rest_port (\d+)' -and [int]$Matches[1] -notin $propios })
if ($otras.Count) {
    Write-Host "[ovms] Aviso: ya corre otra instancia del servidor (PID $($otras.ProcessId -join ', ')). Comparten la GPU y la NPU y cada una carga sus modelos en memoria." -ForegroundColor Yellow
}
if (Test-Port 8200) {
    Write-Host '[ovms] Aviso: hay un servidor en el puerto 8200 (Flask). Comparte la GPU con este y lo vuelve mas lento.' -ForegroundColor Yellow
}

$sttConfig = if ($Profile -eq 'gpu') { 'config_stt_gpu.json' } else { 'config_stt.json' }
$procesos = @(
    @{ Name = 'main'; Config = 'config_main.json' },
    @{ Name = 'stt'; Config = $sttConfig }
)
foreach ($p in $procesos) {
    $port = $Versions.processes.($p.Name).port
    if (Test-Port $port) {
        Write-Host "[ovms] '$($p.Name)' ya esta escuchando en $port."
        continue
    }
    $argumentos = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $PSScriptRoot 'supervise.ps1')`"",
        '-Name', $p.Name, '-Port', $port, '-Config', "`"$(Join-Path $ConfigDir $p.Config)`"")
    if ($Instancia) { $argumentos += '-Instancia', $Instancia }
    if ($Detach) {
        Start-Process powershell -WindowStyle Hidden -ArgumentList ($argumentos + '-Oculto')
    } else {
        Start-Process powershell -WindowStyle Minimized -ArgumentList $argumentos
    }
    Write-Host "[ovms] Lanzado '$($p.Name)' en 127.0.0.1:$port."
}

if (-not $Detach) {
    foreach ($p in $procesos) {
        if (-not (Wait-Servables $p.Name 900)) {
            Write-Host "[ovms] '$($p.Name)' no quedo disponible. Revisa $LogsDir\$($p.Name).log" -ForegroundColor Red
            exit 1
        }
    }
    Write-Host '[ovms] Servidor de inferencia listo.' -ForegroundColor Green
}
