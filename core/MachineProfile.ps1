Set-StrictMode -Version Latest

function Get-NormalizedManufacturer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string] $RawManufacturer
    )

    if ([string]::IsNullOrWhiteSpace($RawManufacturer)) {
        return 'Unknown'
    }

    [string] $value = $RawManufacturer.Trim().ToUpperInvariant()
    $value = $value -replace 'ELECTRONICS\s+CO\.?', ''
    $value = $value -replace '\bCO\.?\b', ''
    $value = $value -replace '\bLTD\.?\b', ''
    $value = $value -replace '\bINC\.?\b', ''
    $value = $value -replace '[\.,]', ' '
    $value = ($value -replace '\s{2,}', ' ').Trim()

    switch -Regex ($value) {
        'SAMSUNG' { return 'Samsung' }
        '^HEWLETT\s*PACKARD|^HP\b' { return 'HP' }
        'LENOVO' { return 'Lenovo' }
        'DELL' { return 'Dell' }
        'ASUS|ASUSTEK' { return 'Asus' }
        default {
            [object[]] $parts = @($value.Split(' ') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($parts.Count -gt 0) {
                [string] $first = $parts[0].ToLowerInvariant()
                return [char]::ToUpperInvariant($first[0]) + $first.Substring(1)
            }
            return 'Unknown'
        }
    }
}

function Test-IsIntegratedGpuName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $GpuName
    )

    [string] $n = $GpuName.ToUpperInvariant()
    # Normalizar marcas registradas: "AMD Radeon(TM) Graphics" (nombre tipico de
    # APU Ryzen 4000G+) no matcheaba 'RADEON\s+GRAPHICS' por el (TM) en el medio
    # -> se clasificaba como dGPU (bug cazado por smoke de #23b, 2026-06-11).
    $n = ($n -replace '\((TM|R|C)\)', ' ') -replace '\s{2,}', ' '
    if ($n -match 'INTEL') { return $true }
    if ($n -match 'RADEON\s+GRAPHICS') { return $true }
    if ($n -match 'RADEON\s+\d{3}M\b') { return $true }   # 680M/780M/880M (iGPU RDNA)
    if ($n -match 'VEGA\s+\d|VEGA\s+GRAPHICS') { return $true }
    if ($n -match 'IRIS|UHD|HD\s+GRAPHICS') { return $true }
    return $false
}

function Get-CpuClass {
    <#
    .SYNOPSIS
        Clasifica un CPU en U-series / H-series / Desktop-K / Desktop-X /
        LowEnd / Unknown a partir del nombre. Usado para tier resolution.

        - U-series: Intel i*-*U / i*-*UE / AMD R*-*U (laptop thin-and-light)
        - H-series: Intel i*-*H / i*-*HX / AMD R*-*H / R*-*HX / R*-*HS
        - Desktop-K: Intel i*-*K / i*-*KF / i*-*KS
        - Desktop-X: Intel i*-*X / AMD R*-*X / R*-*X3D
        - LowEnd: Celeron / Pentium / Atom / E1 / E2 / A4 / A6
        - Unknown: lo que no matchee
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)]
        [string] $CpuName
    )

    if ([string]::IsNullOrWhiteSpace($CpuName)) { return 'Unknown' }
    [string] $n = $CpuName.ToUpperInvariant()

    if ($n -match '\b(CELERON|PENTIUM|ATOM)\b|\b(E1|E2|A4|A6)-\d') { return 'LowEnd' }
    # Intel mobile: ej. i7-1355U, i5-12500H, i9-13900HX
    if ($n -match 'I[3579]-\d+\s*UE?\b') { return 'U-series' }
    if ($n -match 'I[3579]-\d+\s*H[XS]?\b') { return 'H-series' }
    if ($n -match 'I[3579]-\d+\s*K[FS]?\b') { return 'Desktop-K' }
    if ($n -match 'I[3579]-\d+\s*XE?\b') { return 'Desktop-X' }
    # AMD mobile: Ryzen 7 5800H, Ryzen 5 5600U, Ryzen 9 7945HX3D
    if ($n -match 'RYZEN\s+[3579]\s+\d+\s*U\b') { return 'U-series' }
    if ($n -match 'RYZEN\s+[3579]\s+\d+\s*H[SX]?(?:3D)?\b') { return 'H-series' }
    if ($n -match 'RYZEN\s+[3579]\s+\d+\s*X(?:3D|T)?\b') { return 'Desktop-X' }
    return 'Unknown'
}

