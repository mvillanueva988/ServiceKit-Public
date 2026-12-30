#Requires -Version 5.1
<#
.SYNOPSIS
    #161: corre el instalador REAL (Launch.ps1) sobre instalaciones de prueba y verifica que
    actualizar no pierda datos del operador, ni siquiera si un paso falla o el proceso muere.

.DESCRIPTION
    Copia Launch.ps1 a una carpeta temporal cambiando solo $InstallPath y $GitHubRepo y lo corre
    en un powershell.exe hijo con %TEMP% propio. Invoke-RestMethod / Invoke-WebRequest se sombrean
    para servir un ZIP armado aca: nada sale a la red. Todo lo que se crea vive en
    %TEMP%\pctk161-<guid> y se borra al terminar.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\install-update.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\install-update.ps1 -Case A,G
#>
[CmdletBinding()]
param(
    [string[]] $Case = @('A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I'),
    # G: probar un k de cada GStep (1 = todos).
    [int] $GStep = 1,
    # Para mutaciones: probar otra copia del instalador.
    [string] $LaunchPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

[string] $repo = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($LaunchPath)) { $LaunchPath = Join-Path $repo 'Launch.ps1' }
# Con -File, "-Case A,G" llega como un solo string.
$Case = @($Case | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToUpperInvariant() })

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

[string] $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk161-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $script:Root
[int] $script:Seq = 0

# ─── Fixtures ────────────────────────────────────────────────────────────────
function Set-TextFile {
    param([string] $Path, [string] $Text)
    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [System.IO.File]::WriteAllText($Path, $Text)
}

function Get-StubMain {
    param([string] $Version)
    return "Add-Content -LiteralPath `$env:PCTK161_MARK -Value '$Version'"
}

# Datos del operador que NO pueden perderse.
$script:OperatorFiles = [ordered]@{
    'output\snapshots\s1.json'              = 'snapshot-1'
    'output\audit\a.jsonl'                  = 'audit-viejo'
    'output\state\crm.json'                 = 'llave-crm'
    'output\recovery\bitlocker.txt'         = 'clave-bitlocker-111111'
    'tools\bin\herramienta.exe'             = 'binario'
    'data\profiles\named\cliente-x.json'    = 'receta-x'
}

function New-Zip {
    param([string] $Path, [hashtable] $Entries)
    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $Entries.Keys) {
            $w = New-Object System.IO.StreamWriter($zip.CreateEntry($name).Open())
            try { $w.Write([string] $Entries[$name]) } finally { $w.Dispose() }
        }
    } finally { $zip.Dispose() }
}

function Get-NewEntries {
    return @{
        'main.ps1'                                 = (Get-StubMain 'NUEVA')
        'modules/nuevo.ps1'                        = 'nuevo'
        'tools/manifest.json'                      = '{}'
        'data/profiles/named/README.md'            = 'readme-nuevo'
        'data/profiles/named/_sample.json'         = 'sample-nuevo'
        'data/profiles/named/gaming-template.json' = 'template-nuevo'
    }
}

