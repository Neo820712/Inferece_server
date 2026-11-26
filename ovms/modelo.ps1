# Cambia el modelo de lenguaje (grafo llm) de una instancia: lo baja si falta, reescribe instancia.json y el grafo,
# reinicia main y espera a que cargue. Si algo falla, vuelve al modelo anterior.
#   -Instancia <nombre> -Puerto <n>   la instancia (main en n, stt en n+1); stt sigue en marcha durante el cambio
#   -Modelo OpenVINO/<id>             solo modelos OpenVINO/*-int4-ov ya convertidos
#   -ToolParser x -ReasoningParser y  parsers del grafo llm (sin ellos, OVMS los detecta)
#   -PluginConfig <json>              plugin_config del grafo llm (sin el, el de fabrica)
#   -Dispositivo GPU.N                dispositivo de llm y embed-ingest (sin el, el guardado)
#   -DescargaGB <n>                   tamano de la descarga; obligatorio si el modelo no esta bajado
#   -SoloBajar                        baja el modelo y termina, sin tocar la instancia
#   -Desacoplado                      se relanza fuera del arbol de procesos de quien lo llama y escribe su salida en
#                                     instancias\<nombre>\logs\modelo.log
#   -MargenGB <n>                     solo para pruebas: disco libre exigido ademas de la descarga (2 por defecto)
#   -Raiz, -Registro                  internos de -Desacoplado
# Codigos: 0 listo con el modelo nuevo; 1 fallo y quedo el anterior; 2 faltan datos o no hay disco; 3 instancia
# ocupada. La ultima linea de la salida es siempre "[modelo] fin <codigo>".
param([Parameter(Mandatory)][string]$Instancia, [Parameter(Mandatory)][int]$Puerto, [Parameter(Mandatory)][string]$Modelo,
      [string]$ToolParser, [string]$ReasoningParser, [string]$PluginConfig,
      [ValidatePattern('^(CPU|GPU(\.[0-9]{1,2})?)$')][string]$Dispositivo,
      [double]$DescargaGB, [switch]$SoloBajar, [switch]$Desacoplado, [double]$MargenGB = 2,
      [string]$Raiz, [switch]$Registro)

# El proceso relanzado no hereda el entorno de quien lo llamo: la instalacion llega como -Raiz.
if ($Raiz) {
    if ((Split-Path $Raiz -Leaf) -ne 'InferenceServer') { Write-Host "[modelo] error: -Raiz invalida: $Raiz"; Write-Host '[modelo] fin 2'; exit 2 }
    $env:LOCALAPPDATA = Split-Path $Raiz -Parent
}
. (Join-Path $PSScriptRoot 'common.ps1')
$ErrorActionPreference = 'Stop'
$registroModelo = $null

function Say([string]$Texto) {
    Write-Host $Texto
    # AppendAllText y no Add-Content: Add-Content falla si otro proceso esta leyendo el registro con Get-Content.
    if ($registroModelo) { [IO.File]::AppendAllText($registroModelo, "$Texto`r`n", [Text.Encoding]::UTF8) }
}

function Exit-Modelo([int]$Codigo) {
    Say "[modelo] fin $Codigo"
    Unlock-Instancia
    exit $Codigo
}

