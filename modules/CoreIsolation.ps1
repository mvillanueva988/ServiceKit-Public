Set-StrictMode -Version Latest

# ─── #155: ¿quien prendio Integridad de memoria? ─────────────────────────────
# Desde oct-2026 las actualizaciones de Windows la prenden solas en equipos aptos:
#   https://techcommunity.microsoft.com/blog/windows-itpro-blog/expanding-memory-integrity-protection-across-windows-devices/4551984
# Para atribuirlo hace falta saber que significa cada valor de WasEnabledBy, y
# Microsoft NO lo documenta (leido 29-12):
#   https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/oem-hvci-enablement
#       (el fabricante pone WasEnabledBy=1 en su imagen junto con Enabled=1; no dice
#       quien lo escribe despues ni que escribe la activacion por actualizacion)
#   https://learn.microsoft.com/en-us/windows/security/hardware-security/enable-virtualization-based-protection-of-code-integrity
#       (sin el valor la pantalla sale en gris; con 2 se comporta normal)
# Ninguna de las dos dice "este numero = usuario" ni "este = Windows".

function Get-HvciOriginTable {
    <#
        Valor de WasEnabledBy (como texto) -> 'Windows' | 'usuario'. VACIA a proposito:
        una entrada se agrega solo con fuente primaria de Microsoft y su URL al lado.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return @{}
}

function Get-HvciOrigin {
    <#
        Funcion pura sobre lo que devuelve Get-HvciRegistryFacts (o el bloque
        HvciRegistry del snapshot). Origen: 'Windows' | 'usuario' |
        'origen no documentado'. Valor: el crudo.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param([AllowNull()] [object] $Facts)
    [object] $valor = 'no determinado'
    if ($null -ne $Facts) {
        $prop = $Facts.PSObject.Properties['WasEnabledBy']
        if ($null -ne $prop -and $null -ne $prop.Value) { $valor = $prop.Value }
    }
    [string] $origen = 'origen no documentado'
    [hashtable] $tabla = Get-HvciOriginTable
    if ($tabla.ContainsKey([string] $valor)) { $origen = [string] $tabla[[string] $valor] }
    return [PSCustomObject]@{ Origen = $origen; Valor = $valor }
}

function Get-HvciClientNote {
    <#
        El renglon del papel del cliente, o '' si no hay nada que decirle. Solo si
        esta CORRIENDO y la prendio Windows; lo del usuario o sin documentar es
        informacion del operador. Snapshot sin los campos: ''.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object] $Snapshot)
    if ($null -eq $Snapshot) { return '' }
    $dg  = $Snapshot.PSObject.Properties['DeviceGuard']
    $reg = $Snapshot.PSObject.Properties['HvciRegistry']
    if ($null -eq $dg -or $null -eq $dg.Value -or $null -eq $reg -or $null -eq $reg.Value) { return '' }
    $running = $dg.Value.PSObject.Properties['HvciRunning']
    if ($null -eq $running -or $running.Value -ne $true) { return '' }
    if ((Get-HvciOrigin -Facts $reg.Value).Origen -ne 'Windows') { return '' }
    return 'Integridad de memoria (una protección de Windows) la activó una actualización de Windows; puede bajar el rendimiento en juegos.'
}

