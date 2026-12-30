Set-StrictMode -Version Latest

# Captura la ruta del módulo durante el dot-sourcing para usarla en jobs asincrónicos
[string] $script:TelemetryModulePath = $PSCommandPath

# ─── Invoke-WithTimeout ───────────────────────────────────────────────────────
# Helper interno (T-N1): DEBE vivir en Telemetry.ps1 porque el runspace del job
# de telemetría solo dot-sourcea este archivo. NO mover a ToolkitSupport ni afuera.
# Para queries no-CIM que no soportan -OperationTimeoutSec nativo.
function Invoke-WithTimeout {
    <#
    .SYNOPSIS
        Ejecuta un ScriptBlock en un runspace separado con timeout.
        Retorna siempre [PSCustomObject]@{ Ok=[bool]; TimedOut=[bool]; Value=<array> }. Nunca throw.
    .NOTES
        T-N3: el ScriptBlock debe ser autocontenido (solo cmdlets built-in, args
        explícitos via -ArgumentList). No puede hacer closure sobre el scope padre.
        T-N4: Stop()+Dispose() garantizan que el snapshot siga; NO garantizan que
        el hilo WMI nativo muera inmediatamente. Defensa primaria = VM-skip (§3a).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $ScriptBlock,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [Parameter()]
        [object] $Default = $null,

        [Parameter()]
        [object[]] $ArgumentList = @()
    )

    $ps = $null
    try {
        $ps = [System.Management.Automation.PowerShell]::Create()
        $null = $ps.AddScript($ScriptBlock.ToString())
        foreach ($arg in $ArgumentList) {
            $null = $ps.AddArgument($arg)
        }

        $async = $ps.BeginInvoke()
        if ($async.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))) {
            try {
                [object[]] $out = @($ps.EndInvoke($async))
                return [PSCustomObject]@{ Ok = $true; TimedOut = $false; Value = $out }
            } catch {
                return [PSCustomObject]@{ Ok = $false; TimedOut = $false; Value = @($Default) }
            }
        } else {
            # Timeout: detener y retornar envelope con TimedOut=$true (T-N4: el hilo nativo puede seguir)
            try { $ps.Stop() } catch { }
            return [PSCustomObject]@{ Ok = $false; TimedOut = $true; Value = @($Default) }
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; TimedOut = $false; Value = @($Default) }
    } finally {
        if ($null -ne $ps) { $ps.Dispose() }
    }
}

# ─── Test-IsVirtualMachine ────────────────────────────────────────────────────
# Helper interno (T-N1): DEBE vivir en Telemetry.ps1. MachineProfile.ps1 tiene
# su propia detección thin con la misma lista de firmas (DD4 / T-N1 — duplicación
# intencional y acotada, mismo patrón que DeviceGuard inline).
function Test-IsVirtualMachine {
    <#
    .SYNOPSIS
        Detecta si el sistema corre en una máquina virtual usando firmas CIM.
        Retorna PSCustomObject @{ IsVirtual = [bool]; Vendor = [string] }.
        Defensivo: cualquier error → IsVirtual=$false (asumir físico).
    .PARAMETER ComputerSystem
        Win32_ComputerSystem ya consultado (opcional, evita re-query).
    .PARAMETER Bios
        Win32_BIOS ya consultado (opcional, evita re-query).
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $ComputerSystem = $null,
        [Parameter()] [object] $Bios           = $null
    )

    try {
        if ($null -eq $ComputerSystem) {
            $ComputerSystem = Get-CimInstance -ClassName Win32_ComputerSystem `
                -OperationTimeoutSec 5 -ErrorAction SilentlyContinue
        }
        if ($null -eq $Bios) {
            $Bios = Get-CimInstance -ClassName Win32_BIOS `
                -OperationTimeoutSec 5 -ErrorAction SilentlyContinue
        }

        [string] $csManufacturer = if ($ComputerSystem) { [string]$ComputerSystem.Manufacturer } else { '' }
        [string] $csModel        = if ($ComputerSystem) { [string]$ComputerSystem.Model }        else { '' }
        [string] $biosManuf      = if ($Bios)           { [string]$Bios.Manufacturer }           else { '' }
        [string] $biosSerial     = if ($Bios)           { [string]$Bios.SerialNumber }           else { '' }
        [string] $biosVersion    = if ($Bios)           { [string]$Bios.Version }                else { '' }

        # ── Tabla de firmas §3a (case-insensitive) ─────────────────────────────
        # Hyper-V / Windows Sandbox
        if ($csModel -match '(?i)Virtual Machine' -and $csManufacturer -match '(?i)Microsoft') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Hyper-V' }
        }
        if ($csModel -match '(?i)Virtual Machine') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Hyper-V' }
        }

        # VMware
        if ($csManufacturer -match '(?i)VMware' -or $csModel -match '(?i)VMware' -or
            $biosManuf -match '(?i)VMware') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'VMware' }
        }

        # VirtualBox
        if ($csManufacturer -match '(?i)innotek' -or $csModel -match '(?i)VirtualBox' -or
            $biosManuf -match '(?i)VBOX' -or $biosVersion -match '(?i)VBOX') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'VirtualBox' }
        }

        # KVM/QEMU
        if ($csManufacturer -match '(?i)QEMU' -or
            $csModel -match '(?i)Standard PC \(Q35|(?i)KVM' -or
            $biosManuf -match '(?i)SeaBIOS') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'KVM/QEMU' }
        }

        # Xen
        if ($csManufacturer -match '(?i)Xen' -or $csModel -match '(?i)Xen') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Xen' }
        }

        # Parallels
        if ($csManufacturer -match '(?i)Parallels' -or $csModel -match '(?i)Parallels') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Parallels' }
        }

        # Fallback genérico — model matchea \bvirtual\b y ninguna firma anterior
        if ($csModel -match '(?i)\bvirtual\b') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Virtual' }
        }

        return [PSCustomObject]@{ IsVirtual = $false; Vendor = '' }

    } catch {
        # Defensivo: asumir físico ante incertidumbre
        return [PSCustomObject]@{ IsVirtual = $false; Vendor = '' }
    }
}

# ─── Normalizadores de enum de disco (MSFT_PhysicalDisk) ──────────────────────
# Helpers internos (T-N1): DEBEN vivir en Telemetry.ps1 porque el runspace del
# job de telemetria solo dot-sourcea este archivo. DiskHealth.ps1 y
# DiskMaintenance.ps1 los usan desde aca (main.ps1 dot-sourcea todo modules\);
# ClientReport, RawAudit y ResearchPrompt tambien, para leer snapshots VIEJOS
# que se guardaron con el numero crudo. Una sola definicion del mapeo.
# Get-PhysicalDisk devuelve HealthStatus y MediaType como UInt16. Adentro del
# runspace de Invoke-WithTimeout el [string] da el NUMERO ('0', '4'), no el label:
# el snapshot guardaba health=0 y el [8] pintaba rojo un disco sano (#3, y antes
# el BUG de DiskHealth cazado en HW 2026-05-30).
# Doc MSFT_PhysicalDisk: HealthStatus 0=Healthy 1=Warning 2=Unhealthy 5=Unknown;
# MediaType 0=Unspecified 3=HDD 4=SSD 5=SCM. El 3=Unhealthy no esta en esa doc:
# se conserva por las dudas (ante un valor de falla, no decir "sano").
function ConvertTo-DiskHealthLabel {
    [CmdletBinding()]
    param([object] $Raw)
    if ($null -eq $Raw) { return '' }
    [string] $s = ([string] $Raw).Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return '' }
    switch -Regex ($s) {
        '^(0|Healthy)$'     { return 'Healthy' }
        '^(1|Warning)$'     { return 'Warning' }
        '^(2|3|Unhealthy)$' { return 'Unhealthy' }
        '^(5|Unknown)$'     { return 'Unknown' }
        default             { return $s }   # valor inesperado → crudo, no asumir
    }
}
function ConvertTo-DiskMediaTypeLabel {
    [CmdletBinding()]
    param([object] $Raw)
    if ($null -eq $Raw) { return 'Desconocido' }
    [string] $s = ([string] $Raw).Trim()
    switch -Regex ($s) {
        '^(3|HDD)$'          { return 'HDD' }
        '^(4|SSD)$'          { return 'SSD' }
        '^(5|SCM)$'          { return 'SCM' }
        '^(0|Unspecified|)$' { return 'Desconocido' }
        default              { return $s }
    }
}

# ─── Get-PctkMachineIds (#160 T1) ─────────────────────────────────────────────
function Get-PctkMachineIds {
    <#
    .SYNOPSIS
        Los dos ids con los que el CRM reconoce una PC: el de la placa y el de la
        instalacion de Windows. Tal cual vienen (los genericos los descarta el CRM);
        cadena vacia si no se pueden leer. Nunca tira.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [hashtable] $Timings
    )

    [string] $boardUuid = ''
    [string] $machineGuid = ''
    [System.Diagnostics.Stopwatch] $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $prod = Get-CimInstance -ClassName Win32_ComputerSystemProduct -OperationTimeoutSec 2 -ErrorAction Stop |
            Select-Object -First 1
        $boardUuid = [string] (_BatteryProp -Instance $prod -Name 'UUID')
        if ($null -ne $Timings) { $Timings['Win32_ComputerSystemProduct'] = [int] $sw.ElapsedMilliseconds }
    } catch {
        if ($null -ne $Timings) { $Timings['Win32_ComputerSystemProduct'] = 'timeout' }
    }
    try {
        $machineGuid = [string] (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -ErrorAction Stop).MachineGuid
    } catch { $machineGuid = '' }

    return [PSCustomObject]@{ BoardUuid = $boardUuid; MachineGuid = $machineGuid }
}

# ─── Get-BatteryHealth ────────────────────────────────────────────────────────
# Helpers internos (T-N1): DEBEN vivir en Telemetry.ps1 porque el runspace del
# job de telemetría solo dot-sourcea este archivo. NO mover a ToolkitSupport.

function _BatteryProp {
    <#
    .SYNOPSIS
        Lee una propiedad que puede no existir, sin romper bajo StrictMode.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $Instance,
        [Parameter(Mandatory)] [string] $Name
    )

    if ($null -eq $Instance) { return $null }
    [object] $prop = $Instance.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function _BatteryPercent {
    <#
    .SYNOPSIS
        Convierte capacidades (diseño / actual) en un porcentaje de salud, o
        $null si el par no da un dato creíble.
    .NOTES
        El resultado se ACOTA a 100. Una batería que carga más que su capacidad
        de diseño (pasa con las nuevas) está sana al 100%, y un "103%" en el
        reporte del cliente se lee como error del toolkit. Acotar un dato real
        no es lo mismo que inventar uno que falta: si no hay dato, esto
        devuelve $null y la fila se omite.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $Designed,
        [Parameter()] [object] $Charged
    )

    if ($null -eq $Designed -or $null -eq $Charged) { return $null }

    [double] $d = 0
    [double] $c = 0
    if (-not [double]::TryParse([string]$Designed, [ref] $d)) { return $null }
    if (-not [double]::TryParse([string]$Charged,  [ref] $c)) { return $null }
    if ($d -le 0 -or $c -le 0) { return $null }

    [double] $pct = ($c / $d) * 100
    if ($pct -gt 200) { return $null }   # basura evidente: unidades que no cierran
    if ($pct -gt 100) { $pct = 100 }
    return [double] [math]::Round($pct, 1)
}

function Get-BatteryHealth {
    <#
    .SYNOPSIS
        Salud real de la batería (%), con las capacidades que la sustentan.
        Devuelve $null cuando no hay dato confiable — NUNCA un número inventado.
    .DESCRIPTION
        Win32_Battery expone DesignCapacity y FullChargeCapacity VACÍAS en la
        mayoría de las notebooks (limitación conocida de esa clase WMI, no un
        bug de PCTk), así que la fila "Salud" del reporte [8] no salía nunca.
        Medido en la notebook de Mateo el 2026-08-07: las dos propiedades
        vienen vacías con la batería sana al 78,6%.

        Fuentes encadenadas, en orden:

          1. root\wmi — BatteryStaticData.DesignedCapacity emparejada con
             BatteryFullChargedCapacity.FullChargedCapacity por InstanceName.
             Es de donde lee powercfg.
             OJO, medido: las dos clases NO tienen los mismos permisos.
             BatteryFullChargedCapacity responde SIN elevar; BatteryStaticData
             exige elevación ("Error genérico" sin ella). PCTk corre elevado,
             pero por eso hace falta la fuente 2.

          2. powercfg /batteryreport /XML — anda SIN elevación y trae las dos
             capacidades más CycleCount. El /XML es lo que la hace confiable:
             sin él habría que parsear texto localizado, que es lo que volvía
             "frágil" a esta vía. Medida: 176 ms.

          3. Win32_Battery — la vía histórica, por si algún equipo sí la llena.

        Las fuentes 1 y 2 se validaron cruzadas en HW real: las dos dieron
        FullCharged = 35.380 mWh sobre un diseño de 45.000 mWh.
    .OUTPUTS
        [PSCustomObject] @{ Percent; Source; DesignedMwh; FullChargedMwh; CycleCount }
        o $null si ninguna fuente dio un dato creíble.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [int] $TimeoutSeconds = 2
    )

    # ── Fuente 1: root\wmi ────────────────────────────────────────────────────
    [object[]] $staticData = @()
    [object[]] $fullData   = @()

    try {
        $staticData = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'BatteryStaticData' `
            -OperationTimeoutSec $TimeoutSeconds -ErrorAction Stop)
    } catch { $staticData = @() }

    try {
        $fullData = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'BatteryFullChargedCapacity' `
            -OperationTimeoutSec $TimeoutSeconds -ErrorAction Stop)
    } catch { $fullData = @() }

    foreach ($sd in $staticData) {
        [object] $designed = _BatteryProp -Instance $sd -Name 'DesignedCapacity'
        if ($null -eq $designed) { continue }

        [string] $inst = [string] (_BatteryProp -Instance $sd -Name 'InstanceName')

        foreach ($fd in $fullData) {
            [string] $fdInst = [string] (_BatteryProp -Instance $fd -Name 'InstanceName')
            if ($fdInst -ne $inst) { continue }

            [object] $charged = _BatteryProp -Instance $fd -Name 'FullChargedCapacity'
            [object] $pct     = _BatteryPercent -Designed $designed -Charged $charged
            if ($null -eq $pct) { continue }

            return [PSCustomObject]@{
                Percent        = [double] $pct
                Source         = 'root\wmi'
                DesignedMwh    = [int] $designed
                FullChargedMwh = [int] $charged
                CycleCount     = $null
            }
        }
    }

    # ── Fuente 2: powercfg /batteryreport /XML ────────────────────────────────
    # powercfg es un exe NATIVO y main.ps1 corre con $ErrorActionPreference =
    # 'Stop', donde cualquier escritura suya a stderr se vuelve un
    # NativeCommandError TERMINANTE — y el redirect NO salva (2>&1 y 2>$null
    # tiran igual). Por eso la invocación va adentro de Invoke-WithTimeout, que
    # la corre en un runspace propio con EAP='Continue' explícito.
    # Ver CLAUDE.md, "powercfg / exe nativo + EAP=Stop = crash".
    [string] $xmlPath = Join-Path $env:TEMP ('pctk-bat-' + [System.IO.Path]::GetRandomFileName() + '.xml')
    try {
        [object] $run = Invoke-WithTimeout -TimeoutSeconds ($TimeoutSeconds * 3) `
            -ArgumentList @($xmlPath) -ScriptBlock {
                param([string] $Path)
                $ErrorActionPreference = 'Continue'
                & powercfg /batteryreport /XML /OUTPUT $Path 2>&1 | Out-Null
                return $LASTEXITCODE
            }

        if ($run.Ok -and (Test-Path -LiteralPath $xmlPath)) {
            [xml] $doc = Get-Content -LiteralPath $xmlPath -Raw -ErrorAction Stop

            [object[]] $batteries = @()
            try { $batteries = @($doc.BatteryReport.Batteries.Battery) } catch { $batteries = @() }

            foreach ($b in $batteries) {
                if ($null -eq $b) { continue }

                [object] $designed = _BatteryProp -Instance $b -Name 'DesignCapacity'
                [object] $charged  = _BatteryProp -Instance $b -Name 'FullChargeCapacity'
                [object] $pct      = _BatteryPercent -Designed $designed -Charged $charged
                if ($null -eq $pct) { continue }

                [object] $cycles    = _BatteryProp -Instance $b -Name 'CycleCount'
                [object] $cycleOut  = $null
                [int]    $cycleTmp  = 0
                if ($null -ne $cycles -and [int]::TryParse([string]$cycles, [ref] $cycleTmp) -and $cycleTmp -gt 0) {
                    $cycleOut = $cycleTmp
                }

                return [PSCustomObject]@{
                    Percent        = [double] $pct
                    Source         = 'powercfg'
                    DesignedMwh    = [int] $designed
                    FullChargedMwh = [int] $charged
                    CycleCount     = $cycleOut
                }
            }
        }
    } catch {
        # Sin dato por esta vía; se sigue a la fuente 3.
    } finally {
        if (Test-Path -LiteralPath $xmlPath) {
            Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue
        }
    }

    # ── Fuente 3: Win32_Battery (la vía histórica) ────────────────────────────
    try {
        [object[]] $w32 = @(Get-CimInstance -ClassName Win32_Battery `
            -OperationTimeoutSec $TimeoutSeconds -ErrorAction Stop)

        foreach ($b in $w32) {
            [object] $designed = _BatteryProp -Instance $b -Name 'DesignCapacity'
            [object] $charged  = _BatteryProp -Instance $b -Name 'FullChargeCapacity'
            [object] $pct      = _BatteryPercent -Designed $designed -Charged $charged
            if ($null -eq $pct) { continue }

            return [PSCustomObject]@{
                Percent        = [double] $pct
                Source         = 'Win32_Battery'
                DesignedMwh    = [int] $designed
                FullChargedMwh = [int] $charged
                CycleCount     = $null
            }
        }
    } catch {
        # Sin dato por ninguna vía.
    }

    return $null
}

