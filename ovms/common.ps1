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

# Grafos de cada servable, generados desde las plantillas del repo en $ServablesDir.
function Write-Servables {
    $models = $ModelsDir.Replace('\', '/')
    $cache = $CacheDir.Replace('\', '/')
    foreach ($g in Get-ChildItem (Join-Path $PSScriptRoot 'graphs') -Directory) {
        $dir = Join-Path $ServablesDir $g.Name
        New-Item -ItemType Directory -Force $dir | Out-Null
        $txt = (Get-Content (Join-Path $g.FullName 'graph.pbtxt') -Raw).Replace('{{MODELS}}', $models).Replace('{{CACHE}}', $cache)
        [IO.File]::WriteAllText((Join-Path $dir 'graph.pbtxt'), $txt)
    }
}

function Write-Configs {
    $mapas = [ordered]@{
        'config_main.json'    = @{ llm = 'llm'; embed = 'embed'; 'embed-ingest' = 'embed-ingest' }
        'config_stt.json'     = @{ whisper = 'whisper' }
        'config_stt_gpu.json' = @{ whisper = 'whisper-gpu' }
        'config_tts.json'     = @{ kokoro = 'kokoro' }
    }
    foreach ($archivo in $mapas.Keys) {
        $list = foreach ($k in $mapas[$archivo].Keys) {
            @{ config = @{ name = $k; base_path = (Join-Path $ServablesDir $mapas[$archivo][$k]).Replace('\', '/') } }
        }
        $json = @{ model_config_list = @($list) } | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText((Join-Path $ConfigDir $archivo), $json)
    }
}

# Instancia propia de una demo (-Instancia): su configuracion, sus grafos, sus registros y sus puertos (main en $Puerto,
# stt en $Puerto + 1) en instancias\<nombre>. Comparte con las demas el binario, los modelos y la cache de compilacion,
# y la deja detener sin tocar la de otra demo. La primera vez se arma desde las plantillas.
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
    foreach ($d in $ServablesDir, $RunDir, $LogsDir) { New-Item -ItemType Directory -Force $d | Out-Null }
    if (-not (Test-Path (Join-Path $ConfigDir 'config_main.json'))) {
        Write-Servables
        Write-Configs
        Write-Host "[ovms] Instancia '$Nombre' creada en $ConfigDir"
    }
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
# OVMS lo daria por bajado ("Path already exists"), asi que se borra antes.
function Install-Modelo($Modelo, [string]$ModelsFrom) {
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
        if ((Test-Path $dest) -and -not (Test-Path "$dest.lfswip")) {
            Write-Host "[instalar] $name quedo a medias: se baja de nuevo"
            Remove-Item $dest -Recurse -Force
        } elseif (Test-Path $dest) {
            Write-Host "[instalar] Retomando la descarga cortada de $name"
        } else {
            Write-Host "[instalar] Descargando $($Modelo.id)..."
        }
        & ovms --pull --source_model $Modelo.id --model_repository_path (Join-Path $Root 'models') --model_name $name @($Modelo.pull)
        if ($LASTEXITCODE -ne 0) { throw "No se pudo descargar $($Modelo.id)." }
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
    foreach ($p in $r.PSObject.Properties) { $out[$p.Name] = $p.Value.model_version_status[0].state }
    return $out
}

# Espera a que los servables del proceso queden AVAILABLE. Devuelve $true o $false.
function Wait-Servables([string]$Name, [int]$TimeoutSec) {
    $proc = $Versions.processes.$Name
    $t = Get-Date
    while (((Get-Date) - $t).TotalSeconds -lt $TimeoutSec) {
        $s = Get-ServableStates $proc.port
        if ($s) {
            $ok = @($proc.servables | Where-Object { $s[$_] -eq 'AVAILABLE' }).Count
            Write-Host ("`r[ovms] {0}: {1}/{2} servables listos ({3:N0} s)   " -f $Name, $ok, $proc.servables.Count, ((Get-Date) - $t).TotalSeconds) -NoNewline
            if ($ok -eq $proc.servables.Count) { Write-Host ''; return $true }
        }
        Start-Sleep -Seconds 2
    }
    Write-Host ''
    return $false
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
