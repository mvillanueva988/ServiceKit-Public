Set-StrictMode -Version Latest

# #160 T1: el "sobre" de datos de un service (datos.json). Lo arma el [L], viaja
# adentro del ZIP y el CRM lo lee. Los nombres de las claves son contrato con el
# CRM: no renombrar. Lo que falta va null o no va; nunca 0 ni texto inventado.
# Nada de aca puede trabar el cierre de un service.

$script:DatosMaxAcciones = 800
$script:DatosMaxResumen  = 200

# Carpeta de usuario en una ruta. Es la misma regla que repite el CRM: un apostrofo
# es del nombre solo si le sigue una letra (O'Brien); si no, cierra una comilla. El
# (?<!...) del principio evita recorrer una tira larga de barras desde cada barra.
$script:DatosRutaUsuario = '(?i)((?<![\\/])[\\/]+users[\\/]+)(?!\*\*\*)(?:[^\\/"''<>|:*?\x00-\x1F]|''(?=\p{L}))+'

function Protect-DatosRutas {
    <#
    .SYNOPSIS
        C:\Users\<nombre> -> C:\Users\***, en cualquier unidad y con \, \\ o /.
    .PARAMETER EsJson
        El texto es JSON: se tapa cadena por cadena, ya sin escapes (ConvertTo-Json
        de 5.1 escribe el apostrofo como \u0027), y solo se reescribe la que cambia.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter()] [switch] $EsJson
    )

    if ($Text.IndexOf('users', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $Text }
    if (-not $EsJson) { return [regex]::Replace($Text, $script:DatosRutaUsuario, '$1***') }

    $out = New-Object System.Text.StringBuilder
    [int] $last = 0
    foreach ($m in [regex]::Matches($Text, '"(?>[^"\\]+|\\.)*"')) {
        if ($m.Value.IndexOf('users', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        [string] $value = [string] (ConvertFrom-Json -InputObject ('{"v":' + $m.Value + '}')).v
        [string] $masked = [regex]::Replace($value, $script:DatosRutaUsuario, '$1***')
        if ($masked -ceq $value) { continue }
        $null = $out.Append($Text, $last, $m.Index - $last)
        $null = $out.Append([string] (ConvertTo-Json -InputObject $masked -Compress))
        $last = $m.Index + $m.Length
    }
    $null = $out.Append($Text, $last, $Text.Length - $last)
    return $out.ToString()
}

function Get-PctkToolkitVersion {
    <#
    .SYNOPSIS
        El contenido de VERSION; '' si no se puede leer.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    try {
        return ([string] (Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'VERSION') -Raw -ErrorAction Stop)).Trim()
    } catch { return '' }
}

function Get-DatosDia {
    <#
    .SYNOPSIS
        El dia local (yyyy-MM-dd) de un snapshot: su Timestamp, o la fecha del archivo.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [object] $Snapshot,
        [Parameter(Mandatory)] [string] $Path
    )

    [string] $stamp = [string] (_BatteryProp -Instance $Snapshot -Name 'Timestamp')
    if ($stamp -match '^\d{4}-\d{2}-\d{2}') { return $Matches[0] }
    return (Get-Item -LiteralPath $Path).LastWriteTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-DatosHistorial {
    <#
    .SYNOPSIS
        Lo hecho desde un dia (entero) segun el audit: las acciones (las ultimas 800)
        y el ultimo asiento de una receta aplicada. Abre solo los archivos de esos
        dias; una linea rota se saltea.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $AuditDir,
        [Parameter()] [string] $Desde = ''
    )

    [System.Collections.Generic.Queue[object]] $acciones = New-Object 'System.Collections.Generic.Queue[object]'
    $receta = $null

    if (-not [string]::IsNullOrEmpty($Desde) -and (Test-Path -LiteralPath $AuditDir -PathType Container)) {
        [object[]] $files = @(
            Get-ChildItem -LiteralPath $AuditDir -Filter '*.jsonl' -File |
                Where-Object { $_.BaseName -match '^\d{4}-\d{2}-\d{2}$' -and $_.BaseName -ge $Desde } |
                Sort-Object Name
        )
        foreach ($f in $files) {
            foreach ($line in [System.IO.File]::ReadAllLines($f.FullName)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $e = $null
                try { $e = ConvertFrom-Json -InputObject $line } catch { continue }
                [string] $action = [string] (_BatteryProp -Instance $e -Name 'Action')
                if ($action -eq '' -or $action -eq 'Service.Close') { continue }

                if ($action -like 'Profile.Apply.*' -and
                    $null -ne (_BatteryProp -Instance (_BatteryProp -Instance $e -Name 'Details') -Name 'UseCase')) {
                    $receta = $e
                }

                [string] $resumen = Protect-DatosRutas -Text ([string] (_BatteryProp -Instance $e -Name 'Summary'))
                if ($resumen.Length -gt $script:DatosMaxResumen) { $resumen = $resumen.Substring(0, $script:DatosMaxResumen) }
                $acciones.Enqueue([ordered]@{
                    cuando  = [string] (_BatteryProp -Instance $e -Name 'Timestamp')
                    accion  = $action
                    estado  = [string] (_BatteryProp -Instance $e -Name 'Status')
                    resumen = $resumen
                })
                if ($acciones.Count -gt $script:DatosMaxAcciones) { $null = $acciones.Dequeue() }
            }
        }
    }

    return [PSCustomObject]@{ Acciones = [object[]] $acciones.ToArray(); Receta = $receta }
}

