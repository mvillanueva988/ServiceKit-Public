# ─── #154 (+ #132): ¿el equipo pasa a Win11, está con parches, le aplica ESU? ───
# Corre en la SESIÓN (main.ps1 dot-sourcea modules\). El LECTOR
# (Get-WindowsReadinessFacts) vive en Telemetry.ps1 por T-N1: el snapshot lo corre
# en un job que sólo ve ese archivo. Acá: la tabla de fechas, la heurística de CPU,
# el veredicto (función pura, testeable sin hardware), los avisos al operador
# (banner [HW]) y el texto al cliente (papel del [8]).
#
# Estados de un ítem: ok | bios (se arregla en el BIOS) | no | verificar |
# sin acceso | no determinado. Veredicto: apto | apto con BIOS | no apto |
# no se pudo determinar. Un caso dudoso NUNCA da "no apto".

function Get-Win11ReadinessCalendar {
    <#
        UNA sola tabla de fechas, con la fuente al lado (MS release health / soporte).
        Se actualiza acá sin tocar la lógica. Fechas leídas el 2026-12-09.
    #>
    [CmdletBinding()]
    param()
    return @{
        'Win11-24H2-HomePro'   = [PSCustomObject]@{
            Fin    = '2026-10-13'
            Que    = 'Windows 11 24H2 Home/Pro: fin de actualizaciones (pasar a 25H2/26H2)'
            Fuente = 'https://learn.microsoft.com/en-us/windows/release-health/status-windows-11-24h2'
        }
        'Win10-ESU-Consumidor' = [PSCustomObject]@{
            Fin    = '2027-10-12'
            Que    = 'Windows 10 22H2: fin del ESU de consumidor (se puede inscribir hasta esa fecha)'
            Fuente = 'https://support.microsoft.com/en-us/windows/windows-10-consumer-extended-security-updates-esu-program-33e17de9-36b3-43bb-874d-6c53d2e4bf42'
        }
    }
}

