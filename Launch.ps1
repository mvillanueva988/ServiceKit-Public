#Requires -Version 5.1
Set-StrictMode -Version Latest

# ── CONFIGURAR ANTES DE USAR ──────────────────────────────────────────────────
[string] $GitHubRepo  = 'mvillanueva988/ServiceKit-Public'
[string] $InstallPath = 'C:\PCTk'
# ─────────────────────────────────────────────────────────────────────────────

# ── Pre-flight: validar que el repo fue configurado ───────────────────────────
if ($GitHubRepo -match 'TU_' -or $GitHubRepo -eq '') {
    Write-Host ''
    Write-Host '  [!] Launch.ps1 no esta configurado.' -ForegroundColor Red
    Write-Host '      Edita Launch.ps1 y reemplaza $GitHubRepo con tu repositorio.' -ForegroundColor DarkGray
    Write-Host '      Ejemplo: $GitHubRepo = "tu-usuario/pc-toolkit"' -ForegroundColor DarkGray
    Write-Host ''
    Read-Host '  Presiona Enter para salir'
    exit 1
}
# ─────────────────────────────────────────────────────────────────────────────

[string] $zipDest     = Join-Path $env:TEMP 'PCTk-update.zip'
[string] $shaDest     = Join-Path $env:TEMP 'PCTk-update.zip.sha256'
# Hermanas de la instalacion, en el mismo volumen: mover entre ellas es un rename.
[string] $newPath     = $InstallPath.TrimEnd('\') + '.nueva'
[string] $oldPath     = $InstallPath.TrimEnd('\') + '.anterior'
# Carpetas del operador que se traen enteras de la instalacion anterior.
[string[]] $rescueDirs  = @('output', 'tools\bin')
# Recetas que trae el repo. Cualquier otro archivo de data\profiles\named\ es del operador.
[string[]] $shippedRecipes = @('README.md', '_sample.json', 'gaming-template.json')

# Forzar TLS 1.2 antes de cualquier llamada de red (Windows 7/8 defaultean a TLS 1.0)
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-ExpectedSha256FromFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path $Path)) { return '' }

    [string] $raw = (Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue)
    if ([string]::IsNullOrWhiteSpace($raw)) { return '' }

    [string] $trimmed = $raw.Trim()
    if ($trimmed -match '([A-Fa-f0-9]{64})') {
        return $Matches[1].ToUpperInvariant()
    }

    return ''
}

function Expand-PctkZip {
    # Extrae con System.IO.Compression, NO con Expand-Archive: el modulo
    # Microsoft.PowerShell.Archive puede no cargar en un Windows degradado o en
    # la Sandbox (E21, #80). ZipFile.ExtractToDirectory de .NET Framework NO pisa
    # archivos: se itera por entrada con overwrite (= Expand-Archive -Force) y se
    # rechaza toda entrada que escape del destino (zip-slip).
    # Gemela de Expand-ToolZip en Bootstrap-Tools.ps1: este archivo se sirve raw
    # desde GitHub y tiene que ser autocontenido.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $DestinationPath
    )

    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop

    [string] $zipFull  = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [string] $destRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)
    $destRoot = [System.IO.Path]::GetFullPath($destRoot).TrimEnd('\') + '\'
    [void] [System.IO.Directory]::CreateDirectory($destRoot)

    [System.IO.Compression.ZipArchive] $zip = [System.IO.Compression.ZipFile]::OpenRead($zipFull)
    try {
        foreach ($entry in $zip.Entries) {
            [string] $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($destRoot, $entry.FullName))
            if (-not $target.StartsWith($destRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw ('Entrada del ZIP fuera del destino: {0}' -f $entry.FullName)
            }
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) {
                [void] [System.IO.Directory]::CreateDirectory($target)
                continue
            }
            [void] [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        }
    }
    finally {
        $zip.Dispose()
    }
}

function Invoke-ToolkitMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path $Path)) {
        return
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Path
}

# ── Datos del operador ───────────────────────────────────────────────────────
# Actualizar = extraer a .nueva, apartar la instalacion a .anterior, poner .nueva
# en su lugar y traer los datos desde .anterior. Nada se borra hasta que no queda
# nada por traer, asi un fallo o un corte en cualquier paso se puede reanudar.
# Los intercambios van con Rename-Item y NO con Move-Item: en PS 5.1, Move-Item de
# una carpeta con un archivo abierto la mueve A MEDIAS; Rename-Item falla entero.