function Get-DGpuVramMb {
    <#
    .SYNOPSIS
        Estima VRAM dedicada de la GPU discreta a partir del nombre. WMI
        AdapterRAM no es confiable (>4GB se desborda en uint32 a valores
        negativos o capeados). Usamos heurística por nombre conocido,
        retorna 0 si no se puede inferir.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $false)]
        [string] $GpuName
    )

    if ([string]::IsNullOrWhiteSpace($GpuName)) { return 0 }
    [string] $n = $GpuName.ToUpperInvariant()

    # NVIDIA por modelo conocido (laptop + desktop)
    if ($n -match 'RTX\s*5090')                                          { return 32768 }
    if ($n -match 'RTX\s*5080')                                          { return 16384 }
    if ($n -match 'RTX\s*5070\s*TI')                                     { return 16384 }
    if ($n -match 'RTX\s*5070')                                          { return 12288 }
    if ($n -match 'RTX\s*4090')                                          { return 24576 }
    if ($n -match 'RTX\s*4080')                                          { return 16384 }
    if ($n -match 'RTX\s*4070\s*TI')                                     { return 12288 }
    if ($n -match 'RTX\s*4070')                                          { return 12288 }
    if ($n -match 'RTX\s*4060\s*TI')                                     { return 8192 }
    if ($n -match 'RTX\s*4060')                                          { return 8192 }
    if ($n -match 'RTX\s*4050')                                          { return 6144 }
    if ($n -match 'RTX\s*3090')                                          { return 24576 }
    if ($n -match 'RTX\s*3080\s*TI')                                     { return 12288 }
    if ($n -match 'RTX\s*3080')                                          { return 10240 }
    if ($n -match 'RTX\s*3070\s*TI')                                     { return 8192 }
    if ($n -match 'RTX\s*3070')                                          { return 8192 }
    if ($n -match 'RTX\s*3060\s*TI')                                     { return 8192 }
    if ($n -match 'RTX\s*3060')                                          { return 6144 }
    if ($n -match 'RTX\s*3050\s*TI')                                     { return 4096 }
    if ($n -match 'RTX\s*3050')                                          { return 4096 }
    if ($n -match 'RTX\s*2080|RTX\s*2070\s*SUPER|RTX\s*2070')            { return 8192 }
    if ($n -match 'RTX\s*2060\s*SUPER|RTX\s*2060')                       { return 6144 }
    if ($n -match 'GTX\s*16\d\d')                                        { return 4096 }
    # AMD Radeon dGPU
    if ($n -match 'RX\s*7900')                                           { return 16384 }
    if ($n -match 'RX\s*7800')                                           { return 16384 }
    if ($n -match 'RX\s*7700')                                           { return 12288 }
    if ($n -match 'RX\s*7600')                                           { return 8192 }
    if ($n -match 'RX\s*6900|RX\s*6800')                                 { return 16384 }
    if ($n -match 'RX\s*6700')                                           { return 12288 }
    if ($n -match 'RX\s*6600')                                           { return 8192 }
    if ($n -match 'RX\s*6500')                                           { return 4096 }
    # Intel Arc dGPU
    if ($n -match 'ARC\s*A7\d\d')                                        { return 16384 }
    if ($n -match 'ARC\s*A5\d\d|ARC\s*A3\d\d')                           { return 8192 }
    return 0
}

function Get-TierResolved {
    <#
    .SYNOPSIS
        Tier de hardware basado en RAM + clase de CPU + VRAM dGPU.

        Low : <=8GB RAM, U-series alto o LowEnd, iGPU only
        Mid : 12-16GB RAM, U-series alto o H-series bajo, iGPU o dGPU <=4GB
        High: >=16GB RAM, H-series alto / Desktop K/X, dGPU >=6GB

        Si el hardware está en el borde, el tier se inclina hacia abajo
        (más conservador para el operador que aplica recetas).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [int]    $RamMB,
        [Parameter(Mandatory)] [string] $CpuClass,
        [Parameter(Mandatory)] [int]    $DGpuVramMb
    )

    [int] $score = 0

    # Eje RAM: 8GB-=0, 16GB=1, >16GB=2
    if ($RamMB -ge 16000)      { $score += 2 }
    elseif ($RamMB -ge 12000)  { $score += 1 }

    # Eje CPU
    switch ($CpuClass) {
        'LowEnd'    { }
        'U-series'  { $score += 1 }
        'H-series'  { $score += 2 }
        'Desktop-K' { $score += 2 }
        'Desktop-X' { $score += 2 }
        'Unknown'   { $score += 1 }
    }

    # Eje GPU
    if     ($DGpuVramMb -ge 12288) { $score += 2 }
    elseif ($DGpuVramMb -ge 6144)  { $score += 1 }
    elseif ($DGpuVramMb -gt 0)     { } # dGPU pero pobre (<=4GB) no suma

    # Tier final
    if ($score -ge 5) { return 'High' }
    if ($score -ge 3) { return 'Mid'  }
    return 'Low'
}

