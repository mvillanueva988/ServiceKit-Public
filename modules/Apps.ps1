Set-StrictMode -Version Latest

# ─── Get-InstalledWin32Apps ───────────────────────────────────────────────────
function Get-InstalledWin32Apps {
    <#
    .SYNOPSIS
        Lee los tres hives del registro donde Windows registra apps instaladas.
        Equivalente a lo que muestra Panel de Control > Desinstalar un programa.
        Retorna array ordenado por nombre, deduplicado, sin componentes del sistema.
    #>
    [CmdletBinding()]
    param(
        [string] $Filter = '',
        # #77: por default los componentes del sistema (SystemComponent=1) NO se listan.
        # Con el switch aparecen, marcados con IsSystemComponent=$true.
        [switch] $IncludeSystemComponents
    )

    # Cada raiz = hive + subclave Uninstall.
    [object[]] $regRoots = @(if ([Environment]::Is64BitOperatingSystem) {
        @(
            ,@('LocalMachine', 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
            ,@('LocalMachine', 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
            ,@('CurrentUser',  'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        )
    } else {
        # En x86 puro WOW6432Node no existe como clave separada — evitar duplicados
        @(
            ,@('LocalMachine', 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
            ,@('CurrentUser',  'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        )
    })
    [string[]] $valueNames = @('DisplayName', 'SystemComponent', 'ParentKeyName', 'DisplayVersion',
                               'Publisher', 'UninstallString', 'QuietUninstallString', 'EstimatedSize')

    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    # #52: cada subclave se lee por .NET (RegistryKey.GetValue), NO con un
    # Get-ItemProperty comodin. Un REG_DWORD con mas de 4 bytes (lo deja algun
    # instalador) hace que el provider de registro de PS 5.1 tire InvalidCastException
    # TERMINANTE, por encima de -ErrorAction SilentlyContinue: cortaba la rama entera y
    # el error que quedaba en el job tumbaba el handler. .NET devuelve ese valor como
    # Int64/byte[] sin tirar, asi que la app no se pierde. Todo inline: este cuerpo se
    # embebe en el job (Start-Win32AppsJob) y un helper propio no viajaria (#24).
    foreach ($rr in $regRoots) {
        $baseKey = $null
        $rootKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                [Microsoft.Win32.RegistryHive] $rr[0], [Microsoft.Win32.RegistryView]::Default)
            $rootKey = $baseKey.OpenSubKey($rr[1])
        } catch { $rootKey = $null }
        if ($null -eq $rootKey) {
            if ($null -ne $baseKey) { $baseKey.Close() }
            continue   # la rama no existe (o no se puede abrir): igual que el provider, sin items
        }

        [string[]] $subNames = @()
        try { $subNames = @($rootKey.GetSubKeyNames()) } catch { $subNames = @() }

        foreach ($subName in $subNames) {
            # Clave ilegible (ACL): se saltea, como hacia el provider con SilentlyContinue.
            $subKey = $null
            try { $subKey = $rootKey.OpenSubKey($subName) } catch { $subKey = $null }
            if ($null -eq $subKey) { continue }

            $props = [ordered]@{}
            try {
                foreach ($vn in $valueNames) {
                    $v = $null
                    try { $v = $subKey.GetValue($vn) } catch { $v = $null }
                    if ($null -eq $v) { continue }   # ausente: igual que antes, la propiedad no existe
                    # Espejo del provider de PS: un DWORD/QWORD negativo llega sin signo
                    # (0xFFFFFFFF = 4294967295, no -1). Asi EstimatedSize da lo mismo que antes.
                    if ($v -is [int] -and $v -lt 0) {
                        $v = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int] $v), 0)
                    } elseif ($v -is [long] -and $v -lt 0) {
                        $v = [BitConverter]::ToUInt64([BitConverter]::GetBytes([long] $v), 0)
                    }
                    $props[$vn] = $v
                }
            } finally { $subKey.Close() }
            $item = [PSCustomObject] $props


            # Acceso seguro a propiedades opcionales del registro (StrictMode-safe)
            $pDN  = $item.PSObject.Properties['DisplayName']
            $pSC  = $item.PSObject.Properties['SystemComponent']
            $pPKN = $item.PSObject.Properties['ParentKeyName']

            # Excluir: sin nombre, componentes del sistema, sub-entradas de padre visible
            if ($null -eq $pDN  -or [string]::IsNullOrWhiteSpace($pDN.Value))             { continue }
            [bool] $isSysComp = ($null -ne $pSC -and $pSC.Value -eq 1)
            if ($isSysComp -and -not $IncludeSystemComponents)                            { continue }
            if ($null -ne $pPKN -and -not [string]::IsNullOrWhiteSpace($pPKN.Value))      { continue }
            if (-not $seen.Add(([string] $pDN.Value).Trim()))                              { continue }  # dedup

            $pDV  = $item.PSObject.Properties['DisplayVersion']
            $pPub = $item.PSObject.Properties['Publisher']
            $pUS  = $item.PSObject.Properties['UninstallString']
            $pQUS = $item.PSObject.Properties['QuietUninstallString']
            $pES  = $item.PSObject.Properties['EstimatedSize']

            # EstimatedSize es DWORD por convencion, pero el registro NO lo garantiza:
            # un instalador puede dejar REG_SZ, REG_BINARY o REG_MULTI_SZ ahi. Con
            # REG_BINARY/REG_MULTI_SZ la division tira ("no contiene op_Division") y con
            # un REG_SZ no numerico tira al convertir a Double -> el job entero muere y
            # el listado vuelve vacio. Se parsea a double explicito: lo que no parsea
            # queda en $null, que es exactamente lo que ya significaba "sin dato".
            [object] $sizeMB = $null
            if ($null -ne $pES -and $null -ne $pES.Value) {
                [double] $kb = 0
                if ([double]::TryParse([string] $pES.Value, [ref] $kb) -and $kb -gt 0) {
                    $sizeMB = [math]::Round($kb / 1024.0, 0)
                }
            }

            $list.Add([PSCustomObject]@{
                Name                 = [string] (([string] $pDN.Value).Trim())
                Version              = if ($null -ne $pDV)  { [string] $pDV.Value  } else { '' }
                Publisher            = if ($null -ne $pPub) { [string] $pPub.Value } else { '' }
                UninstallString      = if ($null -ne $pUS)  { [string] $pUS.Value  } else { '' }
                QuietUninstallString = if ($null -ne $pQUS) { [string] $pQUS.Value } else { '' }
                SizeMB               = $sizeMB
                IsSystemComponent    = $isSysComp
            })
        }
        $rootKey.Close()
        $baseKey.Close()
    }

    [PSCustomObject[]] $sorted = @($list | Sort-Object Name)

    if (-not [string]::IsNullOrWhiteSpace($Filter)) {
        try {
            $sorted = @($sorted | Where-Object { $_.Name -match $Filter -or $_.Publisher -match $Filter })
        }
        catch {
            # Regex inválido — caer a comparación literal
            $sorted = @($sorted | Where-Object { $_.Name -like "*$Filter*" -or $_.Publisher -like "*$Filter*" })
        }
    }

    return $sorted
}

# ─── Get-InstalledUwpApps ─────────────────────────────────────────────────────
function Get-InstalledUwpApps {
    <#
    .SYNOPSIS
        Lista paquetes AppX del usuario actual. Excluye resource packages, bundles
        y paquetes marcados NonRemovable. Incluye apps de Microsoft (Xbox, Cortana,
        etc.) para que el usuario pueda elegir qué eliminar.
        Los flags IsMicrosoft permiten colorear en la UI.
    #>
    [CmdletBinding()]
    param(
        [string] $Filter = ''
    )

    [PSCustomObject[]] $apps = @(
        Get-AppxPackage -ErrorAction SilentlyContinue |
            Where-Object {
                -not $_.IsResourcePackage -and
                -not $_.IsBundle -and
                $_.NonRemovable -ne $true
            } |
            ForEach-Object {
                # Construir nombre legible: quitar prefijo "Publisher." y separar CamelCase
                [string] $display = $_.Name -replace '^[A-Za-z0-9]+\.', ''
                $display = [regex]::Replace($display, '([a-z])([A-Z])', '$1 $2')
                if ([string]::IsNullOrWhiteSpace($display)) { $display = $_.Name }
                # Evitar cortes de layout por caracteres de control en consola
                $display = ($display -replace '[\r\n\t]', ' ')
                $display = [regex]::Replace($display, '\s{2,}', ' ').Trim()

                [PSCustomObject]@{
                    Name            = [string] $_.Name
                    DisplayName     = $display
                    PackageFullName = [string] $_.PackageFullName
                    Publisher       = [string] $_.Publisher
                    Version         = [string] $_.Version.ToString()
                    IsMicrosoft     = ($_.Publisher -match 'CN=Microsoft Corporation' -or
                                       $_.Publisher -match 'CN=Microsoft Windows')
                }
            } |
            Sort-Object IsMicrosoft, DisplayName   # terceros primero
    )

    if (-not [string]::IsNullOrWhiteSpace($Filter)) {
        try {
            $apps = @($apps | Where-Object { $_.DisplayName -match $Filter -or $_.Name -match $Filter })
        }
        catch {
            $apps = @($apps | Where-Object { $_.DisplayName -like "*$Filter*" -or $_.Name -like "*$Filter*" })
        }
    }

    return $apps
}

# ─── Invoke-Win32Uninstall ────────────────────────────────────────────────────
function Invoke-Win32Uninstall {
    <#
    .SYNOPSIS
        Desinstala una app Win32 usando el método más silencioso disponible.
        Prioridad: QuietUninstallString > MSI /qn > UninstallString (abre UI).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $App,

        # Mismo vocabulario que ProfileEngine (-Unattended): sin operador presente.
        [switch] $Unattended
    )

    [PSCustomObject] $preview = Get-Win32UninstallPreview -App $App
    if (-not $preview.Success) {
        return [PSCustomObject]@{
            Success  = $false
            Method   = $preview.Method
            App      = $App.Name
            Error    = $preview.Error
            ExitCode = $null
        }
    }

    # ── Prioridad 1: QuietUninstallString ────────────────────────────────────
    if (-not [string]::IsNullOrWhiteSpace($App.QuietUninstallString)) {
        return _Invoke-UninstallCommand -CmdStr $App.QuietUninstallString -Method 'Quiet' -AppName $App.Name
    }

    # ── Prioridad 2: MSI — extraer GUID y lanzar /X silencioso ───────────────
    if ($App.UninstallString -match 'MsiExec\.exe\s+/[IXx]\{([^}]+)\}') {
        [string] $guid = $Matches[1]
        try {
            $proc = Start-Process -FilePath 'msiexec.exe' `
                                  -ArgumentList "/X{$guid} /qn /norestart" `
                                  -Wait -PassThru -NoNewWindow
            [string] $msiOutcome = Get-UninstallOutcome -ExitCode ([int] $proc.ExitCode)
            return [PSCustomObject]@{
                Success        = ($msiOutcome -ne 'fail')
                Method         = 'MSI'
                App            = $App.Name
                ExitCode       = $proc.ExitCode
                Error          = ''
                Outcome        = $msiOutcome
                RebootRequired = ($msiOutcome -eq 'ok-reinicio')
            }
        }
        catch {
            return [PSCustomObject]@{ Success = $false; Method = 'MSI'; App = $App.Name; Command = ''; ExitCode = $null; Error = $_.Exception.Message }
        }
    }

    # ── Prioridad 3: UninstallString directo (puede abrir UI, sin timeout) ───
    # #77: desatendido NO lo lanza (nadie va a cerrar la UI): queda "requiere
    # desinstalacion manual". Interactivo: el handler avisa antes de llamar aca.
    if (-not [string]::IsNullOrWhiteSpace($App.UninstallString)) {
        if ($Unattended) {
            return [PSCustomObject]@{
                Success        = $false
                Method         = 'Manual'
                App            = $App.Name
                Command        = $App.UninstallString
                ExitCode       = $null
                Error          = 'Requiere desinstalacion manual (el desinstalador abre una UI y esta corrida es desatendida)'
                Outcome        = 'manual'
                RebootRequired = $false
                ManualRequired = $true
            }
        }
        return _Invoke-UninstallCommand -CmdStr $App.UninstallString -Method 'Interactive' -AppName $App.Name
    }

    return [PSCustomObject]@{ Success = $false; Method = 'None'; App = $App.Name; Command = ''; ExitCode = $null; Error = 'Sin UninstallString en el registro' }
}

# ─── Get-UninstallOutcome ─────────────────────────────────────────────────────
function Get-UninstallOutcome {
    <#
    .SYNOPSIS
        Clasifica el exit code de un desinstalador: 'ok' (0, 1605 = ya no estaba),
        'ok-reinicio' (3010 / 1641 = exito, hace falta reiniciar) o 'fail'.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [int] $ExitCode)

    if ($ExitCode -eq 3010 -or $ExitCode -eq 1641) { return 'ok-reinicio' }
    if ($ExitCode -eq 0    -or $ExitCode -eq 1605) { return 'ok' }
    return 'fail'
}