function ConvertTo-Win11ReadinessDate {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([string] $Iso)
    return [datetime]::ParseExact($Iso, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-Win11FactValue {
    # Lectura segura bajo StrictMode: un snapshot viejo o parcial no trae todo.
    [CmdletBinding()]
    param([AllowNull()] [object] $Facts, [string] $Name)
    if ($null -eq $Facts) { return $null }
    $prop = $Facts.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-Win11CpuHeuristic {
    <#
        Heurística (NO la lista oficial de Microsoft, que no se hardcodea): Intel
        Core 8.ª gen o más nueva y AMD Ryzen 2000 o más nuevo = ok; familias
        claramente anteriores = no; todo lo demás (Pentium, Celeron, Atom, Xeon,
        Athlon, ARM, 7.ª gen con sus excepciones contadas) = verificar.
    #>
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyString()] [string] $CpuName)
    [string] $n = (([string] $CpuName) -replace '\s+', ' ').Trim()
    [string] $h = ' [heurística, no la lista de Microsoft]'
    if ([string]::IsNullOrWhiteSpace($n)) { return [PSCustomObject]@{ Estado = 'no determinado'; Detalle = 'CPU sin nombre' } }

    if ($n -match '\bRyzen\b') {
        if ($n -match '\bRyzen AI\b') { return [PSCustomObject]@{ Estado = 'ok'; Detalle = ('AMD Ryzen AI' + $h) } }
        if ($n -match '\bRyzen (?:Threadripper )?(?:PRO )?(?:\d )?(?:PRO )?(\d)\d{3}') {
            [int] $serie = [int] $Matches[1]
            if ($serie -ge 2) { return [PSCustomObject]@{ Estado = 'ok'; Detalle = ('AMD Ryzen serie {0}000{1}' -f $serie, $h) } }
            return [PSCustomObject]@{ Estado = 'no'; Detalle = ('AMD Ryzen serie 1000, anterior a los compatibles' + $h) }
        }
        return [PSCustomObject]@{ Estado = 'verificar'; Detalle = 'AMD Ryzen sin modelo reconocible: verificar en la lista de Microsoft' }
    }
    if ($n -match '\bAMD\b' -and $n -match '\b(FX|Phenom|Sempron|Turion)\b|\bAthlon ?\(tm\) ?(II|64)\b|\bAthlon (II|64)\b|\b(A4|A6|A8|A9|A10|A12)-\d{4}|\bE[12]-\d{4}') {
        return [PSCustomObject]@{ Estado = 'no'; Detalle = ('AMD anterior a Ryzen' + $h) }
    }
    if ($n -match '\bCore ?(\(TM\) ?)?2\b|\bCore 2 (Duo|Quad|Solo|Extreme)\b') {
        return [PSCustomObject]@{ Estado = 'no'; Detalle = ('Intel Core 2, anterior a los compatibles' + $h) }
    }
    if ($n -match '\bCore ?(\(TM\) ?)?Ultra\b') { return [PSCustomObject]@{ Estado = 'ok'; Detalle = ('Intel Core Ultra' + $h) } }

    [int] $gen = 0
    if ($n -match '\b(\d{1,2})(?:st|nd|rd|th) Gen Intel') { $gen = [int] $Matches[1] }
    elseif ($n -match '\bi[3579]-(\d{3,5})') {
        [string] $d = [string] $Matches[1]
        if ($d.Length -eq 3) { $gen = 1 }
        elseif ($d.Length -eq 4) {
            if ($d.Substring(0, 1) -eq '1') { $gen = [int] $d.Substring(0, 2) } else { $gen = [int] $d.Substring(0, 1) }
        }
        else { $gen = [int] $d.Substring(0, 2) }
    }
    elseif ($n -match '\bi[3579] CPU (?:[A-Z] )?\d{3}\b') { $gen = 1 }
    if ($gen -ge 8) { return [PSCustomObject]@{ Estado = 'ok'; Detalle = ('Intel Core {0}.ª gen{1}' -f $gen, $h) } }
    if ($gen -eq 7) { return [PSCustomObject]@{ Estado = 'verificar'; Detalle = 'Intel Core 7.ª gen: casi todas fuera de la lista, salvo excepciones contadas (verificar el modelo)' } }
    if ($gen -ge 1) { return [PSCustomObject]@{ Estado = 'no'; Detalle = ('Intel Core {0}.ª gen, anterior a los compatibles{1}' -f $gen, $h) } }

    if ($n -match '\bCore ?(\(TM\) ?)?[3579] \d{3}[A-Z]*\b') { return [PSCustomObject]@{ Estado = 'ok'; Detalle = ('Intel Core 3/5/7 (2024+)' + $h) } }
    return [PSCustomObject]@{ Estado = 'verificar'; Detalle = 'modelo que la heurística no reconoce: verificar en la lista de Microsoft' }
}

function Get-Win11ReadinessVerdict {
    <#
    .SYNOPSIS
        Función pura: de los datos de Get-WindowsReadinessFacts (o del bloque
        Windows de un snapshot) al veredicto, los ítems, las alertas de parches,
        PxHlpa64 y CPPC. Sin hardware, sin red, sin escribir nada.
    .OUTPUTS
        Veredicto, Motivo, WindowsVersion, Items[] (Id, Nombre, Estado, Detalle),
        Alertas[] (Id, Nivel, Texto = operador, Cliente = papel o ''), Cppc,
        PxHlpa64, Facts.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()] [object] $Facts,
        [datetime] $Today = (Get-Date)
    )

    if ($null -eq $Facts) {
        return [PSCustomObject]@{
            Veredicto = 'no se pudo determinar'; Motivo = 'sin datos del sistema'; WindowsVersion = ''
            Items = [object[]] @(); Alertas = [object[]] @(); Cppc = 'no verificable'; PxHlpa64 = 'no determinado'; Facts = $null
        }
    }

    [int] $build = 0
    [void] [int]::TryParse([string] (Get-Win11FactValue $Facts 'Build'), [ref] $build)
    [string] $winVer = ''
    if ($build -ge 22000) { $winVer = 'Windows 11' } elseif ($build -ge 10240) { $winVer = 'Windows 10' }
    [string] $edition = [string] (Get-Win11FactValue $Facts 'EditionId')
    [string] $product = [string] (Get-Win11FactValue $Facts 'ProductName')
    [string] $display = [string] (Get-Win11FactValue $Facts 'DisplayVersion')
    [string] $cpuName = [string] (Get-Win11FactValue $Facts 'CpuName')
    [string] $fw = [string] (Get-Win11FactValue $Facts 'FirmwareType')
    [string] $sb = [string] (Get-Win11FactValue $Facts 'SecureBoot')
    [string] $tpmPresent = [string] (Get-Win11FactValue $Facts 'TpmPresent')
    [string] $tpmEnabled = [string] (Get-Win11FactValue $Facts 'TpmEnabled')
    [string] $tpmActivated = [string] (Get-Win11FactValue $Facts 'TpmActivated')
    [string] $tpmSpec = [string] (Get-Win11FactValue $Facts 'TpmSpecVersion')
    [double] $ramGb = 0
    [void] [double]::TryParse([string] (Get-Win11FactValue $Facts 'RamGb'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref] $ramGb)
    [double] $diskGb = 0
    [void] [double]::TryParse([string] (Get-Win11FactValue $Facts 'SystemDiskGb'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref] $diskGb)

    [System.Collections.Generic.List[object]] $items = [System.Collections.Generic.List[object]]::new()

    # CPU (heurística)
    $cpuH = Get-Win11CpuHeuristic -CpuName $cpuName
    $items.Add([PSCustomObject]@{ Id = 'CPU'; Nombre = 'CPU'; Estado = [string] $cpuH.Estado; Detalle = [string] $cpuH.Detalle })

    # RAM instalada >= 4 GB
    [string] $ramSt = 'ok'; [string] $ramDet = ('{0} GB' -f $ramGb)
    if ($ramGb -le 0) { $ramSt = 'no determinado'; $ramDet = 'no se pudo leer' }
    elseif ($ramGb -lt 4) { $ramSt = 'no'; $ramDet = ('{0} GB instalados; Win11 pide 4 GB' -f $ramGb) }
    $items.Add([PSCustomObject]@{ Id = 'RAM'; Nombre = 'RAM'; Estado = $ramSt; Detalle = $ramDet })

    # Disco del sistema >= 64 GB (un disco de 64 GB nominales se ve como ~58-60: verificar)
    [string] $dkSt = 'ok'; [string] $dkDet = ('{0} GB' -f $diskGb)
    if ($diskGb -le 0) { $dkSt = 'no determinado'; $dkDet = 'no se pudo leer' }
    elseif ($diskGb -lt 50) { $dkSt = 'no'; $dkDet = ('{0} GB; Win11 pide 64 GB' -f $diskGb) }
    elseif ($diskGb -lt 64) { $dkSt = 'verificar'; $dkDet = ('{0} GB, en el límite de los 64 GB nominales (verificar)' -f $diskGb) }
    $items.Add([PSCustomObject]@{ Id = 'Disco'; Nombre = 'disco'; Estado = $dkSt; Detalle = $dkDet })

    # Firmware UEFI
    [string] $fwSt = 'no determinado'; [string] $fwDet = 'no se pudo leer'
    if ($fw -eq 'UEFI') { $fwSt = 'ok'; $fwDet = 'UEFI' }
    elseif ($fw -eq 'Legacy') { $fwSt = 'no'; $fwDet = 'arranca en Legacy (CSM); Win11 pide UEFI (pasar requiere convertir el disco a GPT)' }
    $items.Add([PSCustomObject]@{ Id = 'Firmware'; Nombre = 'firmware'; Estado = $fwSt; Detalle = $fwDet })

    # Secure Boot
    [string] $sbSt = 'no determinado'; [string] $sbDet = 'no se pudo leer'
    if ($sb -eq 'si') { $sbSt = 'ok'; $sbDet = 'activo' }
    elseif ($sb -eq 'no') {
        if ($fw -eq 'UEFI') { $sbSt = 'bios'; $sbDet = 'apagado: activarlo en BIOS' }
        elseif ($fw -eq 'Legacy') { $sbSt = 'no'; $sbDet = 'requiere UEFI' }
        else { $sbSt = 'verificar'; $sbDet = 'apagado y el firmware no se pudo leer' }
    }
    elseif ($sb -eq 'sin acceso') { $sbSt = 'sin acceso'; $sbDet = 'sin acceso (pide admin)' }
    $items.Add([PSCustomObject]@{ Id = 'SecureBoot'; Nombre = 'Secure Boot'; Estado = $sbSt; Detalle = $sbDet })

    # TPM 2.0 (sin admin: 'sin acceso', nunca 'no')
    [string] $tpSt = 'no determinado'; [string] $tpDet = 'no se pudo leer'
    if ($tpmPresent -eq 'sin acceso') { $tpSt = 'sin acceso'; $tpDet = 'sin acceso (pide admin)' }
    elseif ($tpmPresent -eq 'no') { $tpSt = 'bios'; $tpDet = 'no se ve: activar fTPM (AMD) / PTT (Intel) en BIOS' }
    elseif ($tpmPresent -eq 'si') {
        if ($tpmEnabled -eq 'no' -or $tpmActivated -eq 'no') { $tpSt = 'bios'; $tpDet = 'apagado: activarlo en BIOS' }
        elseif ($tpmEnabled -ne 'si' -or $tpmActivated -ne 'si') { $tpSt = 'no determinado'; $tpDet = 'estado no leído' }
        elseif ($tpmSpec -match '^\s*2\.0') { $tpSt = 'ok'; $tpDet = 'TPM 2.0' }
        elseif ($tpmSpec -match '^\s*1\.2') { $tpSt = 'no'; $tpDet = 'TPM 1.2; Win11 pide 2.0' }
        elseif ($tpmSpec -eq 'sin acceso') { $tpSt = 'sin acceso'; $tpDet = 'versión sin acceso (pide admin)' }
        else { $tpDet = 'versión no leída' }
    }
    $items.Add([PSCustomObject]@{ Id = 'TPM'; Nombre = 'TPM'; Estado = $tpSt; Detalle = $tpDet })

    [object[]] $no = @($items | Where-Object { $_.Estado -eq 'no' })
    [object[]] $unk = @($items | Where-Object { @('verificar', 'sin acceso', 'no determinado') -contains $_.Estado })
    [object[]] $bios = @($items | Where-Object { $_.Estado -eq 'bios' })
    [string] $veredicto = 'apto'; [string] $motivo = ''
    if ($no.Count -gt 0) {
        $veredicto = 'no apto'
        $motivo = (@($no | ForEach-Object { '{0}: {1}' -f $_.Nombre, $_.Detalle }) -join '; ')
    }
    elseif ($unk.Count -gt 0) {
        $veredicto = 'no se pudo determinar'
        $motivo = 'falta ' + (@($unk | ForEach-Object { '{0}: {1}' -f $_.Nombre, $_.Detalle }) -join '; ')
    }
    elseif ($bios.Count -gt 0) {
        $veredicto = 'apto con BIOS'
        $motivo = (@($bios | ForEach-Object { '{0}: {1}' -f $_.Nombre, $_.Detalle }) -join '; ')
    }

    # ── Alertas (parches, PxHlpa64, CPPC) ──
    [System.Collections.Generic.List[object]] $alerts = [System.Collections.Generic.List[object]]::new()
    $cal = Get-Win11ReadinessCalendar
    [datetime] $hoy = $Today.Date

    # Win11 24H2 Home/Pro (EditionID Core* / Professional*: incluye Pro Education
    # y Pro for Workstations; Enterprise/Education siguen hasta 2027).
    [bool] $homePro = ($edition -match '^(Core|Professional)') -or ([string]::IsNullOrWhiteSpace($edition) -and $product -match '\b(Home|Pro)\b')
    if ($winVer -eq 'Windows 11' -and $build -eq 26100 -and $homePro) {
        [datetime] $fin24 = ConvertTo-Win11ReadinessDate $cal['Win11-24H2-HomePro'].Fin
        [string] $op = ''; [string] $cli = ''
        if ($hoy -ge $fin24) {
            $op  = '24H2 sin parches desde el {0}: pasar a 26H2 (enablement package, un reinicio)' -f $fin24.ToString('dd-MM-yyyy')
            $cli = 'Esta versión de Windows dejó de recibir actualizaciones de seguridad el {0}. Se puede pasar a la versión 26H2 con una actualización corta (un reinicio).' -f $fin24.ToString('dd/MM/yyyy')
        }
        else {
            $op  = '24H2 Home/Pro deja de recibir parches el {0}: pasar a 26H2 (enablement package, un reinicio)' -f $fin24.ToString('dd-MM-yyyy')
            $cli = 'Esta versión de Windows deja de recibir actualizaciones de seguridad el {0}. Se puede pasar a la versión 26H2 con una actualización corta (un reinicio).' -f $fin24.ToString('dd/MM/yyyy')
        }
        $alerts.Add([PSCustomObject]@{ Id = '24H2'; Nivel = 'alerta'; Texto = $op; Cliente = $cli })
    }

    # Win10: 22H2 -> ESU de consumidor; anterior -> sin ESU. LTSC tiene ciclo propio.
    [bool] $ltsc = ($edition -match 'S$|SN$') -or ($product -match 'LTSC|LTSB')
    if ($winVer -eq 'Windows 10' -and -not $ltsc) {
        if ($build -eq 19045) {
            [datetime] $finEsu = ConvertTo-Win11ReadinessDate $cal['Win10-ESU-Consumidor'].Fin
            [string] $op = ''; [string] $cli = ''
            if ($hoy -le $finEsu) {
                $op  = 'Win10 22H2: ESU de consumidor hasta el {0}; la inscripción no se puede leer desde PCTk: verificar en Configuración > Windows Update' -f $finEsu.ToString('dd-MM-yyyy')
                $cli = 'Windows 10 ya no tiene soporte general de Microsoft. Puede recibir actualizaciones de seguridad hasta el {0} si está inscripto en el programa de actualizaciones extendidas de Microsoft (se revisa en Configuración > Windows Update).' -f $finEsu.ToString('dd/MM/yyyy')
            }
            else {
                $op  = 'Win10 22H2: el ESU de consumidor terminó el {0}: sin parches' -f $finEsu.ToString('dd-MM-yyyy')
                $cli = 'Windows 10 ya no recibe actualizaciones de seguridad de Microsoft (el programa extendido terminó el {0}).' -f $finEsu.ToString('dd/MM/yyyy')
            }
            $alerts.Add([PSCustomObject]@{ Id = 'ESU'; Nivel = 'alerta'; Texto = $op; Cliente = $cli })
        }
        elseif ($build -lt 19045) {
            [string] $lbl = $display
            if ([string]::IsNullOrWhiteSpace($lbl)) { $lbl = 'build {0}' -f $build }
            $alerts.Add([PSCustomObject]@{
                    Id = 'SinEsu'; Nivel = 'alerta'
                    Texto = ('Win10 {0}: anterior a 22H2, sin ESU posible' -f $lbl)
                    Cliente = 'Esta versión de Windows 10 ya no recibe actualizaciones de seguridad y, tal como está, no puede sumarse al programa de actualizaciones extendidas de Microsoft.'
                })
        }
    }

    # PxHlpa64.sys: 3.1.16 o anterior + VBS = no arranca; 3.1.17+ no está afectado
    # (release health 24H2). Se compara M.m.b: un 3.1.16.x también es 3.1.16.
    [string] $px = [string] (Get-Win11FactValue $Facts 'PxHlpa64')
    if ($px -match '^\s*(\d+)\.(\d+)\.(\d+)') {
        [version] $pxv = [version]::new([int] $Matches[1], [int] $Matches[2], [int] $Matches[3])
        if ($pxv -le [version] '3.1.16') {
            $alerts.Add([PSCustomObject]@{
                    Id = 'PxHlpa64'; Nivel = 'alerta'; Cliente = ''
                    Texto = ('PxHlpa64.sys {0}: con VBS/HVCI no arranca: actualizar antes de pasar de versión o prender HVCI' -f $px.Trim())
                })
        }
    }

    # #132 CPPC: sólo Ryzen + Win11. Falta el paquete o es < 7.0.3.5 -> verificar.
    # Jerga de operador: no va al papel.
    [string] $cppc = 'no aplica'
    if (Test-PctkRyzenWin11 -CpuName $cpuName -Build $build) {
        $cppc = [string] (Get-Win11FactValue $Facts 'AmdProcessorPackage')
        if ([string]::IsNullOrWhiteSpace($cppc) -or $cppc -eq 'no aplica') { $cppc = 'no verificable' }
        [string] $why = ''
        if ($cppc -eq 'no está') { $why = 'no está' }
        else {
            [version] $amdv = $null
            if ([version]::TryParse($cppc, [ref] $amdv) -and $amdv -lt [version] '7.0.3.5') { $why = ('versión {0} (< 7.0.3.5)' -f $cppc) }
        }
        if (-not [string]::IsNullOrEmpty($why)) {
            $alerts.Add([PSCustomObject]@{
                    Id = 'Cppc'; Nivel = 'verificar'; Cliente = ''
                    Texto = ('CPPC (Ryzen): AMD.Power.Processor.Settings {0}: instalar el chipset driver de AMD' -f $why)
                })
        }
    }

    return [PSCustomObject]@{
        Veredicto      = $veredicto
        Motivo         = $motivo
        WindowsVersion = $winVer
        Items          = [object[]] $items.ToArray()
        Alertas        = [object[]] $alerts.ToArray()
        Cppc           = $cppc
        PxHlpa64       = $px
        Facts          = $Facts
    }
}