# Carpeta de escenario: instalacion, %TEMP% propio, ZIP a servir y arnes.
function New-Scenario {
    param([string] $Zip = 'good')
    $script:Seq++
    $dir = Join-Path $script:Root ('s{0}' -f $script:Seq)
    $s = @{
        Dir = $dir
        Install = Join-Path $dir 'PCTk'
        Tmp = Join-Path $dir 'tmp'
        Mark = Join-Path $dir 'mark.txt'
        Calls = Join-Path $dir 'calls.txt'
        Zip = Join-Path $dir 'release.zip'
        Launch = Join-Path $dir 'launch.ps1'
        Harness = Join-Path $dir 'harness.ps1'
        Out = ''
    }
    $null = New-Item -ItemType Directory -Path $s.Tmp -Force

    switch ($Zip) {
        'good'   { New-Zip -Path $s.Zip -Entries (Get-NewEntries) }
        'nomain' { $e = Get-NewEntries; $e.Remove('main.ps1'); New-Zip -Path $s.Zip -Entries $e }
        'broken' { Set-TextFile $s.Zip 'esto no es un zip' }
    }

    $text = [System.IO.File]::ReadAllText($LaunchPath)
    foreach ($pair in @(@('InstallPath', $s.Install), @('GitHubRepo', 'prueba/repo'))) {
        $rx = "(?m)^\[string\] \`$$($pair[0])\s*=\s*'[^'\r\n]*'"
        if ([regex]::Matches($text, $rx).Count -ne 1) { throw ('No se encontro la constante {0} en Launch.ps1' -f $pair[0]) }
        $text = [regex]::Replace($text, $rx, ('[string] $$' + $pair[0] + " = '" + $pair[1].Replace('$', '$$') + "'"))
    }
    [System.IO.File]::WriteAllText($s.Launch, $text, (New-Object System.Text.UTF8Encoding($true)))

    $harness = @'
param([int] $FailAt = 0, [string] $Mode = 'throw', [switch] $Offline, [string] $LockAfterSwap = '')
$env:TEMP = '__TMP__'; $env:TMP = '__TMP__'; $env:PCTK161_MARK = '__MARK__'
$global:N = 0
$global:Lock = $null
$global:Stuck = ''
$global:Seen = @{}
function Invoke-RestMethod {
    [CmdletBinding()] param($Uri, $UserAgent)
    if ($Offline) { throw 'sin red' }
    if ($Uri -ne 'https://api.github.com/repos/prueba/repo/releases/latest') { throw "URL inesperada: $Uri" }
    [pscustomobject]@{ assets = @(
        [pscustomobject]@{ name = 'PCTk.zip'; browser_download_url = 'fake://zip' },
        [pscustomobject]@{ name = 'PCTk.zip.sha256'; browser_download_url = 'fake://sha' }) }
}
function Invoke-WebRequest {
    [CmdletBinding()] param($Uri, $OutFile, [switch] $UseBasicParsing, $TimeoutSec)
    if ($Uri -eq 'fake://zip') { [System.IO.File]::Copy('__ZIP__', $OutFile, $true); return }
    if ($Uri -eq 'fake://sha') { [System.IO.File]::WriteAllText($OutFile, (Get-FileHash -LiteralPath '__ZIP__' -Algorithm SHA256).Hash); return }
    throw "URL inesperada: $Uri"
}
function Step-Call([string] $What) {
    $global:N++
    Add-Content -LiteralPath '__CALLS__' -Value "$global:N $What"
    # throw: la llamada k falla SIEMPRE, tambien en los reintentos del instalador.
    if ($global:N -eq $FailAt -or ($global:Stuck -ne '' -and $What -eq $global:Stuck)) {
        if ($Mode -eq 'kill') { [Environment]::Exit(9) }
        $global:Stuck = $What
        throw "fallo inyectado en la llamada $global:N"
    }
    # flaky: cada rename falla la primera vez (antivirus leyendo lo recien extraido).
    if ($Mode -eq 'flaky' -and $What -like 'Rename *' -and -not $global:Seen.ContainsKey($What)) {
        $global:Seen[$What] = $true
        throw 'fallo transitorio inyectado'
    }
}
function Move-Item {
    [CmdletBinding()] param([Parameter(Position = 0)] $Path, $LiteralPath, [Parameter(Position = 1)] $Destination, [switch] $Force)
    Step-Call "Move $Path$LiteralPath -> $Destination"
    Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
}
function Rename-Item {
    [CmdletBinding()] param([Parameter(Position = 0)] $Path, $LiteralPath, [Parameter(Position = 1)] $NewName, [switch] $Force)
    Step-Call "Rename $Path$LiteralPath -> $NewName"
    Microsoft.PowerShell.Management\Rename-Item @PSBoundParameters
    # D: el archivo se toma recien despues de apartar la instalacion vieja.
    $old = (Split-Path -Parent "$LiteralPath") + '\' + $NewName
    if ($LockAfterSwap -and "$NewName".EndsWith('.anterior') -and (Test-Path -LiteralPath "$old\$LockAfterSwap")) {
        $global:Lock = [System.IO.File]::Open("$old\$LockAfterSwap", 'Open', 'Read', 'None')
    }
}
function Remove-Item {
    [CmdletBinding()] param([Parameter(Position = 0)] $Path, $LiteralPath, [switch] $Recurse, [switch] $Force)
    Step-Call "Remove $Path$LiteralPath"
    Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}
& '__LAUNCH__'
'@
    $harness = $harness.Replace('__TMP__', $s.Tmp).Replace('__MARK__', $s.Mark).Replace('__ZIP__', $s.Zip).Replace('__CALLS__', $s.Calls).Replace('__LAUNCH__', $s.Launch)
    [System.IO.File]::WriteAllText($s.Harness, $harness, (New-Object System.Text.UTF8Encoding($true)))
    return $s
}