# ─── Get-CoreIsolationStatus ──────────────────────────────────────────────────
function Get-CoreIsolationStatus {
    <#
    .SYNOPSIS
        Lee el estado de Virtualization-Based Security (VBS) y Hypervisor-
        Protected Code Integrity (HVCI / Memory Integrity), tanto la
        configuración en registry como el estado en tiempo de ejecución que
        reporta Win32_DeviceGuard.

        Read-only. Smoke-safe.

    .OUTPUTS
        PSCustomObject con:
          - VbsConfigured / VbsRunning      : si VBS está habilitado/corriendo
          - HvciConfigured / HvciRunning    : idem para HVCI
          - HypervisorPresent               : Hyper-V virtualization activo
          - HvciRegistry / HvciOrigin       : #155, crudos del registro y quien
                                              la prendio
          - WslHyperVRequirement            : si VBS/Hyper-V son necesarios
                                              para WSL2 en esta máquina
          - SecurityServicesConfigured/Running: arrays raw del WMI
    #>
    [CmdletBinding()]
    param()

    [bool] $vbsConfigured  = $false
    [bool] $vbsRunning     = $false
    [bool] $hvciConfigured = $false
    [bool] $hvciRunning    = $false
    [bool] $hypervisorPresent = $false
    [int[]] $svcConfigured = @()
    [int[]] $svcRunning    = @()

    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' `
                              -ClassName Win32_DeviceGuard `
                              -ErrorAction Stop
        if ($null -ne $dg) {
            # VirtualizationBasedSecurityStatus: 0=Off, 1=Configured(no running), 2=Running
            if ($null -ne $dg.PSObject.Properties['VirtualizationBasedSecurityStatus']) {
                [int] $vbsStatus = [int] $dg.VirtualizationBasedSecurityStatus
                $vbsConfigured = ($vbsStatus -ge 1)
                $vbsRunning    = ($vbsStatus -eq 2)
            }
            if ($null -ne $dg.PSObject.Properties['SecurityServicesConfigured']) {
                $svcConfigured = @($dg.SecurityServicesConfigured | ForEach-Object { [int] $_ })
            }
            if ($null -ne $dg.PSObject.Properties['SecurityServicesRunning']) {
                $svcRunning = @($dg.SecurityServicesRunning | ForEach-Object { [int] $_ })
            }
            # SecurityService ID 2 = HVCI (Memory Integrity)
            $hvciConfigured = ($svcConfigured -contains 2)
            $hvciRunning    = ($svcRunning -contains 2)
        }
    }
    catch { }

    # Hypervisor presence: useful to know if WSL2/Hyper-V is even installable.
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
        if ($null -ne $cs -and $null -ne $cs.PSObject.Properties['HypervisorPresent']) {
            $hypervisorPresent = [bool] $cs.HypervisorPresent
        }
    }
    catch { }

    # Registry values (lo que está PEDIDO, no necesariamente lo que está running)
    [string] $hvciPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity'
    [string] $dgPath   = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard'
    [object] $hvciEnabledReg = $null
    [object] $vbsEnabledReg  = $null
    try {
        $hvciReg = Get-ItemProperty -Path $hvciPath -ErrorAction SilentlyContinue
        if ($null -ne $hvciReg -and $null -ne $hvciReg.PSObject.Properties['Enabled']) {
            $hvciEnabledReg = [int] $hvciReg.Enabled
        }
        $dgReg = Get-ItemProperty -Path $dgPath -ErrorAction SilentlyContinue
        if ($null -ne $dgReg -and $null -ne $dgReg.PSObject.Properties['EnableVirtualizationBasedSecurity']) {
            $vbsEnabledReg = [int] $dgReg.EnableVirtualizationBasedSecurity
        }
    }
    catch { }

    [PSCustomObject] $hvciFacts = Get-HvciRegistryFacts

    return [PSCustomObject]@{
        VbsConfigured                = $vbsConfigured
        VbsRunning                   = $vbsRunning
        HvciConfigured               = $hvciConfigured
        HvciRunning                  = $hvciRunning
        HypervisorPresent            = $hypervisorPresent
        HvciRegistryEnabled          = $hvciEnabledReg  # $null si la key no existe
        VbsRegistryEnabled           = $vbsEnabledReg
        SecurityServicesConfigured   = $svcConfigured
        SecurityServicesRunning      = $svcRunning
        HvciRegistry                 = $hvciFacts
        HvciOrigin                   = (Get-HvciOrigin -Facts $hvciFacts)
    }
}

# ─── Disable-Hvci ─────────────────────────────────────────────────────────────
function Disable-Hvci {
    <#
    .SYNOPSIS
        Deshabilita HVCI (Memory Integrity / Hypervisor-Protected Code
        Integrity) PRESERVANDO VBS y Hyper-V. WSL2 sigue funcionando porque
        depende del hipervisor (que controla bcdedit hypervisorlaunchtype),
        no de HVCI. Tom's Hardware mide 5-10% mejora promedio en gaming al
        apagar HVCI (Doc 1 §1.6, Doc 2 §2.10, Doc 4 §4.1).

        Cambio toma efecto al próximo reboot.

        Si querés deshabilitar VBS completo (no recomendado con WSL2),
        pasá -DisableVbsToo. Eso SÍ rompe WSL2 si está en uso.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [switch] $DisableVbsToo
    )

    [string] $hvciPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity'
    [string] $dgPath   = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard'

    # GPO/MDM policy check (#19): read-only, no-throw, ~10 lineas.
    # Si hay imposicion de politica -> NO escribir; retornar Blocked=$true.
    try {
        [string] $gpoPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceGuard'
        [string] $mdmPolicyPath = 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\DeviceGuard'
        [bool] $blockedByPolicy = $false
        [string] $policySource  = ''
        if (Test-Path -LiteralPath $gpoPolicyPath -ErrorAction SilentlyContinue) {
            [PSCustomObject] $gpoReg = Get-ItemProperty -Path $gpoPolicyPath -ErrorAction SilentlyContinue
            if ($null -ne $gpoReg -and $null -ne $gpoReg.PSObject.Properties['HypervisorEnforcedCodeIntegrity']) {
                [int] $gpoVal = [int]$gpoReg.HypervisorEnforcedCodeIntegrity
                if ($gpoVal -ge 1) { $blockedByPolicy = $true; $policySource = 'GPO' }
            }
        }
        if (-not $blockedByPolicy -and (Test-Path -LiteralPath $mdmPolicyPath -ErrorAction SilentlyContinue)) {
            [PSCustomObject] $mdmReg = Get-ItemProperty -Path $mdmPolicyPath -ErrorAction SilentlyContinue
            if ($null -ne $mdmReg -and $null -ne $mdmReg.PSObject.Properties['HypervisorEnforcedCodeIntegrity_ProviderSet']) {
                [int] $mdmVal = try { [int]$mdmReg.HypervisorEnforcedCodeIntegrity_ProviderSet } catch { 0 }
                if ($mdmVal -ge 1) { $blockedByPolicy = $true; $policySource = 'MDM/Intune' }
            }
        }
        if ($blockedByPolicy) {
            return [PSCustomObject]@{
                Success         = $false
                Blocked         = $true
                Applied         = @()
                Errors          = @()
                RestartRequired = $false
                Reason          = "HVCI bloqueado por politica ($policySource); no se modifico el registro."
            }
        }
    } catch { } # read-only: si falla el check de politica, continuar (mejor esfuerzo)

    [System.Collections.Generic.List[string]] $applied = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $errors  = [System.Collections.Generic.List[string]]::new()

    try {
        if (-not (Test-Path $hvciPath)) {
            New-Item -Path $hvciPath -Force | Out-Null
        }
        Set-ItemProperty -Path $hvciPath -Name 'Enabled' -Value 0 -Type DWord -ErrorAction Stop
        $applied.Add('HVCI Enabled=0 (HypervisorEnforcedCodeIntegrity)')
    }
    catch { $errors.Add("HVCI registry: $($_.Exception.Message)") }

    if ($DisableVbsToo) {
        try {
            if (-not (Test-Path $dgPath)) {
                New-Item -Path $dgPath -Force | Out-Null
            }
            Set-ItemProperty -Path $dgPath -Name 'EnableVirtualizationBasedSecurity' -Value 0 -Type DWord -ErrorAction Stop
            $applied.Add('VBS EnableVirtualizationBasedSecurity=0')
        }
        catch { $errors.Add("VBS registry: $($_.Exception.Message)") }
    }

    return [PSCustomObject]@{
        Success         = ($errors.Count -eq 0)
        Blocked         = $false
        Applied         = $applied.ToArray()
        Errors          = $errors.ToArray()
        RestartRequired = $true
        Reason          = if ($DisableVbsToo) {
            'HVCI + VBS deshabilitados. WSL2 puede romperse si dependía de VBS.'
        } else {
            'HVCI deshabilitado, VBS preservado. WSL2/Hyper-V siguen funcionando.'
        }
    }
}

# ─── Enable-Hvci ──────────────────────────────────────────────────────────────
function Enable-Hvci {
    <#
    .SYNOPSIS
        Restablece HVCI / Memory Integrity. Cambio toma efecto al reboot.
    #>
    [CmdletBinding()]
    param()

    [string] $hvciPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity'
    [string] $dgPath   = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard'

    # GPO/MDM policy check (#19): misma logica que Disable-Hvci (read-only, no-throw).
    try {
        [string] $gpoPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceGuard'
        [string] $mdmPolicyPath = 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\DeviceGuard'
        [bool] $blockedByPolicy = $false
        [string] $policySource  = ''
        if (Test-Path -LiteralPath $gpoPolicyPath -ErrorAction SilentlyContinue) {
            [PSCustomObject] $gpoReg = Get-ItemProperty -Path $gpoPolicyPath -ErrorAction SilentlyContinue
            if ($null -ne $gpoReg -and $null -ne $gpoReg.PSObject.Properties['HypervisorEnforcedCodeIntegrity']) {
                [int] $gpoVal = [int]$gpoReg.HypervisorEnforcedCodeIntegrity
                if ($gpoVal -ge 1) { $blockedByPolicy = $true; $policySource = 'GPO' }
            }
        }
        if (-not $blockedByPolicy -and (Test-Path -LiteralPath $mdmPolicyPath -ErrorAction SilentlyContinue)) {
            [PSCustomObject] $mdmReg = Get-ItemProperty -Path $mdmPolicyPath -ErrorAction SilentlyContinue
            if ($null -ne $mdmReg -and $null -ne $mdmReg.PSObject.Properties['HypervisorEnforcedCodeIntegrity_ProviderSet']) {
                [int] $mdmVal = try { [int]$mdmReg.HypervisorEnforcedCodeIntegrity_ProviderSet } catch { 0 }
                if ($mdmVal -ge 1) { $blockedByPolicy = $true; $policySource = 'MDM/Intune' }
            }
        }
        if ($blockedByPolicy) {
            return [PSCustomObject]@{
                Success         = $false
                Blocked         = $true
                Applied         = @()
                Errors          = @()
                RestartRequired = $false
                Reason          = "HVCI bloqueado por politica ($policySource); no se modifico el registro."
            }
        }
    } catch { } # read-only: si falla el check de politica, continuar (mejor esfuerzo)

    [System.Collections.Generic.List[string]] $applied = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $errors  = [System.Collections.Generic.List[string]]::new()

    try {
        if (-not (Test-Path $hvciPath)) { New-Item -Path $hvciPath -Force | Out-Null }
        Set-ItemProperty -Path $hvciPath -Name 'Enabled' -Value 1 -Type DWord -ErrorAction Stop
        $applied.Add('HVCI Enabled=1')
    } catch { $errors.Add("HVCI registry: $($_.Exception.Message)") }

    try {
        if (-not (Test-Path $dgPath)) { New-Item -Path $dgPath -Force | Out-Null }
        Set-ItemProperty -Path $dgPath -Name 'EnableVirtualizationBasedSecurity' -Value 1 -Type DWord -ErrorAction Stop
        $applied.Add('VBS EnableVirtualizationBasedSecurity=1')
    } catch { $errors.Add("VBS registry: $($_.Exception.Message)") }

    return [PSCustomObject]@{
        Success         = ($errors.Count -eq 0)
        Blocked         = $false
        Applied         = $applied.ToArray()
        Errors          = $errors.ToArray()
        RestartRequired = $true
        Reason          = 'HVCI + VBS habilitados. Memory Integrity activo tras el próximo reboot.'
    }
}