function Get-Win11Readiness {
    <#
        Entrada del relevo: lee (Get-WindowsReadinessFacts, Telemetry.ps1) y evalúa.
        La llama Get-MachineProfile con lo que ya tiene (firmware, CPU, RAM
        instalada) y la usa el gate tests\win11-readiness-gate.ps1.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()] [string] $FirmwareType = '',
        [AllowEmptyString()] [string] $CpuName = '',
        [double] $RamGb = 0,
        [datetime] $Today = (Get-Date)
    )
    [hashtable] $readArgs = @{ CpuName = $CpuName; RamGb = $RamGb }
    if ($PSBoundParameters.ContainsKey('FirmwareType')) { $readArgs['FirmwareType'] = $FirmwareType }
    $facts = Get-WindowsReadinessFacts @readArgs
    return (Get-Win11ReadinessVerdict -Facts $facts -Today $Today)
}

function Get-Win11ReadinessAdvisories {
    # Líneas para el banner [HW] del relevo (operador: con jerga). El veredicto de
    # migración sólo en Win10; las alertas siempre.
    [CmdletBinding()]
    param([AllowNull()] [object] $Verdict)
    [System.Collections.Generic.List[string]] $out = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Verdict) { return [string[]] @() }
    if ([string] (Get-Win11FactValue $Verdict 'WindowsVersion') -eq 'Windows 10') {
        [string] $line = 'Win11: {0}' -f [string] $Verdict.Veredicto
        if (-not [string]::IsNullOrWhiteSpace([string] $Verdict.Motivo)) { $line = '{0} - {1}' -f $line, [string] $Verdict.Motivo }
        $out.Add($line)
    }
    foreach ($a in @(Get-Win11FactValue $Verdict 'Alertas')) {
        if ($null -ne $a -and -not [string]::IsNullOrWhiteSpace([string] $a.Texto)) { $out.Add([string] $a.Texto) }
    }
    return [string[]] $out.ToArray()
}

