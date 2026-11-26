# Funciones compartidas por los scripts de OVMS. Se carga con dot-sourcing.

$script:Root = Join-Path $env:LOCALAPPDATA 'InferenceServer'
$script:OvmsDir = Join-Path $Root 'ovms'
$script:ModelsDir = Join-Path $Root 'models\OpenVINO'
$script:CacheDir = Join-Path $Root 'cache'
$script:ServablesDir = Join-Path $Root 'servables'
$script:RunDir = Join-Path $Root 'run'
$script:LogsDir = Join-Path $Root 'logs'
$script:ConfigDir = $Root
$script:InstanciaActiva = ''
$script:Versions = Get-Content (Join-Path $PSScriptRoot 'versions.json') -Raw | ConvertFrom-Json

# Valores de una instancia guardados en instancia.json: modelo de lenguaje, parsers, plugin_config del grafo llm,
# dispositivo del lenguaje y de embed-ingest, dispositivo de Whisper en el perfil gpu, y perfil de stt. {{CACHE}} dentro
# de plugin_config se reemplaza por la cache de compilacion compartida.
function Get-InstanciaDeFabrica {
    [ordered]@{
        llm              = 'OpenVINO/gemma-4-E4B-it-int4-ov'
        tool_parser      = $null
        reasoning_parser = $null
        plugin_config    = [ordered]@{ CACHE_DIR = '{{CACHE}}'; prompt_lookup = $true }
        device           = 'GPU'
        device_oido      = 'GPU'
        perfil           = 'npu'
    }
}

$script:PatronDispositivo = '^(CPU|NPU|GPU(\.[0-9]{1,2})?)$'

# Motivo por el que los valores no sirven, o $null si sirven. Todo lo que se valida aca termina dentro de un grafo.
function Test-ValoresInstancia($V) {
    if ("$($V.llm)" -notmatch '^OpenVINO/[A-Za-z0-9._-]{1,100}$') { return "llm invalido: '$($V.llm)'" }
    foreach ($k in 'tool_parser', 'reasoning_parser') {
        if ($V.$k -and "$($V.$k)" -notmatch '^[a-z0-9_]{1,32}$') { return "$k invalido: '$($V.$k)'" }
    }
    foreach ($k in 'device', 'device_oido') {
        if ("$($V.$k)" -notmatch $PatronDispositivo) { return "$k invalido: '$($V.$k)'" }
    }
    if ($V.perfil -notin 'npu', 'gpu') { return "perfil invalido: '$($V.perfil)'" }
    if (-not ($V.plugin_config -is [Management.Automation.PSCustomObject] -or $V.plugin_config -is [Collections.IDictionary])) {
        return 'plugin_config no es un objeto'
    }
    if ((ConvertTo-Json $V.plugin_config -Compress -Depth 4).Contains("'")) { return 'plugin_config con comilla simple' }
    return $null
}

# Lee instancia.json de la instancia activa sin escribir nada. Estado: falta, ok o corrupto (no se lee o un valor no
# sirve). Los campos que falten salen de fabrica; si esta corrupto, todos.
function Read-Instancia {
    $ruta = Join-Path $ConfigDir 'instancia.json'
    $valores = Get-InstanciaDeFabrica
    if (-not (Test-Path $ruta)) { return [pscustomobject]@{ Valores = $valores; Estado = 'falta'; Motivo = $null } }
    try {
        $leido = [IO.File]::ReadAllText($ruta) | ConvertFrom-Json -ErrorAction Stop
        if ($leido -isnot [Management.Automation.PSCustomObject]) { throw 'no es un objeto JSON' }
        foreach ($k in @($valores.Keys)) {
            if ($leido.PSObject.Properties.Name -contains $k) { $valores[$k] = $leido.$k }
        }
        $motivo = Test-ValoresInstancia $valores
    } catch { $motivo = "$_" }
    if ($motivo) { return [pscustomobject]@{ Valores = (Get-InstanciaDeFabrica); Estado = 'corrupto'; Motivo = $motivo } }
    return [pscustomobject]@{ Valores = $valores; Estado = 'ok'; Motivo = $null }
}

# Aparta un instancia.json corrupto como instancia.json.corrupto y lo avisa.
function Move-InstanciaCorrupta([string]$Motivo) {
    $ruta = Join-Path $ConfigDir 'instancia.json'
    Move-Item $ruta "$ruta.corrupto" -Force
    Write-Host "[ovms] Aviso: instancia.json no servia ($Motivo). Se usan los valores de fabrica; el archivo quedo como instancia.json.corrupto." -ForegroundColor Yellow
}