function Add-OldInstall {
    param([string] $Path)
    Set-TextFile (Join-Path $Path 'main.ps1') (Get-StubMain 'VIEJA')
    Set-TextFile (Join-Path $Path 'modules\viejo.ps1') 'viejo'
    Set-TextFile (Join-Path $Path 'tools\manifest.json') '{}'
    Set-TextFile (Join-Path $Path 'data\profiles\named\_sample.json') 'sample-viejo'
    foreach ($rel in $script:OperatorFiles.Keys) { Set-TextFile (Join-Path $Path $rel) $script:OperatorFiles[$rel] }
}

function Invoke-Installer {
    param($S, [string[]] $Extra = @())
    if (Test-Path -LiteralPath $S.Mark) { [System.IO.File]::Delete($S.Mark) }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $S.Out = (& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $S.Harness @Extra 2>&1 | Out-String)
    } finally { $ErrorActionPreference = $prev }
}

# ─── Aserciones ──────────────────────────────────────────────────────────────
function Assert-True {
    param([bool] $Condition, [string] $Message, $S = $null)
    if ($Condition) { return }
    if ($null -ne $S) { $Message += "`n--- salida del instalador ---`n" + $S.Out.Trim() }
    throw $Message
}

function Get-Booted {
    param($S)
    if (-not (Test-Path -LiteralPath $S.Mark)) { return '' }
    return (@(Get-Content -LiteralPath $S.Mark) -join ',')
}

function Get-TreeHash {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '(no existe)' }
    $lines = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File | Sort-Object FullName | ForEach-Object {
        '{0}={1}' -f $_.FullName.Substring($Path.Length), (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    })
    return ($lines -join "`n")
}

function Test-FileText {
    param([string] $Path, [string] $Text)
    return ((Test-Path -LiteralPath $Path) -and [System.IO.File]::ReadAllText($Path) -ceq $Text)
}

# Cada dato del operador esta intacto en la instalacion o en .anterior.
function Assert-DataSurvives {
    param($S, [string] $When)
    foreach ($rel in $script:OperatorFiles.Keys) {
        $t = $script:OperatorFiles[$rel]
        Assert-True ((Test-FileText (Join-Path $S.Install $rel) $t) -or (Test-FileText (Join-Path ($S.Install + '.anterior') $rel) $t)) "$When : se perdio $rel" $S
    }
}

# Estado final bueno: todo en la instalacion nueva y sin carpetas hermanas.
function Assert-Updated {
    param($S, [string] $When)
    foreach ($rel in $script:OperatorFiles.Keys) {
        Assert-True (Test-FileText (Join-Path $S.Install $rel) $script:OperatorFiles[$rel]) "$When : falta o cambio $rel" $S
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $S.Install 'modules\nuevo.ps1')) "$When : no quedo la version nueva" $S
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $S.Install 'modules\viejo.ps1'))) "$When : quedo un archivo de la version vieja" $S
    Assert-True (-not (Test-Path -LiteralPath ($S.Install + '.nueva'))) "$When : quedo .nueva" $S
    Assert-True (-not (Test-Path -LiteralPath ($S.Install + '.anterior'))) "$When : quedo .anterior" $S
}