# ─── Invoke-UwpUninstall ─────────────────────────────────────────────────────
function Invoke-UwpUninstall {
    <#
    .SYNOPSIS
        Desinstala un paquete UWP del usuario actual via Remove-AppxPackage.
        No afecta otros usuarios (-AllUsers no se usa). Return shape igual a
        Invoke-Win32Uninstall para loop uniforme en el caller.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $App
    )

    $pfnProp = $App.PSObject.Properties['PackageFullName']
    $dnProp  = $App.PSObject.Properties['DisplayName']
    $nProp   = $App.PSObject.Properties['Name']
    [string] $pfn         = if ($null -ne $pfnProp) { [string] $pfnProp.Value } else { '' }
    [string] $displayName = if ($null -ne $dnProp -and -not [string]::IsNullOrWhiteSpace([string] $dnProp.Value)) {
                                [string] $dnProp.Value
                            } elseif ($null -ne $nProp) {
                                [string] $nProp.Value
                            } else { '' }

    if ([string]::IsNullOrWhiteSpace($pfn)) {
        return [PSCustomObject]@{
            Success  = $false
            Method   = 'UWP'
            App      = $displayName
            ExitCode = $null
            Error    = 'PackageFullName ausente en el objeto app'
        }
    }

    # #83: el deployment de AppX dibuja su propio bloque de progreso y queda pintado
    # encima del menu al volver. LOCAL a esta funcion (auto-revierte al return): con
    # $global:/$script: se apagaria el progreso del resto del toolkit.
    $ProgressPreference = 'SilentlyContinue'
    try {
        Remove-AppxPackage -Package $pfn -ErrorAction Stop
        return [PSCustomObject]@{
            Success  = $true
            Method   = 'UWP'
            App      = $displayName
            ExitCode = $null
            Error    = ''
        }
    }
    catch {
        return [PSCustomObject]@{
            Success  = $false
            Method   = 'UWP'
            App      = $displayName
            ExitCode = $null
            Error    = $_.Exception.Message
        }
    }
}