function Get-Win11ReadinessClientRows {
    <#
        Filas (Label, Value) para el papel del cliente: sin jerga y sin prometer
        nada; dice qué tiene el equipo y qué se puede hacer. CPPC y PxHlpa64 son
        del operador y no aparecen acá.
    #>
    [CmdletBinding()]
    param([AllowNull()] [object] $Verdict)
    [System.Collections.Generic.List[object]] $rows = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Verdict) { return [object[]] @() }
    [string] $winVer = [string] (Get-Win11FactValue $Verdict 'WindowsVersion')
    $facts = Get-Win11FactValue $Verdict 'Facts'
    if ([string]::IsNullOrWhiteSpace($winVer) -or $null -eq $facts) { return [object[]] @() }

    # En Win11 ProductName dice "Windows 10 ...": la versión sale del build.
    [string] $product = ([string] (Get-Win11FactValue $facts 'ProductName')).Trim()
    if ($winVer -eq 'Windows 11') { $product = $product -replace '^Windows 10\b', 'Windows 11' }
    if ([string]::IsNullOrWhiteSpace($product)) { $product = $winVer }
    [string] $display = ([string] (Get-Win11FactValue $facts 'DisplayVersion')).Trim()
    [string] $winVal = $product
    if (-not [string]::IsNullOrWhiteSpace($display)) { $winVal = '{0}, versión {1}' -f $product, $display }
    $rows.Add([PSCustomObject]@{ Label = 'Windows'; Value = $winVal })

    foreach ($a in @(Get-Win11FactValue $Verdict 'Alertas')) {
        if ($null -ne $a -and -not [string]::IsNullOrWhiteSpace([string] $a.Cliente)) {
            $rows.Add([PSCustomObject]@{ Label = 'Actualizaciones'; Value = [string] $a.Cliente })
        }
    }

    if ($winVer -eq 'Windows 10') {
        [string] $txt = 'No se pudo confirmar en esta revisión si el equipo puede pasar a Windows 11.'
        switch ([string] $Verdict.Veredicto) {
            'apto' { $txt = 'El equipo cumple los requisitos de Microsoft para pasar a Windows 11.' }
            'apto con BIOS' { $txt = 'El equipo puede pasar a Windows 11 después de activar opciones de seguridad en la configuración de la placa (BIOS).' }
            'no apto' {
                [hashtable] $llano = @{
                    CPU      = 'procesador anterior a los compatibles'
                    RAM      = 'menos de 4 GB de memoria'
                    Disco    = 'disco de menos de 64 GB'
                    Firmware = 'la placa arranca en un modo antiguo (Legacy)'
                    TPM      = 'chip de seguridad (TPM) de una versión anterior'
                }
                [string[]] $why = @(@(Get-Win11FactValue $Verdict 'Items') | Where-Object { $null -ne $_ -and [string] $_.Estado -eq 'no' -and $llano.ContainsKey([string] $_.Id) } | ForEach-Object { $llano[[string] $_.Id] })
                $txt = 'El equipo no cumple los requisitos de Microsoft para Windows 11.'
                if ($why.Count -gt 0) { $txt = 'El equipo no cumple los requisitos de Microsoft para Windows 11 ({0}).' -f ($why -join ', ') }
            }
        }
        $rows.Add([PSCustomObject]@{ Label = 'Windows 11'; Value = $txt })
    }
    return [object[]] $rows.ToArray()
}