# Corre run.ps1 o stop.ps1 de esta instancia en otro proceso, con su salida en la de este. Devuelve su codigo.
function Invoke-Ovms([string]$Script, [string[]]$Mas) {
    $ErrorActionPreference = 'Continue'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot $Script) -Instancia $Instancia `
        -Puerto $Puerto -SinCandado @Mas 2>&1 | ForEach-Object { Say "$_" }
    return $LASTEXITCODE
}

$script:cancelado = $false
$cancelar = { if (Test-Path (Join-Path $RunDir 'cancelar')) { $script:cancelado = $true }; $script:cancelado }

try { Use-Instancia $Instancia $Puerto } catch { Say "[modelo] error: $_"; Exit-Modelo 2 }
$log = Join-Path $LogsDir 'modelo.log'

# El candado antes que nada: con otra operacion en curso no se toca su registro. Con -Desacoplado lo toma primero el
# que llama (para validar y avisar 3 enseguida) y despues el relanzado, que empieza el registro con su PID. El
# relanzado espera hasta 5 s a que el que llama lo suelte.
$tomado = Enter-Candado
for ($t = Get-Date; $Registro -and -not $tomado -and ((Get-Date) - $t).TotalSeconds -lt 5; $tomado = Enter-Candado) {
    Start-Sleep -Milliseconds 100
}
if (-not $tomado) { Write-Ocupada; Say "[modelo] error: la instancia $Instancia esta ocupada"; Exit-Modelo 3 }
if ($Registro -or $Desacoplado) {
    New-Item -ItemType Directory -Force $LogsDir | Out-Null
    [IO.File]::WriteAllText($log, "[modelo] inicio (PID $PID)`r`n", [Text.Encoding]::UTF8)
    $registroModelo = $log
}

# Valores nuevos: los de la instancia con el modelo, sus parsers y su plugin_config.
$valores = (Read-Instancia).Valores
$valores.llm = $Modelo
$valores.tool_parser = if ($ToolParser) { $ToolParser } else { $null }
$valores.reasoning_parser = if ($ReasoningParser) { $ReasoningParser } else { $null }
$valores.plugin_config = (Get-InstanciaDeFabrica).plugin_config
if ($PluginConfig) {
    try { $valores.plugin_config = $PluginConfig | ConvertFrom-Json } catch { Say "[modelo] error: -PluginConfig no es JSON"; Exit-Modelo 2 }
}
if ($Dispositivo) { $valores.device = $Dispositivo }
$motivo = Test-ValoresInstancia $valores
if (-not $motivo -and $Modelo -notmatch '-int4-ov$') { $motivo = "solo modelos OpenVINO/*-int4-ov: '$Modelo'" }
if ($motivo) { Say "[modelo] error: $motivo"; Exit-Modelo 2 }
if (-not (Test-Path (Join-Path $OvmsDir 'ovms.exe'))) { Say '[modelo] error: el servidor no esta instalado'; Exit-Modelo 2 }

if ($Desacoplado) {
    $comando = "& '$($PSCommandPath.Replace("'", "''"))' -Instancia '$Instancia' -Puerto $Puerto -Modelo '$Modelo' " +
        "-Raiz '$($Root.Replace("'", "''"))' -Registro -MargenGB $MargenGB"
    foreach ($k in 'ToolParser', 'ReasoningParser', 'PluginConfig', 'Dispositivo', 'DescargaGB') {
        if ($PSBoundParameters.ContainsKey($k)) { $comando += " -$k '$($PSBoundParameters[$k])'" }
    }
    if ($SoloBajar) { $comando += ' -SoloBajar' }
    $cifrado = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($comando))
    $inicio = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $cifrado"
        ProcessStartupInformation = $inicio }
    if ($r.ReturnValue -ne 0) { Say "[modelo] error: no se pudo relanzar (Win32_Process.Create $($r.ReturnValue))"; Exit-Modelo 1 }
    # El handle del relanzado antes de soltar el candado: mientras no lo suelte, el relanzado no puede terminar con 3 y
    # su codigo de salida queda a mano aunque termine enseguida.
    $hijo = Get-Process -Id $r.ProcessId -ErrorAction SilentlyContinue
    if ($hijo) { $null = $hijo.Handle }
    $registroModelo = $null
    Unlock-Instancia
    # Vuelve cuando el relanzado tomo el candado (su primera linea en el registro) o termino sin tomarlo.
    $t = Get-Date
    while ($true) {
        $primera = $null
        try {
            $f = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite, Delete')
            try { $primera = (New-Object IO.StreamReader($f)).ReadLine() } finally { $f.Dispose() }
        } catch {}
        if ($primera -eq "[modelo] inicio (PID $($r.ProcessId))") {
            Write-Host "[modelo] desacoplado en el PID $($r.ProcessId); la salida va a $log"
            exit 0
        }
        if (-not $hijo -or $hijo.HasExited) {
            $c = if ($hijo -and $null -ne $hijo.ExitCode) { $hijo.ExitCode } else { 1 }
            Write-Host "[modelo] error: el proceso relanzado termino sin empezar$(if ($c -eq 3) { ': la instancia esta ocupada' })"
            Write-Host "[modelo] fin $c"
            exit $c
        }
        if (((Get-Date) - $t).TotalSeconds -ge 30) {
            Write-Host "[modelo] error: el proceso relanzado (PID $($r.ProcessId)) no empezo en 30 s"
            Write-Host '[modelo] fin 1'
            exit 1
        }
        Start-Sleep -Milliseconds 200
    }
}

Remove-Item (Join-Path $RunDir 'cancelar') -Force -ErrorAction SilentlyContinue
$t0 = Get-Date
$marca = Join-Path $RunDir 'cambio'
$ruta = Join-Path $ConfigDir 'instancia.json'

try {
    # 1. Disco y descarga
    $nombre = $Modelo.Split('/')[1]
    $dest = Join-Path $ModelsDir $nombre
    if (-not (Test-ModeloCompleto $dest)) {
        if (-not $DescargaGB) { Say "[modelo] error: $nombre no esta bajado y falta -DescargaGB"; Exit-Modelo 2 }
        New-Item -ItemType Directory -Force $ModelsDir | Out-Null
        $unidad = (Get-Item $ModelsDir).PSDrive
        $libre = (Get-PSDrive $unidad.Name).Free / 1GB
        $falta = $DescargaGB + $MargenGB - $libre
        if ($falta -gt 0) { Say ("[modelo] error: Faltan {0:N1} GB libres en {1}:" -f $falta, $unidad.Name); Exit-Modelo 2 }
        Say "[modelo] bajando $Modelo ($DescargaGB GB)"
        . (Join-Path $OvmsDir 'setupvars.ps1') | Out-Null
        try {
            Install-Modelo ([pscustomobject]@{ id = $Modelo; pull = @('--task', 'text_generation', '--target_device', 'GPU') }) '' $cancelar
        } catch {
            if ($script:cancelado) { Say '[modelo] error: cancelado durante la descarga; queda el modelo anterior'; Exit-Modelo 1 }
            Say "[modelo] error: $_"; Exit-Modelo 1
        }
    }
    if ($SoloBajar) { Say "[modelo] listo en $([int]((Get-Date) - $t0).TotalSeconds) s (solo bajado)"; Exit-Modelo 0 }
    if (& $cancelar) { Say '[modelo] error: cancelado; queda el modelo anterior'; Exit-Modelo 1 }

    # 2. instancia.json nuevo, guardando el anterior; la marca permite deshacerlo si este proceso muere a mitad.
    $primera = -not (Test-Path $ruta)
    [IO.File]::WriteAllText($marca, ([ordered]@{ destino = $Modelo; pid = $PID; primera = $primera } | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText("$ruta.nuevo", ($valores | ConvertTo-Json -Depth 5))
    if ($primera) { [IO.File]::Move("$ruta.nuevo", $ruta) } else { Invoke-Reemplazo "$ruta.nuevo" $ruta "$ruta.anterior" }

    # 3. main con el modelo nuevo; stt no se toca
    $fallo = $null
    if (& $cancelar) { $fallo = 'cancelado' }
    if (-not $fallo -and (Invoke-Ovms 'stop.ps1' @('-Name', 'main')) -ne 0) { $fallo = 'no se pudo detener main' }
    if (-not $fallo) {
        Update-Servables $valores
        if (& $cancelar) { $fallo = 'cancelado' }
    }
    if (-not $fallo -and (Invoke-Ovms 'run.ps1' @('-Detach')) -ne 0) { $fallo = 'run.ps1 no pudo lanzar main' }
    if (-not $fallo) {
        $tc = Get-Date
        $script:proximo = 10
        $paso = {
            param($seg)
            if ($seg -ge $script:proximo) { Say "[modelo] cargando ($([int]$seg) s)"; $script:proximo += 10 }
            & $cancelar
        }
        Say '[modelo] cargando (0 s)'
        if (Wait-Servables main 900 $null $paso) {
            Remove-Item $marca -Force
            Remove-Item "$ruta.anterior" -Force -ErrorAction SilentlyContinue
            Say "[modelo] listo en $([int]((Get-Date) - $tc).TotalSeconds) s"
            Exit-Modelo 0
        }
        $fallo = if ($script:cancelado) { 'cancelado' } else { "$nombre no quedo disponible (ver $LogsDir\main.log)" }
    }
} catch {
    $fallo = "$_"
    if (-not (Test-Path $marca)) { Say "[modelo] error: $fallo"; Exit-Modelo 1 }
}

# 4. Vuelta al anterior. Cancelado (stop.ps1 espera para detener la instancia): sin relanzar main.
$tv = Get-Date
Say "[modelo] error: $fallo"
Say '[modelo] volviendo al modelo anterior'
try {
    Restore-Cambio
    if (-not (& $cancelar)) {
        $pasoVuelta = { param($seg) & $cancelar }
        if ((Invoke-Ovms 'run.ps1' @('-Detach')) -ne 0 -or -not (Wait-Servables main 900 $null $pasoVuelta)) {
            if ($script:cancelado) { Say '[modelo] cancelado durante la vuelta: el anterior queda restaurado y main se detiene' }
            else { Say "[modelo] error: el modelo anterior no quedo disponible (ver $LogsDir\main.log)" }
        } else {
            Say "[modelo] anterior listo en $([int]((Get-Date) - $tv).TotalSeconds) s"
        }
    } else {
        Say "[modelo] anterior restaurado en $([int]((Get-Date) - $tv).TotalSeconds) s; main queda detenido"
    }
} catch { Say "[modelo] error al volver al anterior: $_" }
Exit-Modelo 1
