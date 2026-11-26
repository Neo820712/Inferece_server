# Detiene los procesos de OVMS de esta instalacion: primero el supervisor, luego ovms.exe.
#   -Name main|stt|tts   detiene solo ese proceso
#   -Instancia <nombre> -Puerto <n>   detiene solo esa instancia (los mismos valores con que se lanzo)
param([ValidateSet('main', 'stt', 'tts')][string]$Name, [string]$Instancia, [int]$Puerto)

. (Join-Path $PSScriptRoot 'common.ps1')
if ($Instancia) {
    if (-not $Puerto) { Write-Host '[ovms] -Instancia necesita -Puerto.' -ForegroundColor Red; exit 1 }
    Use-Instancia $Instancia $Puerto
}
$nombres = if ($Name) { @($Name) } elseif ($Instancia) { @('main', 'stt') } else { @('main', 'stt', 'tts') }
foreach ($n in $nombres) { Stop-OvmsProcess $n }
Start-Sleep -Seconds 2
Write-Host "[ovms] Detenido: $($nombres -join ', ')$(if ($Instancia) { " de la instancia $Instancia" })."