function Get-Win32UninstallPreview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $App
    )

    if (-not [string]::IsNullOrWhiteSpace($App.QuietUninstallString)) {
        $parsedQuiet = _Parse-UninstallCommand -CmdStr $App.QuietUninstallString
        return [PSCustomObject]@{
            Success          = $parsedQuiet.Success
            Method           = 'Quiet'
            MethodLabel      = 'Silencioso (QuietUninstallString)'
            Executable       = $parsedQuiet.Executable
            ResolvedPath     = $parsedQuiet.ResolvedPath
            Arguments        = $parsedQuiet.Arguments
            CommandLine      = $parsedQuiet.CommandLine
            ExecutableExists = $parsedQuiet.ExecutableExists
            Error            = $parsedQuiet.Error
        }
    }

    if ($App.UninstallString -match 'MsiExec\.exe\s+/[IXx]\{([^}]+)\}') {
        [string] $guid = $Matches[1]
        [string] $msiPath = _Resolve-ExecutablePath -Executable 'msiexec.exe'
        [string] $msiArgs = "/X{$guid} /qn /norestart"
        return [PSCustomObject]@{
            Success          = (-not [string]::IsNullOrWhiteSpace($msiPath))
            Method           = 'MSI'
            MethodLabel      = 'MSI silencioso (/qn /norestart)'
            Executable       = 'msiexec.exe'
            ResolvedPath     = $msiPath
            Arguments        = $msiArgs
            CommandLine      = ('msiexec.exe {0}' -f $msiArgs)
            ExecutableExists = (-not [string]::IsNullOrWhiteSpace($msiPath))
            Error            = if ([string]::IsNullOrWhiteSpace($msiPath)) { 'msiexec.exe no fue encontrado en el sistema.' } else { '' }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($App.UninstallString)) {
        $parsedInteractive = _Parse-UninstallCommand -CmdStr $App.UninstallString
        return [PSCustomObject]@{
            Success          = $parsedInteractive.Success
            Method           = 'Interactive'
            MethodLabel      = 'Interactivo - se abrira el desinstalador'
            Executable       = $parsedInteractive.Executable
            ResolvedPath     = $parsedInteractive.ResolvedPath
            Arguments        = $parsedInteractive.Arguments
            CommandLine      = $parsedInteractive.CommandLine
            ExecutableExists = $parsedInteractive.ExecutableExists
            Error            = $parsedInteractive.Error
        }
    }

    return [PSCustomObject]@{
        Success          = $false
        Method           = 'None'
        MethodLabel      = 'Sin metodo disponible'
        Executable       = ''
        ResolvedPath     = ''
        Arguments        = ''
        CommandLine      = ''
        ExecutableExists = $false
        Error            = 'Sin UninstallString en el registro'
    }
}