# ─── Energia: PERFBOOSTMODE / PROCTHROTTLEMIN / MMAgent / SysMain (#78) ──────
# Solo lectura. Viven ACA (y no en EnergyTuning.ps1) porque el runspace del job
# de telemetria solo dot-sourcea este archivo (ver nota de Invoke-WithTimeout).
# SIN variables $script: a proposito: este codigo corre dentro de un Start-Job
# (Start-TelemetryJob) y un $script: sin resolver se traga en silencio (el try/catch
# lo deja en $null). Los GUIDs van como default de parametro / literal local.

function ConvertFrom-PowercfgQhIndices {
    <#
    .SYNOPSIS
        Extrae los indices AC/DC de la salida de `powercfg /qh <scheme> <sub> <setting>`.
        Funcion pura.
    .DESCRIPTION
        NO se lee por el texto de la linea: en Windows en espanol dice "corriente
        alterna / continua", en pt-BR "CA / CC", en en-US "AC / DC". Se lee por
        POSICION: los dos ULTIMOS valores hex (0x...) de la salida son AC y DC
        (powercfg los imprime siempre en ese orden, al final). Los hex anteriores
        son minimo/maximo/incremento del rango y no cuentan.
    .OUTPUTS
        PSCustomObject { Ac; Dc } con [Nullable[int]]: $null si no hay dos valores.
    #>
    [CmdletBinding()]
    param([Parameter()] [AllowNull()] [AllowEmptyString()] [string] $Text)

    [Nullable[int]] $ac = $null
    [Nullable[int]] $dc = $null
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        [object[]] $hex = @([regex]::Matches($Text, '(?m):\s*0x([0-9a-fA-F]{1,8})\s*$'))
        if ($hex.Count -ge 2) {
            $ac = [Convert]::ToInt32($hex[$hex.Count - 2].Groups[1].Value, 16)
            $dc = [Convert]::ToInt32($hex[$hex.Count - 1].Groups[1].Value, 16)
        }
    }
    return [PSCustomObject]@{ Ac = $ac; Dc = $dc }
}

function Get-ProcessorPowerSetting {
    <#
    .SYNOPSIS
        Lee AC/DC de un setting de SUB_PROCESSOR en el esquema activo con /qh
        (la `h` incluye los ocultos). Read-only.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SettingGuid,
        [Parameter()] [string] $SubGuid = '54533251-82be-4824-96c1-47b60b740d00'   # SUB_PROCESSOR
    )

    # Exe nativo + EAP=Stop (main.ps1) = NativeCommandError terminante (CLAUDE.md).
    $ErrorActionPreference = 'Continue'
    [string] $txt = ''
    try { $txt = (& powercfg /qh SCHEME_CURRENT $SubGuid $SettingGuid 2>&1) -join "`n" } catch { }
    return (ConvertFrom-PowercfgQhIndices -Text $txt)
}

function Get-MMAgentState {
    <#
    .SYNOPSIS
        MemoryCompression y ApplicationLaunchPrefetching via Get-MMAgent.
        Si el cmdlet no existe o falla (sin admin, Win10 viejo, Sandbox), Available
        queda $false y los campos en $null. Nunca tira.
    #>
    [CmdletBinding()]
    param()

    [bool] $avail = $false
    [Nullable[bool]] $mc = $null
    [Nullable[bool]] $pf = $null
    try {
        if (Get-Command -Name 'Get-MMAgent' -ErrorAction SilentlyContinue) {
            $mm = Get-MMAgent -ErrorAction Stop
            if ($null -ne $mm) {
                if ($mm.PSObject.Properties['MemoryCompression'])           { $mc = [bool] $mm.MemoryCompression }
                if ($mm.PSObject.Properties['ApplicationLaunchPrefetching']) { $pf = [bool] $mm.ApplicationLaunchPrefetching }
                $avail = ($null -ne $mc -or $null -ne $pf)
            }
        }
    } catch { }
    return [PSCustomObject]@{
        Available                    = $avail
        MemoryCompression            = $mc
        ApplicationLaunchPrefetching = $pf
    }
}

function Get-EnergyTuningState {
    <#
    .SYNOPSIS
        Estado de energia/memoria para el diagnostico (campo `Energy` del snapshot).
        Solo lectura. Cada sub-lectura falla por separado a $null / 'no disponible'.
    #>
    [CmdletBinding()]
    param()

    [string] $perfBoostGuid   = 'be337238-0d82-4146-a960-4f3749d470c7'   # PERFBOOSTMODE
    [string] $throttleMinGuid = '893dee8e-2bef-41e0-89c6-b55d0929964c'   # PROCTHROTTLEMIN
    $boost    = Get-ProcessorPowerSetting -SettingGuid $perfBoostGuid
    $throttle = Get-ProcessorPowerSetting -SettingGuid $throttleMinGuid
    $mm       = Get-MMAgentState

    [string] $sysStatus = 'no disponible'
    [string] $sysStart  = 'no disponible'
    try {
        $svc = Get-Service -Name 'SysMain' -ErrorAction Stop
        $sysStatus = [string] $svc.Status
        $sysStart  = [string] $svc.StartType
    } catch { }

    return [PSCustomObject]@{
        PerfBoostModeAc              = $boost.Ac
        PerfBoostModeDc              = $boost.Dc
        ProcThrottleMinAc            = $throttle.Ac
        ProcThrottleMinDc            = $throttle.Dc
        MmAgentAvailable             = [bool] $mm.Available
        MemoryCompression            = $mm.MemoryCompression
        ApplicationLaunchPrefetching = $mm.ApplicationLaunchPrefetching
        SysMainStatus                = $sysStatus
        SysMainStartType             = $sysStart
    }
}

# ─── Eventos del sistema (#98) ────────────────────────────────────────────────
# Helpers internos (T-N1): DEBEN vivir en Telemetry.ps1 porque el runspace del job
# de telemetria solo dot-sourcea este archivo (trampa #24). Lector ACOTADO: IDs y
# proveedores fijos, ventana de 30 dias, tope por consulta y timeout por consulta.
# Por categoria se guarda conteo + ultimo + mensaje recortado, NUNCA el log crudo
# (una version vieja guardaba 7 dias de log: exceso de datos).

function Get-UnexpectedShutdownEventId {
    <#
    .SYNOPSIS
        IDs del System log que significan "se apago sin apagado limpio": 41 Kernel-Power
        (reinicio sin apagado limpio: crash, corte de luz) y 6008 EventLog (apagado
        inesperado detectado al volver a arrancar). Definicion UNICA: la usan
        Get-BsodHistory ([6]) y el lector de eventos del snapshot.
    #>
    [CmdletBinding()]
    [OutputType([int[]])]
    param()
    return [int[]] @(41, 6008)
}

function New-SystemEventRule {
    param([string[]] $Providers = @(), [int[]] $Ids = @(), [int[]] $Levels = @())
    return [PSCustomObject]@{ Providers = [string[]] $Providers; Ids = [int[]] $Ids; Levels = [int[]] $Levels }
}

function Get-SystemEventCategorySpec {
    <#
    .SYNOPSIS
        Las categorias del lector: log, reglas (proveedor + ID + nivel; vacio = cualquiera)
        y los textos tecnicos. El texto para el cliente NO vive aca: lo pone el [8].
    #>
    [CmdletBinding()]
    param()

    [object[]] $specs = @(
        [PSCustomObject]@{
            Key = 'Whea'; IsError = $true; LogName = 'System'; DataMatch = @()
            Label  = 'Errores de hardware (WHEA)'
            Source = 'System: Microsoft-Windows-WHEA-Logger 17/18/19'
            Rules  = @(New-SystemEventRule -Providers @('Microsoft-Windows-WHEA-Logger') -Ids @(17, 18, 19))
        }
        [PSCustomObject]@{
            # Proveedores del driver: solo nivel critico/error/advertencia. Un evento
            # informativo de igfx en cada arranque no es un cuelgue.
            Key = 'Video'; IsError = $true; LogName = 'System'; DataMatch = @()
            Label  = 'Cuelgues del driver de video (TDR)'
            Source = 'System: Display 4101 + nvlddmkm / amdkmdag / amdwddmg / igfx / igfxn (nivel 1-3)'
            Rules  = @(
                (New-SystemEventRule -Providers @('Display') -Ids @(4101))
                (New-SystemEventRule -Providers @('nvlddmkm', 'amdkmdag', 'amdwddmg', 'igfx', 'igfxn') -Levels @(1, 2, 3))
            )
        }
        [PSCustomObject]@{
            # El filtro fino (nombre del evento y codigo) va por Properties, no por el
            # texto del mensaje (que viene localizado): ver Test-LiveKernelGpuEvent.
            Key = 'LiveKernel'; IsError = $true; LogName = 'Application'; DataMatch = @('LiveKernelEvent', '141|117')
            Label  = 'LiveKernelEvent 141/117 (GPU colgada y recuperada)'
            Source = 'Application: Windows Error Reporting 1001, LiveKernelEvent con codigo 141 o 117'
            Rules  = @(New-SystemEventRule -Providers @('Windows Error Reporting') -Ids @(1001))
        }
        [PSCustomObject]@{
            Key = 'Disk'; IsError = $true; LogName = 'System'; DataMatch = @()
            Label  = 'Disco y sistema de archivos'
            Source = 'System: disk 7/51/153, Ntfs 55/137/140, storahci/stornvme 129/11'
            Rules  = @(
                (New-SystemEventRule -Providers @('disk') -Ids @(7, 51, 153))
                (New-SystemEventRule -Providers @('Ntfs', 'Microsoft-Windows-Ntfs') -Ids @(55, 137, 140))
                (New-SystemEventRule -Providers @('storahci', 'stornvme') -Ids @(129, 11))
            )
        }
        [PSCustomObject]@{
            # Mismo filtro que Get-BsodHistory: IDs sin proveedor.
            Key = 'ShutdownUnexpected'; IsError = $true; LogName = 'System'; DataMatch = @()
            Label  = 'Apagados inesperados (Kernel-Power 41 / EventLog 6008)'
            Source = 'System: 41 / 6008'
            Rules  = @(New-SystemEventRule -Ids (Get-UnexpectedShutdownEventId))
        }
        [PSCustomObject]@{
            Key = 'ShutdownRequested'; IsError = $false; LogName = 'System'; DataMatch = @()
            Label  = 'Apagados / reinicios pedidos (User32 1074)'
            Source = 'System: User32 1074'
            Rules  = @(New-SystemEventRule -Providers @('User32') -Ids @(1074))
        }
        [PSCustomObject]@{
            Key = 'AppCrash'; IsError = $true; LogName = 'Application'; DataMatch = @()
            Label  = 'Programas que se cierran solos (Application Error 1000 / Application Hang 1002)'
            Source = 'Application: Application Error 1000, Application Hang 1002'
            Rules  = @(
                (New-SystemEventRule -Providers @('Application Error') -Ids @(1000))
                (New-SystemEventRule -Providers @('Application Hang') -Ids @(1002))
            )
        }
    )
    return $specs
}

