# Lanza los procesos de OVMS que no esten en marcha, cada uno en su ventana con supervisor.
#   -Detach        vuelve enseguida sin esperar a que los modelos carguen; los supervisores van
#                  sin ventana y escriben en logs\<proceso>.supervisor.log
#   -Profile gpu   sirve Whisper en GPU en vez de NPU (metas de latencia no garantizadas)
#   -Instancia <nombre> -Puerto <n>   instancia propia de una demo (main en n, stt en n+1); ver Use-Instancia
#   -Dispositivo GPU.N        dispositivo de llm y embed-ingest
#   -DispositivoOido GPU.N    dispositivo de Whisper en el perfil gpu
#   -SinCandado    interno: lo usa modelo.ps1, que ya tiene el candado de la instancia
# En una instancia con nombre los valores pasados se guardan en instancia.json; en la por defecto valen solo para este
# arranque (la comparten varias demos). Los que no se pasan salen de instancia.json. Con la instancia en marcha no se
# escribe nada: los grafos y la configuracion se regeneran (solo si cambian) en un arranque con la instancia detenida.
param([switch]$Detach, [ValidateSet('npu', 'gpu')][string]$Profile, [string]$Instancia, [int]$Puerto,
      [ValidatePattern('^(CPU|NPU|GPU(\.[0-9]{1,2})?)$')][string]$Dispositivo,
      [ValidatePattern('^(CPU|NPU|GPU(\.[0-9]{1,2})?)$')][string]$DispositivoOido,
      [switch]$SinCandado)

. (Join-Path $PSScriptRoot 'common.ps1')

# Valores con que corre la instancia viva: los dispositivos de sus grafos en disco (con la instancia en marcha no se
# escriben) y el perfil de stt segun la configuracion con que se lanzo.
function Get-EnMarcha($Guardados) {
    $v = [ordered]@{}
    foreach ($k in $Guardados.Keys) { $v[$k] = $Guardados[$k] }
    foreach ($g in @(@('llm', 'device'), @('whisper-gpu', 'device_oido'))) {
        $grafo = Join-Path $ServablesDir "$($g[0])\graph.pbtxt"
        if ((Test-Path $grafo) -and [IO.File]::ReadAllText($grafo) -match '(target_)?device:\s*"([^"]+)"') { $v[$g[1]] = $Matches[2] }
    }
    $port = $Versions.processes.stt.port
    $stt = @(Get-CimInstance Win32_Process -Filter "Name='ovms.exe' OR Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match "(--rest_port|-Port) $port\b" })
    if ($stt.Count) { $v.perfil = if ($stt | Where-Object { $_.CommandLine -match 'config_stt_gpu\.json' }) { 'gpu' } else { 'npu' } }
    $v
}

if (-not (Test-Path (Join-Path $Root 'config_main.json'))) {
    Write-Host '[ovms] El servidor no esta instalado. Ejecuta install.bat primero.' -ForegroundColor Red
    exit 1
}
if ($Instancia) {
    if (-not $Puerto) { Write-Host '[ovms] -Instancia necesita -Puerto.' -ForegroundColor Red; exit 1 }
    Use-Instancia $Instancia $Puerto
}
if (-not $SinCandado) {
    Lock-Instancia
    # Con el candado tomado, una marca de cambio de modelo es de un modelo.ps1 que ya no corre (lo mataron a mitad).
    $marca = Join-Path $RunDir 'cambio'
    if (Test-Path $marca) {
        Write-Host '[ovms] Un cambio de modelo quedo a medias: se vuelve al modelo anterior.' -ForegroundColor Yellow
        Restore-Cambio
    }
}
Assert-NoForeignOvms
$propios = $Versions.processes.main.port, $Versions.processes.stt.port
$otras = @(Get-CimInstance Win32_Process -Filter "Name='ovms.exe'" |
    Where-Object { $_.CommandLine -match '--rest_port (\d+)' -and [int]$Matches[1] -notin $propios })
if ($otras.Count) {
    Write-Host "[ovms] Aviso: ya corre otra instancia del servidor (PID $($otras.ProcessId -join ', ')). Comparten la GPU y la NPU y cada una carga sus modelos en memoria." -ForegroundColor Yellow
}
if (Test-Port 8200) {
    Write-Host '[ovms] Aviso: hay un servidor en el puerto 8200 (Flask). Comparte la GPU con este y lo vuelve mas lento.' -ForegroundColor Yellow
}

$leida = Read-Instancia
$pasados = [ordered]@{}
if ($PSBoundParameters.ContainsKey('Dispositivo')) { $pasados.device = $Dispositivo }
if ($PSBoundParameters.ContainsKey('DispositivoOido')) { $pasados.device_oido = $DispositivoOido }
if ($PSBoundParameters.ContainsKey('Profile')) { $pasados.perfil = $Profile }
if (Test-InstanciaViva) {
    $valores = Get-EnMarcha $leida.Valores
    if ($leida.Estado -eq 'corrupto') {
        Write-Host "[ovms] Aviso: instancia.json no sirve ($($leida.Motivo)); se apartara al reiniciar la instancia." -ForegroundColor Yellow
    }
    $distintos = @($pasados.Keys | Where-Object { $pasados[$_] -ne $valores[$_] })
    if ($distintos.Count) {
        Write-Host ("[ovms] Aviso: la instancia {0} ya corre en {1} (oido {2}, perfil {3}): el cambio se aplica al reiniciarla." -f
            (Get-NombreInstancia), $valores.device, $valores.device_oido, $valores.perfil) -ForegroundColor Yellow
    }
} else {
    if ($leida.Estado -eq 'corrupto') { Move-InstanciaCorrupta $leida.Motivo }
    $valores = $leida.Valores
    foreach ($k in $pasados.Keys) { $valores[$k] = $pasados[$k] }
    $nueva = -not (Test-Path (Join-Path $ConfigDir 'config_main.json'))
    foreach ($d in $ServablesDir, $RunDir, $LogsDir) { New-Item -ItemType Directory -Force $d | Out-Null }
    if ($Instancia) { Save-Instancia $valores }
    Update-Servables $valores
    if ($nueva) { Write-Host "[ovms] Instancia '$(Get-NombreInstancia)' creada en $ConfigDir" }
}

Write-Host ("[ovms] Instancia {0}: main en {1}, oido en {2}." -f (Get-NombreInstancia), $valores.device,
    $(if ($valores.perfil -eq 'gpu') { $valores.device_oido } else { 'NPU' }))
$sttConfig = if ($valores.perfil -eq 'gpu') { 'config_stt_gpu.json' } else { 'config_stt.json' }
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
    if (Test-Supervisor $p.Name) {
        Write-Host "[ovms] '$($p.Name)' ya tiene su supervisor en marcha."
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
Unlock-Instancia

if (-not $Detach) {
    foreach ($p in $procesos) {
        if (-not (Wait-Servables $p.Name 900)) {
            Write-Host "[ovms] '$($p.Name)' no quedo disponible. Revisa $LogsDir\$($p.Name).log" -ForegroundColor Red
            exit 1
        }
    }
    Write-Host '[ovms] Servidor de inferencia listo.' -ForegroundColor Green
}
exit 0
