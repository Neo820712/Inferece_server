# Instala OpenVINO Model Server, los modelos y los servables, y compila las caches.
#   -ModelsFrom <carpeta>  copia los modelos desde una carpeta local en vez de descargarlos
#   -OvmsZip <archivo>     usa un zip de OVMS ya descargado
#   -SkipWarmup            no hace el primer arranque que compila las caches
# Convive con las instancias en marcha: no las detiene, no les escribe nada y compila en sus propios puertos (8390 y
# 8391). Lo que no puede compilar sin chocar con un ovms.exe vivo lo deja para el primer arranque.
param([string]$ModelsFrom, [string]$OvmsZip, [switch]$SkipWarmup)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

# La NPU de Intel (Intel AI Boost) presente y funcionando.
function Test-Npu {
    [bool](Get-PnpDevice -PresentOnly -Class ComputeAccelerator -Status OK -ErrorAction SilentlyContinue |
        Where-Object { $_.FriendlyName -match 'AI Boost|NPU' })
}

# Algun ovms.exe vivo sirve un grafo en la NPU segun su configuracion. Si no se puede leer, se supone que si.
function Test-OvmsEnNpu($Procesos) {
    foreach ($p in $Procesos) {
        if ($p.CommandLine -match '--target_device\s+NPU') { return $true }
        if ($p.CommandLine -notmatch '--config_path\s+"?([^"]+?)"?(\s+--|$)') { continue }
        try {
            $cfg = [IO.File]::ReadAllText($Matches[1]) | ConvertFrom-Json
            foreach ($m in $cfg.model_config_list) {
                $grafo = Join-Path $m.config.base_path 'graph.pbtxt'
                if ((Test-Path $grafo) -and [IO.File]::ReadAllText($grafo) -match 'device:\s*"NPU') { return $true }
            }
        } catch { return $true }
    }
    return $false
}

Assert-NoForeignOvms

foreach ($d in $Root, $ModelsDir, $CacheDir, $ServablesDir, $RunDir, $LogsDir) {
    New-Item -ItemType Directory -Force $d | Out-Null
}

# 1. Binario de OVMS
if (-not (Test-Path (Join-Path $OvmsDir 'ovms.exe'))) {
    $zip = Join-Path $Root 'ovms.zip'
    if ($OvmsZip) {
        Write-Host "[instalar] Copiando OVMS desde $OvmsZip"
        Copy-Item $OvmsZip $zip -Force
    } else {
        Write-Host "[instalar] Descargando OVMS $($Versions.ovms.version)..."
        & curl.exe -L --fail --silent --show-error --connect-timeout 20 --max-time 1800 -o $zip $Versions.ovms.url
        if ($LASTEXITCODE -ne 0) { throw 'No se pudo descargar OVMS.' }
    }
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $Versions.ovms.sha256) { throw "El zip de OVMS no coincide con el hash esperado ($hash)." }
    # Se descomprime aparte y se mueve al final: un corte a mitad no deja un ovms.exe que parezca instalado.
    # El tar de Windows por ruta: con las herramientas Unix de Git en el PATH, tar.exe seria el de GNU,
    # que lee 'C:' como un host remoto.
    $aparte = Join-Path $Root 'ovms_descomprimiendo'
    if (Test-Path $aparte) { Remove-Item $aparte -Recurse -Force }
    New-Item -ItemType Directory $aparte | Out-Null
    & (Join-Path $env:SystemRoot 'System32\tar.exe') -xf $zip -C $aparte
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo descomprimir OVMS.' }
    if (Test-Path $OvmsDir) { Remove-Item $OvmsDir -Recurse -Force }
    Move-Item (Join-Path $aparte 'ovms') $OvmsDir
    Remove-Item $aparte, $zip -Recurse -Force
}
Write-Host "[instalar] OVMS listo en $OvmsDir"

# 2. Modelos
. (Join-Path $OvmsDir 'setupvars.ps1') | Out-Null
foreach ($m in $Versions.models) { Install-Modelo $m $ModelsFrom }

# 3. Servables de la instancia por defecto, generados desde las plantillas con los valores de instancia.json. Con la
# instancia en marcha no se escribe nada: OVMS relee sus archivos cuando cambian.
# Con el candado de la instancia: un run.ps1 o stop.ps1 a la vez no la encuentra a medio escribir.
if (-not (Enter-Candado)) {
    Write-Host '[instalar] La instancia por defecto esta ocupada por otra operacion: sus servables se actualizan al reiniciarla.' -ForegroundColor Yellow
} elseif (Test-InstanciaViva) {
    Write-Host '[instalar] La instancia por defecto esta en marcha: sus servables se actualizan al reiniciarla.' -ForegroundColor Yellow
} else {
    $leida = Read-Instancia
    if ($leida.Estado -eq 'corrupto') { Move-InstanciaCorrupta $leida.Motivo }
    Update-Servables $leida.Valores
    Write-Host '[instalar] Servables y configuracion al dia.'
}
Unlock-Instancia

# 4. Primer arranque: compila las caches (la de NPU tarda varios minutos, una sola vez) con la configuracion de la
# instancia por defecto, en los puertos de la compilacion. Wait-Servables lee el puerto de $Versions.
if (-not $SkipWarmup) {
    $Versions.processes.main.port = 8390
    $Versions.processes.stt.port = 8391
    $hayNpu = Test-Npu
    foreach ($n in 'stt', 'main') {
        $vivos = @(Get-CimInstance Win32_Process -Filter "Name='ovms.exe'")
        $motivo = if ($n -eq 'main' -and $vivos.Count) { "hay otro ovms.exe en marcha (PID $($vivos.ProcessId -join ', '))" }
            elseif ($n -eq 'stt' -and -not $hayNpu) { 'no hay NPU; sin ella Whisper corre en la GPU (run.bat -Profile gpu)' }
            elseif ($n -eq 'stt' -and (Test-OvmsEnNpu $vivos)) { 'otro ovms.exe en marcha usa la NPU' }
        if ($motivo) {
            Write-Host "[instalar] No se compila '$n' ahora: $motivo. Se compila en el primer arranque." -ForegroundColor Yellow
            continue
        }
        $port = $Versions.processes.$n.port
        Write-Host "[instalar] Compilando cache de '$n' en el puerto $port (puede tardar varios minutos)..."
        if ($n -eq 'main') {
            Write-Host "[instalar] Se compila para '$((Read-Instancia).Valores.device)' (en una workstation, GPU es la integrada); una instancia en otra GPU compila la suya en su primer arranque."
        }
        $p = Start-Process -FilePath (Join-Path $OvmsDir 'ovms.exe') -PassThru -WindowStyle Hidden -ArgumentList @(
            '--rest_port', $port, '--rest_bind_address', '127.0.0.1',
            '--config_path', "`"$(Join-Path $Root "config_$n.json")`"",
            '--log_path', "`"$(Join-Path $LogsDir "install_$n.log")`"")
        $ok = Wait-Servables $n 900 $p
        Stop-Process -Id $p.Id -Force -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        if (-not $ok) { throw "El proceso '$n' no quedo disponible. Revisa $LogsDir\install_$n.log" }
    }
}
Write-Host '[instalar] Servidor de inferencia instalado.' -ForegroundColor Green
exit 0
