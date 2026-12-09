Set-StrictMode -Version Latest

# ─── DiskHealth.ps1 ───────────────────────────────────────────────────────────
# Diagnóstico read-only de salud de disco (SMART / wear / predicción de falla).
# Cost-zero: solo lee, no muta, sin proceso residente. Backlog #11→#17.
#
# PCTk ya recolecta Wear/Temp/Health en el snapshot (Telemetry.ps1), pero ahí
# es data plana sin umbral ni alerta. Este módulo: (1) agrega la señal canónica
# de predicción de falla (MSStorageDriver_FailurePredictStatus), (2) evalúa
# umbrales y emite ALERTA accionable, (3) se expone como diagnóstico standalone
# en el menú principal [7].
#
# TRAMPA (research 2026-05-30): un campo vacío NUNCA es "disco sano" — es "no
# reportado por este firmware". Algunos NVMe (Samsung/WD firmware propio)
# devuelven nulos en Wear/Temp. La evaluación lo refleja: Health del disco es
# la señal base; SMART faltante es info, no un OK falso.
#
# Umbrales PROVISIONALES (a validar en HW real — el research multi-LLM no dio
# números exactos; estos son sensatos de industria):
$script:DH_WearWarnPct = 80   # SSD: % de vida consumida estimada
$script:DH_WearCritPct = 90
$script:DH_TempWarnC    = 60   # disco; temp es la señal menos confiable
$script:DH_TempCritC    = 70

# Timeouts de lectura. Subidos de 10/8s tras bug de campo (HDD lento devolvia
# disco vacio al cruzar el timeout, indistinguible de "no hay disco"). Calibrar
# en HW real. Constantes para tunear sin tocar la logica.
$script:DH_EnumTimeoutSec  = 20   # Get-PhysicalDisk (enumeracion del subsistema)
$script:DH_SmartTimeoutSec = 12   # Get-StorageReliabilityCounter por disco (SMART/wear)

# ─── Normalizadores de enum (BUG cazado en HW 2026-05-30) ─────────────────────
# Get-PhysicalDisk devuelve HealthStatus y MediaType como enums UInt16. Al
# castear [string] dan el NUMERO crudo ('0' en vez de 'Healthy', '4' en vez de
# 'SSD'), no el label amigable. Comparar contra 'Healthy' marcaba CRIT a discos
# sanos. El smoke con fixtures de string nunca lo cazó — solo el HW real.
# ConvertTo-DiskHealthLabel y ConvertTo-DiskMediaTypeLabel viven en
# modules\Telemetry.ps1 desde #3: el job de telemetria solo dot-sourcea ese
# archivo y el snapshot tambien los necesita. Una sola definicion del mapeo.

