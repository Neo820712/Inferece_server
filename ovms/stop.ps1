# Detiene los procesos de OVMS de esta instalacion: primero el supervisor, luego ovms.exe.
#   -Name main|stt|tts   detiene solo ese proceso
#   -Instancia <nombre> -Puerto <n>   detiene solo esa instancia (los mismos valores con que se lanzo)
#   -SinCandado          interno: lo usa modelo.ps1, que ya tiene el candado de la instancia
# Si la instancia esta ocupada (un cambio de modelo en curso), le pide cancelar con run\cancelar y espera hasta 60 s a
# que vuelva al modelo anterior y suelte el candado; despues detiene.
param([ValidateSet('main', 'stt', 'tts')][string]$Name, [string]$Instancia, [int]$Puerto, [switch]$SinCandado)

. (Join-Path $PSScriptRoot 'common.ps1')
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