function Get-MachineVmInfo {
    <#
    .SYNOPSIS
        Detección thin de VM para MachineProfile. Duplicación intencional de
        Test-IsVirtualMachine en Telemetry.ps1 (T-N1 / DD4): el job de telemetría
        solo dot-sourcea Telemetry.ps1; NO llamar al helper de Telemetry desde acá.
        Misma lista de firmas §3a del plan snapshot-vm-plan.md.
    .NOTES
        Acepta los CIM ya consultados para no re-query. Defensivo: error → IsVirtual=$false.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $ComputerSystem = $null,
        [Parameter()] [object] $Bios           = $null
    )

    try {
        # Self-query si no se pasan (§3a: paridad con Test-IsVirtualMachine de
        # Telemetry). El caller real Get-MachineProfile siempre los pasa; este
        # fallback evita el footgun de un standalone no-arg devolviendo False.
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
        [string] $biosVersion    = if ($Bios)           { [string]$Bios.Version }                else { '' }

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
        # Fallback genérico
        if ($csModel -match '(?i)\bvirtual\b') {
            return [PSCustomObject]@{ IsVirtual = $true; Vendor = 'Virtual' }
        }
        return [PSCustomObject]@{ IsVirtual = $false; Vendor = '' }
    } catch {
        return [PSCustomObject]@{ IsVirtual = $false; Vendor = '' }
    }
}

function Get-RamAdvisories {
    <#
    .SYNOPSIS
        Avisos [REPORTAR] de RAM para el operador (#23b, research gaming
        2026-06-11). PCTk NO toca BIOS: detecta y reporta (rol extractor/guia).
        - 1 solo modulo = single-channel garantizado (palanca #1 de gama baja:
          +20-40% en iGPU al sumar el segundo modulo). Upsell directo.
        - ConfiguredClockSpeed < Speed (rated) = XMP/DOCP/EXPO sin activar.
        Funcion pura: recibe los modulos ya consultados (testeable con fixtures;
        OJO trampa StrictMode de 1 elemento -> [object[]] tipado).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter()] [AllowEmptyCollection()] [object[]] $Modules = @()
    )

    [object[]] $advisories = @()
    [object[]] $mods = @($Modules | Where-Object { $null -ne $_ })
    if ($mods.Count -eq 0) { return $advisories }

    if ($mods.Count -eq 1) {
        $advisories += ('RAM single-channel (1 modulo de {0} GB): un segundo modulo da +20-40% en iGPU/gama baja. Upsell directo.' -f $mods[0].CapacityGb)
    }

    # XMP/EXPO off: corre por debajo del perfil rated. Solo si ambos datos > 0.
    [int] $maxRated = 0
    [int] $maxConf  = 0
    foreach ($m in $mods) {
        if ($null -ne $m.PSObject.Properties['SpeedMhz']      -and [int]$m.SpeedMhz      -gt $maxRated) { $maxRated = [int]$m.SpeedMhz }
        if ($null -ne $m.PSObject.Properties['ConfiguredMhz'] -and [int]$m.ConfiguredMhz -gt $maxConf)  { $maxConf  = [int]$m.ConfiguredMhz }
    }
    if ($maxRated -gt 0 -and $maxConf -gt 0 -and $maxConf -lt $maxRated) {
        $advisories += ('RAM corriendo a {0} MT/s con perfil de {1}: activar XMP/DOCP/EXPO en BIOS.' -f $maxConf, $maxRated)
    }

    return $advisories
}

function Get-HagsMode {
    <#
    .SYNOPSIS
        Estado de Hardware-Accelerated GPU Scheduling. Read-only, smoke-safe.

    .DESCRIPTION
        Lee `HwSchMode` del registro DIRECTO, y NO llama a `Get-HagsStatus` de
        `modules\Hags.ps1` aunque exista y haga lo mismo mejor.

        La razon es el limite de job: `Get-MachineProfile` se serializa a
        background jobs, y ahi ese modulo NO esta cargado. Llamarlo desde aca
        seria exactamente el bug #24 -- `CommandNotFound` al EJECUTARSE el job,
        no al armarlo, o sea invisible para el smoke y para cualquier prueba de
        la funcion suelta. Es el mismo motivo por el que este archivo ya tiene su
        propio `Get-MachineVmInfo` en vez de usar `Test-IsVirtualMachine`.

        Valores: 1 = off, 2 = on. Ausente = Windows nunca lo seteo explicito
        (default del driver), que NO es lo mismo que apagado.

    .OUTPUTS
        'Off' | 'On' | 'Default' | 'Unknown'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    try {
        $reg = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' `
                                -Name 'HwSchMode' -ErrorAction SilentlyContinue
        if ($null -eq $reg -or $null -eq $reg.PSObject.Properties['HwSchMode']) { return 'Default' }
        switch ([int] $reg.HwSchMode) {
            1       { return 'Off' }
            2       { return 'On' }
            default { return 'Unknown' }
        }
    }
    catch { return 'Unknown' }
}