# ─── Get-DiskAlertLevel (lógica pura de umbral — testeable sin HW) ────────────
function Get-DiskAlertLevel {
    <#
    .SYNOPSIS
        Evalúa los datos de un disco contra los umbrales y devuelve nivel +
        razones. Función PURA (no lee el sistema) → testeable con fixtures.
        Health del disco es la señal base; SMART faltante NO es un OK falso.
        Acepta HealthStatus como label ('Healthy') o enum crudo ('0').

    .OUTPUTS
        PSCustomObject con Alert (OK/WARN/CRIT/UNKNOWN) y Reasons[].
    #>
    [CmdletBinding()]
    param(
        [string] $HealthStatus,
        [object] $WearPct      = $null,
        [object] $TempC        = $null,
        [object] $ReadErrors   = $null,
        [object] $WriteErrors  = $null,
        [bool]   $PredictFail  = $false,
        [bool]   $SmartMissing = $false,
        [bool]   $SmartTimedOut = $false
    )

    [System.Collections.Generic.List[string]] $reasons = [System.Collections.Generic.List[string]]::new()
    [string] $alert = 'OK'

    # Normalizar enum numérico ('0'→'Healthy', etc.) antes de comparar.
    [string] $label = ConvertTo-DiskHealthLabel -Raw $HealthStatus
    if     ($label -eq 'Unhealthy') { $alert = 'CRIT'; $reasons.Add('HealthStatus=Unhealthy (Windows reporta el disco como no sano)') }
    elseif ($label -eq 'Warning')   { $alert = 'WARN'; $reasons.Add('HealthStatus=Warning (Windows marca advertencia en el disco)') }
    # 'Healthy' / 'Unknown' / '' → sin señal de alerta desde aquí.

    if ($PredictFail) {
        $alert = 'CRIT'; $reasons.Add('Predicción de falla SMART activa (hacer backup YA)')
    }
    if ($null -ne $WearPct) {
        if ([int] $WearPct -ge $script:DH_WearCritPct) { $alert = 'CRIT'; $reasons.Add("Wear $($WearPct)% (>= $($script:DH_WearCritPct)% critico)") }
        elseif ([int] $WearPct -ge $script:DH_WearWarnPct) { if ($alert -ne 'CRIT') { $alert = 'WARN' }; $reasons.Add("Wear $($WearPct)% (>= $($script:DH_WearWarnPct)% advertencia)") }
    }
    if ($null -ne $ReadErrors  -and [int64] $ReadErrors  -gt 0) { if ($alert -ne 'CRIT') { $alert = 'WARN' }; $reasons.Add("ReadErrors=$ReadErrors") }
    if ($null -ne $WriteErrors -and [int64] $WriteErrors -gt 0) { if ($alert -ne 'CRIT') { $alert = 'WARN' }; $reasons.Add("WriteErrors=$WriteErrors") }
    if ($null -ne $TempC) {
        if ([int] $TempC -ge $script:DH_TempCritC) { $alert = 'CRIT'; $reasons.Add("Temp $($TempC)C (>= $($script:DH_TempCritC)C critico)") }
        elseif ([int] $TempC -ge $script:DH_TempWarnC) { if ($alert -ne 'CRIT') { $alert = 'WARN' }; $reasons.Add("Temp $($TempC)C (>= $($script:DH_TempWarnC)C advertencia)") }
    }

    # Sin señal base usable ('' o 'Unknown') NI SMART → no se puede evaluar
    # (NUNCA asumir "sano" cuando no hay datos).
    [bool] $noBaseHealth = ($label -eq '' -or $label -eq 'Unknown')
    if ($alert -eq 'OK' -and $noBaseHealth -and $SmartMissing) {
        $alert = 'UNKNOWN'
        if ($SmartTimedOut) {
            $reasons.Add('No se pudo leer la salud: se agoto el tiempo (disco/PC lento). Dato no disponible, NO es "sin disco".')
        } else {
            $reasons.Add('Sin datos de salud disponibles (no se puede evaluar)')
        }
    }

    return [PSCustomObject]@{ Alert = $alert; Reasons = $reasons.ToArray() }
}