# ─── Casos ───────────────────────────────────────────────────────────────────
function Test-CaseA {
    $s = New-Scenario
    Add-OldInstall $s.Install
    Invoke-Installer $s
    Assert-Updated $s 'A'
    Assert-True (Test-FileText (Join-Path $s.Install 'data\profiles\named\_sample.json') 'sample-nuevo') 'A: no quedo el _sample de la version nueva' $s
    Assert-True ((Get-Booted $s) -eq 'NUEVA') ('A: arranco "{0}" en vez de la nueva' -f (Get-Booted $s)) $s
}

function Test-CaseB {
    foreach ($kind in @('broken', 'nomain')) {
        $s = New-Scenario -Zip $kind
        Add-OldInstall $s.Install
        $before = Get-TreeHash $s.Install
        Invoke-Installer $s
        Assert-True ((Get-TreeHash $s.Install) -ceq $before) "B/$kind : la instalacion vieja no quedo intacta" $s
        Assert-True ((Get-Booted $s) -eq 'VIEJA') "B/$kind : no arranco la vieja" $s
        Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.nueva'))) "B/$kind : quedo .nueva" $s
    }
}

function Test-CaseC {
    $s = New-Scenario
    Add-OldInstall $s.Install
    $before = Get-TreeHash $s.Install
    $lock = [System.IO.File]::Open((Join-Path $s.Install 'modules\viejo.ps1'), 'Open', 'Read', 'None')
    try { Invoke-Installer $s } finally { $lock.Dispose() }
    Assert-True ((Get-TreeHash $s.Install) -ceq $before) 'C: la instalacion con un archivo tomado no quedo intacta' $s
    Assert-True ((Get-Booted $s) -eq 'VIEJA') 'C: no arranco la vieja' $s
}

function Test-CaseD {
    $s = New-Scenario
    Add-OldInstall $s.Install
    $old = $s.Install + '.anterior'
    Invoke-Installer $s @('-LockAfterSwap', 'output\audit\a.jsonl')
    Assert-True ((Get-Booted $s) -eq 'NUEVA') 'D: no arranco la nueva' $s
    Assert-True (Test-FileText (Join-Path $old 'output\audit\a.jsonl') 'audit-viejo') 'D: el dato tomado no quedo en .anterior' $s
    Assert-DataSurvives $s 'D'

    # Sigue tomado: actualizar de nuevo no puede meter la instalacion adentro de .anterior.
    $lock = [System.IO.File]::Open((Join-Path $old 'output\audit\a.jsonl'), 'Open', 'Read', 'None')
    try { Invoke-Installer $s } finally { $lock.Dispose() }
    Assert-True ((Get-Booted $s) -eq 'NUEVA') 'D/2: no arranco' $s
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $old 'PCTk'))) 'D/2: la instalacion termino adentro de .anterior' $s
    Assert-True (Test-Path -LiteralPath (Join-Path $s.Install 'main.ps1')) 'D/2: desaparecio la instalacion' $s
    Assert-DataSurvives $s 'D/2'

    Invoke-Installer $s
    Assert-Updated $s 'D/3'
}

function Test-CaseE {
    $s = New-Scenario
    Invoke-Installer $s
    Assert-True ((Get-Booted $s) -eq 'NUEVA') 'E: instalacion de cero no arranco' $s
    Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.nueva'))) 'E: quedo .nueva' $s

    $s = New-Scenario
    Set-TextFile (Join-Path $s.Install 'cosas\mias.txt') 'no es PCTk'
    $before = Get-TreeHash $s.Install
    Invoke-Installer $s
    Assert-True ((Get-TreeHash $s.Install) -ceq $before) 'E: toco una carpeta que no es PCTk' $s
    Assert-True ((Get-Booted $s) -eq '') 'E: arranco algo' $s
    Assert-True ($s.Out -match 'no parece una instalacion') 'E: falta el aviso' $s
}