function ConvertTo-SystemEventXPath {
    <#
    .SYNOPSIS
        Arma el XPath de Get-WinEvent para una categoria. Se usa XPath y no
        FilterHashtable porque ProviderName en el hashtable resuelve el proveedor
        contra el registro: en una PC sin NVIDIA 'nvlddmkm' no existe y la consulta
        entera falla. El XPath compara texto y da 0 eventos.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [object] $Spec, [Parameter(Mandatory)] [int] $Days)

    [System.Collections.Generic.List[string]] $ruleParts = [System.Collections.Generic.List[string]]::new()
    foreach ($r in @($Spec.Rules)) {
        [System.Collections.Generic.List[string]] $conds = [System.Collections.Generic.List[string]]::new()
        if (@($r.Providers).Count -gt 0) { $conds.Add('(' + ((@($r.Providers) | ForEach-Object { "Provider[@Name='$_']" }) -join ' or ') + ')') }
        if (@($r.Ids).Count -gt 0)       { $conds.Add('(' + ((@($r.Ids)       | ForEach-Object { "EventID=$_" }) -join ' or ') + ')') }
        if (@($r.Levels).Count -gt 0)    { $conds.Add('(' + ((@($r.Levels)    | ForEach-Object { "Level=$_" }) -join ' or ') + ')') }
        if ($conds.Count -gt 0) { $ruleParts.Add('(' + ($conds -join ' and ') + ')') }
    }
    [long] $ms = [long] $Days * 86400000
    [string] $sys = 'System[(' + ($ruleParts -join ' or ') + (') and TimeCreated[timediff(@SystemTime) <= {0}]]' -f $ms)
    [string] $data = ''
    # DataMatch: cada entrada es un EventData[...] (AND entre entradas); 'a|b' = OR
    # entre valores. Va al XPath para que el tope de MaxEvents cuente lo que importa
    # (en esta PC: 291 LiveKernelEvent 141 en 30 dias, mezclados con 1a8/1b8).
    foreach ($dm in @($Spec.DataMatch)) {
        if ([string]::IsNullOrWhiteSpace([string] $dm)) { continue }
        $data += ' and EventData[' + ((([string] $dm).Split('|') | ForEach-Object { "Data='$_'" }) -join ' or ') + ']'
    }
    return ('*[{0}{1}]' -f $sys, $data)
}

function Test-SystemEventRule {
    # Re-filtro en PowerShell con las MISMAS reglas del XPath: defensa ante un XPath
    # que matchee de mas, y lo que hace contar bien a un Get-WinEvent sombreado.
    param([Parameter(Mandatory)] [object] $Record, [Parameter(Mandatory)] [object[]] $Rules)
    foreach ($r in $Rules) {
        if (@($r.Providers).Count -gt 0 -and ([string] $Record.ProviderName) -notin @($r.Providers)) { continue }
        if (@($r.Ids).Count -gt 0 -and [int] $Record.Id -notin @($r.Ids)) { continue }
        if (@($r.Levels).Count -gt 0) {
            if ($null -eq $Record.Level -or [int] $Record.Level -notin @($r.Levels)) { continue }
        }
        return $true
    }
    return $false
}

function Test-LiveKernelGpuEvent {
    # WER 1001: Properties[2] = nombre del evento (dato, no se localiza) y
    # Properties[5] = P1 (codigo en hex, sin 0x). 141 = VIDEO_ENGINE_TIMEOUT_DETECTED,
    # 117 = VIDEO_TDR_TIMEOUT_DETECTED.
    param([Parameter(Mandatory)] [object] $Record)
    [object[]] $p = @()
    try { $p = @($Record.Properties) } catch { return $false }
    if ($p.Count -lt 6) { return $false }
    if ([string] $p[2].Value -ne 'LiveKernelEvent') { return $false }
    [string] $code = ([string] $p[5].Value).Trim().ToLowerInvariant() -replace '^0x', '' -replace '^0+(?=.)', ''
    return ($code -in @('141', '117'))
}

function Get-GpuBrandFromDriverName {
    param([string] $Name)
    [string] $n = ([string] $Name).ToLowerInvariant()
    if ($n -like 'nvlddmkm*') { return 'NVIDIA' }
    if ($n -like 'amdkmdag*' -or $n -like 'amdwddmg*' -or $n -like 'atikm*') { return 'AMD' }
    if ($n -like 'igfx*') { return 'Intel' }
    return ''
}

function Get-SystemEventShortText {
    <#
    .SYNOPSIS
        Mensaje del evento recortado a ~200 caracteres, en una linea. Si el mensaje no
        se puede formatear (proveedor sin recursos), cae a los primeros datos.
    #>
    param([Parameter(Mandatory)] [object] $Record, [string] $Key = '', [int] $Max = 200)
    [string] $text = ''
    [object[]] $props = @()
    try { $props = @($Record.Properties) } catch { $props = @() }
    if ($Key -eq 'ShutdownRequested' -and $props.Count -ge 5) {
        # 1074: [0] proceso, [2] motivo, [4] tipo. El motivo es lo que sirve.
        $text = 'motivo: {0}; tipo: {1}; proceso: {2}' -f $props[2].Value, $props[4].Value, $props[0].Value
    } else {
        try { $text = [string] $Record.Message } catch { $text = '' }
        if ([string]::IsNullOrWhiteSpace($text) -and $props.Count -gt 0) {
            $text = (@($props | Select-Object -First 6 | ForEach-Object { [string] $_.Value }) -join ' | ')
        }
    }
    $text = ($text -replace '\s+', ' ').Trim()
    if ($text.Length -gt $Max) { $text = $text.Substring(0, $Max) + '...' }
    return $text
}