# Escribe un archivo solo si su contenido cambio, por un temporal al lado que reemplaza al original de una vez: un
# proceso que lo lee nunca ve un archivo a medias. Devuelve $true si escribio. Sin copia de respaldo: [NullString], porque
# PowerShell pasa $null a un parametro string de .NET como cadena vacia y Replace la rechaza.
function Write-SiCambia([string]$Ruta, [string]$Texto) {
    if ((Test-Path $Ruta) -and [IO.File]::ReadAllText($Ruta) -ceq $Texto) { return $false }
    $tmp = "$Ruta.tmp"
    [IO.File]::WriteAllText($tmp, $Texto)
    if (Test-Path $Ruta) { Invoke-Reemplazo $tmp $Ruta ([NullString]::Value) } else { [IO.File]::Move($tmp, $Ruta) }
    return $true
}

# [IO.File]::Replace con 3 reintentos de 1 s: un antivirus o un indexador puede tener el archivo abierto un momento.
# Sin $Respaldo no deja copia (un [string] vacio aca adentro es [NullString] para .NET).
function Invoke-Reemplazo([string]$Origen, [string]$Destino, [string]$Respaldo) {
    if (-not $Respaldo) { $Respaldo = [NullString]::Value }
    for ($i = 1; ; $i++) {
        try { [IO.File]::Replace($Origen, $Destino, $Respaldo); return }
        catch { if ($i -ge 3) { throw "No se pudo reemplazar $Destino ($($_.Exception.InnerException.Message))" } }
        Start-Sleep -Seconds 1
    }
}

function Save-Instancia($Valores) {
    $null = Write-SiCambia (Join-Path $ConfigDir 'instancia.json') ($Valores | ConvertTo-Json -Depth 5)
}

