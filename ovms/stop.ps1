# Detiene los procesos de OVMS de esta instalacion: primero el supervisor, luego ovms.exe.
#   -Name main|stt|tts   detiene solo ese proceso
#   -Instancia <nombre> -Puerto <n>   detiene solo esa instancia (los mismos valores con que se lanzo)
#   -SinCandado          interno: lo usa modelo.ps1, que ya tiene el candado de la instancia
# Si la instancia esta ocupada (un cambio de modelo en curso), le pide cancelar con run\cancelar y espera hasta 60 s a
# que vuelva al modelo anterior y suelte el candado; despues detiene. Si no lo suelta, termina el modelo.ps1 de la marca
# de cambio (solo si es el de esta instancia) y la descarga que lanzo, vuelve al anterior y detiene.
param([ValidateSet('main', 'stt', 'tts')][string]$Name, [string]$Instancia, [int]$Puerto, [switch]$SinCandado)

. (Join-Path $PSScriptRoot 'common.ps1')

# El proceso es un powershell que corre modelo.ps1 de la instancia activa (directo o relanzado con -EncodedCommand).
function Test-ModeloDeInstancia($Proceso) {
    if (-not $Proceso -or $Proceso.Name -ne 'powershell.exe' -or -not $InstanciaActiva) { return $false }
    $linea = "$($Proceso.CommandLine)"
    if ($linea -match '-EncodedCommand\s+(\S+)') {
        try { $linea = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) } catch { return $false }
    }
    return $linea -match '\\modelo\.ps1' -and $linea -match "-Instancia\s+'?$([regex]::Escape($InstanciaActiva))'?(\s|$)"
}

# Termina el modelo.ps1 que tiene la instancia (el PID de la marca de cambio; sin marca, el que corre para esta
# instancia) y los run.ps1 o stop.ps1 que lanzo, toma el candado y, si quedo la marca, vuelve al modelo anterior.
# Devuelve si pudo.
function Stop-CambioColgado {
    $marca = Join-Path $RunDir 'cambio'
    $duenos = @()
    try { $duenos = @(Get-CimInstance Win32_Process -Filter "ProcessId=$([int]([IO.File]::ReadAllText($marca) | ConvertFrom-Json).pid)") } catch {}
    if (-not $duenos.Count) { $duenos = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'") }
    $duenos = @($duenos | Where-Object { Test-ModeloDeInstancia $_ })
    if (-not $duenos.Count) { return $false }
    foreach ($d in $duenos) {
        Write-Host "[ovms] El cambio de modelo (PID $($d.ProcessId)) no solto la instancia en 60 s: se termina y se vuelve al anterior." -ForegroundColor Yellow
        $hijos = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($d.ProcessId) AND Name='powershell.exe'" |
            Where-Object { $_.CommandLine -match '\\(run|stop)\.ps1.*-SinCandado' })
        # La descarga que lanzo Install-Modelo: si queda huerfana, sigue escribiendo en models y otro cambio la pisaria.
        foreach ($padre in @($d) + $hijos) {
            Get-CimInstance Win32_Process -Filter "ParentProcessId=$($padre.ProcessId) AND Name='ovms.exe'" |
                Where-Object { "$($_.CommandLine)" -match '--pull(\s|$)' } |
                ForEach-Object { & taskkill.exe /PID $_.ProcessId /T /F 2>&1 | Out-Null }
        }
        $hijos | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -Confirm:$false -ErrorAction SilentlyContinue }
        Stop-Process -Id $d.ProcessId -Force -Confirm:$false -ErrorAction SilentlyContinue
    }
    for ($i = 0; $i -lt 10 -and -not (Enter-Candado); $i++) { Start-Sleep -Seconds 1 }
    if (-not $script:CandadoInstancia) { return $false }
    if (Test-Path $marca) { Restore-Cambio }
    return $true
}
if ($Instancia) {
    if (-not $Puerto) { Write-Host '[ovms] -Instancia necesita -Puerto.' -ForegroundColor Red; exit 1 }
    Use-Instancia $Instancia $Puerto
}
if (-not $SinCandado -and -not (Enter-Candado)) {
    $cancelar = Join-Path $RunDir 'cancelar'
    Set-Content -Path $cancelar -Value $PID
    Write-Host "[ovms] La instancia $(Get-NombreInstancia) esta ocupada: se cancela la operacion en curso (hasta 60 s)."
    $t = Get-Date
    while (-not (Enter-Candado)) {
        if (((Get-Date) - $t).TotalSeconds -ge 60) {
            Remove-Item $cancelar -Force -ErrorAction SilentlyContinue
            if (Stop-CambioColgado) { break }
            Write-Ocupada
            exit 3
        }
        Start-Sleep -Seconds 1
    }
    Remove-Item $cancelar -Force -ErrorAction SilentlyContinue
}
$nombres = if ($Name) { @($Name) } elseif ($Instancia) { @('main', 'stt') } else { @('main', 'stt', 'tts') }
foreach ($n in $nombres) { Stop-OvmsProcess $n }
Start-Sleep -Seconds 2
Write-Host "[ovms] Detenido: $($nombres -join ', ')$(if ($Instancia) { " de la instancia $Instancia" })."
exit 0