function Get-HagsAdvisory {
    <#
    .SYNOPSIS
        Aviso de HAGS, SOLO para el caso accionable. Funcion pura.

    .DESCRIPTION
        HAGS es de los pocos toggles que mueven la aguja de verdad, pero su signo
        DEPENDE DEL EQUIPO: ayuda en algunos y mete stutter en otros. Por eso acá
        no se recomienda prender ni apagar -- eso es juicio por PC (misma regla
        que el power plan de Ryzen: un caso no hace una regla universal).

        Se avisa UN solo caso, que no es opinion sino limitacion tecnica: HAGS
        encendido en una maquina con GPU integrada nada mas. HAGS necesita
        WDDM 2.7+ y reserva ~1 GB para el scheduler; en una iGPU que comparte la
        RAM del sistema eso sale del mismo pozo del que ya se queja el usuario.
        El resto de los estados se reportan como DATO (campo `Hags` del perfil),
        no como aviso: el operador quiere verlo al diagnosticar, no que el toolkit
        opine.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Mode,
        [Parameter()] [bool] $HasIGpuOnly = $false
    )

    if ($Mode -eq 'On' -and $HasIGpuOnly) {
        return 'HAGS encendido con GPU integrada: reserva ~1GB de la RAM compartida y necesita WDDM 2.7+. Revisar si aporta o conviene apagarlo ([A][13]).'
    }
    return ''
}

function Get-UmaAdvisory {
    <#
    .SYNOPSIS
        Aviso [REPORTAR] de UMA Frame Buffer chico en APU AMD (#23b). Si la
        unica GPU es una iGPU AMD (Radeon/Vega) y el carve-out reportado es
        < ~3.5 GB, avisar "subir UMA en BIOS" (research: diferencia gigante en
        APUs; el caso Ana quedo en 2G). PCTk no toca BIOS: solo reporta.
        AdapterRAM es uint32 (>=4GB desborda) -> solo confiamos en el rango
        128MB..3.5GB; fuera de eso, sin aviso (honesto, no adivinar).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()] [bool] $HasIGpuOnly = $false,
        [Parameter()] [AllowEmptyString()] [string] $GpuName = '',
        [Parameter()] [long] $AdapterRamBytes = 0
    )

    if (-not $HasIGpuOnly) { return '' }
    if ([string]::IsNullOrWhiteSpace($GpuName)) { return '' }
    [string] $n = $GpuName.ToUpperInvariant()
    [bool] $isAmdIGpu = ($n -match 'RADEON|VEGA') -and (Test-IsIntegratedGpuName -GpuName $GpuName)
    if (-not $isAmdIGpu) { return '' }

    [long] $minB = 128MB
    [long] $maxB = [long](3.5 * 1GB)
    if ($AdapterRamBytes -lt $minB -or $AdapterRamBytes -gt $maxB) { return '' }

    [double] $gb = [math]::Round($AdapterRamBytes / 1GB, 1)
    return ('APU AMD con UMA Frame Buffer ~{0} GB: subirlo en BIOS (4 GB si la RAM da) mejora mucho los juegos.' -f $gb)
}