function Invoke-SystemEventQuery {
    <#
    .SYNOPSIS
        Una consulta a Get-WinEvent con tope y timeout. Devuelve @{ Events; Error; Raw }.
        "No events were found" = 0 eventos, NO es error (Get-WinEvent lo tira con
        -ErrorAction Stop). Un fallo real queda en Error para no disfrazarlo de "0".
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $LogName,
        [Parameter(Mandatory)] [string] $XPath,
        [int] $MaxEvents = 200,
        [int] $TimeoutSeconds = 8
    )

    # Autocontenido (T-N3): corre en el runspace de Invoke-WithTimeout.
    [scriptblock] $query = {
        param([string] $Log, [string] $Xp, [int] $Max)
        try {
            Get-WinEvent -LogName $Log -FilterXPath $Xp -MaxEvents $Max -ErrorAction Stop
        } catch {
            # FullyQualifiedErrorId no se localiza; el texto en ingles cubre el caso sin id.
            [string] $fq  = [string] $_.FullyQualifiedErrorId
            [string] $msg = [string] $_.Exception.Message
            if ($fq -notlike 'NoMatchingEventsFound*' -and $msg -notmatch 'No events were found') {
                [PSCustomObject]@{ PctkEventQueryError = $msg }
            }
        }
    }

    [object[]] $out = @()
    [string] $err = ''
    if (Get-Command -Name 'Get-WinEvent' -CommandType Function -ErrorAction SilentlyContinue) {
        # Get-WinEvent sombreada (tests): el runspace aparte no la veria. Mismo
        # scriptblock, en este scope. En produccion Get-WinEvent es siempre el cmdlet.
        # .Invoke() y no "& $query": la red de tests/job-closure.ps1 trata "& $var"
        # como despacho dinamico y deja de resolver el job de telemetria entero.
        try { $out = @($query.Invoke($LogName, $XPath, $MaxEvents)) } catch { $err = $_.Exception.Message }
    } else {
        [object] $envl = Invoke-WithTimeout -TimeoutSeconds $TimeoutSeconds -Default $null `
            -ScriptBlock $query -ArgumentList @($LogName, $XPath, $MaxEvents)
        if ($envl.TimedOut) {
            $err = 'timeout ({0} s)' -f $TimeoutSeconds
        } elseif (-not $envl.Ok) {
            $err = 'la consulta fallo'
        } else {
            $out = @($envl.Value)
        }
    }

    [System.Collections.Generic.List[object]] $events = [System.Collections.Generic.List[object]]::new()
    foreach ($o in $out) {
        if ($null -eq $o) { continue }
        if ($null -ne $o.PSObject.Properties['PctkEventQueryError']) { $err = [string] $o.PctkEventQueryError; continue }
        $events.Add($o)
    }
    return [PSCustomObject]@{ Events = $events.ToArray(); Error = $err; Raw = $events.Count }
}

function Get-SystemEventSummary {
    <#
    .SYNOPSIS
        Resumen ACOTADO de los logs System/Application: por categoria, conteo + ultimo +
        mensaje del ultimo recortado (+ marca de GPU o top 3 de programas). Nunca tira.
    #>
    [CmdletBinding()]
    param(
        [int] $Days = 30,
        [int] $MaxEvents = 200,
        [int] $TimeoutSeconds = 8
    )

    [System.Diagnostics.Stopwatch] $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [datetime] $since = (Get-Date).AddDays(-$Days)
    [System.Collections.Generic.List[object]] $cats = [System.Collections.Generic.List[object]]::new()
    [System.Collections.Generic.List[string]] $errors = [System.Collections.Generic.List[string]]::new()

    foreach ($spec in @(Get-SystemEventCategorySpec)) {
        [string] $catErr = ''
        [int] $raw = 0
        [System.Collections.Generic.List[object]] $matched = [System.Collections.Generic.List[object]]::new()
        try {
            [string] $xp = ConvertTo-SystemEventXPath -Spec $spec -Days $Days
            [object] $q = Invoke-SystemEventQuery -LogName $spec.LogName -XPath $xp -MaxEvents $MaxEvents -TimeoutSeconds $TimeoutSeconds
            $catErr = [string] $q.Error
            $raw = [int] $q.Raw
            foreach ($ev in @($q.Events)) {
                if ($null -eq $ev) { continue }
                if ($null -eq $ev.TimeCreated -or [datetime] $ev.TimeCreated -lt $since) { continue }
                if (-not (Test-SystemEventRule -Record $ev -Rules @($spec.Rules))) { continue }
                if ($spec.Key -eq 'LiveKernel' -and -not (Test-LiveKernelGpuEvent -Record $ev)) { continue }
                $matched.Add($ev)
            }
        } catch {
            $catErr = $_.Exception.Message
        }
        if (-not [string]::IsNullOrEmpty($catErr)) { $errors.Add(('{0}: {1}' -f $spec.Key, $catErr)) }

        [object[]] $sorted = @($matched | Sort-Object -Property TimeCreated -Descending)
        [string] $lastTime = ''; [int] $lastId = 0; [string] $lastProv = ''; [string] $lastMsg = ''
        if ($sorted.Count -gt 0) {
            $lastTime = ([datetime] $sorted[0].TimeCreated).ToString('yyyy-MM-dd HH:mm')
            $lastId   = [int] $sorted[0].Id
            $lastProv = [string] $sorted[0].ProviderName
            $lastMsg  = Get-SystemEventShortText -Record $sorted[0] -Key $spec.Key
        }

        [string[]] $brands = @()
        if ($spec.Key -eq 'Video') {
            [System.Collections.Generic.HashSet[string]] $bset = [System.Collections.Generic.HashSet[string]]::new()
            foreach ($ev in $sorted) {
                [string] $drv = [string] $ev.ProviderName
                if ($drv -eq 'Display') {
                    # 4101: Properties[0] = nombre del driver que se colgo.
                    try { $drv = [string] @($ev.Properties)[0].Value } catch { $drv = '' }
                }
                [string] $b = Get-GpuBrandFromDriverName -Name $drv
                if ($b) { $null = $bset.Add($b) }
            }
            $brands = @($bset | Sort-Object)
        }

        [object[]] $topApps = @()
        if ($spec.Key -eq 'AppCrash' -and $sorted.Count -gt 0) {
            [hashtable] $byApp = @{}
            foreach ($ev in $sorted) {
                [string] $app = ''
                try { $app = [string] @($ev.Properties)[0].Value } catch { $app = '' }
                if ([string]::IsNullOrWhiteSpace($app)) { $app = '(desconocido)' }
                $app = $app.Trim()
                if ($byApp.ContainsKey($app)) { $byApp[$app]++ } else { $byApp[$app] = 1 }
            }
            $topApps = @($byApp.GetEnumerator() |
                Sort-Object -Property @{ Expression = { $_.Value }; Descending = $true }, @{ Expression = { $_.Key } } |
                Select-Object -First 3 |
                ForEach-Object { [PSCustomObject]@{ Name = [string] $_.Key; Count = [int] $_.Value } })
        }

        $cats.Add([PSCustomObject]@{
            Key          = [string] $spec.Key
            Label        = [string] $spec.Label
            Source       = [string] $spec.Source
            IsError      = [bool]   $spec.IsError
            Count        = [int]    $matched.Count
            Capped       = [bool]   ($raw -ge $MaxEvents)
            LastTime     = $lastTime
            LastId       = $lastId
            LastProvider = $lastProv
            LastMessage  = $lastMsg
            Brands       = [string[]] $brands
            TopApps      = [object[]] $topApps
            Error        = $catErr
        })
    }

    $sw.Stop()
    return [PSCustomObject]@{
        WindowDays        = [int] $Days
        MaxEventsPerQuery = [int] $MaxEvents
        Since             = $since.ToString('yyyy-MM-dd')
        Categories        = $cats.ToArray()
        Errors            = [string[]] $errors.ToArray()
        ElapsedMs         = [int] $sw.ElapsedMilliseconds
    }
}

# ─── #154 (+ #132): lector de Windows y aptitud para Win11 (T-N1) ─────────────
# DEBE vivir en Telemetry.ps1: el snapshot corre en un job que dot-sourcea SOLO
# este archivo (Start-TelemetryJob), y tests/job-closure.ps1 marca como faltante
# cualquier funcion de otro archivo que el job alcance. La EVALUACION (veredicto,
# alertas, tabla de fechas, texto al cliente) vive en modules\Win11Readiness.ps1
# y corre en la sesion, sobre lo que esto junta. Get-PctkFirmwareType (core\) no
# existe en el job: el perfil se lo pasa por -FirmwareType y el job lee la misma
# variable de entorno.
# Solo lectura. Regla dura: lo que pide admin y no lo hay da 'sin acceso', NUNCA
# $false ni 'no' (un 'no' inventado vende un servicio que no hace falta).

function Test-WindowsReadinessElevated {
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function ConvertTo-WindowsReadinessErrorState {
    <#
        'sin acceso' si la excepcion (o una interna) es de permisos; 'no determinado'
        si es cualquier otra cosa. Win32_Tpm sin admin tira CimException con
        NativeErrorCode AccessDenied (HRESULT 0x80041003, medido 09-12);
        Confirm-SecureBootUEFI tira UnauthorizedAccessException.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object] $Exception)
    [object] $e = $Exception
    [int] $depth = 0
    while ($null -ne $e -and $depth -lt 8) {
        $depth++
        if ($e -is [System.UnauthorizedAccessException]) { return 'sin acceso' }
        [int] $hr = 0
        try { $hr = [int] $e.HResult } catch { $hr = 0 }
        # -2147024891 = 0x80070005 (E_ACCESSDENIED); -2147217405 = 0x80041003 (WBEM_E_ACCESS_DENIED)
        if ($hr -eq -2147024891 -or $hr -eq -2147217405) { return 'sin acceso' }
        if ($null -ne $e.PSObject.Properties['NativeErrorCode'] -and [string] $e.NativeErrorCode -eq 'AccessDenied') { return 'sin acceso' }
        [string] $msg = ''
        try { $msg = [string] $e.Message } catch { $msg = '' }
        if ($msg -match '0x80041003|0x80070005|Access is denied|Acceso denegado') { return 'sin acceso' }
        [object] $inner = $null
        if ($null -ne $e.PSObject.Properties['InnerException']) { $inner = $e.InnerException }
        $e = $inner
    }
    return 'no determinado'
}

function Get-HvciRegistryFacts {
    <#
        #155: lo que dice el registro de Integridad de memoria, CRUDO: el numero tal
        cual; valor o key ausente = 'no está'; sin permiso = 'sin acceso'; cualquier
        otro error = 'no determinado'. Nunca 0 ni $false inventados. Que significa
        cada valor NO se decide aca (ver Get-HvciOrigin en CoreIsolation.ps1).
        Acceso denegado en el registro = SecurityException (medido 29-12 con
        HKLM:\SECURITY\Policy); su mensaje sale traducido, por eso se mira el tipo.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param()
    [string[]] $names = @('Enabled', 'WasEnabledBy', 'ChangedInBootCycle')
    $facts = [ordered]@{}
    foreach ($n in $names) { $facts[$n] = 'no está' }
    try {
        $key = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' -ErrorAction Stop
        if ($null -ne $key) {
            foreach ($n in $names) {
                $prop = $key.PSObject.Properties[$n]
                if ($null -ne $prop -and $null -ne $prop.Value) { $facts[$n] = $prop.Value }
            }
        }
    }
    catch [System.Management.Automation.ItemNotFoundException] { }
    catch {
        [string] $state = 'sin acceso'
        if ($_.Exception -isnot [System.Security.SecurityException]) { $state = ConvertTo-WindowsReadinessErrorState -Exception $_.Exception }
        foreach ($n in $names) { $facts[$n] = $state }
    }
    return [PSCustomObject] $facts
}

function Test-PctkRyzenWin11 {
    # #132: el chequeo de CPPC / preferred cores aplica solo a AMD Ryzen con Win11.
    # Un solo predicado para el lector (decide si paga la consulta) y la evaluacion.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] [string] $CpuName, [int] $Build)
    return ($Build -ge 22000 -and ([string] $CpuName) -match '\bRyzen\b')
}

function Get-WindowsReadinessAmdPackage {
    <#
        #132: version del paquete de aprovisionamiento AMD.Power.Processor.Settings
        (lo instala el chipset driver de AMD; sin el vuelve el bug de preferred cores
        de Win11). Fuente: Get-ProvisioningPackage -AllInstalledPackages, cmdlet
        BINARIO del modulo Provisioning ("supported on Windows 11 client operating
        system only"; learn.microsoft.com/powershell/module/provisioning/get-provisioningpackage).
        La doc no dice la forma de la salida: PackageName/Version medidos 09-12 en la
        notebook de Mateo, que ademas mostro que anda SIN admin y tarda ~3,2 s. Por
        eso se llama solo con Ryzen + Win11.
        Devuelve '<version>' | 'no está' | 'sin acceso' | 'no verificable'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($null -eq (Get-Command -Name 'Get-ProvisioningPackage' -ErrorAction SilentlyContinue)) { return 'no verificable' }
    [object[]] $pkgs = @()
    try { $pkgs = @(Get-ProvisioningPackage -AllInstalledPackages -ErrorAction Stop) }
    catch {
        if ((ConvertTo-WindowsReadinessErrorState -Exception $_.Exception) -eq 'sin acceso') { return 'sin acceso' }
        return 'no verificable'
    }
    foreach ($p in $pkgs) {
        if ($null -eq $p -or $null -eq $p.PSObject.Properties['PackageName']) { continue }
        if ([string] $p.PackageName -ne 'AMD.Power.Processor.Settings') { continue }
        [string] $ver = ''
        if ($null -ne $p.PSObject.Properties['Version'] -and $null -ne $p.Version) { $ver = ([string] $p.Version).Trim() }
        if ([string]::IsNullOrWhiteSpace($ver)) { return 'no verificable' }
        return $ver
    }
    return 'no está'
}

function Get-WindowsReadinessPxHlpaVersion {
    <#
        PxHlpa64.sys <= 3.1.16 + VBS activo = Windows no arranca (release health 24H2,
        "Windows might not start on devices with old versions of the PxHlpa64.sys
        driver"; INFORME #150 § 3). Version por FileMajor/Minor/Build/PrivatePart:
        el string FileVersion puede no coincidir con las partes.
        Devuelve 'M.m.b.p' | 'no está' | 'sin acceso' | 'no determinado'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    [string] $root = [string] $env:SystemRoot
    if ([string]::IsNullOrWhiteSpace($root)) { $root = 'C:\Windows' }
    [string] $sysPath = Join-Path $root 'System32\drivers\PxHlpa64.sys'
    $item = $null
    try { $item = Get-Item -LiteralPath $sysPath -ErrorAction Stop }
    catch {
        if ($_.Exception -is [System.Management.Automation.ItemNotFoundException]) { return 'no está' }
        return (ConvertTo-WindowsReadinessErrorState -Exception $_.Exception)
    }
    if ($null -eq $item -or $null -eq $item.PSObject.Properties['VersionInfo'] -or $null -eq $item.VersionInfo) { return 'no determinado' }
    $vi = $item.VersionInfo
    try {
        [int] $maj = [int] $vi.FileMajorPart
        [int] $min = [int] $vi.FileMinorPart
        [int] $bld = [int] $vi.FileBuildPart
        [int] $prv = [int] $vi.FilePrivatePart
        if (($maj + $min + $bld + $prv) -gt 0) { return ('{0}.{1}.{2}.{3}' -f $maj, $min, $bld, $prv) }
    } catch { }
    [string] $fv = ''
    if ($null -ne $vi.PSObject.Properties['FileVersion'] -and $null -ne $vi.FileVersion) { $fv = [string] $vi.FileVersion }
    if ($fv -match '^\s*(\d+)[.,]\s*(\d+)[.,]\s*(\d+)(?:[.,]\s*(\d+))?') {
        [string] $p4 = '0'
        if ($Matches.ContainsKey(4) -and -not [string]::IsNullOrEmpty([string] $Matches[4])) { $p4 = [string] $Matches[4] }
        return ('{0}.{1}.{2}.{3}' -f $Matches[1], $Matches[2], $Matches[3], $p4)
    }
    return 'no determinado'
}

function Get-WindowsReadinessSystemDiskGb {
    <#
        Tamaño (GB binarios, como el resto del snapshot) del disco del sistema; 0 = no
        se pudo leer. Primero el volumen del sistema (Win32_LogicalDisk, ~15 ms): si
        ya pasa 64 GB, el disco tambien. Solo si el volumen es chico se pregunta el
        disco entero (Get-Partition | Get-Disk, ~1,1 s en frio), que es lo que pide
        Microsoft.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param()
    [string] $drive = [string] $env:SystemDrive
    if ([string]::IsNullOrWhiteSpace($drive)) { $drive = 'C:' }
    [double] $volGb = 0
    try {
        $ld = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $drive) -OperationTimeoutSec 2 -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $ld -and $null -ne $ld.PSObject.Properties['Size'] -and $null -ne $ld.Size) { $volGb = [math]::Round([double] $ld.Size / 1GB, 2) }
    } catch { return [double] 0 }
    if ($volGb -le 0 -or $volGb -ge 64) { return $volGb }
    try {
        $disk = Get-Partition -DriveLetter $drive.Substring(0, 1) -ErrorAction Stop | Get-Disk -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $disk -and $null -ne $disk.PSObject.Properties['Size'] -and [double] $disk.Size -gt 0) { return [math]::Round([double] $disk.Size / 1GB, 2) }
    } catch { }
    return $volGb
}

function Get-WindowsReadinessFacts {
    <#
    .SYNOPSIS
        #154 (+ #132): los DATOS crudos para decidir si el equipo pasa a Win11, si
        esta con parches y si le aplica ESU. Nunca tira: cada fuente en su try.
    .DESCRIPTION
        Estados de texto (viajan al snapshot y al CRM): 'si' | 'no' | 'sin acceso' |
        'no determinado'. Sin admin el TPM NO se consulta (Win32_Tpm tarda ~5 s en
        negar el acceso, medido 09-12) y queda 'sin acceso'; Secure Boot sale del
        registro (sin admin) y con admin se confirma con Confirm-SecureBootUEFI.
        -FirmwareType / -CpuName / -RamGb: lo que el llamador ya tiene (perfil o
        snapshot). Sin ellos se lee aca. RamGb = RAM INSTALADA (suma de modulos),
        no TotalPhysicalMemory: 4 GB instalados se ven como ~3,8 usables.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()] [string] $FirmwareType = '',
        [AllowEmptyString()] [string] $CpuName = '',
        [double] $RamGb = 0
    )

    [bool] $elevated = $false
    try { $elevated = [bool] (Test-WindowsReadinessElevated) } catch { $elevated = $false }

    # SO. En Win11 ProductName dice "Windows 10": la version sale del build.
    [string] $productName = ''; [string] $editionId = ''; [string] $displayVersion = ''
    [int] $build = 0; [int] $ubr = 0
    try {
        $osReg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        if ($null -ne $osReg) {
            if ($null -ne $osReg.PSObject.Properties['ProductName'])  { $productName = ([string] $osReg.ProductName).Trim() }
            if ($null -ne $osReg.PSObject.Properties['EditionID'])    { $editionId = ([string] $osReg.EditionID).Trim() }
            if ($null -ne $osReg.PSObject.Properties['DisplayVersion']) { $displayVersion = ([string] $osReg.DisplayVersion).Trim() }
            elseif ($null -ne $osReg.PSObject.Properties['ReleaseId']) { $displayVersion = ([string] $osReg.ReleaseId).Trim() }
            if ($null -ne $osReg.PSObject.Properties['CurrentBuild']) { [void] [int]::TryParse([string] $osReg.CurrentBuild, [ref] $build) }
            if ($null -ne $osReg.PSObject.Properties['UBR'] -and $null -ne $osReg.UBR) { [void] [int]::TryParse([string] $osReg.UBR, [ref] $ubr) }
        }
    } catch { }
    [string] $winVersion = ''
    if ($build -ge 22000) { $winVersion = 'Windows 11' } elseif ($build -ge 10240) { $winVersion = 'Windows 10' }

    # Firmware: el perfil pasa Get-PctkFirmwareType; el job (sin core\) lee la misma
    # variable de entorno que esa funcion.
    [string] $fw = ''
    if ($PSBoundParameters.ContainsKey('FirmwareType')) { $fw = [string] $FirmwareType }
    else {
        [string] $envFw = [string] [Environment]::GetEnvironmentVariable('firmware_type')
        if ($envFw -match '^(?i)UEFI$') { $fw = 'UEFI' } elseif ($envFw -match '^(?i)Legacy$') { $fw = 'Legacy' }
    }

    # Secure Boot: registro (sin admin); Confirm-SecureBootUEFI solo como
    # confirmacion con admin (sin admin tira UnauthorizedAccess; en Legacy no aplica).
    [string] $sb = 'no determinado'; [string] $sbSource = ''
    try {
        $sbReg = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction Stop
        if ($null -ne $sbReg -and $null -ne $sbReg.PSObject.Properties['UEFISecureBootEnabled'] -and $null -ne $sbReg.UEFISecureBootEnabled) {
            $sb = 'no'
            if ([int] $sbReg.UEFISecureBootEnabled -eq 1) { $sb = 'si' }
            $sbSource = 'registro'
        }
    } catch {
        if ($_.Exception -is [System.Management.Automation.ItemNotFoundException] -and $fw -eq 'Legacy') { $sb = 'no'; $sbSource = 'registro' }
        else { $sb = ConvertTo-WindowsReadinessErrorState -Exception $_.Exception }
    }
    if ($elevated -and $fw -ne 'Legacy') {
        try {
            [object] $conf = Confirm-SecureBootUEFI -ErrorAction Stop
            if ($conf -is [bool]) {
                $sb = 'no'
                if ($conf) { $sb = 'si' }
                $sbSource = 'Confirm-SecureBootUEFI'
            }
        } catch { }
    }

    # TPM (Win32_Tpm pide admin).
    [string] $tpmPresent = 'no determinado'; [string] $tpmEnabled = 'no determinado'
    [string] $tpmActivated = 'no determinado'; [string] $tpmSpec = ''
    if (-not $elevated) {
        # Regla dura (#154): sin admin = 'sin acceso', NUNCA $false.
        $tpmPresent = 'sin acceso'; $tpmEnabled = 'sin acceso'; $tpmActivated = 'sin acceso'; $tpmSpec = 'sin acceso'
    }
    else {
        try {
            $tpm = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm -OperationTimeoutSec 5 -ErrorAction Stop | Select-Object -First 1
            if ($null -eq $tpm) {
                # Sin instancia: no hay TPM o esta apagado en el firmware (fTPM/PTT off).
                $tpmPresent = 'no'; $tpmEnabled = 'no'; $tpmActivated = 'no'
            }
            else {
                $tpmPresent = 'si'
                foreach ($pair in @(@('IsEnabled_InitialValue', 'E'), @('IsActivated_InitialValue', 'A'))) {
                    [string] $st = 'no determinado'
                    if ($null -ne $tpm.PSObject.Properties[$pair[0]] -and $null -ne $tpm.($pair[0])) {
                        $st = 'no'
                        if ([bool] $tpm.($pair[0])) { $st = 'si' }
                    }
                    if ($pair[1] -eq 'E') { $tpmEnabled = $st } else { $tpmActivated = $st }
                }
                if ($null -ne $tpm.PSObject.Properties['SpecVersion'] -and $null -ne $tpm.SpecVersion) { $tpmSpec = ([string] $tpm.SpecVersion).Trim() }
            }
        } catch {
            [string] $tst = ConvertTo-WindowsReadinessErrorState -Exception $_.Exception
            $tpmPresent = $tst; $tpmEnabled = $tst; $tpmActivated = $tst; $tpmSpec = $tst
        }
    }

    # RAM instalada y CPU (del llamador si las tiene).
    [double] $ram = $RamGb
    if ($ram -le 0) {
        try {
            foreach ($m in @(Get-CimInstance -ClassName Win32_PhysicalMemory -OperationTimeoutSec 2 -ErrorAction Stop)) {
                if ($null -ne $m -and $null -ne $m.PSObject.Properties['Capacity'] -and $null -ne $m.Capacity) { $ram += [double] $m.Capacity / 1GB }
            }
        } catch { $ram = 0 }
    }
    $ram = [math]::Round($ram, 2)
    [string] $cpu = ([string] $CpuName).Trim()
    if ([string]::IsNullOrWhiteSpace($cpu) -or $cpu -eq 'Unknown') {
        $cpu = ''
        try {
            $cpuRaw = Get-CimInstance -ClassName Win32_Processor -OperationTimeoutSec 2 -ErrorAction Stop | Select-Object -First 1
            if ($null -ne $cpuRaw -and $null -ne $cpuRaw.PSObject.Properties['Name'] -and $null -ne $cpuRaw.Name) { $cpu = ([string] $cpuRaw.Name).Trim() }
        } catch { }
    }

    [double] $diskGb = 0
    try { $diskGb = [double] (Get-WindowsReadinessSystemDiskGb) } catch { $diskGb = 0 }
    [string] $px = 'no determinado'
    try { $px = [string] (Get-WindowsReadinessPxHlpaVersion) } catch { $px = 'no determinado' }
    [string] $amd = 'no aplica'
    if (Test-PctkRyzenWin11 -CpuName $cpu -Build $build) {
        try { $amd = [string] (Get-WindowsReadinessAmdPackage) } catch { $amd = 'no verificable' }
    }

    return [PSCustomObject]@{
        ProductName         = $productName
        EditionId           = $editionId
        DisplayVersion      = $displayVersion
        Build               = $build
        Ubr                 = $ubr
        WindowsVersion      = $winVersion
        Elevated            = $elevated
        FirmwareType        = $fw
        SecureBoot          = $sb
        SecureBootSource    = $sbSource
        TpmPresent          = $tpmPresent
        TpmEnabled          = $tpmEnabled
        TpmActivated        = $tpmActivated
        TpmSpecVersion      = $tpmSpec
        RamGb               = $ram
        SystemDiskGb        = $diskGb
        CpuName             = $cpu
        PxHlpa64            = $px
        AmdProcessorPackage = $amd
    }
}

# ─── Get-SystemSnapshot ───────────────────────────────────────────────────────
function Get-SystemSnapshot {
    <#
    .SYNOPSIS
        Recopila el estado del sistema vía CIM/WMI y retorna un PSCustomObject estructurado.
        Garantía de partial-snapshot (§3c): SIEMPRE retorna aunque alguna query falle/timeout/skip.
        Campos nuevos: IsVirtualMachine, VmVendor, QueryTimings (§5).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Pre', 'Post')]
        [string] $Phase
    )

    # ── QueryTimings: hashtable para registrar ms / 'timeout' / 'skipped' por query ──
    [hashtable] $qt = @{}
    [System.Diagnostics.Stopwatch] $sw = [System.Diagnostics.Stopwatch]::new()

    # ── VM detection (usa Win32_ComputerSystem que consultamos de todos modos) ──
    # T-N1: Test-IsVirtualMachine esta definida en este mismo archivo.
    $csRaw = $null
    try {
        $sw.Restart()
        $csRaw = Get-CimInstance -ClassName Win32_ComputerSystem -OperationTimeoutSec 2 -ErrorAction SilentlyContinue
        $qt['Win32_ComputerSystem'] = [int] $sw.ElapsedMilliseconds
    } catch { $qt['Win32_ComputerSystem'] = 'timeout' }

    # ── #28: identidad fisica del equipo (2026-07-25) ────────────────────────
    # Win32_BIOS ya se consultaba adentro de Test-IsVirtualMachine y se descartaba.
    # Aca se consulta UNA vez, se instrumenta el timing como el resto, y se pasa a
    # la deteccion de VM para que no re-consulte. El SerialNumber es el Service Tag
    # en Dell (7 chars) y el serial de fabrica en el resto: es lo que se necesita
    # para pedir repuestos (caso Olivo). Vacio en clones/PCs armadas, que es correcto.
    $biosRaw = $null
    try {
        $sw.Restart()
        $biosRaw = Get-CimInstance -ClassName Win32_BIOS -OperationTimeoutSec 2 -ErrorAction SilentlyContinue
        $qt['Win32_BIOS'] = [int] $sw.ElapsedMilliseconds
    } catch { $qt['Win32_BIOS'] = 'timeout' }

    [string] $machineModel  = if ($null -ne $csRaw   -and $csRaw.PSObject.Properties['Model']          -and $null -ne $csRaw.Model)            { ([string]$csRaw.Model).Trim() }            else { '' }
    [string] $machineVendor = if ($null -ne $csRaw   -and $csRaw.PSObject.Properties['Manufacturer']   -and $null -ne $csRaw.Manufacturer)     { ([string]$csRaw.Manufacturer).Trim() }     else { '' }
    [string] $machineSerial = if ($null -ne $biosRaw -and $biosRaw.PSObject.Properties['SerialNumber'] -and $null -ne $biosRaw.SerialNumber)   { ([string]$biosRaw.SerialNumber).Trim() }   else { '' }
    # #28 (remate): SystemSKUNumber y SystemFamily desambiguan el equipo cuando
    # Model viene enmascarado (Lenovo "82K2", HP "15-fd0xxx"). Salen del MISMO
    # $csRaw que ya se consulto: cero queries nuevas.
    [string] $machineSku    = if ($null -ne $csRaw   -and $csRaw.PSObject.Properties['SystemSKUNumber'] -and $null -ne $csRaw.SystemSKUNumber) { ([string]$csRaw.SystemSKUNumber).Trim() } else { '' }
    [string] $machineFamily = if ($null -ne $csRaw   -and $csRaw.PSObject.Properties['SystemFamily']    -and $null -ne $csRaw.SystemFamily)    { ([string]$csRaw.SystemFamily).Trim() }    else { '' }

    $vmInfo = Test-IsVirtualMachine -ComputerSystem $csRaw -Bios $biosRaw
    [bool]   $isVM    = $vmInfo.IsVirtual
    [string] $vmVendor = $vmInfo.Vendor

    # ── CPU (keep — CIM rapido) ──────────────────────────────────────────────
    $cpu = [PSCustomObject]@{ Name = 'Unknown'; Cores = 0; Threads = 0 }
    try {
        $sw.Restart()
        $cpuRaw = Get-CimInstance -ClassName Win32_Processor -OperationTimeoutSec 2 -ErrorAction Stop | Select-Object -First 1
        $qt['Win32_Processor'] = [int] $sw.ElapsedMilliseconds
        if ($cpuRaw) {
            $cpu = [PSCustomObject]@{
                Name    = [string] $cpuRaw.Name.Trim()
                Cores   = [int]    $cpuRaw.NumberOfCores
                Threads = [int]    $cpuRaw.NumberOfLogicalProcessors
            }
        }
    } catch { $qt['Win32_Processor'] = 'timeout' }

    # ── GPU (keep — CIM rapido) ───────────────────────────────────────────────
    $gpus = @()
    try {
        $sw.Restart()
        $gpus = @(
            Get-CimInstance -ClassName Win32_VideoController -OperationTimeoutSec 2 -ErrorAction Stop | ForEach-Object {
                [PSCustomObject]@{
                    Name          = [string] $_.Name
                    Type          = [string] $(if ($_.Name -match 'NVIDIA|GeForce|RTX|GTX|Radeon RX|Radeon VII|Arc') { 'Dedicated' } else { 'Integrated' })
                    DriverVersion = [string] $_.DriverVersion
                }
            }
        )
        $qt['Win32_VideoController'] = [int] $sw.ElapsedMilliseconds
    } catch { $qt['Win32_VideoController'] = 'timeout' }

    # ── RAM total (reusar $csRaw ya consultado) ───────────────────────────────
    $ramTotalGb = if ($csRaw) { [math]::Round($csRaw.TotalPhysicalMemory / 1GB, 2) } else { [double]0 }

    # ── RAM slots (keep — CIM rapido) ─────────────────────────────────────────
    $ramSlots = @()
    try {
        $sw.Restart()
        $ramSlots = @(
            Get-CimInstance -ClassName Win32_PhysicalMemory -OperationTimeoutSec 2 -ErrorAction Stop |
                Where-Object { $_.Capacity -gt 0 } |
                ForEach-Object {
                    [PSCustomObject]@{
                        Slot         = [string] $_.DeviceLocator
                        CapacityGb   = [double] [math]::Round($_.Capacity / 1GB, 2)
                        SpeedMhz     = [int]    $_.Speed
                        Manufacturer = [string] $_.Manufacturer
                    }
                }
        )
        $qt['Win32_PhysicalMemory'] = [int] $sw.ElapsedMilliseconds
    } catch { $qt['Win32_PhysicalMemory'] = 'timeout' }

    # ── Discos físicos (keep — Get-PhysicalDisk anda en VM) ───────────────────
    # SMART (Get-StorageReliabilityCounter) skip en VM (§3d): cuelga en disco virtual.
    $diskList = [System.Collections.Generic.List[PSCustomObject]]::new()
    $sw.Restart()
    $physEnv = Invoke-WithTimeout -TimeoutSeconds 20 -Default @() -ScriptBlock {
        @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    }
    $physDisks = $physEnv.Value
    $qt['Get-PhysicalDisk'] = if ($physEnv.TimedOut) { 'timeout' } else { [int] $sw.ElapsedMilliseconds }
    foreach ($physDisk in $physDisks) {
        $tempC    = $null
        $wearPct  = $null
        $readErr  = $null
        $writeErr = $null
        $smartTimedOut = $false
        if (-not $isVM) {
            # SMART solo en HW físico
            $sw.Restart()
            $relEnv = Invoke-WithTimeout -TimeoutSeconds 12 -Default $null -ScriptBlock {
                param($d)
                $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
            } -ArgumentList @($physDisk)
            $rel = $relEnv.Value | Select-Object -First 1
            $smartTimedOut = [bool] $relEnv.TimedOut
            $qt['Get-StorageReliabilityCounter'] = if ($relEnv.TimedOut) { 'timeout' } else { [int] $sw.ElapsedMilliseconds }
            if ($rel) {
                if ($null -ne $rel.PSObject.Properties['Temperature'] -and [int]$rel.Temperature -gt 0) {
                    $tempC = [int]$rel.Temperature
                }
                if ($null -ne $rel.PSObject.Properties['Wear'] -and $null -ne $rel.Wear) {
                    $wearPct = [int]$rel.Wear
                }
                $readErr  = if ($null -ne $rel.PSObject.Properties['ReadErrorsTotal'])  { $rel.ReadErrorsTotal  } else { $null }
                $writeErr = if ($null -ne $rel.PSObject.Properties['WriteErrorsTotal']) { $rel.WriteErrorsTotal } else { $null }
            }
        } else {
            $qt['Get-StorageReliabilityCounter'] = 'skipped'
        }
        [string] $diskMedia = ConvertTo-DiskMediaTypeLabel -Raw $physDisk.MediaType
        if ($diskMedia -eq 'Desconocido') { $diskMedia = 'Unspecified' }
        $diskList.Add([PSCustomObject]@{
            Name         = [string] $physDisk.FriendlyName
            # #3: label, no el UInt16 crudo que da el runspace ('0' = Healthy).
            # El dato queda en ingles (como lo da Get-PhysicalDisk en una sesion
            # normal y como lo lee el CRM); la traduccion es de quien lo muestra.
            MediaType    = $diskMedia
            SizeGb       = [double] [math]::Round($physDisk.Size / 1GB, 2)
            HealthStatus = ConvertTo-DiskHealthLabel -Raw $physDisk.HealthStatus
            TempC        = $tempC
            WearPct      = $wearPct
            ReadErrors   = $readErr
            WriteErrors  = $writeErr
            SmartTimedOut = $smartTimedOut
        })
    }
    [PSCustomObject[]] $disks = $diskList.ToArray()

    # ── Volumenes (keep — no se cuelga, base del Compare) ────────────────────
    $volumes = @()
    $sw.Restart()
    $volResult = Invoke-WithTimeout -TimeoutSeconds 5 -Default @() -ScriptBlock {
        @(
            Get-Volume |
                Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystem -ne 'FAT32' } |
                ForEach-Object {
                    [double] $sizeGb = [math]::Round($_.Size / 1GB, 2)
                    [double] $freeGb = [math]::Round($_.SizeRemaining / 1GB, 2)
                    [PSCustomObject]@{
                        Letter  = [string] $_.DriveLetter
                        Label   = [string] $_.FileSystemLabel
                        SizeGb  = $sizeGb
                        FreeGb  = $freeGb
                        UsedPct = if ($sizeGb -gt 0) {
                            [double] [math]::Round((($sizeGb - $freeGb) / $sizeGb) * 100, 1)
                        } else { [double]0 }
                    }
                }
        )
    }
    $qt['Get-Volume'] = [int] $sw.ElapsedMilliseconds
    # T-N2: envelope garantiza .Value siempre array — shape invariant de Volumes preservado.
    $volumes = $volResult.Value

    # ── Page File (keep — CIM rapido) ─────────────────────────────────────────
    [PSCustomObject] $pageFile = [PSCustomObject]@{ CurrentUsageMb = $null; PeakUsageMb = $null }
    try {
        $sw.Restart()
        [object] $pfRaw = Get-CimInstance -ClassName Win32_PageFileUsage -OperationTimeoutSec 2 -ErrorAction Stop
        $qt['Win32_PageFileUsage'] = [int] $sw.ElapsedMilliseconds
        $pageFile = [PSCustomObject]@{
            CurrentUsageMb = if ($pfRaw) { [int]$pfRaw.CurrentUsage } else { $null }
            PeakUsageMb    = if ($pfRaw) { [int]$pfRaw.PeakUsage }    else { $null }
        }
    } catch { $qt['Win32_PageFileUsage'] = 'timeout' }

    # ── Servicios (keep — base del Compare) ───────────────────────────────────
    [string[]] $bloatNames = @(
        'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc',
        'Spooler', 'PrintNotify', 'Fax', 'WMPNetworkSvc',
        'RemoteRegistry', 'RemoteAccess', 'DiagTrack', 'dmwappushservice'
    )
    [PSCustomObject] $services = [PSCustomObject]@{ RunningCount = 0; BloatRunning = [string[]]@() }
    $sw.Restart()
    $svcEnv = Invoke-WithTimeout -TimeoutSeconds 5 -Default $null -ScriptBlock {
        param([string[]] $bNames)
        $running = @(Get-Service | Where-Object { $_.Status -eq 'Running' })
        $bloat   = @($running | Where-Object { $_.Name -in $bNames } | Select-Object -ExpandProperty Name)
        [PSCustomObject]@{ RunningCount = [int]$running.Count; BloatRunning = [string[]]$bloat }
    } -ArgumentList @(,$bloatNames)
    $qt['Get-Service'] = [int] $sw.ElapsedMilliseconds
    if ($svcEnv.Ok) { $services = $svcEnv.Value | Select-Object -First 1 }

    # ── Startup (keep — registry, rapido) ─────────────────────────────────────
    [int] $startupCount = 0
    try {
        foreach ($key in @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
        )) {
            if (Test-Path $key) {
                $startupCount += @(
                    (Get-ItemProperty $key).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }
                ).Count
            }
        }
        foreach ($folder in @(
            "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup",
            "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup"
        )) {
            if (Test-Path $folder) { $startupCount += @(Get-ChildItem $folder -File -ErrorAction SilentlyContinue).Count }
        }
    } catch { }

    # ── Top procesos (keep) ───────────────────────────────────────────────────
    [PSCustomObject[]] $topProcs = @()
    $sw.Restart()
    $procsResult = Invoke-WithTimeout -TimeoutSeconds 5 -Default @() -ScriptBlock {
        @(
            Get-Process |
                Sort-Object WorkingSet64 -Descending |
                Select-Object -First 5 |
                ForEach-Object {
                    [PSCustomObject]@{
                        Name         = [string] $_.Name
                        WorkingSetMb = [double] [math]::Round($_.WorkingSet64 / 1MB, 1)
                    }
                }
        )
    }
    $qt['Get-Process'] = [int] $sw.ElapsedMilliseconds
    $topProcs = $procsResult.Value

    # ── Chassis / Batería ─────────────────────────────────────────────────────
    # Chassis: keep (CIM rapido). Batería: skip en VM (§3d).
    [PSCustomObject] $battery = $null
    $encRaw = $null
    try {
        $sw.Restart()
        $encRaw = Get-CimInstance -ClassName Win32_SystemEnclosure -OperationTimeoutSec 2 -ErrorAction Stop
        $qt['Win32_SystemEnclosure'] = [int] $sw.ElapsedMilliseconds
    } catch { $qt['Win32_SystemEnclosure'] = 'timeout' }

    [int] $chassisType = if ($encRaw -and $encRaw.ChassisTypes.Count -gt 0) { [int]$encRaw.ChassisTypes[0] } else { 0 }
    if (-not $isVM -and $chassisType -in @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)) {
        try {
            $sw.Restart()
            # [object[]] + indexado: con DOS baterias (ThinkPad con interna +
            # externa) Get-CimInstance devuelve un ARRAY, y el cast [int] de
            # EstimatedChargeRemaining sobre un array revienta.
            [object[]] $batAll = @(Get-CimInstance -ClassName Win32_Battery -OperationTimeoutSec 2 -ErrorAction Stop)
            $qt['Win32_Battery'] = [int] $sw.ElapsedMilliseconds

            [object] $bat = $null
            if ($batAll.Count -gt 0) { $bat = $batAll[0] }

            if ($bat) {
                # La salud NO sale de Win32_Battery: esa clase devuelve las
                # capacidades vacias en la mayoria de las notebooks. Ver
                # Get-BatteryHealth (root\wmi -> powercfg -> Win32_Battery).
                $sw.Restart()
                [object] $health = Get-BatteryHealth -TimeoutSeconds 2
                $qt['BatteryHealth'] = [int] $sw.ElapsedMilliseconds

                # #160 T1: los mWh que ya se leian y se descartaban. Sin dato, $null.
                $designMwh = _BatteryProp -Instance $health -Name 'DesignedMwh'
                $fullMwh   = _BatteryProp -Instance $health -Name 'FullChargedMwh'

                $battery = [PSCustomObject]@{
                    ChargePercent = [int] $bat.EstimatedChargeRemaining
                    HealthPercent = $(if ($null -ne $health) { $health.Percent }    else { $null })
                    HealthSource  = $(if ($null -ne $health) { $health.Source }     else { $null })
                    CycleCount    = $(if ($null -ne $health) { $health.CycleCount } else { $null })
                    Status        = [string] $(switch ($bat.BatteryStatus) {
                        1 { 'Discharging' }  2 { 'AC' }  3 { 'FullyCharged' }
                        4 { 'Low' }          5 { 'Critical' }  default { 'Unknown' }
                    })
                    DesignCapacityMwh     = $(if ([int] $designMwh -gt 0) { [int] $designMwh } else { $null })
                    FullChargeCapacityMwh = $(if ([int] $fullMwh -gt 0)   { [int] $fullMwh }   else { $null })
                }
            }
        } catch { $qt['Win32_Battery'] = 'timeout' }
    } else {
        if ($isVM) { $qt['Win32_Battery'] = 'skipped' }
    }

    # ── Antivirus — SecurityCenter2 (skip en VM) + Defender (skip en VM) ─────
    # IsActive es lo que cuenta para detectar conflictos: cuando hay un AV
    # de terceros corriendo, Defender entra automaticamente en Passive Mode
    # y sigue reportando AntivirusEnabled=$true pero NO escanea activamente.
    # Distinguimos:
    #   Enabled  = el motor esta habilitado (puede estar pasivo)
    #   IsActive = esta protegiendo en tiempo real ahora mismo
    #
    # SecurityCenter2 enumera TODOS los AV registrados, incluido Windows
    # Defender. Para evitar duplicado al agregar despues via Get-MpComputerStatus,
    # skipeamos Defender en este loop (matching por displayName o por
    # pathToSignedReportingExe). El MpComputerStatus tiene info mas rica
    # (AMRunningMode) y debe ser la fuente unica de verdad para Defender.
    [System.Collections.Generic.List[PSCustomObject]] $avList =
        [System.Collections.Generic.List[PSCustomObject]]::new()
    if (-not $isVM) {
        try {
            $sw.Restart()
            foreach ($av in @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct `
                              -OperationTimeoutSec 5 -ErrorAction Stop)) {
                [string] $displayName = [string] $av.displayName
                [string] $exePath = ''
                if ($null -ne $av.PSObject.Properties['pathToSignedReportingExe']) {
                    $exePath = [string] $av.pathToSignedReportingExe
                }
                # Skip Defender — sera agregado abajo con info detallada.
                if ($displayName -match '(?i)Windows\s*Defender|Microsoft\s*Defender' -or
                    $exePath -match '(?i)\\Windows Defender\\|\\MsMpeng\.exe') {
                    continue
                }

                # Decode productState para AVs de terceros:
                # bit 0x1000 del DWORD = "product enabled". Mas confiable que el
                # substring approach previo, que asumia un nibble especifico.
                [bool] $enabled = (([int64] $av.productState -band 0x1000) -ne 0)

                $avList.Add([PSCustomObject]@{
                    Name           = $displayName
                    Enabled        = $enabled
                    IsActive       = $enabled
                    IsNative       = $false
                    AMRunningMode  = $null
                })
            }
            $qt['root/SecurityCenter2'] = [int] $sw.ElapsedMilliseconds
        } catch { $qt['root/SecurityCenter2'] = 'timeout' }

        # Defender
        $sw.Restart()
        $defEnv = Invoke-WithTimeout -TimeoutSeconds 5 -Default $null -ScriptBlock {
            Get-MpComputerStatus -ErrorAction Stop
        }
        $qt['Get-MpComputerStatus'] = [int] $sw.ElapsedMilliseconds
        $defResult = $defEnv.Value | Select-Object -First 1
        if ($null -ne $defResult) {
            # AMRunningMode: 'Normal' | 'Passive Mode' | 'SxS Passive Mode' |
            # 'EDR Block Mode'. Solo 'Normal' significa que Defender esta
            # escaneando en tiempo real; los modos pasivos son explicitos
            # "otro AV se hizo cargo".
            [string] $runningMode = ''
            if ($null -ne $defResult.PSObject.Properties['AMRunningMode']) {
                $runningMode = [string] $defResult.AMRunningMode
            }
            [bool] $defEnabled = [bool] $defResult.AntivirusEnabled
            [bool] $defActive  = $defEnabled -and ($runningMode -eq 'Normal' -or [string]::IsNullOrEmpty($runningMode))
            $avList.Add([PSCustomObject]@{
                Name           = 'Windows Defender'
                Enabled        = $defEnabled
                IsActive       = $defActive
                IsNative       = [bool] $true
                AMRunningMode  = $runningMode
            })
        }
    } else {
        $qt['root/SecurityCenter2']  = 'skipped'
        $qt['Get-MpComputerStatus']  = 'skipped'
    }

    # ── Temperatura CPU + Thermal zones — DEDUPE: 1 sola query, derivar ambos campos ──
    # Skip en VM (§3d): sin ACPI thermal en VM.
    [object] $cpuTempC = $null
    [PSCustomObject[]] $thermalZones = @()
    if (-not $isVM) {
        try {
            $sw.Restart()
            [object[]] $zones = @(
                Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature `
                    -OperationTimeoutSec 5 -ErrorAction Stop
            )
            $qt['MSAcpi_ThermalZoneTemperature'] = [int] $sw.ElapsedMilliseconds
            if ($zones.Count -gt 0) {
                $cpuTempC = [math]::Round(($zones[0].CurrentTemperature - 2732) / 10.0, 1)
                $thermalZones = @(
                    $zones | ForEach-Object {
                        [PSCustomObject]@{
                            Zone  = [string] $_.InstanceName
                            TempC = [double] [math]::Round(($_.CurrentTemperature - 2732) / 10.0, 1)
                        }
                    }
                )
            }
        } catch { $qt['MSAcpi_ThermalZoneTemperature'] = 'timeout' }
    } else {
        $qt['MSAcpi_ThermalZoneTemperature'] = 'skipped'
    }

    # ── Uptime (keep — CIM rapido) ─────────────────────────────────────────────
    [double] $uptimeHours = 0
    try {
        $sw.Restart()
        [object] $os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 2 -ErrorAction Stop
        $qt['Win32_OperatingSystem'] = [int] $sw.ElapsedMilliseconds
        if ($os) { $uptimeHours = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1) }
    } catch { $qt['Win32_OperatingSystem'] = 'timeout' }

    # ── Multiple AV ───────────────────────────────────────────────────────────
    [bool] $multipleAv = (@($avList | Where-Object { $_.IsActive }).Count -gt 1)

    # ── Device Guard / VBS / HVCI status (inline, sin dependency externa) ─────
    # Se inlinea aca en lugar de llamar a Get-CoreIsolationStatus porque
    # Start-TelemetryJob solo dot-sourcea Telemetry.ps1 en el job runspace.
    # keep en VM (DeviceGuard puede estar configurado incluso en VM).
    [PSCustomObject] $deviceGuard = $null
    try {
        $sw.Restart()
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' `
                              -ClassName Win32_DeviceGuard -OperationTimeoutSec 2 -ErrorAction Stop
        $qt['Win32_DeviceGuard'] = [int] $sw.ElapsedMilliseconds
        if ($null -ne $dg) {
            [int] $vbsStatus = 0
            if ($null -ne $dg.PSObject.Properties['VirtualizationBasedSecurityStatus']) {
                $vbsStatus = [int] $dg.VirtualizationBasedSecurityStatus
            }
            [int[]] $svcRunning = @()
            if ($null -ne $dg.PSObject.Properties['SecurityServicesRunning']) {
                $svcRunning = @($dg.SecurityServicesRunning | ForEach-Object { [int] $_ })
            }
            $deviceGuard = [PSCustomObject]@{
                VbsConfigured          = ($vbsStatus -ge 1)
                VbsRunning             = ($vbsStatus -eq 2)
                HvciRunning            = ($svcRunning -contains 2)
                CredentialGuardRunning = ($svcRunning -contains 1)
            }
        }
    } catch { $qt['Win32_DeviceGuard'] = 'timeout' }

    # #155: quien prendio Integridad de memoria. Solo registro (no depende del WMI
    # de arriba). Los valores viajan crudos; la interpretacion es de la sesion.
    [PSCustomObject] $hvciRegistry = Get-HvciRegistryFacts

    # ── USB + HID devices (skip en VM — §3d) ─────────────────────────────────
    [PSCustomObject[]] $usbDevices = @()
    [PSCustomObject[]] $hidDevices = @()
    if (-not $isVM) {
        $sw.Restart()
        $usbResult = Invoke-WithTimeout -TimeoutSeconds 6 -Default @() -ScriptBlock {
            @(
                Get-PnpDevice -Class USB -Status OK -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        [PSCustomObject]@{
                            FriendlyName = [string] $_.FriendlyName
                            InstanceId   = [string] $_.InstanceId
                        }
                    }
            )
        }
        $qt['Get-PnpDevice-USB'] = [int] $sw.ElapsedMilliseconds
        $usbDevices = $usbResult.Value

        $sw.Restart()
        $hidResult = Invoke-WithTimeout -TimeoutSeconds 6 -Default @() -ScriptBlock {
            @(
                Get-PnpDevice -Class HIDClass -Status OK -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        [PSCustomObject]@{
                            FriendlyName = [string] $_.FriendlyName
                            Manufacturer = [string] $_.Manufacturer
                        }
                    }
            )
        }
        $qt['Get-PnpDevice-HID'] = [int] $sw.ElapsedMilliseconds
        $hidDevices = $hidResult.Value
    } else {
        $qt['Get-PnpDevice-USB'] = 'skipped'
        $qt['Get-PnpDevice-HID'] = 'skipped'
    }

    # ── DNS servers IPv4 por adapter activo (keep) ────────────────────────────
    [hashtable] $dnsServers = @{}
    $sw.Restart()
    $dnsEnv = Invoke-WithTimeout -TimeoutSeconds 5 -Default $null -ScriptBlock {
        $h = @{}
        foreach ($entry in @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue |
                              Where-Object { $_.AddressFamily -eq 2 -and $_.ServerAddresses.Count -gt 0 })) {
            $h[$entry.InterfaceAlias] = [string[]] @($entry.ServerAddresses)
        }
        $h
    }
    $qt['Get-DnsClientServerAddress'] = [int] $sw.ElapsedMilliseconds
    if ($dnsEnv.Ok) { $dnsServers = $dnsEnv.Value | Select-Object -First 1 }

    # ── Programas instalados (keep) ───────────────────────────────────────────
    # Filter regex matches OEM utilities, drivers, dev tools, gaming clients,
    # browsers, hardware monitors — todo lo que un tecnico de service quiere ver.
    [string] $vendorFilter = 'AMD|NVIDIA|Intel|Steam|Discord|Chrome|Edge|Firefox|HP|Lenovo|Dell|Asus|MSI|Logitech|Razer|Realtek|Visual Studio|Office|WhatsApp|OBS|7-Zip|WinRAR|Notepad\+\+|Git for|Docker|Python|Node|VLC|Spotify|Adobe'
    [PSCustomObject[]] $installedRelevant = @()
    $sw.Restart()
    $installedResult = Invoke-WithTimeout -TimeoutSeconds 5 -Default @() -ScriptBlock {
        param([string] $vFilter)
        [string[]] $hives = @(
            'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        @(
            Get-ItemProperty $hives -ErrorAction SilentlyContinue |
                Where-Object {
                    $null -ne $_.PSObject.Properties['DisplayName'] -and
                    -not [string]::IsNullOrWhiteSpace($_.DisplayName) -and
                    $_.DisplayName -match $vFilter
                } |
                ForEach-Object {
                    [PSCustomObject]@{
                        Name      = [string] $_.DisplayName
                        Version   = if ($null -ne $_.PSObject.Properties['DisplayVersion']) { [string] $_.DisplayVersion } else { '' }
                        Publisher = if ($null -ne $_.PSObject.Properties['Publisher']) { [string] $_.Publisher } else { '' }
                    }
                } |
                Sort-Object Name -Unique
        )
    } -ArgumentList @($vendorFilter)
    $qt['InstalledPrograms'] = [int] $sw.ElapsedMilliseconds
    $installedRelevant = $installedResult.Value

    # ── Steam / CS2 detection + cfg parsing (keep — condicional) ─────────────
    [PSCustomObject] $steam = $null
    $sw.Restart()
    $steamEnv = Invoke-WithTimeout -TimeoutSeconds 5 -Default $null -ScriptBlock {
        try {
            $reg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue
            if ($null -eq $reg -or $null -eq $reg.PSObject.Properties['InstallPath']) { return $null }
            [string] $sp = [string] $reg.InstallPath
            [string] $cs2p = Join-Path $sp 'steamapps\common\Counter-Strike Global Offensive'
            [bool] $cs2i = Test-Path -Path $cs2p -PathType Container

            [string[]] $autoLines = @()
            if ($cs2i) {
                [string] $aePath = Join-Path $cs2p 'game\csgo\cfg\autoexec.cfg'
                if (Test-Path $aePath) {
                    $autoLines = @(Get-Content -LiteralPath $aePath -ErrorAction SilentlyContinue)
                }
            }

            [string] $launchOpts = ''
            [string] $udDir = Join-Path $sp 'userdata'
            if (Test-Path $udDir) {
                foreach ($uDir in @(Get-ChildItem -Path $udDir -Directory -ErrorAction SilentlyContinue)) {
                    [string] $lcfg = Join-Path $uDir.FullName 'config\localconfig.vdf'
                    if (Test-Path $lcfg) {
                        [string] $raw = Get-Content -LiteralPath $lcfg -Raw -ErrorAction SilentlyContinue
                        if ($raw -match '"730"\s*\{[^}]*"LaunchOptions"\s*"([^"]*)"') {
                            $launchOpts = $Matches[1]
                            break
                        }
                    }
                }
            }

            [PSCustomObject]@{
                Installed        = $true
                Path             = $sp
                Cs2Installed     = $cs2i
                Cs2Path          = if ($cs2i) { $cs2p } else { '' }
                AutoexecLines    = $autoLines
                Cs2LaunchOptions = $launchOpts
            }
        } catch { $null }
    }
    $qt['Steam'] = [int] $sw.ElapsedMilliseconds
    $steam = $steamEnv.Value | Select-Object -First 1

    # ── Power plan activo (keep) ──────────────────────────────────────────────
    # El header de "powercfg /getactivescheme" varia por locale:
    #   en-US: "Power Scheme GUID:"
    #   es-AR: "GUID de plan de energía:"  (NO "esquema" como en versiones viejas)
    #   pt-BR: "GUID do Esquema de Energia:"
    # En vez de listar todas, usamos regex agnostico al idioma que matchea el
    # formato comun: cualquier texto antes de ":" seguido del GUID con paren.
    [PSCustomObject] $powerPlan = $null
    $sw.Restart()
    $ppEnv = Invoke-WithTimeout -TimeoutSeconds 5 -Default $null -ScriptBlock {
        try {
            [string] $out = (& powercfg /getactivescheme 2>&1) -join "`n"
            [string] $guid = ''
            [string] $name = ''
            if ($out -match ':\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s*\(([^)]+)\)') {
                $guid = $Matches[1]
                $name = $Matches[2].Trim()
            }
            [PSCustomObject]@{ ActiveGuid = $guid; ActiveName = $name }
        } catch { $null }
    }
    $qt['powercfg'] = [int] $sw.ElapsedMilliseconds
    $powerPlan = $ppEnv.Value | Select-Object -First 1

    # ── Energia / MMAgent / SysMain (#78): solo lectura, falla a $null ────────
    $sw.Restart()
    $energy = $null
    try { $energy = Get-EnergyTuningState } catch { $energy = $null }
    $qt['energy'] = [int] $sw.ElapsedMilliseconds

    # ── Eventos del sistema (#98): resumen acotado de 30 dias, falla a $null ──
    $sw.Restart()
    $events = $null
    try { $events = Get-SystemEventSummary } catch { $events = $null }
    $qt['events'] = [int] $sw.ElapsedMilliseconds

    # ── #154 (+ #132): Windows (version, aptitud Win11, parches, CPPC) ───────
    # Solo los DATOS; el veredicto lo arma Win11Readiness.ps1 en la sesion (el
    # reporte del cliente lo calcula al imprimir). RAM instalada = suma de slots.
    $sw.Restart()
    $windowsFacts = $null
    try {
        [double] $ramInstalledGb = 0
        foreach ($slot in @($ramSlots)) {
            if ($null -ne $slot -and $null -ne $slot.PSObject.Properties['CapacityGb']) { $ramInstalledGb += [double] $slot.CapacityGb }
        }
        [string] $cpuForWin = ''
        if ($null -ne $cpu -and $null -ne $cpu.PSObject.Properties['Name']) { $cpuForWin = [string] $cpu.Name }
        $windowsFacts = Get-WindowsReadinessFacts -CpuName $cpuForWin -RamGb $ramInstalledGb
    } catch { $windowsFacts = $null }
    $qt['windows'] = [int] $sw.ElapsedMilliseconds

    # ── #160 T1: identidad para el CRM ───────────────────────────────────────
    $machineIds = Get-PctkMachineIds -Timings $qt

    # ── Retorno garantizado (§3c: partial-snapshot invariant) ─────────────────
    # T-N2: shape invariante — NUNCA renombrar ni remover campos existentes.
    # Campos nuevos agregados al final.
    return [PSCustomObject]@{
        Phase             = [string]   $Phase
        Timestamp         = [string]   (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        ComputerName      = [string]   $env:COMPUTERNAME
        # ── #28: identidad fisica (2026-07-25). ComputerName es el hostname
        # (DESKTOP-XXXX, inutil para identificar el equipo); esto es la maquina real.
        Manufacturer      = [string]   $machineVendor
        Model             = [string]   $machineModel
        SerialNumber      = [string]   $machineSerial
        SystemSku         = [string]   $machineSku
        Family            = [string]   $machineFamily
        CPU               = $cpu
        GPU               = $gpus
        RamTotalGb        = [double]   $ramTotalGb
        RamSlots          = $ramSlots
        Disks             = $disks
        Volumes           = $volumes
        PageFile          = $pageFile
        Services          = $services
        StartupCount      = [int]      $startupCount
        TopProcesses      = $topProcs
        Battery           = $battery
        Antivirus         = $avList.ToArray()
        MultipleAvProblem = [bool]     $multipleAv
        CpuTempC          = $cpuTempC
        UptimeHours       = [double]   $uptimeHours
        # ── Campos nuevos PR4 (ver audit.ps1 de Mateo + research prompt) ──────
        DeviceGuard       = $deviceGuard
        UsbDevices        = $usbDevices
        HidDevices        = $hidDevices
        DnsServers        = $dnsServers
        ThermalZones      = $thermalZones
        InstalledPrograms = $installedRelevant
        Steam             = $steam
        PowerPlan         = $powerPlan
        # ── Campos nuevos snapshot-vm-plan §5 ─────────────────────────────────
        IsVirtualMachine  = [bool]      $isVM
        VmVendor          = [string]    $vmVendor
        QueryTimings      = [hashtable] $qt
        # ── #78: energia / MMAgent / SysMain (al final: shape invariante) ─────
        Energy            = $energy
        # ── #98: eventos del sistema (conteos por categoria, nunca el log crudo) ─
        Events            = $events
        # ── #154 (+ #132): Windows / aptitud Win11 / parches (datos, sin veredicto) ─
        Windows           = $windowsFacts
        # ── #155: registro de Integridad de memoria (al final: shape invariante)
        HvciRegistry      = $hvciRegistry
        # ── #160 T1: version del formato e ids de la maquina (al final) ──────
        SchemaVersion     = [int] 2
        MachineIds        = $machineIds
    }
}

