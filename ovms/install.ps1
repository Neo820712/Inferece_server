# Instala OpenVINO Model Server, los modelos y los servables, y compila las caches.
#   -ModelsFrom <carpeta>  copia los modelos desde una carpeta local en vez de descargarlos
#   -OvmsZip <archivo>     usa un zip de OVMS ya descargado
#   -SkipWarmup            no hace el primer arranque que compila las caches
param([string]$ModelsFrom, [string]$OvmsZip, [switch]$SkipWarmup)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

Assert-NoForeignOvms
foreach ($n in 'main', 'stt') {
    if (Test-Port $Versions.processes.$n.port) {
        Write-Host "[instalar] El proceso '$n' esta en marcha. Ejecuta stop.bat antes de instalar." -ForegroundColor Red
        exit 2
    }
}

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

# 3. Servables: un grafo por servable, generado desde las plantillas del repo
$models = $ModelsDir.Replace('\', '/')
$cache = $CacheDir.Replace('\', '/')
foreach ($g in Get-ChildItem (Join-Path $PSScriptRoot 'graphs') -Directory) {
    $dir = Join-Path $ServablesDir $g.Name
    New-Item -ItemType Directory -Force $dir | Out-Null
    $txt = (Get-Content (Join-Path $g.FullName 'graph.pbtxt') -Raw).Replace('{{MODELS}}', $models).Replace('{{CACHE}}', $cache)
    [IO.File]::WriteAllText((Join-Path $dir 'graph.pbtxt'), $txt)
}

function Write-Config([string]$File, [hashtable]$Map) {
    $list = foreach ($k in $Map.Keys) {
        @{ config = @{ name = $k; base_path = (Join-Path $ServablesDir $Map[$k]).Replace('\', '/') } }
    }
    $json = @{ model_config_list = @($list) } | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText((Join-Path $Root $File), $json)
}
Write-Config 'config_main.json' @{ llm = 'llm'; embed = 'embed'; 'embed-ingest' = 'embed-ingest' }
Write-Config 'config_stt.json' @{ whisper = 'whisper' }
Write-Config 'config_stt_gpu.json' @{ whisper = 'whisper-gpu' }
Write-Config 'config_tts.json' @{ kokoro = 'kokoro' }
Write-Host '[instalar] Servables y configuracion generados.'

# 4. Primer arranque: compila las caches (la de NPU tarda varios minutos, una sola vez)
if (-not $SkipWarmup) {
    foreach ($n in 'stt', 'main') {
        $port = $Versions.processes.$n.port
        Write-Host "[instalar] Compilando cache de '$n' (puede tardar varios minutos)..."
        $p = Start-Process -FilePath (Join-Path $OvmsDir 'ovms.exe') -PassThru -WindowStyle Hidden -ArgumentList @(
            '--rest_port', $port, '--rest_bind_address', '127.0.0.1',
            '--config_path', "`"$(Join-Path $Root "config_$n.json")`"",
            '--log_path', "`"$(Join-Path $LogsDir "install_$n.log")`"")
        $ok = Wait-Servables $n 900
        Stop-Process -Id $p.Id -Force -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        if (-not $ok) { throw "El proceso '$n' no quedo disponible. Revisa $LogsDir\install_$n.log" }
    }
}
Write-Host '[instalar] Servidor de inferencia instalado.' -ForegroundColor Green