function Get-MachineProfile {
    [CmdletBinding()]
    param()

    # #90: cada fuente en su try. Con -ErrorAction SilentlyContinue una clase
    # ausente no tira, pero un WMI roto (o un proveedor que tira terminante) si,
    # y el perfil lo corre main.ps1 al arrancar: si revienta, no arranca PCTk.
    # $gpuQueryError / $ramQueryError distinguen "la fuente fallo" de "no hay".
    $cs = $null; $bios = $null; $enclosure = $null; $osReg = $null
    [object[]] $gpus = @()
    [string] $gpuQueryError = ''
    try { $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue } catch { }
    try { $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue } catch { }
    try { $enclosure = Get-CimInstance -ClassName Win32_SystemEnclosure -ErrorAction SilentlyContinue } catch { }
    try { $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue) }
    catch { $gpuQueryError = ('Win32_VideoController: {0}' -f $_.Exception.Message) }
    try { $osReg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue } catch { }

    [int] $ramMB = 0
    if ($cs -and $cs.TotalPhysicalMemory) {
        $ramMB = [int][math]::Round(([double]$cs.TotalPhysicalMemory / 1MB), 0)
    }

    [int] $build = 0
    if ($osReg -and $osReg.PSObject.Properties['CurrentBuild']) {
        [void][int]::TryParse([string]$osReg.CurrentBuild, [ref]$build)
    }

    [string[]] $gpuNames = @($gpus |
        ForEach-Object { [string]$_.Name } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim() } |
        Select-Object -Unique)

    [bool] $hasDGpu = $false
    if ($gpuNames.Count -gt 0) {
        $hasDGpu = @($gpuNames | Where-Object { -not (Test-IsIntegratedGpuName -GpuName $_) }).Count -gt 0
    }

    [bool] $hasIGpuOnly = ($gpuNames.Count -gt 0 -and -not $hasDGpu)

    [bool] $isLaptop = $false
    if ($cs -and $cs.PSObject.Properties['PCSystemType']) {
        $isLaptop = ([int]$cs.PCSystemType -eq 2)
    }
    if (-not $isLaptop -and $enclosure -and $enclosure.ChassisTypes) {
        [int[]] $mobileChassis = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)
        $isLaptop = @($enclosure.ChassisTypes | Where-Object { $mobileChassis -contains [int]$_ }).Count -gt 0
    }

    # $cs puede ser $null (WMI roto): bajo StrictMode $null.Manufacturer tira.
    [string] $rawManufacturer = if ($null -ne $cs -and $null -ne $cs.PSObject.Properties['Manufacturer']) { [string]$cs.Manufacturer } else { '' }
    [string] $manufacturer = Get-NormalizedManufacturer -RawManufacturer $rawManufacturer
    [string] $manufacturerSlug = $manufacturer.ToLowerInvariant()
    [string] $toolkitRoot = Split-Path -Parent $PSScriptRoot
    [string] $oemCatalogPath = Join-Path -Path $toolkitRoot -ChildPath ('data\oem-bloat\{0}.json' -f $manufacturerSlug)

    # CPU class y dGPU VRAM para clasificación de tier
    [string] $cpuName  = ''
    if ($null -ne $cs -and $cs.PSObject.Properties['Manufacturer']) {
        try {
            $cpuRaw = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $cpuRaw -and $null -ne $cpuRaw.Name) { $cpuName = [string] $cpuRaw.Name }
        } catch { }
    }
    [string] $cpuClass = Get-CpuClass -CpuName $cpuName

    [int] $dGpuVramMb = 0
    foreach ($gname in $gpuNames) {
        if (Test-IsIntegratedGpuName -GpuName $gname) { continue }
        [int] $candidate = Get-DGpuVramMb -GpuName $gname
        if ($candidate -gt $dGpuVramMb) { $dGpuVramMb = $candidate }
    }

    [string] $tier = Get-TierResolved -RamMB $ramMB -CpuClass $cpuClass -DGpuVramMb $dGpuVramMb

    # VM detection thin (T-N1 / DD4): usando $cs y $bios ya consultados.
    # La lógica es una copia de §3a de snapshot-vm-plan.md — duplicación intencional
    # (no puede llamar a Test-IsVirtualMachine de Telemetry.ps1 por el límite de job).
    $vmInfo = Get-MachineVmInfo -ComputerSystem $cs -Bios $bios

    # ── Avisos de HW al operador (#23b: detectar y REPORTAR, no tocar) ────────
    # Una sola vez acá (el banner se redibuja por loop de menú: no puede pagar
    # CIM por redibujo). Defensivo: cualquier fallo -> sin avisos, nunca tira.
    [object[]] $advisories = @()
    # Una sola query de RAM para los dos usos (avisos de RAM y canales de #90 A5).
    [object[]] $ramModules = @()
    [string] $ramQueryError = ''
    try {
        $ramModules = @(
            Get-CimInstance -ClassName Win32_PhysicalMemory -OperationTimeoutSec 2 -ErrorAction SilentlyContinue |
                Where-Object { $_.Capacity -gt 0 } |
                ForEach-Object {
                    [int] $confMhz = 0
                    if ($null -ne $_.PSObject.Properties['ConfiguredClockSpeed'] -and $null -ne $_.ConfiguredClockSpeed) {
                        $confMhz = [int]$_.ConfiguredClockSpeed
                    }
                    [PSCustomObject]@{
                        CapacityGb    = [double] [math]::Round($_.Capacity / 1GB, 2)
                        SpeedMhz      = [int] $_.Speed
                        ConfiguredMhz = $confMhz
                        BankLabel     = if ($null -ne $_.PSObject.Properties['BankLabel']     -and $null -ne $_.BankLabel)     { [string]$_.BankLabel }     else { '' }
                        DeviceLocator = if ($null -ne $_.PSObject.Properties['DeviceLocator'] -and $null -ne $_.DeviceLocator) { [string]$_.DeviceLocator } else { '' }
                    }
                }
        )
    } catch { $ramQueryError = ('Win32_PhysicalMemory: {0}' -f $_.Exception.Message) }
    try { $advisories += @(Get-RamAdvisories -Modules $ramModules) } catch { }
    try {
        if ($hasIGpuOnly) {
            foreach ($g in $gpus) {
                [string] $gn = [string]$g.Name
                if ([string]::IsNullOrWhiteSpace($gn)) { continue }
                [long] $aRam = 0
                if ($null -ne $g.PSObject.Properties['AdapterRAM'] -and $null -ne $g.AdapterRAM) { $aRam = [long]$g.AdapterRAM }
                [string] $uma = Get-UmaAdvisory -HasIGpuOnly $hasIGpuOnly -GpuName $gn -AdapterRamBytes $aRam
                if (-not [string]::IsNullOrEmpty($uma)) { $advisories += $uma; break }
            }
        }
    } catch { }

    # HAGS (#34): el estado va como DATO al perfil -- así viaja al snapshot, al
    # bundle y al research prompt -- y sólo se convierte en aviso en el caso que
    # es limitación técnica y no opinión. Ver Get-HagsAdvisory.
    [string] $hagsMode = 'Unknown'
    try {
        $hagsMode = Get-HagsMode
        [string] $hagsAdv = Get-HagsAdvisory -Mode $hagsMode -HasIGpuOnly $hasIGpuOnly
        if (-not [string]::IsNullOrEmpty($hagsAdv)) { $advisories += $hagsAdv }
    } catch { }

    # #90 (1): detectores de GPU y pantalla (core\GpuDisplayChecks.ps1). Reusan
    # las queries de arriba; los hallazgos 'aviso' van a Advisories (banner [HW])
    # y el resultado completo, con los 'no determinado' y su motivo, a GpuChecks.
    [object[]] $gpuChecks = @()
    try {
        [int[]] $chassisTypes = @()
        if ($null -ne $enclosure -and $null -ne $enclosure.PSObject.Properties['ChassisTypes'] -and $null -ne $enclosure.ChassisTypes) {
            $chassisTypes = @($enclosure.ChassisTypes | ForEach-Object { [int]$_ })
        }
        [int] $pcSystemType = 0
        if ($null -ne $cs -and $null -ne $cs.PSObject.Properties['PCSystemType'] -and $null -ne $cs.PCSystemType) { $pcSystemType = [int]$cs.PCSystemType }
        [string] $chassisKind = Get-PctkChassisKind -ChassisTypes $chassisTypes -PCSystemType $pcSystemType -IsLaptop $isLaptop
        $gpuChecks = @(Get-GpuDisplayChecks -VideoControllers $gpus -VideoError $gpuQueryError `
                                            -RamModules $ramModules -RamError $ramQueryError `
                                            -ChassisKind $chassisKind -IsVirtual ([bool]$vmInfo.IsVirtual))
        foreach ($gc in $gpuChecks) {
            if ([string]$gc.Estado -eq 'aviso' -and -not [string]::IsNullOrWhiteSpace([string]$gc.Aviso)) { $advisories += [string]$gc.Aviso }
        }
    } catch { }

    # #154 (+ #132): ¿pasa a Win11, esta con parches, ESU, PxHlpa64, CPPC en Ryzen?
    # Lector en modules\Telemetry.ps1 (T-N1), evaluacion en modules\Win11Readiness.ps1.
    # Reusa la CPU y la RAM INSTALADA (modulos) de arriba; el firmware sale de
    # Get-PctkFirmwareType. Los avisos van al banner [HW], como #90 (1). Sin admin el
    # TPM queda 'sin acceso' (nunca 'no'). Costo: en Ryzen + Win11 suma ~3 s por
    # Get-ProvisioningPackage (medido 09-12); en el resto, milisegundos.
    [object] $win11 = $null
    try {
        [string] $fwType = ''
        try { $fwType = [string] (Get-PctkFirmwareType) } catch { $fwType = '' }
        [double] $ramInstalledGb = 0
        foreach ($rm in $ramModules) {
            if ($null -ne $rm -and $null -ne $rm.PSObject.Properties['CapacityGb']) { $ramInstalledGb += [double] $rm.CapacityGb }
        }
        $win11 = Get-Win11Readiness -FirmwareType $fwType -CpuName $cpuName -RamGb $ramInstalledGb
        foreach ($wa in @(Get-Win11ReadinessAdvisories -Verdict $win11)) {
            if (-not [string]::IsNullOrWhiteSpace([string] $wa)) { $advisories += [string] $wa }
        }
    } catch { $win11 = $null }

    # #160 T1: la velocidad REAL de la RAM, de la misma consulta de arriba. La menor
    # de los modulos que la informan; 0 si no se pudo leer.
    [int] $ramConfiguredMhz = 0
    foreach ($rm in $ramModules) {
        [int] $mhz = [int] $rm.ConfiguredMhz
        if ($mhz -gt 0 -and ($ramConfiguredMhz -eq 0 -or $mhz -lt $ramConfiguredMhz)) { $ramConfiguredMhz = $mhz }
    }

    return [PSCustomObject]@{
        IsLaptop         = $isLaptop
        RamMB            = $ramMB
        IsLowRam         = ($ramMB -le 8192)
        HasDGpu          = $hasDGpu
        HasIGpuOnly      = $hasIGpuOnly
        GpuNames         = $gpuNames
        DGpuVramMb       = $dGpuVramMb
        CpuName          = $cpuName
        CpuClass         = $cpuClass
        Tier             = $tier
        Manufacturer     = $manufacturer
        IsWin11          = ($build -ge 22000)
        IsHome           = ($osReg -and ([string]$osReg.ProductName -match '\bHome\b'))
        Build            = $build
        OemCatalogPath   = $oemCatalogPath
        # ── #28: identidad fisica del equipo (2026-07-25) ─────────────────────
        # Las consultas CIM ya estaban hechas y se TIRABAN: $cs y $bios se leian
        # para RAM y deteccion de VM, y Model/SerialNumber se descartaban. Esto no
        # agrega ni una query ni un ms al escaneo -- son dos campos mas al objeto.
        # Para que sirve: con el Service Tag entras al soporte del fabricante y
        # sacas el despiece y los part-numbers exactos (caso Olivo: hubo que correr
        # wmic a mano para poder buscar teclado y fan). En Dell el SerialNumber ES
        # el Service Tag de 7 caracteres.
        Model            = if ($null -ne $cs   -and $cs.PSObject.Properties['Model']        -and $null -ne $cs.Model)          { ([string]$cs.Model).Trim() }          else { '' }
        SerialNumber     = if ($null -ne $bios -and $bios.PSObject.Properties['SerialNumber'] -and $null -ne $bios.SerialNumber) { ([string]$bios.SerialNumber).Trim() } else { '' }
        # ── #28 (remate): lo que desambigua al equipo cuando Model viene
        # enmascarado. Salen de $cs, la MISMA query que ya se hacia: costo cero,
        # igual que Model y SerialNumber. A diferencia del SerialNumber, estos
        # NO son identificatorios (los comparten todos los equipos del modelo),
        # asi que pueden viajar al research prompt.
        SystemSku        = if ($null -ne $cs   -and $cs.PSObject.Properties['SystemSKUNumber'] -and $null -ne $cs.SystemSKUNumber) { ([string]$cs.SystemSKUNumber).Trim() } else { '' }
        Family           = if ($null -ne $cs   -and $cs.PSObject.Properties['SystemFamily']    -and $null -ne $cs.SystemFamily)    { ([string]$cs.SystemFamily).Trim() }    else { '' }
        # ── #34: estado de HAGS (2026-07-29) ──────────────────────────────────
        # Va como dato y no sólo como aviso: el operador quiere VERLO al
        # diagnosticar (pedido que salió del service de Ignacio), y así viaja al
        # snapshot, al bundle y al research prompt sin correr nada a mano.
        # 'Default' NO es lo mismo que 'Off': significa que Windows nunca lo seteó
        # explícito y manda el default del driver.
        Hags             = [string] $hagsMode
        # ── Campos nuevos snapshot-vm-plan §5 ─────────────────────────────────
        IsVirtualMachine = [bool]   $vmInfo.IsVirtual
        VmVendor         = [string] $vmInfo.Vendor
        # ── #23b: avisos de HW al operador (single-channel / XMP off / UMA) ───
        Advisories       = [string[]] @($advisories | ForEach-Object { [string]$_ })
        # ── #90 (1): resultado por detector (Id, Nombre, Estado, Detalle, Aviso) ─
        GpuChecks        = [object[]] $gpuChecks
        # ── #154 (+ #132): veredicto Win11 + alertas + Facts (los datos crudos) ─
        Win11Readiness   = $win11
        # ── #160 T1 ──────────────────────────────────────────────────────────
        RamConfiguredMhz = [int] $ramConfiguredMhz
    }
}