# ─── Get-DiskHealth ───────────────────────────────────────────────────────────
function Get-DiskHealth {
    <#
    .SYNOPSIS
        Lee salud de cada disco físico y evalúa alertas. Read-only, smoke-safe
        (nunca lanza; usa timeouts para no colgar en disco virtual/lento).

    .OUTPUTS
        PSCustomObject con:
          - IsVM            : SMART se saltea en VM (cuelga en disco virtual)
          - Disks           : array por disco (labels normalizados) + Alert
                              (OK/WARN/CRIT/UNKNOWN) + AlertReasons[]
          - PredictFailAny  : $true si alguna instancia SMART predijo falla
          - AlertCount      : cuántos discos con WARN o CRIT
    #>
    [CmdletBinding()]
    param()

    [bool] $isVM = $false
    try { if (Get-Command Test-IsVirtualMachine -ErrorAction SilentlyContinue) { $vm = Test-IsVirtualMachine; if ($null -ne $vm -and $null -ne $vm.PSObject.Properties['IsVirtual']) { $isVM = [bool] $vm.IsVirtual } } } catch { }

    [bool] $hasTimeout = [bool] (Get-Command Invoke-WithTimeout -ErrorAction SilentlyContinue)

    # ── Predicción de falla SMART (señal canónica, best-effort) ───────────────
    # MSStorageDriver_FailurePredictStatus.PredictFailure = $true ⇒ backup ya.
    # Puede tirar "Not supported" según driver/firmware → try/catch.
    # #158: la predicción es POR DISCO (antes un disco que predecía falla marcaba
    # CRIT a todos). InstanceName es el PNPDeviceID de Win32_DiskDrive + '_N' y
    # Win32_DiskDrive.Index = PhysicalDisk.DeviceId. Si una predicción no se puede
    # atribuir a un disco, cae al flag global: nunca se esconde una predicción.
    [bool] $predictFailAny = $false
    [bool] $predictFailUnmapped = $false
    [System.Collections.Generic.List[string]] $predictFailInstances = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.HashSet[string]] $predictFailDeviceIds = [System.Collections.Generic.HashSet[string]]::new()
    if (-not $isVM) {
        try {
            $fp = Get-CimInstance -Namespace 'root\wmi' -ClassName 'MSStorageDriver_FailurePredictStatus' -ErrorAction Stop
            foreach ($inst in @($fp)) {
                if ($null -ne $inst.PSObject.Properties['PredictFailure'] -and [bool] $inst.PredictFailure) {
                    $predictFailAny = $true
                    if ($null -ne $inst.PSObject.Properties['InstanceName']) { $predictFailInstances.Add([string] $inst.InstanceName) }
                    else { $predictFailUnmapped = $true }
                }
            }
        }
        catch { }  # "Not supported" / sin permisos → simplemente no hay señal

        if ($predictFailInstances.Count -gt 0) {
            # Solo se lee Win32_DiskDrive si hay una predicción: costo cero en el caso normal.
            [object[]] $diskDrives = @()
            try { $diskDrives = @(Get-CimInstance -ClassName 'Win32_DiskDrive' -ErrorAction Stop) } catch { }
            foreach ($instName in $predictFailInstances) {
                [string] $pnp = $instName -replace '_\d+$', ''
                [object[]] $hit = @($diskDrives | Where-Object {
                    $null -ne $_.PSObject.Properties['PNPDeviceID'] -and [string] $_.PNPDeviceID -ieq $pnp -and $null -ne $_.PSObject.Properties['Index']
                })
                if ($hit.Count -ge 1) { [void] $predictFailDeviceIds.Add([string] $hit[0].Index) }
                else { $predictFailUnmapped = $true }
            }
        }
    }

    # ── Discos físicos ────────────────────────────────────────────────────────
    [object[]] $physDisks = @()
    [bool] $enumTimedOut = $false
    if ($hasTimeout) {
        $enumEnv = Invoke-WithTimeout -TimeoutSeconds $script:DH_EnumTimeoutSec -Default @() -ScriptBlock {
            @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
        }
        $physDisks = @($enumEnv.Value)
        $enumTimedOut = [bool] $enumEnv.TimedOut
    } else {
        try { $physDisks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue) } catch { $physDisks = @() }
    }

    [System.Collections.Generic.List[PSCustomObject]] $diskList = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($physDisk in $physDisks) {
        [string] $health    = ConvertTo-DiskHealthLabel    -Raw $physDisk.HealthStatus
        [string] $mediaType = ConvertTo-DiskMediaTypeLabel -Raw $physDisk.MediaType
        [object] $tempC    = $null
        [object] $wearPct  = $null
        [object] $readErr  = $null
        [object] $writeErr = $null
        [bool]   $smartTimedOut = $false

        if (-not $isVM) {
            [object] $rel = $null
            if ($hasTimeout) {
                $relEnv = Invoke-WithTimeout -TimeoutSeconds $script:DH_SmartTimeoutSec -Default $null -ScriptBlock {
                    param($d) $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
                } -ArgumentList @($physDisk)
                $rel = $relEnv.Value | Select-Object -First 1
                $smartTimedOut = [bool] $relEnv.TimedOut
            } else {
                try { $rel = $physDisk | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { $rel = $null }
            }
            if ($rel) {
                if ($null -ne $rel.PSObject.Properties['Temperature']      -and [int] $rel.Temperature -gt 0) { $tempC   = [int] $rel.Temperature }
                if ($null -ne $rel.PSObject.Properties['Wear']             -and $null -ne $rel.Wear)          { $wearPct = [int] $rel.Wear }
                if ($null -ne $rel.PSObject.Properties['ReadErrorsTotal'])  { $readErr  = $rel.ReadErrorsTotal }
                if ($null -ne $rel.PSObject.Properties['WriteErrorsTotal']) { $writeErr = $rel.WriteErrorsTotal }
            }
        }

        # ── Evaluación de umbrales (delega en la función pura testeable) ──────
        [bool] $smartMissing = ($isVM -or ($null -eq $wearPct -and $null -eq $tempC -and $null -eq $readErr -and $null -eq $writeErr))
        [bool] $diskPredictFail = $predictFailUnmapped -or (
            $null -ne $physDisk.PSObject.Properties['DeviceId'] -and $predictFailDeviceIds.Contains([string] $physDisk.DeviceId))
        $eval = Get-DiskAlertLevel -HealthStatus $health -WearPct $wearPct -TempC $tempC `
            -ReadErrors $readErr -WriteErrors $writeErr -PredictFail $diskPredictFail -SmartMissing $smartMissing -SmartTimedOut $smartTimedOut

        $diskList.Add([PSCustomObject]@{
            Name         = [string] $physDisk.FriendlyName
            MediaType    = $mediaType
            SizeGb       = [double] [math]::Round(([double] $physDisk.Size) / 1GB, 2)
            HealthStatus = $health
            WearPct      = $wearPct
            TempC        = $tempC
            ReadErrors   = $readErr
            WriteErrors  = $writeErr
            SmartMissing = $smartMissing
            SmartTimedOut = $smartTimedOut
            Alert        = $eval.Alert
            AlertReasons = $eval.Reasons
        })
    }

    [object[]] $disks = $diskList.ToArray()
    [int] $alertCount = @($disks | Where-Object { $_.Alert -eq 'WARN' -or $_.Alert -eq 'CRIT' }).Count

    return [PSCustomObject]@{
        IsVM                 = $isVM
        Disks                = $disks
        EnumTimedOut         = $enumTimedOut
        PredictFailAny       = $predictFailAny
        PredictFailInstances = $predictFailInstances.ToArray()
        AlertCount           = $alertCount
    }
}

# ─── Show-DiskHealth ──────────────────────────────────────────────────────────
function Get-DiskWearLabel {
    <#
    .SYNOPSIS
        Etiqueta de desgaste honesta. El Wear de Get-StorageReliabilityCounter es
        de SSD/flash (wear-leveling) y POCO confiable en discos consumer: Windows
        suele devolver 0 cuando el firmware no lo expone. Un HDD no tiene wear.
        El dato real de un SSD lo da CrystalDiskInfo (Percentage Used del SMART).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string] $MediaType, [object] $WearPct)

    if ($MediaType -eq 'HDD')   { return 'N/A (disco mecanico)' }
    if ($null -eq $WearPct)     { return 'no reportado' }
    if ([int] $WearPct -eq 0)   { return '0% (sin dato real - ver CrystalDiskInfo)' }
    return ('{0}%' -f $WearPct)
}

function Show-DiskHealth {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $Data)

    Write-PctkActionTitle 'SALUD DE DISCOS (SMART / wear)'

    if ($Data.IsVM) {
        Write-PctkLine '  [i] Máquina virtual detectada: SMART no disponible en disco virtual.' 'warn'
    }
    if (@($Data.Disks).Count -eq 0) {
        if ($null -ne $Data.PSObject.Properties['EnumTimedOut'] -and $Data.EnumTimedOut) {
            Write-PctkLine '  [!] Se agoto el tiempo leyendo los discos (PC o disco muy lento).' 'warn'
            Write-PctkLine '      No se pudo completar la lectura. Esto NO significa que no haya disco.' 'warn'
        } else {
            Write-PctkLine '  [!] No se detectaron discos físicos.' 'warn'
        }
        return
    }

    foreach ($d in $Data.Disks) {
        [string] $kind = switch ($d.Alert) { 'CRIT' { 'err' } 'WARN' { 'warn' } 'UNKNOWN' { 'hint' } default { 'ok' } }
        [string] $wear = Get-DiskWearLabel -MediaType $d.MediaType -WearPct $d.WearPct
        [string] $temp = if ($null -ne $d.TempC)   { "$($d.TempC)C" }   else { 'no reportado' }
        [string] $hlth = if (-not [string]::IsNullOrWhiteSpace($d.HealthStatus)) { $d.HealthStatus } else { 'no reportado' }

        Write-Host ''
        Write-PctkLine ('  [{0}] {1}  ({2} GB, {3})' -f $d.Alert, $d.Name, $d.SizeGb, $d.MediaType) $kind
        Write-PctkLine ('        Health: {0}   Wear: {1}   Temp: {2}' -f $hlth, $wear, $temp) 'hint'
        if (@($d.AlertReasons).Count -gt 0 -and $d.Alert -ne 'OK') {
            foreach ($r in $d.AlertReasons) { Write-PctkLine ('        -> {0}' -f $r) $kind }
        }
        if ($null -ne $d.PSObject.Properties['SmartTimedOut'] -and $d.SmartTimedOut) {
            Write-PctkLine '        [i] SMART no leido: se agoto el tiempo (disco lento). Wear/Temp no disponibles.' 'warn'
        }
    }

    Write-Host ''
    if ($Data.AlertCount -gt 0) {
        Write-PctkLine ('  {0} disco(s) con alerta. Revisar arriba; considerar backup / reemplazo.' -f $Data.AlertCount) 'warn'
    } else {
        Write-PctkLine '  Sin alertas de salud en los discos detectados.' 'ok'
    }
    Write-PctkLine '  El Wear de Windows es aproximado; para el desgaste real de un SSD usa CrystalDiskInfo ([T]).' 'hint'
    Write-PctkLine '  (Umbrales provisionales; SMART puede no estar disponible según firmware.)' 'hint'
}