# ─── Get-UwpUninstallPreview ─────────────────────────────────────────────────
function Get-UwpUninstallPreview {
    <#
    .SYNOPSIS
        Devuelve el preview de desinstalacion UWP SIN ejecutar nada.
        Shape identico a Get-Win32UninstallPreview en campos clave (Success,
        Method, MethodLabel, CommandLine, Error) para loop uniforme en UI.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $App
    )

    $pfnProp = $App.PSObject.Properties['PackageFullName']
    [string] $pfn = if ($null -ne $pfnProp) { [string] $pfnProp.Value } else { '' }

    if ([string]::IsNullOrWhiteSpace($pfn)) {
        return [PSCustomObject]@{
            Success     = $false
            Method      = 'UWP'
            MethodLabel = 'UWP (Remove-AppxPackage)'
            CommandLine = ''
            Error       = 'PackageFullName ausente en el objeto app'
        }
    }

    return [PSCustomObject]@{
        Success     = $true
        Method      = 'UWP'
        MethodLabel = 'UWP (Remove-AppxPackage)'
        CommandLine = ('Remove-AppxPackage -Package {0}' -f $pfn)
        Error       = ''
    }
}

# Helper privado — parsea "exe args" y ejecuta
function _Invoke-UninstallCommand {
    [CmdletBinding()]
    param(
        [string] $CmdStr,
        [string] $Method,
        [string] $AppName
    )

    [PSCustomObject] $parsed = _Parse-UninstallCommand -CmdStr $CmdStr
    if (-not $parsed.Success) {
        return [PSCustomObject]@{ Success = $false; Method = $Method; App = $AppName; Command = $parsed.CommandLine; ExitCode = $null; Error = $parsed.Error }
    }

    try {
        $startParams = @{ FilePath = $parsed.ResolvedPath; Wait = $true; PassThru = $true }
        if ($parsed.Arguments)       { $startParams['ArgumentList'] = $parsed.Arguments }
        if ($Method -eq 'Quiet')     { $startParams['NoNewWindow']  = $true }

        $proc = Start-Process @startParams
        [string] $outcome = Get-UninstallOutcome -ExitCode ([int] $proc.ExitCode)
        return [PSCustomObject]@{
            Success        = ($outcome -ne 'fail')
            Method         = $Method
            App            = $AppName
            Command        = $parsed.CommandLine
            ExitCode       = $proc.ExitCode
            Error          = ''
            Outcome        = $outcome
            RebootRequired = ($outcome -eq 'ok-reinicio')
        }
    }
    catch {
        return [PSCustomObject]@{ Success = $false; Method = $Method; App = $AppName; Command = $parsed.CommandLine; ExitCode = $null; Error = $_.Exception.Message }
    }
}