# ─── Get-OemDisplayValue ──────────────────────────────────────────────────────
# Los campos OEM del SMBIOS vienen sin llenar en cualquier PC de armado o clon:
# el fabricante deja el placeholder de la plantilla. Mostrar "To Be Filled By
# O.E.M." como si fuera el modelo del equipo es ruido que el operador tiene que
# aprender a ignorar. Esto NO toca el dato guardado (el snapshot y el meta.json
# siguen llevando lo que dijo el firmware, crudo); normaliza solo lo que se
# MUESTRA.
function Get-OemDisplayValue {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()] [string] $Value,
        [string] $Fallback = 'N/A'
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return $Fallback }
    [string] $v = $Value.Trim()

    # Placeholders conocidos del SMBIOS. Comparacion exacta (case-insensitive):
    # un modelo real puede contener la palabra "none" adentro.
    [string[]] $placeholders = @(
        'To Be Filled By O.E.M.', 'Default string',
        'System Product Name', 'System Serial Number', 'System manufacturer',
        'Not Applicable', 'Not Specified', 'Unknown', 'None', 'N/A',
        'INVALID', 'O.E.M.', 'Chassis Manufacture', '0123456789'
    )
    foreach ($p in $placeholders) {
        if ($v -eq $p) { return $Fallback }
    }

    return $v
}