# Grafos y configuraciones de la instancia activa, armados en memoria desde las plantillas del repo con los valores de
# $Instancia (los de Read-Instancia). Cada archivo se escribe solo si cambio. Solo la llaman run.ps1 e install.ps1, y
# nunca con la instancia en marcha: OVMS relee su configuracion y sus grafos cuando cambian.
function Update-Servables($Instancia) {
    $models = $ModelsDir.Replace('\', '/')
    $cache = $CacheDir.Replace('\', '/')
    $escritos = 0
    foreach ($g in Get-ChildItem (Join-Path $PSScriptRoot 'graphs') -Directory) {
        $txt = [IO.File]::ReadAllText((Join-Path $g.FullName 'graph.pbtxt'))
        $nl = if ($txt.Contains("`r`n")) { "`r`n" } else { "`n" }
        $parsers = ''
        foreach ($k in 'tool_parser', 'reasoning_parser') {
            if ($Instancia.$k) { $parsers += "$nl            ${k}: `"$($Instancia.$k)`"," }
        }
        $txt = $txt.Replace('{{LLM}}', $Instancia.llm.Split('/')[1]).Replace('{{PARSERS}}', $parsers).
            Replace('{{PLUGIN_CONFIG}}', (ConvertTo-Json $Instancia.plugin_config -Compress -Depth 4)).
            Replace('{{DEVICE_OIDO}}', $Instancia.device_oido).Replace('{{DEVICE}}', $Instancia.device).
            Replace('{{MODELS}}', $models).Replace('{{CACHE}}', $cache)
        $dir = Join-Path $ServablesDir $g.Name
        New-Item -ItemType Directory -Force $dir | Out-Null
        if (Write-SiCambia (Join-Path $dir 'graph.pbtxt') $txt) { $escritos++ }
    }
    $escritos += Write-Configs
    if ($escritos) { Write-Host "[ovms] Servables de la instancia $(Get-NombreInstancia): $escritos archivos actualizados." }
}

# Configuraciones de cada proceso. Devuelve cuantos archivos escribio.
function Write-Configs {
    $mapas = [ordered]@{
        'config_main.json'    = [ordered]@{ 'embed-ingest' = 'embed-ingest'; embed = 'embed'; llm = 'llm' }
        'config_stt.json'     = [ordered]@{ whisper = 'whisper' }
        'config_stt_gpu.json' = [ordered]@{ whisper = 'whisper-gpu' }
        'config_tts.json'     = [ordered]@{ kokoro = 'kokoro' }
    }
    $escritos = 0
    foreach ($archivo in $mapas.Keys) {
        $list = foreach ($k in $mapas[$archivo].Keys) {
            [ordered]@{ config = [ordered]@{ name = $k; base_path = (Join-Path $ServablesDir $mapas[$archivo][$k]).Replace('\', '/') } }
        }
        $json = [ordered]@{ model_config_list = @($list) } | ConvertTo-Json -Depth 5
        if (Write-SiCambia (Join-Path $ConfigDir $archivo) $json) { $escritos++ }
    }
    return $escritos
}

# Instancia propia de una demo (-Instancia): su configuracion, sus grafos, sus registros y sus puertos (main en $Puerto,
# stt en $Puerto + 1) en instancias\<nombre>. Comparte con las demas el binario, los modelos y la cache de compilacion,
# y la deja detener sin tocar la de otra demo. Solo fija rutas y puertos: no escribe nada.
function Use-Instancia([string]$Nombre, [int]$Puerto) {
    if ($Nombre -notmatch '^[a-z0-9_-]{1,32}$') { throw "Nombre de instancia invalido: '$Nombre' (minusculas, numeros, - y _)." }
    $script:InstanciaActiva = $Nombre
    $script:ConfigDir = Join-Path $Root "instancias\$Nombre"
    $script:ServablesDir = Join-Path $ConfigDir 'servables'
    $script:RunDir = Join-Path $ConfigDir 'run'
    $script:LogsDir = Join-Path $ConfigDir 'logs'
    if ($Puerto) {
        $Versions.processes.main.port = $Puerto
        $Versions.processes.stt.port = $Puerto + 1
    }
}

function Get-NombreInstancia { if ($InstanciaActiva) { $InstanciaActiva } else { 'por defecto' } }

# Candado de la instancia activa: un solo run, stop o cambio de modelo a la vez. Lo suelta Unlock-Instancia o el fin
# del proceso. Enter-Candado devuelve si lo tomo; Lock-Instancia sale con 3 si esta ocupado.
function Enter-Candado {
    New-Item -ItemType Directory -Force $RunDir | Out-Null
    try {
        $script:CandadoInstancia = [IO.File]::Open((Join-Path $RunDir 'instancia.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        return $true
    } catch { return $false }
}

function Write-Ocupada {
    Write-Host "[ovms] La instancia $(Get-NombreInstancia) esta ocupada por otra operacion." -ForegroundColor Red
}

function Lock-Instancia {
    if (-not (Enter-Candado)) { Write-Ocupada; exit 3 }
}

function Unlock-Instancia {
    if ($script:CandadoInstancia) { $script:CandadoInstancia.Dispose(); $script:CandadoInstancia = $null }
}

# El supervisor de un proceso de la instancia activa sigue vivo segun su .pid.
function Test-Supervisor([string]$Name) {
    $pidFile = Join-Path $RunDir "$Name.supervisor.pid"
    if (-not (Test-Path $pidFile)) { return $false }
    $id = [int](Get-Content $pidFile -TotalCount 1 -ErrorAction SilentlyContinue)
    if (-not $id) { return $false }
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    return [bool]($p -and $p.ProcessName -eq 'powershell')
}

# Algun proceso de la instancia activa (main o stt) escucha o tiene su supervisor vivo.
function Test-InstanciaViva {
    foreach ($n in 'main', 'stt') {
        if ((Test-Port $Versions.processes.$n.port) -or (Test-Supervisor $n)) { return $true }
    }
    return $false
}

function Test-Port([int]$Port) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $r = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $r.AsyncWaitHandle.WaitOne(500)) { return $false }
        $c.EndConnect($r)
        return $true
    } catch { return $false } finally { $c.Close() }
}

# Un modelo bajado entero: cada .xml con su .bin no vacio y sin un ovms --pull a medias (la marca <modelo>.lfswip al
# lado y partes *lfs_part adentro). Que haya un .xml no alcanza: un pull cortado deja completos los archivos chicos y el
# .bin grande vacio.
function Test-ModeloCompleto([string]$Dir) {
    if (-not (Test-Path $Dir) -or (Test-Path "$Dir.lfswip")) { return $false }
    if (@(Get-ChildItem $Dir -Recurse -File -Filter '*lfs_part' -ErrorAction SilentlyContinue).Count -gt 0) { return $false }
    $xml = @(Get-ChildItem $Dir -Recurse -File -Filter '*.xml' -ErrorAction SilentlyContinue)
    if ($xml.Count -eq 0) { return $false }
    foreach ($x in $xml) {
        $bin = [IO.Path]::ChangeExtension($x.FullName, '.bin')
        if (-not (Test-Path $bin) -or (Get-Item $bin).Length -eq 0) { return $false }
    }
    return $true
}

# Deja un modelo de versions.json entero en $ModelsDir: copiado de -ModelsFrom o bajado con ovms --pull (requiere
# setupvars.ps1 cargado). Un pull cortado lo reanuda OVMS por su marca .lfswip; lo que quedo a medias por otro medio
# OVMS lo daria por bajado ("Path already exists"), asi que se borra antes. $Cancelar se consulta cada segundo durante
# la descarga: si devuelve $true, se corta el pull (queda reanudable) y se lanza 'cancelado'.
function Install-Modelo($Modelo, [string]$ModelsFrom, [scriptblock]$Cancelar) {
    $name = $Modelo.id.Split('/')[1]
    $dest = Join-Path $ModelsDir $name
    if (Test-ModeloCompleto $dest) {
        Write-Host "[instalar] Modelo presente: $name"
        return
    }
    $local = $null
    if ($ModelsFrom) {
        $local = @((Join-Path $ModelsFrom $name), (Join-Path $ModelsFrom "OpenVINO\$name")) |
            Where-Object { Test-Path $_ } | Select-Object -First 1
    }
    if ($local) {
        Write-Host "[instalar] Copiando $name desde $local"
        # robocopy soporta rutas de mas de 260 caracteres; la historia .git del modelo no hace falta.
        & robocopy.exe $local $dest /E /XD .git /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "No se pudo copiar $name desde $local (robocopy $LASTEXITCODE)." }
    } else {
        # Dos pulls sobre la misma carpeta se pisan: si otro proceso ya baja este modelo, no se toca nada.
        $repo = Join-Path $Root 'models'
        $otro = @(Get-CimInstance Win32_Process -Filter "Name='ovms.exe'" | Where-Object {
            "$($_.CommandLine)" -match "--pull\s.*--source_model\s+$([regex]::Escape($Modelo.id))\s" -and
            "$($_.CommandLine)".Contains($repo) })
        if ($otro.Count) { throw "Ya hay una descarga de $($Modelo.id) en curso (ovms.exe PID $($otro.ProcessId -join ', ')); espera a que termine o detenela." }
        if ((Test-Path $dest) -and -not (Test-Path "$dest.lfswip")) {
            Write-Host "[instalar] $name quedo a medias: se baja de nuevo"
            Remove-Item $dest -Recurse -Force
        } elseif (Test-Path $dest) {
            Write-Host "[instalar] Retomando la descarga cortada de $name"
        } else {
            Write-Host "[instalar] Descargando $($Modelo.id)..."
        }
        $p = Start-Process -FilePath (Join-Path $OvmsDir 'ovms.exe') -NoNewWindow -PassThru -ArgumentList (
            "--pull --source_model $($Modelo.id) --model_repository_path `"$(Join-Path $Root 'models')`" " +
            "--model_name $name $(@($Modelo.pull) -join ' ')")
        $null = $p.Handle
        while (-not $p.WaitForExit(1000)) {
            if ($Cancelar -and (& $Cancelar)) {
                & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
                throw 'cancelado'
            }
        }
        if ($p.ExitCode -ne 0) { throw "No se pudo descargar $($Modelo.id) (ovms --pull $($p.ExitCode))." }
    }
    if (-not (Test-ModeloCompleto $dest)) { throw "$name quedo incompleto; volve a ejecutar la instalacion para retomarlo." }
}

# Procesos ovms.exe que no pertenecen a esta instalacion. Con uno vivo no se arranca nada:
# dos procesos sobre la NPU tumbaron el servidor en las pruebas.
function Get-ForeignOvms {
    Get-CimInstance Win32_Process -Filter "Name='ovms.exe'" |
        Where-Object { -not $_.ExecutablePath -or -not $_.ExecutablePath.StartsWith($OvmsDir, [StringComparison]::OrdinalIgnoreCase) }
}

function Assert-NoForeignOvms {
    $f = @(Get-ForeignOvms)
    if ($f.Count -gt 0) {
        Write-Host "[ovms] Hay otro ovms.exe en marcha que no es de esta instalacion (PID $($f.ProcessId -join ', '))." -ForegroundColor Red
        Write-Host "[ovms] Cerralo antes de continuar: nunca dos procesos sobre la NPU." -ForegroundColor Red
        exit 2
    }
}

function Get-ServableStates([int]$Port) {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/config" -TimeoutSec 3
    } catch { return $null }
    $out = @{}
    foreach ($p in $r.PSObject.Properties) { $out[$p.Name] = $p.Value.model_version_status[0] }
    return $out
}

# Espera a que los servables del proceso queden AVAILABLE. Devuelve $true, o $false al tope o antes si no van a
# quedar:
# - un servable en LOADING con FAILED_PRECONDITION (OVMS 2026.4.1 con un modelo que no se puede leer);
# - con $Proceso (un ovms.exe lanzado sin supervisor), ese proceso termino;
# - sin $Proceso, el supervisor no esta vivo: se rindio (con un dispositivo inexistente ovms.exe termina en unos 5 s
#   sin dejar el servable en error, y el supervisor borra su .pid tras 3 caidas) o no arranco en 30 s.
# $Paso, si se pasa, se llama en cada vuelta con los segundos transcurridos; si devuelve $true, se deja de esperar.
function Wait-Servables([string]$Name, [int]$TimeoutSec, $Proceso, [scriptblock]$Paso) {
    $proc = $Versions.processes.$Name
    $t = Get-Date
    $visto = $false
    while (($seg = ((Get-Date) - $t).TotalSeconds) -lt $TimeoutSec) {
        if ($Paso -and (& $Paso $seg)) { Write-Host ''; return $false }
        $s = Get-ServableStates $proc.port
        if ($s) {
            $roto = @($proc.servables | Where-Object { $s[$_] -and $s[$_].status.error_code -eq 'FAILED_PRECONDITION' })
            if ($roto.Count) { Write-Host "`n[ovms] ${Name}: $($roto -join ', ') no se pudo cargar (FAILED_PRECONDITION)."; return $false }
            $ok = @($proc.servables | Where-Object { $s[$_] -and $s[$_].state -eq 'AVAILABLE' }).Count
            Write-Host ("`r[ovms] {0}: {1}/{2} servables listos ({3:N0} s)   " -f $Name, $ok, $proc.servables.Count, $seg) -NoNewline
            if ($ok -eq $proc.servables.Count) { Write-Host ''; return $true }
        }
        if ($Proceso) {
            if ($Proceso.HasExited) { Write-Host "`n[ovms] ${Name}: el proceso termino."; return $false }
        } elseif (Test-Supervisor $Name) {
            $visto = $true
        } elseif ($visto -or $seg -ge 30) {
            Write-Host "`n[ovms] ${Name}: el supervisor $(if ($visto) { 'se rindio' } else { 'no arranco' })."
            return $false
        }
        Start-Sleep -Seconds 2
    }
    Write-Host ''
    return $false
}

# Deshace un cambio de modelo que no termino (marca run\cambio de modelo.ps1): instancia.json vuelve al anterior (o se
# borra si no habia), se detiene main y se regeneran los servables. Lo usan modelo.ps1 al fallar y run.ps1 cuando
# encuentra la marca de un cambio cortado. No relanza main.
function Restore-Cambio {
    $marca = Join-Path $RunDir 'cambio'
    $ruta = Join-Path $ConfigDir 'instancia.json'
    $primera = $false
    try { $primera = [bool]([IO.File]::ReadAllText($marca) | ConvertFrom-Json).primera } catch {}
    if ($primera) { Remove-Item $ruta -Force -ErrorAction SilentlyContinue }
    elseif (Test-Path "$ruta.anterior") { Invoke-Reemplazo "$ruta.anterior" $ruta '' }
    Stop-OvmsProcess main
    for ($i = 0; $i -lt 10 -and (Test-Port $Versions.processes.main.port); $i++) { Start-Sleep -Seconds 1 }
    $leida = Read-Instancia
    if ($leida.Estado -eq 'corrupto') { Move-InstanciaCorrupta $leida.Motivo }
    Update-Servables $leida.Valores
    Remove-Item $marca -Force -ErrorAction SilentlyContinue
}

function Stop-OvmsProcess([string]$Name) {
    $pidFile = Join-Path $RunDir "$Name.supervisor.pid"
    if (Test-Path $pidFile) {
        $sp = [int](Get-Content $pidFile)
        Stop-Process -Id $sp -Force -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    }
    # Sin el .pid, el supervisor vivo relanzaria ovms.exe: tambien se lo busca por su linea de comandos, solo el de
    # esta instancia.
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match "supervise\.ps1`"? -Name $Name\b" -and $(
            if ($InstanciaActiva) { $_.CommandLine -match "-Instancia $InstanciaActiva\b" } else { $_.CommandLine -notmatch '-Instancia ' }) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -Confirm:$false -ErrorAction SilentlyContinue }
    $port = $Versions.processes.$Name.port
    Get-CimInstance Win32_Process -Filter "Name='ovms.exe'" |
        Where-Object { $_.CommandLine -match "--rest_port $port\b" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -Confirm:$false -ErrorAction SilentlyContinue }
}