# ─── Save-Snapshot ────────────────────────────────────────────────────────────
function Save-Snapshot {
    <#
    .SYNOPSIS
        Ejecuta Get-SystemSnapshot y persiste el resultado como JSON en output\snapshots\.
        Retorna un objeto con Phase, FilePath y FileName.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Pre', 'Post')]
        [string] $Phase,

        # #42: Save-Snapshot corre en un job que dot-sourcea SOLO este modulo, o sea
        # que NO ve Get-PctkStamp (utils\). Start-TelemetryJob calcula el sello afuera
        # y lo pasa. Vacio = llamada directa con utils\ cargado.
        [Parameter()]
        [string] $Stamp = ''
    )

    if ([string]::IsNullOrWhiteSpace($Stamp)) {
        if (-not (Get-Command -Name 'Get-PctkStamp' -CommandType Function -ErrorAction SilentlyContinue)) {
            throw 'Save-Snapshot necesita -Stamp cuando corre sin utils\ (job): Get-PctkStamp no esta cargada.'
        }
        # Con segundos: PRE y POST seguidos, o dos [7], no se pisan en el mismo minuto.
        $Stamp = Get-PctkStamp -Seconds
    }

    [string] $toolkitRoot = Split-Path (Split-Path $script:TelemetryModulePath -Parent) -Parent
    [string] $outputDir   = Join-Path $toolkitRoot 'output\snapshots'

    if (-not (Test-Path $outputDir)) {
        $null = New-Item -ItemType Directory -Path $outputDir -Force
    }

    [PSCustomObject] $snapshot = Get-SystemSnapshot -Phase $Phase
    [string] $filename = '{0}_{1}.json' -f $Stamp, $Phase.ToLower()
    [string] $filePath = Join-Path $outputDir $filename

    $snapshot | ConvertTo-Json -Depth 10 | Out-File -FilePath $filePath -Encoding UTF8

    return [PSCustomObject]@{
        Phase    = [string] $Phase
        FilePath = [string] $filePath
        FileName = [string] $filename
    }
}