function Get-ModelDisplayName {
    <#
    .SYNOPSIS
        Nombre legible del equipo -- "IdeaPad Gaming 3 15ACH6" en vez de "82K2".
        Funcion pura.

    .DESCRIPTION
        #28: en Lenovo y HP el Model del SMBIOS viene ENMASCARADO y no alcanza
        para identificar el equipo. Dos casos testigo reales:
          Lenovo -> Model = "82K2"
          HP     -> Model = "HP Laptop 15-fd0xxx"   (la "xxx" es literal)
        Sin identificacion confiable no se puede auto-seleccionar un recipe, y
        el operador no puede entrar al soporte del fabricante a buscar despiece.

        Fuentes, en orden (medido en HW real: Lenovo 82K2, 2026-08-07):

          1. SystemFamily -- ya viene LIMPIO: "IdeaPad Gaming 3 15ACH6". Esto
             es lo que hace innecesario parsear nada en el caso normal; la
             entrada del backlog asumia que habia que sacarlo del SKU.
          2. El tramo _FM_ del SystemSKUNumber, que es donde Lenovo repite ese
             mismo nombre:
             "LENOVO_MT_82K2_BU_idea_FM_IdeaPad Gaming 3 15ACH6".
             Queda como respaldo para equipos donde SystemFamily venga vacio.
          3. El Model crudo.

        LIMITACION CONOCIDA, no verificada en HW: en algunos HP SystemFamily
        trae el codigo interno del OEM ("103C_5335KV HP Notebook") en vez del
        nombre comercial. En ese caso esto devuelve ese string, que no es peor
        que el "15-fd0xxx" del Model pero tampoco mejor. NO se filtra por
        patron porque seria adivinar sin un HP a mano: los tres campos crudos
        viajan igual al snapshot, asi que el dato no se pierde y la regla se
        puede afinar el dia que aparezca el equipo.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()] [string] $Model,
        [AllowNull()] [string] $Family,
        [AllowNull()] [string] $Sku
    )

    [string] $mod = Get-OemDisplayValue -Value $Model  -Fallback ''
    [string] $fam = Get-OemDisplayValue -Value $Family -Fallback ''

    # Family solo sirve si dice algo MAS que el Model: en varios equipos repite
    # el mismo string y ahi no aporta nada.
    if (-not [string]::IsNullOrWhiteSpace($fam) -and $fam -ne $mod) { return $fam }

    [string] $sk = Get-OemDisplayValue -Value $Sku -Fallback ''
    if ($sk -match '_FM_(.+)$') {
        [string] $fm = ([string] $Matches[1]).Trim()
        if (-not [string]::IsNullOrWhiteSpace($fm) -and $fm -ne $mod) { return $fm }
    }

    return $mod
}