function Remove-PctkItem {
    # Borrado que no frena la instalacion: devuelve $false si no pudo.
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        return $true
    }
    catch {
        Write-Host ("  [!] No se pudo borrar '{0}': {1}" -f $Path, $_.Exception.Message) -ForegroundColor DarkGray
        return $false
    }
}

function Rename-PctkFolder {
    # Rename con reintento (~3 s): un antivirus que todavia lee lo recien extraido hace
    # fallar el primer intento. Si no se puede, el error sale al que llama.
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Target
    )

    [string] $leaf = Split-Path -Leaf $Target
    for ([int] $try = 1; $true; $try++) {
        try {
            Rename-Item -LiteralPath $Path -NewName $leaf -ErrorAction Stop
            return
        }
        catch {
            if ($try -ge 7) { throw }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Get-PctkLocalMain {
    # El main.ps1 que se puede arrancar: el instalado o, si quedo apartado, el anterior.
    foreach ($root in @($InstallPath, $oldPath)) {
        [string] $main = Join-Path $root 'main.ps1'
        if (Test-Path -LiteralPath $main) { return $main }
    }
    return ''
}

function Start-PctkLocal {
    [string] $main = Get-PctkLocalMain
    if ($main -eq '') { return $false }
    Write-Host '  [!] Lanzando version local...' -ForegroundColor Yellow
    Invoke-ToolkitMain -Path $main
    return $true
}

function Merge-PctkPath {
    # Mueve Source a Destination sin pisar nada: las carpetas se combinan y, si un
    # archivo ya existe, el que llega queda al lado como <nombre>.previo.<ext>.
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination
    )

    try {
        if (-not (Test-Path -LiteralPath $Source)) { return }
        if (Test-Path -LiteralPath $Destination) {
            if ((Test-Path -LiteralPath $Source -PathType Container) -and (Test-Path -LiteralPath $Destination -PathType Container)) {
                foreach ($child in @(Get-ChildItem -LiteralPath $Source -Force -ErrorAction Stop)) {
                    Merge-PctkPath -Source $child.FullName -Destination (Join-Path $Destination $child.Name)
                }
                return
            }
            [string] $dir  = Split-Path -Parent $Destination
            [string] $base = [System.IO.Path]::GetFileNameWithoutExtension($Destination)
            [string] $ext  = [System.IO.Path]::GetExtension($Destination)
            [int] $n = 1
            $Destination = Join-Path $dir ($base + '.previo' + $ext)
            while (Test-Path -LiteralPath $Destination) {
                $n++
                $Destination = Join-Path $dir ($base + '.previo' + $n + $ext)
            }
        }
        [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $Destination))
        Move-Item -LiteralPath $Source -Destination $Destination -ErrorAction Stop
    }
    catch {
        Write-Host ("  [!] No se pudo recuperar '{0}': {1}" -f $Source, $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Get-PctkRecipesToRescue {
    # Recetas de .anterior que la instalacion nueva no tiene (o tiene distintas).
    $from = Join-Path $oldPath 'data\profiles\named'
    if (-not (Test-Path -LiteralPath $from)) { return }
    $to = Join-Path $InstallPath 'data\profiles\named'
    foreach ($f in @(Get-ChildItem -LiteralPath $from -Recurse -File -Force -ErrorAction Stop)) {
        [string] $rel  = $f.FullName.Substring((Get-Item -LiteralPath $from -Force).FullName.Length + 1)
        [string] $dest = Join-Path $to $rel
        if (Test-Path -LiteralPath $dest) {
            if ($shippedRecipes -contains $rel) { continue }
            if ((Get-FileHash -LiteralPath $f.FullName).Hash -eq (Get-FileHash -LiteralPath $dest).Hash) { continue }
        }
        [pscustomobject]@{ Source = $f.FullName; Destination = $dest }
    }
}

function Test-PctkDataPending {
    # $true si en .anterior queda algo del operador. Ante la duda, $true.
    try {
        foreach ($rel in $rescueDirs) {
            [string] $path = Join-Path $oldPath $rel
            if ((Test-Path -LiteralPath $path) -and
                ($null -ne (Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction Stop | Select-Object -First 1))) {
                return $true
            }
        }
        return ($null -ne (Get-PctkRecipesToRescue | Select-Object -First 1))
    }
    catch { return $true }
}

function Complete-PctkRescue {
    # Trae los datos desde .anterior a la instalacion y borra .anterior solo si no quedo nada.
    foreach ($rel in $rescueDirs) {
        Merge-PctkPath -Source (Join-Path $oldPath $rel) -Destination (Join-Path $InstallPath $rel)
    }
    try {
        foreach ($r in @(Get-PctkRecipesToRescue)) {
            Merge-PctkPath -Source $r.Source -Destination $r.Destination
        }
    }
    catch {
        Write-Host ("  [!] No se pudieron recuperar las recetas: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }

    if (Test-PctkDataPending) {
        Write-Host ("  [!] Quedaron datos sin recuperar en '{0}'. No borrar esa carpeta." -f $oldPath) -ForegroundColor Red
        Write-Host '      Cerra PCTk y las ventanas abiertas ahi, y volve a correr el instalador.' -ForegroundColor DarkGray
        return
    }
    [void] (Remove-PctkItem -Path $oldPath)
}

function Resume-PctkUpdate {
    # Termina una actualizacion que se corto a la mitad. No usa la red.
    if (-not (Test-Path -LiteralPath $oldPath)) { return }
    if (-not (Test-Path -LiteralPath $InstallPath)) {
        if (-not (Test-Path -LiteralPath (Join-Path $oldPath 'main.ps1'))) { return }
        try {
            Rename-PctkFolder -Path $oldPath -Target $InstallPath
        }
        catch {
            Write-Host ("  [!] No se pudo restituir '{0}': {1}" -f $oldPath, $_.Exception.Message) -ForegroundColor Yellow
        }
        return
    }
    if (Test-Path -LiteralPath (Join-Path $InstallPath 'main.ps1')) {
        Complete-PctkRescue
    }
}

function Invoke-Launch {
    Resume-PctkUpdate

    # ── Intentar descarga desde GitHub Releases ───────────────────────────────
    [string] $downloadUrl = ''
    [string] $shaUrl      = ''
    [string] $zipName     = ''
    try {
        [string] $apiUrl  = "https://api.github.com/repos/$GitHubRepo/releases/latest"
        $release          = Invoke-RestMethod -Uri $apiUrl -UserAgent 'PCTk-Launcher' -ErrorAction Stop
        $asset            = $release.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1
        if ($null -eq $asset) { throw 'No ZIP asset found in latest release.' }
        $downloadUrl      = $asset.browser_download_url
        $zipName          = [string] $asset.name

        $shaAsset         = $release.assets | Where-Object { $_.name -eq ($zipName + '.sha256') } | Select-Object -First 1
        if ($null -eq $shaAsset) { throw 'No SHA-256 asset found for ZIP release.' }
        $shaUrl = $shaAsset.browser_download_url
    }
    catch {
        # Fallback: si ya hay versión local, usarla
        if ((Get-PctkLocalMain) -ne '') {
            Write-Host '  [!] No se pudo descargar actualizacion.' -ForegroundColor Yellow
            [void] (Start-PctkLocal)
            return
        }
        # Error fatal: sin internet y sin versión local
        Write-Host '  [!] Sin conexion y sin version local. Descarga el toolkit manualmente.' -ForegroundColor Red
        Write-Host "      https://github.com/$GitHubRepo/releases" -ForegroundColor DarkGray
        return
    }

    # ── Descargar ZIP ─────────────────────────────────────────────────────────
    Write-Host '  Descargando toolkit...' -ForegroundColor Cyan
    try {
        # PS5.1: Invoke-WebRequest con la barra de progreso visible descarga MUCHISIMO
        # mas lento que la red. Silenciarla acelera ~10x. Se restaura al salir.
        $prevPP = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        try {
            Invoke-WebRequest -Uri $downloadUrl -OutFile $zipDest -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
            Invoke-WebRequest -Uri $shaUrl -OutFile $shaDest -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
        } finally {
            $ProgressPreference = $prevPP
        }
    }
    catch {
        Write-Host "  [!] Error al descargar: $($_.Exception.Message)" -ForegroundColor Red
        # Intentar fallback local
        if (-not (Start-PctkLocal)) {
            Write-Host '  [!] Sin version local disponible.' -ForegroundColor Red
            Write-Host "      https://github.com/$GitHubRepo/releases" -ForegroundColor DarkGray
        }
        return
    }

    # ── Verificar SHA-256 del ZIP ─────────────────────────────────────────────
    [string] $expectedSha = Get-ExpectedSha256FromFile -Path $shaDest
    [string] $actualSha   = (Get-FileHash -Path $zipDest -Algorithm SHA256).Hash.ToUpperInvariant()

    if ([string]::IsNullOrWhiteSpace($expectedSha)) {
        Write-Host '  [!] Checksum SHA-256 invalido o vacio.' -ForegroundColor Red
        [void] (Remove-PctkItem -Path $zipDest)
        [void] (Remove-PctkItem -Path $shaDest)
        [void] (Start-PctkLocal)
        return
    }

    if ($expectedSha -ne $actualSha) {
        Write-Host '  [!] Checksum SHA-256 no coincide. Se cancela la instalacion.' -ForegroundColor Red
        Write-Host ("      Esperado: {0}" -f $expectedSha) -ForegroundColor DarkGray
        Write-Host ("      Obtenido: {0}" -f $actualSha) -ForegroundColor DarkGray
        [void] (Remove-PctkItem -Path $zipDest)
        [void] (Remove-PctkItem -Path $shaDest)
        [void] (Start-PctkLocal)
        return
    }

    [void] (Remove-PctkItem -Path $shaDest)

    # ── Guard: no tocar una carpeta que no es PCTk ────────────────────────────
    if ((Test-Path -LiteralPath $InstallPath) -and
        -not (Test-Path -LiteralPath (Join-Path $InstallPath 'main.ps1'))) {
        Write-Host ("  [!] '{0}' existe y no parece una instalacion de PCTk; no se borra nada." -f $InstallPath) -ForegroundColor Red
        Write-Host '      Revisa, elige otra ruta o borra manualmente.' -ForegroundColor DarkGray
        return
    }

    # ── Extraer aparte ────────────────────────────────────────────────────────
    Write-Host '  Instalando...' -ForegroundColor Cyan
    try {
        if (Test-Path -LiteralPath $newPath) { Remove-Item -LiteralPath $newPath -Recurse -Force -ErrorAction Stop }
        Expand-PctkZip -Path $zipDest -DestinationPath $newPath
        if (-not (Test-Path -LiteralPath (Join-Path $newPath 'main.ps1'))) { throw 'El ZIP no trae main.ps1.' }
    }
    catch {
        Write-Host ("  [!] No se pudo extraer la actualizacion: {0}" -f $_.Exception.Message) -ForegroundColor Red
        [void] (Remove-PctkItem -Path $newPath)
        [void] (Remove-PctkItem -Path $zipDest)
        [void] (Start-PctkLocal)
        return
    }
    [void] (Remove-PctkItem -Path $zipDest)

    # ── Apartar la instalacion actual ─────────────────────────────────────────
    if (Test-Path -LiteralPath $InstallPath) {
        try {
            if (Test-Path -LiteralPath $oldPath) { throw ("todavia existe '{0}'" -f $oldPath) }
            Rename-PctkFolder -Path $InstallPath -Target $oldPath
        }
        catch {
            Write-Host ("  [!] No se actualizo: {0}" -f $_.Exception.Message) -ForegroundColor Red
            Write-Host '      Cerra PCTk y las ventanas abiertas en su carpeta, y volve a correr el instalador.' -ForegroundColor DarkGray
            [void] (Remove-PctkItem -Path $newPath)
            [void] (Start-PctkLocal)
            return
        }
    }

    # ── Poner la nueva en su lugar ────────────────────────────────────────────
    try {
        Rename-PctkFolder -Path $newPath -Target $InstallPath
    }
    catch {
        Write-Host ("  [!] No se pudo instalar la actualizacion: {0}" -f $_.Exception.Message) -ForegroundColor Red
        Resume-PctkUpdate
        [void] (Remove-PctkItem -Path $newPath)
        [void] (Start-PctkLocal)
        return
    }

    # ── Recuperar datos ───────────────────────────────────────────────────────
    if (Test-Path -LiteralPath $oldPath) { Complete-PctkRescue }

    # ── Lanzar ───────────────────────────────────────────────────────────────
    Write-Host '  Listo.' -ForegroundColor Green
    Invoke-ToolkitMain -Path (Join-Path $InstallPath 'main.ps1')
}

Invoke-Launch