# ─── Energia PRE/POST (#78 ronda 3) ───────────────────────────────────────────
function _EnergyText {
    <#
    .SYNOPSIS
        Texto de UN campo del bloque Energy de un snapshot, para la comparacion.
        'sin dato' = el snapshot no trae el bloque Energy (PRE anterior a #78).
        'no disponible' = el bloque esta pero el campo es $null (MMAgent caido, etc.).
    .NOTES
        Lee con _BatteryProp (PSObject.Properties): ConvertFrom-Json NO crea una
        propiedad ausente y `$x.Energy` bajo StrictMode tira PropertyNotFoundStrict.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $Energy,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter()] [string] $Suffix = ''
    )

    if ($null -eq $Energy) { return 'sin dato' }
    $v = _BatteryProp -Instance $Energy -Name $Name
    if ($null -eq $v) { return 'no disponible' }
    if ($v -is [bool]) {
        [string] $yn = 'no'
        if ($v) { $yn = 'si' }
        return $yn
    }
    return ('{0}{1}' -f $v, $Suffix)
}

function Get-EnergyDiffRows {
    <#
    .SYNOPSIS
        Filas de la comparacion PRE/POST del bloque Energy: Label, Pre, Post, Changed.
        Funcion pura: acepta Energy $null en cualquiera de los dos lados.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $PreEnergy,
        [Parameter()] [object] $PostEnergy
    )

    [System.Collections.Generic.List[PSCustomObject]] $rows =
        [System.Collections.Generic.List[PSCustomObject]]::new()

    # SysMain son dos campos (estado / tipo de inicio) en una sola fila.
    [string] $preSys  = 'sin dato'
    [string] $postSys = 'sin dato'
    if ($null -ne $PreEnergy) {
        $preSys = '{0} / {1}' -f (_EnergyText -Energy $PreEnergy -Name 'SysMainStatus'), (_EnergyText -Energy $PreEnergy -Name 'SysMainStartType')
    }
    if ($null -ne $PostEnergy) {
        $postSys = '{0} / {1}' -f (_EnergyText -Energy $PostEnergy -Name 'SysMainStatus'), (_EnergyText -Energy $PostEnergy -Name 'SysMainStartType')
    }

    [object[]] $defs = @(
        @{ Label = 'Boost CPU (AC)';          Pre = (_EnergyText -Energy $PreEnergy -Name 'PerfBoostModeAc');              Post = (_EnergyText -Energy $PostEnergy -Name 'PerfBoostModeAc') }
        @{ Label = 'Throttle minimo (AC)';    Pre = (_EnergyText -Energy $PreEnergy -Name 'ProcThrottleMinAc' -Suffix '%'); Post = (_EnergyText -Energy $PostEnergy -Name 'ProcThrottleMinAc' -Suffix '%') }
        @{ Label = 'Compresion de memoria';   Pre = (_EnergyText -Energy $PreEnergy -Name 'MemoryCompression');            Post = (_EnergyText -Energy $PostEnergy -Name 'MemoryCompression') }
        @{ Label = 'Prefetch de aplicaciones'; Pre = (_EnergyText -Energy $PreEnergy -Name 'ApplicationLaunchPrefetching'); Post = (_EnergyText -Energy $PostEnergy -Name 'ApplicationLaunchPrefetching') }
        @{ Label = 'SysMain';                 Pre = $preSys;                                                              Post = $postSys }
    )
    foreach ($d in $defs) {
        # Un lado 'sin dato' no es un cambio: es que ese snapshot no midieron Energy.
        [bool] $changed = ($d.Pre -ne $d.Post) -and ($d.Pre -notmatch '^sin dato') -and ($d.Post -notmatch '^sin dato')
        $rows.Add([PSCustomObject]@{
            Label   = [string] $d.Label
            Pre     = [string] $d.Pre
            Post    = [string] $d.Post
            Changed = [bool]   $changed
        })
    }
    return $rows.ToArray()
}