function Test-CaseF {
    $s = New-Scenario
    Add-OldInstall ($s.Install + '.anterior')
    Invoke-Installer $s @('-Offline')
    Assert-True ((Get-Booted $s) -eq 'VIEJA') 'F: sin red no restituyo .anterior' $s
    foreach ($rel in $script:OperatorFiles.Keys) {
        Assert-True (Test-FileText (Join-Path $s.Install $rel) $script:OperatorFiles[$rel]) "F: falta $rel" $s
    }
    Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.anterior'))) 'F: quedo .anterior' $s

    $s = New-Scenario
    Add-OldInstall ($s.Install + '.anterior')
    Set-TextFile (Join-Path $s.Install 'main.ps1') (Get-StubMain 'NUEVA')
    Set-TextFile (Join-Path $s.Install 'output\audit\a.jsonl') 'audit-nuevo'
    Set-TextFile (Join-Path $s.Install 'data\profiles\named\cliente-x.json') 'receta-x-nueva'
    Invoke-Installer $s @('-Offline')
    Assert-True ((Get-Booted $s) -eq 'NUEVA') 'F/2: no arranco la nueva' $s
    Assert-True (Test-FileText (Join-Path $s.Install 'output\audit\a.jsonl') 'audit-nuevo') 'F/2: se piso el audit nuevo' $s
    Assert-True (Test-FileText (Join-Path $s.Install 'output\audit\a.previo.jsonl') 'audit-viejo') 'F/2: se perdio el audit viejo' $s
    Assert-True (Test-FileText (Join-Path $s.Install 'data\profiles\named\cliente-x.json') 'receta-x-nueva') 'F/2: se piso la receta nueva' $s
    Assert-True (Test-FileText (Join-Path $s.Install 'data\profiles\named\cliente-x.previo.json') 'receta-x') 'F/2: se perdio la receta vieja' $s
    Assert-True (Test-FileText (Join-Path $s.Install 'output\recovery\bitlocker.txt') 'clave-bitlocker-111111') 'F/2: falta la clave' $s
    Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.anterior'))) 'F/2: quedo .anterior' $s

    # La lista de recetas que trae el repo (no son datos del operador) tiene que seguir al dia.
    $ignore = Join-Path $repo '.gitignore'
    if (Test-Path -LiteralPath $ignore) {
        $shipped = @(Get-Content -LiteralPath $ignore | Where-Object { $_ -match '^!data/profiles/named/(.+)$' } | ForEach-Object { $_ -replace '^!data/profiles/named/', '' })
        $src = [System.IO.File]::ReadAllText($LaunchPath)
        foreach ($n in $shipped) { Assert-True ($src.Contains("'$n'")) "F: Launch.ps1 no conoce la receta del repo $n" }
    }
}

function Test-CaseG {
    $base = New-Scenario
    Add-OldInstall $base.Install
    Invoke-Installer $base
    Assert-True (Test-Path -LiteralPath $base.Calls) 'G: el caso base no hizo ninguna llamada' $base
    $total = @(Get-Content -LiteralPath $base.Calls).Count
    $fails = New-Object System.Collections.Generic.List[string]
    foreach ($mode in @('throw', 'kill')) {
        for ($k = 1; $k -le $total; $k += $GStep) {
            try {
                $s = New-Scenario
                Add-OldInstall $s.Install
                Invoke-Installer $s @('-FailAt', "$k", '-Mode', $mode)
                Assert-DataSurvives $s "G/$mode k=$k"
                if ($mode -eq 'throw') { Assert-True ((Get-Booted $s) -ne '') "G/$mode k=$k : no arranco ningun PCTk" $s }
                Invoke-Installer $s
                Assert-Updated $s "G/$mode k=$k, segunda corrida"
                Assert-True ((Get-Booted $s) -eq 'NUEVA') "G/$mode k=$k : la segunda corrida no arranco la nueva" $s
            } catch { $fails.Add(($_.Exception.Message -split "`n")[0]) }
        }
    }
    Assert-True ($fails.Count -eq 0) ("G: {0} fallas sobre {1} llamadas:`n{2}" -f $fails.Count, $total, ($fails -join "`n"))
    Write-Host ('       G: k de 1 a {0} (paso {1}), tirando y matando' -f $total, $GStep)
}