function _Parse-UninstallCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $CmdStr
    )

    [string] $exe = ''
    [string] $cmdArgs = ''

    if ($CmdStr -match '^"([^"]+)"\s*(.*)$') {
        $exe = $Matches[1]
        $cmdArgs = $Matches[2].Trim()
    }
    elseif ($CmdStr -match '^(\S+)\s*(.*)$') {
        $exe = $Matches[1]
        $cmdArgs = $Matches[2].Trim()

        # #77: ruta SIN comillas con espacios ("C:\Program Files\X\unins000.exe /S").
        # Como Windows: prefijos cada vez mas largos (cortados en un espacio) hasta el
        # primero que exista como archivo; el resto son argumentos.
        [string] $firstTok = $exe
        [string] $trimmed  = $CmdStr.Trim()
        if ([System.IO.Path]::IsPathRooted($trimmed)) {
            [int[]] $cuts = @(
                [regex]::Matches($trimmed, '\s') | ForEach-Object { [int] $_.Index }
            ) + @([int] $trimmed.Length)
            foreach ($cut in $cuts) {
                [string] $prefix = $trimmed.Substring(0, $cut)
                foreach ($cand in @($prefix, ($prefix + '.exe'))) {
                    if (Test-Path -LiteralPath $cand -PathType Leaf -ErrorAction SilentlyContinue) {
                        $exe = $cand
                        $cmdArgs = $trimmed.Substring($cut).Trim()
                        break
                    }
                }
                if ($exe -ne $firstTok) { break }
            }
        }
    }
    else {
        return [PSCustomObject]@{
            Success          = $false
            Executable       = ''
            ResolvedPath     = ''
            Arguments        = ''
            CommandLine      = $CmdStr
            ExecutableExists = $false
            Error            = "No se pudo parsear: $CmdStr"
        }
    }

    [string] $resolvedPath = _Resolve-ExecutablePath -Executable $exe
    return [PSCustomObject]@{
        Success          = (-not [string]::IsNullOrWhiteSpace($resolvedPath))
        Executable       = $exe
        ResolvedPath     = $resolvedPath
        Arguments        = $cmdArgs
        CommandLine      = if ([string]::IsNullOrWhiteSpace($cmdArgs)) { $exe } else { ('{0} {1}' -f $exe, $cmdArgs) }
        ExecutableExists = (-not [string]::IsNullOrWhiteSpace($resolvedPath))
        Error            = if ([string]::IsNullOrWhiteSpace($resolvedPath)) { ('Ejecutable no encontrado: {0}' -f $exe) } else { '' }
    }
}