# ─── Orden entre dos snapshots (#160 T0) ──────────────────────────────────────
function Test-SnapshotNewer {
    <#
    .SYNOPSIS
        $true si el snapshot A es posterior al B, al segundo. Manda el Timestamp de
        los dos; si a alguno le falta o no se lee, la fecha de los dos archivos.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [object] $SnapshotA,
        [Parameter(Mandatory)] [string] $PathA,
        [Parameter(Mandatory)] [object] $SnapshotB,
        [Parameter(Mandatory)] [string] $PathB
    )

    [datetime[]] $when = @()
    foreach ($snap in @($SnapshotA, $SnapshotB)) {
        [datetime] $d = [datetime]::MinValue
        if ([datetime]::TryParseExact([string] (_BatteryProp -Instance $snap -Name 'Timestamp'), 'yyyy-MM-dd HH:mm:ss',
                [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref] $d)) {
            $when += $d
        }
    }
    if ($when.Count -ne 2) {
        $when = @(foreach ($p in @($PathA, $PathB)) {
            [datetime] $t = (Get-Item -LiteralPath $p).LastWriteTime
            $t.AddTicks(-($t.Ticks % [TimeSpan]::TicksPerSecond))
        })
    }
    return ($when[0] -gt $when[1])
}

# ─── Get-SnapshotPair ─────────────────────────────────────────────────────────
function Get-SnapshotPair {
    <#
    .SYNOPSIS
        El PRE y el POST mas recientes (o los indicados), ya leidos. La regla es una
        sola: la usan Compare-Snapshot y el sobre de datos (#160 T1).
        El que no existe queda en ''/$null. PostAnterior = el POST es de un service
        anterior al PRE (con las dos rutas explicitas decide el que llama).
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [string] $PrePath,
        [Parameter()] [string] $PostPath
    )

    [string] $snapshotsDir = Join-Path (Split-Path (Split-Path $script:TelemetryModulePath -Parent) -Parent) 'output\snapshots'
    [bool] $explicit = $PSBoundParameters.ContainsKey('PrePath') -and $PSBoundParameters.ContainsKey('PostPath')

    if (-not $PSBoundParameters.ContainsKey('PrePath')) {
        [object[]] $preFiles = @(
            Get-ChildItem -Path $snapshotsDir -Filter '*_pre.json' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending
        )
        if ($preFiles.Count -gt 0) { $PrePath = $preFiles[0].FullName }
    }

    if (-not $PSBoundParameters.ContainsKey('PostPath')) {
        [object[]] $postFiles = @(
            Get-ChildItem -Path $snapshotsDir -Filter '*_post.json' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending
        )
        if ($postFiles.Count -gt 0) { $PostPath = $postFiles[0].FullName }
    }

    $pre = $null
    $post = $null
    if (-not [string]::IsNullOrEmpty($PrePath))  { $pre  = Get-Content $PrePath  -Raw | ConvertFrom-Json }
    if (-not [string]::IsNullOrEmpty($PostPath)) { $post = Get-Content $PostPath -Raw | ConvertFrom-Json }

    # #160 T0: la PC conserva el historial; un POST de otra visita no es el "despues"
    # de este PRE.
    [bool] $older = $false
    if (-not $explicit -and $null -ne $pre -and $null -ne $post) {
        $older = Test-SnapshotNewer -SnapshotA $pre -PathA $PrePath -SnapshotB $post -PathB $PostPath
    }

    return [PSCustomObject]@{
        PrePath      = [string] $PrePath
        Pre          = $pre
        PostPath     = [string] $PostPath
        Post         = $post
        PostAnterior = [bool] $older
    }
}