function ConvertTo-DatosReceta {
    <#
    .SYNOPSIS
        Del asiento Profile.Apply.* salen la receta, el nivel y lo que se salteo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Asiento
    )

    $det = _BatteryProp -Instance $Asiento -Name 'Details'
    $salteos = New-Object System.Collections.Generic.List[object]

    foreach ($svc in @(_BatteryProp -Instance (_BatteryProp -Instance $det -Name 'Debloat') -Name 'SkippedNames')) {
        if ([string]::IsNullOrWhiteSpace([string] $svc)) { continue }
        $salteos.Add([ordered]@{ paso = ('Debloat.{0}' -f $svc); motivo = 'el servicio no existe en este equipo' })
    }

    $perf = _BatteryProp -Instance $det -Name 'Performance'
    if ($null -ne $perf) {
        foreach ($p in @($perf.PSObject.Properties)) {
            $skipped = _BatteryProp -Instance $p.Value -Name 'Skipped'
            if ($skipped -is [bool] -and $skipped) {
                $salteos.Add([ordered]@{ paso = ('Performance.{0}' -f $p.Name); motivo = [string] (_BatteryProp -Instance $p.Value -Name 'Reason') })
            }
        }
    }

    if ([string] (_BatteryProp -Instance (_BatteryProp -Instance $det -Name 'Privacy') -Name 'Path') -eq 'skipped') {
        $salteos.Add([ordered]@{ paso = 'Privacy'; motivo = 'la receta no declara privacidad' })
    }

    $gaming = _BatteryProp -Instance $det -Name 'GamingTweaks'
    if ($null -ne $gaming) {
        foreach ($p in @($gaming.PSObject.Properties)) {
            $skipped = _BatteryProp -Instance $p.Value -Name 'Skipped'
            if (-not ($skipped -is [bool] -and $skipped)) { continue }
            [string] $motivo = [string] (_BatteryProp -Instance $p.Value -Name 'Detail')
            # Lo que la receta no pedia no es un salteo.
            if ($motivo -match '^(no tocar|sin paths|sin entradas|via core privacy|ausente)') { continue }
            $salteos.Add([ordered]@{ paso = ('GamingTweaks.{0}' -f $p.Name); motivo = $motivo })
        }
    }

    [bool] $named = ([string] (_BatteryProp -Instance $Asiento -Name 'Action')) -eq 'Profile.Apply.Named'
    return [ordered]@{
        nombre  = [string] (_BatteryProp -Instance $det -Name $(if ($named) { 'Name' } else { 'UseCase' }))
        nivel   = [string] (_BatteryProp -Instance $det -Name 'Tier')
        origen  = $(if ($named) { 'nombrada' } else { 'auto' })
        salteos = [object[]] $salteos.ToArray()
    }
}

function ConvertTo-DatosPerfil {
    <#
    .SYNOPSIS
        Lo del perfil de la maquina que viaja al CRM; $null sin perfil. El veredicto
        de Win11 va como esta, sin los Facts.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [object] $MachineProfile
    )

    if ($null -eq $MachineProfile) { return $null }

    [double] $vramMb = [double] (_BatteryProp -Instance $MachineProfile -Name 'DGpuVramMb')
    [int] $ramMhz = [int] (_BatteryProp -Instance $MachineProfile -Name 'RamConfiguredMhz')
    [string] $tier = [string] (_BatteryProp -Instance $MachineProfile -Name 'Tier')
    [string] $hags = [string] (_BatteryProp -Instance $MachineProfile -Name 'Hags')
    [object[]] $avisos = @(@(_BatteryProp -Instance $MachineProfile -Name 'Advisories') |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string] $_) } |
        ForEach-Object { [string] $_ })

    $win11 = $null
    $verdict = _BatteryProp -Instance $MachineProfile -Name 'Win11Readiness'
    if ($null -ne $verdict) {
        $win11 = [ordered]@{}
        foreach ($p in @($verdict.PSObject.Properties)) {
            if ($p.Name -eq 'Facts') { continue }
            if ($p.Value -is [System.Array]) {
                [object[]] $items = @($p.Value)
                $win11[$p.Name] = $items
            } else {
                $win11[$p.Name] = $p.Value
            }
        }
    }

    return [ordered]@{
        tier         = $(if ($tier -ne '') { $tier } else { $null })
        vram_gb      = $(if ($vramMb -gt 0) { [math]::Round($vramMb / 1024, 1) } else { $null })
        ram_mhz_real = $(if ($ramMhz -gt 0) { $ramMhz } else { $null })
        hags         = $(if ($hags -ne '' -and $hags -ne 'Unknown') { $hags } else { $null })
        avisos       = $avisos
        win11        = $win11
    }
}