function _Resolve-ExecutablePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Executable
    )

    if ([string]::IsNullOrWhiteSpace($Executable)) {
        return ''
    }

    if (Test-Path -LiteralPath $Executable -ErrorAction SilentlyContinue) {
        return (Resolve-Path -LiteralPath $Executable -ErrorAction SilentlyContinue).Path
    }

    $command = Get-Command -Name $Executable -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) {
        return $command.Source
    }

    return ''
}

# ─── Start-Win32AppsJob ───────────────────────────────────────────────────────
function Start-Win32AppsJob {
    <#
    .SYNOPSIS
        Carga la lista completa de apps Win32 instaladas de forma asíncrona.
        -IncludeSystemComponents: incluye las entradas SystemComponent=1 (#77).
    #>
    [CmdletBinding()]
    param([switch] $IncludeSystemComponents)

    [string] $sysFlag = if ($IncludeSystemComponents) { ' -IncludeSystemComponents' } else { '' }

    [string] $fnBody = ${Function:Get-InstalledWin32Apps}.ToString()
    [scriptblock] $jobBlock = [scriptblock]::Create(@"
function Get-InstalledWin32Apps {
$fnBody
}
Get-InstalledWin32Apps$sysFlag
"@)
    return Invoke-AsyncToolkitJob -ScriptBlock $jobBlock -JobName 'Win32AppsLoad'
}

# ─── Start-UwpAppsJob ────────────────────────────────────────────────────────
function Start-UwpAppsJob {
    <#
    .SYNOPSIS
        Carga la lista completa de apps UWP instaladas de forma asíncrona.
    #>
    [CmdletBinding()]
    param()

    [string] $fnBody = ${Function:Get-InstalledUwpApps}.ToString()
    [scriptblock] $jobBlock = [scriptblock]::Create(@"
function Get-InstalledUwpApps {
$fnBody
}
Get-InstalledUwpApps
"@)
    return Invoke-AsyncToolkitJob -ScriptBlock $jobBlock -JobName 'UwpAppsLoad'
}