# ─── Compare-Snapshot ─────────────────────────────────────────────────────────
function Compare-Snapshot {
    <#
    .SYNOPSIS
        Carga los JSONs PRE y POST más recientes (o los indicados) y retorna un diff estructurado.
        Si elige alguno solo y el POST es anterior al PRE, tira (#160 T0).
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [string] $PrePath,
        [Parameter()] [string] $PostPath
    )

    $pair = Get-SnapshotPair @PSBoundParameters
    if ([string]::IsNullOrEmpty($pair.PrePath)) {
        throw 'No se encontro snapshot PRE. Usa la opcion [3] antes del service.'
    }
    if ([string]::IsNullOrEmpty($pair.PostPath)) {
        throw 'No se encontro snapshot POST. Usa la opcion [4] despues del service.'
    }
    $PrePath  = $pair.PrePath
    $PostPath = $pair.PostPath
    [PSCustomObject] $pre  = $pair.Pre
    [PSCustomObject] $post = $pair.Post

    if ($pair.PostAnterior) {
        [string] $postWhen = [string] (_BatteryProp -Instance $post -Name 'Timestamp')
        if ([string]::IsNullOrWhiteSpace($postWhen)) {
            $postWhen = (Get-Item -LiteralPath $PostPath).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        throw ('El ultimo snapshot POST es de un service anterior ({0}). Toma el POST de hoy con la opcion [4].' -f $postWhen)
    }

    # Diff de volúmenes — join por letra de unidad
    [System.Collections.Generic.List[PSCustomObject]] $volDiff =
        [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($pv in $post.Volumes) {
        [object] $rv = $pre.Volumes | Where-Object { $_.Letter -eq $pv.Letter } | Select-Object -First 1
        if ($rv) {
            $volDiff.Add([PSCustomObject]@{
                Letter       = [string] $pv.Letter
                SpaceFreedGb = [double] [math]::Round($pv.FreeGb - $rv.FreeGb, 2)
                PreFreeGb    = [double] $rv.FreeGb
                PostFreeGb   = [double] $pv.FreeGb
                PreUsedPct   = [double] $rv.UsedPct
                PostUsedPct  = [double] $pv.UsedPct
            })
        }
    }
    # PS5.1 + StrictMode: Measure-Object sobre coleccion vacia devuelve $null
    # (no un MeasureInfo), y .Sum sobre $null tira PropertyNotFoundException.
    # $volDiff queda vacia cuando ningun volumen matchea entre PRE/POST (VMs,
    # cambios de letra). Guard explicito.
    [double] $totalFreedGb = 0
    if ($volDiff.Count -gt 0) {
        $sumInfo = $volDiff | Measure-Object -Property SpaceFreedGb -Sum
        if ($null -ne $sumInfo -and $null -ne $sumInfo.Sum) {
            $totalFreedGb = [math]::Round([double] $sumInfo.Sum, 2)
        }
    }

    # Diff de servicios
    [int]      $servicesDelta = $pre.Services.RunningCount - $post.Services.RunningCount
    [string[]] $bloatFixed    = @(
        $pre.Services.BloatRunning | Where-Object { $_ -notin @($post.Services.BloatRunning) }
    )

    # Diff de startup
    [int] $startupDelta = $pre.StartupCount - $post.StartupCount

    # Diff de batería (solo laptops)
    [PSCustomObject] $batteryDiff = $null
    if ($pre.Battery -and $post.Battery) {
        $batteryDiff = [PSCustomObject]@{
            PreCharge  = $pre.Battery.ChargePercent
            PostCharge = $post.Battery.ChargePercent
            PreHealth  = $pre.Battery.HealthPercent
            PostHealth = $post.Battery.HealthPercent
        }
    }

    # #78: Energy (opcional). Un snapshot anterior a #78 no trae el campo y
    # leerlo directo tira PropertyNotFoundStrict: se lee por PSObject.Properties.
    $preEnergy  = _BatteryProp -Instance $pre  -Name 'Energy'
    $postEnergy = _BatteryProp -Instance $post -Name 'Energy'
    [object[]] $energyDiff = @(Get-EnergyDiffRows -PreEnergy $preEnergy -PostEnergy $postEnergy)

    # Score (6 áreas)
    [int] $score = 0
    [System.Collections.Generic.List[string]] $improvements =
        [System.Collections.Generic.List[string]]::new()

    if ($totalFreedGb -gt 0.1)      { $score++; $improvements.Add("Espacio liberado: $([math]::Round($totalFreedGb, 2)) GB") }
    if ($servicesDelta -gt 0)        { $score++; $improvements.Add("Servicios detenidos: $servicesDelta") }
    if ($bloatFixed.Count -gt 0)     { $score++; $improvements.Add("Bloat deshabilitado: $($bloatFixed -join ', ')") }
    if ($startupDelta -gt 0)         { $score++; $improvements.Add("Programas de inicio removidos: $startupDelta") }
    [bool] $avFixed  = $pre.MultipleAvProblem -and -not $post.MultipleAvProblem
    if ($avFixed)                    { $score++; $improvements.Add("Conflicto de antivirus resuelto") }
    [bool] $rebooted = $post.UptimeHours -lt $pre.UptimeHours
    if ($rebooted)                   { $score++; $improvements.Add("Sistema reiniciado correctamente") }

    return [PSCustomObject]@{
        PreFile          = [string]   (Split-Path $PrePath  -Leaf)
        PostFile         = [string]   (Split-Path $PostPath -Leaf)
        PreTimestamp     = [string]   (_BatteryProp -Instance $pre -Name 'Timestamp')
        PostTimestamp    = [string]   (_BatteryProp -Instance $post -Name 'Timestamp')
        PreUptimeHours   = [double]   $pre.UptimeHours
        PostUptimeHours  = [double]   $post.UptimeHours
        ComputerName     = [string]   $post.ComputerName
        VolumeDiff       = $volDiff.ToArray()
        TotalFreedGb     = [double]   $totalFreedGb
        PreRunningCount  = [int]      $pre.Services.RunningCount
        PostRunningCount = [int]      $post.Services.RunningCount
        ServicesDelta    = [int]      $servicesDelta
        BloatFixed       = [string[]] $bloatFixed
        PreStartupCount  = [int]      $pre.StartupCount
        PostStartupCount = [int]      $post.StartupCount
        StartupDelta     = [int]      $startupDelta
        BatteryDiff      = $batteryDiff
        AvFixed          = [bool]     $avFixed
        Rebooted         = [bool]     $rebooted
        Score            = [int]      $score
        ScoreMax         = [int]      6
        Improvements     = $improvements.ToArray()
        EnergyDiff       = $energyDiff
    }
}

# ─── Show-SnapshotComparison ──────────────────────────────────────────────────
function Show-SnapshotComparison {
    <#
    .SYNOPSIS
        Muestra el diff de Compare-Snapshot en consola con colores semanticos.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $Diff
    )

    Write-PctkActionTitle 'COMPARACION PRE/POST SERVICE'
    Write-PctkHint "    PC      : $($Diff.ComputerName)"
    Write-PctkHint "    Pre     : $($Diff.PreTimestamp)"
    Write-PctkHint "    Post    : $($Diff.PostTimestamp)"
    Write-Host ''

    # Almacenamiento
    Write-PctkSection '  [ALMACENAMIENTO]'
    foreach ($vol in $Diff.VolumeDiff) {
        [string] $ind   = if ($vol.SpaceFreedGb -gt 0.1) { '[+]' } elseif ($vol.SpaceFreedGb -lt -0.1) { '[-]' } else { '[ ]' }
        [string] $kind  = if ($vol.SpaceFreedGb -gt 0.1) { 'ok' } elseif ($vol.SpaceFreedGb -lt -0.1) { 'err' } else { 'hint' }
        [string] $sign  = if ($vol.SpaceFreedGb -ge 0) { '+' } else { '' }
        [string] $delta = "$sign$($vol.SpaceFreedGb.ToString('0.00')) GB"
        Write-PctkLine "    $ind $($vol.Letter):  $($vol.PreFreeGb.ToString('0.00')) GB libre -> $($vol.PostFreeGb.ToString('0.00')) GB libre  ($delta)" $kind
    }
    [string] $totalKind = if ($Diff.TotalFreedGb -gt 0.1) { 'ok' } else { 'hint' }
    Write-PctkLine "         Total liberado: $($Diff.TotalFreedGb.ToString('0.00')) GB" $totalKind
    Write-Host ''

    # Servicios
    Write-PctkSection '  [SERVICIOS]'
    [string] $svcInd  = if ($Diff.ServicesDelta -gt 0) { '[+]' } elseif ($Diff.ServicesDelta -lt 0) { '[-]' } else { '[ ]' }
    [string] $svcKind = if ($Diff.ServicesDelta -gt 0) { 'ok' } elseif ($Diff.ServicesDelta -lt 0) { 'err' } else { 'hint' }
    [string] $svcSign = if ($Diff.ServicesDelta -gt 0) { '-' } elseif ($Diff.ServicesDelta -lt 0) { '+' } else { '' }
    Write-PctkLine "    $svcInd En ejecucion: $($Diff.PreRunningCount) -> $($Diff.PostRunningCount)  (${svcSign}$([math]::Abs($Diff.ServicesDelta)))" $svcKind
    if ($Diff.BloatFixed.Count -gt 0) {
        Write-PctkOk "    [+] Bloat deshabilitado: $($Diff.BloatFixed -join ', ')"
    }
    Write-Host ''

    # Inicio del sistema
    Write-PctkSection '  [INICIO DEL SISTEMA]'
    [string] $stInd  = if ($Diff.StartupDelta -gt 0) { '[+]' } elseif ($Diff.StartupDelta -lt 0) { '[-]' } else { '[ ]' }
    [string] $stKind = if ($Diff.StartupDelta -gt 0) { 'ok' } elseif ($Diff.StartupDelta -lt 0) { 'err' } else { 'hint' }
    [string] $stSign = if ($Diff.StartupDelta -gt 0) { '-' } elseif ($Diff.StartupDelta -lt 0) { '+' } else { '' }
    Write-PctkLine "    $stInd Programas de inicio: $($Diff.PreStartupCount) -> $($Diff.PostStartupCount)  (${stSign}$([math]::Abs($Diff.StartupDelta)))" $stKind
    Write-Host ''

    # Bateria (solo laptops)
    if ($Diff.BatteryDiff) {
        Write-PctkSection '  [BATERIA]'
        Write-PctkHint "    [ ] Carga  : $($Diff.BatteryDiff.PreCharge)% -> $($Diff.BatteryDiff.PostCharge)%"
        [string] $healthKind = if ($Diff.BatteryDiff.PostHealth -lt ($Diff.BatteryDiff.PreHealth - 5)) { 'err' } else { 'hint' }
        Write-PctkLine "    [ ] Salud  : $($Diff.BatteryDiff.PreHealth)% -> $($Diff.BatteryDiff.PostHealth)%" $healthKind
        Write-Host ''
    }

    # Energia (#78): boost, throttle minimo, MMAgent y SysMain. Solo lectura.
    # Diff de un modulo anterior sin EnergyDiff -> la seccion no se pinta.
    [object[]] $energyRows = @(_BatteryProp -Instance $Diff -Name 'EnergyDiff')
    if ($energyRows.Count -gt 0 -and $null -ne $energyRows[0]) {
        Write-PctkSection '  [ENERGIA]'
        foreach ($er in $energyRows) {
            [string] $erInd  = '[ ]'
            [string] $erKind = 'hint'
            if ($er.Changed) { $erInd = '[i]'; $erKind = 'warn' }
            Write-PctkLine ('    {0} {1}: {2} -> {3}' -f $erInd, $er.Label, $er.Pre, $er.Post) $erKind
        }
        Write-Host ''
    }

    # Antivirus (auditoria de estado, no escaneo)
    Write-PctkSection '  [ANTIVIRUS]'
    Write-PctkHint '    [i] Auditoria de estado (sin escaneo activo)'
    if ($Diff.AvFixed) {
        Write-PctkOk '    [+] Conflicto de antivirus resuelto'
    } else {
        Write-PctkHint '    [ ] Sin cambios en antivirus'
    }
    Write-Host ''

    # Sistema
    Write-PctkSection '  [SISTEMA]'
    Write-PctkHint ('    [i] Uptime PRE/POST: {0}h -> {1}h' -f $Diff.PreUptimeHours.ToString('0.0'), $Diff.PostUptimeHours.ToString('0.0'))
    if ($Diff.Rebooted) {
        Write-PctkOk '    [+] Sistema reiniciado correctamente'
    } else {
        Write-PctkWarn '    [!] Sistema NO reiniciado (recomendado para aplicar cambios)'
    }
    Write-Host ''

    # Score final
    Write-PctkSection '  ================================================'
    [string] $scoreKind = if ($Diff.Score -ge 5) { 'ok' } elseif ($Diff.Score -ge 3) { 'warn' } else { 'err' }
    Write-PctkLine "    EFECTIVIDAD DEL SERVICE: $($Diff.Score)/$($Diff.ScoreMax)" $scoreKind
    if ($Diff.Improvements.Count -gt 0) {
        Write-Host ''
        foreach ($imp in $Diff.Improvements) {
            Write-PctkOk "    [OK] $imp"
        }
    }
    Write-PctkSection '  ================================================'
    Write-Host ''
}

# ─── Start-TelemetryJob ───────────────────────────────────────────────────────
function Start-TelemetryJob {
    <#
    .SYNOPSIS
        Ejecuta Save-Snapshot de forma asincrónica. El job dot-sourcea este mismo módulo
        para tener acceso a todas las funciones necesarias.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Pre', 'Post')]
        [string] $Phase
    )

    [string] $modPath = $script:TelemetryModulePath
    [string] $stamp   = Get-PctkStamp -Seconds   # afuera del job: alla adentro no existe (#42)

    return Invoke-AsyncToolkitJob -JobName "Telemetry_$Phase" -ScriptBlock {
        param([string] $ModPath, [string] $Ph, [string] $St)
        Set-StrictMode -Version Latest
        . $ModPath
        Save-Snapshot -Phase $Ph -Stamp $St
    } -ArgumentList @($modPath, $Phase, $stamp)
}
