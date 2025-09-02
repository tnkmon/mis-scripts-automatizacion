<#
.SYNOPSIS
  Instala todas las RSAT disponibles en Windows 11/10, descargando desde Windows Update,
  deshabilitando temporalmente WSUS y restaurando la configuración original al terminar.

.NOTES
  Ejecutar como Administrador.
  Genera un log en %TEMP%\Instalar-RSAT.log
#>

# Verificar privilegios de administrador
$currUser = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($currUser)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "Ejecute PowerShell como Administrador."
    exit 1
}

$ErrorActionPreference = 'Stop'

# Iniciar transcript (log)
$logPath = Join-Path $env:TEMP "Instalar-RSAT_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
Start-Transcript -Path $logPath -Append | Out-Null

Write-Host "=== Instalar RSAT desde Windows Update (bypass WSUS temporal) ===" -ForegroundColor Cyan

# Rutas de claves de registro
$WUKey   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$SrvKey  = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Servicing'

# Guardar estado original
$original = [ordered]@{
    WUKeyExists          = (Test-Path $WUKey)
    SrvKeyExists         = (Test-Path $SrvKey)
    UseWUServer          = $null
    UseWindowsUpdate     = $null
}

if ($original.WUKeyExists) {
    try { $original.UseWUServer = (Get-ItemProperty -Path $WUKey -Name UseWUServer -ErrorAction SilentlyContinue).UseWUServer } catch {}
}
if ($original.SrvKeyExists) {
    try { $original.UseWindowsUpdate = (Get-ItemProperty -Path $SrvKey -Name UseWindowsUpdate -ErrorAction SilentlyContinue).UseWindowsUpdate } catch {}
}

# Función para reiniciar servicios de actualización
function Restart-UpdateServices {
    $svc = 'wuauserv','bits','DoSvc'
    foreach ($s in $svc) {
        try {
            $service = Get-Service -Name $s -ErrorAction SilentlyContinue
            if ($service) {
                if ($service.Status -eq 'Running') {
                    Stop-Service -Name $s -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {}
    }
    foreach ($s in $svc) {
        try { Start-Service -Name $s -ErrorAction SilentlyContinue } catch {}
    }
}

# Aplicar bypass de WSUS y permitir WU directo
Write-Host "`n[1/4] Preparando sistema para descargar desde Windows Update..." -ForegroundColor Yellow
try {
    if (-not (Test-Path $WUKey)) { New-Item -Path $WUKey -Force | Out-Null }
    New-ItemProperty -Path $WUKey -Name UseWUServer -Value 0 -PropertyType DWord -Force | Out-Null

    if (-not (Test-Path $SrvKey)) { New-Item -Path $SrvKey -Force | Out-Null }
    # 2 = Permitir descargar características opcionales/reparación directamente desde Windows Update
    New-ItemProperty -Path $SrvKey -Name UseWindowsUpdate -Value 2 -PropertyType DWord -Force | Out-Null

    Restart-UpdateServices
    Write-Host "Bypass WSUS aplicado temporalmente. Servicios de actualización reiniciados." -ForegroundColor Green
}
catch {
    Stop-Transcript | Out-Null
    throw
}

$overallRestartNeeded = $false
$results = @()

try {
    # Enumerar RSAT disponibles
    Write-Host "`n[2/4] Consultando características RSAT disponibles..." -ForegroundColor Yellow
    $capabilities = Get-WindowsCapability -Online |
        Where-Object { $_.Name -like 'RSAT*' }

    if (-not $capabilities) {
        Write-Warning "No se encontraron capacidades RSAT en este sistema."
        return
    }

    $toInstall = $capabilities | Where-Object { $_.State -eq 'NotPresent' }

    if (-not $toInstall) {
        Write-Host "Todas las RSAT ya están instaladas." -ForegroundColor Green
    } else {
        Write-Host ("Se instalarán {0} capacidades RSAT..." -f $toInstall.Count) -ForegroundColor Cyan

        # Instalar una por una para mayor control/registro
        $i = 0
        foreach ($cap in $toInstall) {
            $i++
            Write-Host ("[{0}/{1}] Instalando: {2}" -f $i, $toInstall.Count, $cap.Name) -ForegroundColor White
            try {
                $res = Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop
                $overallRestartNeeded = $overallRestartNeeded -or ($res.RestartNeeded -eq $true)

                $results += [PSCustomObject]@{
                    Capability     = $cap.Name
                    InitialState   = $cap.State
                    FinalState     = $res.State
                    RestartNeeded  = [bool]$res.RestartNeeded
                    Success        = $true
                    Message        = ''
                }
                Write-Host ("     ✔ Instalado => Estado: {0} | Reinicio: {1}" -f $res.State, $res.RestartNeeded) -ForegroundColor Green
            }
            catch {
                $results += [PSCustomObject]@{
                    Capability     = $cap.Name
                    InitialState   = $cap.State
                    FinalState     = 'Failed'
                    RestartNeeded  = $false
                    Success        = $false
                    Message        = $_.Exception.Message
                }
                Write-Host ("     ✖ Error: {0}" -f $_.Exception.Message) -ForegroundColor Red
            }
        }
    }

    # Verificar estado final
    Write-Host "`n[3/4] Verificando estado final de RSAT..." -ForegroundColor Yellow
    $final = Get-WindowsCapability -Online | Where-Object { $_.Name -like 'RSAT*' } |
        Select-Object Name, State | Sort-Object Name

    # Imprimir resumen
    Write-Host "`nResumen de instalación:" -ForegroundColor Cyan
    $results | Sort-Object Capability | Format-Table -AutoSize

    Write-Host "`nEstado final de capacidades RSAT:" -ForegroundColor Cyan
    $final | Format-Table -AutoSize
}
finally {
    # Restaurar configuración original
    Write-Host "`n[4/4] Restaurando configuración original de WSUS y políticas..." -ForegroundColor Yellow
    try {
        if ($null -ne $original.UseWUServer) {
            Set-ItemProperty -Path $WUKey -Name UseWUServer -Value $original.UseWUServer -Type DWord -Force | Out-Null
        } else {
            # Si no existía antes, eliminar para no dejar rastro
            Remove-ItemProperty -Path $WUKey -Name UseWUServer -ErrorAction SilentlyContinue
        }

        if ($null -ne $original.UseWindowsUpdate) {
            Set-ItemProperty -Path $SrvKey -Name UseWindowsUpdate -Value $original.UseWindowsUpdate -Type DWord -Force | Out-Null
        } else {
            Remove-ItemProperty -Path $SrvKey -Name UseWindowsUpdate -ErrorAction SilentlyContinue
        }

        Restart-UpdateServices
        Write-Host "Configuración restaurada correctamente." -ForegroundColor Green
    }
    catch {
        Write-Warning "No se pudo restaurar completamente la configuración: $($_.Exception.Message)"
    }

    Stop-Transcript | Out-Null
    Write-Host "`nLog guardado en: $logPath" -ForegroundColor DarkCyan

    if ($overallRestartNeeded) {
        Write-Host "`n⚠️  Se requiere reiniciar el equipo para completar la instalación." -ForegroundColor Yellow
    } else {
        Write-Host "`n✅ No se requiere reinicio." -ForegroundColor Green
    }
}