function New-DatosService {
    <#
    .SYNOPSIS
        Arma el sobre del service que se esta cerrando (sin tapar ni escribir).
    .PARAMETER Compare
        El resultado de Compare-Snapshot que el cierre ya calculo, o $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $OutputRoot,
        [Parameter()] [object] $MachineProfile,
        [Parameter()] [object] $Compare
    )

    # El mismo par que la comparacion. Un POST anterior al PRE no es de este service.
    $pair = $null
    try { $pair = Get-SnapshotPair } catch { Write-PctkWarn ('  [!] No pude leer los snapshots: {0}' -f $_.Exception.Message) }
    $pre = $null
    $post = $null
    [string] $dia = ''
    if ($null -ne $pair) {
        $pre = $pair.Pre
        if (-not $pair.PostAnterior) { $post = $pair.Post }
        if ($null -ne $pre) { $dia = Get-DatosDia -Snapshot $pre -Path $pair.PrePath }
        elseif ($null -ne $post) { $dia = Get-DatosDia -Snapshot $post -Path $pair.PostPath }
    }

    [string] $boardUuid = ''
    [string] $machineGuid = ''
    [string] $hostName = ''
    foreach ($snap in @($post, $pre)) {
        if ($null -eq $snap) { continue }
        # Uso de programas: se queda en el ZIP.
        $snap.PSObject.Properties.Remove('TopProcesses')
        $snap.PSObject.Properties.Remove('Steam')
        $ids = _BatteryProp -Instance $snap -Name 'MachineIds'
        if ($boardUuid -eq '')   { $boardUuid   = [string] (_BatteryProp -Instance $ids -Name 'BoardUuid') }
        if ($machineGuid -eq '') { $machineGuid = [string] (_BatteryProp -Instance $ids -Name 'MachineGuid') }
        if ($hostName -eq '')    { $hostName    = [string] (_BatteryProp -Instance $snap -Name 'ComputerName') }
    }
    # Sin snapshot que los traiga (o con uno de antes): se leen ahora.
    if ($boardUuid -eq '' -and $machineGuid -eq '') {
        $live = Get-PctkMachineIds
        $boardUuid = $live.BoardUuid
        $machineGuid = $live.MachineGuid
    }
    if ($hostName -eq '') { $hostName = [string] $env:COMPUTERNAME }

    $historial = Get-DatosHistorial -AuditDir (Join-Path $OutputRoot 'audit') -Desde $dia
    $receta = $null
    if ($null -ne $historial.Receta) { $receta = ConvertTo-DatosReceta -Asiento $historial.Receta }

    return [ordered]@{
        esquema  = 2
        pctk     = Get-PctkToolkitVersion
        equipo   = [ordered]@{ board_uuid = $boardUuid; machine_guid = $machineGuid; hostname = $hostName }
        pre      = $pre
        post     = $post
        compare  = $(if ($null -ne $post -and $null -ne $pre) { $Compare } else { $null })
        perfil   = ConvertTo-DatosPerfil -MachineProfile $MachineProfile
        receta   = $receta
        acciones = [object[]] $historial.Acciones
    }
}

function Save-DatosService {
    <#
    .SYNOPSIS
        Escribe output\state\datos.json (UTF-8 sin BOM) con las rutas de usuario
        tapadas. Devuelve la ruta, o '' si no se pudo. NUNCA tira.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $OutputRoot,
        [Parameter()] [object] $MachineProfile,
        [Parameter()] [object] $Compare
    )

    try {
        [string] $stateDir = Join-Path $OutputRoot 'state'
        [string] $path = Join-Path $stateDir 'datos.json'
        # El de un cierre anterior no puede viajar como si fuera de este.
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }

        $sobre = New-DatosService -OutputRoot $OutputRoot -MachineProfile $MachineProfile -Compare $Compare
        [string] $json = ConvertTo-Json -InputObject $sobre -Depth 20 -Compress
        $json = Protect-DatosRutas -Text $json -EsJson

        if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) {
            $null = New-Item -ItemType Directory -Path $stateDir -Force -ErrorAction Stop
        }
        [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding $false))
        return $path
    } catch {
        Write-PctkWarn ('  [!] No pude armar los datos del service; el paquete sale igual, sin ellos. ({0})' -f $_.Exception.Message)
        return ''
    }
}