function Test-CaseH {
    foreach ($u in @(Get-ChildItem -LiteralPath (Join-Path $repo 'utils') -Filter '*.ps1' -File)) { . $u.FullName }
    . (Join-Path $repo 'modules\UninstallToolkit.ps1')
    foreach ($withOutput in @($false, $true)) {
        $s = New-Scenario
        Set-TextFile (Join-Path $s.Install 'main.ps1') 'x'
        Set-TextFile (Join-Path ($s.Install + '.nueva') 'main.ps1') 'x'
        Set-TextFile (Join-Path ($s.Install + '.anterior') 'main.ps1') 'x'
        if ($withOutput) { Set-TextFile (Join-Path ($s.Install + '.anterior') 'output\recovery\k.txt') 'clave' }
        # %TEMP% propio: el script generado borra %TEMP%\PCTk-*.
        $deleter = Join-Path $s.Dir 'deleter.ps1'
        $text = "`$env:TEMP = '$($s.Tmp)'; `$env:TMP = '$($s.Tmp)'`r`n" + (New-PctkUninstallScript -InstallRoot $s.Install -PctkPid 2147483000)
        # El generado abre con Set-StrictMode, que admite ir despues de una asignacion.
        [System.IO.File]::WriteAllText($deleter, $text, (New-Object System.Text.UTF8Encoding($true)))
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $s.Out = (& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $deleter 2>&1 | Out-String) }
        finally { $ErrorActionPreference = $prev }
        Assert-True (-not (Test-Path -LiteralPath $s.Install)) 'H: no borro la instalacion' $s
        Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.nueva'))) 'H: no borro .nueva' $s
        if ($withOutput) {
            Assert-True (Test-FileText (Join-Path ($s.Install + '.anterior') 'output\recovery\k.txt') 'clave') 'H: borro .anterior con output\' $s
            Assert-True ($s.Out.Contains($s.Install + '.anterior')) 'H: el log no dice la ruta que dejo' $s
        } else {
            Assert-True (-not (Test-Path -LiteralPath ($s.Install + '.anterior'))) 'H: no borro .anterior sin output\' $s
        }
    }
}

function Test-CaseI {
    # Un rename que falla una vez no puede dejar la PC sin actualizar ni, en una limpia, sin PCTk.
    foreach ($old in @($true, $false)) {
        $s = New-Scenario
        if ($old) { Add-OldInstall $s.Install }
        Invoke-Installer $s @('-Mode', 'flaky')
        Assert-True ((Get-Booted $s) -eq 'NUEVA') ('I: con una falla transitoria arranco "{0}" en vez de la nueva' -f (Get-Booted $s)) $s
        if ($old) { Assert-Updated $s 'I' }
        Assert-True (@(Get-Content -LiteralPath $s.Calls | Where-Object { $_ -match ' Rename ' }).Count -ge 2) 'I: el arnes no llego a fallar' $s
    }
}

# ─── Corrida ─────────────────────────────────────────────────────────────────
[int] $failed = 0
try {
    foreach ($c in $Case) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            & "Test-Case$c"
            Write-Host ('  [OK]   {0} ({1:N1} s)' -f $c, $sw.Elapsed.TotalSeconds)
        } catch {
            $failed++
            Write-Host ('  [FAIL] {0} ({1:N1} s): {2}' -f $c, $sw.Elapsed.TotalSeconds, $_.Exception.Message)
        }
    }
} finally {
    # Carpeta propia con GUID, nombrada entera.
    Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ('  install-update: {0} caso(s), {1} FAIL' -f $Case.Count, $failed)
if ($failed -gt 0) { exit 1 }
exit 0
