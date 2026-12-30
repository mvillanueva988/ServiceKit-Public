#Requires -Version 5.1
<#
.SYNOPSIS
    Smoke test mínimo para los módulos del toolkit. Verifica que las funciones
    expuestas se pueden invocar sin tirar excepción en una máquina típica.
    Read-only: solo invoca funciones de detección / preview, NUNCA las que mutan
    el sistema (Disable-BloatServices, Optimize-Network, etc.).

.DESCRIPTION
    Para correr antes de cualquier release o después de cambios en módulos.
    Output: tabla con OK/FAIL por función + exit code 0 si todos pasan, 1 si alguno falla.

.EXAMPLE
    .\tests\smoke.ps1                # corre todos
    .\tests\smoke.ps1 -Module Network # solo un módulo
    .\tests\smoke.ps1 -ResultPath "$env:TEMP\smoke.txt"   # + resumen a archivo

.NOTES
    Corrida canonica = HEADLESS (stdin y stdout redirigidos), desde Bash:
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/smoke.ps1 < /dev/null
    En una consola interactiva los tests marcados -RequiresHeadless salen SKIP
    (no FAIL falso) y el resumen lo dice. -ForceInteractive simula esa consola
    (stdin no redirigido + VT on) para probar el mecanismo sin una consola real.
#>

[CmdletBinding()]
param(
    [string] $Module = '',
    # Escribe el resumen (entorno + conteos + FAIL/SKIP) a este archivo, ademas de la consola.
    [string] $ResultPath = '',
    # SOLO para probar el smoke: simula consola interactiva aunque stdin/stdout esten redirigidos.
    [switch] $ForceInteractive
)

Set-StrictMode -Version Latest

# ESPEJO DE main.ps1. Estuvo en 'Continue' hasta 2026-07-29, y ese desfasaje tiene
# un muerto conocido: el crash de [A][16] USB (powercfg, exe nativo) paso el smoke
# en verde y lo cazo recien el gate Sandbox #11. Bajo EAP=Stop el stderr de un exe
# nativo se vuelve NativeCommandError TERMINANTE, y el redirect no salva.
# CLAUDE.md ya prescribia "los tests que ejercitan handlers deben fijar EAP=Stop";
# esto lo hace global en vez de test por test.
# Medido antes de cambiarlo: 242/0 con 'Continue' y 242/0 con 'Stop' -- cerrar el
# desfasaje no costo un solo test.
$ErrorActionPreference = 'Stop'

[string] $repoRoot = Split-Path -Parent $PSScriptRoot
[string] $modulesDir = Join-Path $repoRoot 'modules'
[string] $coreDir    = Join-Path $repoRoot 'core'
[string] $utilsDir   = Join-Path $repoRoot 'utils'

# Dot-source en orden de dependencia: utils → core → modules
foreach ($folder in @($utilsDir, $coreDir, $modulesDir)) {
    Get-ChildItem -Path $folder -Filter '*.ps1' -File | ForEach-Object {
        . $_.FullName
    }
}

[System.Collections.Generic.List[PSCustomObject]] $results =
    [System.Collections.Generic.List[PSCustomObject]]::new()

# ─── Entorno de la corrida: headless vs consola interactiva ───────────────────
# Se decide UNA vez, aca, y lo leen Test-SmokeFunction (-RequiresHeadless) y el
# resumen. Se mide con [Console] directo y NO con Test-PctkInteractiveConsole /
# Enable-PctkVT: esas son codigo bajo prueba, y si el gate del SKIP dependiera de
# ellas, una regresion que las hiciera devolver $true se esconderia como SKIP.
# Headless = stdin Y stdout redirigidos (la corrida canonica desde Bash con
# '< /dev/null'). Con cualquiera de los dos en consola, Test-PctkInteractiveConsole
# o Enable-PctkVT pueden dar distinto y los tests que asumen headless no aplican.
[bool] $script:SmokeInputRedirected  = $true
[bool] $script:SmokeOutputRedirected = $true
try { $script:SmokeInputRedirected  = [Console]::IsInputRedirected }  catch { }
try { $script:SmokeOutputRedirected = [Console]::IsOutputRedirected } catch { }
[bool] $script:SmokeHeadless = $script:SmokeInputRedirected -and $script:SmokeOutputRedirected
if ($ForceInteractive) {
    # Simula la consola de Mateo: lo que ahi cambia para el codigo bajo prueba es
    # que Test-PctkInteractiveConsole da $true y Enable-PctkVT prende el VT. Se
    # sombrean SOLO esas dos; el resto del producto corre igual que headless.
    $script:SmokeHeadless = $false
    function Test-PctkInteractiveConsole { [OutputType([bool])] param() return $true }
    function Enable-PctkVT { [OutputType([bool])] param() $script:PctkVT = $true; return $true }
}

# ─── Static check: BOM regression detector ────────────────────────────────────
# Cuando un .ps1 tiene bytes no-ASCII (em-dash, tildes en string literals) y
# está guardado sin BOM, PowerShell 5.1 en locale es-AR lo lee como CP-1252 y
# revienta el parser. Este es un bug que ya nos mordió 2 veces (Stage 0 PR0
# y Stage 1 cuando edité MachineProfile/Privacy). Lo chequeamos cada smoke run.
function Test-BomRegression {
    [string] $rRoot = (Split-Path -Parent $PSScriptRoot)
    [string[]] $patterns = @('core\*.ps1', 'modules\*.ps1', 'utils\*.ps1', 'tools\*.ps1', 'main.ps1', 'Launch.ps1', 'Release.ps1', 'Bootstrap-Tools.ps1')
    [System.Collections.Generic.List[string]] $atRisk = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $patterns) {
        foreach ($f in @(Get-ChildItem -Path (Join-Path $rRoot $p) -File -ErrorAction SilentlyContinue)) {
            $b = [System.IO.File]::ReadAllBytes($f.FullName)
            [bool] $hasBom = $b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF
            if ($hasBom) { continue }
            [bool] $hasNonAscii = $false
            foreach ($byte in $b) { if ($byte -gt 127) { $hasNonAscii = $true; break } }
            if ($hasNonAscii) {
                $atRisk.Add($f.FullName.Substring($rRoot.Length + 1))
            }
        }
    }
    if ($atRisk.Count -gt 0) {
        throw ('BOM missing en {0} archivo(s) con bytes non-ASCII: {1}. Aplicar BOM UTF-8 antes de commit.' -f $atRisk.Count, ($atRisk -join ', '))
    }
}

function Test-SmokeFunction {
    param(
        [string] $ModuleName,
        [string] $FunctionName,
        [scriptblock] $Invocation,
        # El test asume la corrida headless (stdin/stdout redirigidos). Fuera de
        # ella se registra SKIP con -SkipReason en vez de dar un FAIL falso.
        [switch] $RequiresHeadless,
        [string] $SkipReason = 'asume corrida headless (stdin/stdout redirigidos)'
    )

    if (-not [string]::IsNullOrWhiteSpace($script:Module) -and $ModuleName -ne $script:Module) {
        return
    }

    if ($RequiresHeadless -and -not $script:SmokeHeadless) {
        # SKIP no es OK ni FAIL. Un SKIP en corrida headless es un bug del smoke:
        # lo caza el guard del resumen, que no depende de esta condicion.
        $script:results.Add([PSCustomObject]@{
            Module     = $ModuleName
            Function   = $FunctionName
            Status     = 'SKIP'
            DurationMs = 0
            Error      = $SkipReason
        })
        return
    }

    [string] $status = 'OK'
    [string] $errMsg = ''
    [int] $durationMs = 0

    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = & $Invocation
        $sw.Stop()
        $durationMs = [int] $sw.ElapsedMilliseconds
    }
    catch {
        $status = 'FAIL'
        $errMsg = $_.Exception.Message
        if ($null -ne $sw) { $sw.Stop() }
    }

    $script:results.Add([PSCustomObject]@{
        Module     = $ModuleName
        Function   = $FunctionName
        Status     = $status
        DurationMs = $durationMs
        Error      = $errMsg
    })
}

function Get-CoreSourceText {
    <#
    .SYNOPSIS
        El texto de TODA la capa core\, concatenado, para los guards estructurales.
    .DESCRIPTION
        #26-B: varios tests leian 'core\Router.ps1' por path para verificar que el
        Router llama a tal funcion o que no usa tal patron. Cuando los handlers
        salieron a core\ActionHandlers.ps1 esos guards se rompieron -- y uno de
        ellos habria quedado VERDE POR VACUIDAD, que es peor: seguia mirando un
        archivo del que el codigo ya se habia ido.

        Un guard estructural atado a UN path deja de guardar en cuanto el codigo
        se muda de archivo. Preguntandole a la carpeta entera, el proximo split
        no lo rompe ni lo vacia.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [string] $coreDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'core'
    [System.Collections.Generic.List[string]] $partes = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $coreDir -Filter '*.ps1' -File | Sort-Object -Property Name)) {
        [void] $partes.Add((Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8))
    }
    return ($partes -join "`r`n")
}

# ─── static checks ────────────────────────────────────────────────────────────
Test-SmokeFunction 'StaticCheck' 'BomRegression' { Test-BomRegression }

# Los scripts de tests\ NO los cubre Test-BomRegression (mira core/modules/utils/
# tools + los .ps1 de la raiz) y nadie los dot-sourcea, asi que un error de
# sintaxis vive ahi sin que nada lo grite hasta que alguien los corre a mano.
# Justo donde menos conviene: son las herramientas del gate.
Test-SmokeFunction 'StaticCheck' 'Los .ps1 de tests\ parsean (incluye las herramientas del gate)' {
    [System.Collections.Generic.List[string]] $rotos = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File -ErrorAction SilentlyContinue)) {
        $perr = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $null, [ref] $perr)
        if ($null -ne $perr -and @($perr).Count -gt 0) {
            [void] $rotos.Add(('{0} (linea {1}): {2}' -f $f.Name, $perr[0].Extent.StartLineNumber, $perr[0].Message))
        }
    }
    if ($rotos.Count -gt 0) { throw ($rotos -join ' ;; ') }
}

# Las herramientas del gate tienen que EXISTIR y estar completas: si alguien
# borra una mitad, el gate deja de correr y "no corrio" se ve como "no fallo".
Test-SmokeFunction 'StaticCheck' 'Las herramientas del gate de release estan completas' {
    foreach ($f in @('release-preflight.ps1', 'release-gate-validate.ps1',
                     'release-gate-launcher.ps1', 'New-ReleaseGate.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $f) -PathType Leaf)) {
            throw ('falta tests\{0}: el gate de release no se puede armar' -f $f)
        }
    }
    # El validate DEBE correr con EAP=Stop para espejar main.ps1. Con 'Continue'
    # (como el smoke) deja pasar los crashes de exe nativo -- fue lo que dejo
    # pasar el crash de [A][16] USB hasta el gate Sandbox.
    [string] $val = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'release-gate-validate.ps1') -Raw -Encoding UTF8
    if ($val -notmatch "ErrorActionPreference\s*=\s*'Stop'") {
        throw 'release-gate-validate.ps1 no fija EAP=Stop: no espejaria main.ps1'
    }
}

# ─── `if` usado como sub-expresion: el bug que NO es de parseo ────────────────
# MEDIDO en PS5.1 (5.1.19041): `('{0}' -f (if ...))` y `Cmd (if ...)` PARSEAN
# PERFECTO. Revientan en RUNTIME con "El termino 'if' no se reconoce como nombre
# de un cmdlet" -- PowerShell busca un comando llamado `if`. Y bajo el
# $ErrorActionPreference='Stop' de main.ps1 eso es TERMINANTE: se lleva puesto el
# toolkit entero.
#
# Por eso ni el parser ni el smoke lo cazan: sale a la luz solo cuando ESA rama
# se ejecuta. El panel de bateria del reporte [8] vivio asi hasta v2.4.0, y solo
# se rompia en laptops (una PC de escritorio no tiene bateria -> la rama nunca
# corria). Un chequeo estatico de texto es la unica red barata.
#
# Legal y muy usado: `$x = if (c) {...} else {...}` (asignacion) y `$(if ...)`
# (operador de sub-expresion).
#
# COMO SE DETECTA: por AST, no por texto. Cuando PowerShell ve `(if ...)` lo
# parsea como un CommandAst cuyo nombre de comando es literalmente "if" -- por
# eso el error en runtime es "no se reconoce el termino 'if'". Buscar ese
# CommandAst es exacto: la asignacion queda como IfStatementAst y `$(if ...)` como
# SubExpressionAst, asi que ninguna de las dos formas legales se marca.
# (Un primer intento con regex sobre el texto crudo marcaba los COMENTARIOS que
# describen la trampa -- incluido este. El AST no tiene ese problema.)
Test-SmokeFunction 'StaticCheck' 'Palabras clave usadas como comando (CommandNotFound en runtime)' {
    [string] $rRoot = Split-Path -Parent $PSScriptRoot
    [string[]] $patterns = @('core\*.ps1', 'modules\*.ps1', 'utils\*.ps1', 'tests\*.ps1',
                             'main.ps1', 'Launch.ps1', 'Release.ps1', 'Bootstrap-Tools.ps1')
    [string[]] $keywords = @('if', 'foreach', 'while', 'switch', 'do', 'try')
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()

    foreach ($p in $patterns) {
        foreach ($f in @(Get-ChildItem -Path (Join-Path $rRoot $p) -File -ErrorAction SilentlyContinue)) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $null, [ref] $null)
            if ($null -eq $ast) { continue }
            foreach ($c in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                [string] $name = ''
                try { $name = [string] $c.GetCommandName() } catch { }
                if (-not [string]::IsNullOrEmpty($name) -and $keywords -contains $name.ToLowerInvariant()) {
                    [void] $hits.Add(('{0}:{1} -> {2}' -f $f.Name, $c.Extent.StartLineNumber, $name))
                }
            }
        }
    }
    if ($hits.Count -gt 0) {
        throw ('Palabra clave usada como comando (parsea, pero revienta en runtime bajo EAP=Stop) en: {0}. Usar variable temporal o $(...).' -f ($hits -join ', '))
    }
}

# --- #26-A1: red de cierre de serializacion a background jobs ---
# Caza la clase de bug que rompio v2.3.0: un Start-*Process que serializa una
# funcion entry al job sin embeber una funcion que llama transitivamente ->
# CommandNotFound al ejecutar el job (probar los helpers sueltos NO lo caza).
# Red estatica por AST, sin efectos secundarios -> segura en el gate. Detalle y
# demostracion con diente: tests/job-closure.ps1 (corrible standalone).
. (Join-Path $PSScriptRoot 'job-closure.ps1')
$script:JobClosureReport = Get-JobClosureReport -RepoRoot $repoRoot
Test-SmokeFunction 'JobClosure' 'red encontro los sitios de job (piso 14)' {
    [int] $n = @($script:JobClosureReport.Sites).Count
    if ($n -lt 14) { throw ("esperaba >=14 sitios de job serializado; encontro {0} (AST/regex roto?)" -f $n) }
}
Test-SmokeFunction 'JobClosure' 'red encontro el job inline de telemetria con su modulo resuelto (P2b)' {
    # Sin esto, si el patron de Start-TelemetryJob cambia, el sitio inline desaparece
    # o queda Dynamic y el chequeo de $script: deja de mirar ahi SIN ponerse rojo.
    [object[]] $inl = @($script:JobClosureReport.Sites | Where-Object { $_.Kind -eq 'Inline+dot' -and -not $_.Dynamic })
    if ($inl.Count -lt 1) { throw 'ningun sitio Inline+dot resuelto (Start-TelemetryJob): el chequeo de $script: no ve el job de telemetria' }
}
foreach ($__site in @($script:JobClosureReport.Sites)) {
    Test-SmokeFunction 'JobClosure' ('{0} [{1}:{2}]' -f $__site.Enclosing, $__site.File, $__site.Line) {
        if (@($__site.Missing).Count -gt 0) {
            throw ('cierre INCOMPLETO: faltan en el job -> {0}' -f (@($__site.Missing) -join ', '))
        }
        # P2b (E15): $script: leido dentro del job y no asignado en el job -> $null /
        # VariableIsUndefined en el runspace del job. Pasar el valor como parametro.
        if (@($__site.ScriptVars).Count -gt 0) {
            throw ('$script: sin resolver dentro del job -> {0}' -f (@($__site.ScriptVars) -join '; '))
        }
    }
}
Test-SmokeFunction 'JobClosure' 'la red de $script: tiene diente: fixture con un sitio here-string y uno inline+dot (P2b)' {
    # Repo sintetico: lo que DEBE marcar y lo que NO (asignado a nivel archivo del modulo
    # dot-sourceado, asignado en el job, o expandido en build time sin escapar).
    $fxRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-jc-' + [guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Path (Join-Path $fxRoot 'modules') -Force)
        $fx = @'
$script:FxPath = $PSCommandPath
$script:FxOk = 'a'
function Get-FxHelper { "$script:FxOk $script:FxMissing" }
function Get-FxEntry { Get-FxHelper }
function Start-FxJob {
    [string] $m = $script:FxPath
    Invoke-AsyncToolkitJob -ScriptBlock { param($p) . $p; Get-FxEntry } -ArgumentList @($m)
}
function Get-FxEmb { $script:FxEmbVar; $script:FxSet = 1; $script:FxSet }
function Start-FxHere {
    $b = ${function:Get-FxEmb}.ToString()
    [scriptblock]::Create(@"
function Get-FxEmb {
$b
}
`$script:FxSkel
`$script:FxSkelOk = 1
`$script:FxSkelOk
$script:FxBuild
Get-FxEmb
"@)
}
'@
        [System.IO.File]::WriteAllText((Join-Path $fxRoot 'modules\Fx.ps1'), $fx)
        $r = Get-JobClosureReport -RepoRoot $fxRoot
        $inl = @($r.Sites | Where-Object { $_.Enclosing -eq 'Start-FxJob' })
        $her = @($r.Sites | Where-Object { $_.Enclosing -eq 'Start-FxHere' })
        if ($inl.Count -ne 1 -or $inl[0].Kind -ne 'Inline+dot') { throw ('sitio inline no detectado/resuelto: {0}' -f (@($r.Sites | ForEach-Object { $_.Enclosing + ':' + $_.Kind }) -join ', ')) }
        if ($her.Count -ne 1) { throw 'sitio here-string no detectado' }
        [string] $gotInl = (@($inl[0].ScriptVars) | Sort-Object) -join '; '
        [string] $gotHer = (@($her[0].ScriptVars) | Sort-Object) -join '; '
        if ($gotInl -ne 'Get-FxHelper -> $script:FxMissing') { throw ('inline: esperaba solo FxMissing; dio [{0}]' -f $gotInl) }
        if ($gotHer -ne '<job> -> $script:FxSkel; Get-FxEmb -> $script:FxEmbVar') { throw ('here-string: esperaba FxSkel + FxEmbVar; dio [{0}]' -f $gotHer) }
    } finally {
        Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── core ─────────────────────────────────────────────────────────────────────
Test-SmokeFunction 'MachineProfile' 'Get-MachineProfile' { Get-MachineProfile }
Test-SmokeFunction 'MachineProfile' 'IsVirtualMachine field' {
    (Get-MachineProfile).PSObject.Properties['IsVirtualMachine']
}
# Canary gate Sandbox: marca off-brand de 1 sola palabra (EXO, BANGHO, etc.).
# $value.Split(' ') | Where-Object {...} con 1 elemento se desenrolla a escalar
# y $parts.Count tiraba PropertyNotFoundStrict → crasheaba Get-MachineProfile en
# el arranque (main.ps1). El path default sólo se ejercita con marca NO conocida
# de 1 palabra — Get-MachineProfile sobre la PC de dev (marca multi-palabra) no
# lo toca. Test directo del helper con fixture de 1 palabra.
Test-SmokeFunction 'MachineProfile' 'Get-NormalizedManufacturer 1-word off-brand' {
    [string] $r = Get-NormalizedManufacturer -RawManufacturer 'EXO'
    if ($r -ne 'Exo') { throw ("EXO -> 'Exo' esperado; got '{0}'" -f $r) }
    # Sanity de marcas conocidas + vacío (no deben regresionar)
    if ((Get-NormalizedManufacturer -RawManufacturer 'ASUSTeK COMPUTER INC.') -ne 'Asus') { throw 'ASUSTeK -> Asus rompió' }
    if ((Get-NormalizedManufacturer -RawManufacturer '') -ne 'Unknown')                   { throw 'vacío -> Unknown rompió' }
}

# ─── #43: el menú se entera del resize sin esperar una tecla ──────────────────
Test-SmokeFunction 'ConsoleMenu' 'Test-PctkConsoleResized: guarda anti-cuelgue con refs inválidas' {
    # Si el redibujo completo nunca logró leer la geometría, las refs quedan en -1.
    # Comparar contra -1 daría "cambió" en cada vuelta -> redibujo infinito sin
    # consumir teclas, o sea un CUELGUE del menú. Tiene que devolver $false.
    foreach ($caso in @(
        @{ W = -1; H = 40; B = 120 },
        @{ W = 80; H = -1; B = 120 },
        @{ W = 80; H = 40; B = -1  },
        @{ W = -1; H = -1; B = -1  }
    )) {
        if (Test-PctkConsoleResized -LastWidth $caso.W -LastHeight $caso.H -LastBufferWidth $caso.B) {
            throw ("refs inválidas (W={0} H={1} B={2}) reportaron resize -> riesgo de bucle" -f $caso.W, $caso.H, $caso.B)
        }
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Test-PctkConsoleResized: detecta el cambio y no da falsos' {
    # Con la geometría REAL de esta consola no debe reportar cambio; con valores
    # que no pueden coincidir, sí. Si el host no expone geometría, la función
    # devuelve $false por diseño y el test no puede distinguir -> se saltea.
    [int] $w = -1; [int] $h = -1; [int] $b = -1
    try { $w = [Console]::WindowWidth; $h = [Console]::WindowHeight; $b = [Console]::BufferWidth } catch { }
    if ($w -lt 0 -or $h -lt 0 -or $b -lt 0) { return 'sin geometría de consola en este host: no aplica' }

    if (Test-PctkConsoleResized -LastWidth $w -LastHeight $h -LastBufferWidth $b) {
        throw 'la geometría actual reportó cambio (falso positivo -> redibujaría de gratis)'
    }
    if (-not (Test-PctkConsoleResized -LastWidth ($w + 7) -LastHeight $h -LastBufferWidth $b)) {
        throw 'un ancho distinto NO reportó cambio (el bug de #43 volvería)'
    }
}
# RED DE REGRESIÓN DE LA CLASE DEL BUG. Los dos menús interactivos tienen que
# SONDEAR (KeyAvailable) en vez de bloquearse en ReadKey: con el ReadKey detenido,
# la guarda de resize no se evalúa hasta que llega una tecla, y maximizar deja el
# menú mal dibujado hasta que el operador aprieta algo. Eso es #43, y estaba en
# los DOS menús. Por AST: se busca la llamada real, no la palabra en un comentario.
Test-SmokeFunction 'ConsoleMenu' 'los dos menús sondean el teclado, no se bloquean (#43)' {
    [string] $f = Join-Path (Split-Path -Parent $PSScriptRoot) 'utils\ConsoleMenu.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
    foreach ($nombre in @('Read-PctkMenuChoice', 'Read-PctkMultiChoice')) {
        [object[]] $fn = @($ast.FindAll({
            param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $true) | Where-Object { $_.Name -eq $nombre })
        if ($fn.Count -ne 1) { throw ("no encontré la función {0}" -f $nombre) }

        # KeyAvailable es una propiedad estática -> MemberExpressionAst, no CommandAst.
        [object[]] $polls = @($fn[0].FindAll({
            param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst]
        }, $true) | Where-Object {
            $_.Member.Extent.Text -eq 'KeyAvailable'
        })
        # #72 paso 4: Read-PctkMenuChoice sondea por el seam Test-PctkConsoleKeyAvailable
        # (para que el smoke le pase teclas). Cuenta si lo llama Y el seam sondea KeyAvailable.
        [object[]] $seamCalls = @($fn[0].FindAll({
            param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-PctkConsoleKeyAvailable'
        }, $true))
        if ($polls.Count -eq 0 -and $seamCalls.Count -gt 0) {
            [object[]] $seam = @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true) | Where-Object { $_.Name -eq 'Test-PctkConsoleKeyAvailable' })
            if ($seam.Count -eq 1) {
                $polls = @($seam[0].FindAll({
                    param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst]
                }, $true) | Where-Object { $_.Member.Extent.Text -eq 'KeyAvailable' })
            }
        }
        if ($polls.Count -eq 0) {
            throw ("{0} no sondea KeyAvailable: volvió al ReadKey bloqueante y el resize se vuelve a notar tarde" -f $nombre)
        }
    }
}

# ─── #34: estado de HAGS ──────────────────────────────────────────────────────
Test-SmokeFunction 'MachineProfile' 'Get-HagsMode: read-only y siempre un valor conocido' {
    [string] $m = Get-HagsMode
    if ($m -notin @('Off', 'On', 'Default', 'Unknown')) {
        throw ("modo inesperado: '{0}'" -f $m)
    }
}
# Fixtures de las 4 combinaciones: el aviso sale SÓLO en On+iGPU. Los otros tres
# estados son dato, no aviso — el signo de HAGS depende del equipo y el toolkit
# no opina (misma regla que el power plan de Ryzen).
Test-SmokeFunction 'MachineProfile' 'Get-HagsAdvisory avisa sólo en On + GPU integrada' {
    if ([string]::IsNullOrEmpty((Get-HagsAdvisory -Mode 'On' -HasIGpuOnly $true))) {
        throw 'On + iGPU tendría que avisar y no avisó'
    }
    foreach ($caso in @(
        @{ M = 'On';      I = $false },   # dGPU: HAGS on es normal
        @{ M = 'Off';     I = $true  },   # apagado: nada que avisar
        @{ M = 'Default'; I = $true  },   # Windows nunca lo seteó
        @{ M = 'Unknown'; I = $true  }
    )) {
        [string] $r = Get-HagsAdvisory -Mode $caso.M -HasIGpuOnly $caso.I
        if (-not [string]::IsNullOrEmpty($r)) {
            throw ("Mode={0} iGpuOnly={1} no debía avisar; dijo: {2}" -f $caso.M, $caso.I, $r)
        }
    }
}
# El HANDLER, no la función pura: es Get-MachineProfile lo que corre en producción.
Test-SmokeFunction 'MachineProfile' 'Hags field: el perfil expone el estado (handler)' {
    $p = Get-MachineProfile
    if ($null -eq $p.PSObject.Properties['Hags']) { throw 'falta el campo Hags en el perfil' }
    if ([string]$p.Hags -notin @('Off', 'On', 'Default', 'Unknown')) {
        throw ("Hags='{0}' no es un valor conocido" -f $p.Hags)
    }
}
# RED ANTI-REGRESIÓN DEL LÍMITE DE JOB. `modules\Hags.ps1` tiene un Get-HagsStatus
# que hace esto mismo y mejor, pero Get-MachineProfile se serializa a background
# jobs donde ese módulo NO está cargado: usarlo desde acá sería CommandNotFound al
# EJECUTARSE el job — invisible para el smoke y para cualquier prueba de la función
# suelta (el bug #24, exacto). Si alguien "simplifica" el código llamándolo, este
# test lo caza. Por AST y no por texto, para no marcar los comentarios que lo
# explican (misma lección que el canario de `if` como comando).
Test-SmokeFunction 'MachineProfile' 'no llama a funciones de modules\ (límite de job)' {
    [string] $f = Join-Path (Split-Path -Parent $PSScriptRoot) 'core\MachineProfile.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
    [string[]] $prohibidas = @('Get-HagsStatus', 'Test-IsVirtualMachine')
    [object[]] $malas = @($ast.FindAll({
        param($n) $n -is [System.Management.Automation.Language.CommandAst]
    }, $true) | Where-Object {
        [string] $nom = $_.GetCommandName()
        (-not [string]::IsNullOrEmpty($nom)) -and ($prohibidas -contains $nom)
    })
    if ($malas.Count -gt 0) {
        throw ("MachineProfile.ps1 llama a {0} de modules\, que no existe dentro de un background job" -f
            (($malas | ForEach-Object { $_.GetCommandName() }) -join ', '))
    }
}

# ─── modules: solo funciones read-only / preview ──────────────────────────────
Test-SmokeFunction 'Apps' 'Get-InstalledWin32Apps' { Get-InstalledWin32Apps }
Test-SmokeFunction 'Apps' 'Get-InstalledUwpApps'   { Get-InstalledUwpApps }

# §6.4 — read-only: preview shapes, NUNCA llamar Invoke-*Uninstall en smoke
Test-SmokeFunction 'Apps' 'Get-Win32UninstallPreview MSI' {
    $fake = [PSCustomObject]@{
        Name                 = 'Fake App'
        UninstallString      = 'MsiExec.exe /X{12345678-1234-1234-1234-1234567890AB}'
        QuietUninstallString = ''
    }
    $p = Get-Win32UninstallPreview -App $fake
    if ($p.Method -ne 'MSI')             { throw ('Method MSI esperado; got {0}' -f $p.Method) }
    if ($p.CommandLine -notmatch '/X\{') { throw ('CommandLine debe tener /X{; got {0}' -f $p.CommandLine) }
}
Test-SmokeFunction 'Apps' 'Get-UwpUninstallPreview shape' {
    $fake = [PSCustomObject]@{ PackageFullName = 'Foo_1.0_x64__abc' }
    $p = Get-UwpUninstallPreview -App $fake
    if ($p.Success -ne $true)                           { throw ('Success=$true esperado; got {0}' -f $p.Success) }
    if ($p.CommandLine -notmatch 'Remove-AppxPackage')  { throw ('CommandLine debe tener Remove-AppxPackage; got {0}' -f $p.CommandLine) }
}

Test-SmokeFunction 'Cleanup' 'Get-CleanupPreview' { Get-CleanupPreview }

Test-SmokeFunction 'StartupManager' 'Get-StartupDescription: conocido vs desconocido' {
    if ($null -eq (Get-Command 'Get-StartupDescription' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Get-StartupDescription no encontrado'
    }
    [string] $known = Get-StartupDescription -Name 'RtkAudUService'
    if ([string]::IsNullOrEmpty($known)) { throw 'RtkAudUService deberia tener descripcion' }
    # Regresion del falso positivo: 'Application Restart' NO debe matchear Brave por
    # el comando (ahora el match es solo por Name) -> debe ser "Restaurar...".
    [string] $appRestart = Get-StartupDescription -Name 'Application Restart #1'
    if ($appRestart -notmatch 'Restaurar') { throw ("Application Restart deberia ser Restaurar...; got '{0}'" -f $appRestart) }
    [string] $unknown = Get-StartupDescription -Name 'ZxQ_nada_123'
    if ($unknown -ne '') { throw ("desconocido deberia dar ''; got '{0}'" -f $unknown) }
}

Test-SmokeFunction 'Diagnostics' 'Get-BsodHistory' { Get-BsodHistory -Days 7 }

Test-SmokeFunction 'Network' 'Get-NetworkDiagnostics' { Get-NetworkDiagnostics }

# §9 captura AnyDesk ID — helpers read-only (PUROS + StrictMode-safe).
# Herméticos: usan fixtures en TEMP + override de rutas; NO requieren AnyDesk instalado.
Test-SmokeFunction 'AnyDesk' 'ConvertFrom-AnyDeskConf: presente/ausente/espacios/1-linea (StrictMode)' {
    $ErrorActionPreference = 'Stop'
    if ($null -ne (ConvertFrom-AnyDeskConf -Lines @()))                          { throw 'vacío -> $null' }
    if ($null -ne (ConvertFrom-AnyDeskConf -Lines @('foo=bar', '# comentario'))) { throw 'sin clave -> $null' }
    $lines = @('ad.anynet.relay=x', 'ad.anynet.id=123456789', 'ad.roster.items=y')
    if ((ConvertFrom-AnyDeskConf -Lines $lines) -ne '123456789')                 { throw 'ID 123456789 esperado' }
    if ((ConvertFrom-AnyDeskConf -Lines @('ad.anynet.id = 987654321 ')) -ne '987654321') { throw 'tolerar espacios' }
    # 1 sola línea = trampa exactamente-1 (se desenrolla a escalar bajo StrictMode).
    if ((ConvertFrom-AnyDeskConf -Lines @('ad.anynet.id=555')) -ne '555')        { throw '1-línea exacta' }
    if ($null -ne (ConvertFrom-AnyDeskConf -Lines @('ad.anynet.id=abc')))        { throw 'no-numérico -> $null' }
}

Test-SmokeFunction 'AnyDesk' 'Get-AnyDeskId: sin conf -> $null; con fixture -> ID' {
    $ErrorActionPreference = 'Stop'
    # rutas inexistentes -> $null (caso "AnyDesk no instalado", el de la PC de smoke).
    if ($null -ne (Get-AnyDeskId -ConfPaths @((Join-Path $env:TEMP 'pctk-no-existe\system.conf')))) { throw 'sin conf -> $null' }
    # fixture real: archivo temp con la clave.
    $tmp = Join-Path $env:TEMP ('pctk_ad_{0}.conf' -f ([guid]::NewGuid().ToString('N')))
    try {
        Set-Content -LiteralPath $tmp -Value @('ad.anynet.id=246813579', 'otra=cosa') -Encoding ASCII
        if ((Get-AnyDeskIdFromConf -ConfPath $tmp) -ne '246813579') { throw 'Get-AnyDeskIdFromConf roto' }
        if ((Get-AnyDeskId -ConfPaths @($tmp)) -ne '246813579')     { throw 'Get-AnyDeskId override roto' }
    } finally {
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}

# §24 capa de red — helpers de diagnóstico PUROS con fixtures 0/1/N adapters.
# La trampa StrictMode vive en EXACTAMENTE-1 (se desenrolla a escalar). El smoke
# corre con Set-StrictMode -Version Latest, así que ejercita el path real.
Test-SmokeFunction 'Network' 'Get-NetworkAdapterReport: 0/1/N + virtual excluido (StrictMode)' {
    $ErrorActionPreference = 'Stop'
    # 0 adapters -> vacío, sin tirar.
    if (@(Get-NetworkAdapterReport -Adapters @() -AdvByName @{}).Count -ne 0) { throw '0 adapters debe dar vacío' }

    # EXACTAMENTE 1 físico (Wi-Fi, sin EEE).
    $one = [PSCustomObject]@{ Name='Wi-Fi'; LinkSpeed='300 Mbps'; PhysicalMediaType='Native 802.11'; HardwareInterface=$true; DriverVersion='10.45'; DriverDate='2023-08-01' }
    $r1 = @(Get-NetworkAdapterReport -Adapters $one -AdvByName @{ 'Wi-Fi' = [PSCustomObject]@{ Eee=$null; InterruptModeration='1'; SpeedDuplex=$null } })
    if ($r1.Count -ne 1)                     { throw ("1 físico esperado; got {0}" -f $r1.Count) }
    if ($r1[0].Eee -ne 'n/d')                { throw ("Wi-Fi sin EEE -> n/d; got {0}" -f $r1[0].Eee) }
    if ($r1[0].InterruptModeration -ne 'on') { throw ("IM '1' -> on; got {0}" -f $r1[0].InterruptModeration) }
    if ($r1[0].LinkSuspect)                  { throw 'Wi-Fi 300Mbps no debe ser LinkSuspect' }

    # 1 físico + 1 virtual 802.3 (VBox/ZeroTier): el virtual NO entra (fix HW).
    $mix = @(
        [PSCustomObject]@{ Name='Ethernet';   LinkSpeed='100 Mbps'; PhysicalMediaType='802.3'; HardwareInterface=$true;  DriverVersion='9.1'; DriverDate='' },
        [PSCustomObject]@{ Name='Ethernet 3'; LinkSpeed='1 Gbps';   PhysicalMediaType='802.3'; HardwareInterface=$false; DriverVersion='';    DriverDate='' }
    )
    $rm = @(Get-NetworkAdapterReport -Adapters $mix -AdvByName @{ 'Ethernet' = [PSCustomObject]@{ Eee='1'; InterruptModeration='0'; SpeedDuplex='100 Mbps Full Duplex' } })
    if ($rm.Count -ne 1)                          { throw ("virtual debe excluirse; esperado 1, got {0}" -f $rm.Count) }
    if ($rm[0].Name -ne 'Ethernet')               { throw ("el físico es Ethernet; got {0}" -f $rm[0].Name) }
    if ($rm[0].Eee -ne 'on')                      { throw ("EEE '1' -> on; got {0}" -f $rm[0].Eee) }
    if (-not $rm[0].LinkSuspect)                  { throw 'Ethernet 100Mbps debe ser LinkSuspect' }
    if ($rm[0].SpeedDuplex -ne '100 Mbps Full Duplex') { throw 'SpeedDuplex passthrough roto' }

    # N físicos sin AdvByName -> EEE n/d, shape consistente.
    $many = @(
        [PSCustomObject]@{ Name='A'; LinkSpeed='1 Gbps';   PhysicalMediaType='802.3'; HardwareInterface=$true },
        [PSCustomObject]@{ Name='B'; LinkSpeed='1 Gbps';   PhysicalMediaType='802.3'; HardwareInterface=$true },
        [PSCustomObject]@{ Name='C'; LinkSpeed='2.5 Gbps'; PhysicalMediaType='802.3'; HardwareInterface=$true }
    )
    $rn = @(Get-NetworkAdapterReport -Adapters $many -AdvByName @{})
    if ($rn.Count -ne 3)        { throw ("3 físicos esperados; got {0}" -f $rn.Count) }
    foreach ($e in $rn) { if ($e.Eee -ne 'n/d') { throw 'sin AdvByName -> EEE n/d' } }
    if ($rn[2].LinkSuspect)     { throw '2.5 Gbps no es LinkSuspect' }
}

# §24 REGRESIÓN (gate Sandbox v2.3.0): el diagnóstico de red corre en un background
# job, que arranca en un runspace FRESCO sin las funciones del módulo. El bug:
# Start-NetworkDiagnosticsProcess solo serializaba Get-NetworkDiagnostics, no sus
# helpers (Get-NetworkAdapterReport -> ConvertTo-PowerPropState / Test-LinkSuspect
# -> ConvertTo-Mbps) -> CommandNotFoundException al recibir el job y crash de [A][5] D.
# El smoke previo probaba los helpers SUELTOS (existen en esta sesión), nunca el job.
# Este test ejercita el path real: corre el job y falla si reaparece el CommandNotFound.
Test-SmokeFunction 'Network' 'Start-NetworkDiagnosticsProcess: job serializa toda la clausura (no CommandNotFound)' {
    $job = Start-NetworkDiagnosticsProcess
    try {
        $null = Wait-Job -Job $job -Timeout 45
        $result = Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable jobErr
        # Firma del bug: cualquier CommandNotFound dentro del job (helper no serializado).
        [object[]] $cmdNotFound = @($jobErr | Where-Object {
            ($null -ne $_.FullyQualifiedErrorId -and $_.FullyQualifiedErrorId -match 'CommandNotFound') -or
            $_.Exception -is [System.Management.Automation.CommandNotFoundException]
        })
        if ($cmdNotFound.Count -gt 0) {
            throw ("job tiró CommandNotFound (helper no serializado): {0}" -f $cmdNotFound[0].Exception.Message)
        }
        # Con la clausura completa el job completa y devuelve el shape esperado.
        if ($job.State -eq 'Completed' -and $null -ne $result) {
            foreach ($p in 'TcpAutoTuning','Adapters','PingMs','DnsServers','NetworkThrottlingIndex') {
                if ($null -eq $result.PSObject.Properties[$p]) { throw ("falta prop '{0}' en el resultado del job" -f $p) }
            }
        }
    } finally {
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Network' 'ConvertTo-Mbps + Test-LinkSuspect + ConvertTo-PowerPropState' {
    $ErrorActionPreference = 'Stop'
    if ((ConvertTo-Mbps -LinkSpeed '1 Gbps')   -ne 1000) { throw '1 Gbps -> 1000' }
    if ((ConvertTo-Mbps -LinkSpeed '100 Mbps') -ne 100)  { throw '100 Mbps -> 100' }
    if ((ConvertTo-Mbps -LinkSpeed '2.5 Gbps') -ne 2500) { throw '2.5 Gbps -> 2500' }
    if ((ConvertTo-Mbps -LinkSpeed '')         -ne -1)   { throw 'vacío -> -1' }
    if ((ConvertTo-Mbps -LinkSpeed 'nonsense') -ne -1)   { throw 'basura -> -1' }
    if (-not (Test-LinkSuspect -MediaType '802.3' -LinkSpeed '100 Mbps')) { throw 'Eth 100 = suspect' }
    if (Test-LinkSuspect -MediaType '802.3' -LinkSpeed '1 Gbps')          { throw 'Eth 1Gbps no suspect' }
    if (Test-LinkSuspect -MediaType 'Native 802.11' -LinkSpeed '54 Mbps') { throw 'Wi-Fi no aplica heurística de cable' }
    if ((ConvertTo-PowerPropState -RegistryValue $null)      -ne 'n/d') { throw 'null -> n/d' }
    if ((ConvertTo-PowerPropState -RegistryValue '1')        -ne 'on')  { throw '1 -> on' }
    if ((ConvertTo-PowerPropState -RegistryValue '0')        -ne 'off') { throw '0 -> off' }
    if ((ConvertTo-PowerPropState -RegistryValue 'Enabled')  -ne 'on')  { throw 'Enabled -> on' }
}

# §24 3.B bufferbloat (delegado a waveform): grado PURO + baseline read-only.
Test-SmokeFunction 'Network' 'Get-BufferbloatGrade: umbrales A/B/C/F (puro)' {
    $ErrorActionPreference = 'Stop'
    if ((Get-BufferbloatGrade -DeltaMs -1)  -ne '?') { throw 'negativo -> ?' }
    if ((Get-BufferbloatGrade -DeltaMs 0)   -ne 'A') { throw '0 -> A' }
    if ((Get-BufferbloatGrade -DeltaMs 29)  -ne 'A') { throw '29 -> A' }
    if ((Get-BufferbloatGrade -DeltaMs 30)  -ne 'B') { throw '30 -> B' }
    if ((Get-BufferbloatGrade -DeltaMs 59)  -ne 'B') { throw '59 -> B' }
    if ((Get-BufferbloatGrade -DeltaMs 60)  -ne 'C') { throw '60 -> C' }
    if ((Get-BufferbloatGrade -DeltaMs 119) -ne 'C') { throw '119 -> C' }
    if ((Get-BufferbloatGrade -DeltaMs 120) -ne 'F') { throw '120 -> F' }
    if ((Get-BufferbloatGrade -DeltaMs 500) -ne 'F') { throw '500 -> F' }
}
Test-SmokeFunction 'Network' 'Get-NetworkBufferbloat: shape read-only (1 ping, StrictMode)' {
    $ErrorActionPreference = 'Stop'
    $bb = Get-NetworkBufferbloat -Count 1
    foreach ($p in @('Gateway','IdleAvgMs','IdleMaxMs','WaveformUrl')) {
        if ($null -eq $bb.PSObject.Properties[$p]) { throw ("falta campo {0}" -f $p) }
    }
    if ([string]::IsNullOrWhiteSpace($bb.Gateway)) { throw 'Gateway vacío' }
    if ($bb.WaveformUrl -notmatch 'waveform') { throw 'WaveformUrl roto' }
}

Test-SmokeFunction 'Privacy' 'Test-ShutUp10Available' { Test-ShutUp10Available }
Test-SmokeFunction 'Privacy' 'Get-ShutUp10Path'       { Get-ShutUp10Path }

Test-SmokeFunction 'StartupManager' 'Test-StartupSafeToDisable: updaters true; opcional/dejar/desconocido false' {
    $ErrorActionPreference = 'Stop'
    foreach ($n in @('GoogleUpdateTaskMachineCore','AdobeAAMUpdater','EqualizerAPO_Update','iTunesHelper','Apple Bonjour Service')) {
        if (-not (Test-StartupSafeToDisable -Name $n)) { throw ("'$n' deberia ser seguro-apagar (true)") }
    }
    foreach ($n in @('Discord','Steam','SecurityHealth','RtkAudUService','AnyDesk','ZxQ_nada_123','')) {
        if (Test-StartupSafeToDisable -Name $n) { throw ("'$n' NO deberia ser seguro-apagar (false)") }
    }
}
Test-SmokeFunction 'StartupManager' 'Get-StartupEntries' { Get-StartupEntries }

# §6.3: Set-StartupEntry early-return paths — entradas SINTETICAS, cero mutacion
Test-SmokeFunction 'StartupManager' 'Set-StartupEntry rechaza RunOnce' {
    $e = [PSCustomObject]@{ Name='x'; Enabled=$true; CanToggle=$false; Type='Registry'; ApprovedPath=$null; FilePath=$null }
    $r = Set-StartupEntry -Entry $e -Enabled $false
    if ($r.Success -ne $false) { throw ('Success debe ser $false para RunOnce; got {0}' -f $r.Success) }
}
Test-SmokeFunction 'StartupManager' 'Set-StartupEntry no-op si ya en estado' {
    $e = [PSCustomObject]@{ Name='x'; Enabled=$true; CanToggle=$true; Type='Registry'; ApprovedPath=$null; FilePath=$null }
    $r = Set-StartupEntry -Entry $e -Enabled $true
    if ($r.Success -ne $true)    { throw ('Success debe ser $true para no-op; got {0}' -f $r.Success) }
    if ($r.AlreadySet -ne $true) { throw ('AlreadySet debe ser $true para no-op; got {0}' -f $r.AlreadySet) }
}

Test-SmokeFunction 'Telemetry' 'Test-IsVirtualMachine' { Test-IsVirtualMachine }
Test-SmokeFunction 'Telemetry' 'Invoke-WithTimeout returns on time' {
    $r = Invoke-WithTimeout -ScriptBlock { 42 } -TimeoutSeconds 5
    if (-not $r.Ok) { throw ('Debe ser Ok=$true; Ok={0}' -f $r.Ok) }
    if ($r.TimedOut) { throw 'No debe ser TimedOut' }
    if ($r.Value[0] -ne 42) { throw ('Value[0] debe ser 42; got {0}' -f $r.Value[0]) }
}
Test-SmokeFunction 'Telemetry' 'Invoke-WithTimeout honors timeout' {
    # debe devolver envelope con TimedOut=$true sin colgar el smoke (~2s, no el sleep)
    $r = Invoke-WithTimeout -ScriptBlock { Start-Sleep 30; 'NO' } -TimeoutSeconds 2 -Default 'TIMEOUT'
    if (-not $r.TimedOut) { throw ('Debe ser TimedOut=$true; TimedOut={0}' -f $r.TimedOut) }
    if ($r.Ok) { throw 'No debe ser Ok=$true en timeout' }
    if ($r.Value[0] -ne 'TIMEOUT') { throw ('Value[0] debe ser TIMEOUT; got {0}' -f $r.Value[0]) }
}

$script:_snapshotResult = $null
Test-SmokeFunction 'Telemetry' 'Get-SystemSnapshot' {
    $script:_snapshotResult = Get-SystemSnapshot -Phase Pre
    $script:_snapshotResult
}
Test-SmokeFunction 'Telemetry' 'Snapshot has IsVirtualMachine field' {
    if ($null -eq $script:_snapshotResult) { throw 'Snapshot no disponible (test previo fallo)' }
    $script:_snapshotResult.PSObject.Properties['IsVirtualMachine'] | Out-Null
    if ($null -eq $script:_snapshotResult.PSObject.Properties['IsVirtualMachine']) {
        throw 'Campo IsVirtualMachine ausente en snapshot'
    }
    if ($null -eq $script:_snapshotResult.PSObject.Properties['VmVendor']) {
        throw 'Campo VmVendor ausente en snapshot'
    }
    if ($null -eq $script:_snapshotResult.PSObject.Properties['QueryTimings']) {
        throw 'Campo QueryTimings ausente en snapshot'
    }
}

# ─── #37: salud de bateria ────────────────────────────────────────────────────
# Win32_Battery devuelve DesignCapacity y FullChargeCapacity VACIAS en la mayoria
# de las notebooks (limitacion de esa clase WMI, no bug de PCTk), asi que la fila
# "Salud" del reporte [8] no salia nunca. Get-BatteryHealth encadena
# root\wmi -> powercfg /XML -> Win32_Battery.

Test-SmokeFunction 'Telemetry' '#37 _BatteryPercent: calculo normal' {
    # Medido en HW real (notebook de Mateo, 2026-08-07): 35380/45000 = 78.6%.
    $r = _BatteryPercent -Designed 45000 -Charged 35380
    if ($r -ne 78.6) { throw ('esperaba 78.6; got {0}' -f $r) }
}

Test-SmokeFunction 'Telemetry' '#37 _BatteryPercent: sin dato da null, NUNCA un numero' {
    # El guardrail de #37: si no hay dato, la fila se omite. Jamas un 100% por
    # defecto ni un numero inventado. El caso 'strings vacios' es literalmente lo
    # que devuelve Win32_Battery en la notebook de Mateo.
    foreach ($caso in @(
        @{ D = $null; C = 35380; Que = 'diseno null' },
        @{ D = 45000; C = $null; Que = 'carga null' },
        @{ D = 0;     C = 35380; Que = 'diseno cero' },
        @{ D = 45000; C = 0;     Que = 'carga cero' },
        @{ D = '';    C = '';    Que = 'strings vacios (lo que da Win32_Battery)' },
        @{ D = 'ab';  C = 'cd';  Que = 'no numerico' },
        @{ D = 100;   C = 900;   Que = 'ratio absurdo: unidades que no cierran' }
    )) {
        $r = _BatteryPercent -Designed $caso.D -Charged $caso.C
        if ($null -ne $r) { throw ('{0}: esperaba null; got {1}' -f $caso.Que, $r) }
    }
}

Test-SmokeFunction 'Telemetry' '#37 _BatteryPercent: bateria nueva se acota a 100' {
    # Una bateria que carga MAS que su diseno esta sana al 100%. Un "103%" en el
    # reporte del cliente se lee como error del toolkit.
    $r = _BatteryPercent -Designed 45000 -Charged 46500
    if ($r -ne 100) { throw ('esperaba 100; got {0}' -f $r) }
}

Test-SmokeFunction 'Telemetry' '#37 Get-BatteryHealth: shape o null, bajo EAP=Stop' {
    # EAP=Stop espeja main.ps1. powercfg es exe NATIVO y ahi su stderr es
    # TERMINANTE (ver CLAUDE.md); si la neutralizacion local se cae, esto lo caza.
    # En desktop o Sandbox no hay bateria: $null es una respuesta valida.
    $ErrorActionPreference = 'Stop'
    [object] $h = Get-BatteryHealth -TimeoutSeconds 2
    if ($null -eq $h) { return }

    foreach ($campo in @('Percent', 'Source', 'DesignedMwh', 'FullChargedMwh', 'CycleCount')) {
        if ($null -eq $h.PSObject.Properties[$campo]) { throw ('falta el campo {0}' -f $campo) }
    }
    if ($h.Percent -le 0 -or $h.Percent -gt 100) { throw ('Percent fuera de rango: {0}' -f $h.Percent) }
    if ($h.Source -notin @('root\wmi', 'powercfg', 'Win32_Battery')) {
        throw ('Source desconocido: {0}' -f $h.Source)
    }
}

Test-SmokeFunction 'Telemetry' '#37 el snapshot expone HealthSource y CycleCount' {
    if ($null -eq $script:_snapshotResult) { throw 'Snapshot no disponible (test previo fallo)' }
    [object] $bat = $script:_snapshotResult.Battery
    if ($null -eq $bat) { return }   # desktop sin bateria: valido

    foreach ($campo in @('ChargePercent', 'HealthPercent', 'HealthSource', 'CycleCount', 'Status')) {
        if ($null -eq $bat.PSObject.Properties[$campo]) {
            throw ('falta el campo {0} en Battery' -f $campo)
        }
    }
}

Test-SmokeFunction 'RawAudit' '#37 snapshot VIEJO (sin los campos nuevos) no rompe bajo StrictMode' {
    # Pasa de verdad: el toolkit se actualiza entre el PRE y el POST de un mismo
    # service, o se abre un snapshot guardado hace semanas. Ese Battery tiene
    # SOLO 3 campos, y leer HealthSource/CycleCount directo sobre el bajo
    # StrictMode tira PropertyNotFoundStrict. Se ejercita el HANDLER que arma el
    # informe, no la lectura suelta de la propiedad.
    $ErrorActionPreference = 'Stop'
    if ($null -eq $script:_snapshotResult) { $script:_snapshotResult = Get-SystemSnapshot -Phase Pre }

    [PSCustomObject] $viejo = $script:_snapshotResult.PSObject.Copy()
    $viejo.Battery = [PSCustomObject]@{
        ChargePercent = 59
        HealthPercent = $null
        Status        = 'AC'
    }

    [object] $r = New-RawAuditReport -Snapshot $viejo
    try {
        if (-not $r.Success) { throw 'New-RawAuditReport fallo con un snapshot viejo' }
        [string] $body = Get-Content -LiteralPath $r.FilePath -Raw
        if ($body -notmatch 'Charge %')  { throw 'no renderizo la seccion BATTERY' }
        if ($body -match 'Health src')   { throw 'inventó "Health src" en un snapshot que no lo trae' }
        if ($body -match 'Ciclos')       { throw 'inventó "Ciclos" en un snapshot que no lo trae' }
    } finally {
        if ($r.FilePath -and (Test-Path -LiteralPath $r.FilePath)) {
            Remove-Item -LiteralPath $r.FilePath -Force -ErrorAction SilentlyContinue
        }
    }
}

Test-SmokeFunction 'RawAudit' '#37 snapshot NUEVO muestra la fuente y los ciclos' {
    $ErrorActionPreference = 'Stop'
    if ($null -eq $script:_snapshotResult) { $script:_snapshotResult = Get-SystemSnapshot -Phase Pre }

    [PSCustomObject] $nuevo = $script:_snapshotResult.PSObject.Copy()
    $nuevo.Battery = [PSCustomObject]@{
        ChargePercent = 99
        HealthPercent = 78.6
        HealthSource  = 'powercfg'
        CycleCount    = 817
        Status        = 'AC'
    }

    [object] $r = New-RawAuditReport -Snapshot $nuevo
    try {
        if (-not $r.Success) { throw 'New-RawAuditReport fallo con un snapshot nuevo' }
        [string] $body = Get-Content -LiteralPath $r.FilePath -Raw
        if ($body -notmatch '78[.,]6')  { throw 'no renderizo la salud (78.6)' }
        if ($body -notmatch 'powercfg') { throw 'no renderizo la fuente del dato' }
        if ($body -notmatch '817')      { throw 'no renderizo los ciclos' }
    } finally {
        if ($r.FilePath -and (Test-Path -LiteralPath $r.FilePath)) {
            Remove-Item -LiteralPath $r.FilePath -Force -ErrorAction SilentlyContinue
        }
    }
}

Test-SmokeFunction 'ToolkitSupport' 'Get-WindowsUpdateStatus' {
    Get-WindowsUpdateStatus -IsLtsc $false
}
Test-SmokeFunction 'ToolkitSupport' 'Convert-ToolkitDateDisplay' {
    Convert-ToolkitDateDisplay -Value (Get-Date)
}

# ─── ProfileEngine v2.0: 3 recetas auto (read-only: path + import/validate) ──
# v2.0 consolido los 12 archivos (4 use-cases x 3 tiers) en 3 archivos
# (generic/work/multimedia), eliminando _tier del JSON. Office+study fusionados
# a 'work'. Multimedia_high (Full visuals = bug) fixeado a Balanced.
Test-SmokeFunction 'ProfileEngine' 'Get-AutoProfilePath'  { Get-AutoProfilePath -UseCase generic }
Test-SmokeFunction 'ProfileEngine' 'Import generic'       { Import-AutoProfile -Path (Get-AutoProfilePath -UseCase generic) }
Test-SmokeFunction 'ProfileEngine' 'Import work'          { Import-AutoProfile -Path (Get-AutoProfilePath -UseCase work) }
Test-SmokeFunction 'ProfileEngine' 'Import multimedia'    { Import-AutoProfile -Path (Get-AutoProfilePath -UseCase multimedia) }

# ─── Stage 0 new modules (read-only paths only) ───────────────────────────────
Test-SmokeFunction 'CoreIsolation' 'Get-CoreIsolationStatus' { Get-CoreIsolationStatus }

Test-SmokeFunction 'UsbPower' 'Get-UsbSelectiveSuspendStatus' { Get-UsbSelectiveSuspendStatus }

Test-SmokeFunction 'Hags' 'Get-HagsStatus' { Get-HagsStatus }

Test-SmokeFunction 'Wsl' 'Test-WslAvailable' { Test-WslAvailable }
Test-SmokeFunction 'Wsl' 'Get-WslConfig'     { Get-WslConfig }
Test-SmokeFunction 'Wsl' 'New-WslConfig (Default)' { New-WslConfig -Preset Default }
Test-SmokeFunction 'Wsl' 'New-WslConfig (Gaming)'  { New-WslConfig -Preset Gaming }
Test-SmokeFunction 'Wsl' 'New-WslConfig (DevHeavy)' { New-WslConfig -Preset DevHeavy }

# Stage 4 — read-only (no mutan): editor/IO de recetas nombradas + helpers toggle
Test-SmokeFunction 'NamedProfileEditor' 'Get-NamedProfileDir'  { Get-NamedProfileDir }
Test-SmokeFunction 'NamedProfileEditor' 'Get-NamedProfileList' { Get-NamedProfileList }
Test-SmokeFunction 'NamedProfileEditor' 'Import/validate _sample' { Import-NamedProfile -Path (Join-Path (Get-NamedProfileDir) '_sample.json') }
# Regresion Bug2 (v2.0.1): Add-Tweak escribia $script:gt -> crash StrictMode al
# 1er toggle; ademas 410/438 leian $gt local -> receta vacia. Read-only: el
# builder solo construye/retorna un objeto (Get-*Status son deteccion).
# Shadow de Read-Host (funcion local) -> headless: 'f' hace toggles 'off'.
Test-SmokeFunction 'NamedProfileEditor' 'New-NamedProfileInteractive escribe gaming_tweaks' {
    function Read-Host { 'f' }
    $p = New-NamedProfileInteractive -MachineProfile (Get-MachineProfile)
    if ($null -eq $p) { throw 'New-NamedProfileInteractive devolvio $null' }
    $gtp = $p.PSObject.Properties['gaming_tweaks']
    if ($null -eq $gtp) { throw 'falta gaming_tweaks en la receta' }
    $hv = $gtp.Value.PSObject.Properties['hvci']
    if ($null -eq $hv -or [string]$hv.Value -ne 'off') {
        throw ("gaming_tweaks.hvci esperado 'off'; got {0}" -f $(if ($hv) { $hv.Value } else { '(ausente)' }))
    }
}
Test-SmokeFunction 'Performance' 'Get-GameModeStatus' { Get-GameModeStatus }
Test-SmokeFunction 'Privacy' 'Get-CustomDefenderExclusions' { Get-CustomDefenderExclusions }
Test-SmokeFunction 'Privacy' 'Get-DefenderScanSchedule (read-only)' { $null = Get-DefenderScanSchedule }
Test-SmokeFunction 'Privacy' 'Set-DefenderScanSchedule definida (no se ejecuta: muta Defender)' {
    if (-not (Get-Command Set-DefenderScanSchedule -ErrorAction SilentlyContinue)) { throw 'Set-DefenderScanSchedule no definida' }
}
Test-SmokeFunction 'Router' 'Invoke-ActionDefenderScan definida ([A][19])' {
    if (-not (Get-Command Invoke-ActionDefenderScan -ErrorAction SilentlyContinue)) { throw 'Invoke-ActionDefenderScan no definida' }
}

# ─── #54 (A): diagnostico de Defender en 4 pasos (solo lectura) ──────────────
# (a) calculo puro con numeros fijos (los medidos el 26-08: 74 min en 82,4 h = 0,094 % con 16 cores).
Test-SmokeFunction 'DefenderDiag' 'paso 4: 74 min en 82,4 h con 1 core = ~1,5 %' {
    [double] $p = Get-DefenderCpuShare -CpuSeconds (74 * 60) -WallSeconds (82.4 * 3600) -Cores 1
    if ([math]::Abs($p - 1.4968) -gt 0.001) { throw ('esperaba ~1.497, dio {0}' -f $p) }
}
Test-SmokeFunction 'DefenderDiag' 'paso 4: 74 min en 82,4 h con 16 cores = ~0,094 % (se divide por cores)' {
    [double] $p = Get-DefenderCpuShare -CpuSeconds (74 * 60) -WallSeconds (82.4 * 3600) -Cores 16
    if ([math]::Abs($p - 0.0936) -gt 0.0005) { throw ('esperaba ~0.094, dio {0}' -f $p) }
}
Test-SmokeFunction 'DefenderDiag' 'paso 3: delta de CPU / (pared x cores): 10 s en 20 s con 4 cores = 12,5 %' {
    [double] $p = Get-DefenderCpuShare -CpuSeconds 10 -WallSeconds 20 -Cores 4
    if ([math]::Abs($p - 12.5) -gt 0.0001) { throw ('esperaba 12.5, dio {0}' -f $p) }
    if ((Get-DefenderCpuShare -CpuSeconds 10 -WallSeconds 0 -Cores 4) -ne 0) { throw 'pared 0 debe dar 0, no dividir' }
}
Test-SmokeFunction 'DefenderDiag' 'linea del paso 4: formato exacto, cultura invariante (aunque el hilo sea es-AR)' {
    [System.Globalization.CultureInfo] $prev = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('es-AR')
        [string] $l = Get-DefenderDiagUptimeLine -CpuMinutes 74 -UptimeHours 82.4 -Cores 16
        [string] $want = '74.0 min de CPU en 82.4 h de uptime = 0.094 % del CPU entero (16 cores logicos)'
        if ($l -ne $want) { throw ('linea: "{0}" (esperaba "{1}")' -f $l, $want) }
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $prev }
}
Test-SmokeFunction 'DefenderDiag' 'paso 2: lectura user-heavy / kernel-heavy / motivo del 1002' {
    if ((Get-DefenderUserKernelReading -UserMinutes 65.7 -KernelMinutes 8.3) -notmatch '^user-heavy') { throw 'el caso medido (65,7/8,3) debe ser user-heavy' }
    if ((Get-DefenderUserKernelReading -UserMinutes 2 -KernelMinutes 8) -notmatch '^kernel-heavy') { throw 'kernel-heavy no detectado' }
    [string] $r = Get-DefenderStopReason -Message ("Se detuvo el examen.`r`n Id.: {ABC}`r`n Motivo de detencion: Examen omitido por bateria")
    if ($r -ne 'Examen omitido por bateria') { throw ('motivo: "{0}"' -f $r) }
    [string] $r2 = Get-DefenderEventReason -EventRecord ([PSCustomObject]@{ Message = "x`r`n Motivo: del mensaje" })   # sin Properties -> plan B
    if ($r2 -ne 'del mensaje') { throw ('plan B: "{0}"' -f $r2) }
}

# Fixture del handler: Defender "disponible" con datos fijos. Todo lo que sale de la maquina
# (Get-MpComputerStatus, Get-WinEvent, Get-CimInstance, las dos cargas) va sombreado.
# (b) EL HANDLER, no la funcion pura, bajo StrictMode Latest + EAP=Stop (espejo de main.ps1).
Test-SmokeFunction 'DefenderDiag' 'handler Invoke-ActionDefenderScan "M": .txt con la linea del paso 4 + audit (StrictMode+Stop)' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-smoke-ddiag-b-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $root
    $script:DdAudit = [System.Collections.Generic.List[string]]::new()
    $script:DdLoads = [System.Collections.Generic.List[string]]::new()
    function Read-Host { param([object] $Prompt) return 'M' }
    function Start-Sleep { param($Seconds, $Milliseconds) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:DdAudit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }
    function Get-MpComputerStatus { [CmdletBinding()] param() [PSCustomObject]@{ AMServiceEnabled = $true; QuickScanEndTime = (Get-Date).AddHours(-3); FullScanEndTime = (Get-Date).AddDays(-9); FullScanAge = [uint32]9 } }
    # UN solo evento (coleccion de 1 elemento: el caso que rompe StrictMode si se desenrolla).
    # Forma real medida en la PC de Mateo: Message pegado en una linea con adornos; el motivo limpio es la ULTIMA Properties.
    function Get-WinEvent {
        [CmdletBinding()] param($FilterHashtable)
        [object[]] $pp = @(1..11 | ForEach-Object { [PSCustomObject]@{ Value = ('p' + $_) } }) + @([PSCustomObject]@{ Value = 'Scan skipped (on battery)' })
        [PSCustomObject]@{ Id = 1002; TimeCreated = (Get-Date).AddHours(-1); Message = '%a Scan ID:%b{X}%c %d Stop Reason:%eXXXX garbled'; Properties = $pp }
    }
    function Get-CimInstance {
        [CmdletBinding()] param($ClassName, $Filter)
        if ($ClassName -eq 'Win32_Process') {
            return [PSCustomObject]@{ UserModeTime = [uint64]39420000000; KernelModeTime = [uint64]4980000000; CreationDate = (Get-Date).AddHours(-82.4) }
        }
        if ($ClassName -eq 'Win32_OperatingSystem') { return [PSCustomObject]@{ LastBootUpTime = (Get-Date).AddHours(-82.4) } }
        throw ('Get-CimInstance inesperado: {0}' -f $ClassName)
    }
    function Invoke-DefenderDiagFileLoad { param($TempRoot, $Count) $script:DdLoads.Add('files:' + $TempRoot); return '' }
    function Invoke-DefenderDiagScriptLoad { param($Count) $script:DdLoads.Add('scripts') }
    try {
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $root -TempRootOverride $root
        [object[]] $txts = @(Get-ChildItem -LiteralPath (Join-Path $root 'defender') -Filter 'diagnostico_*.txt' -File)
        if ($txts.Count -ne 1) { throw ('esperaba 1 diagnostico_*.txt, hay {0}' -f $txts.Count) }
        [string] $txt = [System.IO.File]::ReadAllText($txts[0].FullName)
        [int] $cores = [Environment]::ProcessorCount
        [string] $wantHead = '74.0 min de CPU en 82.4 h de uptime = '
        if (-not $txt.Contains($wantHead)) { throw ('el .txt no trae la linea del paso 4 ("{0}")' -f $wantHead) }
        if (-not $txt.Contains(('({0} cores logicos)' -f $cores))) { throw 'la linea del paso 4 no lleva los cores' }
        if (-not $txt.Contains('Scan skipped (on battery)')) { throw 'falta el motivo literal del 1002' }
        if ($script:DdLoads.Count -ne 2 -or $script:DdLoads[0] -ne ('files:' + $root)) { throw ('cargas: {0}' -f ($script:DdLoads -join ',')) }
        [string[]] $au = @($script:DdAudit | Where-Object { $_ -like 'Defender.Diag|Success|*' })
        if ($au.Count -ne 1 -or -not $au[0].Contains('74.0 min de CPU')) { throw ('audit: {0}' -f ($script:DdAudit -join ' // ')) }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# (c) Defender no disponible (AV de terceros): el handler no revienta y reporta Skipped.
Test-SmokeFunction 'DefenderDiag' 'handler "M" con Defender no disponible: Skipped, sin crash, audit Info' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-smoke-ddiag-c-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $root
    $script:DdAudit = [System.Collections.Generic.List[string]]::new()
    function Read-Host { param([object] $Prompt) return 'M' }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:DdAudit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }
    function Get-MpComputerStatus { [CmdletBinding()] param() throw 'Defender no esta instalado / hay otro AV' }
    function Get-WinEvent { [CmdletBinding()] param($FilterHashtable) throw 'no debia leer eventos sin Defender' }
    function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) throw 'no debia leer CIM sin Defender' }
    function Invoke-DefenderDiagFileLoad { param($TempRoot, $Count) throw 'no debia cargar sin Defender' }
    function Invoke-DefenderDiagScriptLoad { param($Count) throw 'no debia cargar sin Defender' }
    try {
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $root -TempRootOverride $root
        [object[]] $txts = @(Get-ChildItem -LiteralPath (Join-Path $root 'defender') -Filter 'diagnostico_*.txt' -File)
        if ($txts.Count -ne 1) { throw ('esperaba 1 diagnostico_*.txt, hay {0}' -f $txts.Count) }
        [string] $txt = [System.IO.File]::ReadAllText($txts[0].FullName)
        [int] $nSkip = ([regex]::Matches($txt, 'Skipped')).Count
        if ($nSkip -ne 4) { throw ('esperaba 4 pasos Skipped, hay {0}' -f $nSkip) }
        if ($script:DdAudit -notcontains 'Defender.Diag|Info|skipped: defender no disponible') { throw ('audit: {0}' -f ($script:DdAudit -join ' // ')) }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# (d) guard POR CARPETA: ninguna receta auto gana exclusiones (pin; pasa contra master).
Test-SmokeFunction 'DefenderDiag' 'recetas auto/: ninguna tiene defender_exclusions (guard por carpeta, piso >= 1)' {
    [object[]] $autos = @(Get-ChildItem -Path (Join-Path $repoRoot 'data\profiles\auto') -Filter '*.json' -File)
    if ($autos.Count -lt 1) { throw 'la carpeta auto/ no tiene JSON: el guard quedaria vacuo' }
    foreach ($a in $autos) {
        if ([System.IO.File]::ReadAllText($a.FullName) -match 'defender_exclusions') { throw ('{0} tiene defender_exclusions' -f $a.Name) }
    }
}

# (e) la carga del paso 3 borra SOLO la carpeta que creo.
Test-SmokeFunction 'DefenderDiag' 'carga de archivos: borra SOLO su carpeta (un centinela al lado sobrevive)' {
    [string] $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-smoke-ddiag-e-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $tmp
    [string] $sentinel = Join-Path $tmp 'centinela.txt'
    [System.IO.File]::WriteAllText($sentinel, 'no me borres')
    [string] $sentinelDir = Join-Path $tmp 'pctk-defdiag-ajena'   # misma familia de nombre, NO la creo la carga
    $null = New-Item -ItemType Directory -Path $sentinelDir
    try {
        [string] $used = Invoke-DefenderDiagFileLoad -TempRoot $tmp -Count 30
        if ([string]::IsNullOrEmpty($used) -or (Test-Path -LiteralPath $used)) { throw 'la carpeta de la carga no se borro' }
        if (-not (Test-Path -LiteralPath $sentinel)) { throw 'borro el centinela' }
        if (-not (Test-Path -LiteralPath $sentinelDir)) { throw 'borro una carpeta pctk-defdiag-* que no era suya (borrado por patron)' }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- #54 (B)+(C): rutas caras de Defender por grabacion real + menu de exclusiones medidas ---
# Shadows POR DEFECTO de la categoria: lo que muta o graba Defender TIRA en el smoke. Cada test pone
# el suyo encima. Si un dia el smoke corre elevado, que falle, no que excluya.
function New-MpPerformanceRecording { [CmdletBinding()] param($RecordTo, $Seconds) throw 'llamada real prohibida en el smoke: New-MpPerformanceRecording' }
function Get-MpPerformanceReport    { [CmdletBinding()] param($Path, $TopPaths, $TopPathsDepth, $TopExtensions, [switch] $Raw) throw 'llamada real prohibida en el smoke: Get-MpPerformanceReport' }
function Add-MpPreference           { [CmdletBinding()] param($ExclusionPath) throw 'llamada real prohibida en el smoke: Add-MpPreference' }
function Remove-MpPreference        { [CmdletBinding()] param($ExclusionPath) throw 'llamada real prohibida en el smoke: Remove-MpPreference' }

# (a) funcion pura "se ofrece / por que" con raices fijas.
Test-SmokeFunction 'DefenderPaths' 'se ofrece o no: tabla de reglas (Windows, raices, perfil, TEMP, Descargas, ancestros, ya excluida)' {
    Set-StrictMode -Version Latest
    $roots = @{
        WindowsDir      = 'C:\Windows'
        ProgramFilesDir = @('C:\Program Files', 'C:\Program Files (x86)')
        UserProfile     = 'C:\Users\x'
        TempDir         = @('C:\Users\x\AppData\Local\Temp', 'C:\Windows\Temp')
        DownloadsDir    = 'C:\Users\x\Downloads'
    }
    $table = @(
        @('C:\Windows\System32', $false), @('C:\Program Files', $false), @('C:\Program Files\Steam', $true),
        @('C:\Users\x', $false), @('C:\Users\x\Documents\Dev', $true), @('C:\Users\x\Downloads\algo', $false),
        @('C:\Users\x\AppData\Local\Temp\algo', $false), @('C:\', $false), @('C:\Users', $false),
        @('c:\users\X\documents\dev\', $true), @('C:\Users\x\AppData\Local', $false), @('D:\', $false), @('D:\Games', $true),
        @('Dev', $false), @('Documents\Dev', $false)
    )
    foreach ($row in $table) {
        $r = Test-DefenderPathOfferable -Path $row[0] @roots -ExcludedPath @()
        if ([bool]$r.Offerable -ne [bool]$row[1]) { throw ('{0}: esperaba Offerable={1}, dio {2} ({3})' -f $row[0], $row[1], $r.Offerable, $r.Reason) }
        if (-not $r.Offerable -and [string]::IsNullOrWhiteSpace([string]$r.Reason)) { throw ('{0}: no ofrecible sin motivo' -f $row[0]) }
    }
    $ex = Test-DefenderPathOfferable -Path 'c:\users\X\documents\dev\src' @roots -ExcludedPath @('C:\Users\x\Documents\Dev')
    if ($ex.Offerable -or $ex.Reason -notmatch 'ya excluida') { throw ('adentro de una exclusion existente: {0}/{1}' -f $ex.Offerable, $ex.Reason) }
    # Descargas redirigida: la known folder Y la del perfil quedan protegidas, y su ancestro tambien.
    $roots.DownloadsDir = @('D:\Descargas')
    foreach ($row in @(@('D:\Descargas\iso', $false), @('C:\Users\x\Downloads', $false), @('D:\Juegos', $true))) {
        $r = Test-DefenderPathOfferable -Path $row[0] @roots -ExcludedPath @()
        if ([bool]$r.Offerable -ne [bool]$row[1]) { throw ('Descargas redirigida, {0}: esperaba Offerable={1}, dio {2} ({3})' -f $row[0], $row[1], $r.Offerable, $r.Reason) }
    }
}

# (b) funcion pura reporte -> filas, con UN solo elemento (StrictMode) y con varios.
Test-SmokeFunction 'DefenderPaths' 'reporte -Raw -> filas: 1 solo elemento, varios, orden por costo, % suma 100, ms promedio, extensiones' {
    Set-StrictMode -Version Latest
    [System.Globalization.CultureInfo] $prev = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('es-AR')
        $one = [PSCustomObject]@{
            TopPaths      = [PSCustomObject]@{ Path = 'D:\Proyectos\Dev'; Count = 2000; TotalDuration = [int64]200000000 }
            TopExtensions = [PSCustomObject]@{ Extension = '.md'; Count = 495; TotalDuration = [int64]48510000 }
        }
        $p1 = ConvertFrom-DefenderPerfReport -Report $one
        if (@($p1.Rows).Count -ne 1 -or @($p1.Extensions).Count -ne 1) { throw 'un solo elemento debe dar 1 fila y 1 extension' }
        if ([math]::Abs($p1.Rows[0].Percent - 100) -gt 0.001) { throw 'con 1 fila el % debe ser 100' }
        if ([math]::Abs($p1.Rows[0].AvgMs - 10) -gt 0.001) { throw ('ms promedio: {0}' -f $p1.Rows[0].AvgMs) }
        $many = [PSCustomObject]@{
            TopPaths = @(
                [PSCustomObject]@{ Path = 'C:\Windows\System32'; Count = 100; TotalDuration = [int64]50000000 },
                [PSCustomObject]@{ Path = 'D:\Proyectos\Dev'; Count = 2000; TotalDuration = [int64]200000000 },
                [PSCustomObject]@{ Path = 'C:\Program Files\Steam'; Count = 10; TotalDuration = [int64]40000000 })
            TopExtensions = @(
                [PSCustomObject]@{ Extension = '.ts'; Count = 370; TotalDuration = [int64]46250000 },
                [PSCustomObject]@{ Extension = '.md'; Count = 495; TotalDuration = [int64]48510000 })
        }
        $p = ConvertFrom-DefenderPerfReport -Report $many
        [object[]] $rows = @($p.Rows)
        if ($rows.Count -ne 3 -or $rows[0].Path -ne 'D:\Proyectos\Dev') { throw 'filas no ordenadas por costo' }
        if ([math]::Abs($rows[0].Percent - 68.9655) -gt 0.01) { throw ('% fila 1: {0}' -f $rows[0].Percent) }
        [double] $sum = 0
        foreach ($r in $rows) { $sum += $r.Percent }
        if ([math]::Abs($sum - 100) -gt 0.001) { throw ('los % suman {0}, no 100' -f $sum) }
        if ([math]::Abs($rows[1].AvgMs - 50) -gt 0.001) { throw ('ms promedio de Windows/Steam: {0}' -f $rows[1].AvgMs) }
        [object[]] $ext = @($p.Extensions)
        if ($ext.Count -ne 2 -or $ext[0].Extension -ne '.md' -or [math]::Abs($ext[0].AvgMs - 9.8) -gt 0.001) { throw 'extensiones mal ordenadas o ms promedio mal' }
        [string] $line = Format-DefenderPathsExtLine -Extensions $ext
        if ($line -notmatch '\.md' -or $line -notmatch '9\.8') { throw ('linea de extensiones (cultura invariante): "{0}"' -f $line) }
        $empty = ConvertFrom-DefenderPerfReport -Report ([PSCustomObject]@{})
        if (@($empty.Rows).Count -ne 0) { throw 'reporte sin TopPaths debe dar 0 filas' }
        # Arbol (Folder[] por nodo, forma de ConvertTo-DefenderScannedPathsStats): filas = HOJAS, y un
        # hijo con ruta relativa se cuelga del padre. El padre (C:\Users\x) no es fila.
        $tree = [PSCustomObject]@{ TopPaths = [PSCustomObject]@{ Path = 'C:\Users\x'; Count = 300; TotalDuration = [int64]60000000; Folder = @(
            [PSCustomObject]@{ Path = 'C:\Users\x\Documents'; Count = 200; TotalDuration = [int64]40000000; Folder = [PSCustomObject]@{ Path = 'C:\Users\x\Documents\Dev'; Count = 200; TotalDuration = [int64]40000000 } },
            [PSCustomObject]@{ Path = 'Juegos'; Count = 100; TotalDuration = [int64]20000000 }) } }
        [object[]] $tr = @((ConvertFrom-DefenderPerfReport -Report $tree).Rows)
        [string] $trPaths = (@($tr | ForEach-Object { $_.Path }) -join ';')
        if ($trPaths -ne 'C:\Users\x\Documents\Dev;C:\Users\x\Juegos') { throw ('arbol -> hojas: [{0}]' -f $trPaths) }
        if ([math]::Abs($tr[0].Percent - 66.6667) -gt 0.01 -or $tr[0].Count -ne 200) { throw ('arbol: % o archivos de la hoja: {0} / {1}' -f $tr[0].Percent, $tr[0].Count) }
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $prev }
}

# (b2) #54 gate HW 20-10: la fila ofrecible es una CARPETA; un archivo (o un temporal ya borrado) sube a su padre.
Test-SmokeFunction 'DefenderPaths' 'filas -> carpetas: archivo sube al padre, mismo padre se suma, padre-fila se combina, sin padre queda, 1 sola fila' {
    Set-StrictMode -Version Latest
    $folders = @('c:\data', 'c:\data\proj', 'c:\data\otra')
    $isFolder = { param($p) $folders -contains ([string]$p).TrimEnd('\').ToLowerInvariant() }
    function New-Row { param($p, $c, $ms) [PSCustomObject]@{ Path = $p; Count = [int64]$c; TotalMs = [double]$ms; AvgMs = 0.0; Percent = 0.0 } }
    $in = @(
        (New-Row 'C:\Data\proj\a.txt' 10 100),
        (New-Row 'C:\Data\proj\b.txt' 20 300),
        (New-Row 'C:\Data\otra' 5 100),
        (New-Row 'C:\Data\otra\gone.tmp' 5 100),
        (New-Row 'Z:\nada\x.bin' 1 150))
    [object[]] $out = @(Merge-DefenderPathRowsToFolders -Rows $in -IsFolder $isFolder)
    if ($out.Count -ne 3) { throw ('esperaba 3 filas, hay {0}: {1}' -f $out.Count, (@($out | ForEach-Object { $_.Path }) -join ';')) }
    [string] $order = (@($out | ForEach-Object { $_.Path }) -join ';')
    if ($order -ne 'C:\Data\proj;C:\Data\otra;Z:\nada\x.bin') { throw ('orden/rutas: {0}' -f $order) }
    if ($out[0].Count -ne 30 -or [math]::Abs($out[0].TotalMs - 400) -gt 0.001 -or [math]::Abs($out[0].AvgMs - (400 / 30)) -gt 0.001) { throw 'proj: suma de Count/TotalMs/AvgMs mal' }
    if ($out[1].Count -ne 10 -or [math]::Abs($out[1].TotalMs - 200) -gt 0.001) { throw 'otra: la fila-padre y el hijo no se combinaron' }
    [double] $sum = 0
    foreach ($r in $out) { $sum += $r.Percent }
    if ([math]::Abs($sum - 100) -gt 0.001 -or [math]::Abs($out[0].Percent - (400 / 750 * 100)) -gt 0.001) { throw ('Percent: suma {0}, fila 1 {1}' -f $sum, $out[0].Percent) }
    [object[]] $one = @(Merge-DefenderPathRowsToFolders -Rows @((New-Row 'C:\Data\proj\a.txt' 3 30)) -IsFolder $isFolder)
    if ($one.Count -ne 1 -or $one[0].Path -ne 'C:\Data\proj' -or [math]::Abs($one[0].Percent - 100) -gt 0.001) { throw 'una sola fila: debe subir al padre con 100 %' }
    [object[]] $none = @(Merge-DefenderPathRowsToFolders -Rows @() -IsFolder $isFolder)
    if ($none.Count -ne 0) { throw 'sin filas debe dar 0' }
}

# Fixture compartida de los tests del handler: se dot-sourcea dentro de cada test.
$script:DpSetup = {
    $script:DpAnswers = [System.Collections.Generic.Queue[string]]::new()
    $script:DpAudit   = [System.Collections.Generic.List[string]]::new()
    $script:DpAdded   = [System.Collections.Generic.List[string]]::new()
    $script:DpRecCalls = 0
    $script:DpEtl     = ''
    $script:DpAdmin   = $true
    $script:DpRecThrow = $false
    function Read-Host { param([object] $Prompt) if ($script:DpAnswers.Count -eq 0) { throw 'Read-Host sin respuesta en cola' }; return $script:DpAnswers.Dequeue() }
    function Start-Sleep { param($Seconds, $Milliseconds) }
    function Test-DefenderPathsElevated { return $script:DpAdmin }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:DpAudit.Add(('{0}|{1}|{2}|{3}' -f $Action, $Status, $Summary, ($Details | ConvertTo-Json -Depth 8 -Compress))) }
    function Get-MpComputerStatus { [CmdletBinding()] param() [PSCustomObject]@{ AMServiceEnabled = $true } }
    function Get-MpPreference { [CmdletBinding()] param() [PSCustomObject]@{ ExclusionPath = @() } }
    function Add-MpPreference { [CmdletBinding()] param($ExclusionPath) $script:DpAdded.Add([string]$ExclusionPath) }
    function New-MpPerformanceRecording {
        [CmdletBinding()] param($RecordTo, $Seconds)
        $script:DpRecCalls++
        $script:DpEtl = [string]$RecordTo
        if ($script:DpRecThrow) { throw 'grabacion fallo (simulado)' }
        [System.IO.File]::WriteAllText($RecordTo, 'etl falso')
        # Espejo del real: llama a wpr.exe -start/-stop sin capturar, su stdout sale al pipeline
        # (MSFT_MpPerformanceRecording.psm1). Gate HW 20-10: rompia `$cap.Ok` bajo StrictMode.
        'Microsoft Windows Performance Recorder Version 10.0 (simulado)'
        'The trace was successfully saved.'
    }
    function Get-MpPerformanceReport {
        [CmdletBinding()] param($Path, $TopPaths, $TopPathsDepth, $TopExtensions, [switch] $Raw)
        if (-not (Test-Path -LiteralPath $Path)) { throw 'el .etl no existe al pedir el reporte' }
        [PSCustomObject]@{
            TopPaths = @(
                [PSCustomObject]@{ Path = 'D:\Proyectos\Dev'; Count = 2000; TotalDuration = [int64]200000000 },
                [PSCustomObject]@{ Path = 'C:\Windows\System32'; Count = 100; TotalDuration = [int64]50000000 })
            TopExtensions = @([PSCustomObject]@{ Extension = '.md'; Count = 495; TotalDuration = [int64]48510000 })
        }
    }
    [string] $script:DpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-smoke-dpaths-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $script:DpRoot
    [System.IO.File]::WriteAllText((Join-Path $script:DpRoot 'centinela.txt'), 'no me borres')
}

# (c) EL HANDLER completo: G, Enter, Enter, 1, S -> aplica exactamente la fila 1.
Test-SmokeFunction 'DefenderPaths' 'handler "G": aplica SOLO la ruta de la fila 1, deja rutas_*.txt y los dos audits (StrictMode+Stop)' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . $script:DpSetup
    foreach ($a in @('G', '', '', '1', 'S')) { $script:DpAnswers.Enqueue($a) }
    try {
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if ($script:DpAdded.Count -ne 1 -or $script:DpAdded[0] -ne 'D:\Proyectos\Dev') { throw ('Add-MpPreference recibio: [{0}]' -f ($script:DpAdded -join ';')) }
        [object[]] $txts = @(Get-ChildItem -LiteralPath (Join-Path $script:DpRoot 'defender') -Filter 'rutas_*.txt' -File)
        if ($txts.Count -ne 1) { throw ('esperaba 1 rutas_*.txt, hay {0}' -f $txts.Count) }
        [string] $txt = [System.IO.File]::ReadAllText($txts[0].FullName)
        if ($txt -notmatch '\[1\]' -or $txt -notmatch '\[2\]' -or -not $txt.Contains('D:\Proyectos\Dev')) { throw 'el .txt no trae las filas numeradas' }
        [string[]] $paths = @($script:DpAudit | Where-Object { $_ -like 'Defender.Paths|*' })
        if ($paths.Count -ne 1 -or -not $paths[0].Contains('D:\\Proyectos\\Dev')) { throw ('audit Defender.Paths: {0}' -f ($script:DpAudit -join ' // ')) }
        [string[]] $m = @($script:DpAudit | Where-Object { $_ -like 'Defender.Exclusions.Measured|Success|*' })
        if ($m.Count -ne 1) { throw ('audit Measured: {0}' -f ($script:DpAudit -join ' // ')) }
        if (-not $m[0].Contains('D:\\Proyectos\\Dev') -or -not $m[0].Contains('Remove-MpPreference -ExclusionPath') -or $m[0] -notmatch '"Percent":\s*80') { throw ('audit Measured sin ruta/%/undo: {0}' -f $m[0]) }
        [int] $iPaths = $script:DpAudit.IndexOf($paths[0])
        [int] $iMeas = $script:DpAudit.IndexOf($m[0])
        if ($iPaths -ge $iMeas) { throw 'la evidencia (Defender.Paths) debe ir ANTES de la aplicacion' }
    } finally { Remove-Item -LiteralPath $script:DpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

# (d) fila no ofrecible + numero inexistente -> nada; confirmacion N -> nada.
Test-SmokeFunction 'DefenderPaths' 'handler "G": fila no ofrecible + inexistente se rechazan nombrados; confirmacion N no aplica' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . $script:DpSetup
    foreach ($a in @('G', '', '', '2,9')) { $script:DpAnswers.Enqueue($a) }
    try {
        [string] $screen = (Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-String)
        if ($script:DpAdded.Count -ne 0) { throw 'aplico algo con numeros invalidos' }
        if ($screen -notmatch 'Numero 2' -or $screen -notmatch 'Numero 9') { throw 'el rechazo no nombra los numeros 2 y 9' }
        if (@($script:DpAudit | Where-Object { $_ -like 'Defender.Exclusions.Measured|Cancelled|*' }).Count -ne 1) { throw ('audit: {0}' -f ($script:DpAudit -join ' // ')) }
        $script:DpAudit.Clear()
        foreach ($a in @('G', '', '', '1', 'N')) { $script:DpAnswers.Enqueue($a) }
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if ($script:DpAdded.Count -ne 0) { throw 'aplico con confirmacion N' }
        if (@($script:DpAudit | Where-Object { $_ -like 'Defender.Exclusions.Measured|Cancelled|*' }).Count -ne 1) { throw ('audit tras N: {0}' -f ($script:DpAudit -join ' // ')) }
    } finally { Remove-Item -LiteralPath $script:DpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

# (d2) #54 gate HW 20-10: la hoja mas cara del arbol es un ARCHIVO real; la fila 1, el .txt y la exclusion son la CARPETA.
Test-SmokeFunction 'DefenderPaths' 'handler "G": la hoja es un archivo real -> la fila 1, el .txt y la exclusion son la carpeta' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . $script:DpSetup
    [string] $realTemp = $env:TEMP
    [string] $work = Join-Path $script:DpRoot 'proyecto'
    $null = New-Item -ItemType Directory -Path $work
    [string] $file = Join-Path $work 'g00967.txt'
    [System.IO.File]::WriteAllText($file, 'x')
    $script:DpFile = $file
    $script:DpWork = $work
    function Get-MpPerformanceReport {
        [CmdletBinding()] param($Path, $TopPaths, $TopPathsDepth, $TopExtensions, [switch] $Raw)
        [PSCustomObject]@{
            TopPaths = @(
                [PSCustomObject]@{ Path = (Split-Path -Parent $script:DpWork); Count = 900; TotalDuration = [int64]300000000; Folder = @(
                    [PSCustomObject]@{ Path = $script:DpFile; Count = 800; TotalDuration = [int64]250000000 }) },
                [PSCustomObject]@{ Path = 'C:\Windows\System32'; Count = 100; TotalDuration = [int64]50000000 })
            TopExtensions = @([PSCustomObject]@{ Extension = '.txt'; Count = 800; TotalDuration = [int64]250000000 })
        }
    }
    foreach ($a in @('G', '', '', '1', 'S')) { $script:DpAnswers.Enqueue($a) }
    try {
        # TEMP no se ofrece: la carpeta del test vive bajo el TEMP real, asi que el del entorno se corre un rato.
        $env:TEMP = 'C:\pctk-smoke-temp-falso'
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        $env:TEMP = $realTemp
        if ($script:DpAdded.Count -ne 1 -or $script:DpAdded[0] -ne $work) { throw ('Add-MpPreference recibio: [{0}] y se esperaba la carpeta {1}' -f ($script:DpAdded -join ';'), $work) }
        [object[]] $txts = @(Get-ChildItem -LiteralPath (Join-Path $script:DpRoot 'defender') -Filter 'rutas_*.txt' -File)
        if ($txts.Count -ne 1) { throw ('esperaba 1 rutas_*.txt, hay {0}' -f $txts.Count) }
        [string[]] $lines = [System.IO.File]::ReadAllLines($txts[0].FullName)
        [string[]] $l1 = @($lines | Where-Object { $_ -match '^\[1\]\s' })
        if ($l1.Count -ne 1 -or -not $l1[0].Contains($work) -or $l1[0].Contains('g00967.txt') -or $l1[0] -match 'NO se ofrece') { throw ('fila [1] del .txt: {0}' -f ($l1 -join ' // ')) }
        if (@($lines | Where-Object { $_.Contains('g00967.txt') }).Count -ne 0) { throw 'el archivo suelto aparece en el .txt' }
    } finally {
        $env:TEMP = $realTemp
        Remove-Item -LiteralPath $script:DpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# (e) sin admin / Defender no disponible -> Skipped sin crash y sin grabar.
Test-SmokeFunction 'DefenderPaths' 'handler "G" sin admin o sin Defender: Skipped, nunca graba, audit Info' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . $script:DpSetup
    $script:DpAdmin = $false
    $script:DpAnswers.Enqueue('G')
    try {
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if ($script:DpRecCalls -ne 0) { throw 'grabo sin admin' }
        if (@($script:DpAudit | Where-Object { $_ -like 'Defender.Paths|Info|*' }).Count -ne 1) { throw ('audit sin admin: {0}' -f ($script:DpAudit -join ' // ')) }
        $script:DpAudit.Clear()
        $script:DpAdmin = $true
        function Get-MpComputerStatus { [CmdletBinding()] param() throw 'Defender no esta instalado / hay otro AV' }
        $script:DpAnswers.Enqueue('G')
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if ($script:DpRecCalls -ne 0) { throw 'grabo sin Defender' }
        if (@($script:DpAudit | Where-Object { $_ -like 'Defender.Paths|Info|*' }).Count -ne 1) { throw ('audit sin Defender: {0}' -f ($script:DpAudit -join ' // ')) }
    } finally { Remove-Item -LiteralPath $script:DpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

# (f) la carpeta propia pctk-defrec-* se borra (tambien si la grabacion tira); el centinela sobrevive.
Test-SmokeFunction 'DefenderPaths' 'carpeta propia pctk-defrec-*: se borra al terminar y cuando la grabacion tira; centinela y carpeta ajena sobreviven' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . $script:DpSetup
    [string] $ajena = Join-Path $script:DpRoot 'pctk-defrec-ajena'
    $null = New-Item -ItemType Directory -Path $ajena
    try {
        foreach ($a in @('G', '', '', '')) { $script:DpAnswers.Enqueue($a) }
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if ([string]::IsNullOrEmpty($script:DpEtl) -or (Test-Path -LiteralPath (Split-Path -Parent $script:DpEtl))) { throw 'la carpeta de la grabacion exitosa no se borro' }
        $script:DpRecThrow = $true
        $script:DpAnswers.Clear()
        foreach ($a in @('G', '', '')) { $script:DpAnswers.Enqueue($a) }
        Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) -OutputRootOverride $script:DpRoot -TempRootOverride $script:DpRoot *>&1 | Out-Null
        if (Test-Path -LiteralPath (Split-Path -Parent $script:DpEtl)) { throw 'la carpeta de la grabacion que tiro no se borro' }
        if (-not (Test-Path -LiteralPath (Join-Path $script:DpRoot 'centinela.txt'))) { throw 'borro el centinela' }
        if (-not (Test-Path -LiteralPath $ajena)) { throw 'borro una pctk-defrec-* ajena (borrado por patron)' }
        if (@($script:DpAudit | Where-Object { $_ -like 'Defender.Paths|Failed|*' }).Count -ne 1) { throw ('audit Failed: {0}' -f ($script:DpAudit -join ' // ')) }
    } finally { Remove-Item -LiteralPath $script:DpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

# (g) guard por AST: la entrada de (B)+(C) y la grabacion solo viven en el handler de [A][19] / el modulo.
Test-SmokeFunction 'DefenderPaths' 'guard AST: Show-DefenderPaths y New-MpPerformanceRecording solo en Invoke-ActionDefenderScan / DefenderPaths.ps1' {
    [string[]] $files = @()
    foreach ($d in @('core', 'modules', 'utils')) { $files += @(Get-ChildItem -Path (Join-Path $repoRoot $d) -Filter '*.ps1' -File | ForEach-Object { $_.FullName }) }
    $files += (Join-Path $repoRoot 'main.ps1')
    if ($files.Count -lt 20) { throw ('piso de archivos barridos: {0} (< 20), el guard quedaria vacuo' -f $files.Count) }
    [int] $legit = 0
    foreach ($f in $files) {
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errs)
        [object[]] $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Show-DefenderPaths', 'Invoke-DefenderPathsCapture', 'New-MpPerformanceRecording') }, $true))
        foreach ($c in $calls) {
            $p = $c.Parent
            while ($null -ne $p -and $p -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $p = $p.Parent }
            [string] $fn = if ($null -ne $p) { $p.Name } else { '(script)' }
            if ($fn -eq 'Invoke-ActionDefenderScan' -and $c.GetCommandName() -eq 'Show-DefenderPaths') { $legit++; continue }
            if ((Split-Path -Leaf $f) -eq 'DefenderPaths.ps1') { continue }
            throw ('{0} llama {1} desde {2}: solo se permite en Invoke-ActionDefenderScan / modules\DefenderPaths.ps1' -f (Split-Path -Leaf $f), $c.GetCommandName(), $fn)
        }
    }
    if ($legit -lt 1) { throw 'Invoke-ActionDefenderScan no llama a Show-DefenderPaths: el guard no ve la feature' }
}

# ─── ITEM C: Test-StepSucceeded (D-SD2 adapters, structural-debt-plan.md) ────
# Entradas read-only: solo ejercitan el helper con fixtures en memoria, sin mutar.
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded null -> false' {
    $r = Test-StepSucceeded -StepResult $null
    if ($r -ne $false) { throw ('null debe dar false; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Success=$true -> true' {
    $obj = [PSCustomObject]@{ Success = $true }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $true) { throw ('Success=$true debe dar true; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Success=$false -> false' {
    $obj = [PSCustomObject]@{ Success = $false }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $false) { throw ('Success=$false debe dar false; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Errors no vacio -> false' {
    $obj = [PSCustomObject]@{ Errors = @('algo fallo') }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $false) { throw ('Errors no-vacio debe dar false; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Errors vacio -> true' {
    $obj = [PSCustomObject]@{ Errors = @() }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $true) { throw ('Errors vacio debe dar true; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Failed>0 -> false' {
    $obj = [PSCustomObject]@{ Failed = 3 }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $false) { throw ('Failed=3 debe dar false; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Failed=0 -> true' {
    $obj = [PSCustomObject]@{ Failed = 0 }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $true) { throw ('Failed=0 debe dar true; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded objeto plano no-null -> true' {
    $obj = [PSCustomObject]@{ SomeField = 'valor' }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $true) { throw ('objeto plano no-null debe dar true; got {0}' -f $r) }
}
Test-SmokeFunction 'JobManager' 'Test-StepSucceeded Error no vacio -> false' {
    $obj = [PSCustomObject]@{ Error = 'mensaje de error' }
    $r = Test-StepSucceeded -StepResult $obj
    if ($r -ne $false) { throw ('Error no-vacio debe dar false; got {0}' -f $r) }
}

# ─── ToolsSelector: listado/estado read-only (D-TS1) ─────────────────────────
# Verifica que Get-ToolStatus parsea manifest.json y devuelve bool por herramienta
# sin descargar nada (read-only).
Test-SmokeFunction 'ToolsSelector' 'Get-ToolStatus parsea manifest sin descargar' {
    [string] $rRoot  = Split-Path -Parent $PSScriptRoot
    [string] $mPath  = Join-Path $rRoot 'tools\manifest.json'
    [string] $binDir = Join-Path $rRoot 'tools\bin'
    if (-not (Test-Path $mPath)) { throw 'tools\manifest.json no encontrado' }
    $m = Get-Content $mPath -Raw | ConvertFrom-Json
    [object[]] $tl = @($m.tools)
    if ($tl.Count -eq 0) { throw 'Manifest sin herramientas' }
    foreach ($t in $tl) {
        $r = Get-ToolStatus -Tool $t -BinDir $binDir
        if ($r -isnot [bool]) { throw ('Get-ToolStatus devolvio no-bool para {0}' -f $t.name) }
    }
    $tl.Count
}

# ─── Stage 4.2-A: TimerResolution + ProcessPriority (read-only) ──────────────
Test-SmokeFunction 'TimerResolution' 'Get-TimerResolutionStatus no throw' { Get-TimerResolutionStatus }
Test-SmokeFunction 'TimerResolution' 'Get-TimerResolutionStatus shape' {
    $s = Get-TimerResolutionStatus
    foreach ($f in @('Enabled','RawValue','RegistryPath','WinBuild','GateWin11')) {
        if ($null -eq $s.PSObject.Properties[$f]) { throw "Campo $f ausente en Get-TimerResolutionStatus" }
    }
}
Test-SmokeFunction 'ProcessPriority' 'Get-ProcessPriorityIFEO no throw' { Get-ProcessPriorityIFEO }
Test-SmokeFunction 'ProcessPriority' 'clase Normal aceptada (Router [N] <-> modulo)' {
    # [15] ofrece [N]ormal en el menu; el modulo DEBE tener 'Normal' en el map o
    # la accion falla. Guarda contra el medio-cableado (Router si, modulo no).
    if (-not $script:PriorityClassMap.ContainsKey('Normal')) { throw "modulo: PriorityClassMap sin 'Normal'" }
    $rh = (Get-Command Invoke-ActionProcessPriority -CommandType Function).Definition
    if ($rh -notmatch "'N'\s*\{\s*'Normal'") { throw "Router [N] no mapea a 'Normal'" }
}

# ─── Stage 5: handlers menu [A] de modulos huerfanos (backlog #11) ────────────
# Cada handler es interactivo (Read-Host). Por handler:
#  (1) ROUTING: el dispatch rutea su numero [12]-[16] al handler correcto.
#  (2) ABORT-SEGURO: shadowea Read-Host con '' (aborta en el 1er prompt SIN
#      mutar) y corre el handler -> ejercita el display (Get-*Status) + cancela.
# Cada test fija $ErrorActionPreference='Stop' para ESPEJAR main.ps1 (el smoke
# global usa 'Continue'; ese mismatch dejo pasar el bug del gate #11: powercfg
# nativo bajo EAP=Stop tira NativeCommandError terminante). No-throw caza esa
# familia + crashes StrictMode en el path de lectura.
# La mutacion real (registry/powercfg) la valida el gate Sandbox, no el smoke.
# #72: los 20 handlers de [A] por tecla. Lo usan el ruteo de abajo y el despacho
# por el handler de [A] (bloque #72 mas adelante).
$script:Smoke72ActionHandlers = [ordered]@{
    '1' = 'Invoke-ActionDebloat'; '2' = 'Invoke-ActionCleanup'; '3' = 'Invoke-ActionMaintenance'
    '4' = 'Invoke-ActionRestorePoint'; '5' = 'Invoke-ActionNetwork'; '6' = 'Invoke-ActionPerformance'
    '7' = 'Invoke-ActionDriverBackup'; '8' = 'Invoke-ActionApps'; '9' = 'Invoke-ActionPrivacy'
    '10' = 'Invoke-ActionStartup'; '11' = 'Invoke-ActionWindowsUpdate'; '12' = 'Invoke-ActionCoreIsolation'
    '13' = 'Invoke-ActionHags'; '14' = 'Invoke-ActionTimerResolution'; '15' = 'Invoke-ActionProcessPriority'
    '16' = 'Invoke-ActionUsbPower'; '17' = 'Invoke-ActionDiskMaintenance'; '18' = 'Invoke-ActionEncryption'
    '19' = 'Invoke-ActionDefenderScan'; '20' = 'Invoke-ActionEnergyLaptop'
}
function Assert-SmokeIndividualRoute {
    # #72: el ruteo de [A] se prueba corriendo el despacho real con los 20 handlers
    # sombreados (anotan la llamada; ninguno corre de verdad), no leyendo el texto
    # del switch: el despacho sale de una tabla. Las sombras viven en el scope de
    # esta funcion: el test que sigue corre el handler REAL.
    param([Parameter(Mandatory)] [string] $Key, [Parameter(Mandatory)] [string] $Handler)
    $smkRuta = [System.Collections.Generic.List[string]]::new()
    foreach ($h in @($script:Smoke72ActionHandlers.Values)) {
        . ([scriptblock]::Create(('function {0} {{ param($MachineProfile) $smkRuta.Add(''{0}'') }}' -f $h)))
    }
    Invoke-IndividualActionDispatch -Choice $Key -MachineProfile ([PSCustomObject]@{ Dummy = $true })
    if ($smkRuta.Count -ne 1 -or $smkRuta[0] -ne $Handler) { throw ('dispatch no rutea [{0}] -> {1}' -f $Key, $Handler) }
}
Test-SmokeFunction 'Router' 'handler [12] CoreIsolation routing + abort-seguro' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '12' -Handler 'Invoke-ActionCoreIsolation'
    function Read-Host { '' }
    Invoke-ActionCoreIsolation -MachineProfile (Get-MachineProfile) | Out-Null
}
# #27(a): [A][12] [D] avisa de anti-cheat kernel ANTES de apagar HVCI y pide S/N
# (default N). Corre el HANDLER (no CoreIsolation) con el input en cola; Confirm-Action
# e Invoke-EncryptionGate van reales (el input llega por el Read-Host sombreado), y se
# sombrean el estado, la mutacion (Disable-Hvci/Enable-Hvci cuentan llamadas), el
# cifrado (sin cifrar), la auditoria y los renderers.
# Las colas traen respuestas DE MAS para los prompts viejos (VBS + Confirm-Action):
# si el handler no pregunta en el aviso, 'D','N','S','S' corre un lugar y llega a
# Disable-Hvci, asi el test se rompe por el assert de la mutacion y no solo por el
# texto. (Con 'D','N','N','S' el sobrante cancelaba en Confirm-Action y la mutacion
# "sin confirmacion" pasaba el caso N: medido.)
function Invoke-HvciAntiCheatHarness {
    param([string[]] $Answers)
    $script:HvAns    = [System.Collections.Generic.Queue[string]]::new()
    foreach ($a in $Answers) { $script:HvAns.Enqueue($a) }
    $script:HvOut    = [System.Collections.Generic.List[string]]::new()
    $script:HvWarn   = [System.Collections.Generic.List[string]]::new()
    $script:HvDisable = 0
    $script:HvEnable  = 0
    function Read-Host {
        param([object] $Prompt)
        $script:HvOut.Add(('prompt:{0}' -f $Prompt))
        if ($script:HvAns.Count -eq 0) { throw ('Read-Host sin respuesta en cola: {0}' -f $Prompt) }
        return $script:HvAns.Dequeue()
    }
    function Get-CoreIsolationStatus {
        [PSCustomObject]@{ VbsConfigured = $true; VbsRunning = $true; HvciConfigured = $true; HvciRunning = $true; HypervisorPresent = $true }
    }
    function Disable-Hvci { param([switch] $DisableVbsToo) $script:HvDisable++; [PSCustomObject]@{ Success = $true; Applied = @('x'); Errors = @(); Reason = '' } }
    function Enable-Hvci  { $script:HvEnable++;  [PSCustomObject]@{ Success = $true; Applied = @('x'); Errors = @(); Reason = '' } }
    function Get-DiskEncryptionStatus { param($DriveLetter) [PSCustomObject]@{ IsEncrypted = $false } }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    function Show-OrphanModuleResult { param($Action, $Result) }
    function Write-Host { $script:HvOut.Add(($args -join ' ')) }
    function Write-PctkLine { param([AllowEmptyString()][string] $Text, $Kind) $script:HvOut.Add($Text) }
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:HvOut.Add($Text); $script:HvWarn.Add($Text) }
    function Write-PctkHint { param([AllowEmptyString()][string] $Text) $script:HvOut.Add($Text); $script:HvWarn.Add($Text) }
    function Write-PctkWork { param([AllowEmptyString()][string] $Text) $script:HvOut.Add($Text) }
    function Write-PctkSection { param([AllowEmptyString()][string] $Text) $script:HvOut.Add($Text) }
    function Write-PctkOk { param([AllowEmptyString()][string] $Text) $script:HvOut.Add($Text) }
    Invoke-ActionCoreIsolation -MachineProfile ([PSCustomObject]@{}) | Out-Null
    return [PSCustomObject]@{
        Text    = ($script:HvOut -join "`n")
        Avisos  = @($script:HvWarn)
        Disable = $script:HvDisable
        Enable  = $script:HvEnable
    }
}
Test-SmokeFunction 'Router' 'handler [12] [D]+N: avisa anti-cheat y NO deshabilita HVCI (#27a)' {
    $r = Invoke-HvciAntiCheatHarness -Answers @('D', 'N', 'S', 'S')
    if ($r.Text -notmatch 'anti-cheat') { throw ('falta el aviso anti-cheat en la salida: ' + $r.Text) }
    if ($r.Disable -ne 0) { throw ('con N se llamo Disable-Hvci {0} vez/veces' -f $r.Disable) }
    if ($r.Enable -ne 0) { throw 'con N se llamo Enable-Hvci' }
}
Test-SmokeFunction 'Router' 'handler [12] [D]+Enter vacio: default N, NO deshabilita HVCI (#27a)' {
    $r = Invoke-HvciAntiCheatHarness -Answers @('D', '', 'S', 'S')
    if ($r.Text -notmatch 'anti-cheat') { throw 'falta el aviso anti-cheat en la salida' }
    if ($r.Disable -ne 0) { throw ('Enter vacio deshabilito HVCI ({0} llamadas): el default tiene que ser N' -f $r.Disable) }
}
Test-SmokeFunction 'Router' 'handler [12] [D]+S: avisa y deshabilita HVCI exactamente 1 vez (#27a)' {
    $r = Invoke-HvciAntiCheatHarness -Answers @('D', 'S', 'N', 'S')
    if ($r.Text -notmatch 'anti-cheat') { throw 'falta el aviso anti-cheat en la salida' }
    if ($r.Disable -ne 1) { throw ('con S Disable-Hvci se llamo {0} vez/veces (esperado 1)' -f $r.Disable) }
    if ($r.Enable -ne 0) { throw 'con S se llamo Enable-Hvci' }
    # Paleta CP850: el aviso es ASCII puro (nada de flechas, bullets ni guion largo).
    foreach ($l in $r.Avisos) {
        foreach ($ch in $l.ToCharArray()) {
            if ([int] $ch -gt 127) { throw ('aviso con caracter no-ASCII U+{0:X4}: {1}' -f [int] $ch, $l) }
        }
    }
}

# Fixtures del preview de receta nombrada (Get-NamedProfilePreviewLines): el
# _sample.json (schema v2.0, sin _tier) con gaming_tweaks.hvci a eleccion, y una
# maquina igual a su _hardware_snapshot.
function New-HvciPreviewFixture {
    param([string] $Hvci)   # 'off' | 'on' | '' = ausente
    $p = Get-Content (Join-Path (Get-NamedProfileDir) '_sample.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]::IsNullOrEmpty($Hvci)) { $p.gaming_tweaks.PSObject.Properties.Remove('hvci') }
    else { $p.gaming_tweaks.hvci = $Hvci }
    return $p
}
function New-HvciPreviewMachine {
    # Igual al _hardware_snapshot del _sample: sin avisos de "hardware cambio".
    [PSCustomObject]@{ Tier = 'High'; CpuName = 'Sample CPU'; RamMB = 16384; Manufacturer = 'Sample'; HasIGpuOnly = $false }
}
Test-SmokeFunction 'NamedProfileEditor' 'preview de receta v2.0 (sin _tier) no crashea bajo StrictMode' {
    # v2.0 saco _tier del JSON (New-NamedProfileInteractive no lo escribe, el _sample
    # no lo tiene) y el preview lo seguia leyendo directo: PropertyNotFoundStrict y el
    # [2] moria antes del Confirm-Action. Corre bajo el StrictMode Latest del smoke.
    Set-StrictMode -Version Latest
    $p = New-HvciPreviewFixture -Hvci 'off'
    if ($null -ne $p.PSObject.Properties['_tier']) { throw 'el fixture tiene _tier: no ejercita el caso v2.0' }
    [string[]] $lines = Get-NamedProfilePreviewLines -Profile $p -MachineProfile (New-HvciPreviewMachine)
    if (@($lines | Where-Object { $_ -like 'Tier receta: High*Tier detectado: High*' }).Count -ne 1) {
        throw ('la linea de tier no toma el del _hardware_snapshot: ' + ($lines -join ' | '))
    }
}
# #87: el camino de recetas nombradas apaga HVCI (gaming_tweaks.hvci = 'off', que
# pre-llena New-GamingPreset o viene del JSON) sin pasar por el [A][12]. El aviso
# anti-cheat de #27(a) tiene que estar en el preview que el operador confirma, y
# salir de la MISMA fuente que el del [12] (Get-HvciAntiCheatNotice) para que no
# se desincronicen. Solo avisa: sin confirmacion extra ni deteccion de juegos.
Test-SmokeFunction 'NamedProfileEditor' '#87 preview hvci=off: [AVISO] anti-cheat nombra Vanguard y FACEIT, conserva la linea [i] de VBS' {
    [string[]] $lines = Get-NamedProfilePreviewLines -Profile (New-HvciPreviewFixture -Hvci 'off') -MachineProfile (New-HvciPreviewMachine)
    [string[]] $av = @($lines | Where-Object { $_ -like '`[AVISO`]*' -and $_ -match 'Vanguard' -and $_ -match 'FACEIT' })
    if ($av.Count -lt 1) { throw ('falta la linea [AVISO] anti-cheat (Vanguard + FACEIT) en el preview: ' + ($lines -join ' | ')) }
    if (@($lines | Where-Object { $_ -like '`[i`] HVCI off*VBS se preserva*' }).Count -ne 1) { throw 'se perdio la linea [i] HVCI off / VBS se preserva' }
    foreach ($l in $lines) {
        foreach ($ch in $l.ToCharArray()) {
            if ([int] $ch -gt 127) { throw ('preview con caracter no-ASCII U+{0:X4}: {1}' -f [int] $ch, $l) }
        }
    }
}
Test-SmokeFunction 'NamedProfileEditor' '#87 preview hvci=on o ausente: SIN aviso anti-cheat' {
    foreach ($v in @('on', '')) {
        [string[]] $lines = Get-NamedProfilePreviewLines -Profile (New-HvciPreviewFixture -Hvci $v) -MachineProfile (New-HvciPreviewMachine)
        if (@($lines | Where-Object { $_ -match 'anti-cheat|Vanguard|FACEIT' }).Count -ne 0) {
            throw ("hvci='{0}': el preview avisa anti-cheat sin apagar HVCI: {1}" -f $v, ($lines -join ' | '))
        }
    }
}
Test-SmokeFunction 'NamedProfileEditor' '#87 una sola fuente: [A][12] y el preview muestran Get-HvciAntiCheatNotice' {
    [string[]] $notice = @(Get-HvciAntiCheatNotice)
    if ($notice.Count -lt 3) { throw ('Get-HvciAntiCheatNotice devolvio {0} lineas, esperaba 3' -f $notice.Count) }
    if (($notice -join ' ') -notmatch 'Vanguard' -or ($notice -join ' ') -notmatch 'FACEIT') { throw 'el texto compartido no nombra Vanguard/FACEIT' }
    $r12 = Invoke-HvciAntiCheatHarness -Answers @('D', 'N', 'S', 'S')
    [string] $prev = (Get-NamedProfilePreviewLines -Profile (New-HvciPreviewFixture -Hvci 'off') -MachineProfile (New-HvciPreviewMachine)) -join "`n"
    foreach ($l in $notice) {
        if (-not $r12.Text.Contains($l)) { throw ('[A][12] no muestra la linea compartida: ' + $l) }
        if (-not $prev.Contains($l))     { throw ('el preview no muestra la linea compartida: ' + $l) }
    }
    # Diente estructural: el texto vive en UN archivo. Si alguien lo re-pega inline en
    # el [12] o en el preview, las dos copias se pueden desincronizar.
    [string] $root = Split-Path -Parent $PSScriptRoot
    [string[]] $con = @(foreach ($d in @('core', 'modules', 'utils')) {
        Get-ChildItem -LiteralPath (Join-Path $root $d) -Filter '*.ps1' -File |
            Where-Object { (Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8) -match 'BattlEye' } |
            ForEach-Object { $_.Name }
    })
    if ($con.Count -ne 1) { throw ('el texto anti-cheat (BattlEye) esta en {0} archivos, esperaba 1: {1}' -f $con.Count, ($con -join ', ')) }
}

# Handler [2] (Invoke-NamedProfileMenu): el preview con el aviso se muestra ANTES de
# aplicar, tanto al crear la receta ([1]) como al cargar una guardada ([2]) o
# reaplicar la ultima ([3]): un hvci=off puede venir del JSON, no solo del preset.
# Corre el HANDLER real; se sombrean el menu, el editor/IO, la mutacion
# (Invoke-NamedProfile solo registra) y los renderers.
function Invoke-NamedHvciHarness {
    param([string] $Choice, [bool] $Confirm)
    $script:NhEv  = [System.Collections.Generic.List[string]]::new()
    $script:NhCfm = $Confirm
    $script:NhProf = New-HvciPreviewFixture -Hvci 'off'
    function Read-PctkMenuChoice { param($Rows, $RenderHeader) return $Choice }
    function Read-Host { param([object] $Prompt) return '1' }
    function Confirm-Action {
        param([string] $Title, [string[]] $Lines = @(), [bool] $DefaultYes = $true)
        $script:NhEv.Add(('confirm:{0}|{1}' -f $Title, ($Lines -join "`n")))
        if (@($Lines).Count -eq 0) { return $true }   # preset gaming / aplicar ahora / RP gate
        return $script:NhCfm
    }
    function New-NamedProfileInteractive { param($MachineProfile, [switch] $UseGamingPreset) return $script:NhProf }
    function Save-NamedProfile { param($Profile, $Slug) $script:NhEv.Add('save'); return 'C:\pctk-fake\receta.json' }
    function Get-NamedProfileList {
        @([PSCustomObject]@{ Name = 'Receta X'; Path = 'C:\pctk-fake\receta.json'; IsSample = $false; LastApplied = '2026-01-01T00:00:00' })
    }
    function Import-NamedProfile { param($Path) return $script:NhProf }
    function Invoke-NamedProfile { $script:NhEv.Add('apply'); [PSCustomObject]@{ NamedStatus = 'Success'; RebootNeeded = $false; ClientRun = $null } }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:NhEv.Add('audit:' + $Status) }
    function Write-Host { }
    function Write-PctkLine { param([AllowEmptyString()][string] $Text, $Kind) }
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) }
    function Write-PctkHint { param([AllowEmptyString()][string] $Text) }
    function Write-PctkWork { param([AllowEmptyString()][string] $Text) }
    function Write-PctkOk   { param([AllowEmptyString()][string] $Text) }
    function Write-PctkErr  { param([AllowEmptyString()][string] $Text) }
    Invoke-NamedProfileMenu -MachineProfile (New-HvciPreviewMachine) | Out-Null
    return @($script:NhEv)
}
# Test-SmokeFunction corre el bloque en el acto: $nhCase se lee con el valor de la vuelta.
foreach ($nhCase in @('1', '2', '3')) {
    Test-SmokeFunction 'NamedProfileEditor' ('#87 handler [2] opcion {0}: el aviso anti-cheat se confirma ANTES de aplicar hvci=off' -f $nhCase) {
        $ev = @(Invoke-NamedHvciHarness -Choice $nhCase -Confirm $true)
        [int] $iAviso = -1; [int] $iApply = -1
        for ([int] $i = 0; $i -lt $ev.Count; $i++) {
            if ($iAviso -lt 0 -and $ev[$i] -like 'confirm:*' -and $ev[$i] -match '\[AVISO\][^\n]*Vanguard') { $iAviso = $i }
            if ($iApply -lt 0 -and $ev[$i] -eq 'apply') { $iApply = $i }
        }
        if ($iApply -lt 0) { throw ('no aplico la receta confirmada: ' + ($ev -join ' || ')) }
        if ($iAviso -lt 0) { throw ('se aplico hvci=off sin el aviso anti-cheat en ningun Confirm-Action: ' + ($ev -join ' || ')) }
        if ($iAviso -gt $iApply) { throw 'el aviso anti-cheat aparecio DESPUES de aplicar' }
        $evN = @(Invoke-NamedHvciHarness -Choice $nhCase -Confirm $false)
        if ($evN -contains 'apply') { throw 'cancelando el preview igual aplico la receta' }
    }
}
Test-SmokeFunction 'Router' 'handler [13] HAGS routing + abort-seguro' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '13' -Handler 'Invoke-ActionHags'
    function Read-Host { '' }
    Invoke-ActionHags -MachineProfile (Get-MachineProfile) | Out-Null
}
Test-SmokeFunction 'Router' 'handler [14] TimerResolution routing + abort-seguro' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '14' -Handler 'Invoke-ActionTimerResolution'
    function Read-Host { '' }
    Invoke-ActionTimerResolution -MachineProfile (Get-MachineProfile) | Out-Null
}
Test-SmokeFunction 'Router' 'handler [15] ProcessPriority routing + abort-seguro' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '15' -Handler 'Invoke-ActionProcessPriority'
    function Read-Host { '' }
    Invoke-ActionProcessPriority -MachineProfile (Get-MachineProfile) | Out-Null
}
Test-SmokeFunction 'Router' 'handler [16] UsbPower routing + abort-seguro' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '16' -Handler 'Invoke-ActionUsbPower'
    function Read-Host { '' }
    Invoke-ActionUsbPower -MachineProfile (Get-MachineProfile) | Out-Null
}
# Guard estructural del fix del gate #11: las 3 funciones de UsbPower que llaman
# powercfg (nativo) deben neutralizar EAP localmente, o crashean bajo main.ps1
# (EAP=Stop). El smoke no puede reproducir la mutacion sin mutar; este guard
# evita que el fix se borre en silencio.
Test-SmokeFunction 'UsbPower' 'powercfg EAP-guarded (regresion gate #11)' {
    foreach ($fn in @('Get-UsbSelectiveSuspendStatus','Disable-UsbSelectiveSuspend','Enable-UsbSelectiveSuspend')) {
        $def = (Get-Command $fn -CommandType Function).Definition
        if ($def -notmatch "ErrorActionPreference\s*=\s*'Continue'") {
            throw ("$fn no neutraliza EAP=Stop; powercfg crashearia bajo main.ps1 (ver gate #11)")
        }
    }
}

# ─── #78 Energia: PERFBOOSTMODE / PROCTHROTTLEMIN / MMAgent / SysMain ─────────
# Fixtures de powercfg /qh REALES (es-AR, captura 13-10-2026): el parseo es por
# posicion del hex, no por el texto "corriente alterna". El rango min/max/incr
# de PROCTHROTTLEMIN tambien trae 0x: los ultimos DOS son AC y DC.
$script:EnergyFixtureBoostEs = @(
    'GUID de plan de energia: 381b4222-f694-41f0-9685-ff5bb260df2e  (Equilibrado)'
    '    Alias de GUID: PERFBOOSTMODE'
    '      Indice de configuracion posible: 002'
    '      Nombre descriptivo de configuracion posible: Agresiva'
    '    Indice de configuracion de corriente alterna actual: 0x00000004'
    '    Indice de configuracion de corriente continua actual: 0x00000000'
) -join "`n"
$script:EnergyFixtureThrottleEs = @(
    '    Alias de GUID: PROCTHROTTLEMIN'
    '      Minima configuracion posible: 0x00000000'
    '      Maxima configuracion posible: 0x00000064'
    '      Incremento de configuracion posible: 0x00000001'
    '    Indice de configuracion de corriente alterna actual: 0x00000005'
    '    Indice de configuracion de corriente continua actual: 0x0000000a'
) -join "`n"

Test-SmokeFunction 'EnergyTuning' 'ConvertFrom-PowercfgQhIndices: es-AR por posicion (boost 4/0, throttle 5/10)' {
    $b = ConvertFrom-PowercfgQhIndices -Text $script:EnergyFixtureBoostEs
    if ($b.Ac -ne 4 -or $b.Dc -ne 0) { throw ('boost: AC={0} DC={1}' -f $b.Ac, $b.Dc) }
    $t = ConvertFrom-PowercfgQhIndices -Text $script:EnergyFixtureThrottleEs
    if ($t.Ac -ne 5 -or $t.Dc -ne 10) { throw ('throttle: AC={0} DC={1} (el rango min/max/incr no debe contar)' -f $t.Ac, $t.Dc) }
}
Test-SmokeFunction 'EnergyTuning' 'ConvertFrom-PowercfgQhIndices: en-US igual y basura/vacio -> $null' {
    $en = "  Current AC Power Setting Index: 0x00000002`n  Current DC Power Setting Index: 0x00000001"
    $r = ConvertFrom-PowercfgQhIndices -Text $en
    if ($r.Ac -ne 2 -or $r.Dc -ne 1) { throw 'en-US mal parseado' }
    foreach ($bad in @('', 'No se encontro el setting', $null)) {
        $x = ConvertFrom-PowercfgQhIndices -Text $bad
        if ($null -ne $x.Ac -or $null -ne $x.Dc) { throw 'basura debe dar $null' }
    }
}
Test-SmokeFunction 'EnergyTuning' 'Get-MMAgentState: Get-MMAgent falla -> Available=false, no revienta' {
    function Get-MMAgent { throw 'Acceso denegado (simulado)' }
    $r = Get-MMAgentState
    if ($r.Available -or $null -ne $r.MemoryCompression) { throw 'debia quedar no disponible' }
}
Test-SmokeFunction 'EnergyTuning' 'Get-MMAgentState: lee MemoryCompression y ApplicationLaunchPrefetching' {
    function Get-MMAgent { [PSCustomObject]@{ MemoryCompression = $true; ApplicationLaunchPrefetching = $false } }
    $r = Get-MMAgentState
    if (-not $r.Available -or $r.MemoryCompression -ne $true -or $r.ApplicationLaunchPrefetching -ne $false) { throw 'MMAgent mal leido' }
}
Test-SmokeFunction 'EnergyTuning' 'Get-EnergyTuningState: powercfg es-AR + MMAgent caido + SysMain (1 servicio)' {
    function powercfg {
        if ($args -contains 'be337238-0d82-4146-a960-4f3749d470c7') { return $script:EnergyFixtureBoostEs -split "`n" }
        return $script:EnergyFixtureThrottleEs -split "`n"
    }
    function Get-MMAgent { throw 'sin admin' }
    function Get-Service { [PSCustomObject]@{ Name = 'SysMain'; Status = 'Running'; StartType = 'Automatic' } }
    $s = Get-EnergyTuningState
    if ($s.PerfBoostModeAc -ne 4 -or $s.ProcThrottleMinAc -ne 5 -or $s.ProcThrottleMinDc -ne 10) { throw 'valores powercfg' }
    if ($s.MmAgentAvailable) { throw 'MMAgent debia ser no disponible' }
    if ($s.SysMainStatus -ne 'Running' -or $s.SysMainStartType -ne 'Automatic') { throw 'SysMain' }
}
Test-SmokeFunction 'EnergyTuning' 'el snapshot lleva el campo Energy' {
    $def = (Get-Command Get-SystemSnapshot -CommandType Function).Definition
    if ($def -notmatch 'Energy\s*=\s*\$energy') { throw 'Get-SystemSnapshot no devuelve Energy' }
}
Test-SmokeFunction 'EnergyTuning' 'Get-EnergyTuningState DENTRO de un Start-Job real (como Start-TelemetryJob): GUIDs resuelven (#78 ronda 2)' {
    # Mismo patron que Start-TelemetryJob: runspace fresco, StrictMode Latest, dot-source
    # de Telemetry.ps1. El powercfg falso vive DENTRO del job y devuelve el fixture es-AR
    # SOLO si recibe SUB_PROCESSOR + el GUID del setting: un $script: sin resolver o un
    # GUID mal escrito da texto de error -> PerfBoostModeAc $null -> el test falla.
    $modPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules\Telemetry.ps1'
    $j = Start-Job -ScriptBlock {
        param([string] $ModPath, [string] $FixBoost, [string] $FixThr)
        Set-StrictMode -Version Latest
        . $ModPath
        function powercfg {
            $a = @($args | ForEach-Object { [string] $_ })
            $okSub = $a -contains '54533251-82be-4824-96c1-47b60b740d00'
            if ($okSub -and ($a -contains 'be337238-0d82-4146-a960-4f3749d470c7')) { return ($FixBoost -split "`n") }
            if ($okSub -and ($a -contains '893dee8e-2bef-41e0-89c6-b55d0929964c')) { return ($FixThr -split "`n") }
            return @('Argumentos no validos: ' + ($a -join ' '))
        }
        Get-EnergyTuningState
    } -ArgumentList @($modPath, $script:EnergyFixtureBoostEs, $script:EnergyFixtureThrottleEs)
    try {
        if (-not (Wait-Job $j -Timeout 120)) { throw 'el job no termino en 120 s' }
        $s = Receive-Job $j -ErrorAction Stop
    } finally { Remove-Job $j -Force -ErrorAction SilentlyContinue }
    if ($null -eq $s) { throw 'el job no devolvio estado' }
    if ($null -eq $s.PerfBoostModeAc) { throw 'PerfBoostModeAc $null dentro del job (GUID/$script: sin resolver)' }
    if ($s.PerfBoostModeAc -ne 4 -or $s.PerfBoostModeDc -ne 0) { throw ('boost AC={0} DC={1}' -f $s.PerfBoostModeAc, $s.PerfBoostModeDc) }
    if ($s.ProcThrottleMinAc -ne 5 -or $s.ProcThrottleMinDc -ne 10) { throw ('throttle AC={0} DC={1}' -f $s.ProcThrottleMinAc, $s.ProcThrottleMinDc) }
}
Test-SmokeFunction 'EnergyTuning' 'powercfg EAP-guarded en las funciones nativas (#78)' {
    foreach ($fn in @('Get-ProcessorPowerSetting','Show-PerfBoostModeSetting','Set-ProcessorAcValue','Enable-LaptopGamingEnergy','Restore-LaptopGamingEnergy')) {
        $def = (Get-Command $fn -CommandType Function).Definition
        if ($def -notmatch "ErrorActionPreference\s*=\s*'Continue'") { throw "$fn no neutraliza EAP=Stop" }
    }
}

# Handler [A][20]: powercfg falso CON ESTADO (AC por setting), Read-Host/Confirm
# guionados, respaldo a un temp. Se llama al HANDLER, no a Enable-/Restore-.
function Invoke-EnergyHandlerHarness {
    # -AttribHideExit <> 0 (U2/#96): '-attributes ... -ATTRIB_HIDE' falla como el powercfg real,
    # stderr (Write-Error -> NativeCommandError bajo EAP=Stop) + exit code. El default 0 deja
    # intactos los tests de arriba. Write-PctkOk/Warn/Hint se capturan en $script:EhOk/EhWarn/EhHint.
    param([string] $Answer, [bool] $IsLaptop, [bool] $Confirm = $true, [hashtable] $Start = @{ Boost = 2; Thr = 70 }, [int] $AttribHideExit = 0)
    $script:EhState = @{ Boost = $Start.Boost; Thr = $Start.Thr; Calls = [System.Collections.Generic.List[string]]::new() }
    $script:EhAttribHideExit = $AttribHideExit
    $script:EhOk   = [System.Collections.Generic.List[string]]::new()
    $script:EhWarn = [System.Collections.Generic.List[string]]::new()
    $script:EhHint = [System.Collections.Generic.List[string]]::new()
    $script:EhAudits = [System.Collections.Generic.List[string]]::new()
    function Write-PctkOk   { param([AllowEmptyString()][string] $Text) $script:EhOk.Add($Text) }
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:EhWarn.Add($Text) }
    function Write-PctkHint { param([AllowEmptyString()][string] $Text) $script:EhHint.Add($Text) }
    $script:EhBak = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-energy-' + [guid]::NewGuid().ToString('N') + '.json')
    if ($Start.ContainsKey('Backup')) { $Start.Backup | ConvertTo-Json | Out-File -LiteralPath $script:EhBak -Encoding UTF8 }
    $script:EhAnswer = $Answer; $script:EhConfirm = $Confirm
    function Get-EnergyBackupPath { $script:EhBak }
    function Read-Host { $script:EhAnswer }
    function Confirm-Action { $script:EhConfirm }
    # Show-OrphanModuleResult es el REAL (ahi vivio el bug de .Count, ronda 4); se captura lo que le pasa a la auditoria.
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:EhAudits.Add(('{0}={1}' -f $Action, $Status)); $script:EhStatus = $Status; if ($null -ne $Details) { $script:EhResult = $Details } }
    function Get-MMAgent { throw 'sin admin' }
    function powercfg {
        $script:EhState.Calls.Add(($args -join ' '))
        $a = @($args)
        if ($a[0] -eq '/qh') {
            $isBoost = ($a -contains 'be337238-0d82-4146-a960-4f3749d470c7')
            $v = if ($isBoost) { $script:EhState.Boost } else { $script:EhState.Thr }
            return @(('    Indice de configuracion de corriente alterna actual: 0x{0:x8}' -f $v), '    Indice de configuracion de corriente continua actual: 0x00000000')
        }
        if ($a[0] -eq '/SETACVALUEINDEX') {
            if ($a[3] -eq 'be337238-0d82-4146-a960-4f3749d470c7') { $script:EhState.Boost = [int]$a[4] } else { $script:EhState.Thr = [int]$a[4] }
        }
        if ($a[0] -eq '-attributes' -and $a -contains '-ATTRIB_HIDE' -and $script:EhAttribHideExit -ne 0) {
            Write-Error 'No se puede encontrar la configuracion de energia especificada.'
            $global:LASTEXITCODE = $script:EhAttribHideExit
            return
        }
        $global:LASTEXITCODE = 0
    }
    $script:EhResult = $null; $script:EhStatus = $null
    $prof = [PSCustomObject]@{ IsLaptop = $IsLaptop }
    Invoke-ActionEnergyLaptop -MachineProfile $prof | Out-Null
    return $script:EhState
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: dispatch ruteado' {
    Assert-SmokeIndividualRoute -Key '20' -Handler 'Invoke-ActionEnergyLaptop'
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: NO laptop -> A no muta nada (no se ofrece)' {
    $st = Invoke-EnergyHandlerHarness -Answer 'A' -IsLaptop $false
    if (@($st.Calls | Where-Object { $_ -match 'SETACVALUEINDEX' }).Count -ne 0) { throw 'muto en un no-laptop' }
    if ($st.Boost -ne 2 -or $st.Thr -ne 70) { throw 'cambio el estado' }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: laptop + A + confirma -> boost 4, thr 5, respaldo con los previos' {
    $st = Invoke-EnergyHandlerHarness -Answer 'A' -IsLaptop $true
    if ($st.Boost -ne 4 -or $st.Thr -ne 5) { throw ('AC final boost={0} thr={1}' -f $st.Boost, $st.Thr) }
    if (-not (Test-Path -LiteralPath $script:EhBak)) { throw 'sin respaldo' }
    $b = Get-Content -LiteralPath $script:EhBak -Raw | ConvertFrom-Json
    if ($b.PerfBoostModeAc -ne 2 -or $b.ProcThrottleMinAc -ne 70) { throw 'respaldo no tiene los valores previos' }
    if (-not $script:EhResult.Success) { throw 'Result.Success=false' }
    Remove-Item -LiteralPath $script:EhBak -Force
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: no confirma -> no muta ni respalda' {
    $st = Invoke-EnergyHandlerHarness -Answer 'A' -IsLaptop $true -Confirm $false
    if (@($st.Calls | Where-Object { $_ -match 'SETACVALUEINDEX' }).Count -ne 0) { throw 'muto sin confirmar' }
    if (Test-Path -LiteralPath $script:EhBak) { throw 'creo respaldo sin confirmar' }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: R restaura el respaldo y lo borra' {
    $st = Invoke-EnergyHandlerHarness -Answer 'R' -IsLaptop $true -Start @{ Boost = 4; Thr = 5; Backup = @{ PerfBoostModeAc = 3; ProcThrottleMinAc = 40 } }
    if ($st.Boost -ne 3 -or $st.Thr -ne 40) { throw ('restaurado boost={0} thr={1}' -f $st.Boost, $st.Thr) }
    if (Test-Path -LiteralPath $script:EhBak) { throw 'el respaldo no se borro' }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: R sin respaldo -> boost 2, thr intacto, avisa' {
    $st = Invoke-EnergyHandlerHarness -Answer 'R' -IsLaptop $true -Start @{ Boost = 4; Thr = 5 }
    if ($st.Boost -ne 2) { throw "boost=$($st.Boost)" }
    if ($st.Thr -ne 5) { throw 'toco PROCTHROTTLEMIN sin respaldo' }
    if ($script:EhResult.Reason -notmatch 'Sin respaldo') { throw 'no aviso la falta de respaldo' }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: M des-oculta PERFBOOSTMODE sin cambiar valores (cualquier chassis)' {
    $st = Invoke-EnergyHandlerHarness -Answer 'M' -IsLaptop $false
    if (@($st.Calls | Where-Object { $_ -match '^-attributes SUB_PROCESSOR PERFBOOSTMODE -ATTRIB_HIDE$' }).Count -ne 1) { throw 'no llamo -ATTRIB_HIDE' }
    if (@($st.Calls | Where-Object { $_ -match 'SETACVALUEINDEX' }).Count -ne 0) { throw 'cambio valores' }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: M pasa por el reporte real sin romper' {
    $st = Invoke-EnergyHandlerHarness -Answer 'M' -IsLaptop $true
    if ($script:EhStatus -ne 'Success') { throw ('audit final Status={0}' -f $script:EhStatus) }
    if (@($script:EhResult.Applied).Count -ne 1 -or @($script:EhResult.Errors).Count -ne 0) { throw 'Applied/Errors no son arrays' }
    if ($script:EhResult.Applied -isnot [array] -or $script:EhResult.Errors -isnot [array]) { throw 'Applied/Errors desenrollados' }
    if (@($script:EhHint | Where-Object { $_ -match 'Setting visible' }).Count -ne 1) { throw ('cierre sin "Setting visible": {0}' -f ($script:EhHint -join ' | ')) }
}
Test-SmokeFunction 'EnergyTuning' 'handler [A][20]: M con -ATTRIB_HIDE fallando -> FAIL al operador, audit Failed, sin crash (U2/#96)' {
    $st = Invoke-EnergyHandlerHarness -Answer 'M' -IsLaptop $true -AttribHideExit 1
    if (@($st.Calls | Where-Object { $_ -match '^-attributes SUB_PROCESSOR PERFBOOSTMODE -ATTRIB_HIDE$' }).Count -ne 1) { throw 'no llamo -ATTRIB_HIDE' }
    if (@($st.Calls | Where-Object { $_ -match 'SETACVALUEINDEX' }).Count -ne 0) { throw 'cambio valores' }
    if ($script:EhStatus -ne 'Failed') { throw ('audit final Status={0} (esperado Failed)' -f $script:EhStatus) }
    if (($script:EhAudits -join ',') -ne 'EnergyTuning.ShowHidden=Started,EnergyTuning.ShowHidden=Failed') { throw ('audits: {0}' -f ($script:EhAudits -join ',')) }
    if ($null -eq $script:EhResult -or $script:EhResult.Success) { throw 'Result.Success no es false' }
    if ($script:EhResult.Applied -isnot [array] -or $script:EhResult.Errors -isnot [array]) { throw 'Applied/Errors desenrollados' }
    if (@($script:EhResult.Applied).Count -ne 0 -or @($script:EhResult.Errors).Count -ne 1) { throw ('Applied={0} Errors={1}' -f @($script:EhResult.Applied).Count, @($script:EhResult.Errors).Count) }
    if ($script:EhResult.Errors[0] -ne 'ATTRIB_HIDE exit 1') { throw ('Errors[0]={0}' -f $script:EhResult.Errors[0]) }
    if ($script:EhOk.Count -ne 0) { throw ('mostro [OK] en la rama de error: {0}' -f ($script:EhOk -join ' | ')) }
    if (@($script:EhWarn | Where-Object { $_ -eq '  [FAIL] ATTRIB_HIDE exit 1' }).Count -ne 1) { throw ('aviso al operador: {0}' -f ($script:EhWarn -join ' | ')) }
    # El cierre no puede decir que quedo visible cuando fallo (el Reason era fijo).
    if (@($script:EhHint | Where-Object { $_ -match 'Setting visible' }).Count -ne 0) { throw ('dice "visible" con el fallo: {0}' -f ($script:EhHint -join ' | ')) }
    if (@($script:EhHint | Where-Object { $_ -match 'sigue oculto' }).Count -ne 1) { throw ('no avisa que sigue oculto: {0}' -f ($script:EhHint -join ' | ')) }
}
Test-SmokeFunction 'EnergyTuning' 'la opcion laptop gaming NO esta en el engine ni en Performance (nunca en el [1])' {
    $root = Split-Path -Parent $PSScriptRoot
    foreach ($f in @('core\ProfileEngine.ps1', 'modules\Performance.ps1')) {
        if ((Get-Content -LiteralPath (Join-Path $root $f) -Raw) -match 'LaptopGamingEnergy|PERFBOOSTMODE') { throw "$f menciona la opcion mutante" }
    }
}

# Comparacion PRE/POST con Energy (#78 ronda 3). Se llama al HANDLER del menu
# (Invoke-DiagnosticCompare) con Compare-Snapshot y Show-SnapshotComparison REALES
# sobre snapshots JSON en un temp; solo se shadowean la salida (se captura el texto)
# y la auditoria. $script:TelemetryModulePath apunta al temp para que
# Compare-Snapshot lea de ahi, y se restaura en el finally.
function Invoke-EnergyCompareHarness {
    param([hashtable] $PreEnergy, [hashtable] $PostEnergy)
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-cmp-' + [guid]::NewGuid().ToString('N'))
    $snapDir = Join-Path $root 'output\snapshots'
    $null = New-Item -ItemType Directory -Path $snapDir -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'modules') -Force
    foreach ($ph in @('pre', 'post')) {
        $snap = [ordered]@{
            Timestamp         = '2026-10-13T10:00:00'
            ComputerName      = 'PC-TEST'
            UptimeHours       = 5.0
            Volumes           = @(@{ Letter = 'C'; FreeGb = 50.0; UsedPct = 50.0 })
            Services          = @{ RunningCount = 100; BloatRunning = @() }
            StartupCount      = 10
            Battery           = $null
            MultipleAvProblem = $false
        }
        $en = $PreEnergy
        if ($ph -eq 'post') { $en = $PostEnergy }
        if ($null -ne $en) { $snap['Energy'] = $en }
        $snap | ConvertTo-Json -Depth 6 | Out-File -LiteralPath (Join-Path $snapDir ('2026-10-13_100000_' + $ph + '.json')) -Encoding UTF8
    }
    $script:EcOut = [System.Collections.Generic.List[string]]::new()
    $script:EcAudit = [System.Collections.Generic.List[string]]::new()
    function Write-PctkLine { $script:EcOut.Add(($args -join ' ')) }
    function Write-PctkHint { $script:EcOut.Add(($args -join ' ')) }
    function Write-PctkSection { $script:EcOut.Add(($args -join ' ')) }
    function Write-PctkOk { $script:EcOut.Add(($args -join ' ')) }
    function Write-PctkWarn { $script:EcOut.Add(($args -join ' ')) }
    function Write-PctkActionTitle { $script:EcOut.Add(($args -join ' ')) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:EcAudit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }
    $oldPath = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $root 'modules\Telemetry.ps1'
        Invoke-DiagnosticCompare -MachineProfile ([PSCustomObject]@{ IsLaptop = $true }) | Out-Null
    } finally {
        $script:TelemetryModulePath = $oldPath
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    return [PSCustomObject]@{ Text = ($script:EcOut -join "`n"); Audit = @($script:EcAudit) }
}
$script:EcPreEn  = @{ PerfBoostModeAc = 2; ProcThrottleMinAc = 70; MemoryCompression = $true; ApplicationLaunchPrefetching = $true; SysMainStatus = 'Running'; SysMainStartType = 'Automatic' }
$script:EcPostEn = @{ PerfBoostModeAc = 4; ProcThrottleMinAc = 5;  MemoryCompression = $true; ApplicationLaunchPrefetching = $null; SysMainStatus = 'Running'; SysMainStartType = 'Automatic' }
Test-SmokeFunction 'EnergyTuning' 'comparacion PRE/POST (handler): ambos con Energy -> filas de energia con pre -> post' {
    $r = Invoke-EnergyCompareHarness -PreEnergy $script:EcPreEn -PostEnergy $script:EcPostEn
    if (@($r.Audit | Where-Object { $_ -match '^Snapshot\.Compare\|Success\|' }).Count -ne 1) { throw ('el handler no termino en Success: ' + ($r.Audit -join ' ; ')) }
    foreach ($want in @('[ENERGIA]', 'Boost CPU (AC): 2 -> 4', 'Throttle minimo (AC): 70% -> 5%', 'Compresion de memoria: si -> si', 'Prefetch de aplicaciones: si -> no disponible', 'SysMain: Running / Automatic -> Running / Automatic')) {
        if (-not $r.Text.Contains($want)) { throw ("falta en la salida: '$want'") }
    }
}
Test-SmokeFunction 'EnergyTuning' 'comparacion PRE/POST (handler): PRE viejo SIN Energy + POST nuevo no rompe (StrictMode) y marca sin dato' {
    $r = Invoke-EnergyCompareHarness -PreEnergy $null -PostEnergy $script:EcPostEn
    if (@($r.Audit | Where-Object { $_ -match '^Snapshot\.Compare\|Success\|' }).Count -ne 1) { throw ('el handler fallo con PRE sin Energy: ' + ($r.Audit -join ' ; ')) }
    foreach ($want in @('[ENERGIA]', 'Boost CPU (AC): sin dato -> 4', 'SysMain: sin dato -> Running / Automatic')) {
        if (-not $r.Text.Contains($want)) { throw ("falta en la salida: '$want'") }
    }
    if ($r.Text -match 'sin dato -> 4.*\[i\]|\[i\][^\n]*sin dato') { throw 'un lado sin dato se marco como cambio' }
}
Test-SmokeFunction 'EnergyTuning' 'comparacion PRE/POST (handler): los dos snapshots viejos SIN Energy no rompen' {
    $r = Invoke-EnergyCompareHarness -PreEnergy $null -PostEnergy $null
    if (@($r.Audit | Where-Object { $_ -match '^Snapshot\.Compare\|Success\|' }).Count -ne 1) { throw ('el handler fallo con ambos sin Energy: ' + ($r.Audit -join ' ; ')) }
    foreach ($want in @('[ENERGIA]', 'Boost CPU (AC): sin dato -> sin dato', 'SysMain: sin dato -> sin dato')) {
        if (-not $r.Text.Contains($want)) { throw ("falta en la salida: '$want'") }
    }
}
Test-SmokeFunction 'EnergyTuning' 'Energy NO esta en el reporte de cliente [8] (ClientReport.ps1)' {
    $root = Split-Path -Parent $PSScriptRoot
    if ((Get-Content -LiteralPath (Join-Path $root 'modules\ClientReport.ps1') -Raw) -match '(?i)energy|EnergyDiff|PERFBOOST') { throw 'ClientReport.ps1 menciona Energy' }
}

# Guarda de SysMain (#78): nunca una receta/codigo que lo deshabilite. Escanea
# TODAS las carpetas del producto, no un archivo. Los comentarios no cuentan.
function Get-SysMainDisableHits {
    param([string] $Root)
    $hits = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    foreach ($d in @('modules', 'core', 'utils', 'data')) {
        $p = Join-Path $Root $d
        if (Test-Path -LiteralPath $p) {
            foreach ($f in @(Get-ChildItem -LiteralPath $p -Recurse -File | Where-Object { @('.ps1', '.json', '.psd1', '.cfg', '.bat', '.cmd') -contains $_.Extension })) { $files.Add($f) }
        }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -File | Where-Object { @('.ps1', '.json', '.psd1', '.bat', '.cmd') -contains $_.Extension })) { $files.Add($f) }
    foreach ($f in $files) {
        [string[]] $lines = @()
        if ($f.Extension -eq '.ps1') {
            $tokens = $null; $errs = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
            $byLine = @{}
            foreach ($t in $tokens) {
                if ($t.Kind -eq 'Comment') { continue }
                $ln = $t.Extent.StartLineNumber
                $prev = ''
                if ($byLine.ContainsKey($ln)) { $prev = $byLine[$ln] }
                $byLine[$ln] = ('{0} {1}' -f $prev, $t.Text)
            }
            $lines = @($byLine.Values)
        } else {
            $lines = @(Get-Content -LiteralPath $f.FullName -Encoding UTF8)
        }
        foreach ($l in $lines) {
            if ($l -match '(?i)sysmain' -and $l -match '(?i)disabled') {
                $hits.Add(('{0}: {1}' -f $f.FullName, $l.Trim()))
            }
        }
    }
    return $hits.ToArray()
}
Test-SmokeFunction 'EnergyTuning' 'guarda SysMain: ninguna receta ni codigo del producto lo deshabilita' {
    $root = Split-Path -Parent $PSScriptRoot
    [string[]] $hits = @(Get-SysMainDisableHits -Root $root)
    if ($hits.Count -ne 0) { throw ('SysMain deshabilitado en: ' + ($hits -join ' | ')) }
}
Test-SmokeFunction 'EnergyTuning' 'guarda SysMain: probada por mutacion (JSON y .ps1 cazan; comentario no)' {
    $root = Split-Path -Parent $PSScriptRoot
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-sysmain-' + [guid]::NewGuid().ToString('N'))
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'data\profiles\auto') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'modules') -Force
        Copy-Item -Path (Join-Path $root 'data\profiles\auto\*.json') -Destination (Join-Path $tmp 'data\profiles\auto') -Force
        if (@(Get-SysMainDisableHits -Root $tmp).Count -ne 0) { throw 'base de la mutacion no esta limpia' }
        Set-Content -LiteralPath (Join-Path $tmp 'modules\c.ps1') -Value '# nunca: Set-Service SysMain -StartupType Disabled' -Encoding UTF8
        if (@(Get-SysMainDisableHits -Root $tmp).Count -ne 0) { throw 'conto un comentario' }
        Set-Content -LiteralPath (Join-Path $tmp 'data\profiles\auto\mutante.json') -Value '{ "service": "SysMain", "start": "Disabled" }' -Encoding UTF8
        if (@(Get-SysMainDisableHits -Root $tmp).Count -ne 1) { throw 'no cazo la mutacion en JSON' }
        Set-Content -LiteralPath (Join-Path $tmp 'modules\m.ps1') -Value 'Set-Service -Name SysMain -StartupType Disabled' -Encoding UTF8
        if (@(Get-SysMainDisableHits -Root $tmp).Count -ne 2) { throw 'no cazo la mutacion en .ps1' }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'NamedProfileEditor' 'Schema acepta timer_resolution=on' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'timer_resolution' -NotePropertyValue 'on' -Force
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema acepta process_priority valido' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $pp = [PSCustomObject]@{}
    $pp | Add-Member -NotePropertyName 'game.exe' -NotePropertyValue 'High' -Force
    $p.gaming_tweaks | Add-Member -NotePropertyName 'process_priority' -NotePropertyValue $pp -Force
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema acepta sin timer_resolution ni process_priority' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema rechaza timer_resolution invalido' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'timer_resolution' -NotePropertyValue 'maybe' -Force
    $threw = $false
    try { $null = Test-NamedProfileSchema -Profile $p } catch { $threw = $true }
    if (-not $threw) { throw 'Test-NamedProfileSchema debio rechazar timer_resolution=maybe' }
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema rechaza process_priority clase invalida' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $pp = [PSCustomObject]@{}
    $pp | Add-Member -NotePropertyName 'game.exe' -NotePropertyValue 'Realtime' -Force
    $p.gaming_tweaks | Add-Member -NotePropertyName 'process_priority' -NotePropertyValue $pp -Force
    $threw = $false
    try { $null = Test-NamedProfileSchema -Profile $p } catch { $threw = $true }
    if (-not $threw) { throw 'Test-NamedProfileSchema debio rechazar process_priority clase=Realtime' }
}

# ─── Stage 4.2-C: Steam-autodetect read-only ────────────────────────────────
Test-SmokeFunction 'NamedProfileEditor' 'Get-SteamLibraryPaths no-throw devuelve array' {
    [string[]] $r = @(Get-SteamLibraryPaths)
    if ($null -eq $r) { throw 'Get-SteamLibraryPaths retorno $null (esperado array, posiblemente vacio)' }
}

# ─── Progress UX: Wait-ToolkitJobs sin -ShowProgress (R3 opt-IN) ─────────────
# Verifica que Wait-ToolkitJobs SIN -ShowProgress sobre un job trivial devuelve
# array y no throw. No valida la UX visual (eso es Sandbox/Opus).
Test-SmokeFunction 'JobManager' 'Wait-ToolkitJobs no-ShowProgress devuelve array' {
    $j = Start-Job -ScriptBlock { 'ok' }
    $arr = Wait-ToolkitJobs -Jobs @($j) -TimeoutSeconds 10
    if ($null -eq $arr) { throw 'Wait-ToolkitJobs retorno $null (esperado array)' }
    if ($arr.Count -lt 1) { throw ('Array vacio; esperado Count>=1; Count={0}' -f $arr.Count) }
}

# ─── Progress UX extension: Invoke-JobWithProgress (wrapper acciones sueltas) ─
# Verifica que el wrapper devuelve array y no throw sobre un job trivial.
# No valida la UX visual (la barra se suprime en host no interactivo por
# $script:PctkProgressOk; eso es comportamiento correcto en rig).
Test-SmokeFunction 'JobManager' 'Invoke-JobWithProgress devuelve array sin throw' {
    $j = Start-Job -ScriptBlock { 'ok' }
    $arr = Invoke-JobWithProgress -Jobs @($j) -Activity 'Smoke test' -TimeoutSeconds 10
    if ($null -eq $arr) { throw 'Invoke-JobWithProgress retorno $null (esperado array)' }
    if ($arr.Count -lt 1) { throw ('Array vacio; esperado Count>=1; Count={0}' -f $arr.Count) }
}

# ─── Stage 4.2-B: NvidiaTweaks (read-only, no aplica nada) ──────────────────
Test-SmokeFunction 'NvidiaTweaks' 'Get-NvidiaSysmemStatus no throw' {
    Get-NvidiaSysmemStatus
}
Test-SmokeFunction 'NvidiaTweaks' 'Get-NvidiaSysmemStatus shape' {
    $s = Get-NvidiaSysmemStatus
    foreach ($f in @('IsNvidiaDedicated','Enabled','Reason')) {
        if ($null -eq $s.PSObject.Properties[$f]) {
            throw "Campo $f ausente en Get-NvidiaSysmemStatus"
        }
    }
}
Test-SmokeFunction 'NvidiaTweaks' 'Test-NvidiaInspectorAvailable no throw' {
    Test-NvidiaInspectorAvailable
}
Test-SmokeFunction 'NvidiaTweaks' 'New-NvidiaSysmemNip formato real' {
    [string] $pn = New-NvidiaSysmemNip -State prefer_no
    [string] $df = New-NvidiaSysmemNip -State default
    foreach ($xml in @($pn, $df)) {
        if ($xml -notmatch '<ArrayOfProfile>')                                              { throw 'Falta <ArrayOfProfile>' }
        if ($xml -notmatch '<SettingID>283962569</SettingID>')                              { throw 'Falta SettingID 283962569' }
        if ($xml -notmatch '<SettingNameInfo>CUDA Sysmem Fallback Policy</SettingNameInfo>'){ throw 'Falta SettingNameInfo CUDA Sysmem Fallback Policy' }
        if ($xml -notmatch '<ValueType>Dword</ValueType>')                                  { throw 'Falta ValueType Dword' }
        if ($xml -match 'NvidiaInspectorProfile')                                           { throw 'Contiene schema incorrecto NvidiaInspectorProfile' }
        if ($xml -match '0x00A06871')                                                       { throw 'Contiene ID incorrecto 0x00A06871' }
    }
    if ($pn -notmatch '<SettingValue>1</SettingValue>') { throw 'prefer_no debe tener SettingValue=1' }
    if ($df -notmatch '<SettingValue>0</SettingValue>') { throw 'default debe tener SettingValue=0' }
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema acepta nvidia_sysmem_fallback=prefer_no' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'nvidia_sysmem_fallback' -NotePropertyValue 'prefer_no' -Force
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema acepta sin nvidia_sysmem_fallback' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'NamedProfileEditor' 'Schema rechaza nvidia_sysmem_fallback invalido' {
    $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'nvidia_sysmem_fallback' -NotePropertyValue 'maybe' -Force
    $threw = $false
    try { $null = Test-NamedProfileSchema -Profile $p } catch { $threw = $true }
    if (-not $threw) { throw 'Test-NamedProfileSchema debio rechazar nvidia_sysmem_fallback=maybe' }
}

# ─── DiskHealth (backlog #17): recoleccion read-only + logica de umbral ───────
# Get-DiskHealth lee el sistema real (smoke-safe, timeouts). Get-DiskAlertLevel
# es funcion PURA → se testea la logica de alerta con fixtures, sin depender
# del HW. Incluye la TRAMPA del research (vacio != sano) y el BUG de enum
# cazado en HW (HealthStatus/MediaType vienen como numero, no label).
Test-SmokeFunction 'DiskHealth' 'Get-DiskHealth no throw + shape' {
    $d = Get-DiskHealth
    foreach ($f in @('IsVM','Disks','AlertCount','PredictFailAny','EnumTimedOut')) {
        if ($null -eq $d.PSObject.Properties[$f]) { throw "Campo $f ausente en Get-DiskHealth" }
    }
}
Test-SmokeFunction 'DiskHealth' 'umbral: disco sano -> OK' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -WearPct 10 -TempC 35
    if ($r.Alert -ne 'OK') { throw "esperado OK; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'BUG enum: HealthStatus 0 (numero) -> OK no CRIT' {
    $r = Get-DiskAlertLevel -HealthStatus '0' -WearPct 10
    if ($r.Alert -ne 'OK') { throw "enum 0 debe ser Healthy/OK; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'BUG enum: HealthStatus 2 (numero) -> CRIT' {
    $r = Get-DiskAlertLevel -HealthStatus '2'
    if ($r.Alert -ne 'CRIT') { throw "enum 2 debe ser Unhealthy/CRIT; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'enum: HealthStatus 1 (Warning) -> WARN' {
    $r = Get-DiskAlertLevel -HealthStatus '1'
    if ($r.Alert -ne 'WARN') { throw "enum 1 debe ser Warning/WARN; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'MediaType enum: 4->SSD, 3->HDD, 0->Desconocido' {
    if ((ConvertTo-DiskMediaTypeLabel -Raw '4') -ne 'SSD') { throw '4 debe ser SSD' }
    if ((ConvertTo-DiskMediaTypeLabel -Raw '3') -ne 'HDD') { throw '3 debe ser HDD' }
    if ((ConvertTo-DiskMediaTypeLabel -Raw '0') -ne 'Desconocido') { throw '0 debe ser Desconocido' }
}
Test-SmokeFunction 'DiskHealth' 'umbral: wear critico -> CRIT' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -WearPct 95
    if ($r.Alert -ne 'CRIT') { throw "esperado CRIT; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'umbral: wear warn -> WARN' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -WearPct 85
    if ($r.Alert -ne 'WARN') { throw "esperado WARN; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'Get-DiskWearLabel: HDD->N/A, SSD 0->sin dato real, SSD N->%' {
    if ((Get-DiskWearLabel -MediaType 'HDD' -WearPct 0)    -notmatch 'N/A')           { throw 'HDD wear deberia ser N/A' }
    if ((Get-DiskWearLabel -MediaType 'HDD' -WearPct 50)   -notmatch 'N/A')           { throw 'HDD 50 deberia ser N/A (mecanico)' }
    if ((Get-DiskWearLabel -MediaType 'SSD' -WearPct $null) -ne 'no reportado')       { throw 'SSD null deberia ser no reportado' }
    if ((Get-DiskWearLabel -MediaType 'SSD' -WearPct 0)    -notmatch 'sin dato real') { throw 'SSD 0 deberia marcarse sin dato real' }
    if ((Get-DiskWearLabel -MediaType 'SSD' -WearPct 42)   -ne '42%')                 { throw 'SSD 42 deberia ser 42%' }
}
Test-SmokeFunction 'DiskHealth' 'umbral: prediccion de falla -> CRIT' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -PredictFail $true
    if ($r.Alert -ne 'CRIT') { throw "esperado CRIT; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'TRAMPA: vacio + sin SMART -> UNKNOWN (no OK)' {
    $r = Get-DiskAlertLevel -HealthStatus '' -SmartMissing $true
    if ($r.Alert -ne 'UNKNOWN') { throw "campo vacio NO debe ser OK; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'Healthy + SMART faltante -> OK (Windows dice sano)' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -SmartMissing $true
    if ($r.Alert -ne 'OK') { throw "esperado OK; got $($r.Alert)" }
}
# Bug de campo (HDD lento): el timeout devolvia disco vacio sin distinguirse de
# "no hay disco". El flag TimedOut ahora se propaga; la razon UNKNOWN lo dice.
Test-SmokeFunction 'DiskHealth' 'TIMEOUT: SmartTimedOut + sin base -> UNKNOWN con razon de timeout' {
    $r = Get-DiskAlertLevel -HealthStatus '' -SmartMissing $true -SmartTimedOut $true
    if ($r.Alert -ne 'UNKNOWN') { throw "timeout sin base debe ser UNKNOWN; got $($r.Alert)" }
    if (($r.Reasons -join ' ') -notmatch 'tiempo|timeout|lento') { throw "la razon debe indicar timeout; got: $($r.Reasons -join ' | ')" }
}
Test-SmokeFunction 'DiskHealth' 'TIMEOUT: sin timeout, la razon UNKNOWN NO menciona timeout' {
    $r = Get-DiskAlertLevel -HealthStatus '' -SmartMissing $true
    if (($r.Reasons -join ' ') -match 'se agoto el tiempo') { throw "sin timeout no debe decir timeout; got: $($r.Reasons -join ' | ')" }
}
Test-SmokeFunction 'DiskHealth' 'TIMEOUT: Healthy + SmartTimedOut -> OK (timeout no degrada salud)' {
    $r = Get-DiskAlertLevel -HealthStatus 'Healthy' -SmartMissing $true -SmartTimedOut $true
    if ($r.Alert -ne 'OK') { throw "Healthy con SMART en timeout debe seguir OK; got $($r.Alert)" }
}
Test-SmokeFunction 'DiskHealth' 'shape disco: SmartTimedOut presente por disco' {
    $d = Get-DiskHealth
    foreach ($disk in @($d.Disks)) {
        if ($null -eq $disk.PSObject.Properties['SmartTimedOut']) { throw 'campo SmartTimedOut ausente en disco' }
    }
}
Test-SmokeFunction 'DiskHealth' 'cableado: menu principal [7] -> Invoke-DiagnosticDiskHealth' {
    if (-not (Get-Command Invoke-DiagnosticDiskHealth -CommandType Function -ErrorAction SilentlyContinue)) { throw 'handler Invoke-DiagnosticDiskHealth ausente' }
    # #72: el despacho sale de la tabla; se corre la Accion de [7] con el handler sombreado.
    $script:SmokeRuteo = ''
    function Invoke-DiagnosticDiskHealth { param($MachineProfile) $script:SmokeRuteo = 'Invoke-DiagnosticDiskHealth' }
    $e = Get-MainMenuEntry -Choice '7'
    if ($null -eq $e) { throw 'la tabla del menu principal no tiene [7]' }
    & $e.Accion ([PSCustomObject]@{ Dummy = $true })
    if ($script:SmokeRuteo -ne 'Invoke-DiagnosticDiskHealth') { throw 'dispatch principal no rutea [7]' }
}

# ─── Uninstall: New-PctkUninstallScript (read-only, no ejecuta nada) ─────────
Test-SmokeFunction 'Uninstall' 'New-PctkUninstallScript genera contenido esperado' {
    [string] $fakeRoot = 'C:\FakePCTk'
    [int]    $fakePid  = 99999
    [string] $s = New-PctkUninstallScript -InstallRoot $fakeRoot -PctkPid $fakePid
    # 1. Contiene Remove-Item y el root pasado
    if ($s -notmatch 'Remove-Item') { throw 'Script no contiene Remove-Item' }
    if ($s -notmatch [regex]::Escape($fakeRoot)) { throw "Script no contiene el install root '$fakeRoot'" }
    # 2. Limpieza de artefactos temporales PCTk-*
    if ($s -notmatch 'PCTk-\*') { throw "Script no contiene glob PCTk-*" }
    # 3. Espera al PID
    if ($s -notmatch [string]$fakePid) { throw "Script no contiene el PID $fakePid" }
    # 4. Auto-borrado del propio script
    if ($s -notmatch 'PSCommandPath') { throw 'Script no contiene auto-borrado del propio script (PSCommandPath)' }
    # 5. CWD neutral (no bloquear el dir a borrar)
    if ($s -notmatch 'Set-Location') { throw 'Script no contiene Set-Location (CWD neutral)' }
    # 6. Retry loop con verificacion (resuelve race cmd.exe)
    if ($s -notmatch '\$attempt') { throw 'Script no contiene retry loop ($attempt)' }
    if ($s -notmatch 'Start-Sleep -Milliseconds') { throw 'Script no contiene Start-Sleep -Milliseconds (retry delay)' }
    # 7. Log persistente
    if ($s -notmatch '\.log') { throw 'Script no contiene referencia al archivo .log' }
    if ($s -notmatch 'WriteAllLines|WriteLog') { throw 'Script no contiene escritura de log persistente' }
}

# ─── Handlers interactivos del Router: abort-seguro (gap que dejo pasar Bug2) ──
# Bugs 2/3 shippearon porque NINGUN test ejercitaba los handlers interactivos.
# Cada test shadowea Read-Host con un valor que ABORTA en el 1er prompt SIN
# mutar (tokens verificados contra el codigo: '' => break/return temprano).
# Solo handlers con abort-seguro PROBADO; ApplyAutoProfile/NamedProfileMenu se
# excluyen a proposito (flujos multi-prompt que llegan a aplicar -> peligroso
# en smoke que corre en la PC real). Asercion = no-throw (caza crash StrictMode
# en el path interactivo, la familia de Bug2).
Test-SmokeFunction 'RouterInteractive' 'Invoke-ActionStartup abort-seguro no crashea' {
    function Read-Host { '' }   # l.~1122: '' => break, sin Set-StartupEntry
    Invoke-ActionStartup -MachineProfile (Get-MachineProfile) | Out-Null
}
Test-SmokeFunction 'RouterInteractive' 'Invoke-ActionApps abort-seguro no crashea' {
    function Read-Host { '' }   # '' => return tras listar (jobs read-only), sin uninstall
    Invoke-ActionApps -MachineProfile (Get-MachineProfile) | Out-Null
}
Test-SmokeFunction 'RouterInteractive' 'Invoke-ResearchPrompt cancel no crashea' {
    function Read-Host { '' }   # l.324: '' => return ANTES de New-ResearchPrompt
    Invoke-ResearchPrompt -MachineProfile (Get-MachineProfile) | Out-Null
}

# ─── ResearchPrompt: snapshot sparse (regresion proactiva Bug3) ───────────────
# Con el bug original: StrictMode tira "property cannot be found" en el primer
# acceso crudo (ej. $Snapshot.RamSlots[0]). Con el fix: no lanza y Success=$true.
Test-SmokeFunction 'ResearchPrompt' 'New-ResearchPrompt sobrevive snapshot sparse' {
    $snap = [PSCustomObject]@{ CPU = [PSCustomObject]@{ Name = 'x' } }
    $mp   = [PSCustomObject]@{ }
    $r = New-ResearchPrompt -Template Optimization -Snapshot $snap -MachineProfile $mp
    if ($null -eq $r)    { throw 'New-ResearchPrompt retorno $null' }
    if (-not $r.Success) { throw ('Success=$false; esperado $true') }
}
# Regresion v2.0.2: colecciones de 1 elemento (1 modulo RAM = VM/Sandbox/laptop).
# El hardening v2.0.1 usaba `$x = if(c){@(...)}else{}` -> con 1 elem la
# expresion-if desenrolla el @() a escalar -> .Count PropertyNotFoundStrict.
# La fixture sparse de arriba NO tenia RamSlots, por eso no lo cazaba.
Test-SmokeFunction 'ResearchPrompt' 'New-ResearchPrompt colecciones de 1 elemento' {
    $snap = [PSCustomObject]@{
        CPU      = [PSCustomObject]@{ Name = 'x'; Cores = 4; Threads = 8 }
        RamSlots = @([PSCustomObject]@{ SpeedMhz = 3200 })
        GPU      = @([PSCustomObject]@{ Name = 'g'; Type = 'Dedicated'; DriverVersion = '1' })
        Disks    = @([PSCustomObject]@{ Name = 'd'; SizeGb = 500; MediaType = 'SSD'; HealthStatus = 'OK' })
    }
    $mp = [PSCustomObject]@{ }
    $r = New-ResearchPrompt -Template Optimization -Snapshot $snap -MachineProfile $mp
    if ($null -eq $r)    { throw 'New-ResearchPrompt retorno $null con colecciones de 1 elemento' }
    if (-not $r.Success) { throw 'Success=$false con colecciones de 1 elemento' }
}

# ─── ConsoleIcon: utils read-only (no llama Set-PctkConsoleIcon en smoke) ─────
Test-SmokeFunction 'ConsoleIcon' 'Set-PctkConsoleIcon presente + asset valido' {
    $cmd = Get-Command 'Set-PctkConsoleIcon' -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw 'Set-PctkConsoleIcon no encontrado' }
    [string] $rRoot   = Split-Path -Parent $PSScriptRoot
    [string] $icoPath = Join-Path $rRoot 'assets\pctk.ico'
    if (-not (Test-Path -LiteralPath $icoPath)) { throw "assets\pctk.ico no encontrado en $icoPath" }
    [byte[]] $b = [System.IO.File]::ReadAllBytes($icoPath)
    if ($b[0] -ne 0x00 -or $b[1] -ne 0x00 -or $b[2] -ne 0x01 -or $b[3] -ne 0x00) {
        throw ('Header ICO invalido: {0:X2} {1:X2} {2:X2} {3:X2}' -f $b[0],$b[1],$b[2],$b[3])
    }
}

# ConsoleSetup: QuickEdit off (utils read-only; NO muta la consola en smoke)
Test-SmokeFunction 'ConsoleSetup' 'Disable-PctkQuickEdit + Restore-PctkConsoleMode presentes' {
    foreach ($fn in @('Disable-PctkQuickEdit','Restore-PctkConsoleMode','Set-PctkConsoleSize')) {
        if ($null -eq (Get-Command $fn -ErrorAction SilentlyContinue)) { throw "$fn no encontrado" }
    }
}
Test-SmokeFunction 'ConsoleSetup' '#46: Set-PctkConsoleSize devuelve bool (antes seteaba y seguia en silencio)' {
    # Estructural, NO invoca la funcion (utils read-only en smoke -- ver el test de
    # arriba). Antes del fix la funcion no declaraba OutputType y en WT se
    # auto-cancelaba sin que nadie se enterara (issue #46). Ahora el caller
    # (main.ps1) tiene que poder leer si el resize realmente llego a $MinHeight.
    $cmd = Get-Command 'Set-PctkConsoleSize' -CommandType Function -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw 'Set-PctkConsoleSize no encontrado' }
    [bool] $declaraBool = @($cmd.OutputType | Where-Object { $_.Type -eq [bool] }).Count -gt 0
    if (-not $declaraBool) {
        [string[]] $outTypes = @($cmd.OutputType | ForEach-Object { $_.Name })
        throw ('Set-PctkConsoleSize deberia declarar [OutputType([bool])]; declara: {0}' -f ($outTypes -join ', '))
    }
}

# ─── ExportClientLogs (5 casos: empty, only-audit, both, tag-sanitize, collide) ─

Test-SmokeFunction 'ExportClientLogs' 'export-empty: output ausente -> Empty + sin zip' {
    [string] $tmpOut  = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpDest -ItemType Directory -Force | Out-Null
    try {
        function Read-Host { '' }
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'Empty') { throw ('Status esperado Empty; got {0}' -f $r.Status) }
        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -gt 0) { throw 'No debe haber zip cuando output\ esta ausente' }
    } finally {
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ExportClientLogs' 'export-only-audit: 1 subdir (PS5.1 array) -> zip con solo audit' {
    [string] $tmpOut      = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest     = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir    = Join-Path $tmpOut 'audit'
    [string] $auditFile   = Join-Path $auditDir '2026-05-20.jsonl'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath $auditFile -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Read-Host { '' }
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        if (-not (Test-Path -LiteralPath $r.ZipPath)) { throw 'Zip no fue creado' }
        if ((Get-Item -LiteralPath $r.ZipPath).Length -eq 0) { throw 'Zip tiene tamanio cero' }
        # Verificar que el zip contiene audit\ pero NO snapshots\
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [object[]] $entries = @()
        $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
        try { $entries = @($za.Entries | ForEach-Object { $_.FullName }) }
        finally { $za.Dispose() }
        [bool] $hasAudit = $false
        [bool] $hasSnaps = $false
        foreach ($e in $entries) {
            if ($e -match '^audit')     { $hasAudit = $true }
            if ($e -match '^snapshots') { $hasSnaps = $true }
        }
        if (-not $hasAudit) { throw 'Zip no contiene audit\' }
        if ($hasSnaps)      { throw 'Zip contiene snapshots\ inesperado (trampa PS5.1 arrays)' }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- P2a: lints AST de producto (tests/lint-ast.ps1, corrible standalone) ---
# Reemplaza al guard viejo atado a Invoke-ExportClientLogs: ese miraba UNA funcion
# y dejo pasar Expand-Archive en Bootstrap-Tools y Launch (E21, #80: el [T]
# revento en el gate v2.10.0). Ahora se le pregunta al arbol entero, por AST.
. (Join-Path $PSScriptRoot 'lint-ast.ps1')
$script:LintAstReport = Get-LintAstReport -RepoRoot $repoRoot

Test-SmokeFunction 'LintAst' 'barre el arbol de producto (piso 40 .ps1, incluye raiz/core/modules/utils/tools)' {
    [string[]] $rels = @(@($script:LintAstReport.Files) | ForEach-Object { $_.Substring($repoRoot.Length + 1) })
    if ($rels.Count -lt 40) { throw ('esperaba >=40 .ps1 de producto; encontro {0}' -f $rels.Count) }
    foreach ($must in @('Launch.ps1', 'Bootstrap-Tools.ps1', 'main.ps1', 'core\', 'modules\', 'utils\', 'tools\')) {
        if (-not @($rels | Where-Object { $_ -eq $must -or $_.StartsWith($must) }).Count) { throw ('el barrido no cubre {0}' -f $must) }
    }
    if (@($rels | Where-Object { $_ -like 'tests\*' }).Count) { throw 'el barrido incluye tests\ (no es producto)' }
}

Test-SmokeFunction 'LintAst' 'ningun Expand-Archive/Compress-Archive en producto (modulo Archive puede no cargar; E21/#80)' {
    [object[]] $h = @($script:LintAstReport.ArchiveHits)
    if ($h.Count -gt 0) {
        throw ('*-Archive en producto (usar System.IO.Compression): {0}' -f (($h | ForEach-Object { '{0}:{1} {2}' -f $_.File, $_.Line, $_.Command }) -join ', '))
    }
}

Test-SmokeFunction 'LintAst' 'APPX: todo *-Appx*Package de producto corre con $ProgressPreference local en SilentlyContinue (#83)' {
    [object[]] $s = @($script:LintAstReport.AppxSites)
    # piso: si el barrido no encuentra ninguno, el guard quedo verde por vacuidad
    if ($s.Count -lt 1) { throw 'el barrido APPX no encontro ningun *-Appx*Package (Invoke-UwpUninstall usa Remove-AppxPackage): guard vacio' }
    [object[]] $h = @($script:LintAstReport.AppxHits)
    if ($h.Count -gt 0) {
        throw ('*-Appx*Package sin $ProgressPreference local en SilentlyContinue antes: {0}' -f (($h | ForEach-Object { '{0}:{1} {2} en {3}' -f $_.File, $_.Line, $_.Command, $_.Function }) -join ', '))
    }
}

Test-SmokeFunction 'LintAst' 'APPX: caza sin-fix, $global:, $script:, asignado despues y en funcion anidada; NO el comentario (mutacion)' {
    $ast = Get-LintAstFromText -Text @'
# Remove-AppxPackage en un comentario no cuenta
function Sin     { Remove-AppxPackage -Package x -ErrorAction Stop }
function Global  { $global:ProgressPreference = 'SilentlyContinue'; Remove-AppxPackage -Package x }
function Script  { $script:ProgressPreference = 'SilentlyContinue'; Add-AppxPackage -Path x }
function Tarde   { Remove-AppxProvisionedPackage -Online -PackageName x; $ProgressPreference = 'SilentlyContinue' }
function Anidada { function Inner { $ProgressPreference = 'SilentlyContinue' }; Remove-AppxPackage -Package x }
function Bien    { $ProgressPreference = 'SilentlyContinue'; Appx\Remove-AppxPackage -Package x }
'@
    [object[]] $s = @(Find-LintAppxSites -Ast $ast -File 'modules\Fx.ps1')
    if ($s.Count -ne 6) { throw ('esperaba 6 sitios (el comentario no cuenta); encontro {0}' -f $s.Count) }
    [string] $bad = (@($s | Where-Object { -not $_.Ok } | ForEach-Object { $_.Function }) -join ',')
    if ($bad -ne 'Sin,Global,Script,Tarde,Anidada') { throw ('hits={0}; esperaba Sin,Global,Script,Tarde,Anidada' -f $bad) }
}

Test-SmokeFunction 'LintAst' 'ningun desenrollado sin @() leido con .Count (E16, StrictMode)' {
    [object[]] $h = @($script:LintAstReport.UnrollHits)
    if ($h.Count -gt 0 -and $script:LintAstReport.UnrollEnforce) {
        throw ('desenrollado sin @(): {0}' -f (($h | ForEach-Object { '{0}:{1} {2} ${3}' -f $_.File, $_.Line, $_.Rule, $_.Variable }) -join ', '))
    }
}

Test-SmokeFunction 'LintAst' 'ARCHIVE: caza el comando en cualquier carpeta y NO los comentarios (mutacion)' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-lintast-' + [guid]::NewGuid().ToString('N'))
    try {
        [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'modules') -Force)
        [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'tests') -Force)
        Set-Content -LiteralPath (Join-Path $tmp 'modules\Nuevo.ps1') -Encoding UTF8 -Value @(
            '# Expand-Archive en un comentario no cuenta',
            'function Get-X { Microsoft.PowerShell.Archive\Expand-Archive -Path a.zip -DestinationPath b -Force }')
        Set-Content -LiteralPath (Join-Path $tmp 'tests\T.ps1') -Encoding UTF8 -Value 'Compress-Archive -Path a -DestinationPath b'
        $rep = Get-LintAstReport -RepoRoot $tmp
        [object[]] $h = @($rep.ArchiveHits)
        if ($h.Count -ne 1) { throw ('esperaba 1 hit (el comando calificado de modules\); encontro {0}' -f $h.Count) }
        if ($h[0].File -ne 'modules\Nuevo.ps1' -or $h[0].Line -ne 2) { throw ('hit en lugar equivocado: {0}:{1}' -f $h[0].File, $h[0].Line) }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- U1 (#95): glifos que la consola del cliente no muestra (lint GLYPH) ---
# conhost con fuente raster / AnyDesk / salida redirigida: lo que no esta en la
# code page OEM 850 sale como '?' o cuadrado. Razon del conjunto: lint-ast.ps1,
# $script:LintGlyphCodePage.
Test-SmokeFunction 'LintAst' 'GLYPH: ningun literal de consola fuera de CP850 en producto; allowlist sin entradas podridas (U1/#95)' {
    # piso: si el barrido no ve literales, el guard quedo verde por vacuidad
    if ($script:LintAstReport.GlyphStrings -lt 5000) { throw ('el barrido GLYPH vio {0} literales (<5000): guard vacio' -f $script:LintAstReport.GlyphStrings) }
    [object[]] $h = @($script:LintAstReport.GlyphHits)
    if ($h.Count -gt 0) {
        throw ('literal fuera de CP850 (no se ve en conhost/AnyDesk; usar ASCII o box-drawing de 850): {0}' -f (($h | ForEach-Object { '{0}:{1} {2} en {3}' -f $_.File, $_.Line, $_.Chars, $_.Function }) -join ', '))
    }
    [object[]] $s = @($script:LintAstReport.GlyphStale)
    if ($s.Count -gt 0) { throw ('allowlist GLYPH sin uso (sacar la entrada): {0}' -f ($s -join ', ')) }
}

Test-SmokeFunction 'LintAst' 'GLYPH: caza constante/expandible/here-string en cualquier carpeta; NO comentario, NO tests\, NO tildes/box 850; allowlist y entrada podrida (mutacion)' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-lintglyph-' + [guid]::NewGuid().ToString('N'))
    [string] $em = [string][char]0x2014; [string] $heavy = [string][char]0x2501
    [string] $ok850 = 'Atenci' + [char]0x00F3 + 'n ' + [char]0x00F1 + ' ' + [char]0x2500 + [char]0x2502 + [char]0x2550 + [char]0x2591 + [char]0x2588
    try {
        [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'modules') -Force)
        [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'nueva') -Force)
        [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'tests') -Force)
        Set-Content -LiteralPath (Join-Path $tmp 'nueva\Nuevo.ps1') -Encoding UTF8 -Value @(
            ('# comentario con ' + $em + ' no cuenta'),
            ('function Get-A { Write-Host ''Hibernacion ' + $em + ' x'' }'),
            ('function Get-B { Write-Host "div $x ' + $heavy + '" }'),
            ('function Get-C { Write-Host ''' + $ok850 + ''' }'),
            '$h = @''', 'linea sana', ('gruesa ' + $heavy), '''@')
        Set-Content -LiteralPath (Join-Path $tmp 'tests\T.ps1') -Encoding UTF8 -Value ('Write-Host ''' + $em + '''')
        # allowlist real: New-WslConfig va a archivo -> no es hit; ResearchPrompt.ps1
        # existe pero sin glifos -> sus 2 entradas quedan podridas.
        Set-Content -LiteralPath (Join-Path $tmp 'modules\Wsl.ps1') -Encoding UTF8 -Value ('function New-WslConfig { ''# Generated ' + $em + ''' }')
        Set-Content -LiteralPath (Join-Path $tmp 'modules\ResearchPrompt.ps1') -Encoding UTF8 -Value 'function New-ResearchPrompt { ''sano'' }'
        $rep = Get-LintAstReport -RepoRoot $tmp
        [string] $got = (@($rep.GlyphHits) | ForEach-Object { '{0}:{1}:{2}' -f $_.File, $_.Line, $_.Chars }) -join ' '
        [string] $want = 'nueva\Nuevo.ps1:2:U+2014 nueva\Nuevo.ps1:3:U+2501 nueva\Nuevo.ps1:5:U+2501'
        if ($got -ne $want) { throw ("hits='{0}'; esperaba '{1}'" -f $got, $want) }
        [string] $allowed = (@($rep.GlyphAllowed) | ForEach-Object { $_.Key }) -join ' '
        if ($allowed -ne 'modules\Wsl.ps1|New-WslConfig') { throw ("allowed='{0}'; esperaba modules\Wsl.ps1|New-WslConfig" -f $allowed) }
        [string] $stale = (@($rep.GlyphStale) | Sort-Object) -join ' '
        if ($stale -ne 'modules\ResearchPrompt.ps1|<top-level> modules\ResearchPrompt.ps1|New-ResearchPrompt') { throw ("stale='{0}'" -f $stale) }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'LintAst' 'UNROLL: caza el codigo PRE-fix de a0ec87b / 7e33ae6 / f762458 y no el POST-fix' {
    # Extractos literales de `git show <c>^:<archivo>` (pre) y `git show <c>:<archivo>` (post).
    $cases = @(
        @{ C = 'a0ec87b'; Pre = @'
function Get-NormalizedManufacturer {
    param([string] $value)
    $parts = $value.Split(' ') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    if ($parts.Count -gt 0) {
        [string] $first = $parts[0].ToLowerInvariant()
    }
}
'@; Post = @'
function Get-NormalizedManufacturer {
    param([string] $value)
    [object[]] $parts = @($value.Split(' ') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($parts.Count -gt 0) {
        [string] $first = $parts[0].ToLowerInvariant()
    }
}
'@ },
        @{ C = '7e33ae6'; Pre = @'
function New-ResearchPrompt {
    $slotsProp = $Snapshot.PSObject.Properties['RamSlots']
    $slotsArr  = if ($null -ne $slotsProp -and $null -ne $slotsProp.Value) { @($slotsProp.Value) } else { $null }
    [string] $slotsCount = if ($null -ne $slotsArr) { [string] $slotsArr.Count } else { '?' }
}
'@; Post = @'
function New-ResearchPrompt {
    $slotsProp = $Snapshot.PSObject.Properties['RamSlots']
    [object[]] $slotsArr = @()
    if ($null -ne $slotsProp -and $null -ne $slotsProp.Value) { $slotsArr = @($slotsProp.Value) }
    [string] $slotsCount = if ($slotsArr.Count -gt 0) { [string] $slotsArr.Count } else { '?' }
}
'@ },
        @{ C = 'f762458'; Pre = @'
function Show-PerfBoostModeSetting {
    [bool] $ok = ($LASTEXITCODE -eq 0)
    return [PSCustomObject]@{
        Success = $ok
        Applied = $(if ($ok) { @('PERFBOOSTMODE visible en Power Options') } else { @() })
        Errors  = $(if ($ok) { @() } else { @("ATTRIB_HIDE exit $LASTEXITCODE") })
    }
}
'@; Post = @'
function Show-PerfBoostModeSetting {
    [int] $exit = $LASTEXITCODE
    [bool] $ok = ($exit -eq 0)
    [string[]] $applied = @()
    [string[]] $errs    = @()
    if ($ok) { $applied = @('PERFBOOSTMODE visible en Power Options') } else { $errs = @("ATTRIB_HIDE exit $exit") }
    return [PSCustomObject]@{
        Success = $ok
        Applied = $applied
        Errors  = $errs
    }
}
'@ }
    )
    foreach ($c in $cases) {
        [object[]] $pre  = @(Find-LintUnrollHits -Ast (Get-LintAstFromText -Text $c.Pre)  -File $c.C)
        [object[]] $post = @(Find-LintUnrollHits -Ast (Get-LintAstFromText -Text $c.Post) -File $c.C)
        if ($pre.Count -eq 0) { throw ('{0}: el lint NO caza el codigo pre-fix' -f $c.C) }
        if ($post.Count -gt 0) { throw ('{0}: el lint marca el codigo YA arreglado ({1})' -f $c.C, $post[0].Text) }
    }
}

Test-SmokeFunction 'LintAst' 'UNROLL: `$x = Get-Repo` no se marca si Get-Repo devuelve ,$arr (Wait-ToolkitJobs)' {
    foreach ($fn in @('wait-toolkitjobs', 'invoke-jobwithprogress')) {
        if (@($script:LintAstReport.SafeFunctions) -notcontains $fn) { throw ('{0} deberia contar como "no desenrolla" (return ,x)' -f $fn) }
    }
    [string] $src = @'
function Get-Coma { return ,@(1) }
function Get-Suelto { return @(1) }
function Use-Them {
    $a = Get-Coma
    $b = Get-Suelto
    $a.Count + $b.Count
}
'@
    $ast = Get-LintAstFromText -Text $src
    [object[]] $h = @(Find-LintUnrollHits -Ast $ast -File 'x' -SafeFunctions (Get-LintCollectionSafeFunctions -Asts @($ast)))
    if ($h.Count -ne 1 -or $h[0].Variable -ne 'b') { throw ('esperaba 1 hit en $b; encontro {0}' -f (($h | ForEach-Object { $_.Variable }) -join ',')) }
}

Test-SmokeFunction 'LintAst' 'extractores de Launch/Bootstrap pisan archivos existentes SIN el modulo Archive' {
    # Corre el helper REAL (extraido del .ps1 por AST: los dos archivos ejecutan
    # codigo al cargarse) en un powershell hijo donde el modulo
    # Microsoft.PowerShell.Archive NO puede cargarse (autoload apagado): si el
    # helper volviera a Expand-Archive, tira CommandNotFound.
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [string] $tmp = Join-Path $env:TEMP ('pctk-unzip-' + [guid]::NewGuid().ToString('N'))
    [void] (New-Item -ItemType Directory -Path $tmp -Force)
    try {
        [string] $zipPath = Join-Path $tmp 'p.zip'
        $za = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            [void] $za.CreateEntry('vacia/')
            foreach ($pair in @(@('tools/a.txt', 'NUEVO'), @('b.txt', 'B'))) {
                $sw = New-Object System.IO.StreamWriter(($za.CreateEntry($pair[0])).Open())
                try { $sw.Write($pair[1]) } finally { $sw.Dispose() }
            }
        } finally { $za.Dispose() }

        [string] $child = Join-Path $tmp 'child.ps1'
        Set-Content -LiteralPath $child -Encoding UTF8 -Value @'
param([string] $Source, [string] $FunctionName, [string] $Zip, [string] $Dest)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility, Microsoft.PowerShell.Management
$PSModuleAutoloadingPreference = 'None'
if (Get-Module Microsoft.PowerShell.Archive) { throw 'el modulo Archive ya estaba cargado: la prueba no vale' }
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$null, [ref]$null)
$fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $FunctionName }, $true)
if ($null -eq $fn) { throw ('no existe {0} en {1}' -f $FunctionName, $Source) }
. ([scriptblock]::Create($fn.Extent.Text))
& $FunctionName -Path $Zip -DestinationPath $Dest
'PASS'
'@
        foreach ($t in @(@('Launch.ps1', 'Expand-PctkZip'), @('Bootstrap-Tools.ps1', 'Expand-ToolZip'))) {
            [string] $dest = Join-Path $tmp ('dest-' + $t[1])
            [void] (New-Item -ItemType Directory -Path (Join-Path $dest 'tools') -Force)
            Set-Content -LiteralPath (Join-Path $dest 'tools\a.txt') -Value 'VIEJO' -NoNewline
            Set-Content -LiteralPath (Join-Path $dest 'queda.txt') -Value 'Q' -NoNewline
            [string] $out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $child `
                -Source (Join-Path $repoRoot $t[0]) -FunctionName $t[1] -Zip $zipPath -Dest $dest 2>&1 | Out-String)
            if ($out -notmatch 'PASS') { throw ('{0}: el extractor fallo sin el modulo Archive: {1}' -f $t[1], $out.Trim()) }
            [string] $a = Get-Content -LiteralPath (Join-Path $dest 'tools\a.txt') -Raw
            if ($a -ne 'NUEVO') { throw ('{0}: tools\a.txt no quedo pisado (contenido: {1})' -f $t[1], $a) }
            if (-not (Test-Path -LiteralPath (Join-Path $dest 'b.txt'))) { throw ('{0}: falta b.txt' -f $t[1]) }
            if (-not (Test-Path -LiteralPath (Join-Path $dest 'vacia') -PathType Container)) { throw ('{0}: falta la carpeta vacia/' -f $t[1]) }
            if (-not (Test-Path -LiteralPath (Join-Path $dest 'queda.txt'))) { throw ('{0}: borro un archivo que no estaba en el zip' -f $t[1]) }
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ToolkitSupport' 'Write-ToolkitAuditLog escribe el audit en UTF-8 (no ANSI -> no mangla no-ASCII)' {
    # Write-ToolkitAuditLog es el escritor real del .jsonl (Write-ActionAudit del Router
    # es solo un wrapper que lo llama). El append por defecto de PS5.1 escribe ANSI.
    [string] $def = (Get-Command Write-ToolkitAuditLog -CommandType Function).Definition
    if ($def -notmatch 'AppendAllText') {
        throw 'Write-ToolkitAuditLog no usa AppendAllText (.NET); el append por defecto de PS5.1 escribe ANSI y mangla no-ASCII (em-dash, tildes) en el audit que viaja al CRM'
    }
    if ($def -notmatch 'UTF8') {
        throw 'Write-ToolkitAuditLog no escribe en UTF-8'
    }
}

Test-SmokeFunction 'ExportClientLogs' 'export-both: audit + snapshots -> zip con ambos' {
    [string] $tmpOut    = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest   = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir  = Join-Path $tmpOut 'audit'
    [string] $snapsDir  = Join-Path $tmpOut 'snapshots'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $snapsDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-20.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $snapsDir 'pre.json')         -Value '{"Phase":"pre"}'  -Encoding UTF8
    try {
        function Read-Host { '' }
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        if (-not (Test-Path -LiteralPath $r.ZipPath)) { throw 'Zip no fue creado' }
        if ((Get-Item -LiteralPath $r.ZipPath).Length -eq 0) { throw 'Zip tiene tamanio cero' }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ExportClientLogs' 'export-tag-sanitize: chars invalidos -> solo validos en nombre' {
    [string] $tmpOut    = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest   = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir  = Join-Path $tmpOut 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-20.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Read-Host { 'cliente/01 *<>' }
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        [string] $zipName = [System.IO.Path]::GetFileNameWithoutExtension($r.ZipPath)
        if ($zipName -notmatch 'cliente01') { throw ('ZipName debe contener cliente01 (tag sanitizado); got {0}' -f $zipName) }
        if ($zipName -match '[/\\* <>]')    { throw ('ZipName contiene chars invalidos: {0}' -f $zipName) }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ExportClientLogs' 'export-existing-collide: base.zip existe -> base_2.zip' {
    [string] $tmpOut    = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest   = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir  = Join-Path $tmpOut 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-20.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Read-Host { '' }
        [string] $fixedTs  = '20260520-223015'
        [string] $baseZip  = Join-Path $tmpDest ('{0}_{1}.zip' -f $env:COMPUTERNAME, $fixedTs)
        New-Item -Path $baseZip -ItemType File -Force | Out-Null
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest -TimestampOverride $fixedTs
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        [string] $expected = Join-Path $tmpDest ('{0}_{1}_2.zip' -f $env:COMPUTERNAME, $fixedTs)
        if ($r.ZipPath -ne $expected) { throw ('ZipPath esperado {0}; got {1}' -f $expected, $r.ZipPath) }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── ExportClientLogs: -TagOverride (2 casos) ────────────────────────────────

Test-SmokeFunction 'ExportClientLogs' 'export-tag-override-skip-prompt: con -TagOverride, NO llama Read-Host' {
    [string] $tmpOut  = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpOut 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-23.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        # Si Read-Host se invoca, el test explota: eso es lo que queremos verificar.
        function Read-Host { throw 'Read-Host NO debe invocarse cuando se pasa -TagOverride' }
        $r = Invoke-ExportClientLogs -TagOverride 'preuninstall' -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        [string] $zipName = [System.IO.Path]::GetFileNameWithoutExtension($r.ZipPath)
        if ($zipName -notmatch '-preuninstall_') { throw ('ZipName debe contener -preuninstall_; got {0}' -f $zipName) }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ExportClientLogs' 'export-tag-override-sanitized: -TagOverride sanitiza igual que Read-Host' {
    [string] $tmpOut  = Join-Path $env:TEMP ('pctk-smoke-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest = Join-Path $env:TEMP ('pctk-smoke-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpOut 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-23.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Read-Host { throw 'Read-Host NO debe invocarse cuando se pasa -TagOverride' }
        $r = Invoke-ExportClientLogs -TagOverride 'cliente/01 *<>' -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        [string] $zipName = [System.IO.Path]::GetFileNameWithoutExtension($r.ZipPath)
        if ($zipName -notmatch 'cliente01') { throw ('ZipName debe contener cliente01 (tag sanitizado); got {0}' -f $zipName) }
        if ($zipName -match '[/\\* <>]')    { throw ('ZipName contiene chars invalidos: {0}' -f $zipName) }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── OOSU rework: Invoke-ProfilePrivacyStep (6 casos) ───────────────────────
# Tests read-only: usan fixtures en memoria + shadowing de funciones.
# Ningun test ejecuta OOSU10.exe real ni muta el sistema.

Test-SmokeFunction 'OosuRework' 'oosu-rework-no-cfg: skip silencioso' {
    [object[]] $script:_oosuAudit = @()
    function Write-ActionAudit {
        param($Action, $Status = 'Started', $Summary = '', $Details = $null)
        $script:_oosuAudit += [PSCustomObject]@{ Action = $Action; Status = $Status }
    }
    $privacy = [PSCustomObject]@{}
    $prof    = [PSCustomObject]@{ privacy = $privacy }
    $r = Invoke-ProfilePrivacyStep -Profile $prof
    if ($r.Path    -ne 'skipped') { throw ('Path esperado skipped; got {0}' -f $r.Path) }
    if ($r.Success -ne $true)     { throw ('Success esperado $true; got {0}' -f $r.Success) }
    [bool] $auditOk = $false
    foreach ($a in $script:_oosuAudit) {
        if ($a.Action -eq 'Privacy.OOSU.Apply' -and $a.Status -eq 'Skipped') { $auditOk = $true }
    }
    if (-not $auditOk) { throw 'Audit Privacy.OOSU.Apply Skipped no registrado' }
}

Test-SmokeFunction 'OosuRework' 'oosu-rework-cfg-missing: cfg no encontrado' {
    [object[]] $script:_oosuAudit = @()
    function Write-ActionAudit {
        param($Action, $Status = 'Started', $Summary = '', $Details = $null)
        $script:_oosuAudit += [PSCustomObject]@{ Action = $Action; Status = $Status }
    }
    $privacy = [PSCustomObject]@{ oosu10_cfg = 'nonexistent_smoke_test.cfg' }
    $prof    = [PSCustomObject]@{ privacy = $privacy }
    $r = Invoke-ProfilePrivacyStep -Profile $prof
    if ($r.Success -ne $false) { throw ('Success esperado $false; got {0}' -f $r.Success) }
    if ($r.Detail['Reason'] -ne 'cfg_not_found') {
        throw ('Reason esperado cfg_not_found; got {0}' -f $r.Detail['Reason'])
    }
    [bool] $auditOk = $false
    foreach ($a in $script:_oosuAudit) {
        if ($a.Action -eq 'Privacy.OOSU.Apply' -and $a.Status -eq 'Failed') { $auditOk = $true }
    }
    if (-not $auditOk) { throw 'Audit Privacy.OOSU.Apply Failed no registrado' }
}

Test-SmokeFunction 'OosuRework' 'oosu-rework-oosu-available: aplica cfg, audit OK' {
    [object[]] $script:_oosuAudit = @()
    function Write-ActionAudit {
        param($Action, $Status = 'Started', $Summary = '', $Details = $null)
        $script:_oosuAudit += [PSCustomObject]@{ Action = $Action; Status = $Status }
    }
    function Test-ShutUp10Available { $true }
    function Invoke-OOSU10Profile {
        param([string]$Path, [int]$TimeoutSeconds = 120)
        return [PSCustomObject]@{ Success = $true; Skipped = $false; Reason = '' }
    }
    $privacy = [PSCustomObject]@{ oosu10_cfg = 'basic.cfg' }
    $prof    = [PSCustomObject]@{ privacy = $privacy }
    $r = Invoke-ProfilePrivacyStep -Profile $prof
    if ($r.Path    -ne 'oosu10') { throw ('Path esperado oosu10; got {0}' -f $r.Path) }
    if ($r.Success -ne $true)    { throw ('Success esperado $true; got {0}' -f $r.Success) }
    [bool] $auditOk = $false
    foreach ($a in $script:_oosuAudit) {
        if ($a.Action -eq 'Privacy.OOSU.Apply' -and $a.Status -eq 'OK') { $auditOk = $true }
    }
    if (-not $auditOk) { throw 'Audit Privacy.OOSU.Apply OK no registrado' }
}

Test-SmokeFunction 'OosuRework' 'oosu-rework-download-needed: descarga OK, luego aplica' {
    [object[]] $script:_oosuAudit = @()
    function Write-ActionAudit {
        param($Action, $Status = 'Started', $Summary = '', $Details = $null)
        $script:_oosuAudit += [PSCustomObject]@{ Action = $Action; Status = $Status }
    }
    function Test-ShutUp10Available { $false }
    function Invoke-OOSUDownload {
        return [PSCustomObject]@{ Success = $true; Error = ''; ExePath = 'C:\fake\OOSU10.exe' }
    }
    function Invoke-OOSU10Profile {
        param([string]$Path, [int]$TimeoutSeconds = 120)
        return [PSCustomObject]@{ Success = $true; Skipped = $false; Reason = '' }
    }
    $privacy = [PSCustomObject]@{ oosu10_cfg = 'basic.cfg' }
    $prof    = [PSCustomObject]@{ privacy = $privacy }
    $r = Invoke-ProfilePrivacyStep -Profile $prof
    if ($r.Success -ne $true) { throw ('Success esperado $true; got {0}' -f $r.Success) }
    [bool] $dlOk = $false; [bool] $applyOk = $false
    foreach ($a in $script:_oosuAudit) {
        if ($a.Action -eq 'Privacy.OOSU.Download' -and $a.Status -eq 'OK')    { $dlOk    = $true }
        if ($a.Action -eq 'Privacy.OOSU.Apply'    -and $a.Status -eq 'OK')    { $applyOk = $true }
    }
    if (-not $dlOk)    { throw 'Audit Privacy.OOSU.Download OK no registrado' }
    if (-not $applyOk) { throw 'Audit Privacy.OOSU.Apply OK no registrado' }
}

Test-SmokeFunction 'OosuRework' 'oosu-rework-download-fails: falla de descarga, sin fallback nativo' {
    [object[]] $script:_oosuAudit = @()
    function Write-ActionAudit {
        param($Action, $Status = 'Started', $Summary = '', $Details = $null)
        $script:_oosuAudit += [PSCustomObject]@{ Action = $Action; Status = $Status }
    }
    function Test-ShutUp10Available { $false }
    function Invoke-OOSUDownload {
        return [PSCustomObject]@{ Success = $false; Error = 'no internet'; ExePath = '' }
    }
    [bool] $script:_nativeInvoked = $false
    function Start-PrivacyJob {
        param([string]$Profile)
        $script:_nativeInvoked = $true
        throw 'Start-PrivacyJob NO debe invocarse tras falla de descarga'
    }
    $privacy = [PSCustomObject]@{ oosu10_cfg = 'basic.cfg' }
    $prof    = [PSCustomObject]@{ privacy = $privacy }
    $r = Invoke-ProfilePrivacyStep -Profile $prof
    if ($r.Success -ne $false) { throw ('Success esperado $false; got {0}' -f $r.Success) }
    if ($r.Detail['Reason'] -ne 'download_failed') {
        throw ('Reason esperado download_failed; got {0}' -f $r.Detail['Reason'])
    }
    if ($script:_nativeInvoked) { throw 'Start-PrivacyJob fue invocado (fallback nativo NO debe ocurrir)' }
    [bool] $auditOk = $false
    foreach ($a in $script:_oosuAudit) {
        if ($a.Action -eq 'Privacy.OOSU.Download' -and $a.Status -eq 'Failed') { $auditOk = $true }
    }
    if (-not $auditOk) { throw 'Audit Privacy.OOSU.Download Failed no registrado' }
}

Test-SmokeFunction 'OosuRework' 'oosu-rework-no-native-fallback: grep estructural' {
    [string] $rRoot  = Split-Path -Parent $PSScriptRoot
    [string] $peFile = Join-Path $rRoot 'core\ProfileEngine.ps1'
    if (-not (Test-Path -LiteralPath $peFile)) { throw 'ProfileEngine.ps1 no encontrado' }
    [string] $content = [System.IO.File]::ReadAllText($peFile)
    $fnStart = $content.IndexOf('function Invoke-ProfilePrivacyStep')
    if ($fnStart -lt 0) { throw 'Invoke-ProfilePrivacyStep no encontrada en ProfileEngine.ps1' }
    # Buscar el cuerpo de la funcion: desde el { hasta el } de cierre al mismo nivel
    $braceOpen  = $content.IndexOf('{', $fnStart)
    [int] $depth = 0; [int] $fnEnd = $braceOpen
    for ([int] $i = $braceOpen; $i -lt $content.Length; $i++) {
        if ($content[$i] -eq '{') { $depth++ }
        elseif ($content[$i] -eq '}') { $depth--; if ($depth -eq 0) { $fnEnd = $i; break } }
    }
    [string] $fnBody = $content.Substring($fnStart, $fnEnd - $fnStart + 1)
    if ($fnBody -match 'Start-PrivacyJob') {
        throw 'Start-PrivacyJob encontrado en Invoke-ProfilePrivacyStep (regresion: fallback nativo presente)'
    }
}

# ─── UninstallPreserve: Save-PreUninstallArtifacts (6 casos) ─────────────────
# Testea la funcion extraida directamente, sin lanzar el deleter real.
# Shadowing: Read-Host (dest de clients), Write-ActionAudit (no-op en smoke).

Test-SmokeFunction 'UninstallPreserve' 'preserve-clients-and-snapshots: ambos presentes -> folder + zip' {
    [string] $tmpRoot     = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest  = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpCliDest  = Join-Path $env:TEMP ('pctk-smoke-cli-'  + [System.Guid]::NewGuid().ToString('N'))
    # Fixtures
    [string] $clientsDir  = Join-Path $tmpRoot 'output\clients\ClientA'
    [string] $auditDir    = Join-Path $tmpRoot 'output\audit'
    [string] $snapsDir    = Join-Path $tmpRoot 'output\snapshots'
    New-Item -Path $clientsDir -ItemType Directory -Force | Out-Null
    New-Item -Path $auditDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $snapsDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $clientsDir 'run.log')           -Value 'log' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-23.jsonl')    -Value '{"Action":"test"}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $snapsDir  '20260523-pre.json')  -Value '{"Phase":"pre"}' -Encoding UTF8
    try {
        function Read-Host { $script:_rhCalled = $true; $tmpCliDest }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        $script:_rhCalled = $false
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r)                    { throw 'Save-PreUninstallArtifacts devolvio $null' }
        if (-not $script:_rhCalled)          { throw 'Read-Host no fue llamado (esperado para clients prompt)' }
        # clients copiados al dest que Read-Host retorno
        if (-not (Test-Path (Join-Path $tmpCliDest 'ClientA'))) {
            throw ('clients\ClientA no encontrado en {0}' -f $tmpCliDest)
        }
        # audit copiado dentro del folder
        if (-not (Test-Path (Join-Path $tmpCliDest 'audit'))) {
            throw ('audit\ no encontrado en {0}' -f $tmpCliDest)
        }
        # zip generado con audit + snapshots
        if ([string]::IsNullOrWhiteSpace($r.ZipPath) -or -not (Test-Path -LiteralPath $r.ZipPath)) {
            throw ('ZipPath esperado existente; got "{0}"' -f $r.ZipPath)
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [object[]] $entries = @()
        $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
        try { $entries = @($za.Entries | ForEach-Object { $_.FullName }) }
        finally { $za.Dispose() }
        [bool] $hasAudit = $false; [bool] $hasSnaps = $false
        foreach ($e in $entries) {
            if ($e -match '^audit')     { $hasAudit = $true }
            if ($e -match '^snapshots') { $hasSnaps = $true }
        }
        if (-not $hasAudit) { throw 'Zip no contiene audit\' }
        if (-not $hasSnaps) { throw 'Zip no contiene snapshots\' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpCliDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' 'preserve-snapshots-only: sin clients -> SOLO zip, sin folder' {
    [string] $tmpRoot    = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir   = Join-Path $tmpRoot 'output\audit'
    [string] $snapsDir   = Join-Path $tmpRoot 'output\snapshots'
    New-Item -Path $auditDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $snapsDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-05-23.jsonl')   -Value '{"Action":"test"}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $snapsDir '20260523-pre.json')  -Value '{"Phase":"pre"}' -Encoding UTF8
    try {
        # Read-Host NO debe invocarse (no hay clients\)
        function Read-Host { throw 'Read-Host NO debe invocarse sin clients\' }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r)          { throw 'Save-PreUninstallArtifacts devolvio $null' }
        # NO debe haber carpeta de historial en Desktop
        [string] $historial = Join-Path ([Environment]::GetFolderPath('Desktop')) 'PCTk-historial-clientes'
        if (Test-Path $historial)  { throw 'PCTk-historial-clientes fue creado en Desktop inesperadamente' }
        # Zip SI debe existir
        if ([string]::IsNullOrWhiteSpace($r.ZipPath) -or -not (Test-Path -LiteralPath $r.ZipPath)) {
            throw ('ZipPath esperado existente; got "{0}"' -f $r.ZipPath)
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' 'preserve-empty-output: sin audit ni snapshots -> nada' {
    [string] $tmpRoot    = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    # Dirs vacios (sin archivos adentro)
    New-Item -Path (Join-Path $tmpRoot 'output\audit')     -ItemType Directory -Force | Out-Null
    New-Item -Path (Join-Path $tmpRoot 'output\snapshots') -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    try {
        function Read-Host { throw 'Read-Host NO debe invocarse' }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r) { throw 'Save-PreUninstallArtifacts devolvio $null (no debia abortar)' }
        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpZipDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -gt 0) { throw ('No debia crearse zip con output vacio; encontrados {0}' -f $zips.Count) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' 'preserve-no-output: sin output\ -> nada' {
    [string] $tmpRoot    = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    # NO crear nada en tmpRoot (ni siquiera output\)
    New-Item -Path $tmpRoot    -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    try {
        function Read-Host { throw 'Read-Host NO debe invocarse' }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r) { throw 'Save-PreUninstallArtifacts devolvio $null (no debia abortar sin output\)' }
        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpZipDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -gt 0) { throw ('No debia crearse zip sin output\; encontrados {0}' -f $zips.Count) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' 'preserve-zip-fails-doesnt-abort-uninstall' {
    [string] $tmpRoot    = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $snapsDir   = Join-Path $tmpRoot 'output\snapshots'
    New-Item -Path $snapsDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $snapsDir '20260523-pre.json') -Value '{"Phase":"pre"}' -Encoding UTF8
    try {
        function Read-Host { throw 'Read-Host NO debe invocarse' }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        # Simular fallo del zip en el limite real: Invoke-ExportClientLogs ahora usa
        # el API .NET (no Compress-Archive), asi que el mock va a nivel funcion ->
        # devuelve Failed, como cuando el zip no se puede crear.
        function Invoke-ExportClientLogs { return [PSCustomObject]@{ Status = 'Failed'; ZipPath = ''; Error = 'simulado' } }
        # No debe lanzar al caller aunque el zip falle
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r)                      { throw 'Save-PreUninstallArtifacts devolvio $null (no debia abortar por zip fallido)' }
        if (-not [string]::IsNullOrWhiteSpace($r.ZipPath) -and (Test-Path -LiteralPath $r.ZipPath)) {
            throw 'No debia generarse zip cuando Compress-Archive falla'
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' 'preserve-clients-survives-zip-fail: si zip falla, folder igual queda' {
    [string] $tmpRoot    = Join-Path $env:TEMP ('pctk-smoke-root-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpZipDest = Join-Path $env:TEMP ('pctk-smoke-zip-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpCliDest = Join-Path $env:TEMP ('pctk-smoke-cli-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $clientsDir = Join-Path $tmpRoot 'output\clients\ClientA'
    [string] $snapsDir   = Join-Path $tmpRoot 'output\snapshots'
    New-Item -Path $clientsDir -ItemType Directory -Force | Out-Null
    New-Item -Path $snapsDir   -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpZipDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $clientsDir 'run.log')          -Value 'log' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $snapsDir '20260523-pre.json')  -Value '{"Phase":"pre"}' -Encoding UTF8
    try {
        function Read-Host { $tmpCliDest }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        # Simular fallo del zip a nivel funcion (Invoke-ExportClientLogs usa .NET, no
        # Compress-Archive): devuelve Failed. El copy de clients/ ocurre ANTES del zip
        # dentro de Save-PreUninstallArtifacts, asi que debe sobrevivir igual.
        function Invoke-ExportClientLogs { return [PSCustomObject]@{ Status = 'Failed'; ZipPath = ''; Error = 'simulado' } }
        $r = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpZipDest
        if ($null -eq $r) { throw 'Save-PreUninstallArtifacts devolvio $null' }
        # clients debe haber quedado copiado (el copy ocurre ANTES del zip)
        if (-not (Test-Path (Join-Path $tmpCliDest 'ClientA'))) {
            throw ('clients\ClientA no encontrado en {0} (el copy de clients debe sobrevivir al zip fallido)' -f $tmpCliDest)
        }
        # zip NO debe existir
        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpZipDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -gt 0) { throw ('Zip no debia generarse cuando Compress-Archive falla; encontrados {0}' -f $zips.Count) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot    -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpZipDest -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpCliDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── #10 Gaming Profile: schema, preset, Get-InstalledGames, fold-#19 ────────

# C. gaming-template.json valida con Test-NamedProfileSchema + ConvertFrom-Json
Test-SmokeFunction 'GamingProfile' 'gaming-template.json parsea sin error' {
    [string] $tplPath = Join-Path (Get-NamedProfileDir) 'gaming-template.json'
    if (-not (Test-Path -LiteralPath $tplPath)) { throw "gaming-template.json no encontrado en $(Get-NamedProfileDir)" }
    [PSCustomObject] $tpl = Get-Content -LiteralPath $tplPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $tpl) { throw 'gaming-template.json parseo a null' }
}
Test-SmokeFunction 'GamingProfile' 'gaming-template.json valida contra Test-NamedProfileSchema' {
    [string] $tplPath = Join-Path (Get-NamedProfileDir) 'gaming-template.json'
    $tpl = Get-Content -LiteralPath $tplPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $null = Test-NamedProfileSchema -Profile $tpl
}

# B. oosu_profile='gaming' aceptado; 'xxx' rechazado
Test-SmokeFunction 'GamingProfile' "oosu_profile='gaming' aceptado por schema" {
    [string] $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'oosu_profile' -NotePropertyValue 'gaming' -Force
    $null = Test-NamedProfileSchema -Profile $p
}
Test-SmokeFunction 'GamingProfile' "oosu_profile='xxx' rechazado por schema" {
    [string] $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    $p.gaming_tweaks | Add-Member -NotePropertyName 'oosu_profile' -NotePropertyValue 'xxx' -Force
    [bool] $threw = $false
    try { $null = Test-NamedProfileSchema -Profile $p } catch { $threw = $true }
    if (-not $threw) { throw "Test-NamedProfileSchema debio rechazar oosu_profile='xxx'" }
}

# A. New-GamingPreset: fixture 1 GPU con VRAM 8GB -> hags=off
Test-SmokeFunction 'GamingProfile' 'New-GamingPreset fixture 1-GPU VRAM<8GB -> hags off' {
    # Fixture con 1 GPU, VRAM 6144 MB (< 8192); coleccion de 1 elemento (trampa StrictMode)
    [object[]] $gpuNames = @('NVIDIA GeForce RTX 3060')   # RTX30: no RTX40+, VRAM=6144
    $mp = [PSCustomObject]@{
        DGpuVramMb = 6144
        GpuNames   = $gpuNames
        IsWin11    = $false
    }
    $gt = New-GamingPreset -MachineProfile $mp
    if ($null -eq $gt) { throw 'New-GamingPreset devolvio $null' }
    [object] $hagsP = $gt.PSObject.Properties['hags']
    if ($null -eq $hagsP -or [string]$hagsP.Value -ne 'off') {
        throw ("VRAM<8GB debe dar hags=off; got '{0}'" -f $(if ($hagsP) { $hagsP.Value } else { '(ausente)' }))
    }
    [object] $hvciP = $gt.PSObject.Properties['hvci']
    if ($null -eq $hvciP -or [string]$hvciP.Value -ne 'off') { throw "hvci debe ser off; got '$($hvciP.Value)'" }
    [object] $gmP = $gt.PSObject.Properties['game_mode']
    if ($null -eq $gmP -or [string]$gmP.Value -ne 'on') { throw "game_mode debe ser on" }
    # timer_resolution: Win10 (build=19041) -> NO debe incluirse
    [object] $trP = $gt.PSObject.Properties['timer_resolution']
    if ($null -ne $trP) { throw 'Win10 (build<22000): timer_resolution NO debe incluirse en el preset' }
    # oosu_profile = gaming
    [object] $ooP = $gt.PSObject.Properties['oosu_profile']
    if ($null -eq $ooP -or [string]$ooP.Value -ne 'gaming') { throw "oosu_profile debe ser 'gaming'" }
}
Test-SmokeFunction 'GamingProfile' 'New-GamingPreset fixture RTX40 -> hags on' {
    # Fixture con 1 GPU RTX40+ (RTX 4070); coleccion de 1 elemento
    [object[]] $gpuNames = @('NVIDIA GeForce RTX 4070')
    $mp = [PSCustomObject]@{
        DGpuVramMb = 12288
        GpuNames   = $gpuNames
        IsWin11    = $true
    }
    $gt = New-GamingPreset -MachineProfile $mp
    if ($null -eq $gt) { throw 'New-GamingPreset devolvio $null con RTX40' }
    [object] $hagsP = $gt.PSObject.Properties['hags']
    if ($null -eq $hagsP -or [string]$hagsP.Value -ne 'on') {
        throw ("RTX40+ debe dar hags=on; got '{0}'" -f $(if ($hagsP) { $hagsP.Value } else { '(ausente)' }))
    }
    # timer_resolution: Win11 (build=22621) -> debe estar
    [object] $trP = $gt.PSObject.Properties['timer_resolution']
    if ($null -eq $trP -or [string]$trP.Value -ne 'on') {
        throw ("Win11 build>=22000: timer_resolution debe ser on; got '{0}'" -f $(if ($trP) { $trP.Value } else { '(ausente)' }))
    }
}
# El resultado del preset debe validar con Test-NamedProfileSchema (en una receta named completa)
Test-SmokeFunction 'GamingProfile' 'New-GamingPreset produce gaming_tweaks que pasa schema' {
    [object[]] $gpuNames = @('NVIDIA GeForce RTX 3070')
    $mp = [PSCustomObject]@{ DGpuVramMb = 8192; GpuNames = $gpuNames; IsWin11 = $true }
    $gt = New-GamingPreset -MachineProfile $mp
    # Construir receta named minima con el gaming_tweaks del preset
    [string] $sP = Join-Path (Get-NamedProfileDir) '_sample.json'
    $p = Get-Content $sP -Raw -Encoding UTF8 | ConvertFrom-Json
    # Reemplazar gaming_tweaks con el preset (campo a campo)
    foreach ($prop in @($gt.PSObject.Properties)) {
        $p.gaming_tweaks | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
    }
    $null = Test-NamedProfileSchema -Profile $p
}

# D. Get-InstalledGames: no-throw con/sin tiendas
Test-SmokeFunction 'GamingProfile' 'Get-InstalledGames no-throw devuelve array' {
    # Read-only: no valida deteccion real (eso es HW). Solo verifica que no lanza
    # y retorna un array (posiblemente vacio).
    [PSCustomObject[]] $games = @(Get-InstalledGames)
    if ($null -eq $games) { throw 'Get-InstalledGames retorno $null (esperado array, posiblemente vacio)' }
    # Shape: cada elemento debe tener Name, Path, Source
    foreach ($g in $games) {
        if ($null -eq $g.PSObject.Properties['Name'])   { throw 'campo Name ausente en juego' }
        if ($null -eq $g.PSObject.Properties['Path'])   { throw 'campo Path ausente en juego' }
        if ($null -eq $g.PSObject.Properties['Source']) { throw 'campo Source ausente en juego' }
    }
}

# E. Fold #19: Disable-Hvci / Enable-Hvci: check estructural (GPO check presente en codigo)
# El test de mutacion real (GPO impuesto) requiere HW con GPO; el smoke solo verifica
# que el codigo de la guardia esta presente (evita que el fix se borre en silencio).
Test-SmokeFunction 'GamingProfile' 'fold-19: Disable-Hvci tiene check GPO antes de Set-ItemProperty' {
    [string] $rRoot    = Split-Path -Parent $PSScriptRoot
    [string] $ciFile   = Join-Path $rRoot 'modules\CoreIsolation.ps1'
    if (-not (Test-Path -LiteralPath $ciFile)) { throw 'CoreIsolation.ps1 no encontrado' }
    [string] $content  = [System.IO.File]::ReadAllText($ciFile)
    # El bloque de Disable-Hvci debe contener la clave de la guardia
    [int] $fnStart = $content.IndexOf('function Disable-Hvci')
    if ($fnStart -lt 0) { throw 'Disable-Hvci no encontrada en CoreIsolation.ps1' }
    # Buscar el cuerpo de la funcion
    [int] $braceOpen = $content.IndexOf('{', $fnStart)
    [int] $depth = 0; [int] $fnEnd = $braceOpen
    for ([int] $i = $braceOpen; $i -lt $content.Length; $i++) {
        if ($content[$i] -eq '{') { $depth++ }
        elseif ($content[$i] -eq '}') { $depth--; if ($depth -eq 0) { $fnEnd = $i; break } }
    }
    [string] $fnBody = $content.Substring($fnStart, $fnEnd - $fnStart + 1)
    if ($fnBody -notmatch 'Policies.*DeviceGuard') {
        throw 'Disable-Hvci no contiene check GPO (Policies\Microsoft\Windows\DeviceGuard) -- fold-19 rota'
    }
    if ($fnBody -notmatch 'Blocked') {
        throw 'Disable-Hvci no retorna campo Blocked -- fold-19 rota'
    }
}
Test-SmokeFunction 'GamingProfile' 'fold-19: Enable-Hvci tiene check GPO antes de Set-ItemProperty' {
    [string] $rRoot    = Split-Path -Parent $PSScriptRoot
    [string] $ciFile   = Join-Path $rRoot 'modules\CoreIsolation.ps1'
    [string] $content  = [System.IO.File]::ReadAllText($ciFile)
    [int] $fnStart = $content.IndexOf('function Enable-Hvci')
    if ($fnStart -lt 0) { throw 'Enable-Hvci no encontrada en CoreIsolation.ps1' }
    [int] $braceOpen = $content.IndexOf('{', $fnStart)
    [int] $depth = 0; [int] $fnEnd = $braceOpen
    for ([int] $i = $braceOpen; $i -lt $content.Length; $i++) {
        if ($content[$i] -eq '{') { $depth++ }
        elseif ($content[$i] -eq '}') { $depth--; if ($depth -eq 0) { $fnEnd = $i; break } }
    }
    [string] $fnBody = $content.Substring($fnStart, $fnEnd - $fnStart + 1)
    if ($fnBody -notmatch 'Policies.*DeviceGuard') {
        throw 'Enable-Hvci no contiene check GPO (Policies\Microsoft\Windows\DeviceGuard) -- fold-19 rota'
    }
    if ($fnBody -notmatch 'Blocked') {
        throw 'Enable-Hvci no retorna campo Blocked -- fold-19 rota'
    }
}

# ─── ConsoleMenu: Read-PctkMenuChoice + Get-MainMenuRows (estructural) ───────
Test-SmokeFunction 'ConsoleMenu' 'Read-PctkMenuChoice presente' {
    if ($null -eq (Get-Command 'Read-PctkMenuChoice' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Read-PctkMenuChoice no encontrado'
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Get-MainMenuRows: 16 items en orden + 4 headers' {
    [object[]] $rows  = Get-MainMenuRows
    [object[]] $items = @($rows | Where-Object { $_.Kind -eq 'Item' })
    # [I] = informe tecnico del equipo (RawAudit), cableado 2026-07-25.
    # [F] = medicion de FPS en CS2 (#90 (4)), en DIAGNOSTICO.
    [string[]] $expectedKeys = @('1','2','3','4','5','6','7','8','R','F','A','T','I','L','X','U')
    if ($items.Count -ne $expectedKeys.Count) {
        throw ('Se esperaban {0} items; encontrados {1}' -f $expectedKeys.Count, $items.Count)
    }
    for ([int] $i = 0; $i -lt $expectedKeys.Count; $i++) {
        if ([string]$items[$i].Key -ne $expectedKeys[$i]) {
            throw ('Item[{0}]: key esperada {1}; got {2}' -f $i, $expectedKeys[$i], [string]$items[$i].Key)
        }
    }
    [object[]] $headers = @($rows | Where-Object { $_.Kind -eq 'Header' })
    if ($headers.Count -ne 4) {
        throw ('Se esperaban 4 headers; encontrados {0}' -f $headers.Count)
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Read-PctkMenuChoice fallback no bloquea (input redirigido)' {
    [object[]] $rows = Get-MainMenuRows
    [scriptblock] $rh = { }
    function Read-Host { '1' }
    [string] $result = Read-PctkMenuChoice -Rows $rows -RenderHeader $rh -ForceFallbackForTest
    if ($result -ne '1') {
        throw ("fallback retorno '$result'; esperado '1'")
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Get-IndividualActionRows: 21 items en orden + 5 headers' {
    [object[]] $rows  = Get-IndividualActionRows
    [object[]] $items = @($rows | Where-Object { $_.Kind -eq 'Item' })
    [string[]] $expectedKeys = @('1','2','3','4','5','6','7','8','9','10','11','12','13','14','15','16','17','18','19','20','B')
    if ($items.Count -ne $expectedKeys.Count) {
        throw ('Se esperaban {0} items; encontrados {1}' -f $expectedKeys.Count, $items.Count)
    }
    for ([int] $i = 0; $i -lt $expectedKeys.Count; $i++) {
        if ([string]$items[$i].Key -ne $expectedKeys[$i]) {
            throw ('Item[{0}]: key esperada {1}; got {2}' -f $i, $expectedKeys[$i], [string]$items[$i].Key)
        }
    }
    [object[]] $headers = @($rows | Where-Object { $_.Kind -eq 'Header' })
    if ($headers.Count -ne 5) {
        throw ('Se esperaban 5 headers; encontrados {0}' -f $headers.Count)
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Get-NamedProfileRows: 4 items en orden + 1 header' {
    [object[]] $rows  = Get-NamedProfileRows
    [object[]] $items = @($rows | Where-Object { $_.Kind -eq 'Item' })
    [string[]] $expectedKeys = @('1','2','3','B')
    if ($items.Count -ne $expectedKeys.Count) {
        throw ('Se esperaban {0} items; encontrados {1}' -f $expectedKeys.Count, $items.Count)
    }
    for ([int] $i = 0; $i -lt $expectedKeys.Count; $i++) {
        if ([string]$items[$i].Key -ne $expectedKeys[$i]) {
            throw ('Item[{0}]: key esperada {1}; got {2}' -f $i, $expectedKeys[$i], [string]$items[$i].Key)
        }
    }
    [object[]] $headers = @($rows | Where-Object { $_.Kind -eq 'Header' })
    if ($headers.Count -ne 1) {
        throw ('Se esperaba 1 header; encontrados {0}' -f $headers.Count)
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Read-PctkMultiChoice + Test-PctkInteractiveConsole presentes' {
    foreach ($fn in @('Read-PctkMultiChoice', 'Test-PctkInteractiveConsole')) {
        if ($null -eq (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) { throw "$fn no encontrado" }
    }
}
Test-SmokeFunction 'ConsoleMenu' 'Test-PctkInteractiveConsole: bool + false bajo input redirigido (smoke)' -RequiresHeadless -SkipReason 'espera $false, y en consola real Test-PctkInteractiveConsole da $true (stdin no redirigido)' {
    $r = Test-PctkInteractiveConsole
    if ($r -isnot [bool]) { throw 'no devolvio bool' }
    if ($r -ne $false) { throw "esperado false bajo input redirigido; got $r" }
}
Test-SmokeFunction 'ConsoleMenu' 'Invoke-ToolsMenuInteractive presente (handler [T])' {
    if ($null -eq (Get-Command 'Invoke-ToolsMenuInteractive' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Invoke-ToolsMenuInteractive no encontrado'
    }
}

# ─── #46: Get-PctkMenuLayout / Get-PctkMenuViewport (Windows Terminal) ───────
# La ventana de Windows Terminal NO se puede agrandar via Set-PctkConsoleSize
# (MaxWindowSize ahi es el tamanio ACTUAL -- ver ConsoleIcon.ps1). El fix mide
# el alto real de la consola en cada redibujo completo y elige Full / Compact
# (sin separadores) / Paged (ventana deslizante) / TooSmall (opcion c: avisar
# y caer al render plano). Estas dos funciones son PURAS a proposito -- no
# dependen de [Console], asi que se prueban sin abrir una consola real. El
# Cuando se escribio (#46), el loop de ReadKey de Read-PctkMenuChoice y
# Read-PctkMultiChoice no se podia ejercitar end-to-end en smoke:
# [Console]::ReadKey tira bajo input redirigido y [Console]::WindowHeight no
# se puede mockear. Ya no es asi: desde #72 (Read-PctkMenuChoice) y #143
# (Read-PctkMultiChoice) los dos leen teclado, alto y cursor por seams
# (Test-PctkConsoleKeyAvailable, Read-PctkConsoleKey, Get-PctkConsoleWindowHeight,
# Get-PctkConsoleCursorTop, Set-PctkConsoleCursor) y mas abajo hay tests que
# corren el lector REAL con una cola de teclas. Esta bateria sigue probando
# la funcion pura de layout que el loop llama. Lo que ningun smoke cubre es
# la consola de verdad (colores, parpadeo, rueda): eso queda para la pasada
# visual del gate.
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: Full cuando entra todo' {
    $l = Get-PctkMenuLayout -TotalRows 23 -CompactRows 19 -HeaderLines 8 -WindowHeight 44
    if ($l.Mode -ne 'Full') { throw "esperado Full; got $($l.Mode) (budget=$($l.Budget))" }
    # 44 - 8 (header) - 2 (footer) - 1 (BottomReserve, ver la nota de #46 en
    # Get-PctkMenuLayout: el newline de la ultima linea scrollearia la consola)
    if ($l.Budget -ne 33) { throw "budget esperado 33; got $($l.Budget)" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: limite exacto Full/Compact (budget == TotalRows)' {
    # budget = WindowHeight - HeaderLines - FooterLines - BottomReserve = 11-2-0-1 = 8 = TotalRows -> Full
    $l = Get-PctkMenuLayout -TotalRows 8 -CompactRows 6 -HeaderLines 2 -WindowHeight 11 -FooterLines 0
    if ($l.Mode -ne 'Full') { throw "budget==TotalRows deberia ser Full; got $($l.Mode) (budget=$($l.Budget))" }
    # un budget menos -> ya no entra todo, pero SI entra sin separadores -> Compact
    $l2 = Get-PctkMenuLayout -TotalRows 8 -CompactRows 6 -HeaderLines 3 -WindowHeight 11 -FooterLines 0
    if ($l2.Mode -ne 'Compact') { throw "budget==CompactRows deberia caer a Compact; got $($l2.Mode) (budget=$($l2.Budget))" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: Paged cuando ni compacto entra' {
    $l = Get-PctkMenuLayout -TotalRows 31 -CompactRows 25 -HeaderLines 8 -WindowHeight 29
    if ($l.Mode -ne 'Paged') { throw "esperado Paged; got $($l.Mode) (budget=$($l.Budget))" }
    if ($l.Budget -lt 3) { throw "Paged con budget < MinUsableRows no deberia pasar el gate: $($l.Budget)" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: TooSmall (opcion c) con ventana absurda' {
    $l = Get-PctkMenuLayout -TotalRows 31 -CompactRows 25 -HeaderLines 10 -WindowHeight 10
    if ($l.Mode -ne 'TooSmall') { throw "esperado TooSmall; got $($l.Mode) (budget=$($l.Budget))" }
    # budget negativo (header+footer ya se comen toda la ventana) tambien es TooSmall, no revienta
    $l2 = Get-PctkMenuLayout -TotalRows 31 -CompactRows 25 -HeaderLines 40 -WindowHeight 10
    if ($l2.Mode -ne 'TooSmall') { throw "budget negativo deberia ser TooSmall; got $($l2.Mode)" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: 0 filas compactas no fuerza Paged (evita bucle sin contenido)' {
    $l = Get-PctkMenuLayout -TotalRows 0 -CompactRows 0 -HeaderLines 10 -WindowHeight 10
    if ($l.Mode -ne 'TooSmall') { throw "CompactRows=0 deberia ser TooSmall (nada que paginar); got $($l.Mode)" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuLayout: la ventana ORIGINAL del bug (29 filas WT) nunca da Full ni revienta' {
    # Numeros medidos en field-bugs.md 2026-08-07: WT quedaba en 29 filas y NI el
    # menu principal (23 filas) NI el submenu [A] (31 filas) entraban. Esto ancla
    # el fix a esos numeros reales -- si alguien agrega items al menu y esto sigue
    # en Full, es que el guard se rompio (silenciosamente volveria al bug #46).
    foreach ($fn in @('Get-MainMenuRows', 'Get-IndividualActionRows')) {
        [object[]] $rows    = & $fn
        [int]      $total   = $rows.Count
        [int]      $compact = @($rows | Where-Object { $_.Kind -ne 'Spacer' }).Count
        foreach ($hdr in 6, 8, 10) {
            $l = Get-PctkMenuLayout -TotalRows $total -CompactRows $compact -HeaderLines $hdr -WindowHeight 29
            if ($l.Mode -eq 'Full') {
                throw ("{0} con header={1} en ventana de 29 filas dio Full -- el bug #46 volveria (WT no puede crecer la ventana)" -f $fn, $hdr)
            }
        }
    }
}
Test-SmokeFunction 'ConsoleMenu' '#46 el dibujo NUNCA llega a la ultima fila (si scrollea, las Y del redibujo surgical quedan desfasadas)' {
    # LA INVARIANTE QUE FALTABA. Los tests de arriba prueban que el modo se
    # CLASIFICA bien; ninguno probaba que lo dibujado ENTRE sin scrollear, y ahi
    # vivia el bug que encontro la verificacion visual de Mateo (2026-09-09).
    #
    # El caller emite, desde la fila 0: HeaderLines (banner) + N filas de menu +
    # FooterLines (linea en blanco + linea de ayuda). La ultima sale con
    # Write-Host, o sea con newline: para que ese newline NO scrollee, el total
    # tiene que terminar como mucho en WindowHeight-1, es decir
    #     HeaderLines + N + FooterLines <= WindowHeight - 1
    # Sin esa fila de reserva la consola scrollea 1, las $itemY capturadas durante
    # el dibujo quedan +1, y el redibujo de 2 filas pinta corrido.
    [int] $footer = 2
    foreach ($fn in @('Get-MainMenuRows', 'Get-IndividualActionRows')) {
        [object[]] $rows    = @(& $fn)
        [int]      $total   = $rows.Count
        [int]      $compact = @($rows | Where-Object { $_.Kind -ne 'Spacer' }).Count
        foreach ($winH in 20, 25, 29, 33, 39, 44, 60) {
            foreach ($hdr in 6, 8, 10, 12) {
                $l = Get-PctkMenuLayout -TotalRows $total -CompactRows $compact -HeaderLines $hdr -WindowHeight $winH -FooterLines $footer
                [int] $drawn = -1
                if     ($l.Mode -eq 'Full')     { $drawn = $total }
                elseif ($l.Mode -eq 'Compact')  { $drawn = $compact }
                elseif ($l.Mode -eq 'Paged')    { $drawn = $l.Budget }
                else                            { continue }   # TooSmall no dibuja: cae al render plano
                [int] $usadas = $hdr + $drawn + $footer
                if ($usadas -gt ($winH - 1)) {
                    throw ("{0} modo={1} winH={2} hdr={3}: dibuja {4} filas -> ocupa {5}, la consola scrollearia (max permitido {6})" -f $fn, $l.Mode, $winH, $hdr, $drawn, $usadas, ($winH - 1))
                }
            }
        }
    }
}

# ─── #99: banner compacto antes de paginar ────────────────────────────────────
# En conhost a 44 filas el [A] no entraba con el banner completo (21 lineas de
# header) y caia a Paged: la lista se cortaba en [17]. El lector ahora prueba
# con el banner compacto (-8 lineas) antes de paginar. Los tests corren el
# LECTOR REAL (Read-PctkMenuChoice) con el banner real: la consola se simula
# shadoweando Write-Host/Clear-Host (avanzan/resetean un CursorTop simulado) y
# los seams de medicion (Get-PctkConsoleCursorTop / Get-PctkConsoleWindowHeight).
$script:Smoke99BannerRows = @(
    [PSCustomObject]@{ Label = 'OS';  Value = 'Windows 11 Pro Build 26100 64-bit' }
    [PSCustomObject]@{ Label = 'CPU'; Value = 'AMD Ryzen 7 5800H  8 nucleos / 16 hilos  [Ryzen]' }
    [PSCustomObject]@{ Label = 'RAM'; Value = '16 GB  |  9 GB libres' }
    [PSCustomObject]@{ Label = 'GPU'; Value = 'NVIDIA GeForce RTX 3060 Laptop GPU' }
    [PSCustomObject]@{ Label = 'OEM'; Value = 'ASUS  [sin catalogo OEM]' }
    [PSCustomObject]@{ Label = 'S/N'; Value = 'ABC123' }
    [PSCustomObject]@{ Label = 'PRE'; Value = 'sin PRE' }
)

function Invoke-Smoke99MenuRun {
    # Corre Read-PctkMenuChoice con las filas reales de [A] en una consola
    # simulada de $WinH filas. Devuelve los frames (uno por Clear-Host), el
    # estado del flag en cada render del header y el resultado.
    # #72 paso 4: el ancho se simula (-WinW): con >= 100 el [A] va en dos columnas.
    # Los Write-Host -NoNewline se juntan en la misma linea, como en la consola.
    # -SinEstado: el header es solo el banner, como el del handler real de [A].
    param([int] $WinH, [int] $WinW = 90, [switch] $ThrowOnCompactHeader, [switch] $SinEstado)
    $sim = @{ Top = 0; H = $WinH; W = $WinW; Cur = ''; Frames = [System.Collections.Generic.List[object]]::new(); Headers = [System.Collections.Generic.List[bool]]::new() }
    $sim.Frames.Add([System.Collections.Generic.List[string]]::new())
    function Write-Host {
        param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline)
        $sim.Cur += [string]$Object
        if (-not $NoNewline) { $sim.Frames[$sim.Frames.Count - 1].Add($sim.Cur); $sim.Cur = ''; $sim.Top++ }
    }
    function Clear-Host { $sim.Top = 0; $sim.Cur = ''; $sim.Frames.Add([System.Collections.Generic.List[string]]::new()) }
    function Get-PctkConsoleCursorTop { return [int] $sim.Top }
    function Get-PctkConsoleWindowHeight { return [int] $sim.H }
    function Get-PctkConsoleWindowWidth { return [int] $sim.W }
    function Test-PctkInteractiveConsole { return $true }
    # Sale enseguida: el primer sondeo de tecla revienta -> el lector cae a su
    # fallback plano (Read-Host). Funciona igual con o sin consola real.
    function Test-PctkConsoleResized { throw 'smoke99: salir del loop' }
    function Read-Host { return 'B' }
    [scriptblock] $rh = {
        Clear-Host
        $sim.Headers.Add([bool] $script:PctkBannerCompact)
        if ($ThrowOnCompactHeader -and $script:PctkBannerCompact) { throw 'smoke99: header revento con el flag prendido' }
        Write-PctkMachineBanner -Rows $script:Smoke99BannerRows -Tier 'MID'
        if (-not $SinEstado) { Write-Host '  estado' }
    }
    [bool] $vtBefore = $script:PctkVT
    $script:PctkVT = $true
    try {
        [string] $r = Read-PctkMenuChoice -Rows (Get-IndividualActionRows) -RenderHeader $rh
    } finally { $script:PctkVT = $vtBefore }
    # frame del menu interactivo = el ultimo que tiene la linea de ayuda
    [int] $m = -1
    for ([int] $i = 0; $i -lt $sim.Frames.Count; $i++) {
        if (@($sim.Frames[$i] | Where-Object { $_ -match 'Usa flechas|Flechas \+ Enter' }).Count -gt 0) { $m = $i }
    }
    # Frames[0] es lo previo al primer Clear-Host -> el indice del frame del menu
    # es tambien la cantidad de renders del header hasta dibujarlo.
    return [PSCustomObject]@{ Result = $r; Frames = $sim.Frames; Headers = $sim.Headers; MenuFrame = $m; Renders = $m }
}

function Assert-Smoke99AllItems {
    param($Run, [string] $Ctx)
    [string] $txt = ($Run.Frames[$Run.MenuFrame] -join "`n")
    foreach ($it in @(Get-IndividualActionRows | Where-Object { $_.Kind -eq 'Item' })) {
        [string] $lbl = ([string]$it.Label).TrimStart()
        if (-not $txt.Contains($lbl)) { throw ("{0}: el menu no dibujo '{1}' (cayo a Paged?)" -f $Ctx, $lbl) }
    }
    if ($txt -match 'mostrando') { throw ("{0}: el menu quedo paginado" -f $Ctx) }
}

function Get-Smoke72MenuRegion {
    # Las lineas del menu de una foto sin ANSI: lo que viene despues del cierre de
    # la caja del banner (asi el '[3]' de la fila PRE no cuenta como tecla dibujada).
    param([string[]] $Lines)
    [int] $last = -1
    for ([int] $i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i].Contains([string][char]0x255A)) { $last = $i } }
    if ($last -lt 0) { throw 'la foto no tiene el cierre de la caja del banner' }
    return [string[]] @($Lines | Select-Object -Skip ($last + 1))
}

function Assert-Smoke72MenuKeys {
    # #72 paso 4: cada tecla visible de la tabla esta dibujada como celda ('  [k] ' o
    # '> [k] ') en la zona del menu, y ninguna linea pasa de 118 columnas.
    param([string[]] $Lines, [object] $Spec, [string] $Ctx)
    [string[]] $menu = Get-Smoke72MenuRegion -Lines $Lines
    [string] $txt = $menu -join "`n"
    foreach ($e in @($Spec.Entradas | Where-Object { $_.Tipo -eq 'Opcion' -and -not $_['Oculta'] })) {
        if ($txt -notmatch ('[ >] \[' + [regex]::Escape([string]$e.Tecla) + '\] ')) { throw ("{0}: la tecla [{1}] no esta dibujada" -f $Ctx, [string]$e.Tecla) }
    }
    foreach ($l in $Lines) {
        if ($l.TrimEnd().Length -gt 118) { throw ("{0}: una linea mide {1} columnas (max 118): '{2}'" -f $Ctx, $l.TrimEnd().Length, $l.TrimEnd()) }
    }
}

Test-SmokeFunction 'ConsoleMenu' '#99 Write-PctkMachineBanner compacto: -8 lineas, sin logo ni autor, la caja con TIER queda' {
    $lines = [System.Collections.Generic.List[string]]::new()
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $lines.Add([string]$Object) }
    [bool] $vtBefore = $script:PctkVT
    [bool] $flagBefore = $script:PctkBannerCompact
    try {
        foreach ($vt in @($true, $false)) {
            $script:PctkVT = $vt
            $lines.Clear(); $script:PctkBannerCompact = $false
            Write-PctkMachineBanner -Rows $script:Smoke99BannerRows -Tier 'MID'
            [string[]] $full = @($lines)
            $lines.Clear(); $script:PctkBannerCompact = $true
            Write-PctkMachineBanner -Rows $script:Smoke99BannerRows -Tier 'MID'
            [string[]] $comp = @($lines)
            [int] $expectDiff = if ($vt) { 8 } else { 2 }
            if (($full.Count - $comp.Count) -ne $expectDiff) {
                throw ("VT={0}: completo {1} lineas, compacto {2}; esperado {3} menos" -f $vt, $full.Count, $comp.Count, $expectDiff)
            }
            [string] $ct = $comp -join "`n"
            if ($ct -match 'Mateo Villanueva') { throw "VT=${vt}: el compacto todavia dibuja la linea del autor" }
            if ($ct.Contains([string][char]0x2588)) { throw "VT=${vt}: el compacto todavia dibuja el logo de bloques" }
            if ($vt -and -not $ct.Contains('PCTk v2')) { throw 'VT on: el compacto perdio el titulo PCTk v2 de la caja' }
            if ($ct -notmatch 'MID') { throw "VT=${vt}: el compacto perdio el TIER" }
            if ($ct -notmatch 'RTX 3060') { throw "VT=${vt}: el compacto perdio las filas de la PC" }
            if (-not $vt -and $ct -notmatch '=====') { throw 'VT off: el compacto perdio las lineas =' }
        }
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $flagBefore }
}

Test-SmokeFunction 'ConsoleMenu' '#99 handler: [A] a 44 filas entra entero con el banner compacto (no Paged)' {
    # Ancho 90: una columna, el caso que #99 arreglo (con >= 100 van dos columnas, #72).
    $run = Invoke-Smoke99MenuRun -WinH 44 -WinW 90
    if ($run.MenuFrame -lt 0) { throw 'el lector no llego a dibujar el menu interactivo' }
    if ($run.Renders -ne 2) { throw ("esperado 2 renders del header (completo -> compacto); hubo {0}" -f $run.Renders) }
    if ($run.Headers[0] -or -not $run.Headers[1]) { throw ("flags por render: {0}; esperado False,True" -f ($run.Headers -join ',')) }
    if ((($run.Frames[$run.MenuFrame]) -join "`n") -match 'Mateo Villanueva') { throw 'el frame del menu tiene el banner completo' }
    Assert-Smoke99AllItems -Run $run -Ctx 'alto 44'
    if ($script:PctkBannerCompact) { throw 'el flag quedo prendido al volver del lector' }
}

Test-SmokeFunction 'ConsoleMenu' '#99 handler: con alto 60 banner completo y sin redibujo extra' {
    $run = Invoke-Smoke99MenuRun -WinH 60 -WinW 90
    if ($run.Renders -ne 1) { throw ("esperado 1 render del header; hubo {0}" -f $run.Renders) }
    if ($run.Headers[0]) { throw 'el header se dibujo compacto con lugar de sobra' }
    if ((($run.Frames[$run.MenuFrame]) -join "`n") -notmatch 'Mateo Villanueva') { throw 'falta el banner completo' }
    Assert-Smoke99AllItems -Run $run -Ctx 'alto 60'
}

Test-SmokeFunction 'ConsoleMenu' '#99 handler: con alto 30 y ancho 120 el [A] se queda compacto y ya no pagina (dos columnas, #72)' {
    # Antes (#99) a 30 filas paginaba. Desde #72 paso 4, con ancho >= 100 el [A] va
    # en dos columnas y entra sin paginar con el banner compacto.
    $run = Invoke-Smoke99MenuRun -WinH 30 -WinW 120 -SinEstado
    if ($run.MenuFrame -lt 0) { throw 'el lector no llego a dibujar el menu interactivo' }
    if ($run.Renders -ne 2) { throw ("esperado 2 renders del header; hubo {0}" -f $run.Renders) }
    if (-not $run.Headers[1]) { throw 'el ultimo header no fue compacto' }
    [string[]] $plain = @($run.Frames[$run.MenuFrame] | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;?]*[A-Za-z]', '' })
    if (($plain -join "`n") -match 'mostrando') { throw 'a 120x30 el [A] no tendria que paginar' }
    Assert-Smoke72MenuKeys -Lines $plain -Spec (Get-IndividualActionSpec) -Ctx '[A] 120x30'
    if ($script:PctkBannerCompact) { throw 'el flag quedo prendido al volver del lector' }
}

Test-SmokeFunction 'ConsoleMenu' '#99 el flag compacto se apaga al salir del lector, tambien por excepcion' {
    $script:PctkBannerCompact = $false
    [bool] $threw = $false
    try { $null = Invoke-Smoke99MenuRun -WinH 44 -ThrowOnCompactHeader }
    catch { if ($_.Exception.Message -match 'smoke99: header revento') { $threw = $true } else { throw } }
    if (-not $threw) { throw 'el header compacto nunca se dibujo (el lector no prendio el flag)' }
    if ($script:PctkBannerCompact) { throw 'el flag quedo prendido tras la excepcion: el proximo menu/handler arrancaria compacto' }
    $null = Invoke-Smoke99MenuRun -WinH 44
    if ($script:PctkBannerCompact) { throw 'el flag quedo prendido tras una salida normal' }
}

# ─── #72: foto en texto de los menus + despacho por el handler ───────────────
# La red para migrar los menus a tablas de datos sin cambiar lo que se ve. La
# foto corre el HANDLER real de cada menu (Show-MainMenu, Show-IndividualActionsSubmenu,
# Invoke-NamedProfileMenu) con el Read-PctkMenuChoice real sobre una consola
# simulada (patron de Invoke-Smoke99MenuRun) y se compara contra los golden de
# tests\golden\, que escribe SOLO tests\golden\regenerar-menus.ps1 (ese script saca
# New-SmokeMenuFixture, Get-SmokeMenuTarget y Get-SmokeMenuPhoto de este archivo por
# AST: hay una sola definicion). Una foto en rojo es un cambio visible: si fue a
# proposito se regenera el golden en el mismo commit; si no, se arregla el codigo.
function New-SmokeMenuFixture {
    # Perfil y CIM constantes. Sin numeros con decimales: '{0:N2}' depende de la
    # cultura de la maquina y la foto no puede cambiar entre es-AR y en-US.
    return [PSCustomObject]@{
        Profile = [PSCustomObject]@{
            IsWin11 = $true; IsHome = $false; Build = 26100; RamMB = 0
            GpuNames = @('NVIDIA GeForce RTX 3060 Laptop GPU'); HasIGpuOnly = $false; HasDGpu = $true; DGpuVramMb = 6144
            Manufacturer = 'ASUSTeK COMPUTER INC.'; Model = 'TUF Gaming FX506HM'; Family = ''; SystemSku = ''
            SerialNumber = 'ABC123'; Tier = 'MID'; CpuClass = 'Ryzen'
        }
        Cim = [PSCustomObject]@{
            Os  = [PSCustomObject]@{ OSArchitecture = '64 bits'; FreePhysicalMemory = $null }
            Cpu = [PSCustomObject]@{ Name = 'AMD Ryzen 7 5800H with Radeon Graphics'; NumberOfCores = 8; NumberOfLogicalProcessors = 16 }
        }
    }
}

function Get-SmokeMenuTarget {
    # Que handler corre la foto de cada menu, con que tecla sale, que devuelve al
    # salir y como se llaman sus golden.
    param([Parameter(Mandatory)] [ValidateSet('Principal', 'Acciones', 'Receta', 'Fps')] [string] $Menu)
    switch ($Menu) {
        'Principal' { return [PSCustomObject]@{ Handler = 'Show-MainMenu';                 Key = 'X'; Result = 'X'; Golden = 'menu-principal' } }
        'Acciones'  { return [PSCustomObject]@{ Handler = 'Show-IndividualActionsSubmenu'; Key = 'B'; Result = '';  Golden = 'menu-acciones' } }
        'Receta'    { return [PSCustomObject]@{ Handler = 'Invoke-NamedProfileMenu';       Key = 'B'; Result = '';  Golden = 'menu-receta' } }
        # [F] vive en modules\MedicionFps.ps1; su header no dibuja el banner.
        'Fps'       { return [PSCustomObject]@{ Handler = 'Invoke-FpsMeasurement';         Key = 'B'; Result = '';  Golden = 'menu-fps' } }
    }
}

function Get-SmokeMenuPhoto {
    # Foto de un menu a $Width x $Height: el ultimo frame que tiene la linea de
    # ayuda (el del menu interactivo), sin ANSI y cada linea rellenada a $Width,
    # mas la capa de color (por linea, las secuencias SGR en orden; un
    # -ForegroundColor/-BackgroundColor de Write-Host cuenta como {fg=..}/{bg=..}).
    # Corre el handler del menu (Get-SmokeMenuTarget), que sale por su tecla de
    # salida real. Tira si una linea visible pasa $Width (la consola la partiria)
    # o si el frame pasa $Height lineas.
    param(
        [Parameter(Mandatory)] [int] $Width, [Parameter(Mandatory)] [int] $Height,
        [ValidateSet('Principal', 'Acciones', 'Receta', 'Fps')] [string] $Menu = 'Principal'
    )
    $target = Get-SmokeMenuTarget -Menu $Menu
    $fx = New-SmokeMenuFixture
    $smkPhotoSim = @{ Top = 0; Cur = ''; W = $Width; H = $Height; Cim = $fx.Cim; Frames = [System.Collections.Generic.List[object]]::new() }
    $smkPhotoSim.Frames.Add([System.Collections.Generic.List[string]]::new())
    function Write-Host {
        param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline)
        if ($null -ne $ForegroundColor) { $smkPhotoSim.Cur += ([string][char]1 + 'fg=' + [string]$ForegroundColor + [char]1) }
        if ($null -ne $BackgroundColor) { $smkPhotoSim.Cur += ([string][char]1 + 'bg=' + [string]$BackgroundColor + [char]1) }
        $smkPhotoSim.Cur += [string]$Object
        if (-not $NoNewline) {
            $smkPhotoSim.Frames[$smkPhotoSim.Frames.Count - 1].Add($smkPhotoSim.Cur)
            $smkPhotoSim.Cur = ''
            $smkPhotoSim.Top++
        }
    }
    function Clear-Host { $smkPhotoSim.Top = 0; $smkPhotoSim.Cur = ''; $smkPhotoSim.Frames.Add([System.Collections.Generic.List[string]]::new()) }
    function Get-PctkConsoleCursorTop { return [int] $smkPhotoSim.Top }
    function Get-PctkConsoleWindowHeight { return [int] $smkPhotoSim.H }
    function Get-PctkConsoleWindowWidth { return [int] $smkPhotoSim.W }
    function Test-PctkInteractiveConsole { return $true }
    # Sale del loop de teclas enseguida: el lector cae a su fallback plano
    # (Read-Host) y la tecla de salida sale por el despacho real del menu. Una sola
    # tecla: si el menu pide otra entrada es que no termino, y eso tira en vez de colgar.
    function Test-PctkConsoleResized { throw 'smoke72: salir del loop' }
    $smkPhotoSim.Reads = 0
    $smkPhotoSim.Key = $target.Key
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        $smkPhotoSim.Reads++
        if ($smkPhotoSim.Reads -gt 1) { throw ('smoke72: el menu pidio otra entrada despues de la {0} (no termino)' -f $smkPhotoSim.Key) }
        return $smkPhotoSim.Key
    }
    function Get-PctkBannerCim { return $smkPhotoSim.Cim }
    function Get-ServiceState { return $null }

    [bool] $vtBefore      = $script:PctkVT
    [bool] $compactBefore = $script:PctkBannerCompact
    $script:PctkVT = $true
    # La salida se junta en un array: un handler que no devuelve nada, reasignado a
    # una variable [string] ya declarada, la deja en $null (PS 5.1).
    [object[]] $out = @()
    try {
        $out = @(& $target.Handler -MachineProfile $fx.Profile)
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $compactBefore }
    [string] $r = (@($out) -join '')
    if ($r -cne $target.Result) { throw ("{0} no salio por la {1}; devolvio '{2}'" -f $target.Handler, $target.Key, $r) }

    [int] $m = -1
    for ([int] $i = 0; $i -lt $smkPhotoSim.Frames.Count; $i++) {
        if (@($smkPhotoSim.Frames[$i] | Where-Object { $_ -match 'Usa flechas|Flechas \+ Enter' }).Count -gt 0) { $m = $i }
    }
    if ($m -lt 0) { throw 'el menu no llego a dibujar el frame interactivo (sin linea de ayuda)' }
    [object[]] $raw = @($smkPhotoSim.Frames[$m])
    if ($raw.Count -gt $Height) { throw ("{0}x{1}: el frame ocupa {2} lineas, pasa el alto" -f $Width, $Height, $raw.Count) }

    [System.Collections.Generic.List[string]] $txt = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $sgr = [System.Collections.Generic.List[string]]::new()
    for ([int] $i = 0; $i -lt $raw.Count; $i++) {
        [string] $line  = [string]$raw[$i]
        [string] $plain = ($line -replace '\x1b\[[0-9;?]*[A-Za-z]', '') -replace '\x01[^\x01]*\x01', ''
        if ($plain.Length -gt $Width) {
            throw ("{0}x{1}: la linea {2} mide {3} columnas, pasa el ancho: '{4}'" -f $Width, $Height, ($i + 1), $plain.Length, $plain)
        }
        [void] $txt.Add($plain.PadRight($Width))
        [string[]] $codes = @([regex]::Matches($line, '\x1b\[[0-9;]*m|\x01[^\x01]*\x01') | ForEach-Object {
            [string] $v = $_.Value
            if ($v[0] -eq [char]1) { '{' + $v.Trim([char]1) + '}' } else { '\e' + $v.Substring(1) }
        })
        [void] $sgr.Add(($codes -join ' '))
    }
    return [PSCustomObject]@{ Lines = [string[]] $txt.ToArray(); Sgr = [string[]] $sgr.ToArray() }
}

function Assert-SmokeMenuGolden {
    # Compara la foto contra los dos golden del tamanio (texto y color). En rojo
    # dice la primera linea distinta, esperada y obtenida.
    param([int] $Width, [int] $Height, [string] $Menu = 'Principal')
    $photo = Get-SmokeMenuPhoto -Width $Width -Height $Height -Menu $Menu
    [string] $golden = (Get-SmokeMenuTarget -Menu $Menu).Golden
    [string] $dir = Join-Path $PSScriptRoot 'golden'
    foreach ($layer in @(@{ Suffix = '.txt'; Name = 'texto'; Got = $photo.Lines }, @{ Suffix = '.sgr.txt'; Name = 'color'; Got = $photo.Sgr })) {
        [string] $p = Join-Path $dir ('{0}-{1}x{2}{3}' -f $golden, $Width, $Height, $layer.Suffix)
        if (-not (Test-Path -LiteralPath $p)) { throw ("falta el golden {0} (lo escribe tests\golden\regenerar-menus.ps1)" -f $p) }
        [string] $content = [System.IO.File]::ReadAllText($p, [System.Text.UTF8Encoding]::new($false))
        [System.Collections.Generic.List[string]] $exp = [System.Collections.Generic.List[string]]::new([string[]]($content -split '\r?\n'))
        if ($exp.Count -gt 0 -and $exp[$exp.Count - 1] -eq '') { $exp.RemoveAt($exp.Count - 1) }
        [string[]] $got = @($layer.Got)
        [int] $n = [Math]::Max($exp.Count, $got.Count)
        for ([int] $i = 0; $i -lt $n; $i++) {
            [string] $e = if ($i -lt $exp.Count) { $exp[$i] } else { '<sin linea>' }
            [string] $g = if ($i -lt $got.Count) { $got[$i] } else { '<sin linea>' }
            if ($e -cne $g) {
                throw ("{0}x{1} capa {2}, linea {3} de {4} (golden {5}):`n      esperada: '{6}'`n      obtenida: '{7}'" -f $Width, $Height, $layer.Name, ($i + 1), $n, [System.IO.Path]::GetFileName($p), $e.TrimEnd(), $g.TrimEnd())
            }
        }
    }
}

Test-SmokeFunction 'ConsoleMenu' '#72 foto: menu principal a 120x30 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 30
}
Test-SmokeFunction 'ConsoleMenu' '#72 foto: menu principal a 120x44 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 44
}
Test-SmokeFunction 'ConsoleMenu' '#72 foto: submenu [A] a 120x30 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 30 -Menu 'Acciones'
}
Test-SmokeFunction 'ConsoleMenu' '#72 foto: submenu [A] a 120x44 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 44 -Menu 'Acciones'
}
Test-SmokeFunction 'ConsoleMenu' '#72 foto: submenu [2] a 120x30 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 30 -Menu 'Receta'
}
Test-SmokeFunction 'ConsoleMenu' '#72 foto: submenu [F] a 120x30 identico al golden (texto + color)' {
    Assert-SmokeMenuGolden -Width 120 -Height 30 -Menu 'Fps'
}

# ─── #72 paso 4: menus en dos columnas (layout de #99) ───────────────────────
# Con ancho >= 100 y un corte de columna en la tabla (entrada Tipo = 'Columna'),
# Read-PctkMenuChoice reparte el menu en dos columnas (la derecha en x = 60) y
# decide el alto con la columna mas alta: a 120x30 el principal y el [A] entran
# sin paginar. Las fotos corren el handler (Get-SmokeMenuPhoto); las teclas, el
# lector real con una pantalla simulada de caracteres (Write-Host escribe en
# (X, Y), Set-PctkConsoleCursor mueve el cursor: el redibujo surgical se ve).
function Invoke-Smoke72ColumnKeys {
    # Corre Read-PctkMenuChoice en modo interactivo simulado sobre la tabla $Spec,
    # con la cola de teclas $Keys. Cuando la cola se vacia guarda la pantalla
    # (Snap) y sale por el fallback plano: Read-Host devuelve '<fallback>', asi
    # un Result '<FALLBACK>' dice que ninguna tecla eligio.
    # -CursorThrows: Set-PctkConsoleCursor tira (consola que no deja mover el
    # cursor). Clears cuenta los Clear-Host (cada redibujo completo pasa por uno).
    param([Parameter(Mandatory)] [object] $Spec, [object[]] $Keys = @(), [int] $WinW = 120, [int] $WinH = 30, [switch] $CursorThrows)
    $scr = @{ X = 0; Y = 0; W = $WinW; H = $WinH; Lines = [System.Collections.Generic.List[string]]::new()
              Keys = [System.Collections.Generic.Queue[object]]::new(); Snap = $null; Clears = 0 }
    foreach ($k in $Keys) { $scr.Keys.Enqueue($k) }
    function Write-Host {
        param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline)
        [string] $plain = ([string]$Object) -replace '\x1b\[[0-9;?]*[A-Za-z]', ''
        while ($scr.Lines.Count -le $scr.Y) { $scr.Lines.Add('') }
        [string] $ln = $scr.Lines[$scr.Y].PadRight($scr.X + $plain.Length)
        $scr.Lines[$scr.Y] = $ln.Substring(0, $scr.X) + $plain + $ln.Substring($scr.X + $plain.Length)
        $scr.X += $plain.Length
        if (-not $NoNewline) { $scr.Y++; $scr.X = 0 }
    }
    function Clear-Host { $scr.Lines.Clear(); $scr.X = 0; $scr.Y = 0; $scr.Clears++ }
    function Get-PctkConsoleCursorTop { return [int] $scr.Y }
    function Get-PctkConsoleWindowHeight { return [int] $scr.H }
    function Get-PctkConsoleWindowWidth { return [int] $scr.W }
    function Set-PctkConsoleCursor {
        param([int] $X, [int] $Y)
        if ($CursorThrows) { throw 'smoke72c: SetCursorPosition no disponible' }
        $scr.X = $X; $scr.Y = $Y
    }
    function Test-PctkInteractiveConsole { return $true }
    function Test-PctkConsoleResized { return $false }
    function Test-PctkConsoleKeyAvailable {
        if ($scr.Keys.Count -gt 0) { return $true }
        $scr.Snap = [string[]] $scr.Lines.ToArray()
        throw 'smoke72c: sin mas teclas'
    }
    function Read-PctkConsoleKey { return $scr.Keys.Dequeue() }
    function Read-Host { param([Parameter(Position = 0)] $Prompt) return '<fallback>' }
    [scriptblock] $rh = { Clear-Host; Write-PctkMachineBanner -Rows $script:Smoke99BannerRows -Tier 'MID' }
    [bool] $vtBefore = $script:PctkVT
    $script:PctkVT = $true
    try {
        [string] $r = Read-PctkMenuChoice -Rows (ConvertTo-PctkMenuRows -Spec $Spec) -RenderHeader $rh
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $false }
    if ($null -eq $scr.Snap) { $scr.Snap = [string[]] $scr.Lines.ToArray() }
    return [PSCustomObject]@{ Result = $r; Snap = [string[]] $scr.Snap; Clears = [int] $scr.Clears }
}

function New-Smoke72Key {
    # Una tecla para la cola: 'Right'/'Left'/'Up'/'Down'/'Enter' o un caracter.
    param([Parameter(Mandatory)] [string] $Name)
    switch ($Name) {
        'Right' { return [ConsoleKeyInfo]::new([char]0, [ConsoleKey]::RightArrow, $false, $false, $false) }
        'Left'  { return [ConsoleKeyInfo]::new([char]0, [ConsoleKey]::LeftArrow, $false, $false, $false) }
        'Up'    { return [ConsoleKeyInfo]::new([char]0, [ConsoleKey]::UpArrow, $false, $false, $false) }
        'Down'  { return [ConsoleKeyInfo]::new([char]0, [ConsoleKey]::DownArrow, $false, $false, $false) }
        'Enter' { return [ConsoleKeyInfo]::new([char]13, [ConsoleKey]::Enter, $false, $false, $false) }
        default { return [ConsoleKeyInfo]::new([char]$Name, [ConsoleKey]::NoName, $false, $false, $false) }
    }
}

function Get-Smoke72HiKey {
    # La tecla resaltada en la pantalla ('> [k]'); tira si no hay exactamente una.
    param([string[]] $Lines)
    [object[]] $m = @([regex]::Matches(((Get-Smoke72MenuRegion -Lines $Lines) -join "`n"), '> \[([^\]]+)\]'))
    if ($m.Count -ne 1) { throw ("se esperaba 1 opcion resaltada en pantalla; hay {0}" -f $m.Count) }
    return [string] $m[0].Groups[1].Value
}

function Get-Smoke72AclLine {
    # La linea de aclaracion: la que esta justo arriba de la linea de ayuda.
    param([string[]] $Lines)
    for ([int] $i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match 'Flechas \+ Enter|Usa flechas') { return $Lines[$i - 1] }
    }
    throw 'no hay linea de ayuda en pantalla'
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: menu principal a 120x30 en dos columnas, sin paginar, [1] y [A] en la misma fila, <= 118 columnas' {
    $p = Get-SmokeMenuPhoto -Width 120 -Height 30
    [string[]] $lines = @($p.Lines)
    if (($lines -join "`n") -match 'mostrando') { throw 'a 120x30 el principal sigue paginado' }
    Assert-Smoke72MenuKeys -Lines $lines -Spec (Get-MainMenuSpec) -Ctx 'principal 120x30'
    [string[]] $menu = Get-Smoke72MenuRegion -Lines $lines
    [object[]] $fila = @($menu | Where-Object { $_ -match '[ >] \[1\] ' })
    if ($fila.Count -ne 1) { throw ("[1] aparece en {0} filas" -f $fila.Count) }
    if ($fila[0] -notmatch '[ >] \[A\] ') { throw ("[A] no esta en la fila de [1]: '{0}'" -f $fila[0].TrimEnd()) }
    if ($fila[0].IndexOf('[A]') -ne 62) { throw ("la columna derecha no arranca en x=60: [A] en la columna {0}" -f ($fila[0].IndexOf('[A]') - 2)) }
    if ($fila[0] -match 'orden de campo') { throw 'en dos columnas la fila no lleva la aclaracion entre parentesis' }
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: submenu [A] a 120x30 en dos columnas, sin paginar, todas sus teclas' {
    $p = Get-SmokeMenuPhoto -Width 120 -Height 30 -Menu 'Acciones'
    [string[]] $lines = @($p.Lines)
    if (($lines -join "`n") -match 'mostrando') { throw 'a 120x30 el [A] sigue paginado' }
    Assert-Smoke72MenuKeys -Lines $lines -Spec (Get-IndividualActionSpec) -Ctx '[A] 120x30'
    [object[]] $fila = @((Get-Smoke72MenuRegion -Lines $lines) | Where-Object { $_ -match '[ >] \[1\] ' })
    if ($fila.Count -ne 1 -or $fila[0].Length -le 60 -or $fila[0].Substring(60).Trim() -eq '') { throw 'el [A] no tiene columna derecha en la fila de [1]' }
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: a ancho 99 el principal queda en una columna (sin regresion)' {
    # 99 y no 90: en una columna la fila de [A] con su aclaracion mide 91 (ya era
    # asi antes de #72) y la foto a 90 tira por ancho. 99 es el borde del umbral.
    $p = Get-SmokeMenuPhoto -Width 99 -Height 30
    [string[]] $menu = Get-Smoke72MenuRegion -Lines @($p.Lines)
    [object[]] $fila = @($menu | Where-Object { $_ -match '[ >] \[1\] ' })
    if ($fila.Count -ne 1) { throw ("[1] aparece en {0} filas" -f $fila.Count) }
    if ($fila[0] -match '\[A\]') { throw 'a ancho 90 [A] quedo en la fila de [1] (dos columnas)' }
    if ($fila[0] -notmatch '\(paso a paso, en el orden de campo\)') { throw 'en una columna la fila de [1] perdio la aclaracion' }
    if (($menu -join "`n") -notmatch 'Usa flechas|mostrando') { throw 'la linea de ayuda no es la de una columna' }
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: teclas en dos columnas (-> salta y no elige, abajo pasa de [F] a [A], Enter elige, atajo 5)' {
    $spec = Get-MainMenuSpec
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @(New-Smoke72Key 'Right')
    if ($r.Result -ne '<FALLBACK>') { throw ("-> eligio '{0}': en dos columnas tiene que saltar de columna, no elegir" -f $r.Result) }
    if ((Get-Smoke72HiKey -Lines $r.Snap) -ne 'A') { throw ("despues de -> desde [1] el resaltado esta en [{0}]; esperado [A]" -f (Get-Smoke72HiKey -Lines $r.Snap)) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @((New-Smoke72Key 'Right'), (New-Smoke72Key 'Left'))
    if ((Get-Smoke72HiKey -Lines $r.Snap) -ne '1') { throw ("-> y <- desde [1] deja el resaltado en [{0}]; esperado [1]" -f (Get-Smoke72HiKey -Lines $r.Snap)) }
    [object[]] $downs = @(1..10 | ForEach-Object { New-Smoke72Key 'Down' })
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys ($downs[0..8])
    if ((Get-Smoke72HiKey -Lines $r.Snap) -ne 'F') { throw ("9 veces abajo desde [1] resalta [{0}]; esperado [F]" -f (Get-Smoke72HiKey -Lines $r.Snap)) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys $downs
    if ((Get-Smoke72HiKey -Lines $r.Snap) -ne 'A') { throw ("abajo desde [F] resalta [{0}]; esperado [A]" -f (Get-Smoke72HiKey -Lines $r.Snap)) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @((New-Smoke72Key 'Right'), (New-Smoke72Key 'Enter'))
    if ($r.Result -ne 'A') { throw ("-> y Enter devolvio '{0}'; esperado A" -f $r.Result) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @(New-Smoke72Key '5')
    if ($r.Result -ne '5') { throw ("el atajo 5 devolvio '{0}'" -f $r.Result) }
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: la linea de aclaracion sigue al resaltado y queda vacia sin aclaracion' {
    $spec = Get-MainMenuSpec
    $r = Invoke-Smoke72ColumnKeys -Spec $spec
    [string] $acl = (Get-Smoke72AclLine -Lines $r.Snap).TrimEnd()
    if ($acl -ne '  (paso a paso, en el orden de campo)') { throw ("con [1] resaltado la aclaracion dice '{0}'" -f $acl) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @(New-Smoke72Key 'Down')
    $acl = (Get-Smoke72AclLine -Lines $r.Snap).TrimEnd()
    if ($acl -ne '  (cliente especifico)') { throw ("con [2] resaltado la aclaracion dice '{0}'" -f $acl) }
    $r = Invoke-Smoke72ColumnKeys -Spec $spec -Keys @((New-Smoke72Key 'Down'), (New-Smoke72Key 'Down'))
    $acl = (Get-Smoke72AclLine -Lines $r.Snap).TrimEnd()
    if ($acl -ne '') { throw ("con [3] (sin aclaracion) la linea dice '{0}'; esperada vacia" -f $acl) }
}

function Assert-Smoke72PagedTwoColumns {
    # #72 cierre: el paginado en dos columnas (a 120x30 no se activa). Recorre el
    # menu entero con flechas abajo en una ventana de $WinH filas y junta cada
    # pagina por su rango ('mostrando a-b de N'). Verifica que:
    #   - cada pagina entra en el alto (la linea de ayuda, con su newline, no pasa
    #     de la fila WinH-2: la reserva de #46) y dibuja exactamente b-a+1 lineas;
    #   - la opcion resaltada esta siempre a la vista;
    #   - la misma linea de la grilla se ve igual en todas las paginas que la muestran;
    #   - entre todas las paginas se ven las N lineas, y en ellas cada tecla de la
    #     tabla aparece UNA vez, en su columna (x = 0 o x = 60) y en el orden de la tabla.
    param([Parameter(Mandatory)] [object] $Spec, [Parameter(Mandatory)] [int] $WinH, [string] $Ctx)
    # Lo esperado sale de la tabla: la columna derecha arranca en la fila Columna.
    [object[]] $rows = @(ConvertTo-PctkMenuRows -Spec $Spec)
    [object[]] $left = @(); [object[]] $right = @()
    foreach ($r in $rows) {
        if ($right.Count -gt 0 -or ($null -ne $r.PSObject.Properties['Columna'] -and [bool] $r.Columna)) { $right += $r } else { $left += $r }
    }
    [string[]] $expL = @($left | Where-Object { $_.Kind -eq 'Item' } | ForEach-Object { [string] $_.Key })
    [string[]] $expR = @($right | Where-Object { $_.Kind -eq 'Item' } | ForEach-Object { [string] $_.Key })
    if ($expL.Count -eq 0 -or $expR.Count -eq 0) { throw ("{0}: la tabla no tiene corte de columna" -f $Ctx) }
    [int] $n = [Math]::Max(@($left | Where-Object { $_.Kind -ne 'Spacer' }).Count, @($right | Where-Object { $_.Kind -ne 'Spacer' }).Count)
    [string[]] $order = @($rows | Where-Object { $_.Kind -eq 'Item' } | ForEach-Object { [string] $_.Key })

    $grid = @{}
    $tops = [System.Collections.Generic.HashSet[int]]::new()
    for ([int] $k = 0; $k -lt $order.Count; $k++) {
        [object[]] $keys = @()
        if ($k -gt 0) { $keys = @(1..$k | ForEach-Object { New-Smoke72Key 'Down' }) }
        $run = Invoke-Smoke72ColumnKeys -Spec $Spec -WinH $WinH -Keys $keys
        [string[]] $snap = @($run.Snap)
        [string] $at = ("{0} H={1} con [{2}] resaltada" -f $Ctx, $WinH, $order[$k])
        [int[]] $hint = @(for ([int] $i = 0; $i -lt $snap.Count; $i++) { if ($snap[$i] -match 'mostrando \d+-\d+ de \d+') { $i } })
        if ($hint.Count -ne 1) { throw ("{0}: {1} lineas 'mostrando'; el menu no pagino" -f $at, $hint.Count) }
        [int] $h = $hint[0]
        if ($h -gt ($WinH - 2) -or $snap.Count -gt ($WinH - 1)) { throw ("{0}: la pagina no entra en el alto (ayuda en la fila {1}, {2} lineas; max fila {3})" -f $at, $h, $snap.Count, ($WinH - 2)) }
        $m = [regex]::Match($snap[$h], 'mostrando (\d+)-(\d+) de (\d+)')
        [int] $a = [int] $m.Groups[1].Value; [int] $b = [int] $m.Groups[2].Value
        if ([int] $m.Groups[3].Value -ne $n) { throw ("{0}: 'de {1}', la grilla tiene {2} lineas" -f $at, $m.Groups[3].Value, $n) }
        [int] $cnt = $b - $a + 1
        if ($a -lt 1 -or $b -gt $n -or $cnt -lt 3) { throw ("{0}: rango invalido {1}-{2} de {3}" -f $at, $a, $b, $n) }
        [void] $tops.Add($a)
        # Debajo de la grilla: linea en blanco, aclaracion, ayuda. Arriba: blanco o la caja del banner.
        if ($snap[$h - 2].Trim() -ne '') { throw ("{0}: la pagina dibujo una linea de mas: '{1}'" -f $at, $snap[$h - 2].TrimEnd()) }
        [int] $first = $h - 2 - $cnt
        if ($first -lt 1 -or ($snap[$first - 1].Trim() -ne '' -and -not $snap[$first - 1].Contains([string][char]0x255A))) {
            throw ("{0}: arriba de las {1} lineas de la pagina hay otra linea de menu: '{2}'" -f $at, $cnt, $snap[[Math]::Max(0, $first - 1)].TrimEnd())
        }
        [string[]] $page = @($snap[$first..($h - 3)])
        if (@($page | Where-Object { $_ -match ('> \[' + [regex]::Escape($order[$k]) + '\] ') }).Count -ne 1) { throw ("{0}: la opcion resaltada no esta a la vista en {1}-{2}" -f $at, $a, $b) }
        for ([int] $i = 0; $i -lt $cnt; $i++) {
            [char[]] $c = $page[$i].TrimEnd().ToCharArray()
            if ($c.Length -gt 0 -and $c[0] -eq '>') { $c[0] = ' ' }
            if ($c.Length -gt 60 -and $c[60] -eq '>') { $c[60] = ' ' }
            [string] $norm = (-join $c)
            [int] $idx = $a + $i
            if ($grid.ContainsKey($idx) -and $grid[$idx] -ne $norm) { throw ("{0}: la linea {1} de la grilla cambia entre paginas: '{2}' vs '{3}'" -f $at, $idx, $grid[$idx], $norm) }
            $grid[$idx] = $norm
        }
    }
    if ($tops.Count -lt 2) { throw ("{0} H={1}: la ventana nunca se deslizo (paginas desde: {2})" -f $Ctx, $WinH, (@($tops) -join ',')) }
    [System.Collections.Generic.List[string]] $gotL = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $gotR = [System.Collections.Generic.List[string]]::new()
    for ([int] $idx = 1; $idx -le $n; $idx++) {
        if (-not $grid.ContainsKey($idx)) { throw ("{0} H={1}: la linea {2} de {3} no se mostro en ninguna pagina" -f $Ctx, $WinH, $idx, $n) }
        foreach ($mk in @([regex]::Matches($grid[$idx], '\[([^\]\s]{1,3})\] '))) {
            [string] $key = $mk.Groups[1].Value
            if ($order -notcontains $key) { continue }
            if ($mk.Index -eq 2) { $gotL.Add($key) }
            elseif ($mk.Index -eq 62) { $gotR.Add($key) }
            else { throw ("{0} H={1}: [{2}] dibujada en la columna {3} (esperado x=0 o x=60): '{4}'" -f $Ctx, $WinH, $key, ($mk.Index - 2), $grid[$idx]) }
        }
    }
    if (($gotL -join ',') -cne ($expL -join ',')) { throw ("{0} H={1}: columna izquierda paginada [{2}]; la tabla dice [{3}]" -f $Ctx, $WinH, ($gotL -join ','), ($expL -join ',')) }
    if (($gotR -join ',') -cne ($expR -join ',')) { throw ("{0} H={1}: columna derecha paginada [{2}]; la tabla dice [{3}]" -f $Ctx, $WinH, ($gotR -join ','), ($expR -join ',')) }
}

Test-SmokeFunction 'ConsoleMenu' '#72 cierre handler: dos columnas paginadas (principal y [A], alto chico) no pierden ni duplican entradas y cada pagina entra en el alto' {
    # 19 = el alto minimo que pagina (3 lineas por pagina con el banner compacto);
    # 23 y 24 = paginas intermedias. A 120x30 no se pagina (ver los tests de arriba).
    Assert-Smoke72PagedTwoColumns -Spec (Get-MainMenuSpec) -WinH 19 -Ctx 'principal'
    Assert-Smoke72PagedTwoColumns -Spec (Get-MainMenuSpec) -WinH 23 -Ctx 'principal'
    Assert-Smoke72PagedTwoColumns -Spec (Get-IndividualActionSpec) -WinH 19 -Ctx '[A]'
    Assert-Smoke72PagedTwoColumns -Spec (Get-IndividualActionSpec) -WinH 24 -Ctx '[A]'
}

Test-SmokeFunction 'ConsoleMenu' '#72 cierre handler: si Set-PctkConsoleCursor tira, la flecha cae a un redibujo completo y la pantalla queda igual que con cursor' {
    # Read-PctkMenuChoice mueve el resaltado con un redibujo surgical (cursor a la
    # celda); si la consola no deja mover el cursor, el catch pide un redibujo
    # completo para el proximo frame. En dos columnas (120) y en una (99).
    $spec = Get-MainMenuSpec
    foreach ($w in @(120, 99)) {
        $ok  = Invoke-Smoke72ColumnKeys -Spec $spec -WinW $w -Keys @(New-Smoke72Key 'Down')
        $bad = Invoke-Smoke72ColumnKeys -Spec $spec -WinW $w -Keys @(New-Smoke72Key 'Down') -CursorThrows
        if ($bad.Result -ne '<FALLBACK>') { throw ("ancho {0}: con el cursor roto el menu devolvio '{1}'" -f $w, $bad.Result) }
        # Un redibujo completo puede pasar por dos Clear-Host (banner completo y,
        # si no entra, el compacto de #99): se pide que haya mas, no cuantos.
        if ($bad.Clears -le $ok.Clears) { throw ("ancho {0}: con el cursor roto hubo {1} Clear-Host, con cursor {2}: no hubo redibujo completo" -f $w, $bad.Clears, $ok.Clears) }
        [string] $hi = Get-Smoke72HiKey -Lines $bad.Snap
        if ($hi -ne '2') { throw ("ancho {0}: con el cursor roto la flecha abajo dejo resaltada [{1}]; esperado [2]" -f $w, $hi) }
        [string] $sOk  = @($ok.Snap  | ForEach-Object { $_.TrimEnd() }) -join "`n"
        [string] $sBad = @($bad.Snap | ForEach-Object { $_.TrimEnd() }) -join "`n"
        if ($sOk -cne $sBad) { throw ("ancho {0}: la pantalla del redibujo completo difiere de la del surgical:`n{1}`n---`n{2}" -f $w, $sOk, $sBad) }
    }
}

# ─── #143: el [T] (Read-PctkMultiChoice) mueve el cursor por el seam ─────────
# Mismo criterio que el test de arriba, para el lector de seleccion multiple:
# el redibujo surgical (flecha, Espacio) mueve el cursor por Set-PctkConsoleCursor
# y, si la consola no lo deja, el catch pide un redibujo completo. Corre el lector
# REAL con una pantalla simulada de caracteres y una cola de teclas.
function Invoke-Smoke143MultiKeys {
    # Headers cuenta los renders del header (cada redibujo completo pasa por uno);
    # Moves, las llamadas a Set-PctkConsoleCursor. -CursorThrows: el seam tira.
    # Cuando la cola de teclas se vacia, el sondeo tira y el lector devuelve
    # Action = 'fallback'.
    param([object[]] $Keys = @(), [switch] $CursorThrows)
    $scr = @{ X = 0; Y = 0; Lines = [System.Collections.Generic.List[string]]::new()
              Keys = [System.Collections.Generic.Queue[object]]::new(); Headers = 0; Moves = 0 }
    foreach ($k in $Keys) { $scr.Keys.Enqueue($k) }
    function Write-Host {
        param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline)
        [string] $plain = ([string]$Object) -replace '\x1b\[[0-9;?]*[A-Za-z]', ''
        while ($scr.Lines.Count -le $scr.Y) { $scr.Lines.Add('') }
        [string] $ln = $scr.Lines[$scr.Y].PadRight($scr.X + $plain.Length)
        $scr.Lines[$scr.Y] = $ln.Substring(0, $scr.X) + $plain + $ln.Substring($scr.X + $plain.Length)
        $scr.X += $plain.Length
        if (-not $NoNewline) { $scr.Y++; $scr.X = 0 }
    }
    function Clear-Host { $scr.Lines.Clear(); $scr.X = 0; $scr.Y = 0 }
    function Get-PctkConsoleCursorTop { return [int] $scr.Y }
    function Get-PctkConsoleWindowHeight { return 30 }
    function Set-PctkConsoleCursor {
        param([int] $X, [int] $Y)
        $scr.Moves++
        if ($CursorThrows) { throw 'smoke143: SetCursorPosition no disponible' }
        $scr.X = $X; $scr.Y = $Y
    }
    function Test-PctkConsoleResized { return $false }
    function Test-PctkConsoleKeyAvailable {
        if ($scr.Keys.Count -gt 0) { return $true }
        throw 'smoke143: sin mas teclas'
    }
    function Read-PctkConsoleKey { return $scr.Keys.Dequeue() }
    function Show-PctkMenuTooSmallNotice { throw 'smoke143: la consola simulada no tendria que quedar chica' }
    [object[]] $items = @(
        [PSCustomObject]@{ Label = '[ 1] Herramienta A          [diag        ] OK';    Color = 'Green' }
        [PSCustomObject]@{ Label = '[ 2] Herramienta B          [bench       ] falta'; Color = 'DarkYellow' }
        [PSCustomObject]@{ Label = '[ 3] Herramienta C          [sensores    ] falta'; Color = 'DarkYellow' }
    )
    [scriptblock] $rh = { Clear-Host; $scr.Headers++; Write-Host '  HERRAMIENTAS EXTERNAS' }
    [bool] $vtBefore = $script:PctkVT
    $script:PctkVT = $true
    try {
        $res = Read-PctkMultiChoice -Items $items -RenderHeader $rh -Checked ([bool[]]::new($items.Count)) -ActionKeys @('F', 'O', 'T')
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $false }
    return [PSCustomObject]@{ Result = $res; Headers = [int] $scr.Headers; Moves = [int] $scr.Moves; Lines = [string[]] $scr.Lines.ToArray() }
}

Test-SmokeFunction 'ConsoleMenu' '#143 handler [T]: si Set-PctkConsoleCursor tira, Read-PctkMultiChoice cae a un redibujo completo y el resultado es el mismo' {
    [object[]] $keys = @(
        (New-Smoke72Key 'Down')
        [ConsoleKeyInfo]::new([char]' ', [ConsoleKey]::Spacebar, $false, $false, $false)
        (New-Smoke72Key 'Enter')
    )
    $ok  = Invoke-Smoke143MultiKeys -Keys $keys
    $bad = Invoke-Smoke143MultiKeys -Keys $keys -CursorThrows
    foreach ($run in @([PSCustomObject]@{ N = 'con cursor'; R = $ok }, [PSCustomObject]@{ N = 'cursor roto'; R = $bad })) {
        $r = $run.R.Result
        if ([string] $r.Action -cne 'submit') { throw ("{0}: Action '{1}'; esperado 'submit' (Abajo, Espacio, Enter)" -f $run.N, $r.Action) }
        if ([int] $r.HiIdx -ne 1) { throw ("{0}: HiIdx {1}; esperado 1" -f $run.N, $r.HiIdx) }
        [string] $chk = (@($r.Checked) | ForEach-Object { [int] [bool] $_ }) -join ''
        if ($chk -ne '010') { throw ("{0}: Checked {1}; esperado 010 (solo el segundo marcado)" -f $run.N, $chk) }
    }
    # El seam se ejerce: con cursor, flecha y Espacio son redibujo surgical por
    # Set-PctkConsoleCursor y el header se dibuja UNA vez.
    if ($ok.Moves -eq 0) { throw 'Read-PctkMultiChoice no movio el cursor por Set-PctkConsoleCursor ([Console]::SetCursorPosition directo?): su fallback queda sin probar' }
    if ($ok.Headers -ne 1) { throw ("con cursor el header se dibujo {0} veces; esperado 1 (redibujo surgical)" -f $ok.Headers) }
    # El fallback: con el cursor roto, cada tecla que redibuja pide un redibujo completo.
    if ($bad.Moves -eq 0) { throw 'con el cursor roto nadie llamo a Set-PctkConsoleCursor' }
    if ($bad.Headers -le $ok.Headers) { throw ("cursor roto: el header se dibujo {0} veces, con cursor {1}: no hubo redibujo completo" -f $bad.Headers, $ok.Headers) }
    [string] $sOk  = @($ok.Lines  | ForEach-Object { $_.TrimEnd() }) -join "`n"
    [string] $sBad = @($bad.Lines | ForEach-Object { $_.TrimEnd() }) -join "`n"
    if ($sOk -cne $sBad) { throw ("la pantalla del redibujo completo difiere de la del surgical:`n{0}`n---`n{1}" -f $sOk, $sBad) }
    if ($sOk -notmatch '> \[x\] \[ 2\] Herramienta B') { throw ("la pantalla final no muestra la fila 2 resaltada y marcada:`n{0}" -f $sOk) }
    # La flecha sola: el redibujo completo del Espacio taparia un catch roto en la
    # flecha. Sin mas teclas el lector sale por 'fallback' con la pantalla como quedo.
    $ok  = Invoke-Smoke143MultiKeys -Keys @(New-Smoke72Key 'Down')
    $bad = Invoke-Smoke143MultiKeys -Keys @(New-Smoke72Key 'Down') -CursorThrows
    foreach ($run in @([PSCustomObject]@{ N = 'con cursor'; R = $ok }, [PSCustomObject]@{ N = 'cursor roto'; R = $bad })) {
        if ([string] $run.R.Result.Action -cne 'fallback' -or [int] $run.R.Result.HiIdx -ne 1) { throw ("flecha sola {0}: Action '{1}' HiIdx {2}; esperado 'fallback' y 1" -f $run.N, $run.R.Result.Action, $run.R.Result.HiIdx) }
    }
    if ($bad.Headers -le $ok.Headers) { throw ("flecha sola, cursor roto: el header se dibujo {0} veces, con cursor {1}: no hubo redibujo completo" -f $bad.Headers, $ok.Headers) }
    $sOk  = @($ok.Lines  | ForEach-Object { $_.TrimEnd() }) -join "`n"
    $sBad = @($bad.Lines | ForEach-Object { $_.TrimEnd() }) -join "`n"
    if ($sOk -cne $sBad) { throw ("flecha sola: la pantalla del redibujo completo difiere de la del surgical:`n{0}`n---`n{1}" -f $sOk, $sBad) }
    if ($sOk -notmatch '> \[ \] \[ 2\] Herramienta B') { throw ("flecha sola: la fila 2 no quedo resaltada:`n{0}" -f $sOk) }
}

Test-SmokeFunction 'ConsoleMenu' '#72 paso 4 handler: sin PRE el aviso va en la fila PRE del banner y no hay linea suelta' {
    $p = Get-SmokeMenuPhoto -Width 120 -Height 30
    [string] $txt = @($p.Lines) -join "`n"
    if ($txt -match 'Sin PRE para esta PC') { throw 'sigue la linea suelta Sin PRE para esta PC' }
    [object[]] $pre = @($p.Lines | Where-Object { $_ -match ([string][char]0x2551 + ' PRE ') })
    if ($pre.Count -ne 1) { throw ("filas PRE en el banner: {0}" -f $pre.Count) }
    if ($pre[0] -notmatch 'sin PRE  -> tomar PRE \[3\] antes de trabajar') { throw ("la fila PRE no trae el aviso: '{0}'" -f $pre[0].TrimEnd()) }
    # Con PRE la fila queda como antes: fecha y hora, sin aviso.
    $fx = New-SmokeMenuFixture
    # Nombre unico: Write-PctkMachineBanner tiene sus propias variables y el Write-Host
    # sombreado resuelve por la pila.
    $smk72PreOut = [System.Collections.Generic.List[string]]::new()
    $smk72PreFx = $fx
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $smk72PreOut.Add([string]$Object) }
    function Get-PctkBannerCim { return $smk72PreFx.Cim }
    function Get-ServiceState { return [PSCustomObject]@{ pre_taken_at = '2026-11-19T10:05:00-03:00' } }
    function Get-PctkConsoleWindowWidth { return 120 }
    [bool] $vtBefore = $script:PctkVT
    $script:PctkVT = $true
    try { Show-MachineBanner -MachineProfile $fx.Profile -PreAviso } finally { $script:PctkVT = $vtBefore }
    [string] $row = @($smk72PreOut | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;?]*[A-Za-z]', '' } | Where-Object { $_ -match ' PRE ' }) -join ''
    if ($row -notmatch '2026-11-19 10:05' -or $row -match 'tomar PRE') { throw ("con PRE la fila cambio: '{0}'" -f $row) }
}

function Invoke-Smoke72MainMenuRun {
    # Corre Show-MainMenu REAL (o, con -Direct, Invoke-MainMenuDispatch) con los
    # 14 handlers del menu principal sombreados: cada uno anota la llamada. Read-Host
    # devuelve las opciones en orden y cuenta las pausas ([Enter] para continuar);
    # si el menu pide otra opcion con la cola vacia, tira (el menu no termino).
    # -RealGuiado (#136): el [1] corre el service guiado REAL (sus pasos llaman a los
    # handlers sombreados de aca); sin el, Invoke-ServiceGuiado tambien se sombrea.
    param([string[]] $Choices, [bool] $CloseResult = $false, [bool] $UninstallResult = $false, [switch] $Direct, [switch] $RealGuiado)
    $fx = New-SmokeMenuFixture
    $smk72 = @{
        Queue = [System.Collections.Generic.Queue[string]]::new(); Calls = [System.Collections.Generic.List[object]]::new()
        Crashes = [System.Collections.Generic.List[string]]::new(); Out = [System.Text.StringBuilder]::new(); Pauses = 0
        CloseResult = $CloseResult; UninstallResult = $UninstallResult; Cim = $fx.Cim
    }
    foreach ($c in $Choices) { $smk72.Queue.Enqueue($c) }
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) [void] $smk72.Out.AppendLine([string]$Object) }
    function Clear-Host { }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        # #136: la pausa del guiado despues de un paso cuenta tambien como pausa.
        # #139: la pregunta de como quedo el paso tambien; '' = no lo hice (queda pendiente).
        if ([string]$Prompt -match 'Enter\] para (continuar|volver a la lista)|\[H\] hecho') { $smk72.Pauses++; return '' }
        if ($smk72.Queue.Count -eq 0) { throw 'smoke72: el menu pidio otra opcion con la cola vacia (no termino)' }
        return $smk72.Queue.Dequeue()
    }
    function Test-PctkInteractiveConsole { return $false }
    function Get-PctkConsoleWindowWidth { return 120 }
    function Get-PctkBannerCim { return $smk72.Cim }
    function Get-ServiceState { return $null }
    function Write-DispatchCrash { param($ErrorRecord, $Choice, $MenuLabel) $smk72.Crashes.Add(('[{0}] {1}' -f $Choice, $ErrorRecord.Exception.Message)) }
    function Add-Smoke72Call { param([string] $Name, $MachineProfile, [string] $Phase = '') $smk72.Calls.Add([PSCustomObject]@{ Name = $Name; Phase = $Phase; Profile = $MachineProfile }) }
    if (-not $RealGuiado) {
        function Invoke-ServiceGuiado      { param($MachineProfile) Add-Smoke72Call 'Invoke-ServiceGuiado' $MachineProfile; return [bool] $smk72.CloseResult }
    }
    $script:PctkGuiadoMem = $null
    function Invoke-ApplyAutoProfile       { param($MachineProfile) Add-Smoke72Call 'Invoke-ApplyAutoProfile' $MachineProfile }
    function Invoke-NamedProfileMenu       { param($MachineProfile) Add-Smoke72Call 'Invoke-NamedProfileMenu' $MachineProfile }
    function Invoke-DiagnosticSnapshot     { param($Phase, $MachineProfile) Add-Smoke72Call 'Invoke-DiagnosticSnapshot' $MachineProfile ([string]$Phase) }
    function Invoke-DiagnosticCompare      { param($MachineProfile) Add-Smoke72Call 'Invoke-DiagnosticCompare' $MachineProfile }
    function Invoke-DiagnosticBsod         { param($MachineProfile) Add-Smoke72Call 'Invoke-DiagnosticBsod' $MachineProfile }
    function Invoke-DiagnosticDiskHealth   { param($MachineProfile) Add-Smoke72Call 'Invoke-DiagnosticDiskHealth' $MachineProfile }
    function Invoke-ClientReport           { param($MachineProfile) Add-Smoke72Call 'Invoke-ClientReport' $MachineProfile }
    function Invoke-ResearchPrompt         { param($MachineProfile) Add-Smoke72Call 'Invoke-ResearchPrompt' $MachineProfile }
    function Invoke-FpsMeasurement         { param($MachineProfile) Add-Smoke72Call 'Invoke-FpsMeasurement' $MachineProfile }
    function Show-IndividualActionsSubmenu { param($MachineProfile) Add-Smoke72Call 'Show-IndividualActionsSubmenu' $MachineProfile }
    function Show-ToolsMenu                { param($MachineProfile) Add-Smoke72Call 'Show-ToolsMenu' $MachineProfile }
    function Invoke-RawAuditReport         { param($MachineProfile) Add-Smoke72Call 'Invoke-RawAuditReport' $MachineProfile }
    function Invoke-ServiceClose           { Add-Smoke72Call 'Invoke-ServiceClose' $null; return [bool] $smk72.CloseResult }
    function Invoke-UninstallToolkit       { Add-Smoke72Call 'Invoke-UninstallToolkit' $null; return [bool] $smk72.UninstallResult }

    [string] $r = ''
    [object[]] $directOut = @()
    if ($Direct) {
        # Lo que el despacho deja en el pipeline: el caller real no lo captura, asi
        # que todo lo que salga aca se imprime crudo en la consola del cliente.
        $directOut = @(Invoke-MainMenuDispatch -Choice $smk72.Queue.Dequeue() -MachineProfile $fx.Profile)
    } else {
        $r = Show-MainMenu -MachineProfile $fx.Profile
    }
    return [PSCustomObject]@{
        Result = $r; Calls = [object[]] $smk72.Calls.ToArray(); Crashes = [string[]] $smk72.Crashes.ToArray()
        Pauses = $smk72.Pauses; Left = $smk72.Queue.Count; Out = $smk72.Out.ToString(); Profile = $fx.Profile
        DirectOut = $directOut
    }
}

function Assert-Smoke72OneCall {
    # Exactamente una llamada, al handler esperado ('Nombre' o 'Nombre:Fase'), con
    # el perfil que recibio el menu (misma instancia) si el handler lo toma.
    param($Run, [string] $Ctx, [string] $Expected)
    if ($Run.Crashes.Count -gt 0) { throw ("{0}: el handler crasheo: {1}" -f $Ctx, ($Run.Crashes -join ' | ')) }
    if ($Run.Calls.Count -ne 1) { throw ("{0}: {1} llamadas a handlers ({2}); esperada 1 a {3}" -f $Ctx, $Run.Calls.Count, (($Run.Calls | ForEach-Object { $_.Name }) -join ', '), $Expected) }
    $c = $Run.Calls[0]
    [string] $gotName = if ([string]::IsNullOrEmpty([string]$c.Phase)) { [string]$c.Name } else { ('{0}:{1}' -f $c.Name, $c.Phase) }
    if ($gotName -ne $Expected) { throw ("{0}: llamo a {1}; esperado {2}" -f $Ctx, $gotName, $Expected) }
    if ($Expected -notin @('Invoke-ServiceClose', 'Invoke-UninstallToolkit') -and -not [object]::ReferenceEquals($c.Profile, $Run.Profile)) {
        throw ("{0}: {1} no recibio el MachineProfile del menu" -f $Ctx, $Expected)
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: cada tecla del menu principal llama a su handler una vez con el perfil recibido' {
    $expect = @{
        '1' = 'Invoke-ServiceGuiado'; '2' = 'Invoke-NamedProfileMenu'
        '3' = 'Invoke-DiagnosticSnapshot:Pre'; '4' = 'Invoke-DiagnosticSnapshot:Post'
        '5' = 'Invoke-DiagnosticCompare'; '6' = 'Invoke-DiagnosticBsod'; '7' = 'Invoke-DiagnosticDiskHealth'
        '8' = 'Invoke-ClientReport'; 'R' = 'Invoke-ResearchPrompt'; 'F' = 'Invoke-FpsMeasurement'
        'A' = 'Show-IndividualActionsSubmenu'; 'T' = 'Show-ToolsMenu'; 'I' = 'Invoke-RawAuditReport'
        'L' = 'Invoke-ServiceClose'; 'U' = 'Invoke-UninstallToolkit'; 'X' = ''
    }
    [string[]] $keys = @(Get-MainMenuRows | Where-Object { $_.Kind -eq 'Item' } | ForEach-Object { [string]$_.Key })
    if ($keys.Count -ne 16) { throw ('el menu principal tiene {0} teclas; el test cubre 16' -f $keys.Count) }
    foreach ($k in $keys) {
        if (-not $expect.ContainsKey($k)) { throw ("la tecla [{0}] no tiene handler esperado en este test" -f $k) }
        if ($k -eq 'X') {
            $run = Invoke-Smoke72MainMenuRun -Choices @('X')
            if ($run.Result -ne 'X') { throw ("[X]: el menu devolvio '{0}'; esperado 'X'" -f $run.Result) }
            if ($run.Calls.Count -ne 0) { throw ('[X] llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
            if ($run.Pauses -ne 0) { throw ('[X] pauso {0} veces antes de salir' -f $run.Pauses) }
            if ($run.Out -notmatch 'Saliendo de PCTk') { throw '[X] no dijo Saliendo de PCTk' }
            continue
        }
        $run = Invoke-Smoke72MainMenuRun -Choices @($k, 'X')
        Assert-Smoke72OneCall -Run $run -Ctx ("[{0}]" -f $k) -Expected $expect[$k]
        if ($run.Pauses -ne 1) { throw ("[{0}]: {1} pausas despues del handler; esperada 1" -f $k, $run.Pauses) }
        if ($run.Result -ne 'X' -or $run.Left -ne 0) { throw ("[{0}]: el menu no siguio hasta la X (devolvio '{1}', quedaron {2})" -f $k, $run.Result, $run.Left) }
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: [U], [L] y [1] (#136) con $true terminan el menu con U; con $false pausan y siguen' {
    foreach ($k in @('U', 'L', '1')) {
        [string] $h = switch ($k) { 'U' { 'Invoke-UninstallToolkit' } 'L' { 'Invoke-ServiceClose' } default { 'Invoke-ServiceGuiado' } }
        $run = Invoke-Smoke72MainMenuRun -Choices @($k, 'X') -CloseResult $true -UninstallResult $true
        Assert-Smoke72OneCall -Run $run -Ctx ("[{0}] con `$true" -f $k) -Expected $h
        if ($run.Result -ne 'U') { throw ("[{0}] con `$true: el menu devolvio '{1}'; esperado 'U'" -f $k, $run.Result) }
        if ($run.Pauses -ne 0 -or $run.Left -ne 1) { throw ("[{0}] con `$true: el menu no termino al toque ({1} pausas, quedaron {2})" -f $k, $run.Pauses, $run.Left) }
        $run = Invoke-Smoke72MainMenuRun -Choices @($k, 'X') -CloseResult $false -UninstallResult $false
        Assert-Smoke72OneCall -Run $run -Ctx ("[{0}] con `$false" -f $k) -Expected $h
        if ($run.Pauses -ne 1) { throw ("[{0}] con `$false: {1} pausas; esperada 1" -f $k, $run.Pauses) }
        if ($run.Result -ne 'X' -or $run.Left -ne 0) { throw ("[{0}] con `$false: el menu no siguio (devolvio '{1}', quedaron {2})" -f $k, $run.Result, $run.Left) }
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: tecla invalida -> Opcion invalida.; minuscula despacha igual que mayuscula' {
    $run = Invoke-Smoke72MainMenuRun -Choices @('Z', 'X')
    if ($run.Out -notmatch 'Opcion invalida\.') { throw 'la tecla invalida no dijo Opcion invalida.' }
    if ($run.Calls.Count -ne 0) { throw ('la tecla invalida llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
    if ($run.Pauses -ne 1 -or $run.Result -ne 'X') { throw ("tecla invalida: {0} pausas, devolvio '{1}'" -f $run.Pauses, $run.Result) }
    # Por el menu (el lector normaliza) y directo al despacho (que tiene que
    # aceptar minusculas solo: lo llaman tests y callers sin pasar por el lector).
    $run = Invoke-Smoke72MainMenuRun -Choices @('f', 'X')
    Assert-Smoke72OneCall -Run $run -Ctx "menu 'f'" -Expected 'Invoke-FpsMeasurement'
    $run = Invoke-Smoke72MainMenuRun -Choices @('f') -Direct
    Assert-Smoke72OneCall -Run $run -Ctx "despacho directo 'f'" -Expected 'Invoke-FpsMeasurement'
    # [U] y [L] directos descartan el resultado de la accion ($null =): si no, el
    # bool se imprime crudo en la consola del cliente.
    foreach ($k in @('u', 'l')) {
        $run = Invoke-Smoke72MainMenuRun -Choices @($k) -Direct -UninstallResult $true -CloseResult $true
        [string] $h = if ($k -eq 'u') { 'Invoke-UninstallToolkit' } else { 'Invoke-ServiceClose' }
        Assert-Smoke72OneCall -Run $run -Ctx ("despacho directo '{0}'" -f $k) -Expected $h
        if ($run.DirectOut.Count -ne 0) { throw ("el despacho directo de [{0}] dejo {1} objeto(s) en el pipeline: '{2}'" -f $k, $run.DirectOut.Count, ($run.DirectOut -join ', ')) }
    }
}

# ─── #136: el [1] como service guiado ─────────────────────────────────────────
# Los tests corren el HANDLER entero (Invoke-ServiceGuiado) bajo StrictMode y
# EAP=Stop, con los 10 handlers de paso sombreados (anotan la llamada) y las
# teclas guionadas por Read-Host. La pausa despues de un paso ('[Enter] para
# volver a la lista') se cuenta aparte; si el guiado pide otra tecla con la cola
# vacia, tira (no termino). Cada Clear-Host abre un frame nuevo: el ultimo es la
# lista que quedo en pantalla.
function Invoke-Smoke136Run {
    param(
        [string[]] $Keys = @(),
        [object] $State = $null,
        [string] $StateDir = '',
        [string[]] $ThrowOn = @(),
        [bool] $CloseResult = $false,
        [switch] $KeepMemory,
        # La primera entrada de PCTk: la variable de memoria todavia no existe (StrictMode).
        [switch] $UnsetMemory,
        [switch] $Vt,
        # #139: respuestas a la pregunta de como quedo el paso ([H]/[S]/[N]), en orden.
        # Cola vacia -> 'H' (los tests de #136 corren pasos y esperan que queden hechos).
        [string[]] $Answers = @()
    )
    if ($UnsetMemory) { Remove-Variable -Name 'PctkGuiadoMem' -Scope Script -ErrorAction SilentlyContinue }
    elseif (-not $KeepMemory) { $script:PctkGuiadoMem = $null }
    if ([string]::IsNullOrEmpty($StateDir)) {
        $StateDir = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk136-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    }
    $smk136 = @{
        Queue = [System.Collections.Generic.Queue[string]]::new(); Calls = [System.Collections.Generic.List[string]]::new()
        Crashes = [System.Collections.Generic.List[string]]::new(); Frames = [System.Collections.Generic.List[object]]::new()
        Cur = ''; Pauses = 0; State = $State; Dir = $StateDir; ThrowOn = $ThrowOn; CloseResult = $CloseResult; Preselect = $null
        Answers = [System.Collections.Generic.Queue[string]]::new(); Asks = 0
    }
    foreach ($a in $Answers) { $smk136.Answers.Enqueue($a) }
    $smk136.Frames.Add([System.Collections.Generic.List[string]]::new())
    foreach ($k in $Keys) { $smk136.Queue.Enqueue($k) }
    function Write-Host {
        param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline)
        $smk136.Cur += [string]$Object
        if (-not $NoNewline) { $smk136.Frames[$smk136.Frames.Count - 1].Add($smk136.Cur); $smk136.Cur = '' }
    }
    function Clear-Host { $smk136.Cur = ''; $smk136.Frames.Add([System.Collections.Generic.List[string]]::new()) }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        if ([string]$Prompt -match 'volver a la lista') { $smk136.Pauses++; return '' }
        if ([string]$Prompt -match '\[H\] hecho') {
            $smk136.Pauses++; $smk136.Asks++
            if ($smk136.Answers.Count -eq 0) { return 'H' }
            return $smk136.Answers.Dequeue()
        }
        if ($smk136.Queue.Count -eq 0) { throw 'smoke136: el guiado pidio otra tecla con la cola vacia (no termino)' }
        return $smk136.Queue.Dequeue()
    }
    function Get-ServiceState { return $smk136.State }
    function Test-ServiceStateStale { return $false }
    function Get-ServiceGuiadoStatePath { return (Join-Path $smk136.Dir 'guiado.json') }
    function Write-DispatchCrash { param($ErrorRecord, $Choice, $MenuLabel) $smk136.Crashes.Add(('[{0}] {1}' -f $Choice, $ErrorRecord.Exception.Message)) }
    function Add-Smoke136Call {
        param([string] $Name)
        $smk136.Calls.Add($Name)
        if ($smk136.ThrowOn -contains $Name) { throw ('smoke136: {0} revento' -f $Name) }
    }
    function Invoke-DiagnosticSnapshot   { param($Phase, $MachineProfile) Add-Smoke136Call ('Invoke-DiagnosticSnapshot:' + [string]$Phase) }
    function Invoke-DiagnosticBsod       { param($MachineProfile) Add-Smoke136Call 'Invoke-DiagnosticBsod' }
    function Invoke-DiagnosticDiskHealth { param($MachineProfile) Add-Smoke136Call 'Invoke-DiagnosticDiskHealth' }
    function Show-ToolsMenu              { param($MachineProfile, [string[]] $Preselect) $smk136.Preselect = $Preselect; Add-Smoke136Call 'Show-ToolsMenu' }
    function Invoke-ActionOosuGui        { param($MachineProfile) Add-Smoke136Call 'Invoke-ActionOosuGui' }
    function Invoke-ServiceGuiadoApps    { param($MachineProfile) Add-Smoke136Call 'Invoke-ServiceGuiadoApps' }
    function Invoke-ActionStartup        { param($MachineProfile) Add-Smoke136Call 'Invoke-ActionStartup' }
    function Invoke-ApplyAutoProfile     { param($MachineProfile) Add-Smoke136Call 'Invoke-ApplyAutoProfile' }
    function Invoke-FpsMeasurement       { param($MachineProfile) Add-Smoke136Call 'Invoke-FpsMeasurement' }
    function Invoke-ServiceClose         { Add-Smoke136Call 'Invoke-ServiceClose'; return [bool] $smk136.CloseResult }

    [bool] $vtBefore = $script:PctkVT
    if ($Vt) { $script:PctkVT = $true }
    [object[]] $out = @()
    try {
        $out = @(Invoke-ServiceGuiado -MachineProfile (New-SmokeMenuFixture).Profile)
    } finally { $script:PctkVT = $vtBefore }

    # La lista que quedo en pantalla: el ultimo frame que tiene la fila del paso 10.
    [string[]] $last = @()
    foreach ($f in $smk136.Frames) {
        [string[]] $plain = @($f | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;?]*[A-Za-z]', '' })
        if (@($plain | Where-Object { $_ -match '^ [> ] \[.\] 10 ' }).Count -gt 0) { $last = $plain }
    }
    return [PSCustomObject]@{
        Result = $out; Calls = [string[]] $smk136.Calls.ToArray(); Crashes = [string[]] $smk136.Crashes.ToArray()
        Pauses = $smk136.Pauses; Left = $smk136.Queue.Count; Screen = $last; Preselect = $smk136.Preselect; StateDir = $StateDir
        Asks = $smk136.Asks; AnswersLeft = $smk136.Answers.Count
    }
}

function Get-Smoke136Rows {
    # Las filas de pasos de la pantalla: Paso -> @{ Mark ('x','-',' '); Marked (bool); Line }.
    param([string[]] $Screen)
    $rows = @{}
    foreach ($l in $Screen) {
        $m = [regex]::Match($l, '^ ([> ]) \[([x\- ])\] (\d+) ')
        if ($m.Success) { $rows[[int]$m.Groups[3].Value] = [PSCustomObject]@{ Mark = $m.Groups[2].Value; Marked = ($m.Groups[1].Value -eq '>'); Line = $l } }
    }
    if ($rows.Count -ne 10) { throw ("la pantalla del guiado tiene {0} filas de paso; esperadas 10" -f $rows.Count) }
    return $rows
}

function Get-Smoke136Marked {
    param([string[]] $Screen)
    $rows = Get-Smoke136Rows -Screen $Screen
    [int[]] $m = @($rows.Keys | Where-Object { $rows[$_].Marked })
    if ($m.Count -gt 1) { throw ("hay {0} pasos marcados con '>'" -f $m.Count) }
    if ($m.Count -eq 0) { return 0 }
    return $m[0]
}

function New-Smoke136State {
    param([string] $OpenedAt = '2026-11-19T15:40:00-03:00', [object] $PreTakenAt = $null)
    return [PSCustomObject]@{ schema_version = '1.0'; hostname = $env:COMPUTERNAME; opened_at = $OpenedAt; pre_taken_at = $PreTakenAt; open = $true }
}

Test-SmokeFunction 'Guiado136' '#136 (a) Enter corre el paso marcado (1) y la marca queda en el 2, sin correr el 2 solo' {
    $r = Invoke-Smoke136Run -Keys @('', 'B')
    if ($r.Crashes.Count -gt 0) { throw ('crash: {0}' -f ($r.Crashes -join ' | ')) }
    if (($r.Calls -join ',') -ne 'Invoke-DiagnosticSnapshot:Pre') { throw ("Enter llamo a [{0}]; esperado solo Invoke-DiagnosticSnapshot:Pre" -f ($r.Calls -join ',')) }
    if ($r.Pauses -ne 1) { throw ("{0} pausas despues del paso; esperada 1" -f $r.Pauses) }
    if ($r.Left -ne 0) { throw ('quedaron {0} teclas sin leer' -f $r.Left) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[1].Mark -ne 'x') { throw ("el paso 1 no quedo hecho: '{0}'" -f $rows[1].Line) }
    if ((Get-Smoke136Marked -Screen $r.Screen) -ne 2) { throw ("la marca quedo en el paso {0}; esperado 2" -f (Get-Smoke136Marked -Screen $r.Screen)) }
    if (@($r.Result | Where-Object { $_ -eq $true }).Count -gt 0) { throw 'el guiado devolvio $true sin cerrar el service' }
}

Test-SmokeFunction 'Guiado136' '#136 (b) S saltea el paso marcado y la marca avanza, sin correr nada' {
    $r = Invoke-Smoke136Run -Keys @('S', 's', 'B')
    if ($r.Calls.Count -ne 0) { throw ('S corrio [{0}]' -f ($r.Calls -join ',')) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[1].Mark -ne '-' -or $rows[2].Mark -ne '-') { throw ("los pasos 1 y 2 no quedaron salteados: '{0}' / '{1}'" -f $rows[1].Line, $rows[2].Line) }
    if ($rows[1].Line -notmatch 'salteado') { throw ("el salteado no dice salteado: '{0}'" -f $rows[1].Line) }
    if ((Get-Smoke136Marked -Screen $r.Screen) -ne 3) { throw ("la marca quedo en el paso {0}; esperado 3" -f (Get-Smoke136Marked -Screen $r.Screen)) }
}

Test-SmokeFunction 'Guiado136' '#136 (c) un numero corre ese paso aunque este salteado; 4 premarca el paquete de campo' {
    $r = Invoke-Smoke136Run -Keys @('S', '1', '4', 'B')
    if (($r.Calls -join ',') -ne 'Invoke-DiagnosticSnapshot:Pre,Show-ToolsMenu') { throw ("llamo a [{0}]" -f ($r.Calls -join ',')) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[1].Mark -ne 'x') { throw ("el salteado corrido por numero no quedo hecho: '{0}'" -f $rows[1].Line) }
    if ($rows[4].Mark -ne 'x') { throw ("el paso 4 no quedo hecho: '{0}'" -f $rows[4].Line) }
    if ((Get-Smoke136Marked -Screen $r.Screen) -ne 2) { throw ("la marca quedo en el paso {0}; esperado 2 (primer pendiente)" -f (Get-Smoke136Marked -Screen $r.Screen)) }
    [string[]] $paq = @((Get-Content -LiteralPath (Join-Path $repoRoot 'data\paquete-campo.json') -Raw | ConvertFrom-Json).tools | ForEach-Object { [string]$_.id })
    if ((@($r.Preselect) -join ',') -ne ($paq -join ',')) { throw ("el paso 4 premarco [{0}]; el paquete es [{1}]" -f (@($r.Preselect) -join ','), ($paq -join ',')) }
    # 10 tambien es un numero valido; 11 y 0 no corren nada.
    $r = Invoke-Smoke136Run -Keys @('11', '0', 'B')
    if ($r.Calls.Count -ne 0) { throw ('11/0 corrieron [{0}]' -f ($r.Calls -join ',')) }
}

Test-SmokeFunction 'Guiado136' '#136 (d) el estado sobrevive: relanzar con el mismo service muestra hechos/salteados; PRE en disco -> paso 1 [x]; service nuevo -> lista limpia' {
    $st = New-Smoke136State
    $r1 = Invoke-Smoke136Run -State $st -Keys @('2', 'S', 'B')
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $r1.StateDir 'guiado.json'))) { throw 'con service abierto no se escribio guiado.json' }
        # Relanzar SIN la memoria del proceso: lo que se ve sale del disco.
        $r2 = Invoke-Smoke136Run -State $st -StateDir $r1.StateDir -Keys @('B')
        $rows = Get-Smoke136Rows -Screen $r2.Screen
        if ($rows[1].Mark -ne '-') { throw ("relanzado: el paso 1 salteado no persistio: '{0}'" -f $rows[1].Line) }
        if ($rows[2].Mark -ne 'x') { throw ("relanzado: el paso 2 hecho no persistio: '{0}'" -f $rows[2].Line) }
        if ((Get-Smoke136Marked -Screen $r2.Screen) -ne 3) { throw ("relanzado: la marca esta en {0}; esperado 3" -f (Get-Smoke136Marked -Screen $r2.Screen)) }
        if ($r2.Calls.Count -ne 0) { throw ('relanzar corrio [{0}]' -f ($r2.Calls -join ',')) }
        # Service nuevo (otro opened_at) con el mismo archivo: lista limpia.
        $r3 = Invoke-Smoke136Run -State (New-Smoke136State -OpenedAt '2026-11-20T09:00:00-03:00') -StateDir $r1.StateDir -Keys @('B')
        $rows = Get-Smoke136Rows -Screen $r3.Screen
        foreach ($p in 1..10) { if ($rows[$p].Mark -ne ' ') { throw ("service nuevo: el paso {0} no arranco limpio: '{1}'" -f $p, $rows[$p].Line) } }
    } finally { Remove-Item -LiteralPath $r1.StateDir -Recurse -Force -ErrorAction SilentlyContinue }
    # PRE tomado (aunque haya sido por el [3] suelto): paso 1 [x] sin guiado.json.
    $r4 = Invoke-Smoke136Run -State (New-Smoke136State -PreTakenAt '2026-11-19T15:42:00-03:00') -Keys @('B')
    try {
        $rows = Get-Smoke136Rows -Screen $r4.Screen
        if ($rows[1].Mark -ne 'x') { throw ("con PRE en el service el paso 1 sale '{0}'" -f $rows[1].Line) }
        if ((Get-Smoke136Marked -Screen $r4.Screen) -ne 2) { throw ("con PRE la marca esta en {0}; esperado 2" -f (Get-Smoke136Marked -Screen $r4.Screen)) }
        if (($r4.Screen -join "`n") -notmatch 'service abierto 19/11 15:40') { throw 'la cabecera no dice service abierto 19/11 15:40' }
    } finally { Remove-Item -LiteralPath $r4.StateDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Guiado136' '#136 (e) paso 10 con $true -> el guiado devuelve $true y el menu principal termina con U; con $false sigue' {
    $r = Invoke-Smoke136Run -Keys @('10') -CloseResult $true
    if (($r.Calls -join ',') -ne 'Invoke-ServiceClose') { throw ("10 llamo a [{0}]" -f ($r.Calls -join ',')) }
    if (@($r.Result).Count -ne 1 -or $r.Result[0] -ne $true) { throw ("el guiado devolvio '{0}'; esperado `$true" -f (@($r.Result) -join ',')) }
    if ($r.Pauses -ne 0) { throw 'con $true el guiado pauso antes de terminar' }
    $r = Invoke-Smoke136Run -Keys @('10', 'B') -CloseResult $false
    if (@($r.Result | Where-Object { $_ -eq $true }).Count -gt 0) { throw 'con $false el guiado devolvio $true' }
    if ($r.Left -ne 0) { throw 'con $false el guiado no siguio hasta la B' }
    # Por el menu principal REAL: [1] -> guiado real -> 10 -> Invoke-ServiceClose ($true) -> 'U'.
    $run = Invoke-Smoke72MainMenuRun -Choices @('1', '10', 'X') -CloseResult $true -RealGuiado
    if ($run.Crashes.Count -gt 0) { throw ('crash: {0}' -f ($run.Crashes -join ' | ')) }
    if ($run.Result -ne 'U') { throw ("el menu principal devolvio '{0}'; esperado 'U'" -f $run.Result) }
    if ($run.Left -ne 1 -or $run.Pauses -ne 0) { throw ("el menu no termino al toque ({0} pausas, quedaron {1})" -f $run.Pauses, $run.Left) }
    $run = Invoke-Smoke72MainMenuRun -Choices @('1', '10', 'B', 'X') -CloseResult $false -RealGuiado
    # 2 pausas: la del guiado despues del paso 10 y la del menu principal despues del [1].
    if ($run.Result -ne 'X' -or $run.Left -ne 0 -or $run.Pauses -ne 2) { throw ("con `$false el menu devolvio '{0}' ({1} pausas, quedaron {2})" -f $run.Result, $run.Pauses, $run.Left) }
}

Test-SmokeFunction 'Guiado136' '#136 (f) un paso que revienta queda auditado y pendiente, y el guiado sigue' {
    $r = Invoke-Smoke136Run -Keys @('2', '3', 'B') -ThrowOn @('Invoke-DiagnosticBsod')
    if ($r.Crashes.Count -ne 1 -or $r.Crashes[0] -notmatch '^\[2\] smoke136: Invoke-DiagnosticBsod revento') { throw ("crashes: [{0}]" -f ($r.Crashes -join ' | ')) }
    if (($r.Calls -join ',') -ne 'Invoke-DiagnosticBsod,Invoke-DiagnosticDiskHealth') { throw ("despues del crash no siguio: [{0}]" -f ($r.Calls -join ',')) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[2].Mark -ne ' ') { throw ("el paso que revento no quedo pendiente: '{0}'" -f $rows[2].Line) }
    if ($rows[3].Mark -ne 'x') { throw ("el paso siguiente no quedo hecho: '{0}'" -f $rows[3].Line) }
}

Test-SmokeFunction 'Guiado136' '#136 (g) sin service abierto no revienta: cabecera sin service, estado en memoria, sin archivo' {
    $r = Invoke-Smoke136Run -Keys @('3', 'B') -UnsetMemory
    try {
        if ($r.Crashes.Count -gt 0) { throw ('crash: {0}' -f ($r.Crashes -join ' | ')) }
        if (($r.Screen -join "`n") -notmatch 'sin service abierto') { throw 'la cabecera no dice sin service abierto' }
        if (Test-Path -LiteralPath (Join-Path $r.StateDir 'guiado.json')) { throw 'sin service se escribio guiado.json' }
        # Volver a entrar en el mismo proceso: la memoria conserva el paso 3.
        $r2 = Invoke-Smoke136Run -Keys @('B') -StateDir $r.StateDir -KeepMemory
        if ((Get-Smoke136Rows -Screen $r2.Screen)[3].Mark -ne 'x') { throw 'sin service el estado no quedo en memoria' }
    } finally { Remove-Item -LiteralPath $r.StateDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Guiado136' '#136 (h) Show-ToolsMenu con -Preselect marca exactamente el paquete de campo; sin el, nada (como hoy)' {
    [string[]] $paq = @((Get-Content -LiteralPath (Join-Path $repoRoot 'data\paquete-campo.json') -Raw | ConvertFrom-Json).tools | ForEach-Object { [string]$_.id })
    if ($paq.Count -ne 6) { throw ("el paquete de campo tiene {0} ids; esperados 6" -f $paq.Count) }
    [string[]] $man = @((Get-Content -LiteralPath (Join-Path $repoRoot 'tools\manifest.json') -Raw | ConvertFrom-Json).tools | ForEach-Object { [string]$_.name })
    foreach ($id in $paq) { if ($man -notcontains $id) { throw ("el id '{0}' del paquete no esta en tools\manifest.json" -f $id) } }
    $smk136h = @{ Checked = $null; Names = $null }
    function Test-PctkInteractiveConsole { return $true }
    function Read-PctkMultiChoice {
        param($Items, $RenderHeader, $Checked, $InitialHighlight, $LegendLine, $ActionKeys)
        $smk136h.Checked = @($Checked)
        return [PSCustomObject]@{ Action = 'cancel'; Checked = $Checked; HiIdx = 0 }
    }
    function Invoke-Smoke136hMarked {
        [string[]] $n = @()
        for ([int] $i = 0; $i -lt $smk136h.Checked.Count; $i++) { if ($smk136h.Checked[$i]) { $n += $man[$i] } }
        return , $n
    }
    Show-ToolsMenu -MachineProfile ([PSCustomObject]@{}) -Preselect $paq
    [string[]] $got = Invoke-Smoke136hMarked
    if ((($got | Sort-Object) -join ',') -ne (($paq | Sort-Object) -join ',')) { throw ("con -Preselect quedaron marcadas [{0}]; esperado [{1}]" -f ($got -join ','), ($paq -join ',')) }
    Show-ToolsMenu -MachineProfile ([PSCustomObject]@{})
    $got = Invoke-Smoke136hMarked
    if ($got.Count -ne 0) { throw ("sin -Preselect quedaron marcadas [{0}]" -f ($got -join ',')) }
}

Test-SmokeFunction 'Guiado136' '#136 (i) la pantalla del guiado entra en 120x30 sin paginar, <= 118 columnas, los 10 pasos' {
    $r = Invoke-Smoke136Run -State (New-Smoke136State -PreTakenAt '2026-11-19T15:42:00-03:00') -Keys @('S', 'B') -Vt
    try {
        [string[]] $s = $r.Screen
        $null = Get-Smoke136Rows -Screen $s
        # +1: la linea del prompt de Read-Host, que va debajo de lo dibujado.
        if (($s.Count + 1) -gt 29) { throw ("la pantalla ocupa {0} lineas + prompt; a 30 filas tiene que dejar libre la ultima" -f $s.Count) }
        foreach ($l in $s) { if ($l.TrimEnd().Length -gt 118) { throw ("una linea mide {0} columnas (max 118): '{1}'" -f $l.TrimEnd().Length, $l.TrimEnd()) } }
        if (($s -join "`n") -notmatch '\[Enter\] hacer el marcado') { throw 'falta la linea de ayuda' }
        if (($s -join "`n") -match 'mostrando') { throw 'la pantalla quedo paginada' }
    } finally { Remove-Item -LiteralPath $r.StateDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# ─── #139: el guiado marca el estado REAL de cada paso ────────────────────────
# Despues de correr un paso (sin crash) el guiado pregunta como quedo:
# [H] hecho / [S] salteado / [N] o Enter = no lo hice (queda pendiente, y si
# tenia marca se borra). Por el HANDLER, con Read-Host guionado.
Test-SmokeFunction 'Guiado139' '#139 (a) correr un paso y contestar N o Enter -> NO queda hecho, sigue pendiente' {
    $r = Invoke-Smoke136Run -Keys @('', 'B') -Answers @('N')
    if ($r.Crashes.Count -gt 0) { throw ('crash: {0}' -f ($r.Crashes -join ' | ')) }
    if (($r.Calls -join ',') -ne 'Invoke-DiagnosticSnapshot:Pre') { throw ("Enter llamo a [{0}]" -f ($r.Calls -join ',')) }
    if ($r.Asks -ne 1 -or $r.AnswersLeft -ne 0) { throw ("el guiado pregunto {0} vez/veces como quedo el paso (quedaron {1} respuestas); esperada 1" -f $r.Asks, $r.AnswersLeft) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[1].Mark -ne ' ') { throw ("contestando N el paso 1 quedo '{0}'" -f $rows[1].Line) }
    if ((Get-Smoke136Marked -Screen $r.Screen) -ne 1) { throw ("la marca quedo en el paso {0}; esperado 1 (sigue pendiente)" -f (Get-Smoke136Marked -Screen $r.Screen)) }
    $r = Invoke-Smoke136Run -Keys @('3', 'B') -Answers @('')
    if ($r.Asks -ne 1 -or $r.AnswersLeft -ne 0) { throw ("Enter: pregunto {0} vez/veces; esperada 1" -f $r.Asks) }
    if ((Get-Smoke136Rows -Screen $r.Screen)[3].Mark -ne ' ') { throw 'contestando Enter el paso 3 no quedo pendiente' }
}

Test-SmokeFunction 'Guiado139' '#139 (b) H -> hecho; (c) S -> salteado; opcion invalida repregunta' {
    $r = Invoke-Smoke136Run -Keys @('2', 'B') -Answers @('h')
    if ($r.Asks -ne 1 -or $r.AnswersLeft -ne 0) { throw ("H: pregunto {0} vez/veces; esperada 1" -f $r.Asks) }
    if ((Get-Smoke136Rows -Screen $r.Screen)[2].Mark -ne 'x') { throw 'contestando H el paso 2 no quedo hecho' }
    $r = Invoke-Smoke136Run -Keys @('2', 'B') -Answers @('s')
    if ($r.Asks -ne 1 -or $r.AnswersLeft -ne 0) { throw ("S: pregunto {0} vez/veces; esperada 1" -f $r.Asks) }
    $rows = Get-Smoke136Rows -Screen $r.Screen
    if ($rows[2].Mark -ne '-' -or $rows[2].Line -notmatch 'salteado') { throw ("contestando S el paso 2 quedo '{0}'" -f $rows[2].Line) }
    $r = Invoke-Smoke136Run -Keys @('2', 'B') -Answers @('Q', 'H')
    if ($r.Asks -ne 2 -or $r.AnswersLeft -ne 0) { throw ("invalida: pregunto {0} vez/veces; esperadas 2" -f $r.Asks) }
    if ((Get-Smoke136Rows -Screen $r.Screen)[2].Mark -ne 'x') { throw 'despues de la invalida, H no dejo el paso hecho' }
}

Test-SmokeFunction 'Guiado139' '#139 (d) paso ya hecho, re-correrlo y contestar N -> queda pendiente (en memoria y en disco)' {
    $r = Invoke-Smoke136Run -Keys @('3', '3', 'B') -Answers @('H', 'N')
    if ($r.Asks -ne 2 -or $r.AnswersLeft -ne 0) { throw ("sin service: pregunto {0} vez/veces; esperadas 2" -f $r.Asks) }
    if ((Get-Smoke136Rows -Screen $r.Screen)[3].Mark -ne ' ') { throw 'sin service: el paso 3 re-corrido con N siguio marcado' }
    Remove-Item -LiteralPath $r.StateDir -Recurse -Force -ErrorAction SilentlyContinue
    $st = New-Smoke136State
    $r1 = Invoke-Smoke136Run -State $st -Keys @('2', 'B') -Answers @('H')
    try {
        if ((Get-Smoke136Rows -Screen $r1.Screen)[2].Mark -ne 'x') { throw 'con service: el paso 2 no quedo hecho' }
        # Relanzar sin la memoria del proceso: el hecho sale del disco; re-correr y N lo borra.
        $r2 = Invoke-Smoke136Run -State $st -StateDir $r1.StateDir -Keys @('2', 'B') -Answers @('N')
        if ($r2.Asks -ne 1) { throw ("con service: pregunto {0} vez/veces; esperada 1" -f $r2.Asks) }
        if ((Get-Smoke136Rows -Screen $r2.Screen)[2].Mark -ne ' ') { throw 'con service: el paso 2 re-corrido con N siguio marcado' }
        $r3 = Invoke-Smoke136Run -State $st -StateDir $r1.StateDir -Keys @('B')
        $rows = Get-Smoke136Rows -Screen $r3.Screen
        if ($rows[2].Mark -ne ' ') { throw ("relanzado: el borrado no persistio, el paso 2 sale '{0}'" -f $rows[2].Line) }
        if ((Get-Smoke136Marked -Screen $r3.Screen) -ne 1) { throw ("relanzado: la marca esta en {0}; esperado 1" -f (Get-Smoke136Marked -Screen $r3.Screen)) }
    } finally { Remove-Item -LiteralPath $r1.StateDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Guiado139' '#139 (e) un paso que revienta no pregunta: queda pendiente y pausa como antes' {
    $r = Invoke-Smoke136Run -Keys @('2', 'B') -ThrowOn @('Invoke-DiagnosticBsod') -Answers @('H')
    if ($r.Crashes.Count -ne 1) { throw ("crashes: [{0}]" -f ($r.Crashes -join ' | ')) }
    if ($r.Asks -ne 0) { throw ("con crash pregunto {0} vez/veces como quedo; esperado 0" -f $r.Asks) }
    if ($r.Pauses -ne 1) { throw ("con crash {0} pausas; esperada 1" -f $r.Pauses) }
    if ((Get-Smoke136Rows -Screen $r.Screen)[2].Mark -ne ' ') { throw 'el paso que revento no quedo pendiente' }
}

Test-SmokeFunction 'Guiado136' '#136 guard: ningun .ps1 de core/modules/utils/raiz lee auto_disable_known_bloat (AST) y ninguna receta auto la tiene' {
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [object[]] $files = @()
    foreach ($d in @('core', 'modules', 'utils')) { $files += @(Get-ChildItem -LiteralPath (Join-Path $repoRoot $d) -Filter '*.ps1' -File) }
    $files += @(Get-ChildItem -LiteralPath $repoRoot -Filter '*.ps1' -File)
    if ($files.Count -lt 20) { throw ("el barrido encontro solo {0} .ps1: el guard se vacio" -f $files.Count) }
    foreach ($f in $files) {
        $tk = $null; $pe = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $tk, [ref] $pe)
        $found = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and ([string]$n.Value).Contains('auto_disable_known_bloat') }, $true)
        if (@($found).Count -gt 0) { $hits.Add($f.Name) }
    }
    if ($hits.Count -gt 0) { throw ("leen auto_disable_known_bloat: {0}" -f ($hits -join ', ')) }
    [object[]] $recetas = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'data\profiles\auto') -Filter '*.json' -File)
    if ($recetas.Count -ne 3) { throw ("recetas auto: {0}; esperadas 3" -f $recetas.Count) }
    foreach ($j in $recetas) {
        $o = Get-Content -LiteralPath $j.FullName -Raw | ConvertFrom-Json
        if ($null -ne $o.PSObject.Properties['startup'] -and $null -ne $o.startup.PSObject.Properties['auto_disable_known_bloat']) { throw ("{0} todavia tiene startup.auto_disable_known_bloat" -f $j.Name) }
    }
}

# Submenu [A]: Show-IndividualActionsSubmenu REAL con el lector real (fallback
# plano: Read-Host da las opciones en orden) y los 20 Invoke-Action<X> sombreados,
# que anotan la llamada. Si el submenu pide otra opcion con la cola vacia, tira
# (no volvio). La tabla de handlers esperados ($script:Smoke72ActionHandlers) esta
# definida arriba, junto al ruteo de [A][12].
function Invoke-Smoke72ActionsRun {
    param([string[]] $Choices)
    $fx = New-SmokeMenuFixture
    $smk72a = @{
        Queue = [System.Collections.Generic.Queue[string]]::new(); Calls = [System.Collections.Generic.List[object]]::new()
        Crashes = [System.Collections.Generic.List[string]]::new(); Out = [System.Text.StringBuilder]::new(); Pauses = 0; Cim = $fx.Cim
    }
    foreach ($c in $Choices) { $smk72a.Queue.Enqueue($c) }
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) [void] $smk72a.Out.AppendLine([string]$Object) }
    function Clear-Host { }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        if ([string]$Prompt -match 'Enter\] para continuar') { $smk72a.Pauses++; return '' }
        if ($smk72a.Queue.Count -eq 0) { throw 'smoke72: el submenu [A] pidio otra opcion con la cola vacia (no volvio)' }
        return $smk72a.Queue.Dequeue()
    }
    function Test-PctkInteractiveConsole { return $false }
    function Get-PctkConsoleWindowWidth { return 120 }
    function Get-PctkBannerCim { return $smk72a.Cim }
    function Write-DispatchCrash { param($ErrorRecord, $Choice, $MenuLabel) $smk72a.Crashes.Add(('[{0}] {1}' -f $Choice, $ErrorRecord.Exception.Message)) }
    foreach ($h in @($script:Smoke72ActionHandlers.Values)) {
        . ([scriptblock]::Create(('function {0} {{ param($MachineProfile) $smk72a.Calls.Add([PSCustomObject]@{{ Name = ''{0}''; Phase = ''''; Profile = $MachineProfile }}) }}' -f $h)))
    }
    $out = @(Show-IndividualActionsSubmenu -MachineProfile $fx.Profile)
    return [PSCustomObject]@{
        Calls = [object[]] $smk72a.Calls.ToArray(); Crashes = [string[]] $smk72a.Crashes.ToArray()
        Pauses = $smk72a.Pauses; Left = $smk72a.Queue.Count; Out = $smk72a.Out.ToString(); Profile = $fx.Profile; Returned = $out
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: cada tecla de [A] llama a su accion una vez con el perfil recibido y pausa' {
    [string[]] $keys = @(Get-IndividualActionRows | Where-Object { $_.Kind -eq 'Item' -and $_.Key -ne 'B' } | ForEach-Object { [string]$_.Key })
    if ($keys.Count -ne 20) { throw ('el submenu [A] tiene {0} acciones; el test cubre 20' -f $keys.Count) }
    foreach ($k in $keys) {
        if (-not $script:Smoke72ActionHandlers.Contains($k)) { throw ("la tecla [A][{0}] no tiene handler esperado en este test" -f $k) }
        $run = Invoke-Smoke72ActionsRun -Choices @($k, 'B')
        Assert-Smoke72OneCall -Run $run -Ctx ("[A][{0}]" -f $k) -Expected $script:Smoke72ActionHandlers[$k]
        if ($run.Pauses -ne 1) { throw ("[A][{0}]: {1} pausas despues de la accion; esperada 1" -f $k, $run.Pauses) }
        if ($run.Left -ne 0) { throw ("[A][{0}]: el submenu no siguio hasta la B (quedaron {1})" -f $k, $run.Left) }
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: [A] B, b, X y x vuelven sin llamar a nada; tecla invalida -> Opcion invalida. y pausa' {
    foreach ($k in @('B', 'b', 'X', 'x')) {
        $run = Invoke-Smoke72ActionsRun -Choices @($k)
        if ($run.Calls.Count -ne 0) { throw ("[A] '{0}' llamo a {1}" -f $k, (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
        if ($run.Pauses -ne 0) { throw ("[A] '{0}' pauso {1} veces antes de volver" -f $k, $run.Pauses) }
        if ($run.Out -match 'Opcion invalida') { throw ("[A] '{0}' dijo Opcion invalida." -f $k) }
        if ($run.Returned.Count -ne 0) { throw ("[A] '{0}' devolvio {1} objeto(s) al volver" -f $k, $run.Returned.Count) }
    }
    $run = Invoke-Smoke72ActionsRun -Choices @('Z', 'B')
    if ($run.Out -notmatch 'Opcion invalida\.') { throw '[A] la tecla invalida no dijo Opcion invalida.' }
    if ($run.Calls.Count -ne 0) { throw ('[A] la tecla invalida llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
    if ($run.Pauses -ne 1 -or $run.Left -ne 0) { throw ("[A] tecla invalida: {0} pausas, quedaron {1}" -f $run.Pauses, $run.Left) }
}

# Submenu [2]: Invoke-NamedProfileMenu REAL con el lector real (fallback plano). Se
# sombrea lo que cada rama llama primero, para saber que rama corrio sin aplicar
# nada: [1] pregunta el preset (Confirm-Action) y arma la receta
# (New-NamedProfileInteractive); [2] y [3] leen la lista (Get-NamedProfileList), y
# [2] pide el numero (Read-Host) mientras que [3] toma la ultima e importa sin
# preguntar. Todo Confirm-Action dice que no: ninguna rama llega a aplicar.
function Invoke-Smoke72RecetaRun {
    param([string[]] $Choices)
    $fx = New-SmokeMenuFixture
    $smk72r = @{
        Queue = [System.Collections.Generic.Queue[string]]::new(); Ev = [System.Collections.Generic.List[string]]::new()
        Out = [System.Text.StringBuilder]::new(); Pauses = 0; Cim = $fx.Cim; Profile = $fx.Profile; ProfileOk = $true
        Receta = [PSCustomObject]@{ _name = 'Receta smoke' }
    }
    foreach ($c in $Choices) { $smk72r.Queue.Enqueue($c) }
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) [void] $smk72r.Out.AppendLine([string]$Object) }
    function Clear-Host { }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        if ([string]$Prompt -match 'Enter\] para continuar') { $smk72r.Pauses++; return '' }
        if ([string]$Prompt -match 'Selecciona una opcion') {
            if ($smk72r.Queue.Count -eq 0) { throw 'smoke72: el submenu [2] pidio otra opcion con la cola vacia' }
            return $smk72r.Queue.Dequeue()
        }
        $smk72r.Ev.Add(('read:{0}' -f ([string]$Prompt).Trim()))
        return ''
    }
    function Test-PctkInteractiveConsole { return $false }
    function Get-PctkConsoleWindowWidth { return 120 }
    function Get-PctkBannerCim { return $smk72r.Cim }
    function Confirm-Action { param([string] $Title, [string[]] $Lines = @(), [bool] $DefaultYes = $true) $smk72r.Ev.Add(('confirm:{0}' -f $Title)); return $false }
    function New-NamedProfileInteractive {
        param($MachineProfile, [switch] $UseGamingPreset)
        if (-not [object]::ReferenceEquals($MachineProfile, $smk72r.Profile)) { $smk72r.ProfileOk = $false }
        $smk72r.Ev.Add('new'); return $smk72r.Receta
    }
    function Get-NamedProfilePreviewLines {
        param($Profile, $MachineProfile)
        if (-not [object]::ReferenceEquals($MachineProfile, $smk72r.Profile)) { $smk72r.ProfileOk = $false }
        return @('preview')
    }
    function Get-NamedProfileList {
        $smk72r.Ev.Add('list')
        @([PSCustomObject]@{ Name = 'Receta smoke'; Path = 'C:\pctk-fake\receta.json'; IsSample = $false; LastApplied = '2026-01-01T00:00:00' })
    }
    function Import-NamedProfile { param($Path) $smk72r.Ev.Add(('import:{0}' -f $Path)); return $smk72r.Receta }
    function Save-NamedProfile { param($Profile, $Slug) $smk72r.Ev.Add('save'); return 'C:\pctk-fake\receta.json' }
    function Invoke-NamedProfile { $smk72r.Ev.Add('apply'); return $null }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $smk72r.Ev.Add(('audit:{0}' -f $Status)) }
    $out = @(Invoke-NamedProfileMenu -MachineProfile $fx.Profile)
    return [PSCustomObject]@{
        Ev = [string[]] $smk72r.Ev.ToArray(); Out = $smk72r.Out.ToString(); Pauses = $smk72r.Pauses
        Left = $smk72r.Queue.Count; ProfileOk = $smk72r.ProfileOk; Returned = $out
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: [2] 1, 2 y 3 corren su rama una vez, sin pausa propia' {
    $expect = [ordered]@{
        '1' = 'confirm:Usar preset gaming HW-smart? (pre-llena los toggles segun tu hardware; podes sobreescribir cada uno) || new || confirm:Guardar receta ''Receta smoke''? || audit:Cancelled'
        '2' = 'list || read:Numero de receta'
        '3' = 'list || import:C:\pctk-fake\receta.json || confirm:Aplicar receta ''Receta smoke''? || audit:Cancelled'
    }
    [string[]] $keys = @(Get-NamedProfileRows | Where-Object { $_.Kind -eq 'Item' -and $_.Key -ne 'B' } | ForEach-Object { [string]$_.Key })
    if ($keys.Count -ne 3) { throw ('el submenu [2] tiene {0} opciones; el test cubre 3' -f $keys.Count) }
    foreach ($k in $keys) {
        if (-not $expect.Contains($k)) { throw ("la tecla [2][{0}] no tiene rama esperada en este test" -f $k) }
        $run = Invoke-Smoke72RecetaRun -Choices @($k)
        [string] $got = ($run.Ev -join ' || ')
        if ($got -cne $expect[$k]) { throw ("[2][{0}]: corrio`n      {1}`n    esperado`n      {2}" -f $k, $got, $expect[$k]) }
        if (-not $run.ProfileOk) { throw ("[2][{0}]: la rama no recibio el MachineProfile del menu" -f $k) }
        if ($run.Pauses -ne 0) { throw ("[2][{0}]: pauso {1} veces (la pausa es del menu principal)" -f $k, $run.Pauses) }
        if ($run.Left -ne 0) { throw ("[2][{0}]: no consumio la opcion" -f $k) }
        if ($run.Out -match 'Opcion invalida') { throw ("[2][{0}]: dijo Opcion invalida." -f $k) }
        if ($run.Returned.Count -ne 0) { throw ("[2][{0}]: devolvio {1} objeto(s): '{2}'" -f $k, $run.Returned.Count, ($run.Returned -join ', ')) }
    }
}

Test-SmokeFunction 'Router' '#72 despacho por el handler: [2] B y b vuelven sin correr nada; tecla invalida -> Opcion invalida.' {
    foreach ($k in @('B', 'b')) {
        $run = Invoke-Smoke72RecetaRun -Choices @($k)
        if ($run.Ev.Count -ne 0) { throw ("[2] '{0}' corrio {1}" -f $k, ($run.Ev -join ' || ')) }
        if ($run.Out -match 'Opcion invalida') { throw ("[2] '{0}' dijo Opcion invalida." -f $k) }
        if ($run.Pauses -ne 0 -or $run.Left -ne 0) { throw ("[2] '{0}': {1} pausas, quedaron {2}" -f $k, $run.Pauses, $run.Left) }
    }
    $run = Invoke-Smoke72RecetaRun -Choices @('Z')
    if ($run.Out -notmatch 'Opcion invalida\.') { throw '[2] la tecla invalida no dijo Opcion invalida.' }
    if ($run.Ev.Count -ne 0) { throw ('[2] la tecla invalida corrio {0}' -f ($run.Ev -join ' || ')) }
    if ($run.Pauses -ne 0 -or $run.Left -ne 0) { throw ("[2] tecla invalida: {0} pausas, quedaron {1}" -f $run.Pauses, $run.Left) }
}

# Submenu [F] (modules\MedicionFps.ps1): Invoke-FpsMeasurement REAL con el lector
# real (fallback plano: Read-Host da las opciones en orden) y las tres funciones
# de las opciones sombreadas: anotan la llamada y el OutputRootOverride recibido.
# -Throws hace que esa funcion tire (para ver el crash del despacho). Si el
# submenu pide otra opcion con la cola vacia, tira (no volvio).
function Invoke-Smoke72FpsRun {
    param([string[]] $Choices, [string] $Throws = '')
    $smk72f = @{
        Queue = [System.Collections.Generic.Queue[string]]::new(); Calls = [System.Collections.Generic.List[object]]::new()
        Crashes = [System.Collections.Generic.List[string]]::new(); Out = [System.Text.StringBuilder]::new(); Pauses = 0; Reads = 0
        Throws = $Throws; Root = 'C:\pctk-smoke72-fps-root'
    }
    foreach ($c in $Choices) { $smk72f.Queue.Enqueue($c) }
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) [void] $smk72f.Out.AppendLine([string]$Object) }
    function Clear-Host { }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        if ([string]$Prompt -match 'Enter\] para continuar') { $smk72f.Pauses++; return '' }
        if ($smk72f.Queue.Count -eq 0) { throw 'smoke72: el submenu [F] pidio otra opcion con la cola vacia (no volvio)' }
        $smk72f.Reads++
        return $smk72f.Queue.Dequeue()
    }
    function Test-PctkInteractiveConsole { return $false }
    function Get-PctkConsoleWindowWidth { return 120 }
    function Write-DispatchCrash { param($ErrorRecord, $Choice, $MenuLabel) $smk72f.Crashes.Add(('{0} [{1}] {2}' -f $MenuLabel, $Choice, $ErrorRecord.Exception.Message)) }
    function Invoke-FpsCaptureBatch {
        param([string] $OutputRootOverride = '<sin pasar>')
        $smk72f.Calls.Add([PSCustomObject]@{ Name = 'Invoke-FpsCaptureBatch'; Root = $OutputRootOverride })
        if ($smk72f.Throws -eq 'Invoke-FpsCaptureBatch') { throw 'smoke72: la captura revento' }
        return [PSCustomObject]@{ Lote = 'no tiene que imprimirse' }
    }
    function Invoke-FpsCompareMenu {
        param([string] $OutputRootOverride = '<sin pasar>')
        $smk72f.Calls.Add([PSCustomObject]@{ Name = 'Invoke-FpsCompareMenu'; Root = $OutputRootOverride })
        if ($smk72f.Throws -eq 'Invoke-FpsCompareMenu') { throw 'smoke72: la comparacion revento' }
        return [PSCustomObject]@{ Cmp = 'no tiene que imprimirse' }
    }
    function Show-FpsBenchGuide {
        $smk72f.Calls.Add([PSCustomObject]@{ Name = 'Show-FpsBenchGuide'; Root = $null })
        if ($smk72f.Throws -eq 'Show-FpsBenchGuide') { throw 'smoke72: la guia revento' }
    }
    $out = @(Invoke-FpsMeasurement -MachineProfile ([PSCustomObject]@{ Dummy = $true }) -OutputRootOverride $smk72f.Root)
    return [PSCustomObject]@{
        Calls = [object[]] $smk72f.Calls.ToArray(); Crashes = [string[]] $smk72f.Crashes.ToArray(); Reads = $smk72f.Reads
        Pauses = $smk72f.Pauses; Left = $smk72f.Queue.Count; Out = $smk72f.Out.ToString(); Root = $smk72f.Root; Returned = $out
    }
}

Test-SmokeFunction 'MedicionFps' '#72 despacho por el handler: cada tecla de [F] llama a su funcion una vez (1 y 2 con el OutputRootOverride recibido) y pausa' {
    $expect = [ordered]@{ '1' = 'Invoke-FpsCaptureBatch'; '2' = 'Invoke-FpsCompareMenu'; '3' = 'Show-FpsBenchGuide' }
    [string[]] $keys = @(Get-FpsMenuRows | Where-Object { $_.Kind -eq 'Item' -and $_.Key -ne 'B' } | ForEach-Object { [string]$_.Key })
    if ($keys.Count -ne 3) { throw ('el submenu [F] tiene {0} opciones; el test cubre 3' -f $keys.Count) }
    foreach ($k in $keys) {
        if (-not $expect.Contains($k)) { throw ("la tecla [F][{0}] no tiene funcion esperada en este test" -f $k) }
        $run = Invoke-Smoke72FpsRun -Choices @($k, 'B')
        [string] $names = (($run.Calls | ForEach-Object { $_.Name }) -join ', ')
        if ($run.Calls.Count -ne 1 -or $run.Calls[0].Name -cne $expect[$k]) { throw ("[F][{0}]: llamo a '{1}'; esperado {2} una vez" -f $k, $names, $expect[$k]) }
        if ($k -ne '3' -and $run.Calls[0].Root -cne $run.Root) { throw ("[F][{0}]: {1} recibio OutputRootOverride '{2}'; esperado '{3}'" -f $k, $expect[$k], $run.Calls[0].Root, $run.Root) }
        if ($run.Pauses -ne 1) { throw ("[F][{0}]: {1} pausas despues de la opcion; esperada 1" -f $k, $run.Pauses) }
        if ($run.Left -ne 0) { throw ("[F][{0}]: el submenu no siguio hasta la B (quedaron {1})" -f $k, $run.Left) }
        if ($run.Out -match 'Opcion invalida') { throw ("[F][{0}]: dijo Opcion invalida." -f $k) }
        if ($run.Out -match 'no tiene que imprimirse') { throw ("[F][{0}]: imprimio lo que devolvio la opcion" -f $k) }
        if ($run.Returned.Count -ne 0) { throw ("[F][{0}]: el submenu devolvio {1} objeto(s)" -f $k, $run.Returned.Count) }
    }
}

Test-SmokeFunction 'MedicionFps' '#72 despacho por el handler: [F] B y b vuelven sin llamar a nada; invalida -> Opcion invalida. y pausa; vacio vuelve a mostrar sin pausa' {
    foreach ($k in @('B', 'b')) {
        $run = Invoke-Smoke72FpsRun -Choices @($k)
        if ($run.Calls.Count -ne 0) { throw ("[F] '{0}' llamo a {1}" -f $k, (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
        if ($run.Pauses -ne 0) { throw ("[F] '{0}' pauso {1} veces antes de volver" -f $k, $run.Pauses) }
        if ($run.Out -match 'Opcion invalida') { throw ("[F] '{0}' dijo Opcion invalida." -f $k) }
        if ($run.Returned.Count -ne 0) { throw ("[F] '{0}' devolvio {1} objeto(s) al volver" -f $k, $run.Returned.Count) }
    }
    $run = Invoke-Smoke72FpsRun -Choices @('Z', 'B')
    if ($run.Out -notmatch 'Opcion invalida\.') { throw '[F] la tecla invalida no dijo Opcion invalida.' }
    if ($run.Calls.Count -ne 0) { throw ('[F] la tecla invalida llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
    if ($run.Pauses -ne 1 -or $run.Left -ne 0) { throw ("[F] tecla invalida: {0} pausas, quedaron {1}" -f $run.Pauses, $run.Left) }
    # Vacio: el menu se vuelve a mostrar (otra lectura) sin pausa ni llamada.
    $run = Invoke-Smoke72FpsRun -Choices @('', 'B')
    if ($run.Calls.Count -ne 0) { throw ('[F] vacio llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
    if ($run.Pauses -ne 0) { throw ("[F] vacio pauso {0} veces" -f $run.Pauses) }
    if ($run.Out -match 'Opcion invalida') { throw '[F] vacio dijo Opcion invalida.' }
    if ($run.Reads -ne 2 -or $run.Left -ne 0) { throw ("[F] vacio: {0} lecturas (esperadas 2), quedaron {1}" -f $run.Reads, $run.Left) }
}

Test-SmokeFunction 'MedicionFps' '#72 despacho por el handler: [F] una opcion que tira -> Write-DispatchCrash con submenu [F], pausa, y el loop sigue' {
    $run = Invoke-Smoke72FpsRun -Choices @('2', 'B') -Throws 'Invoke-FpsCompareMenu'
    if ($run.Calls.Count -ne 1 -or $run.Calls[0].Name -cne 'Invoke-FpsCompareMenu') { throw ('[F] crash: llamo a {0}' -f (($run.Calls | ForEach-Object { $_.Name }) -join ', ')) }
    if ($run.Crashes.Count -ne 1) { throw ('[F] crash: Write-DispatchCrash corrio {0} veces' -f $run.Crashes.Count) }
    if ($run.Crashes[0] -notmatch '^submenu \[F\] \[2\] smoke72: la comparacion revento$') { throw ("[F] crash: Write-DispatchCrash recibio '{0}'" -f $run.Crashes[0]) }
    if ($run.Pauses -ne 1) { throw ("[F] crash: {0} pausas; esperada 1" -f $run.Pauses) }
    if ($run.Left -ne 0) { throw ("[F] crash: el loop no siguio hasta la B (quedaron {0})" -f $run.Left) }
}

function Get-Smoke72MenuKeyLiteralHits {
    # Funciones del menu principal (las que leen su tabla o lo despachan) que
    # comparan algo contra una tecla literal del menu: la intercepcion por tecla
    # hardcodeada que #72 saco de Show-MainMenu. El despacho de la tabla queda
    # afuera. Por AST: un comentario que nombra 'L' no cuenta.
    param([System.Management.Automation.Language.Ast] $Ast, [string[]] $Keys, [string] $Source)
    [string[]] $menuFns = @('Get-MainMenuSpec', 'Get-MainMenuRows', 'Get-MainMenuEntry', 'Invoke-MainMenuDispatch')
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $scanned = [System.Collections.Generic.List[string]]::new()
    foreach ($fn in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
        if ($fn.Name -eq 'Invoke-MainMenuDispatch') { continue }
        [string[]] $called = @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [string] $_.GetCommandName() })
        if (@($called | Where-Object { $menuFns -contains $_ }).Count -eq 0) { continue }
        [void] $scanned.Add($fn.Name)
        foreach ($b in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true))) {
            if ($b.Operator.ToString() -notmatch '^[IC](eq|ne|like|notlike|match|notmatch|in|notin|contains|notcontains)$') { continue }
            foreach ($side in @($b.Left, $b.Right)) {
                if ($side -is [System.Management.Automation.Language.StringConstantExpressionAst] -and @($Keys | Where-Object { $_ -eq $side.Value }).Count -gt 0) {
                    [void] $hits.Add(('{0}:{1} {2}: {3}' -f $Source, $b.Extent.StartLineNumber, $fn.Name, $b.Extent.Text))
                }
            }
        }
        foreach ($sw in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.SwitchStatementAst] }, $true))) {
            foreach ($clause in @($sw.Clauses)) {
                $cond = $clause.Item1
                if ($cond -is [System.Management.Automation.Language.StringConstantExpressionAst] -and @($Keys | Where-Object { $_ -eq $cond.Value }).Count -gt 0) {
                    [void] $hits.Add(('{0}:{1} {2}: switch {3}' -f $Source, $cond.Extent.StartLineNumber, $fn.Name, $cond.Extent.Text))
                }
            }
        }
    }
    return [PSCustomObject]@{ Hits = [string[]] $hits.ToArray(); Scanned = [string[]] $scanned.ToArray() }
}

Test-SmokeFunction 'Router' '#72 guard: ninguna funcion del producto (core\, modules\, utils\, raiz) compara la eleccion del menu principal contra una tecla literal (AST)' {
    [string[]] $keys = @(@((Get-MainMenuSpec).Entradas) | Where-Object { $_.Tipo -eq 'Opcion' } | ForEach-Object { [string] $_.Tecla })
    if (@($keys | Where-Object { $_ -in @('X', 'U', 'L') }).Count -ne 3) { throw ('la tabla perdio X/U/L: {0}' -f ($keys -join ',')) }
    # Anti-vacuidad 1: el detector caza la forma vieja (if y switch) en un AST de muestra.
    $tk = $null; $pe = $null
    $muestra = [System.Management.Automation.Language.Parser]::ParseInput(
        "function Show-Muestra { `$r = Get-MainMenuRows; `$choice = Read-Host; if (`$choice -eq 'L') { }; switch (`$choice) { 'X' { } } }", [ref] $tk, [ref] $pe)
    [int] $nMuestra = @((Get-Smoke72MenuKeyLiteralHits -Ast $muestra -Keys $keys -Source 'muestra').Hits).Count
    if ($nMuestra -ne 2) { throw ("el detector no caza la intercepcion hardcodeada en la muestra ({0} de 2)" -f $nMuestra) }
    # El barrido: el mismo que el guard de Read-PctkMenuChoice, preguntandole a las
    # carpetas y no a una lista de archivos: core\, modules\ (recursivo), utils\
    # (recursivo: ahi viven la tabla y los lectores) y los .ps1 de la raiz. Hasta
    # el cierre de #72 barria solo core\: una intercepcion por tecla literal en un
    # modulo pasaba verde; hasta #143, lo mismo en utils\.
    $sources = [ordered]@{
        'core'    = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'core') -Filter '*.ps1' -File)
        'modules' = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'modules') -Filter '*.ps1' -File -Recurse)
        'utils'   = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'utils') -Filter '*.ps1' -File -Recurse)
        'raiz'    = @(Get-ChildItem -LiteralPath $repoRoot -Filter '*.ps1' -File)
    }
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $scanned = [System.Collections.Generic.List[string]]::new()
    foreach ($src in $sources.Keys) {
        # Anti-vacuidad 2: cada carpeta del barrido aporta archivos con funciones (si
        # una se muda o el filtro deja de ver algo, el guard no queda verde por vacio).
        [int] $fnCount = 0
        foreach ($f in @($sources[$src])) {
            $tk = $null; $pe = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $tk, [ref] $pe)
            $fnCount += @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)).Count
            $r = Get-Smoke72MenuKeyLiteralHits -Ast $ast -Keys $keys -Source ($f.FullName.Substring($repoRoot.Length).TrimStart('\'))
            foreach ($h in @($r.Hits)) { [void] $hits.Add($h) }
            foreach ($s in @($r.Scanned)) { [void] $scanned.Add($s) }
        }
        if (@($sources[$src]).Count -eq 0 -or $fnCount -eq 0) { throw ('el barrido de {0} no vio archivos con funciones ({1} archivos, {2} funciones): el guard quedaria verde por vacuidad' -f $src, @($sources[$src]).Count, $fnCount) }
    }
    # Anti-vacuidad 3: el loop del menu principal tiene que estar entre lo barrido.
    if (-not $scanned.Contains('Show-MainMenu')) { throw ('el barrido no vio Show-MainMenu (vio: {0}): el guard quedaria verde por vacuidad' -f ($scanned -join ', ')) }
    # #143: y el lector de la tabla en utils\ (Get-MainMenuRows llama a Get-MainMenuSpec).
    if (-not $scanned.Contains('Get-MainMenuRows')) { throw ('el barrido no vio Get-MainMenuRows de utils\ (vio: {0}): utils\ quedaria afuera' -f ($scanned -join ', ')) }
    if ($hits.Count -gt 0) {
        throw ('intercepcion por tecla literal fuera de la tabla ({0}); la decide Salida en Get-MainMenuSpec -> {1}' -f $hits.Count, ($hits -join ' | '))
    }
}
function Get-Smoke72ChoiceLiteralHits {
    # Toda funcion que llame a Read-PctkMenuChoice (la que define el alcance: un
    # submenu nuevo queda cubierto solo) y compare la eleccion contra un string
    # literal: if/-eq/-in/-like/... o un switch con clausulas literales. La
    # eleccion es la variable asignada desde Read-PctkMenuChoice, y lo que se
    # derive de ella por expresion pura ($up = $c.ToUpperInvariant()); lo que pasa
    # por un comando (Get-PctkMenuEntry -Choice $c) ya es la tabla y no cuenta.
    # Por AST: un comentario que nombra 'B' no cuenta.
    param([System.Management.Automation.Language.Ast] $Ast, [string] $Source)
    $isReader = { param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Read-PctkMenuChoice' }
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $scanned = [System.Collections.Generic.List[string]]::new()
    foreach ($fn in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
        if ($null -eq $fn.Body.Find($isReader, $true)) { continue }
        [void] $scanned.Add($fn.Name)
        # Variables que llevan la eleccion (punto fijo: la derivada de una derivada tambien).
        $tainted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $assigns = @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
        [bool] $grew = $true
        while ($grew) {
            $grew = $false
            foreach ($a in $assigns) {
                $left = $a.Left
                while ($left -is [System.Management.Automation.Language.ConvertExpressionAst] -or $left -is [System.Management.Automation.Language.AttributedExpressionAst]) { $left = $left.Child }
                if ($left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
                [string] $name = $left.VariablePath.UserPath
                if ($tainted.Contains($name)) { continue }
                [bool] $fromReader = $null -ne $a.Right.Find($isReader, $true)
                [bool] $derived = $false
                if (-not $fromReader -and $null -eq $a.Right.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                    $derived = @($a.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $tainted.Contains($n.VariablePath.UserPath) }, $true)).Count -gt 0
                }
                if ($fromReader -or $derived) { [void] $tainted.Add($name); $grew = $true }
            }
        }
        $carries = {
            param($node)
            if ($null -ne $node.Find($isReader, $true)) { return $true }
            return @($node.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $tainted.Contains($n.VariablePath.UserPath) }, $true)).Count -gt 0
        }
        $literals = {
            param($node)
            return @($node.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and -not [string]::IsNullOrEmpty($n.Value) }, $true)).Count -gt 0
        }
        foreach ($b in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true))) {
            if ($b.Operator.ToString() -notmatch '^[IC]?(eq|ne|like|notlike|match|notmatch|in|notin|contains|notcontains)$') { continue }
            if (((& $carries $b.Left) -and (& $literals $b.Right)) -or ((& $carries $b.Right) -and (& $literals $b.Left))) {
                [void] $hits.Add(('{0}:{1} {2}: {3}' -f $Source, $b.Extent.StartLineNumber, $fn.Name, $b.Extent.Text))
            }
        }
        foreach ($sw in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.SwitchStatementAst] }, $true))) {
            if (-not (& $carries $sw.Condition)) { continue }
            foreach ($clause in @($sw.Clauses)) {
                if ($clause.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst] -and -not [string]::IsNullOrEmpty($clause.Item1.Value)) {
                    [void] $hits.Add(('{0}:{1} {2}: switch {3}' -f $Source, $clause.Item1.Extent.StartLineNumber, $fn.Name, $clause.Item1.Extent.Text))
                }
            }
        }
    }
    return [PSCustomObject]@{ Hits = [string[]] $hits.ToArray(); Scanned = [string[]] $scanned.ToArray() }
}

Test-SmokeFunction 'Router' '#72 guard: ninguna funcion del producto (core\, modules\, utils\, raiz) que llame a Read-PctkMenuChoice compara la eleccion contra una tecla literal (AST)' {
    # Anti-vacuidad 1: el detector caza las formas viejas en un AST de muestra: if
    # directo, -in, switch sobre una derivada y la comparacion en linea; y no marca
    # lo que decide la tabla (Salida de la entrada) ni un comentario.
    $tk = $null; $pe = $null
    $muestra = [System.Management.Automation.Language.Parser]::ParseInput(@'
function Show-Muestra {
    [string] $c = Read-PctkMenuChoice -Rows $r -RenderHeader $h
    # if ($c -eq 'B') { return }
    if ($c -eq 'B') { return }
    if ($c -in @('X', 'Q')) { return }
    $up = $c.ToUpperInvariant()
    switch ($up) { '1' { } default { } }
    if ((Read-PctkMenuChoice -Rows $r -RenderHeader $h) -eq '2') { }
    $entry = Get-PctkMenuEntry -Spec $s -Choice $c
    if ([string] $entry.Salida -eq 'Vuelve') { return }
}
'@, [ref] $tk, [ref] $pe)
    [string[]] $hm = @((Get-Smoke72ChoiceLiteralHits -Ast $muestra -Source 'muestra').Hits)
    if ($hm.Count -ne 4) { throw ("el detector cazo {0} de 4 en la muestra: {1}" -f $hm.Count, ($hm -join ' | ')) }
    # El barrido: todo lo de producto, preguntandole a las carpetas y no a una lista
    # de archivos (si el codigo se muda o aparece un menu nuevo, sigue guardando):
    # core\, modules\ (recursivo: un submenu puede vivir en su modulo, como [F]),
    # utils\ (recursivo: ahi viven los lectores y la tabla; hasta #143 no se
    # barria) y los .ps1 de la raiz del repo.
    $sources = [ordered]@{
        'core'    = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'core') -Filter '*.ps1' -File)
        'modules' = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'modules') -Filter '*.ps1' -File -Recurse)
        'utils'   = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'utils') -Filter '*.ps1' -File -Recurse)
        'raiz'    = @(Get-ChildItem -LiteralPath $repoRoot -Filter '*.ps1' -File)
    }
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [System.Collections.Generic.List[string]] $scanned = [System.Collections.Generic.List[string]]::new()
    foreach ($src in $sources.Keys) {
        # Anti-vacuidad por carpeta, igual que el guard del menu principal: cada
        # carpeta del barrido aporta archivos con funciones.
        [int] $fnCount = 0
        foreach ($f in @($sources[$src])) {
            $tk = $null; $pe = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $tk, [ref] $pe)
            $fnCount += @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)).Count
            $r = Get-Smoke72ChoiceLiteralHits -Ast $ast -Source ($f.FullName.Substring($repoRoot.Length).TrimStart('\'))
            foreach ($h in @($r.Hits)) { [void] $hits.Add($h) }
            foreach ($s in @($r.Scanned)) { [void] $scanned.Add($s) }
        }
        if (@($sources[$src]).Count -eq 0 -or $fnCount -eq 0) { throw ('el barrido de {0} no vio archivos con funciones ({1} archivos, {2} funciones): el guard quedaria verde por vacuidad' -f $src, @($sources[$src]).Count, $fnCount) }
    }
    # Anti-vacuidad 2: los menus de seleccion unica tienen que estar entre lo barrido
    # ([T] no llama a Read-PctkMenuChoice: tiene su lector de seleccion multiple).
    # Invoke-FpsMeasurement ([F]) vive en modules\: si el barrido vuelve a ser solo
    # core\, esto lo caza.
    foreach ($must in @('Show-MainMenu', 'Show-IndividualActionsSubmenu', 'Invoke-NamedProfileMenu', 'Invoke-FpsMeasurement')) {
        if (-not $scanned.Contains($must)) { throw ('el barrido no vio {0} (vio: {1}): el guard quedaria verde por vacuidad' -f $must, ($scanned -join ', ')) }
    }
    if ($hits.Count -gt 0) {
        throw ('eleccion de menu comparada contra una tecla literal ({0}); el despacho sale de la tabla -> {1}' -f $hits.Count, ($hits -join ' | '))
    }
}
Test-SmokeFunction 'Router' '#46 Get-PctkBannerCim: consulta CIM UNA vez por sesion (1122 ms medidos por consulta)' {
    # Medido 2026-09-09 en la maquina de Mateo: Win32_Processor tarda ~1040 ms y
    # Win32_OperatingSystem ~28 ms. Eso corria en CADA redibujo completo del menu
    # (Show-MachineBanner vive en el $RenderHeader de los tres menus), y con la
    # paginacion de #46 el redibujo completo paso de raro a rutinario. Resultado:
    # las teclas se encolaban mas rapido de lo que se dibujaba.
    $script:PctkSmokeCimCount = 0
    function Get-CimInstance {
        param([string] $ClassName, $ErrorAction)
        $script:PctkSmokeCimCount++
        return [PSCustomObject]@{ OSArchitecture = '64 bits'; Name = 'CPU de prueba'; NumberOfCores = 8; NumberOfLogicalProcessors = 16 }
    }
    $script:PctkBannerCimCache = $null      # sesion limpia
    $null = Get-PctkBannerCim
    [int] $tras1 = $script:PctkSmokeCimCount
    if ($tras1 -lt 1) { throw "la primera llamada deberia consultar CIM; conteo=$tras1" }
    $null = Get-PctkBannerCim
    $null = Get-PctkBannerCim
    [int] $tras3 = $script:PctkSmokeCimCount
    if ($tras3 -ne $tras1) {
        throw "Get-PctkBannerCim re-consulto CIM: $tras1 consultas tras la 1ra llamada, $tras3 tras la 3ra. Cada consulta cuesta ~1 s y esto corre en cada redibujo del menu."
    }
    $script:PctkBannerCimCache = $null      # no contaminar los tests que siguen
}
Test-SmokeFunction 'Router' '#46 wiring: Show-MachineBanner NO consulta CIM directo (usa el cache)' {
    # Guard estructural, house rule "testear el wiring, no solo la funcion pura":
    # el cache de arriba no sirve de nada si el banner sigue llamando a
    # Get-CimInstance por su cuenta. Se lee el CODIGO FUENTE, igual que el guard
    # de #46 en ConsoleMenu.
    $fn = Get-Command -Name 'Show-MachineBanner' -CommandType Function -ErrorAction SilentlyContinue
    if ($null -eq $fn) { throw 'Show-MachineBanner no esta definida' }
    [string] $body = $fn.Definition
    if ($body -match 'Get-CimInstance') {
        throw 'Show-MachineBanner llama a Get-CimInstance directo -- vuelve el costo de ~1122 ms por redibujo completo del menu (#46)'
    }
    if ($body -notmatch 'Get-PctkBannerCim') {
        throw 'Show-MachineBanner no usa Get-PctkBannerCim -- el cache quedo desconectado'
    }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Get-PctkMenuViewport: sigue la fila resaltada sin des-sincronizarse' {
    # target adelante del budget -> la ventana se desliza para que quede al fondo
    [int] $vt = Get-PctkMenuViewport -TargetPos 7 -CurrentViewTop 0 -Budget 5 -TotalCompactRows 20
    if ($vt -ne 3) { throw "target=7 budget=5 deberia dar viewTop=3; got $vt" }
    # target atras del viewTop -> sube directo a mostrarlo primero
    [int] $vt2 = Get-PctkMenuViewport -TargetPos 1 -CurrentViewTop $vt -Budget 5 -TotalCompactRows 20
    if ($vt2 -ne 1) { throw "target=1 (antes del viewTop) deberia dar viewTop=1; got $vt2"}
    # target al final de la lista -> clampa a maxTop, nunca se pasa del final
    [int] $vt3 = Get-PctkMenuViewport -TargetPos 19 -CurrentViewTop $vt2 -Budget 5 -TotalCompactRows 20
    if ($vt3 -ne 15) { throw "target=19 (ultimo, total=20, budget=5) deberia clampar a viewTop=15; got $vt3" }
    # target dentro de la ventana actual -> no se mueve (evita redibujos de mas)
    [int] $vt4 = Get-PctkMenuViewport -TargetPos 16 -CurrentViewTop $vt3 -Budget 5 -TotalCompactRows 20
    if ($vt4 -ne $vt3) { throw "target dentro de la ventana visible no deberia mover viewTop; $vt3 -> $vt4" }
}
Test-SmokeFunction 'ConsoleMenu' '#46 wiring: Read-PctkMenuChoice y Read-PctkMultiChoice llaman a Get-PctkMenuLayout' {
    # Guard estructural (no de comportamiento): el house rule de este repo es
    # "testear el handler, no solo la funcion pura" -- Get-PctkMenuLayout ya esta
    # probada arriba, pero eso no prueba que el LOOP REAL la use. Como
    # [Console]::ReadKey/WindowHeight no se pueden mockear en smoke (tiran bajo
    # input redirigido, por diseño -- ver Test-PctkInteractiveConsole), esta es
    # la verificacion mas fuerte que se puede hacer sin abrir una consola real.
    [string] $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'utils\ConsoleMenu.ps1'
    [string] $src  = Get-Content -LiteralPath $path -Raw
    foreach ($fnName in @('Read-PctkMenuChoice', 'Read-PctkMultiChoice')) {
        # extraer el cuerpo de la funcion hasta la siguiente "function " top-level
        [int] $start = $src.IndexOf("function $fnName ")
        if ($start -lt 0) { throw "$fnName no encontrada en ConsoleMenu.ps1" }
        [int] $nextFn = $src.IndexOf("`nfunction ", $start + 10)
        [string] $body = if ($nextFn -gt 0) { $src.Substring($start, $nextFn - $start) } else { $src.Substring($start) }
        if ($body -notmatch 'Get-PctkMenuLayout') {
            throw "$fnName no llama a Get-PctkMenuLayout -- el redibujo completo dejaria de medir el alto real (bug #46 de nuevo)"
        }
        if ($body -notmatch 'TooSmall') {
            throw "$fnName no maneja el modo TooSmall (opcion c del plan D7: avisar en vez de romper)"
        }
    }
}

# ─── #46 (auditoria 2026-09-09): el aviso de TooSmall tiene que poder LEERSE ──
# Hallazgo de la auditoria del commit 9186063: el multi-select avisaba con
# Write-PctkWarn y devolvia Action=fallback al toque. El caller hace `return`,
# el menu de arriba redibuja con Clear-Host y el aviso se borra antes de que
# alguien lo lea: el operador ve un flash y un [T] que aparenta no hacer nada
# -- el mismo sintoma que el bug #46, justo en el camino que existe para
# explicarlo. El aviso se movio a Show-PctkMenuTooSmallNotice, AFUERA del loop
# de ReadKey, para poder probar el comportamiento de verdad (avisa + espera) en
# vez de mirar el texto del archivo.
Test-SmokeFunction 'ConsoleMenu' '#46 Show-PctkMenuTooSmallNotice: avisa Y ESPERA (si no, el Clear-Host de arriba se lo come)' {
    $script:d7Avisos = @()
    $script:d7Espero = $false
    # sombreado local: el lookup de comandos de PowerShell es dinamico, asi que
    # la funcion resuelve estas y no las reales (mismo patron que ya usa el
    # smoke para Write-PctkWarn mas abajo).
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:d7Avisos += $Text }
    function Read-Host      { param([string] $Prompt) $script:d7Espero = $true; return '' }

    Show-PctkMenuTooSmallNotice '  [!] probe de auditoria'

    if ($script:d7Avisos.Count -ne 1) { throw ('esperaba 1 aviso en pantalla; hubo {0}' -f $script:d7Avisos.Count) }
    if ($script:d7Avisos[0] -notmatch 'probe de auditoria') { throw "el aviso no es el que se paso: $($script:d7Avisos[0])" }
    if (-not $script:d7Espero) { throw 'no espero al operador -- el Clear-Host del menu de arriba borra el aviso antes de que se lea (regresion del hallazgo de auditoria)' }
}
Test-SmokeFunction 'ConsoleMenu' '#46 Show-PctkMenuTooSmallNotice: una consola sin input no convierte el aviso en crash' {
    $script:d7Avisos2 = @()
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:d7Avisos2 += $Text }
    function Read-Host      { param([string] $Prompt) throw 'no hay consola de entrada (headless)' }

    # main.ps1 corre con $ErrorActionPreference='Stop': si el Read-Host de cortesia
    # escapara, el aviso seria mas grave que lo que avisa. Espejar esa preferencia.
    $ErrorActionPreference = 'Stop'
    Show-PctkMenuTooSmallNotice '  [!] probe headless'

    if ($script:d7Avisos2.Count -ne 1) { throw 'el aviso tiene que salir igual cuando no hay input real' }
}
Test-SmokeFunction 'ConsoleMenu' '#46 wiring: la rama TooSmall del multi-select usa el aviso CON pausa' {
    # Guard del hallazgo: alcanza con que alguien vuelva a poner un Write-PctkWarn
    # pelado ahi para que el aviso deje de leerse, y ningun test de comportamiento
    # lo caza (la rama vive adentro del loop de ReadKey, que no se puede mockear).
    [string] $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'utils\ConsoleMenu.ps1'
    [string] $src  = Get-Content -LiteralPath $path -Raw
    [int] $start = $src.IndexOf('function Read-PctkMultiChoice ')
    if ($start -lt 0) { throw 'Read-PctkMultiChoice no encontrada en ConsoleMenu.ps1' }
    [int] $nextFn = $src.IndexOf("`nfunction ", $start + 10)
    [string] $body = if ($nextFn -gt 0) { $src.Substring($start, $nextFn - $start) } else { $src.Substring($start) }
    if ($body -notmatch 'Show-PctkMenuTooSmallNotice') {
        throw 'Read-PctkMultiChoice no usa Show-PctkMenuTooSmallNotice -- el aviso de TooSmall se borra sin leerse (hallazgo de la auditoria de 9186063)'
    }
}

# ─── Router: renderHeader robusto ante '& main.ps1' (regresion) ──────────────
# Canary del bug del gate 2026-06-07: el renderHeader que dibuja el banner NO debe
# usar .GetNewClosure(). Ese closure queda atado a un modulo dinamico que solo ve
# funciones GLOBALES; con '& main.ps1' (vs powershell -File) main.ps1 corre en un
# script-scope hijo y el closure no resuelve Show-MachineBanner -> CommandNotFound.
# El smoke NO lo reproduce funcionalmente (corre todo en un scope via -File), por eso
# el guard es estructural. Fix = scriptblock plano + $script:var (lookup dinamico).
Test-SmokeFunction 'Router' 'renderHeader sin GetNewClosure (sobrevive a "& main.ps1")' {
    # #26-B: barre TODO core\, no solo Router.ps1. Cuando los handlers salieron a
    # ActionHandlers.ps1 este canario quedaba verde por vacuidad -- seguia mirando
    # un archivo del que el codigo se habia ido. Un guard estructural atado a UN
    # path deja de guardar en cuanto el codigo se muda.
    [string] $coreDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'core'
    [string[]] $hits = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $coreDir -Filter '*.ps1' -File)) {
        foreach ($linea in @(Get-Content -LiteralPath $f.FullName | Where-Object { $_ -match '\.GetNewClosure\(' })) {
            $hits += ('{0}: {1}' -f $f.Name, $linea.Trim())
        }
    }
    if ($hits.Count -gt 0) {
        throw ('core\ usa .GetNewClosure() ({0}): rompe el render con "& main.ps1" (el closure no ve Show-MachineBanner). Usar scriptblock plano + $script:var. -> {1}' -f $hits.Count, ($hits -join ' | '))
    }
}

Test-SmokeFunction 'StaticCheck' '#26-B: los handlers de accion no volvieron a Router.ps1' {
    # El split existe para que Router.ps1 sea menu + dispatch y nada mas. Sin este
    # guard el god-file vuelve de a poco: cada accion nueva definida "ahi nomas"
    # y en un año son otras 1.400 lineas. Que se rompa es la señal de que el
    # handler nuevo va a core\ActionHandlers.ps1.
    [string] $coreDir    = Join-Path (Split-Path -Parent $PSScriptRoot) 'core'
    [string] $routerPath = Join-Path $coreDir 'Router.ps1'
    [string] $ahPath     = Join-Path $coreDir 'ActionHandlers.ps1'

    if (-not (Test-Path -LiteralPath $ahPath)) { throw 'falta core\ActionHandlers.ps1' }

    [string[]] $enRouter = @(
        Select-String -Path $routerPath -Pattern '^function Invoke-Action' |
            ForEach-Object { $_.Line.Trim() }
    )
    if ($enRouter.Count -gt 0) {
        throw ('Router.ps1 volvio a definir handlers de accion ({0}): van a core\ActionHandlers.ps1 -> {1}' -f $enRouter.Count, ($enRouter -join ' | '))
    }

    [int] $enAh = @(Select-String -Path $ahPath -Pattern '^function Invoke-Action').Count
    if ($enAh -lt 19) {
        throw ('ActionHandlers.ps1 define {0} handlers de accion, esperaba al menos 19' -f $enAh)
    }
}

# ─── ConsoleTheme: VT + capa de helpers de output (estructural) ──────────────
# En smoke el output esta redirigido -> Enable-PctkVT da false y todo cae al
# render 16-color/texto. Estos tests verifican el contrato del FALLBACK: presencia,
# no-throw, devuelve bool, y que los Get-* NO emiten ANSI crudo con VT off.
# En consola interactiva el primer test PRENDE el VT ($script:PctkVT queda $true
# el resto de la corrida): el de 'Get-* ... con VT off' fija $script:PctkVT = $false
# adentro y lo restaura, asi prueba el fallback en todo entorno sin SKIP.
Test-SmokeFunction 'ConsoleTheme' 'Enable-PctkVT presente + devuelve bool + no-throw' {
    if ($null -eq (Get-Command 'Enable-PctkVT' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Enable-PctkVT no encontrado'
    }
    $r = Enable-PctkVT
    if ($r -isnot [bool]) { throw ('Enable-PctkVT no devolvio bool; got {0}' -f $r.GetType().Name) }
    $t = Test-PctkVT
    if ($t -isnot [bool]) { throw 'Test-PctkVT no devolvio bool' }
}
Test-SmokeFunction 'ConsoleTheme' 'helpers de tema presentes' {
    [string[]] $fns = @(
        'Write-PctkLine','Write-PctkOk','Write-PctkWarn','Write-PctkErr','Write-PctkHint',
        'Write-PctkWork','Write-PctkSection','Write-PctkValue','Write-PctkActionTitle',
        'Get-PctkBadge','Write-PctkDivider','ConvertTo-PctkAnsiFg','Get-PctkKindSpec',
        'Write-PctkMachineBanner','Get-PctkGrad'
    )
    foreach ($fn in $fns) {
        if ($null -eq (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) { throw "$fn no encontrado" }
    }
}
Test-SmokeFunction 'ConsoleTheme' 'helpers de output no-throw con VT off' {
    # Sub-scriptblock con *>$null: no ensuciamos el reporte; un throw igual propaga.
    & {
        Write-PctkLine -Text 'x' -Kind 'ok'
        Write-PctkOk 'x'; Write-PctkWarn 'x'; Write-PctkErr 'x'; Write-PctkHint 'x'
        Write-PctkWork 'x'; Write-PctkSection 'x'; Write-PctkValue 'x'; Write-PctkValue ''
        Write-PctkActionTitle 'TITULO DE PRUEBA'
        Write-PctkDivider 20
    } *> $null
}
Test-SmokeFunction 'ConsoleTheme' 'Get-* no emiten ANSI crudo con VT off' {
    # VT off fijado aca, no heredado del entorno: en consola real el test de
    # Enable-PctkVT lo deja prendido. Se restaura para no cambiar el resto de la corrida.
    [bool] $prevVT = $script:PctkVT
    $script:PctkVT = $false
    try {
        [char] $esc = [char]27
        [string] $b = Get-PctkBadge 'OK' 'ok'
        if ($b.IndexOf($esc) -ge 0) { throw 'Get-PctkBadge emitio ESC con VT off' }
        if ($b -ne '[OK]')          { throw ("Get-PctkBadge VT off esperado '[OK]'; got '{0}'" -f $b) }
        [string] $g = Get-PctkGrad 'abc' 255 170 40 95 108 124
        if ($g.IndexOf($esc) -ge 0) { throw 'Get-PctkGrad emitio ESC con VT off' }
        if ($g -ne 'abc')           { throw ("Get-PctkGrad VT off esperado 'abc'; got '{0}'" -f $g) }
        [string] $f = ConvertTo-PctkAnsiFg 'Green'
        if ($f -ne '')              { throw ("ConvertTo-PctkAnsiFg VT off esperado ''; got '{0}'" -f $f) }
    } finally { $script:PctkVT = $prevVT }
}
Test-SmokeFunction 'ConsoleTheme' 'Get-PctkKindSpec: shape + 16-color por kind' {
    $s = Get-PctkKindSpec 'ok'
    foreach ($k in @('R','G','B','C16')) {
        if (-not $s.ContainsKey($k)) { throw "Get-PctkKindSpec sin clave $k" }
    }
    if ($s.C16 -ne 'Green') { throw ("kind 'ok' C16 esperado Green; got {0}" -f $s.C16) }
    if ((Get-PctkKindSpec 'err').C16  -ne 'Red')      { throw "kind 'err' C16 != Red" }
    if ((Get-PctkKindSpec 'hint').C16 -ne 'DarkGray') { throw "kind 'hint' C16 != DarkGray" }
    if ((Get-PctkKindSpec 'zzz').C16  -ne 'Gray')     { throw "kind desconocido C16 != Gray (default value)" }
}

# --- P5: Release.ps1 falla con exit 1 y verifica lo publicado contra la API ---
# v2.7.0 quedo 9 dias como tag SIN release: el token habia vencido, el catch de
# Release.ps1 imprimio un mensaje rojo y el script termino con exit 0. Nadie lo vio.
#
# Se corre el SCRIPT REAL (una copia byte a byte en TEMP, para que dist\ caiga ahi
# y no en el repo), invocado como lo invoca el flujo de release, y se mira el exit
# code. NO una funcion suelta: el bug vivia en el wiring (catch -> fin normal).
#
# SEGURIDAD: los bordes que salen a la red o a git estan shadoweados por dobles que
# TIRAN ante cualquier llamada inesperada (otra URL, otro repo, otro token). El
# token de la sesion se reemplaza por uno falso mientras corre el escenario y se
# restaura al final: aunque la maquina tenga GITHUB_TOKEN configurado, publicar de
# verdad desde aca es imposible.
function Invoke-ReleaseSmokeScenario {
    param(
        [Parameter(Mandatory)] [string] $Scenario,
        [switch] $Dirty
    )

    # Espejo de produccion: Release.ps1 corre via -File, con EAP por defecto.
    $ErrorActionPreference = 'Continue'

    [string] $srcScript = Join-Path $repoRoot 'Release.ps1'
    [string] $tmpRoot   = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-release-smoke-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpRoot | Out-Null
    Copy-Item -LiteralPath $srcScript -Destination (Join-Path $tmpRoot 'Release.ps1')
    [System.IO.File]::WriteAllText((Join-Path $tmpRoot 'Launch.ps1'), "`$GitHubRepo = 'smoke-test/no-existe'`n")

    $relCtx = @{
        Scenario = $Scenario
        Repo     = 'smoke-test/no-existe'
        Version  = '0.0.0-smoke'
        Token    = 'smoke-token-falso-no-publica'
        Calls    = [System.Collections.Generic.List[string]]::new()
        Uploads  = @{}
        GetDone  = $false
    }

    # Doble de git: solo 'status' (guard de arbol sucio) y 'archive' (ZIP falso).
    function git {
        [object[]] $a = @($args)
        [void] $relCtx.Calls.Add('git ' + ($a -join ' '))
        if ($a -contains 'status') {
            $global:LASTEXITCODE = 0
            if ($relCtx.Scenario -eq 'dirty') { return ' M algo.ps1' }
            return ''
        }
        if ($a -contains 'archive') {
            if ($relCtx.Scenario -eq 'archive-fail') { $global:LASTEXITCODE = 128; return }
            [int] $i = [array]::IndexOf($a, '-o')
            if ($i -lt 0) { throw 'DOBLE git: archive sin -o' }
            [byte[]] $fake = [byte[]] (@(80, 75, 5, 6) + @(0) * 18)
            [System.IO.File]::WriteAllBytes([string] $a[$i + 1], $fake)
            $global:LASTEXITCODE = 0
            return
        }
        throw ('DOBLE git: llamada inesperada: git {0}' -f ($a -join ' '))
    }

    # Doble de la API de GitHub. Tira ante cualquier cosa que no sea el repo de
    # prueba con el token falso.
    function Invoke-RestMethod {
        [CmdletBinding()]
        param(
            [string] $Uri,
            [string] $Method = 'Get',
            [System.Collections.IDictionary] $Headers,
            [string] $ContentType,
            [object] $Body
        )
        if ($null -eq $Headers -or [string] $Headers['Authorization'] -ne ('token ' + $relCtx.Token)) {
            throw ('DOBLE: Authorization inesperado en {0} {1}' -f $Method, $Uri)
        }
        [void] $relCtx.Calls.Add(('{0} {1}' -f $Method.ToUpperInvariant(), $Uri))
        [string] $api    = 'https://api.github.com/repos/' + $relCtx.Repo
        [string] $upload = 'https://uploads.github.com/repos/' + $relCtx.Repo + '/releases/1/assets?name='

        if ($Method -eq 'Post' -and $Uri -eq ($api + '/releases')) {
            if ($relCtx.Scenario -eq 'post401') { throw 'El servidor remoto devolvio un error: (401) No autorizado.' }
            return [pscustomobject] @{
                id         = 1
                upload_url = 'https://uploads.github.com/repos/' + $relCtx.Repo + '/releases/1/assets{?name,label}'
                html_url   = 'https://github.com/' + $relCtx.Repo + '/releases/tag/v' + $relCtx.Version
            }
        }
        if ($Method -eq 'Post' -and $Uri.StartsWith($upload)) {
            [string] $name = $Uri.Substring($upload.Length)
            if ($relCtx.Scenario -eq 'upload-fail' -and $name -like '*.zip') { throw 'El servidor remoto devolvio un error: (502) Puerta de enlace no valida.' }
            [int] $len = @($Body).Count
            if ($Body -is [byte[]]) { $len = $Body.Length }
            $relCtx.Uploads[$name] = $len
            return [pscustomobject] @{ name = $name; state = 'uploaded'; size = $len }
        }
        if ($Method -eq 'Get' -and $Uri -eq ($api + '/releases/tags/v' + $relCtx.Version)) {
            $relCtx.GetDone = $true
            [System.Collections.Generic.List[object]] $assets = [System.Collections.Generic.List[object]]::new()
            foreach ($k in @($relCtx.Uploads.Keys)) {
                [int] $size = [int] $relCtx.Uploads[$k]
                if ($relCtx.Scenario -eq 'verify-missing' -and $k -like '*.sha256') { continue }
                if ($relCtx.Scenario -eq 'verify-size' -and $k -like '*.zip') { $size = $size + 1 }
                [void] $assets.Add([pscustomobject] @{ name = $k; state = 'uploaded'; size = $size })
            }
            return [pscustomobject] @{
                tag_name = 'v' + $relCtx.Version
                draft    = $false
                html_url = 'https://github.com/' + $relCtx.Repo + '/releases/tag/v' + $relCtx.Version
                assets   = $assets.ToArray()
            }
        }
        throw ('DOBLE: llamada inesperada a la API: {0} {1}' -f $Method, $Uri)
    }
    function Invoke-WebRequest { throw 'DOBLE: Invoke-WebRequest no esperado en Release.ps1' }

    [string] $prevToken = $env:GITHUB_TOKEN
    try {
        $env:GITHUB_TOKEN = $relCtx.Token
        $global:LASTEXITCODE = -999
        if ($Dirty) {
            & (Join-Path $tmpRoot 'Release.ps1') -Version $relCtx.Version -Repo $relCtx.Repo -Publish *> $null
        } else {
            & (Join-Path $tmpRoot 'Release.ps1') -Version $relCtx.Version -Repo $relCtx.Repo -Publish -AllowDirty *> $null
        }
        [int] $code = $global:LASTEXITCODE
    }
    finally {
        $env:GITHUB_TOKEN = $prevToken
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    return [pscustomobject] @{
        ExitCode = $code
        Calls    = @($relCtx.Calls)
        GetDone  = [bool] $relCtx.GetDone
        Uploads  = $relCtx.Uploads
    }
}

Test-SmokeFunction 'Release' 'P5: POST de la release falla (401) -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'post401'
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1 (el 401 no puede terminar "bien")' -f $r.ExitCode) }
}
Test-SmokeFunction 'Release' 'P5: falla el upload del ZIP -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'upload-fail'
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1' -f $r.ExitCode) }
}
Test-SmokeFunction 'Release' 'P5: publica OK pero el GET no ve el checksum -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'verify-missing'
    if (-not $r.GetDone)   { throw 'no verifico contra la API (sin GET de releases/tags)' }
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1 (falta un asset)' -f $r.ExitCode) }
}
Test-SmokeFunction 'Release' 'P5: publica OK pero el ZIP publicado tiene otro tamano -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'verify-size'
    if (-not $r.GetDone)   { throw 'no verifico contra la API (sin GET de releases/tags)' }
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1 (tamano distinto)' -f $r.ExitCode) }
}
Test-SmokeFunction 'Release' 'P5: todo OK -> exit 0, dos assets subidos y verificados' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'ok'
    if ($r.ExitCode -ne 0) { throw ('exit {0}, esperaba 0' -f $r.ExitCode) }
    if (-not $r.GetDone)   { throw 'termino OK sin verificar contra la API (sin GET de releases/tags)' }
    if ($r.Uploads.Count -ne 2) { throw ('subio {0} assets, esperaba 2 (ZIP + checksum)' -f $r.Uploads.Count) }
}
Test-SmokeFunction 'Release' 'P5: git archive falla -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'archive-fail'
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1' -f $r.ExitCode) }
    if (@($r.Calls | Where-Object { $_ -like 'POST *' }).Count -gt 0) { throw 'publico aunque git archive fallo' }
}
Test-SmokeFunction 'Release' 'P5: arbol sucio sin -AllowDirty -> exit 1' {
    $r = Invoke-ReleaseSmokeScenario -Scenario 'dirty' -Dirty
    if ($r.ExitCode -ne 1) { throw ('exit {0}, esperaba 1' -f $r.ExitCode) }
    if (@($r.Calls | Where-Object { $_ -like 'git *archive*' }).Count -gt 0) { throw 'empaqueto aunque el arbol estaba sucio' }
}

# ─── DiskMaintenance: Resolve-VolumeMaintenanceOp (funcion pura) ─────────────
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: SSD->ReTrim' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel 'SSD'
    if ($r.Op -ne 'ReTrim') { throw "SSD: Op esperado ReTrim; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'SSD: Reason vacia' }
}
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: HDD->Defrag' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel 'HDD'
    if ($r.Op -ne 'Defrag') { throw "HDD: Op esperado Defrag; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'HDD: Reason vacia' }
}
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: SCM->Skip' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel 'SCM'
    if ($r.Op -ne 'Skip') { throw "SCM: Op esperado Skip; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'SCM: Reason vacia' }
}
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: Desconocido->Skip' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel 'Desconocido'
    if ($r.Op -ne 'Skip') { throw "Desconocido: Op esperado Skip; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'Desconocido: Reason vacia' }
}
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: vacio->Skip' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel ''
    if ($r.Op -ne 'Skip') { throw "Vacio: Op esperado Skip; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'Vacio: Reason vacia' }
}
Test-SmokeFunction 'DiskMaintenance' 'Resolve-VolumeMaintenanceOp: valor arbitrario->Skip' {
    $ErrorActionPreference = 'Stop'
    $r = Resolve-VolumeMaintenanceOp -MediaTypeLabel 'cualquiercosa'
    if ($r.Op -ne 'Skip') { throw "Arbitrario: Op esperado Skip; got $($r.Op)" }
    if ([string]::IsNullOrWhiteSpace($r.Reason)) { throw 'Arbitrario: Reason vacia' }
}

# ─── DiskMaintenance: Get-VolumeMaintenancePlan (read-only, live) ─────────────
# Canario de trampa StrictMode: la dev-PC tipica tiene 1-2 volumenes. Con
# @(...) forzamos array para el caso de exactamente 1 elemento.
Test-SmokeFunction 'DiskMaintenance' 'Get-VolumeMaintenancePlan: no lanza + shape correcto' {
    $ErrorActionPreference = 'Stop'
    # Forzar @(...) para proteger contra trampa StrictMode de 1 elemento
    [object[]] $plan = @(Get-VolumeMaintenancePlan)
    # En Sandbox/VM puede ser vacio (todo Skip antes del filtro, o sin volumenes fijos)
    foreach ($item in $plan) {
        [string[]] $requiredProps = @('DriveLetter','Label','SizeGb','MediaType','Op','Reason')
        foreach ($p in $requiredProps) {
            if ($null -eq $item.PSObject.Properties[$p]) {
                throw ("Volumen sin propiedad '$p'")
            }
        }
        [string] $op = [string]$item.Op
        if ($op -ne 'ReTrim' -and $op -ne 'Defrag' -and $op -ne 'Skip') {
            throw ("Op inesperada: '$op'")
        }
    }
}

# ─── DiskMaintenance: Get-WindowsDefragTaskStatus (read-only) ─────────────────
Test-SmokeFunction 'DiskMaintenance' 'Get-WindowsDefragTaskStatus: no lanza + shape o null' {
    $ErrorActionPreference = 'Stop'
    $r = Get-WindowsDefragTaskStatus
    if ($null -ne $r) {
        if ($null -eq $r.PSObject.Properties['Exists'])      { throw 'Get-WindowsDefragTaskStatus: falta propiedad Exists' }
        if ($null -eq $r.PSObject.Properties['State'])       { throw 'Get-WindowsDefragTaskStatus: falta propiedad State' }
        if ($null -eq $r.PSObject.Properties['LastRunTime']) { throw 'Get-WindowsDefragTaskStatus: falta propiedad LastRunTime' }
    }
}

# ─── DiskMaintenance: canario estructural dispatch ────────────────────────────
Test-SmokeFunction 'DiskMaintenance' 'handler [17] DiskMaintenance: dispatch rutea correctamente' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '17' -Handler 'Invoke-ActionDiskMaintenance'
}

# ─── DiskMaintenance: canario de NO-mutacion del smoke ───────────────────────
# El smoke NUNCA debe llamar Invoke-VolumeMaintenance ni Start-DiskMaintenanceProcess
# (solo las funciones read-only y la pura). Buscamos lineas con llamadas directas:
# la funcion aparece al inicio de la expresion (precedida por espacio o comienzo
# de linea) sin estar dentro de un -match/-notmatch (que solo la referencia como string).
Test-SmokeFunction 'DiskMaintenance' 'smoke no llama funciones mutantes de DiskMaintenance' {
    $ErrorActionPreference = 'Stop'
    [string] $smokePath = $PSCommandPath
    [string[]] $smokeLines = @(Get-Content -LiteralPath $smokePath -Encoding UTF8)
    foreach ($mutantFn in @('Invoke-VolumeMaintenance', 'Start-DiskMaintenanceProcess')) {
        # Buscar lineas donde la funcion aparece como llamada real (no como literal de string en -match/-notmatch)
        [object[]] $callLines = @($smokeLines | Where-Object {
            $_ -match "\b$([regex]::Escape($mutantFn))\b" -and
            $_.TrimStart() -notmatch '^#' -and
            $_ -notmatch '-match\s' -and
            $_ -notmatch '-notmatch\s' -and
            $_ -notmatch "'\s*$([regex]::Escape($mutantFn))" -and
            $_ -notmatch "@'\s*$([regex]::Escape($mutantFn))"
        })
        if ($callLines.Count -gt 0) {
            throw "smoke.ps1 llama a $mutantFn (funcion mutante): $($callLines[0].Trim())"
        }
    }
}

# ─── ToolsManifest: antimalware ───────────────────────────────────────────────
Test-SmokeFunction 'ToolsManifest' 'manifest: kvrt + adwcleaner con categoria antimalware' {
    $ErrorActionPreference = 'Stop'
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($toolName in @('kvrt', 'adwcleaner')) {
        $tool = $m.tools | Where-Object { $_.name -eq $toolName } | Select-Object -First 1
        if ($null -eq $tool)                                          { throw "Tool '$toolName' no encontrada en manifest" }
        if ([string]$tool.category -ne 'antimalware')                 { throw "Tool '$toolName': category esperado 'antimalware'; got '$($tool.category)'" }
        if ([string]::IsNullOrWhiteSpace([string]$tool.url))          { throw "Tool '$toolName': url vacia" }
        if ([string]$tool.updatePolicy -ne 'latest')                  { throw "Tool '$toolName': updatePolicy esperado 'latest'; got '$($tool.updatePolicy)'" }
        if (-not ($tool.PSObject.Properties['approxSizeMB']) -or [int]$tool.approxSizeMB -le 0) { throw "Tool '$toolName': approxSizeMB debe ser > 0" }
    }
}
Test-SmokeFunction 'ToolsManifest' 'manifest: categoria antimalware existe' {
    $ErrorActionPreference = 'Stop'
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $m.categories.PSObject.Properties['antimalware']) {
        throw "categoria 'antimalware' no encontrada en manifest.categories"
    }
}

# ─── ToolsManifest: #23d medicion fps + ddu ───────────────────────────────────
Test-SmokeFunction 'ToolsManifest' 'manifest: presentmon (diagnostico + url release x64)' {
    $ErrorActionPreference = 'Stop'
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $tool = $m.tools | Where-Object { $_.name -eq 'presentmon' } | Select-Object -First 1
    if ($null -eq $tool)                                    { throw "Tool 'presentmon' no encontrada en manifest" }
    if ([string]$tool.category -ne 'diagnostico')           { throw "presentmon: category esperado 'diagnostico'; got '$($tool.category)'" }
    if ([string]::IsNullOrWhiteSpace([string]$tool.url))    { throw 'presentmon: url vacia' }
    if ([string]$tool.url -notmatch 'PresentMon.*x64\.exe') { throw "presentmon: url no apunta al exe x64: $($tool.url)" }
}
Test-SmokeFunction 'ToolsManifest' 'manifest: ddu ya presente (drivers) - no re-agregar' {
    $ErrorActionPreference = 'Stop'
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $tool = $m.tools | Where-Object { $_.name -eq 'ddu' } | Select-Object -First 1
    if ($null -eq $tool)                      { throw "Tool 'ddu' no encontrada en manifest" }
    if ([string]$tool.category -ne 'drivers') { throw "ddu: category esperado 'drivers'; got '$($tool.category)'" }
}

Test-SmokeFunction 'ToolsManifest' 'manifest: cinebenchr23 (hardware, zip, launchExe correcto)' {
    $ErrorActionPreference = 'Stop'
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $tool = $m.tools | Where-Object { $_.name -eq 'cinebenchr23' } | Select-Object -First 1
    if ($null -eq $tool)                                       { throw "Tool 'cinebenchr23' no encontrada en manifest" }
    if ([string]$tool.category -ne 'hardware')                 { throw "cinebenchr23: category esperado 'hardware'; got '$($tool.category)'" }
    if ([string]$tool.type -ne 'zip')                          { throw "cinebenchr23: type esperado 'zip'; got '$($tool.type)'" }
    if ([string]::IsNullOrWhiteSpace([string]$tool.url))       { throw 'cinebenchr23: url vacia' }
    if ([string]$tool.launchExe -ne 'Cinebench\Cinebench.exe') { throw "cinebenchr23: launchExe esperado 'Cinebench\Cinebench.exe'; got '$($tool.launchExe)'" }
    if ([string]$tool.extractDir -ne 'Cinebench')             { throw "cinebenchr23: extractDir esperado 'Cinebench'; got '$($tool.extractDir)'" }
}

# ─── Encryption: label maps (funciones puras) ─────────────────────────────────
Test-SmokeFunction 'Encryption' 'ConvertTo-Enc*Label: enums conocidos y default' {
    $ErrorActionPreference = 'Stop'
    if ((ConvertTo-EncConversionLabel -Status 1)  -ne 'FullyEncrypted') { throw 'conv 1 != FullyEncrypted' }
    if ((ConvertTo-EncConversionLabel -Status 0)  -ne 'FullyDecrypted') { throw 'conv 0 != FullyDecrypted' }
    if ((ConvertTo-EncConversionLabel -Status 99) -ne 'Unknown')        { throw 'conv 99 != Unknown' }
    if ((ConvertTo-EncMethodLabel     -Method 4)  -ne 'AES256')         { throw 'method 4 != AES256' }
    if ((ConvertTo-EncMethodLabel     -Method 7)  -ne 'XTS_AES256')     { throw 'method 7 != XTS_AES256' }
    if ((ConvertTo-EncMethodLabel     -Method 99) -ne 'Unknown')        { throw 'method 99 != Unknown' }
}

# ─── Encryption: detector read-only ───────────────────────────────────────────
# Degrada limpio en VM/Sandbox/sin-permisos: Encryptable=$false, sin throw.
Test-SmokeFunction 'Encryption' 'Get-DiskEncryptionStatus: no lanza + shape completo' {
    $ErrorActionPreference = 'Stop'
    $st = Get-DiskEncryptionStatus
    if ($null -eq $st) { throw 'Get-DiskEncryptionStatus devolvio $null' }
    foreach ($p in @('DriveLetter','Encryptable','ProtectionOn','ConversionStatus',
                     'ConversionLabel','EncryptionPct','EncryptionMethod','IsEncrypted',
                     'HasRecoveryProtector','Error')) {
        if ($null -eq $st.PSObject.Properties[$p]) { throw ("falta propiedad {0}" -f $p) }
    }
}

# Read-only y SENSIBLE: devuelve [object[]] (vacio en dev sin cifrar/sin permisos).
Test-SmokeFunction 'Encryption' 'Get-BitLockerRecoveryKey: no lanza + devuelve array' {
    $ErrorActionPreference = 'Stop'
    [object[]] $keys = @(Get-BitLockerRecoveryKey)
    if ($keys -isnot [object[]]) { throw 'no devolvio [object[]]' }
}

# ─── Encryption: Save con coleccion de EXACTAMENTE 1 (canario StrictMode) ──────
Test-SmokeFunction 'Encryption' 'Save-BitLockerRecoveryKey: 1 protector + vacio->""' {
    $ErrorActionPreference = 'Stop'
    if ((Save-BitLockerRecoveryKey -Keys @()) -ne '') { throw 'coleccion vacia debe dar ""' }
    [object[]] $one = @([PSCustomObject]@{
        KeyProtectorId   = '{12345678-AAAA-BBBB-CCCC-DDDDDDDDDDDD}'
        KeyId8           = '12345678'
        RecoveryPassword = '111111-222222-333333-444444-555555-666666-777777-888888'
    })
    [string] $tmp = Join-Path $env:TEMP ('pctk-enc-smoke-' + [System.IO.Path]::GetRandomFileName())
    try {
        [string] $path = Save-BitLockerRecoveryKey -Keys $one -OutputRootOverride $tmp -TimestampOverride '20260101-000000'
        if ([string]::IsNullOrEmpty($path)) { throw 'no devolvio path' }
        if (-not (Test-Path -LiteralPath $path)) { throw 'archivo no creado' }
        [string] $body = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ($body -notmatch '12345678')            { throw 'no contiene Key ID' }
        if ($body -notmatch '111111-222222')       { throw 'no contiene la clave' }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ─── Encryption: canario estructural dispatch ─────────────────────────────────
Test-SmokeFunction 'Encryption' 'handler [18] Encryption: dispatch rutea correctamente' {
    $ErrorActionPreference = 'Stop'
    Assert-SmokeIndividualRoute -Key '18' -Handler 'Invoke-ActionEncryption'
}

# ─── Encryption: canario de NO-mutacion del smoke ─────────────────────────────
# El smoke NUNCA debe llamar Start-BitLockerDecrypt (descifra el disco real).
Test-SmokeFunction 'Encryption' 'smoke no llama funciones mutantes de Encryption' {
    $ErrorActionPreference = 'Stop'
    [string] $smokePath = $PSCommandPath
    [string[]] $smokeLines = @(Get-Content -LiteralPath $smokePath -Encoding UTF8)
    foreach ($mutantFn in @('Start-BitLockerDecrypt')) {
        [object[]] $callLines = @($smokeLines | Where-Object {
            $_ -match "\b$([regex]::Escape($mutantFn))\b" -and
            $_.TrimStart() -notmatch '^#' -and
            $_ -notmatch '-match\s' -and
            $_ -notmatch '-notmatch\s' -and
            $_ -notmatch "'\s*$([regex]::Escape($mutantFn))" -and
            $_ -notmatch "@'\s*$([regex]::Escape($mutantFn))"
        })
        if ($callLines.Count -gt 0) {
            throw "smoke.ps1 llama a $mutantFn (funcion mutante): $($callLines[0].Trim())"
        }
    }
}

# ─── #23a: Test-IsX3dDualCcdCpu (funcion pura) ────────────────────────────────
Test-SmokeFunction 'PowerPlan' 'Test-IsX3dDualCcdCpu: dual-CCD true / single-CCD false' {
    $ErrorActionPreference = 'Stop'
    if (-not (Test-IsX3dDualCcdCpu -CpuName 'AMD Ryzen 9 7950X3D 16-Core Processor' -Cores 16)) { throw '7950X3D/16 debe ser true' }
    if (-not (Test-IsX3dDualCcdCpu -CpuName 'AMD Ryzen 9 9900X3D 12-Core Processor' -Cores 12)) { throw '9900X3D/12 debe ser true' }
    if (Test-IsX3dDualCcdCpu -CpuName 'AMD Ryzen 7 9800X3D 8-Core Processor' -Cores 8)  { throw '9800X3D/8 debe ser false (single-CCD)' }
    if (Test-IsX3dDualCcdCpu -CpuName 'AMD Ryzen 7 7800X3D 8-Core Processor' -Cores 8)  { throw '7800X3D/8 debe ser false (single-CCD)' }
    if (Test-IsX3dDualCcdCpu -CpuName 'AMD Ryzen 5 5600X 6-Core Processor' -Cores 6)    { throw '5600X debe ser false (no X3D)' }
    if (Test-IsX3dDualCcdCpu -CpuName '' -Cores 0)                                       { throw 'vacio debe ser false' }
}

# ─── #23b: Get-RamAdvisories (funcion pura; canario StrictMode de 1 elemento) ──
Test-SmokeFunction 'HwAdvisories' 'Get-RamAdvisories: 1 modulo -> single-channel' {
    $ErrorActionPreference = 'Stop'
    [object[]] $one = @([PSCustomObject]@{ CapacityGb = 8; SpeedMhz = 3200; ConfiguredMhz = 3200 })
    [object[]] $adv = @(Get-RamAdvisories -Modules $one)
    if ($adv.Count -ne 1)                          { throw ("1 modulo debe dar 1 aviso; got {0}" -f $adv.Count) }
    if ($adv[0] -notmatch 'single-channel')        { throw ("aviso esperado single-channel; got '{0}'" -f $adv[0]) }
}
Test-SmokeFunction 'HwAdvisories' 'Get-RamAdvisories: XMP off detectado / dual ok sin avisos' {
    $ErrorActionPreference = 'Stop'
    [object[]] $xmpOff = @(
        [PSCustomObject]@{ CapacityGb = 8; SpeedMhz = 3200; ConfiguredMhz = 2133 }
        [PSCustomObject]@{ CapacityGb = 8; SpeedMhz = 3200; ConfiguredMhz = 2133 }
    )
    [object[]] $adv = @(Get-RamAdvisories -Modules $xmpOff)
    if (@($adv | Where-Object { $_ -match 'XMP' }).Count -ne 1) { throw 'dual a 2133/3200 debe avisar XMP' }
    [object[]] $ok = @(
        [PSCustomObject]@{ CapacityGb = 8; SpeedMhz = 3200; ConfiguredMhz = 3200 }
        [PSCustomObject]@{ CapacityGb = 8; SpeedMhz = 3200; ConfiguredMhz = 3200 }
    )
    if (@(Get-RamAdvisories -Modules $ok).Count -ne 0) { throw 'dual a rated no debe avisar' }
    if (@(Get-RamAdvisories -Modules @()).Count -ne 0) { throw 'vacio no debe avisar' }
}
Test-SmokeFunction 'HwAdvisories' 'Test-IsIntegratedGpuName: APU moderna (TM) = iGPU, dGPU sigue dGPU' {
    $ErrorActionPreference = 'Stop'
    # Regresion #23b: "(TM)" rompia el match y clasificaba la APU como dGPU
    if (-not (Test-IsIntegratedGpuName -GpuName 'AMD Radeon(TM) Graphics'))      { throw 'Radeon(TM) Graphics debe ser iGPU' }
    if (-not (Test-IsIntegratedGpuName -GpuName 'AMD Radeon(TM) 780M Graphics')) { throw 'Radeon(TM) 780M debe ser iGPU' }
    if (-not (Test-IsIntegratedGpuName -GpuName 'Radeon RX Vega 11 Graphics'))   { throw 'Vega 11 debe ser iGPU' }
    if (Test-IsIntegratedGpuName -GpuName 'AMD Radeon RX 6600')                  { throw 'RX 6600 debe ser dGPU' }
    if (Test-IsIntegratedGpuName -GpuName 'NVIDIA GeForce RTX 3060')             { throw 'RTX 3060 debe ser dGPU' }
}
Test-SmokeFunction 'HwAdvisories' 'Get-UmaAdvisory: APU UMA chico avisa / dGPU e Intel no' {
    $ErrorActionPreference = 'Stop'
    [string] $a = Get-UmaAdvisory -HasIGpuOnly $true -GpuName 'AMD Radeon(TM) Graphics' -AdapterRamBytes (2GB)
    if ([string]::IsNullOrEmpty($a) -or $a -notmatch 'UMA') { throw ("APU 2GB debe avisar UMA; got '{0}'" -f $a) }
    if ((Get-UmaAdvisory -HasIGpuOnly $false -GpuName 'AMD Radeon(TM) Graphics' -AdapterRamBytes (2GB)) -ne '') { throw 'con dGPU no debe avisar' }
    if ((Get-UmaAdvisory -HasIGpuOnly $true -GpuName 'Intel(R) UHD Graphics 630' -AdapterRamBytes (1GB)) -ne '') { throw 'Intel iGPU no debe avisar (UMA es de APU AMD)' }
    if ((Get-UmaAdvisory -HasIGpuOnly $true -GpuName 'AMD Radeon(TM) Graphics' -AdapterRamBytes 0) -ne '') { throw 'AdapterRAM 0 (desconocido/overflow) no debe avisar' }
}
Test-SmokeFunction 'HwAdvisories' 'Get-MachineProfile expone Advisories como [string[]]' {
    $ErrorActionPreference = 'Stop'
    $mp = Get-MachineProfile
    if ($null -eq $mp.PSObject.Properties['Advisories']) { throw 'falta propiedad Advisories' }
    [object[]] $a = @($mp.Advisories)
    foreach ($x in $a) { if ($x -isnot [string]) { throw 'Advisories debe contener solo strings' } }
}

# ─── #90 (1): detectores de GPU y pantalla (solo lectura) ─────────────────────
# Fuente: _local-dev/research/90-gpu-cs2/informe.md § A1-A6. Cada detector es una
# funcion pura (fixtures) y devuelve un resultado con Estado:
# 'aviso' | 'ok' | 'dato' | 'no aplica' | 'no determinado'. Los casos de 1
# elemento (1 monitor, 1 GPU, 1 modulo) estan a proposito: es donde muerde la
# trampa de StrictMode.
function New-GpuSmokeAssert {
    param([object] $R, [string] $Estado, [string] $Que)
    if ($null -eq $R) { throw ('{0}: el detector devolvio $null' -f $Que) }
    if ([string]$R.Estado -ne $Estado) {
        throw ('{0}: Estado esperado "{1}", got "{2}" ({3})' -f $Que, $Estado, $R.Estado, $R.Detalle)
    }
    [bool] $tieneAviso = -not [string]::IsNullOrWhiteSpace([string]$R.Aviso)
    if ($Estado -eq 'aviso' -and -not $tieneAviso) { throw ('{0}: Estado aviso sin texto de aviso' -f $Que) }
    if ($Estado -ne 'aviso' -and $tieneAviso)      { throw ('{0}: Estado {1} no debe traer aviso ("{2}")' -f $Que, $Estado, $R.Aviso) }
}

Test-SmokeFunction 'GpuChecks' 'Get-PctkChassisKind: torre=desktop, notebook=notebook, AIO/miniPC=otro' {
    Set-StrictMode -Version Latest
    if ((Get-PctkChassisKind -ChassisTypes @(3)  -PCSystemType 1 -IsLaptop $false) -ne 'desktop')  { throw 'chassis 3 debe ser desktop' }
    if ((Get-PctkChassisKind -ChassisTypes @(7)  -PCSystemType 0 -IsLaptop $false) -ne 'desktop')  { throw 'chassis 7 (torre) debe ser desktop' }
    if ((Get-PctkChassisKind -ChassisTypes @(10) -PCSystemType 2 -IsLaptop $true)  -ne 'notebook') { throw 'chassis 10 debe ser notebook' }
    if ((Get-PctkChassisKind -ChassisTypes @(13) -PCSystemType 1 -IsLaptop $false) -ne 'otro')     { throw 'AIO (13) debe ser otro: puede ser hibrido de diseno' }
    if ((Get-PctkChassisKind -ChassisTypes @(2)  -PCSystemType 1 -IsLaptop $false) -ne 'desktop')  { throw 'chassis Unknown + PCSystemType Desktop = desktop (clon)' }
    if ((Get-PctkChassisKind -ChassisTypes @()   -PCSystemType 0 -IsLaptop $false) -ne 'otro')     { throw 'sin dato no se asume desktop' }
}

Test-SmokeFunction 'GpuChecks' 'A1 refresh: 1 monitor 144 Hz corriendo a 60 -> aviso; a 144 -> ok' {
    Set-StrictMode -Version Latest
    [object[]] $mon = @([PSCustomObject]@{ Instance = 'DISPLAY\AOC2490\1'; MaxHz = [double]144.0 })
    $r = Test-GpuCheckRefresh -Monitors $mon -AdapterRefreshHz @(60)
    New-GpuSmokeAssert $r 'aviso' 'A1 60/144'
    if ([string]$r.Aviso -notmatch '60' -or [string]$r.Aviso -notmatch '144') { throw ('A1: el aviso debe decir actual y maximo: {0}' -f $r.Aviso) }
    New-GpuSmokeAssert (Test-GpuCheckRefresh -Monitors $mon -AdapterRefreshHz @(144)) 'ok' 'A1 144/144'
    # Medido en la notebook de Mateo: maximo listado 120,2 Hz, actual 120 -> sano.
    [object[]] $nb = @([PSCustomObject]@{ Instance = 'DISPLAY\LEN9059\1'; MaxHz = [double]120.212992 })
    New-GpuSmokeAssert (Test-GpuCheckRefresh -Monitors $nb -AdapterRefreshHz @(120, 0)) 'ok' 'A1 notebook 120/120.2'
    New-GpuSmokeAssert (Test-GpuCheckRefresh -Monitors @() -AdapterRefreshHz @(60)) 'no determinado' 'A1 sin modos (VM)'
    New-GpuSmokeAssert (Test-GpuCheckRefresh -Monitors $mon -AdapterRefreshHz @()) 'no determinado' 'A1 sin refresh actual'
    [object[]] $dos = @($mon[0], [PSCustomObject]@{ Instance = 'DISPLAY\DEL\2'; MaxHz = [double]60.0 })
    New-GpuSmokeAssert (Test-GpuCheckRefresh -Monitors $dos -AdapterRefreshHz @(60)) 'dato' 'A1 dos monitores (no atribuible)'
}

Test-SmokeFunction 'GpuChecks' 'A2 salida de video: desktop con dGPU y pantalla en la iGPU -> aviso; notebook -> dato' {
    Set-StrictMode -Version Latest
    [object[]] $mal = @(
        [PSCustomObject]@{ Name = 'Intel(R) UHD Graphics 770'; IsIntegrated = $true;  RefreshHz = 60 }
        [PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060';   IsIntegrated = $false; RefreshHz = 0 }
    )
    $r = Test-GpuCheckDisplayOutput -ChassisKind 'desktop' -Adapters $mal
    New-GpuSmokeAssert $r 'aviso' 'A2 desktop iGPU'
    if ([string]$r.Aviso -notmatch 'RTX 3060') { throw ('A2: el aviso debe nombrar la dGPU: {0}' -f $r.Aviso) }
    [object[]] $bien = @(
        [PSCustomObject]@{ Name = 'Intel(R) UHD Graphics 770'; IsIntegrated = $true;  RefreshHz = 0 }
        [PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060';   IsIntegrated = $false; RefreshHz = 144 }
    )
    New-GpuSmokeAssert (Test-GpuCheckDisplayOutput -ChassisKind 'desktop' -Adapters $bien) 'ok' 'A2 desktop dGPU'
    # Notebook de Mateo (Optimus): mismo patron que el caso malo, y es NORMAL.
    New-GpuSmokeAssert (Test-GpuCheckDisplayOutput -ChassisKind 'notebook' -Adapters $mal) 'dato' 'A2 notebook hibrida'
    [object[]] $soloDgpu = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; IsIntegrated = $false; RefreshHz = 144 })
    New-GpuSmokeAssert (Test-GpuCheckDisplayOutput -ChassisKind 'desktop' -Adapters $soloDgpu) 'ok' 'A2 1 sola GPU dedicada'
    [object[]] $soloIgpu = @([PSCustomObject]@{ Name = 'Intel(R) UHD Graphics 770'; IsIntegrated = $true; RefreshHz = 60 })
    New-GpuSmokeAssert (Test-GpuCheckDisplayOutput -ChassisKind 'desktop' -Adapters $soloIgpu) 'no aplica' 'A2 sin dGPU'
    [object[]] $sinRefresh = @(
        [PSCustomObject]@{ Name = 'Intel(R) UHD Graphics 770'; IsIntegrated = $true;  RefreshHz = 0 }
        [PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060';   IsIntegrated = $false; RefreshHz = 0 }
    )
    New-GpuSmokeAssert (Test-GpuCheckDisplayOutput -ChassisKind 'desktop' -Adapters $sinRefresh) 'no determinado' 'A2 nadie reporta refresh'
}

Test-SmokeFunction 'GpuChecks' 'A3 firmware: Legacy con dGPU -> aviso (mbr2gpt); UEFI -> ok; sin dato -> no determinado' {
    Set-StrictMode -Version Latest
    $r = Test-GpuCheckFirmware -FirmwareType 'Legacy' -HasDGpu $true
    New-GpuSmokeAssert $r 'aviso' 'A3 legacy'
    if ([string]$r.Aviso -notmatch 'mbr2gpt') { throw ('A3: el aviso de legacy tiene que advertir mbr2gpt (si no, no bootea): {0}' -f $r.Aviso) }
    New-GpuSmokeAssert (Test-GpuCheckFirmware -FirmwareType 'UEFI'   -HasDGpu $true)  'ok' 'A3 UEFI'
    New-GpuSmokeAssert (Test-GpuCheckFirmware -FirmwareType 'Legacy' -HasDGpu $false) 'dato' 'A3 legacy sin dGPU'
    New-GpuSmokeAssert (Test-GpuCheckFirmware -FirmwareType ''       -HasDGpu $true)  'no determinado' 'A3 sin dato'
}

Test-SmokeFunction 'GpuChecks' 'A3 ReBAR: NVIDIA BAR1 256 MiB de 8 GB -> aviso; BAR1 = VRAM -> ok; AMD -> no determinado' {
    Set-StrictMode -Version Latest
    [object[]] $off = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060 Ti'; FbMib = 8192; Bar1Mib = 256 })
    $r = Test-GpuCheckRebar -HasDGpu $true -HasNvidia $true -SmiAvailable $true -NvidiaRows $off
    New-GpuSmokeAssert $r 'aviso' 'A3 ReBAR off'
    if ([string]$r.Aviso -notmatch 'ReBAR') { throw ('A3: el aviso debe decir ReBAR: {0}' -f $r.Aviso) }
    # Medido en la notebook de Mateo: BAR1 4096 = VRAM 4096.
    [object[]] $on = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3050 Ti Laptop GPU'; FbMib = 4096; Bar1Mib = 4096 })
    New-GpuSmokeAssert (Test-GpuCheckRebar -HasDGpu $true -HasNvidia $true -SmiAvailable $true -NvidiaRows $on) 'ok' 'A3 ReBAR on'
    New-GpuSmokeAssert (Test-GpuCheckRebar -HasDGpu $true -HasNvidia $false -SmiAvailable $false -NvidiaRows @()) 'no determinado' 'A3 AMD/Intel'
    New-GpuSmokeAssert (Test-GpuCheckRebar -HasDGpu $true -HasNvidia $true -SmiAvailable $false -NvidiaRows @()) 'no determinado' 'A3 sin nvidia-smi'
    New-GpuSmokeAssert (Test-GpuCheckRebar -HasDGpu $false -HasNvidia $false -SmiAvailable $false -NvidiaRows @()) 'no aplica' 'A3 sin dGPU'
}

Test-SmokeFunction 'GpuChecks' 'A4 PCIe: desktop x4 de x16 -> aviso; notebook x8 de x16 -> dato; Gen bajo en P0 -> aviso' {
    Set-StrictMode -Version Latest
    [object[]] $x4 = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; CurWidth = 4; MaxWidth = 16; CurGen = 3; MaxGen = 4 })
    $r = Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links $x4 -SmiRows @()
    New-GpuSmokeAssert $r 'aviso' 'A4 desktop x4'
    if ([string]$r.Aviso -notmatch 'x4') { throw ('A4: el aviso debe decir el ancho: {0}' -f $r.Aviso) }
    [object[]] $x16 = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; CurWidth = 16; MaxWidth = 16; CurGen = 1; MaxGen = 4 })
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links $x16 -SmiRows @()) 'ok' 'A4 desktop x16 (Gen1 en reposo no avisa)'
    # Medido en la notebook de Mateo: x8 contra un maximo de x16 -> de diseno, nunca aviso.
    [object[]] $nb = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3050 Ti Laptop GPU'; CurWidth = 8; MaxWidth = 16; CurGen = 3; MaxGen = 4 })
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'notebook' -Links $nb -SmiRows @()) 'dato' 'A4 notebook x8'
    # RX 6500 XT es x4 de fabrica: x4 de x4 no es degradado.
    [object[]] $x4nativa = @([PSCustomObject]@{ Name = 'AMD Radeon RX 6500 XT'; CurWidth = 4; MaxWidth = 4; CurGen = 4; MaxGen = 4 })
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links $x4nativa -SmiRows @()) 'ok' 'A4 x4 nativa'
    # Generacion: solo cuenta leida en P0 (en reposo baja sola por ASPM).
    [object[]] $smiP0 = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; PState = 'P0'; GenCur = 1; GenMax = 4 })
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links $x16 -SmiRows $smiP0) 'aviso' 'A4 Gen1 en P0'
    [object[]] $smiP8 = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; PState = 'P8'; GenCur = 1; GenMax = 4 })
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links $x16 -SmiRows $smiP8) 'ok' 'A4 Gen1 en P8 (reposo)'
    New-GpuSmokeAssert (Test-GpuCheckPcieLink -ChassisKind 'desktop' -Links @() -SmiRows @()) 'no determinado' 'A4 sin dato'
}

Test-SmokeFunction 'GpuChecks' 'A5 canales: 2 modulos en CHANNEL A -> aviso; A+B -> ok; etiquetas raras -> no determinado' {
    Set-StrictMode -Version Latest
    [object[]] $mismo = @(
        [PSCustomObject]@{ BankLabel = 'BANK 0'; DeviceLocator = 'ChannelA-DIMM0' }
        [PSCustomObject]@{ BankLabel = 'BANK 1'; DeviceLocator = 'ChannelA-DIMM1' }
    )
    $r = Test-GpuCheckRamChannels -Modules $mismo
    New-GpuSmokeAssert $r 'aviso' 'A5 mismo canal'
    if ([string]$r.Aviso -notmatch 'canal') { throw ('A5: el aviso debe hablar del canal: {0}' -f $r.Aviso) }
    # Medido en la notebook de Mateo.
    [object[]] $dual = @(
        [PSCustomObject]@{ BankLabel = 'P0 CHANNEL A'; DeviceLocator = 'DIMM 0' }
        [PSCustomObject]@{ BankLabel = 'P0 CHANNEL B'; DeviceLocator = 'DIMM 0' }
    )
    New-GpuSmokeAssert (Test-GpuCheckRamChannels -Modules $dual) 'ok' 'A5 dual A+B'
    [object[]] $raras = @(
        [PSCustomObject]@{ BankLabel = 'BANK 0'; DeviceLocator = 'DIMM_A1' }
        [PSCustomObject]@{ BankLabel = 'BANK 1'; DeviceLocator = 'DIMM_A2' }
    )
    New-GpuSmokeAssert (Test-GpuCheckRamChannels -Modules $raras) 'no determinado' 'A5 etiquetas sin canal explicito (callar)'
    [object[]] $uno = @([PSCustomObject]@{ BankLabel = 'P0 CHANNEL A'; DeviceLocator = 'DIMM 0' })
    New-GpuSmokeAssert (Test-GpuCheckRamChannels -Modules $uno) 'dato' 'A5 1 modulo (ya lo avisa Get-RamAdvisories)'
    New-GpuSmokeAssert (Test-GpuCheckRamChannels -Modules @()) 'no determinado' 'A5 sin modulos'
}

Test-SmokeFunction 'GpuChecks' 'A6 driver: Basic Display / proveedor Microsoft / GPU sin driver -> aviso; driver del fabricante -> ok' {
    Set-StrictMode -Version Latest
    [object[]] $basic = @([PSCustomObject]@{ Name = 'Microsoft Basic Display Adapter'; PnpId = 'PCI\VEN_10DE&DEV_2504\4&1'; Provider = 'Microsoft'; ErrorCode = 0 })
    New-GpuSmokeAssert (Test-GpuCheckDriver -Adapters $basic -Undriven @() -IsVirtual $false) 'aviso' 'A6 basic display'
    [object[]] $msProv = @([PSCustomObject]@{ Name = 'NVIDIA GeForce GTX 1050'; PnpId = 'PCI\VEN_10DE&DEV_1C81\4&1'; Provider = 'Microsoft'; ErrorCode = 0 })
    New-GpuSmokeAssert (Test-GpuCheckDriver -Adapters $msProv -Undriven @() -IsVirtual $false) 'aviso' 'A6 proveedor Microsoft'
    [object[]] $ok = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3050 Ti Laptop GPU'; PnpId = 'PCI\VEN_10DE&DEV_25A0\4&1'; Provider = 'NVIDIA'; ErrorCode = 0 })
    New-GpuSmokeAssert (Test-GpuCheckDriver -Adapters $ok -Undriven @() -IsVirtual $false) 'ok' 'A6 driver NVIDIA'
    [object[]] $sinDriver = @([PSCustomObject]@{ Name = '3D Video Controller'; PnpId = 'PCI\VEN_10DE&DEV_25A0\4&2'; ErrorCode = 28 })
    $r = Test-GpuCheckDriver -Adapters $ok -Undriven $sinDriver -IsVirtual $false
    New-GpuSmokeAssert $r 'aviso' 'A6 dGPU sin driver (codigo 28)'
    if ([string]$r.Aviso -notmatch '28') { throw ('A6: el aviso debe dar el codigo: {0}' -f $r.Aviso) }
    # En una VM / Sandbox el adaptador basico es lo esperado: no es un hallazgo.
    New-GpuSmokeAssert (Test-GpuCheckDriver -Adapters $basic -Undriven @() -IsVirtual $true) 'dato' 'A6 VM'
    New-GpuSmokeAssert (Test-GpuCheckDriver -Adapters @() -Undriven @() -IsVirtual $false) 'no determinado' 'A6 sin adaptadores'
}

Test-SmokeFunction 'GpuChecks' 'parsers de nvidia-smi: query CSV y -q MEMORY (BAR1)' {
    Set-StrictMode -Version Latest
    # Salida real de la notebook de Mateo (driver 617.42), 1 GPU.
    [object[]] $q = @(ConvertFrom-NvidiaSmiQuery -Lines @('00000000:01:00.0, NVIDIA GeForce RTX 3050 Ti Laptop GPU, 4096, P0, 3, 3, 8, 16'))
    if ($q.Count -ne 1) { throw ('query: 1 linea debe dar 1 fila; got {0}' -f $q.Count) }
    if ($q[0].BusId -ne '00000000:01:00.0' -or $q[0].PState -ne 'P0' -or $q[0].GenCur -ne 3 -or $q[0].GenMax -ne 3 -or $q[0].FbMib -ne 4096) {
        throw ('query mal parseada: {0}' -f ($q[0] | ConvertTo-Json -Compress))
    }
    if (@(ConvertFrom-NvidiaSmiQuery -Lines @('Field "x" is not a valid field to query.')).Count -ne 0) { throw 'una linea de error no es una fila' }
    [string[]] $mem = @(
        '==============NVSMI LOG==============', '', 'Attached GPUs                             : 1',
        'GPU 00000000:01:00.0',
        '    FB Memory Usage', '        Total                             : 4096 MiB', '        Reserved                          : 158 MiB',
        '    BAR1 Memory Usage', '        Total                             : 256 MiB', '        Used                              : 1 MiB',
        '    Conf Compute Protected Memory Usage', '        Total                             : N/A'
    )
    [object[]] $m = @(ConvertFrom-NvidiaSmiMemory -Lines $mem)
    if ($m.Count -ne 1) { throw ('memoria: 1 GPU debe dar 1 fila; got {0}' -f $m.Count) }
    if ($m[0].BusId -ne '00000000:01:00.0' -or $m[0].FbMib -ne 4096 -or $m[0].Bar1Mib -ne 256) {
        throw ('memoria mal parseada: {0}' -f ($m[0] | ConvertTo-Json -Compress))
    }
}

# El HANDLER, no la funcion pura: Get-MachineProfile entero con TODAS las fuentes
# sombreadas (CIM, metodo CIM, nvidia-smi, firmware, registro), bajo StrictMode,
# y despues el banner que lo muestra. Desktop "todo mal": tiene que salir un
# aviso por detector, y el banner los tiene que imprimir como [HW].
function New-GpuSmokeDesktopFixtures {
    $script:gpuFx = @{
        'Win32_ComputerSystem'   = [PSCustomObject]@{ Manufacturer = 'To Be Filled By O.E.M.'; Model = 'B550M'; TotalPhysicalMemory = [double](16GB); PCSystemType = 1; SystemSKUNumber = ''; SystemFamily = '' }
        'Win32_BIOS'             = [PSCustomObject]@{ Manufacturer = 'American Megatrends'; Version = 'ALASKA'; SerialNumber = 'X' }
        'Win32_SystemEnclosure'  = [PSCustomObject]@{ ChassisTypes = @(3) }
        'Win32_Processor'        = [PSCustomObject]@{ Name = 'AMD Ryzen 5 5600G with Radeon Graphics' }
        'Win32_VideoController'  = @(
            [PSCustomObject]@{ Name = 'AMD Radeon(TM) Graphics'; PNPDeviceID = 'PCI\VEN_1002&DEV_1638\4&A'; CurrentRefreshRate = 60; AdapterRAM = [long](512MB); ConfigManagerErrorCode = 0 }
            [PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; PNPDeviceID = 'PCI\VEN_10DE&DEV_2504\4&B'; CurrentRefreshRate = $null; AdapterRAM = [long](4GB - 1); ConfigManagerErrorCode = 0 }
        )
        'Win32_PhysicalMemory'   = @(
            [PSCustomObject]@{ Capacity = [long](8GB); Speed = 3200; ConfiguredClockSpeed = 3200; BankLabel = 'BANK 0'; DeviceLocator = 'ChannelA-DIMM0' }
            [PSCustomObject]@{ Capacity = [long](8GB); Speed = 3200; ConfiguredClockSpeed = 3200; BankLabel = 'BANK 1'; DeviceLocator = 'ChannelA-DIMM1' }
        )
        'WmiMonitorListedSupportedSourceModes' = @([PSCustomObject]@{
            InstanceName = 'DISPLAY\AOC2490\5&1_0'
            MonitorSourceModes = @(
                [PSCustomObject]@{ VerticalRefreshRateNumerator = 60000;  VerticalRefreshRateDenominator = 1000 }
                [PSCustomObject]@{ VerticalRefreshRateNumerator = 144000; VerticalRefreshRateDenominator = 1000 }
                [PSCustomObject]@{ VerticalRefreshRateNumerator = 0;      VerticalRefreshRateDenominator = 0 }
            )
        })
        'Win32_PnPEntity'        = @()
    }
    $script:gpuPnpFx = @{
        'PCI\VEN_1002&DEV_1638\4&A' = @{ 'DEVPKEY_PciDevice_CurrentLinkWidth' = 16; 'DEVPKEY_PciDevice_MaxLinkWidth' = 16; 'DEVPKEY_PciDevice_CurrentLinkSpeed' = 3; 'DEVPKEY_PciDevice_MaxLinkSpeed' = 3; 'DEVPKEY_Device_DriverProvider' = 'Advanced Micro Devices, Inc.' }
        'PCI\VEN_10DE&DEV_2504\4&B' = @{ 'DEVPKEY_PciDevice_CurrentLinkWidth' = 4;  'DEVPKEY_PciDevice_MaxLinkWidth' = 16; 'DEVPKEY_PciDevice_CurrentLinkSpeed' = 3; 'DEVPKEY_PciDevice_MaxLinkSpeed' = 4; 'DEVPKEY_Device_DriverProvider' = 'Microsoft' }
    }
}

Test-SmokeFunction 'GpuChecks' 'handler: Get-MachineProfile + Show-MachineBanner muestran los 6 hallazgos (todo sombreado, StrictMode)' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    New-GpuSmokeDesktopFixtures
    function Get-CimInstance {
        param([string] $ClassName, [string] $Namespace, [string] $Filter, $OperationTimeoutSec, $ErrorAction)
        if (-not $script:gpuFx.ContainsKey($ClassName)) { throw ('fixture faltante: {0}' -f $ClassName) }
        return $script:gpuFx[$ClassName]
    }
    function New-CimInstance { param([string] $ClassName, [hashtable] $Property, [string[]] $Key, [switch] $ClientOnly, $ErrorAction)
        return [PSCustomObject] $Property }
    function Invoke-CimMethod {
        param($InputObject, [string] $MethodName, [hashtable] $Arguments, $OperationTimeoutSec, $ErrorAction)
        $props = $script:gpuPnpFx[[string]$InputObject.DeviceID]
        [object[]] $out = @()
        foreach ($k in @($Arguments['devicePropertyKeys'])) {
            if ($props.ContainsKey($k)) { $out += [PSCustomObject]@{ KeyName = $k; Data = $props[$k]; Type = 7 } }
            else                        { $out += [PSCustomObject]@{ KeyName = $k; Data = $null; Type = 0 } }
        }
        return [PSCustomObject]@{ ReturnValue = 0; deviceProperties = $out }
    }
    function Invoke-PctkNvidiaSmi {
        param([string[]] $Arguments)
        if ($Arguments -contains '-q') {
            return [PSCustomObject]@{ Ok = $true; Error = ''; Lines = [string[]]@('GPU 00000000:01:00.0', '    FB Memory Usage', '        Total : 12288 MiB', '    BAR1 Memory Usage', '        Total : 256 MiB') }
        }
        return [PSCustomObject]@{ Ok = $true; Error = ''; Lines = [string[]]@('00000000:01:00.0, NVIDIA GeForce RTX 3060, 12288, P8, 1, 4, 4, 16') }
    }
    function Get-PctkFirmwareType { return 'Legacy' }
    function Get-ItemProperty { param($Path, $Name, $ErrorAction) return $null }

    $mp = Get-MachineProfile
    if ($null -eq $mp.PSObject.Properties['GpuChecks']) { throw 'el perfil no expone GpuChecks' }
    [object[]] $checks = @($mp.GpuChecks)
    foreach ($id in @('A1', 'A2', 'A3-fw', 'A3-rebar', 'A4', 'A5', 'A6')) {
        [object[]] $c = @($checks | Where-Object { $_.Id -eq $id })
        if ($c.Count -ne 1) { throw ('GpuChecks: falta (o se repite) {0}' -f $id) }
        if ([string]$c[0].Estado -ne 'aviso') { throw ('{0}: en el desktop todo-mal debia ser aviso; got {1} ({2})' -f $id, $c[0].Estado, $c[0].Detalle) }
    }
    # A6: el generico es el de la NVIDIA (proveedor Microsoft); la iGPU AMD tiene
    # su driver. Sin este assert una regla invertida que marca a la AMD pasaba.
    [object] $a6 = @($checks | Where-Object { $_.Id -eq 'A6' })[0]
    if ([string]$a6.Detalle -notmatch 'RTX 3060' -or [string]$a6.Detalle -match 'Radeon') { throw ('A6 marco la GPU equivocada: {0}' -f $a6.Detalle) }
    [object[]] $adv = @($mp.Advisories)
    foreach ($pat in @('144', 'placa madre', 'mbr2gpt', 'ReBAR', 'x4', 'canal', 'generico')) {
        if (@($adv | Where-Object { $_ -match $pat }).Count -lt 1) { throw ('Advisories no trae el hallazgo "{0}": {1}' -f $pat, ($adv -join ' | ')) }
    }

    # Y el banner (el handler que lo muestra) los imprime.
    $script:gpuWarns = [System.Collections.Generic.List[string]]::new()
    function Write-PctkMachineBanner { param([object[]] $Rows, [string] $Tier, [string] $VmLine = '') }
    function Write-PctkWarn { param([string] $Message) $script:gpuWarns.Add($Message) }
    function Get-PctkBannerCim { return [PSCustomObject]@{ Os = $null; Cpu = $null } }
    function Get-ServiceState { return $null }
    Show-MachineBanner -MachineProfile $mp
    foreach ($pat in @('144', 'placa madre', 'mbr2gpt', 'ReBAR', 'canal')) {
        if (@($script:gpuWarns | Where-Object { $_ -match '\[HW\]' -and $_ -match $pat }).Count -lt 1) {
            throw ('el banner no muestra el hallazgo "{0}": {1}' -f $pat, ($script:gpuWarns -join ' | '))
        }
    }
}

Test-SmokeFunction 'GpuChecks' 'handler: con TODAS las fuentes tirando excepcion el perfil sale igual, con "no determinado"' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    function Get-CimInstance      { param([string] $ClassName, [string] $Namespace, [string] $Filter, $OperationTimeoutSec, $ErrorAction) throw ('CIM roto: {0}' -f $ClassName) }
    function New-CimInstance      { param([string] $ClassName, [hashtable] $Property, [string[]] $Key, [switch] $ClientOnly, $ErrorAction) throw 'CIM roto' }
    function Invoke-CimMethod     { param($InputObject, [string] $MethodName, [hashtable] $Arguments, $OperationTimeoutSec, $ErrorAction) throw 'CIM roto' }
    function Invoke-PctkNvidiaSmi { param([string[]] $Arguments) throw 'nvidia-smi roto' }
    function Get-PctkFirmwareType { throw 'firmware roto' }
    function Get-ItemProperty     { param($Path, $Name, $ErrorAction) throw 'registro roto' }

    $mp = Get-MachineProfile
    if ($null -eq $mp) { throw 'el perfil no salio' }
    [object[]] $checks = @($mp.GpuChecks)
    if ($checks.Count -lt 7) { throw ('esperaba 7 resultados de GpuChecks; got {0}' -f $checks.Count) }
    foreach ($c in $checks) {
        if ([string]$c.Estado -ne 'no determinado') { throw ('{0}: con las fuentes rotas debe ser "no determinado"; got {1}' -f $c.Id, $c.Estado) }
        if ([string]::IsNullOrWhiteSpace([string]$c.Detalle)) { throw ('{0}: "no determinado" sin motivo' -f $c.Id) }
    }
}

# Limite de job + solo lectura: el archivo de detectores no llama a modules\ ni a
# nada que escriba (registro, servicios, drivers). Por AST.
Test-SmokeFunction 'GpuChecks' 'GpuDisplayChecks.ps1: sin llamadas a modules\ ni cmdlets que escriban' {
    [string] $f = Join-Path (Split-Path -Parent $PSScriptRoot) 'core\GpuDisplayChecks.ps1'
    if (-not (Test-Path -LiteralPath $f)) { throw 'falta core\GpuDisplayChecks.ps1' }
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
    [object[]] $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
        ForEach-Object { [string] $_.GetCommandName() } | Where-Object { -not [string]::IsNullOrEmpty($_) })
    [object[]] $malas = @($cmds | Where-Object {
        $_ -match '^(Set|New|Remove|Clear|Rename|Move|Copy|Start|Stop|Restart|Enable|Disable|Install|Uninstall|Add|Write)-' -and $_ -notin @('Set-StrictMode', 'New-CimInstance', 'New-GpuCheckResult', 'New-Object')
    })
    if ($malas.Count -gt 0) { throw ('GpuDisplayChecks.ps1 llama a cmdlets que escriben o lanzan: {0}' -f ($malas -join ', ')) }
    [object[]] $deModulos = @($cmds | Where-Object { $_ -in @('Get-HagsStatus', 'Test-IsVirtualMachine', 'Get-NvidiaGpuInfo') })
    if ($deModulos.Count -gt 0) { throw ('GpuDisplayChecks.ps1 llama a modules\ (limite de job): {0}' -f ($deModulos -join ', ')) }
}

# ─── ClientReport: New-ClientReport + Invoke-ClientReport ────────────────────
Test-SmokeFunction 'ClientReport' 'New-ClientReport e Invoke-ClientReport definidas' {
    foreach ($fn in @('New-ClientReport', 'Invoke-ClientReport')) {
        if ($null -eq (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) {
            throw "$fn no encontrado"
        }
    }
}

Test-SmokeFunction 'ClientReport' 'New-ClientReport: HTML valido desde fixture completo' {
    $ErrorActionPreference = 'Stop'

    # Fixture POST snapshot (1 disco, 1 GPU -- canario 1-elemento StrictMode)
    [PSCustomObject] $postSnap = [PSCustomObject]@{
        ComputerName = 'PC-SMOKE'
        CPU          = [PSCustomObject]@{ Name = 'Intel Core i5-12400'; Cores = 6; Threads = 12 }
        RamTotalGb   = 16
        RamSlots     = @([PSCustomObject]@{ Slot = 'DIMM1'; CapacityGb = 16; SpeedMhz = 3200; Manufacturer = 'Kingston' })
        GPU          = @([PSCustomObject]@{ Name = 'NVIDIA GeForce RTX 3060'; Type = 'Dedicated'; DriverVersion = '555.0' })
        Disks        = @([PSCustomObject]@{ Name = 'Samsung 870 EVO'; MediaType = 'SSD'; SizeGb = 500; HealthStatus = 'Healthy'; TempC = 38; WearPct = 12 })
        Volumes      = @([PSCustomObject]@{ Letter = 'C'; Label = 'Sistema'; SizeGb = 500; FreeGb = 280; UsedPct = 44 })
        Battery      = $null
        PowerPlan    = $null
    }

    # Fixture Compare
    [PSCustomObject] $cmp = [PSCustomObject]@{
        PreRunningCount  = 120
        PostRunningCount = 95
        ServicesDelta    = -25
        VolumeDiff       = @([PSCustomObject]@{ Letter = 'C'; SpaceFreedGb = 8.5; PreFreeGb = 271.5; PostFreeGb = 280.0; PreUsedPct = 46; PostUsedPct = 44 })
        TotalFreedGb     = 8.5
        BloatFixed       = @()
        StartupDelta     = 0
        PreStartupCount  = 12
        PostStartupCount = 12
        AvFixed          = $false
        Rebooted         = $true
        Score            = 5
        ScoreMax         = 6
        Improvements     = @()
    }

    # Fixture Result parcial
    [PSCustomObject] $result = [PSCustomObject]@{
        RestorePoint = [PSCustomObject]@{ Done = $true }
        Debloat      = [PSCustomObject]@{ Disabled = 18; TotalTargeted = 30 }
        Cleanup      = [PSCustomObject]@{ FreedGB = 8.5 }
        Performance  = [PSCustomObject]@{ Done = $true }
        Privacy      = [PSCustomObject]@{ Success = $true; Path = 'oosu' }
        PostSnapshot = [PSCustomObject]@{ Ok = $false }
        Compare      = $cmp
        Startup      = [PSCustomObject]@{ Count = 12; ReportedOnly = $true }
        ClientRun    = $null
    }

    [string] $tmp = Join-Path $env:TEMP ('pctk-cr-smoke-' + [System.IO.Path]::GetRandomFileName() + '.html')
    try {
        $r = New-ClientReport -Result $result -PostSnapshot $postSnap -Compare $cmp -OutputPath $tmp
        if (-not $r.Success)               { throw 'New-ClientReport retorno Success=false' }
        if (-not (Test-Path -LiteralPath $tmp)) { throw 'Archivo HTML no creado' }
        [string] $body = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8
        # Titulos de seccion
        foreach ($expected in @('Tu equipo','Que hicimos','Antes y despues')) {
            if ($body -notmatch [regex]::Escape($expected)) {
                throw ("HTML no contiene seccion '{0}'" -f $expected)
            }
        }
        # Datos del fixture visibles
        if ($body -notmatch 'Intel Core i5') { throw 'CPU no aparece en el HTML' }
        if ($body -notmatch '8.5')           { throw 'GB liberados no aparece en el HTML' }
        if ($body -notmatch 'PC-SMOKE')      { throw 'ComputerName no aparece en el HTML' }
        # Sin placeholders sin sustituir
        if ($body -match '\$\{') { throw 'HTML contiene placeholders sin sustituir' }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ClientReport' 'New-ClientReport: honestidad - sin PRE/POST no hay panel Antes/Despues' {
    $ErrorActionPreference = 'Stop'
    [string] $tmp = Join-Path $env:TEMP ('pctk-cr-nopre-' + [System.IO.Path]::GetRandomFileName() + '.html')
    try {
        # Solo un result minimo, sin Compare
        [PSCustomObject] $result = [PSCustomObject]@{
            RestorePoint = [PSCustomObject]@{ Done = $false }
            Debloat      = $null
            Cleanup      = $null
            Performance  = $null
            Privacy      = [PSCustomObject]@{ Success = $false }
            PostSnapshot = [PSCustomObject]@{ Ok = $false }
            Compare      = $null
            Startup      = $null
            ClientRun    = $null
        }
        $r = New-ClientReport -Result $result -Compare $null -OutputPath $tmp
        if (-not $r.Success)               { throw 'New-ClientReport retorno Success=false' }
        if (-not (Test-Path -LiteralPath $tmp)) { throw 'Archivo HTML no creado' }
        [string] $body = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8
        # El panel Antes y Despues aparece con nota suave (no desaparece, se rinde con mensaje)
        if ($body -notmatch 'Antes y despues') { throw 'Seccion Antes y Despues ausente del HTML' }
        if ($body -notmatch 'no disponible')   { throw 'Nota suave de compare ausente' }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ClientReport' 'New-ClientReport: fixture 1 disco + 1 GPU no lanza bajo StrictMode' {
    # Canario trampa @() en if con 1-elemento: GPU[0] y Disks[0] bajo EAP=Stop + StrictMode
    $ErrorActionPreference = 'Stop'
    [PSCustomObject] $postSnap = [PSCustomObject]@{
        ComputerName = 'PC-1SLOT'
        CPU          = [PSCustomObject]@{ Name = 'AMD Ryzen 5 5600'; Cores = 6; Threads = 12 }
        RamTotalGb   = 8
        RamSlots     = @([PSCustomObject]@{ Slot = 'DIMM0'; CapacityGb = 8; SpeedMhz = 3200; Manufacturer = 'Unknown' })
        GPU          = @([PSCustomObject]@{ Name = 'AMD Radeon RX 6600'; Type = 'Dedicated'; DriverVersion = '24.0' })
        Disks        = @([PSCustomObject]@{ Name = 'WD Blue 1TB'; MediaType = 'HDD'; SizeGb = 1000; HealthStatus = 'Healthy'; TempC = 32; WearPct = 0 })
        Volumes      = @([PSCustomObject]@{ Letter = 'C'; Label = ''; SizeGb = 1000; FreeGb = 400; UsedPct = 60 })
        Battery      = $null
        PowerPlan    = $null
    }
    [string] $tmp = Join-Path $env:TEMP ('pctk-cr-1slot-' + [System.IO.Path]::GetRandomFileName() + '.html')
    try {
        $r = New-ClientReport -PostSnapshot $postSnap -OutputPath $tmp
        if (-not $r.Success) { throw 'fallo con fixture de 1 elemento' }
        if (-not (Test-Path -LiteralPath $tmp)) { throw 'Archivo HTML no creado' }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ClientReport' 'New-ClientReport: laptop con bateria no crashea (if como arg, EAP=Stop)' {
    # Regresion bug de campo 2026-06-18: el panel de bateria usaba un `if` como
    # ARGUMENTO de _CR_Row -> en laptops PS5.1 lo parsea como el cmdlet 'if' y el
    # reporte se cae. Las fixtures previas tenian Battery=$null y NO lo ejercitaban.
    # EAP=Stop espeja main.ps1 (el smoke corre con Continue, que no cazaria el crash).
    $ErrorActionPreference = 'Stop'
    [PSCustomObject] $postSnap = [PSCustomObject]@{
        ComputerName = 'LAPTOP-BAT'
        CPU          = [PSCustomObject]@{ Name = 'Intel Core i5-1135G7'; Cores = 4; Threads = 8 }
        RamTotalGb   = 16
        RamSlots     = @([PSCustomObject]@{ Slot = 'DIMM0'; CapacityGb = 16; SpeedMhz = 3200; Manufacturer = 'Unknown' })
        GPU          = @([PSCustomObject]@{ Name = 'Intel Iris Xe'; Type = 'Integrated'; DriverVersion = '31.0' })
        Disks        = @([PSCustomObject]@{ Name = 'PM9B1 512GB'; MediaType = 'SSD'; SizeGb = 512; HealthStatus = 'Healthy'; TempC = 38; WearPct = 2 })
        Volumes      = @([PSCustomObject]@{ Letter = 'C'; Label = ''; SizeGb = 512; FreeGb = 220; UsedPct = 57 })
        Battery      = [PSCustomObject]@{ ChargePercent = 85; HealthPercent = 92; Status = 'OK' }
        PowerPlan    = $null
    }
    [string] $tmp = Join-Path $env:TEMP ('pctk-cr-bat-' + [System.IO.Path]::GetRandomFileName() + '.html')
    try {
        $r = New-ClientReport -PostSnapshot $postSnap -OutputPath $tmp
        if (-not $r.Success)                    { throw 'New-ClientReport fallo con fixture de bateria' }
        if (-not (Test-Path -LiteralPath $tmp)) { throw 'Archivo HTML no creado' }
        [string] $body = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8
        if ($body -notmatch 'Carga actual') { throw 'no renderizo la fila de bateria (Carga actual)' }
        if ($body -notmatch '85%')          { throw 'no renderizo el valor de carga (85%)' }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ClientReport' 'Router [8] rutea a Invoke-ClientReport' {
    $ErrorActionPreference = 'Stop'
    # #72: el despacho sale de la tabla; se corre la Accion de [8] con el handler sombreado.
    $script:SmokeRuteo = ''
    function Invoke-ClientReport { param($MachineProfile) $script:SmokeRuteo = 'Invoke-ClientReport' }
    $e = Get-MainMenuEntry -Choice '8'
    if ($null -eq $e) { throw 'la tabla del menu principal no tiene [8]' }
    & $e.Accion ([PSCustomObject]@{ Dummy = $true })
    if ($script:SmokeRuteo -ne 'Invoke-ClientReport') {
        throw 'dispatch [8] no rutea a Invoke-ClientReport'
    }
}

# ─── Recolector: ServiceState (pieza A del recolector-plan.md) ───────────────
# Tests con fixtures 0/1/N en $env:TEMP (no tocan output\ real).
# El caso EXACTAMENTE-1 es la trampa StrictMode de @()[0]: si se accede a
# elementos de un array en un if-expression, PS5.1 puede desenrollar a escalar.
# ServiceState evita eso con [object[]] explicito + PSObject.Properties.

Test-SmokeFunction 'ServiceState' 'funciones requeridas presentes' {
    $ErrorActionPreference = 'Stop'
    foreach ($fn in @('Get-ServiceStatePath','Get-ServiceState','Open-ServiceState',
                      'Set-ServiceStatePreTaken','Test-ServiceStateStale','Close-ServiceState')) {
        if ($null -eq (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) {
            throw "$fn no encontrado"
        }
    }
}

Test-SmokeFunction 'ServiceState' 'sin state -> Get-ServiceState devuelve $null + Test-ServiceStateStale false' {
    $ErrorActionPreference = 'Stop'
    # Usar output root en $env:TEMP para no afectar el state real del sistema
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-0-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        $state = Get-ServiceState -OutputRootOverride $tmpRoot
        if ($null -ne $state) { throw ('sin state debe devolver $null; got {0}' -f $state) }
        [bool] $stale = Test-ServiceStateStale -OutputRootOverride $tmpRoot
        if ($stale -ne $false) { throw ('sin state Test-ServiceStateStale debe ser false; got {0}' -f $stale) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Open-ServiceState -> crea state con hostname + idempotente' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-open-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        $s = Open-ServiceState -OutputRootOverride $tmpRoot
        # Debe crear el state
        if ($null -eq $s) { throw 'Open-ServiceState devolvio $null' }
        # hostname correcto
        [string] $hn = if ($null -ne $s.PSObject.Properties['hostname']) { [string]$s.hostname } else { '' }
        if ($hn -ne $env:COMPUTERNAME) { throw ("hostname esperado {0}; got {1}" -f $env:COMPUTERNAME, $hn) }
        # open = true
        if ($null -eq $s.PSObject.Properties['open'] -or [bool]$s.open -ne $true) { throw 'open debe ser true' }
        # pre_taken_at debe ser null o vaciar (no sellar sin PRE)
        [string] $pre = if ($null -ne $s.PSObject.Properties['pre_taken_at']) { [string]$s.pre_taken_at } else { '' }
        if (-not [string]::IsNullOrEmpty($pre) -and $pre -ne 'null') {
            throw ('pre_taken_at debe estar vacio antes de Set-ServiceStatePreTaken; got {0}' -f $pre)
        }
        # Leer desde disco para verificar que se persitio
        $s2 = Get-ServiceState -OutputRootOverride $tmpRoot
        if ($null -eq $s2) { throw 'Get-ServiceState devolvio $null despues de Open' }
        # Idempotencia: abrir de nuevo no pisa el state (el pre_taken_at sigue null)
        $s3 = Open-ServiceState -OutputRootOverride $tmpRoot
        if ($null -eq $s3) { throw 'segundo Open-ServiceState devolvio $null (idempotencia)' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Set-ServiceStatePreTaken sella pre_taken_at (canario exactamente-1 state)' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-pre-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        # Caso EXACTAMENTE-1: un solo state file (la trampa StrictMode tipica)
        [string] $preAt = '2026-06-14T10:05:00-03:00'
        $s = Set-ServiceStatePreTaken -OutputRootOverride $tmpRoot -PreTakenAtOverride $preAt
        if ($null -eq $s) { throw 'Set-ServiceStatePreTaken devolvio $null' }
        [string] $got = if ($null -ne $s.PSObject.Properties['pre_taken_at']) { [string]$s.pre_taken_at } else { '' }
        if ($got -ne $preAt) { throw ("pre_taken_at esperado {0}; got {1}" -f $preAt, $got) }
        # Verificar que persitio en disco (no solo en memoria)
        $s2 = Get-ServiceState -OutputRootOverride $tmpRoot
        if ($null -eq $s2) { throw 'Get-ServiceState $null despues de Set-ServiceStatePreTaken' }
        [string] $got2 = if ($null -ne $s2.PSObject.Properties['pre_taken_at']) { [string]$s2.pre_taken_at } else { '' }
        if ($got2 -ne $preAt) { throw ("pre_taken_at en disco esperado {0}; got {1}" -f $preAt, $got2) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Test-ServiceStateStale: host distinto -> true / mismo host -> false' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-stale-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        # Crear state con hostname distinto (simula USB movido de otra PC)
        [string] $stateDir = Join-Path $tmpRoot 'output\state'
        New-Item -Path $stateDir -ItemType Directory -Force | Out-Null
        [string] $jsonPath = Join-Path $stateDir 'current-run.json'
        @{ schema_version='1.0'; hostname='OTRA-PC'; opened_at='2026-06-01T10:00:00-03:00'; pre_taken_at=$null; open=$true } |
            ConvertTo-Json | Out-File -FilePath $jsonPath -Encoding UTF8
        # Test-ServiceStateStale con host distinto = true (stale)
        [bool] $stale = Test-ServiceStateStale -OutputRootOverride $tmpRoot
        if ($stale -ne $true) { throw 'host distinto debe ser stale (true)' }
        # Cambiar hostname al local para probar el false
        @{ schema_version='1.0'; hostname=$env:COMPUTERNAME; opened_at='2026-06-01T10:00:00-03:00'; pre_taken_at=$null; open=$true } |
            ConvertTo-Json | Out-File -FilePath $jsonPath -Encoding UTF8 -Force
        [bool] $notStale = Test-ServiceStateStale -OutputRootOverride $tmpRoot
        if ($notStale -ne $false) { throw 'mismo host NO debe ser stale (false)' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'JSON ilegible -> Get-ServiceState $null sin tirar' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-corrupt-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $stateDir = Join-Path $tmpRoot 'output\state'
    New-Item -Path $stateDir -ItemType Directory -Force | Out-Null
    try {
        # Escribir JSON corrupto (comilla sin cerrar)
        [string] $jsonPath = Join-Path $stateDir 'current-run.json'
        Set-Content -LiteralPath $jsonPath -Value '{"hostname": "PC-TEST", "open": true, "corrupto": "sin cerrar' -Encoding UTF8
        $state = Get-ServiceState -OutputRootOverride $tmpRoot
        if ($null -ne $state) { throw 'JSON corrupto debe devolver $null; got objeto' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Close-ServiceState: borra current-run.json (D3) + no tira si ausente' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-ss-close-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        # Abrir -> verificar que existe -> cerrar -> verificar que desaparecio
        $null = Open-ServiceState -OutputRootOverride $tmpRoot
        [string] $jsonPath = Get-ServiceStatePath -OutputRootOverride $tmpRoot
        if (-not (Test-Path -LiteralPath $jsonPath)) { throw 'state no creado por Open-ServiceState' }
        Close-ServiceState -OutputRootOverride $tmpRoot -WriteClosedLog $false
        if (Test-Path -LiteralPath $jsonPath) { throw 'Close-ServiceState no borro current-run.json (D3)' }
        # Llamar Close de nuevo sin state = no debe tirar (idempotencia)
        Close-ServiceState -OutputRootOverride $tmpRoot -WriteClosedLog $false
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── #166: un service sin cerrar de otro dia no se retoma solo ────────────────
# Todo entra por Show-MainMenu (o por Save-PreUninstallArtifacts para el [U]) con
# una raiz temporal propia: Get-ServiceStatePath sombreada, nada toca output\.
function New-Smoke166Env {
    # Raiz temporal con un snapshot adentro. $AbiertoEl = '' -> sin service.
    param([string] $AbiertoEl = '', [string] $HostName = $env:COMPUTERNAME, [string] $PreEl = '')
    [string] $root = Join-Path $env:TEMP ('pctk-166-' + [System.Guid]::NewGuid().ToString('N'))
    foreach ($d in @('output\state', 'output\snapshots', 'output\audit', 'dest')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $root $d) -Force
    }
    Set-Content -LiteralPath (Join-Path $root 'output\snapshots\viejo-pre.json') -Value '{"Phase":"pre"}' -Encoding ASCII
    [string] $state = Join-Path $root 'output\state\current-run.json'
    if ($AbiertoEl -ne '') {
        [string] $pre = 'null'
        if ($PreEl -ne '') { $pre = '"' + $PreEl + '"' }
        Set-Content -LiteralPath $state -Encoding UTF8 -Value ('{{"schema_version":"1.0","hostname":"{0}","opened_at":"{1}","pre_taken_at":{2},"open":true}}' -f $HostName, $AbiertoEl, $pre)
    }
    return [PSCustomObject]@{ Root = $root; State = $state; Log = (Join-Path $root 'output\state\closed-runs.log') }
}

function Get-Smoke166Fecha {
    # ISO como la escribe Open-ServiceState, $Dias atras a las 10:00.
    param([int] $Dias)
    return (Get-Date).Date.AddDays(-$Dias).AddHours(10).ToString('yyyy-MM-ddTHH:mm:sszzz')
}

function Invoke-Smoke166Run {
    # Show-MainMenu REAL. El lector del menu dibuja el header en cada vuelta y
    # devuelve '' (redibujar) hasta agotar $Redibujos; despues 'X'. Read-Host solo
    # lo puede llamar la pregunta del service: responde de la cola ('' si se acaba).
    param([object] $Env, [string[]] $Answers = @(), [int] $Redibujos = 1, [bool] $Interactive = $true, [datetime] $Ahora = [datetime]::MinValue)
    $fx = New-SmokeMenuFixture
    $smk166 = @{
        Path = $Env.State; Cola = [System.Collections.Generic.Queue[string]]::new(); Interactive = $Interactive
        Prompts = [System.Collections.Generic.List[string]]::new(); Out = [System.Collections.Generic.List[string]]::new()
        Audit = [System.Collections.Generic.List[object]]::new(); Vueltas = 0; Redibujos = $Redibujos; Ahora = $Ahora
        AntesDelMenu = -1
    }
    foreach ($a in $Answers) { $smk166.Cola.Enqueue($a) }
    function Get-ServiceStatePath { param([string] $OutputRootOverride = '') return $smk166.Path }
    function Test-PctkInteractiveConsole { return $smk166.Interactive }
    function Read-Host {
        param([Parameter(Position = 0)] $Prompt)
        $smk166.Prompts.Add([string]$Prompt)
        if ($smk166.Cola.Count -eq 0) { return '' }
        return $smk166.Cola.Dequeue()
    }
    function Read-PctkMenuChoice {
        param($Rows, $RenderHeader)
        if ($smk166.AntesDelMenu -lt 0) { $smk166.AntesDelMenu = $smk166.Prompts.Count }
        $null = & $RenderHeader
        $smk166.Vueltas++
        if ($smk166.Vueltas -lt $smk166.Redibujos) { return '' }
        if ($smk166.Vueltas -gt $smk166.Redibujos) { throw 'smoke166: el menu no salio con la X' }
        return 'X'
    }
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $smk166.Out.Add([string]$Object) }
    function Clear-Host { }
    function Show-MachineBanner { param($MachineProfile, [switch] $PreAviso) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $smk166.Audit.Add([PSCustomObject]@{ Action = $Action; Status = $Status; Summary = $Summary; Details = $Details }) }
    if ($Ahora -ne [datetime]::MinValue) { function Get-Date { return $smk166.Ahora } }

    [string] $r = [string] (Show-MainMenu -MachineProfile $fx.Profile)
    if ($r -ne 'X') { throw ("Show-MainMenu no salio por la X; devolvio '{0}'" -f $r) }
    return [PSCustomObject]@{
        Prompts = [string[]] $smk166.Prompts.ToArray(); Out = ($smk166.Out -join "`n"); Vueltas = $smk166.Vueltas
        AntesDelMenu = $smk166.AntesDelMenu; Audit = [object[]] $smk166.Audit.ToArray()
    }
}

function Assert-Smoke166Sigue {
    param([object] $Env, [string] $Antes, [string] $Caso)
    if (-not (Test-Path -LiteralPath $Env.State)) { throw ('{0}: cerro el service y tenia que seguir' -f $Caso) }
    if ((Get-Content -LiteralPath $Env.State -Raw) -cne $Antes) { throw ('{0}: cambio el estado del service que se seguia' -f $Caso) }
    if (Test-Path -LiteralPath $Env.Log) { throw ('{0}: anoto un cierre que no hubo' -f $Caso) }
}

function Assert-Smoke166Nuevo {
    param([object] $Env, [string] $Abierto, [string] $Caso)
    if (Test-Path -LiteralPath $Env.State) { throw ('{0}: el service viejo sigue abierto' -f $Caso) }
    if (-not (Test-Path -LiteralPath $Env.Log)) { throw ('{0}: no quedo renglon en closed-runs.log' -f $Caso) }
    [object[]] $lineas = @(Get-Content -LiteralPath $Env.Log)
    if ($lineas.Count -ne 1 -or ([string]$lineas[0]) -notmatch [regex]::Escape($Abierto)) { throw ('{0}: closed-runs.log: {1}' -f $Caso, ($lineas -join ' / ')) }
    [string] $snap = Join-Path $Env.Root 'output\snapshots\viejo-pre.json'
    if (-not (Test-Path -LiteralPath $snap) -or (Get-Content -LiteralPath $snap -Raw) -notmatch '"pre"') { throw ('{0}: toco los snapshots' -f $Caso) }
}

Test-SmokeFunction 'ServiceState' '#166: hace 60 dias + Enter = nuevo; el PRE abre uno de hoy y el guiado arranca limpio' {
    [string] $viejo = Get-Smoke166Fecha -Dias 60
    $e = New-Smoke166Env -AbiertoEl $viejo -PreEl $viejo
    try {
        function Get-ServiceStatePath { param([string] $OutputRootOverride = '') return $e.State }
        $script:PctkGuiadoMem = $null
        Save-ServiceGuiadoFile -Service (Get-ServiceGuiadoService) -Estado @{ '2' = 'hecho'; '3' = 'hecho' }
        if ((Resolve-ServiceGuiadoEstado -Service (Get-ServiceGuiadoService)).Count -ne 2) { throw 'fixture: los pasos viejos no se leen' }
        $script:PctkGuiadoMem = $null

        $run = Invoke-Smoke166Run -Env $e
        if ($run.Prompts.Count -ne 1) { throw ('esperaba 1 pregunta; hubo {0}' -f $run.Prompts.Count) }
        if ($run.AntesDelMenu -ne 1) { throw 'la pregunta no salio antes del primer menu' }
        [string] $fecha = (Get-Date).AddDays(-60).ToString('dd/MM/yyyy', [System.Globalization.CultureInfo]::InvariantCulture)
        foreach ($t in @($fecha, 'hace 60 dias', 'PRE: tomado', 'queda guardado', 'Enter = empezar uno nuevo')) {
            if (($run.Out + "`n" + $run.Prompts[0]) -notmatch [regex]::Escape($t)) { throw ("la pregunta no dice '{0}': {1}" -f $t, $run.Out) }
        }
        Assert-Smoke166Nuevo -Env $e -Abierto $viejo -Caso '60 dias + Enter'
        [object[]] $au = @($run.Audit | Where-Object { $_.Action -eq 'Service.OtroDia' })
        if ($au.Count -ne 1 -or $au[0].Summary -notmatch 'nuevo' -or $au[0].Summary -notmatch [regex]::Escape($viejo)) { throw 'falta la entrada de audit con la fecha vieja y la eleccion' }

        # El PRE siguiente, por su handler.
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        function Write-Host { }
        function Start-TelemetryJob { param($Phase) return $null }
        function Invoke-JobWithProgress { param($Jobs, $Activity, $TimeoutSeconds) return ,@([PSCustomObject]@{ FileName = 'x.json'; FilePath = 'x' }) }
        Invoke-DiagnosticSnapshot -Phase Pre -MachineProfile (New-SmokeMenuFixture).Profile
        $svc = Get-ServiceGuiadoService
        if ($null -eq $svc -or -not $svc.OpenedAt.StartsWith((Get-Date).ToString('yyyy-MM-dd'))) { throw 'el PRE no abrio un service con fecha de hoy' }
        $pasos = Resolve-ServiceGuiadoEstado -Service $svc
        if ($pasos.Count -ne 0) { throw ('el guiado arrastro {0} pasos de la visita vieja' -f $pasos.Count) }
    } finally {
        $script:PctkGuiadoMem = $null
        Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' '#166: hace 2 dias + Enter = seguir; las dos elecciones explicitas mandan sobre el default' {
    foreach ($c in @(
            @{ Dias = 2;  Resp = '';  Sigue = $true }, @{ Dias = 2;  Resp = 's'; Sigue = $true }, @{ Dias = 2;  Resp = 'N'; Sigue = $false },
            @{ Dias = 60; Resp = 'S'; Sigue = $true }, @{ Dias = 60; Resp = ' n '; Sigue = $false })) {
        [string] $abierto = Get-Smoke166Fecha -Dias $c.Dias
        $e = New-Smoke166Env -AbiertoEl $abierto -PreEl $abierto
        try {
            [string] $caso = "{0} dias, respuesta '{1}'" -f $c.Dias, $c.Resp
            [string] $antes = Get-Content -LiteralPath $e.State -Raw
            $run = Invoke-Smoke166Run -Env $e -Answers @($c.Resp)
            if ($run.Prompts.Count -ne 1) { throw ('{0}: {1} preguntas' -f $caso, $run.Prompts.Count) }
            if ($c.Sigue) { Assert-Smoke166Sigue -Env $e -Antes $antes -Caso $caso } else { Assert-Smoke166Nuevo -Env $e -Abierto $abierto -Caso $caso }
        } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ServiceState' '#166: de hoy, otra PC, sin service, fecha rota o sin consola -> ninguna pregunta' {
    [string] $hace60 = Get-Smoke166Fecha -Dias 60
    foreach ($c in @(
            @{ N = 'de hoy';        P = @{ AbiertoEl = (Get-Smoke166Fecha -Dias 0) };             I = $true;  Queda = $true },
            @{ N = 'sin service';   P = @{ };                                                     I = $true;  Queda = $false },
            @{ N = 'opened roto';   P = @{ AbiertoEl = 'ayer a la tarde' };                       I = $true;  Queda = $true },
            @{ N = 'opened vacio';  P = @{ AbiertoEl = ' ' };                                     I = $true;  Queda = $true },
            @{ N = 'sin consola';   P = @{ AbiertoEl = $hace60 };                                 I = $false; Queda = $true },
            @{ N = 'de otra PC';    P = @{ AbiertoEl = $hace60; HostName = 'OTRA-PC' };           I = $true;  Queda = $false })) {
        [hashtable] $p = $c.P
        $e = New-Smoke166Env @p
        try {
            [string] $antes = ''
            if (Test-Path -LiteralPath $e.State) { $antes = Get-Content -LiteralPath $e.State -Raw }
            $run = Invoke-Smoke166Run -Env $e -Interactive $c.I
            if ($run.Prompts.Count -ne 0) { throw ('{0}: pregunto' -f $c.N) }
            if ($c.Queda) { Assert-Smoke166Sigue -Env $e -Antes $antes -Caso $c.N }
            elseif (Test-Path -LiteralPath $e.State) { throw ('{0}: quedo un state' -f $c.N) }
            # El de otra PC se cierra como hasta ahora: sin renglon de historial.
            if (Test-Path -LiteralPath $e.Log) { throw ('{0}: escribio closed-runs.log' -f $c.N) }
        } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    # Estado roto: PCTk arranca igual.
    $e = New-Smoke166Env
    try {
        Set-Content -LiteralPath $e.State -Value '{"hostname": "roto' -Encoding UTF8
        if ((Invoke-Smoke166Run -Env $e).Prompts.Count -ne 0) { throw 'JSON roto: pregunto' }
    } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ServiceState' '#166: la pregunta sale una sola vez aunque el menu se redibuje 3 veces' {
    $e = New-Smoke166Env -AbiertoEl (Get-Smoke166Fecha -Dias 3)
    try {
        $run = Invoke-Smoke166Run -Env $e -Redibujos 3
        if ($run.Vueltas -ne 3) { throw ('el menu se dibujo {0} veces' -f $run.Vueltas) }
        if ($run.Prompts.Count -ne 1) { throw ('esperaba 1 pregunta en 3 redibujos; hubo {0}' -f $run.Prompts.Count) }
    } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ServiceState' '#166: bordes: ayer 23:50 -> hoy 00:10 es 1 dia; 7 sigue, 8 empieza nuevo' {
    [datetime] $ahora = (Get-Date).Date.AddMinutes(10)
    foreach ($c in @(
            @{ Abierto = $ahora.AddMinutes(-20);                  Dice = 'hace 1 dia)';  Sigue = $true },
            @{ Abierto = $ahora.Date.AddDays(-7).AddMinutes(5);   Dice = 'hace 7 dias)'; Sigue = $true },
            @{ Abierto = $ahora.Date.AddDays(-8).AddHours(23);    Dice = 'hace 8 dias)'; Sigue = $false })) {
        [string] $abierto = $c.Abierto.ToString('yyyy-MM-ddTHH:mm:sszzz')
        $e = New-Smoke166Env -AbiertoEl $abierto
        try {
            [string] $antes = Get-Content -LiteralPath $e.State -Raw
            $run = Invoke-Smoke166Run -Env $e -Ahora $ahora
            if ($run.Prompts.Count -ne 1) { throw ('{0}: {1} preguntas' -f $c.Dice, $run.Prompts.Count) }
            if ($run.Out -notmatch [regex]::Escape($c.Dice)) { throw ("no dice '{0}': {1}" -f $c.Dice, $run.Out) }
            if ($run.Out -notmatch 'PRE: no se tomo') { throw 'sin PRE y no lo dice' }
            if ($c.Sigue) { Assert-Smoke166Sigue -Env $e -Antes $antes -Caso $c.Dice } else { Assert-Smoke166Nuevo -Env $e -Abierto $abierto -Caso $c.Dice }
        } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ServiceState' '#166: una respuesta que no se entiende repregunta una vez y despues toma lo de Enter' {
    foreach ($c in @(
            @{ Dias = 2;  Resp = @('x', 'y');  Sigue = $true },
            @{ Dias = 60; Resp = @('x', 'y');  Sigue = $false },
            @{ Dias = 60; Resp = @('x', 's');  Sigue = $true })) {
        [string] $abierto = Get-Smoke166Fecha -Dias $c.Dias
        $e = New-Smoke166Env -AbiertoEl $abierto
        try {
            [string] $antes = Get-Content -LiteralPath $e.State -Raw
            $run = Invoke-Smoke166Run -Env $e -Answers $c.Resp
            [string] $caso = '{0} dias, {1}' -f $c.Dias, ($c.Resp -join '+')
            if ($run.Prompts.Count -ne 2) { throw ('{0}: {1} preguntas, esperaba 2' -f $caso, $run.Prompts.Count) }
            if ($c.Sigue) { Assert-Smoke166Sigue -Env $e -Antes $antes -Caso $caso } else { Assert-Smoke166Nuevo -Env $e -Abierto $abierto -Caso $caso }
        } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'UninstallPreserve' '#166: el [U] solo da por tomado un paquete de las ultimas 24 horas' {
    foreach ($c in @(
            @{ N = 'hace 60 dias'; Closed = (Get-Smoke166Fecha -Dias 60);                                   Zips = 1 },
            @{ N = 'hace 25 h';    Closed = (Get-Date).AddHours(-25).ToString('yyyy-MM-ddTHH:mm:sszzz');    Zips = 1 },
            @{ N = 'hace 1 h';     Closed = (Get-Date).AddHours(-1).ToString('yyyy-MM-ddTHH:mm:sszzz');     Zips = 0 },
            @{ N = 'ilegible';     Closed = 'x';                                                            Zips = 0 },
            @{ N = 'sin closed_at'; Closed = $null;                                                         Zips = 0 })) {
        $e = New-Smoke166Env
        try {
            Set-Content -LiteralPath (Join-Path $e.Root 'output\audit\hoy.jsonl') -Value '{"Action":"hoy"}' -Encoding UTF8
            [string] $marker = Join-Path $e.Root 'output\state\last-bundle.json'
            [string] $campo = ''
            if ($null -ne $c.Closed) { $campo = '"closed_at":"' + $c.Closed + '",' }
            Set-Content -LiteralPath $marker -Encoding UTF8 -Value ('{{"schema_version":"1.0","hostname":"{0}",{1}"zip_path":"C:\\Fake\\viejo.zip"}}' -f $env:COMPUTERNAME, $campo)
            function Start-TelemetryJob { param([string] $Phase) return $null }
            function Invoke-JobWithProgress { param([object[]] $Jobs, [string] $Activity, [int] $TimeoutSeconds) return @() }
            function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
            function Write-Host { }
            $null = Save-PreUninstallArtifacts -InstallRoot $e.Root -ZipDestOverride (Join-Path $e.Root 'dest')
            [object[]] $zips = @(Get-ChildItem -LiteralPath (Join-Path $e.Root 'dest') -Filter '*.zip' -File)
            if ($zips.Count -ne $c.Zips) { throw ('marcador {0}: {1} ZIP, esperaba {2}' -f $c.N, $zips.Count, $c.Zips) }
        } finally { Remove-Item -LiteralPath $e.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'ServiceState' 'Router [L] rutea a Invoke-ServiceClose -> Invoke-CloseService' {
    $ErrorActionPreference = 'Stop'
    # La cadena cambio al unificar [L]/[U]: el dispatch va a Invoke-ServiceClose,
    # y ES ESE el que llama a Invoke-CloseService (recolector pieza C).
    # La definicion REAL se lee antes de sombrear el handler (despues, Get-Command
    # devuelve la sombra).
    [string] $closeDef = (Get-Command Invoke-ServiceClose -CommandType Function).Definition
    # #72: el despacho sale de la tabla; se corre la Accion de [L] con el handler sombreado.
    $script:SmokeRuteo = ''
    function Invoke-ServiceClose { $script:SmokeRuteo = 'Invoke-ServiceClose'; return $false }
    $e = Get-MainMenuEntry -Choice 'L'
    if ($null -eq $e) { throw 'la tabla del menu principal no tiene [L]' }
    $null = & $e.Accion ([PSCustomObject]@{ Dummy = $true })
    if ($script:SmokeRuteo -ne 'Invoke-ServiceClose') {
        throw 'dispatch [L] no rutea a Invoke-ServiceClose'
    }
    if ($closeDef -notmatch 'Invoke-CloseService') {
        throw 'Invoke-ServiceClose no llama a Invoke-CloseService (recolector pieza C)'
    }
}

# ─── Recolector: New-RunMeta (pieza D1) ──────────────────────────────────────
# Helper puro (sin I/O real): usa fixture de AnyDeskConfPaths para no depender
# de que AnyDesk este instalado en la PC del smoke. Shape completo.

Test-SmokeFunction 'ServiceState' 'New-RunMeta: shape completo + anydesk_id con fixture (D1)' {
    $ErrorActionPreference = 'Stop'
    # Fixture de AnyDesk conf en TEMP para no depender de la instalacion real
    [string] $tmpConf = Join-Path $env:TEMP ('pctk-ad-meta-' + [System.Guid]::NewGuid().ToString('N') + '.conf')
    try {
        Set-Content -LiteralPath $tmpConf -Value @('ad.anynet.id=123456789', 'other=x') -Encoding ASCII
        $meta = New-RunMeta -ClientSlug 'cliente-test' -DateOverride '2026-06-14T10:00:00-03:00' -AnyDeskConfPaths @($tmpConf)
        if ($null -eq $meta) { throw 'New-RunMeta devolvio $null' }
        # Campos obligatorios del shape
        foreach ($k in @('client','date','computer_name','anydesk_id','schema_version','compare_score','status','amount_charged_ars','notes')) {
            if (-not $meta.Contains($k)) { throw ("campo '$k' ausente en New-RunMeta") }
        }
        if ($meta['client'] -ne 'cliente-test') { throw 'client incorrecto' }
        if ($meta['computer_name'] -ne $env:COMPUTERNAME) { throw 'computer_name incorrecto' }
        if ($meta['anydesk_id'] -ne '123456789') { throw ("anydesk_id esperado 123456789; got {0}" -f $meta['anydesk_id']) }
        if ($meta['schema_version'] -ne '1.0') { throw 'schema_version incorrecto' }
        if ($meta['status'] -ne 'closed') { throw 'status debe ser closed' }
    } finally {
        Remove-Item -LiteralPath $tmpConf -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'New-RunMeta: sin AnyDesk instalado -> anydesk_id null sin tirar' {
    $ErrorActionPreference = 'Stop'
    # Ruta inexistente = AnyDesk no instalado
    $meta = New-RunMeta -AnyDeskConfPaths @((Join-Path $env:TEMP 'no-existe\system.conf'))
    if ($null -eq $meta) { throw 'New-RunMeta no debe devolver $null sin AnyDesk' }
    if ($meta.Contains('anydesk_id') -and -not [string]::IsNullOrEmpty([string]$meta['anydesk_id']) -and [string]$meta['anydesk_id'] -ne 'null') {
        throw ('anydesk_id debe ser null sin AnyDesk; got {0}' -f $meta['anydesk_id'])
    }
}

# ─── Recolector: Invoke-CloseService (pieza C) ───────────────────────────────
# Tests con output en $env:TEMP. NO ejercitan Start-TelemetryJob (requiere el
# sistema completo y muta output\snapshots\). Validan el bundle parcial (D4)
# y que meta.json quede en el ZIP.

Test-SmokeFunction 'ServiceState' 'Invoke-CloseService: bundle parcial sin service (D4) -> ZIP con audit' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-cs-partial-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-cs-dest-'    + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-06-14.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        # Sin state abierto + fake AnyDesk conf = bundle parcial (D4)
        [string] $tmpConf = Join-Path $env:TEMP ('pctk-ad-cs-' + [System.Guid]::NewGuid().ToString('N') + '.conf')
        Set-Content -LiteralPath $tmpConf -Value @('ad.anynet.id=999000111') -Encoding ASCII
        try {
            # Shadowear Start-TelemetryJob para que no se ejecute el POST real
            function Start-TelemetryJob { param([string]$Phase); return $null }
            function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }
            $r = Invoke-CloseService -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                     -TimestampOverride '20260614-100000' -AnyDeskConfPaths @($tmpConf)
            # Sin state/sin PRE -> resultado puede ser 'Empty' (si solo extraItems) o 'OK' si hay audit
            if ($r.Status -notin @('OK','Empty')) { throw ("Status esperado OK o Empty; got {0}" -f $r.Status) }
            if ($r.Status -eq 'OK') {
                # Si creo ZIP, verificar que existe y no esta vacio
                if (-not (Test-Path -LiteralPath $r.ZipPath)) { throw 'ZipPath no existe' }
                # Verificar que el ZIP contiene meta.json
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                [object[]] $entries = @()
                $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
                try { $entries = @($za.Entries | ForEach-Object { $_.FullName }) }
                finally { $za.Dispose() }
                [bool] $hasMeta = $false
                foreach ($e in $entries) { if ($e -match 'meta') { $hasMeta = $true } }
                if (-not $hasMeta) { throw 'ZIP del bundle no contiene meta.json (regresion D1)' }
            }
        } finally {
            Remove-Item -LiteralPath $tmpConf -ErrorAction SilentlyContinue
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Invoke-CloseService: cierra state despues de bundle (D3)' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-cs-close-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-cs-dest2-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-06-14.jsonl') -Value '{"Action":"test2"}' -Encoding UTF8
    try {
        # Abrir service (simula PRE tomado)
        [string] $preAt = '2026-06-14T10:00:00-03:00'
        $null = Set-ServiceStatePreTaken -OutputRootOverride $tmpRoot -PreTakenAtOverride $preAt
        [string] $statePath = Get-ServiceStatePath -OutputRootOverride $tmpRoot
        if (-not (Test-Path -LiteralPath $statePath)) { throw 'state no creado antes de CloseService' }
        # Shadowear telemetria para no hacer snapshot real
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }
        $r = Invoke-CloseService -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                 -TimestampOverride '20260614-101500'
        # Verificar que el state fue borrado (D3)
        if (Test-Path -LiteralPath $statePath) {
            throw 'Invoke-CloseService no borro current-run.json (D3)'
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ─── Canarios de la sesion 2026-07-25 (code-map + combo de campo) ────────────

Test-SmokeFunction 'Bundle' '#29: el bundle lleva reports/ y audits/, y NUNCA recovery/' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-b29-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest = Join-Path $env:TEMP ('pctk-b29d-' + [System.Guid]::NewGuid().ToString('N'))
    foreach ($d in @('audit', 'snapshots', 'reports', 'audits', 'recovery')) {
        New-Item -Path (Join-Path $tmpRoot $d) -ItemType Directory -Force | Out-Null
    }
    New-Item -Path $tmpDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $tmpRoot 'audit\2026-07-25.jsonl')     -Value '{"Action":"x"}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $tmpRoot 'snapshots\a_pre.json')       -Value '{}'             -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $tmpRoot 'reports\reporte-cliente.html') -Value '<html></html>' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $tmpRoot 'audits\audit_PC.txt')        -Value 'informe'        -Encoding UTF8
    # El secreto que NUNCA debe viajar (feedback_secrets_not_in_bundles)
    Set-Content -LiteralPath (Join-Path $tmpRoot 'recovery\bitlocker.txt')     -Value '111111-222222'  -Encoding UTF8
    try {
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                     -TimestampOverride '20260725-000000' -TagOverride 'test' `
                                     -ExtraItems @((Join-Path $tmpRoot 'reports'), (Join-Path $tmpRoot 'audits'))
        if ($r.Status -ne 'OK') { throw ('Status esperado OK; got {0}' -f $r.Status) }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [string[]] $entries = @()
        $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
        try { $entries = @($za.Entries | ForEach-Object { $_.FullName }) } finally { $za.Dispose() }

        if (-not @($entries | Where-Object { $_ -like 'reports/*' })) { throw 'Falta reports/ en el ZIP' }
        if (-not @($entries | Where-Object { $_ -like 'audits/*' }))  { throw 'Falta audits/ en el ZIP' }
        if (@($entries | Where-Object { $_ -match '(?i)recovery|bitlocker' })) {
            throw 'FUGA DE SECRETO: recovery/ entro al ZIP'
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ClientReport' '#30: sin POST, la ficha del equipo sale del PRE (no el placeholder)' {
    $ErrorActionPreference = 'Stop'
    # El bug: Invoke-ClientReport solo miraba *_post.json; en visita de diagnostico
    # (sin pipeline auto) el reporte salia con el nombre del tecnico y nada mas.
    [PSCustomObject] $preSnap = [PSCustomObject]@{
        Phase = 'Pre'; ComputerName = 'PC-TEST'
        CPU = [PSCustomObject]@{ Name = 'Ryzen 7 5800H'; Cores = 8; Threads = 16 }
        RamTotalGb = 16.0
        Disks = @([PSCustomObject]@{ Name = 'SSD'; MediaType = 'SSD'; SizeGb = 512; HealthStatus = 'Healthy' })
    }
    [string] $out = Join-Path $env:TEMP ('pctk-r30-' + [System.Guid]::NewGuid().ToString('N') + '.html')
    try {
        $r = New-ClientReport -PostSnapshot $preSnap -OutputPath $out
        if (-not $r.Success) { throw 'New-ClientReport fallo' }
        [string] $html = Get-Content -LiteralPath $out -Raw -Encoding UTF8
        if ($html -match 'Informacion del equipo no disponible') {
            throw 'Salio el placeholder: el fallback al PRE no alimento la ficha'
        }
        if ($html -notmatch 'Ryzen 7 5800H') { throw 'La ficha no trae los datos del snapshot' }
        # Honestidad: sin Compare, el panel Antes/Despues DEBE seguir diciendo no disponible
        if ($html -notmatch 'Comparacion PRE/POST no disponible') {
            throw 'Sin Compare, el panel Antes/Despues no deberia mostrarse'
        }
    } finally {
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
}

# ─── #3: salud del disco = enum crudo (health=0 con SSD sano) ────────────────
# El bug: Get-PhysicalDisk corre adentro del runspace de Invoke-WithTimeout y ahi
# HealthStatus/MediaType (MSFT_PhysicalDisk, UInt16) salen como NUMERO: 0=Healthy,
# 4=SSD. El snapshot guardaba '0' y el [8] pintaba un badge ROJO "0" a un disco
# sano; el prompt del LLM decia health=0. Las fixtures traian labels ('Healthy'),
# por eso el smoke no lo veia. Estos tests van por el camino real: el job de
# telemetria (que SOLO dot-sourcea Telemetry.ps1) -> Save-Snapshot -> JSON en
# disco -> el handler del [8] (Invoke-ClientReport). Y un snapshot VIEJO, guardado
# con el numero crudo, tiene que seguir mostrandose bien (compat hacia atras).

# Corre Save-Snapshot en un Start-Job como Start-TelemetryJob (runspace fresco,
# StrictMode, dot-source de Telemetry.ps1 y nada mas), con la raiz de salida
# redirigida a un temp. Devuelve el texto del JSON guardado. Se cachea: el job
# toma un snapshot real y no hace falta repetirlo por test.
$script:Hd3JobJson = $null
$script:Hd3JobStamp = ''
$script:Hd3JobFileName = ''
function Get-Hd3JobSnapshotJson {
    if ($null -ne $script:Hd3JobJson) { return $script:Hd3JobJson }
    [string] $modPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules\Telemetry.ps1'
    [string] $fakeRoot = Join-Path $env:TEMP ('pctk-hd3job-' + [System.Guid]::NewGuid().ToString('N'))
    # #42: el job no ve utils\ (Get-PctkStamp): el sello se calcula AFUERA y viaja
    # como argumento, igual que en Start-TelemetryJob.
    $script:Hd3JobStamp = Get-PctkStamp -Seconds
    $j = Start-Job -ScriptBlock {
        param([string] $ModPath, [string] $FakeRoot, [string] $Stamp)
        Set-StrictMode -Version Latest
        . $ModPath
        # Save-Snapshot deriva output\snapshots de esta variable: se apunta al temp.
        $script:TelemetryModulePath = Join-Path $FakeRoot 'modules\Telemetry.ps1'
        Save-Snapshot -Phase Post -Stamp $Stamp
    } -ArgumentList @($modPath, $fakeRoot, $script:Hd3JobStamp)
    try {
        if (-not (Wait-Job $j -Timeout 240)) { throw 'el job de telemetria no termino en 240 s' }
        $saved = Receive-Job $j -ErrorAction Stop
    } finally { Remove-Job $j -Force -ErrorAction SilentlyContinue }
    try {
        if ($null -eq $saved) { throw 'Save-Snapshot no devolvio resultado en el job' }
        [string] $savedPath = [string] $saved.FilePath
        if ($savedPath -notlike ($fakeRoot + '*')) { throw ('el snapshot no cayo en el temp: {0}' -f $savedPath) }
        if (-not (Test-Path -LiteralPath $savedPath)) { throw ('no existe el snapshot guardado: {0}' -f $savedPath) }
        $script:Hd3JobJson = Get-Content -LiteralPath $savedPath -Raw -Encoding UTF8
        $script:Hd3JobFileName = [System.IO.Path]::GetFileName($savedPath)
    } finally {
        Remove-Item -LiteralPath $fakeRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $script:Hd3JobJson
}

# Corre el HANDLER del [8] contra un snapshot dado como JSON en disco. Se sombrea
# solo el borde: la carpeta output\ (a un temp), Compare-Snapshot, el destino del
# HTML y Start-Process. New-ClientReport es el REAL. Devuelve el HTML.
function Invoke-Hd3ClientReportHarness {
    param([Parameter(Mandatory)] [string] $SnapshotJson)
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-hd3cr-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $snapDir = Join-Path $tmpRoot 'snapshots'
    [string] $htmlOut = Join-Path $tmpRoot 'reporte-cliente.html'
    $null = New-Item -ItemType Directory -Path $snapDir -Force
    $SnapshotJson | Out-File -FilePath (Join-Path $snapDir '2026-10-14_120000_post.json') -Encoding UTF8
    $script:Hd3Opened = [System.Collections.Generic.List[string]]::new()
    $realRender = ${function:New-ClientReport}

    function Test-Path {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath, [string] $PathType)
        [string] $p = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
        if ($p -match '[\\/]output[\\/](snapshots|reports)$') { return $true }
        return (Microsoft.PowerShell.Management\Test-Path @PSBoundParameters)
    }
    function Get-ChildItem {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $Filter, [switch] $File)
        if ($Path -match '[\\/]output[\\/]snapshots$') { $PSBoundParameters['Path'] = $snapDir }
        Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
    }
    function Compare-Snapshot { return $null }
    function Start-Process { param([Parameter(Position = 0)] [string] $FilePath) $script:Hd3Opened.Add($FilePath) }
    function New-ClientReport {
        [CmdletBinding()] param(
            [object] $PostSnapshot, [object] $Compare, [object] $Result,
            [string] $OutputPath, [switch] $OpenAfter
        )
        $PSBoundParameters['OutputPath'] = $htmlOut
        & $realRender @PSBoundParameters
    }

    try {
        [PSCustomObject] $mp = [PSCustomObject]@{ IsLaptop = $false; RamMB = 8192; Tier = 'Mid'; IsHome = $true }
        Invoke-ClientReport -MachineProfile $mp | Out-Null
        if (-not (Test-Path -LiteralPath $htmlOut)) { throw 'el handler [8] no genero el HTML' }
        return (Get-Content -LiteralPath $htmlOut -Raw -Encoding UTF8)
    } finally {
        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Snapshot VIEJO tal como lo guardaba el job antes del fix: numeros como string.
# Un disco por cada valor del enum de MSFT_PhysicalDisk.HealthStatus (0/1/2/5).
$script:Hd3OldSnapJson = @'
{
  "Phase": "Post",
  "ComputerName": "PC-HD3-VIEJO",
  "CPU": { "Name": "AMD Ryzen 5 5600G", "Cores": 6, "Threads": 12 },
  "RamTotalGb": 16,
  "Disks": [
    { "Name": "SAMSUNG MZALQ512HBLU-00BL2", "MediaType": "4", "SizeGb": 476.94, "HealthStatus": "0", "TempC": null, "WearPct": null },
    { "Name": "ST9500325AS", "MediaType": "3", "SizeGb": 465.76, "HealthStatus": "1", "TempC": null, "WearPct": null },
    { "Name": "WDC ROTO", "MediaType": "3", "SizeGb": 931.51, "HealthStatus": "2", "TempC": null, "WearPct": null },
    { "Name": "DISCO RARO", "MediaType": "0", "SizeGb": 100, "HealthStatus": "5", "TempC": null, "WearPct": null }
  ]
}
'@

Test-SmokeFunction 'DiscoSalud' '#3 job real de telemetria (solo Telemetry.ps1): el snapshot guarda el label, no el enum crudo' {
    $ErrorActionPreference = 'Stop'
    [object] $snap = (Get-Hd3JobSnapshotJson) | ConvertFrom-Json
    [object[]] $disks = @($snap.Disks)
    if ($disks.Count -lt 1) { throw 'el job no trajo discos: sin disco no se ejercita la normalizacion' }
    foreach ($d in $disks) {
        [string] $h = [string] $d.HealthStatus
        [string] $m = [string] $d.MediaType
        if ($h -notin @('Healthy', 'Warning', 'Unhealthy', 'Unknown')) {
            throw ('HealthStatus "{0}" en {1}: se esperaba Healthy/Warning/Unhealthy/Unknown' -f $h, $d.Name)
        }
        # En ingles, como lo lee el CRM (que omite 'Unspecified' del renglon).
        if ($m -notin @('HDD', 'SSD', 'SCM', 'Unspecified')) { throw ('MediaType "{0}" en {1}: se esperaba HDD/SSD/SCM/Unspecified' -f $m, $d.Name) }
    }
}

Test-SmokeFunction 'DiscoSalud' '#3 job -> Save-Snapshot -> handler [8]: el badge del disco dice su estado en castellano' {
    [string] $html = Invoke-Hd3ClientReportHarness -SnapshotJson (Get-Hd3JobSnapshotJson)
    if ($html -match 'class="badge badge-\w+">\d+</span>') { throw 'el [8] pinta un badge con el numero crudo del enum' }
    if ($html -match 'GB\s+\[\d+\]') { throw 'el [8] muestra el tipo de disco como numero ([4]/[3])' }
    if ($html -notmatch 'class="badge badge-(ok|warn|bad|na)">(Sano|Con advertencias|Con fallas|Sin dato)</span>') {
        throw 'el [8] no muestra el estado del disco con su significado'
    }
}

Test-SmokeFunction 'DiscoSalud' '#3 snapshot VIEJO con enum crudo: el handler [8] muestra Sano/advertencias/fallas/sin dato (compat)' {
    [string] $html = Invoke-Hd3ClientReportHarness -SnapshotJson $script:Hd3OldSnapJson
    foreach ($want in @('badge-ok">Sano<', 'badge-warn">Con advertencias<', 'badge-bad">Con fallas<', 'badge-na">Sin dato<')) {
        if ($html -notmatch [regex]::Escape($want)) { throw ('falta {0} en el HTML del [8]' -f $want) }
    }
    if ($html -match 'class="badge badge-\w+">\d+</span>') { throw 'badge con numero crudo en el [8]' }
    if ($html -notmatch '\[SSD\]' -or $html -notmatch '\[HDD\]') { throw 'el tipo de disco no sale como SSD/HDD' }
    if ($html -match 'GB\s+\[\d+\]') { throw 'el tipo de disco sale como numero' }
}

Test-SmokeFunction 'DiscoSalud' '#3 snapshot VIEJO: el informe tecnico [I] y el prompt del LLM no dicen health=0' {
    $ErrorActionPreference = 'Stop'
    [object] $old = $script:Hd3OldSnapJson | ConvertFrom-Json
    if ($null -eq $script:_snapshotResult) { $script:_snapshotResult = Get-SystemSnapshot -Phase Pre }
    [PSCustomObject] $viejo = $script:_snapshotResult.PSObject.Copy()
    $viejo.Disks = @($old.Disks)

    [object] $ra = New-RawAuditReport -Snapshot $viejo
    try {
        if (-not $ra.Success) { throw 'New-RawAuditReport fallo con un snapshot viejo' }
        [string] $body = Get-Content -LiteralPath $ra.FilePath -Raw
        if ($body -match 'health=\d') { throw 'el informe [I] imprime health=<numero>' }
        if ($body -notmatch 'health=Healthy' -or $body -notmatch 'health=Unhealthy') { throw 'el informe [I] no traduce el estado del disco' }
        if ($body -match 'GB\s+\[\d+\]') { throw 'el informe [I] imprime el tipo de disco como numero' }
    } finally {
        if ($ra.FilePath -and (Test-Path -LiteralPath $ra.FilePath)) { Remove-Item -LiteralPath $ra.FilePath -Force -ErrorAction SilentlyContinue }
    }

    [object] $rp = New-ResearchPrompt -Template Optimization -Snapshot $old -MachineProfile ([PSCustomObject]@{ })
    try {
        if ($null -eq $rp -or -not $rp.Success) { throw 'New-ResearchPrompt fallo con un snapshot viejo' }
        [string] $prompt = Get-Content -LiteralPath $rp.FilePath -Raw -Encoding UTF8
        if ($prompt -match 'health=\d') { throw 'el prompt del LLM dice health=<numero>' }
        if ($prompt -notmatch '\[SSD\] health=Healthy') { throw 'el prompt del LLM no traduce el disco sano (SSD/Healthy)' }
    } finally {
        if ($null -ne $rp -and $rp.FilePath -and (Test-Path -LiteralPath $rp.FilePath)) { Remove-Item -LiteralPath $rp.FilePath -Force -ErrorAction SilentlyContinue }
    }
}

Test-SmokeFunction 'Diagnostics' 'BSOD: BsodCount y PowerCount se cuentan por separado' {
    $ErrorActionPreference = 'Stop'
    # Regresion del caso Olivo: 1 BSOD + 5 apagones se leia como "6 crashes".
    $d = Get-BsodHistory -Days 1
    foreach ($campo in @('BsodCount', 'PowerCount', 'TotalCrashes', 'ReadFailed')) {
        if (-not $d.PSObject.Properties[$campo]) { throw ("Falta el campo {0}" -f $campo) }
    }
    if ([int]$d.BsodCount + [int]$d.PowerCount -ne [int]$d.TotalCrashes) {
        throw ('BsodCount({0}) + PowerCount({1}) != TotalCrashes({2})' -f $d.BsodCount, $d.PowerCount, $d.TotalCrashes)
    }
    if ([bool]$d.ReadFailed -and [string]::IsNullOrEmpty($d.ReadError)) {
        throw 'ReadFailed=true pero sin ReadError: no se puede distinguir el fallo'
    }
}

# #88: [A][7] backup de drivers crasheaba con PropertyNotFoundStrict 'Total' (gate
# Sandbox v2.10.1). Backup-Drivers tenia 3 formas de retorno y solo la final traia
# Total; la de "0 candidatos" (Sandbox, o PC con DISM roto) va por la rama de exito
# del handler, que leia $r.Total bajo StrictMode.
# Los tests del handler le pasan las formas TAL COMO LAS DEVOLVIA Backup-Drivers
# antes del fix (sin Total en las ramas tempranas): el resultado viene serializado
# de un job, y el handler tiene que aguantar un objeto sin la propiedad aunque la
# funcion ya la traiga. Se sombrean el job, la espera, la auditoria y los renderers.
function Invoke-DriverBackupHarness {
    param([PSCustomObject] $Result)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:DbResult = $Result
    $script:DbOut    = [System.Collections.Generic.List[string]]::new()
    $script:DbAudit  = [System.Collections.Generic.List[string]]::new()
    function Start-DriverBackupJob { param($OutputRoot) 'job-falso' }
    function Invoke-JobWithProgress { param($Jobs, $Activity, $TimeoutSeconds) , @($script:DbResult) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:DbAudit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }
    function Write-Host { $script:DbOut.Add(($args -join ' ')) }
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:DbOut.Add(('warn:{0}' -f $Text)) }
    function Write-PctkHint { param([AllowEmptyString()][string] $Text) $script:DbOut.Add(('hint:{0}' -f $Text)) }
    function Write-PctkWork { param([AllowEmptyString()][string] $Text) $script:DbOut.Add(('work:{0}' -f $Text)) }
    function Write-PctkOk   { param([AllowEmptyString()][string] $Text) $script:DbOut.Add(('ok:{0}' -f $Text)) }
    Invoke-ActionDriverBackup -MachineProfile ([PSCustomObject]@{}) | Out-Null
    return [PSCustomObject]@{
        Text  = ($script:DbOut -join "`n")
        Audit = @($script:DbAudit)
    }
}
Test-SmokeFunction 'Diagnostics' 'handler [A][7] drivers: 0 candidatos sin Total no crashea y lo dice legible (#88)' {
    $r = Invoke-DriverBackupHarness -Result ([PSCustomObject]@{
        Success     = $true
        Destination = 'C:\x\driver_backup\2026'
        Exported    = 0
        Message     = 'No se encontraron drivers de terceros para exportar.'
    })
    if ($r.Text -notmatch 'No se encontraron drivers de terceros') { throw ('falta el mensaje legible de 0 drivers: ' + $r.Text) }
    if ($r.Text -match '0 drivers exportados de') { throw ('muestra el conteo crudo en vez del mensaje: ' + $r.Text) }
    if (-not ($r.Audit | Where-Object { $_ -like 'Drivers.Backup|Success|*' })) { throw ('sin auditoria Success: ' + ($r.Audit -join ' / ')) }
}
Test-SmokeFunction 'Diagnostics' 'handler [A][7] drivers: falla de carpeta va por la rama de falla (#88)' {
    $r = Invoke-DriverBackupHarness -Result ([PSCustomObject]@{
        Success     = $false
        Destination = 'C:\x\driver_backup\2026'
        Exported    = 0
        Message     = 'No se pudo crear la carpeta de destino: acceso denegado'
    })
    if ($r.Text -notmatch 'warn:.*No se pudo crear la carpeta') { throw ('falta el aviso de falla: ' + $r.Text) }
    if (-not ($r.Audit | Where-Object { $_ -like 'Drivers.Backup|Failed|*' })) { throw ('sin auditoria Failed: ' + ($r.Audit -join ' / ')) }
}
Test-SmokeFunction 'Diagnostics' 'handler [A][7] drivers: exito completo muestra exportados/candidatos (#88)' {
    $r = Invoke-DriverBackupHarness -Result ([PSCustomObject]@{
        Success     = $true
        Destination = 'C:\x\driver_backup\2026'
        Exported    = 5
        Total       = 7
        Message     = 'Backup completado.'
    })
    if ($r.Text -notmatch 'ok:.*5 drivers exportados de 7 candidatos') { throw ('falta el conteo 5/7: ' + $r.Text) }
    if (-not ($r.Audit | Where-Object { $_ -like 'Drivers.Backup|Success|5/7*' })) { throw ('auditoria sin 5/7: ' + ($r.Audit -join ' / ')) }
}
# La funcion: las 3 ramas devuelven la MISMA forma. Get-WindowsDriver / Export-WindowsDriver
# / New-Item sombreados; la carpeta real va a TEMP y se borra.
Test-SmokeFunction 'Diagnostics' 'Backup-Drivers: sin drivers de terceros devuelve Total=0 (#88)' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    [string] $root = Join-Path $env:TEMP ('pctk-smoke-drv-' + [guid]::NewGuid().ToString('N'))
    try {
        function Get-WindowsDriver { param([switch] $Online, [switch] $All) }
        $d = Backup-Drivers -OutputRoot $root
        foreach ($campo in @('Success', 'Destination', 'Exported', 'Total', 'Message')) {
            if (-not $d.PSObject.Properties[$campo]) { throw ('Falta el campo {0}' -f $campo) }
        }
        if ([int] $d.Total -ne 0) { throw ('Total={0}, esperado 0' -f $d.Total) }
        if (-not $d.Success) { throw '0 candidatos deberia ser Success=$true' }
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Test-SmokeFunction 'Diagnostics' 'Backup-Drivers: falla de carpeta y exito traen la misma forma (#88)' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    [string[]] $forma = @('Success', 'Destination', 'Exported', 'Total', 'Message')
    # (b) falla de carpeta: New-Item tira.
    & {
        function New-Item { throw 'acceso denegado' }
        $d = Backup-Drivers -OutputRoot 'C:\no-existe-pctk'
        foreach ($campo in $forma) { if (-not $d.PSObject.Properties[$campo]) { throw ('falla de carpeta: falta {0}' -f $campo) } }
        if ($d.Success) { throw 'falla de carpeta con Success=$true' }
        if ([int] $d.Total -ne 0) { throw ('falla de carpeta: Total={0}, esperado 0' -f $d.Total) }
    }
    # (c) exito: 2 drivers OEM de terceros, Export-WindowsDriver no tira.
    [string] $root = Join-Path $env:TEMP ('pctk-smoke-drv-' + [guid]::NewGuid().ToString('N'))
    try {
        & {
            function Get-WindowsDriver { param([switch] $Online, [switch] $All)
                [PSCustomObject]@{ Driver = 'oem1.inf'; ProviderName = 'Realtek'; ClassName = 'Net' }
                [PSCustomObject]@{ Driver = 'oem2.inf'; ProviderName = 'NVIDIA';  ClassName = 'Display' }
            }
            function Export-WindowsDriver { param([switch] $Online, $Destination) }
            $d = Backup-Drivers -OutputRoot $root
            foreach ($campo in $forma) { if (-not $d.PSObject.Properties[$campo]) { throw ('exito: falta {0}' -f $campo) } }
            if (-not $d.Success -or [int] $d.Exported -ne 2 -or [int] $d.Total -ne 2) { throw ('exito: Success={0} Exported={1} Total={2}' -f $d.Success, $d.Exported, $d.Total) }
        }
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'MachineProfile' '#28: expone Manufacturer / Model / SerialNumber' {
    $ErrorActionPreference = 'Stop'
    $mp = Get-MachineProfile
    foreach ($campo in @('Manufacturer', 'Model', 'SerialNumber')) {
        if (-not $mp.PSObject.Properties[$campo]) { throw ("Falta el campo {0}" -f $campo) }
        if ($null -eq $mp.$campo) { throw ("{0} es null (deberia ser '' si no hay dato)" -f $campo) }
    }
}

Test-SmokeFunction 'Router' 'Menu [I] informe tecnico cableado a Invoke-RawAuditReport' {
    if (-not (Get-Command -Name 'Invoke-RawAuditReport' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'Invoke-RawAuditReport no esta definida'
    }
    if (-not (Get-Command -Name 'New-RawAuditReport' -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'New-RawAuditReport no esta definida'
    }
    [object[]] $rows = Get-MainMenuRows
    if (-not @($rows | Where-Object { $_.Kind -eq 'Item' -and $_.Key -eq 'I' })) {
        throw 'El menu principal no tiene la tecla [I]'
    }
}

Test-SmokeFunction 'Router' 'Invoke-ClientReport corre bajo StrictMode sin snapshots (handler, no renderer)' {
    # POR QUE ESTE TEST: el de '#30 fallback al PRE' probaba New-ClientReport (el
    # renderer) y dejaba pasar un crash en Invoke-ClientReport (el HANDLER del [8]).
    # Real: quedo un `$null = $isPreFallback` leyendo una variable que solo se
    # asignaba dentro de un if -> sin snapshots, StrictMode tiraba VariableIsUndefined
    # y el [8] moria. Lo cazo Mateo probando a mano, no el smoke.
    # Este test ejercita el handler COMPLETO con StrictMode y sin snapshots (el peor
    # caso: ninguna rama del if se ejecuta).
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest

    # Shadowear el renderer y la apertura: nos interesa la logica del handler.
    function New-ClientReport {
        [CmdletBinding()] param(
            [object] $PostSnapshot, [object] $Compare, [object] $Result,
            [string] $OutputPath, [switch] $OpenAfter
        )
        return [PSCustomObject]@{ Success = $true; FilePath = 'fake.html' }
    }
    function Compare-Snapshot { throw 'sin snapshots' }

    [PSCustomObject] $mp = [PSCustomObject]@{
        IsLaptop = $false; RamMB = 8192; Tier = 'Mid'; IsHome = $true
    }
    # No debe tirar. Si vuelve a aparecer una variable leida sin asignar, explota aca.
    Invoke-ClientReport -MachineProfile $mp | Out-Null
}

Test-SmokeFunction 'Router' '#52: un handler que tira NO cierra PCTk (guard del dispatch)' {
    # POR QUE ESTE TEST: hasta v2.8.0 ningun dispatch tenia try/catch y main.ps1
    # corre con EAP='Stop' y un try/finally SIN catch -> cualquier excepcion de
    # cualquier handler cerraba PCTk entero, sin dejar el texto del error. Por eso
    # el crash del listado de apps (#52, campo 2026-08-24) se reporto "sin error":
    # la consola se cerraba antes de poder leerlo.
    # Se prueba por COMPORTAMIENTO (no buscando el try/catch en el texto del
    # archivo): si el guard se cae o el codigo se muda de archivo, este test falla
    # igual, en vez de quedar verde por vacuidad.
    $ErrorActionPreference = 'Stop'   # espejar main.ps1 (el smoke corre en Continue)
    Set-StrictMode -Version Latest

    # Secuencia del menu: '8' (listado de apps, que va a tirar) y despues 'B' (volver).
    $script:PctkSmokeChoiceQueue = [System.Collections.Generic.Queue[string]]::new()
    $script:PctkSmokeChoiceQueue.Enqueue('8')
    $script:PctkSmokeChoiceQueue.Enqueue('B')
    try {
        function Read-PctkMenuChoice { param($Rows, $RenderHeader) return $script:PctkSmokeChoiceQueue.Dequeue() }
        function Read-Host  { param([string]$Prompt) return '' }
        function Write-Host { }
        function Write-PctkErr  { }
        function Write-PctkHint { }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        # El handler explota, igual que en la PC de Lucio.
        function Invoke-ActionApps { param($MachineProfile) throw 'BOOM simulado del handler (#52)' }

        # Si el guard NO esta, el throw escapa hasta aca y el test da FAIL.
        Show-IndividualActionsSubmenu -MachineProfile ([PSCustomObject]@{ Dummy = $true })

        # Y ademas el loop tiene que haber seguido vivo: la 'B' se consumio.
        if ($script:PctkSmokeChoiceQueue.Count -ne 0) {
            throw ('el loop no siguio despues del crash: quedaron {0} opciones sin consumir' -f
                   $script:PctkSmokeChoiceQueue.Count)
        }
    }
    finally {
        Remove-Variable -Name 'PctkSmokeChoiceQueue' -Scope Script -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Router' '#52: el guard tambien cubre el menu PRINCIPAL, no solo el submenu [A]' {
    # Son dos loops distintos (Show-MainMenu y Show-IndividualActionsSubmenu) con dos
    # guards distintos. Si alguien saca el del principal, el test del submenu sigue
    # verde y no se entera nadie: por eso este cubre el otro loop aparte.
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest

    # '8' = informe del cliente (lo hacemos tirar) y despues 'X' para salir del loop.
    $script:PctkSmokeChoiceQueue = [System.Collections.Generic.Queue[string]]::new()
    $script:PctkSmokeChoiceQueue.Enqueue('8')
    $script:PctkSmokeChoiceQueue.Enqueue('X')
    try {
        function Read-PctkMenuChoice { param($Rows, $RenderHeader) return $script:PctkSmokeChoiceQueue.Dequeue() }
        function Read-Host  { param([string]$Prompt) return '' }
        function Write-Host { }
        function Write-PctkErr  { }
        function Write-PctkHint { }
        function Write-PctkWork { }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
        function Invoke-ClientReport { param($MachineProfile) throw 'BOOM simulado del handler (#52)' }

        [string] $salida = Show-MainMenu -MachineProfile ([PSCustomObject]@{ Dummy = $true })

        if ($salida -ne 'X') { throw ('el loop no llego a la salida limpia; devolvio "{0}"' -f $salida) }
        if ($script:PctkSmokeChoiceQueue.Count -ne 0) {
            throw ('el loop no siguio despues del crash: quedaron {0} opciones sin consumir' -f
                   $script:PctkSmokeChoiceQueue.Count)
        }
    }
    finally {
        Remove-Variable -Name 'PctkSmokeChoiceQueue' -Scope Script -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Apps' '#52: Invoke-ActionApps completo con el job REAL (handler, no la funcion pura)' {
    # POR QUE ESTE TEST: el smoke probaba Get-InstalledWin32Apps/UwpApps DIRECTO, que
    # es justo el camino que NO corre en produccion: el handler las manda a un
    # background job (lección del #24, CLAUDE.md "Testear el HANDLER, no solo la
    # funcion pura"). Este corre el job de verdad y el handler entero.
    $ErrorActionPreference = 'Stop'   # espejar main.ps1; el smoke corre en Continue
    Set-StrictMode -Version Latest

    function Read-Host { param([string]$Prompt) return 'V' }   # 'V' = volver; NO desinstala nada
    function Write-Host { }
    function Write-PctkWork { }
    function Write-PctkHint { }
    function Write-PctkWarn { }
    function Write-PctkLine { }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }

    # No debe tirar. Si el job muere o el formateo revienta, explota aca.
    Invoke-ActionApps -MachineProfile ([PSCustomObject]@{ Dummy = $true })
}

# ─── #154 (+ #132): ¿apto Win11, con parches, ESU? + CPPC en Ryzen ────────────
# Funcion pura (la matriz del contrato), handler del relevo (Get-MachineProfile con
# TODO el borde sombreado), handler del [8] con snapshot nuevo y viejo, el job real
# de telemetria (T-N1: el lector tiene que estar al alcance del job) y un guard de
# solo lectura por AST. Regla dura: sin admin = 'sin acceso', NUNCA false.
$script:W11Today = [datetime]::new(2026, 12, 9)
function New-W11Facts {
    param([hashtable] $Over = @{})
    $f = [ordered]@{
        ProductName = 'Windows 10 Pro'; EditionId = 'Professional'; DisplayVersion = '22H2'; Build = 19045; Ubr = 6456
        WindowsVersion = 'Windows 10'; Elevated = $true; FirmwareType = 'UEFI'; SecureBoot = 'si'; SecureBootSource = 'registro'
        TpmPresent = 'si'; TpmEnabled = 'si'; TpmActivated = 'si'; TpmSpecVersion = '2.0, 0, 1.59'
        RamGb = 8.0; SystemDiskGb = 238.47; CpuName = 'Intel(R) Core(TM) i5-8250U CPU @ 1.60GHz'
        PxHlpa64 = 'no está'; AmdProcessorPackage = 'no aplica'
    }
    foreach ($k in @($Over.Keys)) { $f[$k] = $Over[$k] }
    return [PSCustomObject] $f
}
function Get-W11Verdict { param([hashtable] $Over = @{}) return (Get-Win11ReadinessVerdict -Facts (New-W11Facts $Over) -Today $script:W11Today) }
function Get-W11Alert { param([object] $Verdict, [string] $Id) return @(@($Verdict.Alertas) | Where-Object { [string] $_.Id -eq $Id }) }
$script:W11Home24H2 = @{ ProductName = 'Windows 10 Home'; EditionId = 'Core'; DisplayVersion = '24H2'; Build = 26100; WindowsVersion = 'Windows 11' }
$script:W11RyzenHome25H2 = @{ ProductName = 'Windows 10 Home'; EditionId = 'Core'; DisplayVersion = '25H2'; Build = 26200; WindowsVersion = 'Windows 11'; CpuName = 'AMD Ryzen 7 5800H with Radeon Graphics' }

Test-SmokeFunction 'Win11Readiness' 'veredicto: apto; apto con BIOS por TPM apagado, TPM no visible (fTPM/PTT) y Secure Boot apagado con UEFI' {
    $v = Get-W11Verdict
    if ([string] $v.Veredicto -ne 'apto') { throw ('base: esperaba apto; got {0} ({1})' -f $v.Veredicto, $v.Motivo) }
    foreach ($case in @(
            @{ Over = @{ TpmEnabled = 'no' }; Pat = 'TPM' },
            @{ Over = @{ TpmActivated = 'no' }; Pat = 'TPM' },
            @{ Over = @{ TpmPresent = 'no'; TpmEnabled = 'no'; TpmActivated = 'no'; TpmSpecVersion = '' }; Pat = 'fTPM' },
            @{ Over = @{ SecureBoot = 'no' }; Pat = 'Secure Boot' })) {
        $v = Get-W11Verdict $case.Over
        if ([string] $v.Veredicto -ne 'apto con BIOS') { throw ('{0}: esperaba apto con BIOS; got {1} ({2})' -f (@($case.Over.Keys) -join ','), $v.Veredicto, $v.Motivo) }
        if ([string] $v.Motivo -notmatch $case.Pat) { throw ('apto con BIOS sin decir que activar ({0}): {1}' -f $case.Pat, $v.Motivo) }
    }
}

Test-SmokeFunction 'Win11Readiness' 'veredicto: no apto por Legacy, RAM, disco, TPM 1.2 y CPU vieja (con motivo); CPU dudosa da "no se pudo determinar", nunca "no apto"' {
    foreach ($case in @(
            @{ Over = @{ FirmwareType = 'Legacy'; SecureBoot = 'no' }; Pat = 'Legacy' },
            @{ Over = @{ RamGb = 2.0 }; Pat = 'RAM' },
            @{ Over = @{ SystemDiskGb = 29.12 }; Pat = 'disco' },
            @{ Over = @{ TpmSpecVersion = '1.2, 2, 3' }; Pat = 'TPM 1\.2' },
            @{ Over = @{ CpuName = 'Intel(R) Core(TM) i5-4590 CPU @ 3.30GHz' }; Pat = 'CPU.*heurística' })) {
        $v = Get-W11Verdict $case.Over
        if ([string] $v.Veredicto -ne 'no apto') { throw ('{0}: esperaba no apto; got {1} ({2})' -f (@($case.Over.Keys) -join ','), $v.Veredicto, $v.Motivo) }
        if ([string] $v.Motivo -notmatch $case.Pat) { throw ('no apto sin el motivo "{0}": {1}' -f $case.Pat, $v.Motivo) }
    }
    $v = Get-W11Verdict @{ CpuName = 'Intel(R) Core(TM) i5-7200U CPU @ 2.50GHz' }
    if ([string] $v.Veredicto -ne 'no se pudo determinar' -or [string] $v.Motivo -notmatch 'CPU') { throw ('CPU dudosa (7.a gen): esperaba "no se pudo determinar" por CPU; got {0} ({1})' -f $v.Veredicto, $v.Motivo) }
}

Test-SmokeFunction 'Win11Readiness' 'heuristica de CPU: Intel 8.a gen+ y Ryzen 2000+ ok; viejas no; dudosas verificar (la lista de MS no se hardcodea)' {
    $want = [ordered]@{
        'Intel(R) Core(TM) i7-8550U CPU @ 1.80GHz'          = 'ok'
        'Intel(R) Core(TM) i5-1035G1 CPU @ 1.00GHz'         = 'ok'
        'Intel(R) Core(TM) i5-10400F CPU @ 2.90GHz'         = 'ok'
        '11th Gen Intel(R) Core(TM) i5-1135G7 @ 2.40GHz'    = 'ok'
        '12th Gen Intel(R) Core(TM) i5-12400F'              = 'ok'
        'Intel(R) Core(TM) Ultra 7 155H'                    = 'ok'
        'Intel(R) Core(TM) 7 150U'                          = 'ok'
        'AMD Ryzen 5 3500U with Radeon Vega Mobile Gfx'     = 'ok'
        'AMD Ryzen 7 5800H with Radeon Graphics'            = 'ok'
        'AMD Ryzen 3 2200G with Radeon Vega Graphics'       = 'ok'
        'AMD Ryzen 5 PRO 4650G with Radeon Graphics'        = 'ok'
        'AMD Ryzen Threadripper 2950X 16-Core Processor'    = 'ok'
        'AMD Ryzen AI 9 HX 370 w/ Radeon 890M'              = 'ok'
        'AMD Ryzen 5 1600 Six-Core Processor'               = 'no'
        'Intel(R) Core(TM) i5-4590 CPU @ 3.30GHz'           = 'no'
        'Intel(R) Core(TM) i3-2120 CPU @ 3.30GHz'           = 'no'
        'Intel(R) Core(TM) i5 CPU       M 520  @ 2.40GHz'   = 'no'
        'Intel(R) Core(TM)2 Duo CPU     E7500  @ 2.93GHz'   = 'no'
        'AMD FX(tm)-8350 Eight-Core Processor'              = 'no'
        'AMD A6-9225 RADEON R4, 5 COMPUTE CORES 2C+3G'      = 'no'
        'Intel(R) Core(TM) i5-7200U CPU @ 2.50GHz'          = 'verificar'
        'Intel(R) Celeron(R) N4020 CPU @ 1.10GHz'           = 'verificar'
        'Intel(R) Pentium(R) Gold G5400 CPU @ 3.70GHz'      = 'verificar'
        'AMD Athlon Silver 3050U with Radeon Graphics'      = 'verificar'
        'Snapdragon (TM) 7c @ 2.40 GHz'                     = 'verificar'
    }
    foreach ($name in @($want.Keys)) {
        $h = Get-Win11CpuHeuristic -CpuName $name
        if ([string] $h.Estado -ne [string] $want[$name]) { throw ('{0}: esperaba {1}; got {2} ({3})' -f $name, $want[$name], $h.Estado, $h.Detalle) }
    }
}

Test-SmokeFunction 'Win11Readiness' 'veredicto sin admin: TPM "sin acceso" da "no se pudo determinar" (que falto), nunca "no apto" ni false' {
    $v = Get-W11Verdict @{ Elevated = $false; TpmPresent = 'sin acceso'; TpmEnabled = 'sin acceso'; TpmActivated = 'sin acceso'; TpmSpecVersion = 'sin acceso' }
    if ([string] $v.Veredicto -ne 'no se pudo determinar') { throw ('esperaba "no se pudo determinar"; got {0} ({1})' -f $v.Veredicto, $v.Motivo) }
    if ([string] $v.Motivo -notmatch 'TPM' -or [string] $v.Motivo -notmatch 'sin acceso') { throw ('el motivo no dice que falto el TPM por permisos: {0}' -f $v.Motivo) }
    [object[]] $tpm = @(@($v.Items) | Where-Object { [string] $_.Id -eq 'TPM' })
    if ($tpm.Count -ne 1 -or [string] $tpm[0].Estado -ne 'sin acceso') { throw ('item TPM: esperaba Estado "sin acceso"; got {0}' -f (@($tpm | ForEach-Object { $_.Estado }) -join ',')) }
}

Test-SmokeFunction 'Win11Readiness' 'parches: 24H2 Home -> 26H2; 24H2 Enterprise sin alerta; Win10 22H2 -> ESU; Win10 21H2 -> sin ESU; LTSC sin alerta' {
    $v = Get-W11Verdict $script:W11Home24H2
    [object[]] $a = @(Get-W11Alert $v '24H2')
    if ($a.Count -ne 1) { throw ('24H2 Home: esperaba 1 alerta 24H2; got {0}' -f $a.Count) }
    if ([string] $a[0].Texto -notmatch '24H2 sin parches desde el 13-10-2026: pasar a 26H2 \(enablement package, un reinicio\)') { throw ('texto 24H2: {0}' -f $a[0].Texto) }
    if ([string] $a[0].Cliente -notmatch '26H2' -or [string] $a[0].Cliente -match 'enablement') { throw ('texto 24H2 al cliente (sin jerga): {0}' -f $a[0].Cliente) }
    $ent = @{} + $script:W11Home24H2; $ent['EditionId'] = 'Enterprise'; $ent['ProductName'] = 'Windows 10 Enterprise'
    if (@(Get-W11Alert (Get-W11Verdict $ent) '24H2').Count -ne 0) { throw '24H2 Enterprise sigue con parches hasta 2027: no debe alertar' }
    $a = @(Get-W11Alert (Get-W11Verdict) 'ESU')
    if ($a.Count -ne 1 -or [string] $a[0].Texto -notmatch 'ESU de consumidor hasta el 12-10-2027; la inscripción no se puede leer desde PCTk: verificar en Configuración > Windows Update') { throw ('Win10 22H2 ESU: {0}' -f (@($a | ForEach-Object { $_.Texto }) -join ' | ')) }
    $a = @(Get-W11Alert (Get-W11Verdict @{ Build = 19044; DisplayVersion = '21H2' }) 'SinEsu')
    if ($a.Count -ne 1 -or [string] $a[0].Texto -notmatch 'sin ESU posible') { throw ('Win10 21H2: {0}' -f (@($a | ForEach-Object { $_.Texto }) -join ' | ')) }
    $ltsc = Get-W11Verdict @{ Build = 19044; DisplayVersion = '21H2'; EditionId = 'EnterpriseS'; ProductName = 'Windows 10 Enterprise LTSC 2021' }
    if (@($ltsc.Alertas | Where-Object { [string] $_.Id -in @('ESU', 'SinEsu') }).Count -ne 0) { throw 'LTSC tiene ciclo propio: "sin ESU posible" seria falso' }
}

Test-SmokeFunction 'Win11Readiness' 'PxHlpa64: 3.1.16 -> alerta VBS/HVCI (solo operador); 3.1.17 y ausente -> nada' {
    [object[]] $a = @(Get-W11Alert (Get-W11Verdict @{ PxHlpa64 = '3.1.16.0' }) 'PxHlpa64')
    if ($a.Count -ne 1) { throw ('3.1.16: esperaba 1 alerta; got {0}' -f $a.Count) }
    if ([string] $a[0].Texto -notmatch 'con VBS/HVCI no arranca: actualizar antes de pasar de versión o prender HVCI') { throw ('texto PxHlpa64: {0}' -f $a[0].Texto) }
    if (-not [string]::IsNullOrEmpty([string] $a[0].Cliente)) { throw 'PxHlpa64 es jerga de operador: no va al papel' }
    if (@(Get-W11Alert (Get-W11Verdict @{ PxHlpa64 = '3.1.17.0' }) 'PxHlpa64').Count -ne 0) { throw '3.1.17 no esta afectado: no debe alertar' }
    if (@(Get-W11Alert (Get-W11Verdict) 'PxHlpa64').Count -ne 0) { throw 'sin el driver no hay alerta' }
}

Test-SmokeFunction 'Win11Readiness' 'CPPC (#132): Ryzen+Win11 sin paquete o < 7.0.3.5 -> verificar; 8.x nada; Intel no aplica; nunca al papel' {
    foreach ($pkg in @('no está', '7.0.3.4')) {
        $o = @{} + $script:W11RyzenHome25H2; $o['AmdProcessorPackage'] = $pkg
        $v = Get-W11Verdict $o
        [object[]] $a = @(Get-W11Alert $v 'Cppc')
        if ($a.Count -ne 1 -or [string] $a[0].Nivel -ne 'verificar') { throw ('Ryzen con paquete "{0}": esperaba 1 alerta verificar; got {1}' -f $pkg, $a.Count) }
        if ([string] $a[0].Texto -notmatch 'instalar el chipset driver de AMD') { throw ('texto CPPC: {0}' -f $a[0].Texto) }
        if (-not [string]::IsNullOrEmpty([string] $a[0].Cliente)) { throw 'CPPC es jerga de operador: no va al papel' }
        if ([string] $v.Cppc -ne $pkg) { throw ('Cppc: esperaba "{0}"; got "{1}"' -f $pkg, $v.Cppc) }
        foreach ($r in @(Get-Win11ReadinessClientRows -Verdict $v)) { if ([string] $r.Value -match 'AMD|chipset|CPPC|Processor') { throw ('el papel menciona CPPC: {0}' -f $r.Value) } }
    }
    $o = @{} + $script:W11RyzenHome25H2; $o['AmdProcessorPackage'] = '8.0.0.13'
    $v = Get-W11Verdict $o
    if (@(Get-W11Alert $v 'Cppc').Count -ne 0 -or [string] $v.Cppc -ne '8.0.0.13') { throw ('8.0.0.13 no debe alertar e informa la version; got Cppc={0}' -f $v.Cppc) }
    $o = @{} + $script:W11RyzenHome25H2; $o['CpuName'] = '12th Gen Intel(R) Core(TM) i5-12400F'; $o['AmdProcessorPackage'] = 'no está'
    $v = Get-W11Verdict $o
    if ([string] $v.Cppc -ne 'no aplica' -or @(Get-W11Alert $v 'Cppc').Count -ne 0) { throw ('Intel: CPPC no aplica; got {0}' -f $v.Cppc) }
}

# ── handler del relevo: Get-MachineProfile con TODO el borde sombreado ──
$script:W11OsWin10       = @{ ProductName = 'Windows 10 Pro';  EditionID = 'Professional'; DisplayVersion = '22H2'; CurrentBuild = '19045'; UBR = 6456 }
$script:W11OsWin11Home24 = @{ ProductName = 'Windows 10 Home'; EditionID = 'Core';         DisplayVersion = '24H2'; CurrentBuild = '26100'; UBR = 4061 }
$script:W11OsWin11Home25 = @{ ProductName = 'Windows 10 Home'; EditionID = 'Core';         DisplayVersion = '25H2'; CurrentBuild = '26200'; UBR = 7019 }
$script:W11TpmOk = [PSCustomObject]@{ IsEnabled_InitialValue = $true; IsActivated_InitialValue = $true; IsOwned_InitialValue = $true; SpecVersion = '2.0, 0, 1.59' }
function Invoke-W11ProfileHarness {
    param(
        [hashtable] $Os,
        [string] $Cpu = 'Intel(R) Core(TM) i5-8250U CPU @ 1.60GHz',
        [string] $Firmware = 'UEFI',
        [bool] $Elevated = $true,
        [int] $SecureBoot = 1,
        [object] $Tpm = $script:W11TpmOk,
        [object[]] $AmdPackages = @(),
        [string] $PxVersion = ''
    )
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:W11H = @{
        Os = $Os; Fw = $Firmware; Elevated = $Elevated; Sb = $SecureBoot; Amd = $AmdPackages; Px = $PxVersion
        TpmQueried = 0; AmdQueried = 0; ConfirmCalled = 0
        Cim = @{
            'Win32_ComputerSystem' = [PSCustomObject]@{ Manufacturer = 'LENOVO'; Model = '82K2'; TotalPhysicalMemory = [long](15.4GB); PCSystemType = 2; SystemSKUNumber = ''; SystemFamily = 'IdeaPad Gaming 3 15ACH6' }
            'Win32_BIOS'           = [PSCustomObject]@{ SerialNumber = 'PF2ABCDE'; Manufacturer = 'LENOVO'; SMBIOSBIOSVersion = 'H3CN32WW'; Version = 'LENOVO - 1' }
            'Win32_Processor'      = [PSCustomObject]@{ Name = $Cpu; NumberOfCores = 8; NumberOfLogicalProcessors = 16 }
            'Win32_PhysicalMemory' = @(
                [PSCustomObject]@{ Capacity = [long](8GB); Speed = 3200; ConfiguredClockSpeed = 3200; BankLabel = 'BANK 0'; DeviceLocator = 'DIMM 0' }
                [PSCustomObject]@{ Capacity = [long](8GB); Speed = 3200; ConfiguredClockSpeed = 3200; BankLabel = 'BANK 1'; DeviceLocator = 'DIMM 1' }
            )
            'Win32_LogicalDisk'    = [PSCustomObject]@{ DeviceID = 'C:'; Size = [long](476GB) }
            'Win32_Tpm'            = $Tpm
        }
    }
    function Get-CimInstance {
        param([string] $ClassName, [string] $Namespace, [string] $Filter, $OperationTimeoutSec, $ErrorAction)
        if ($ClassName -eq 'Win32_Tpm') { $script:W11H['TpmQueried'] = [int] $script:W11H['TpmQueried'] + 1 }
        if (-not $script:W11H.Cim.ContainsKey($ClassName)) { throw ('fixture faltante: {0}' -f $ClassName) }
        return $script:W11H.Cim[$ClassName]
    }
    function Get-ItemProperty {
        param($Path, $Name, $ErrorAction)
        [string] $p = [string] $Path
        if ($p -like '*\Windows NT\CurrentVersion') { return [PSCustomObject] $script:W11H.Os }
        if ($p -like '*\SecureBoot\State') { return [PSCustomObject]@{ UEFISecureBootEnabled = [int] $script:W11H.Sb } }
        return $null
    }
    function Get-PctkFirmwareType { return [string] $script:W11H.Fw }
    function Test-WindowsReadinessElevated { return [bool] $script:W11H.Elevated }
    function Confirm-SecureBootUEFI {
        [CmdletBinding()] param()
        $script:W11H['ConfirmCalled'] = [int] $script:W11H['ConfirmCalled'] + 1
        return ([int] $script:W11H.Sb -eq 1)
    }
    function Get-ProvisioningPackage {
        [CmdletBinding()] param([switch] $AllInstalledPackages)
        $script:W11H['AmdQueried'] = [int] $script:W11H['AmdQueried'] + 1
        foreach ($p in @($script:W11H.Amd)) { $p }
    }
    function Get-Item {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath)
        [string] $p = $Path
        if ($PSBoundParameters.ContainsKey('LiteralPath')) { $p = $LiteralPath }
        if ($p -match 'PxHlpa64\.sys$') {
            if ([string]::IsNullOrEmpty([string] $script:W11H.Px)) { throw [System.Management.Automation.ItemNotFoundException]::new('no existe PxHlpa64.sys') }
            [int[]] $pv = @(([string] $script:W11H.Px).Split('.') | ForEach-Object { [int] $_ })
            return [PSCustomObject]@{ FullName = $p; VersionInfo = [PSCustomObject]@{ FileMajorPart = $pv[0]; FileMinorPart = $pv[1]; FileBuildPart = $pv[2]; FilePrivatePart = $pv[3]; FileVersion = [string] $script:W11H.Px } }
        }
        return (Microsoft.PowerShell.Management\Get-Item @PSBoundParameters)
    }
    return (Get-MachineProfile)
}

Test-SmokeFunction 'Win11Readiness' 'handler del relevo: Get-MachineProfile (borde sombreado, StrictMode) -> Win10 22H2 apto + ESU en Advisories y en el banner' {
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin10
    if ($null -eq $mp.PSObject.Properties['Win11Readiness'] -or $null -eq $mp.Win11Readiness) { throw 'el perfil no expone Win11Readiness' }
    $w = $mp.Win11Readiness
    if ([string] $w.Veredicto -ne 'apto') { throw ('esperaba apto; got {0} ({1})' -f $w.Veredicto, $w.Motivo) }
    if ([string] $w.Facts.SecureBootSource -ne 'Confirm-SecureBootUEFI') { throw ('con admin el Secure Boot se confirma con Confirm-SecureBootUEFI; got {0}' -f $w.Facts.SecureBootSource) }
    if ([double] $w.Facts.RamGb -ne 16) { throw ('la RAM sale de los modulos instalados (16 GB); got {0}' -f $w.Facts.RamGb) }
    [string[]] $adv = @($mp.Advisories)
    foreach ($pat in @('^Win11: apto$', 'ESU de consumidor .*12-10-2027')) {
        if (@($adv | Where-Object { $_ -match $pat }).Count -ne 1) { throw ('Advisories sin "{0}": {1}' -f $pat, ($adv -join ' | ')) }
    }
    $script:W11Warns = [System.Collections.Generic.List[string]]::new()
    function Write-PctkMachineBanner { param([object[]] $Rows, [string] $Tier, [string] $VmLine = '') }
    function Write-PctkWarn { param([string] $Message) $script:W11Warns.Add($Message) }
    function Get-PctkBannerCim { return [PSCustomObject]@{ Os = $null; Cpu = $null } }
    function Get-ServiceState { return $null }
    Show-MachineBanner -MachineProfile $mp
    if (@($script:W11Warns | Where-Object { $_ -match '\[HW\] Win11: apto' }).Count -ne 1) { throw ('el banner no muestra el veredicto: {0}' -f ($script:W11Warns -join ' | ')) }
}

Test-SmokeFunction 'Win11Readiness' 'handler del relevo SIN admin: TPM "sin acceso" (nunca false), no consulta Win32_Tpm ni Confirm-SecureBootUEFI, veredicto "no se pudo determinar"' {
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin10 -Elevated $false
    $f = $mp.Win11Readiness.Facts
    foreach ($k in @('TpmPresent', 'TpmEnabled', 'TpmActivated', 'TpmSpecVersion')) {
        [object] $val = $f.PSObject.Properties[$k].Value
        if ($val -isnot [string] -or $val -ne 'sin acceso') { throw ('sin admin {0} tiene que ser "sin acceso" (nunca false/no); got "{1}"' -f $k, $val) }
    }
    if ([int] $script:W11H['TpmQueried'] -ne 0) { throw 'sin admin se consulto Win32_Tpm (tarda ~5 s en negar): tiene que quedar "sin acceso" sin preguntar' }
    if ([int] $script:W11H['ConfirmCalled'] -ne 0) { throw 'sin admin se llamo Confirm-SecureBootUEFI' }
    if ([string] $f.SecureBoot -ne 'si' -or [string] $f.SecureBootSource -ne 'registro') { throw ('Secure Boot sin admin sale del registro; got {0}/{1}' -f $f.SecureBoot, $f.SecureBootSource) }
    $w = $mp.Win11Readiness
    if ([string] $w.Veredicto -ne 'no se pudo determinar') { throw ('esperaba "no se pudo determinar"; got {0} ({1})' -f $w.Veredicto, $w.Motivo) }
    [object[]] $tpm = @(@($w.Items) | Where-Object { [string] $_.Id -eq 'TPM' })
    if ($tpm.Count -ne 1 -or [string] $tpm[0].Estado -ne 'sin acceso') { throw 'item TPM sin admin: esperaba Estado "sin acceso"' }
    if (@(@($mp.Advisories) | Where-Object { $_ -match '^Win11: no se pudo determinar' -and $_ -match 'TPM' }).Count -ne 1) { throw ('Advisories: {0}' -f (@($mp.Advisories) -join ' | ')) }
}

Test-SmokeFunction 'Win11Readiness' 'handler del relevo: Legacy -> no apto; Win11 24H2 Home -> alerta 26H2 y PxHlpa64 3.1.16 -> alerta, sin linea "Win11:"' {
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin10 -Firmware 'Legacy' -SecureBoot 0
    if ([string] $mp.Win11Readiness.Veredicto -ne 'no apto' -or [string] $mp.Win11Readiness.Motivo -notmatch 'Legacy') { throw ('Legacy: {0} ({1})' -f $mp.Win11Readiness.Veredicto, $mp.Win11Readiness.Motivo) }
    if (@(@($mp.Advisories) | Where-Object { $_ -match '^Win11: no apto' }).Count -ne 1) { throw ('Advisories Legacy: {0}' -f (@($mp.Advisories) -join ' | ')) }
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin11Home24 -PxVersion '3.1.16.0'
    [string[]] $adv = @($mp.Advisories)
    foreach ($pat in @('24H2 sin parches desde el 13-10-2026: pasar a 26H2 \(enablement package, un reinicio\)', 'PxHlpa64\.sys 3\.1\.16\.0: con VBS/HVCI no arranca')) {
        if (@($adv | Where-Object { $_ -match $pat }).Count -ne 1) { throw ('Advisories sin "{0}": {1}' -f $pat, ($adv -join ' | ')) }
    }
    if (@($adv | Where-Object { $_ -match '^Win11:' }).Count -ne 0) { throw 'ya esta en Win11: el veredicto de migracion no va al banner' }
}

Test-SmokeFunction 'Win11Readiness' 'handler del relevo (#132): Ryzen+Win11 sin AMD.Power.Processor.Settings o < 7.0.3.5 -> verificar; 8.0.0.13 -> nada; Intel -> no aplica sin consultar' {
    [string] $ryzen = 'AMD Ryzen 7 5800H with Radeon Graphics'
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin11Home25 -Cpu $ryzen -AmdPackages @()
    if ([string] $mp.Win11Readiness.Facts.AmdProcessorPackage -ne 'no está') { throw ('sin paquete: esperaba "no está"; got {0}' -f $mp.Win11Readiness.Facts.AmdProcessorPackage) }
    if (@(@($mp.Advisories) | Where-Object { $_ -match 'instalar el chipset driver de AMD' }).Count -ne 1) { throw ('sin paquete no avisa: {0}' -f (@($mp.Advisories) -join ' | ')) }
    $otro = [PSCustomObject]@{ PackageName = 'Otro.Paquete'; Version = '1.0.0.0'; IsInstalled = $true }
    $amd  = [PSCustomObject]@{ PackageName = 'AMD.Power.Processor.Settings'; Version = '8.0.0.13'; IsInstalled = $false }
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin11Home25 -Cpu $ryzen -AmdPackages @($otro, $amd)
    if ([string] $mp.Win11Readiness.Facts.AmdProcessorPackage -ne '8.0.0.13') { throw ('esperaba 8.0.0.13; got {0}' -f $mp.Win11Readiness.Facts.AmdProcessorPackage) }
    if (@(@($mp.Advisories) | Where-Object { $_ -match 'chipset' }).Count -ne 0) { throw '8.0.0.13 no debe avisar' }
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin11Home25 -Cpu $ryzen -AmdPackages @([PSCustomObject]@{ PackageName = 'AMD.Power.Processor.Settings'; Version = '7.0.3.4' })
    if (@(@($mp.Advisories) | Where-Object { $_ -match 'instalar el chipset driver de AMD' }).Count -ne 1) { throw '7.0.3.4 (< 7.0.3.5) tiene que avisar' }
    $mp = Invoke-W11ProfileHarness -Os $script:W11OsWin11Home25 -Cpu '12th Gen Intel(R) Core(TM) i5-12400F' -AmdPackages @($amd)
    if ([string] $mp.Win11Readiness.Facts.AmdProcessorPackage -ne 'no aplica') { throw ('Intel: esperaba "no aplica"; got {0}' -f $mp.Win11Readiness.Facts.AmdProcessorPackage) }
    if ([int] $script:W11H['AmdQueried'] -ne 0) { throw 'Intel: no se consulta Get-ProvisioningPackage (cuesta ~3 s)' }
}

# ── handler del [8] (Invoke-ClientReport, no el renderer) ──
$script:W11SnapWin11Json = @'
{
  "Phase": "Post",
  "ComputerName": "PC-W11",
  "CPU": { "Name": "AMD Ryzen 5 3500U with Radeon Vega Mobile Gfx", "Cores": 4, "Threads": 8 },
  "RamTotalGb": 7.9,
  "Windows": {
    "ProductName": "Windows 10 Home", "EditionId": "Core", "DisplayVersion": "24H2", "Build": 26100, "Ubr": 4061,
    "WindowsVersion": "Windows 11", "Elevated": true, "FirmwareType": "UEFI", "SecureBoot": "si", "SecureBootSource": "Confirm-SecureBootUEFI",
    "TpmPresent": "si", "TpmEnabled": "si", "TpmActivated": "si", "TpmSpecVersion": "2.0, 0, 1.59",
    "RamGb": 8, "SystemDiskGb": 238.47, "CpuName": "AMD Ryzen 5 3500U with Radeon Vega Mobile Gfx",
    "PxHlpa64": "3.1.16.0", "AmdProcessorPackage": "no está"
  }
}
'@
$script:W11SnapWin10Json = @'
{
  "Phase": "Post",
  "ComputerName": "PC-W10",
  "CPU": { "Name": "Intel(R) Core(TM) i5-8250U CPU @ 1.60GHz", "Cores": 4, "Threads": 8 },
  "RamTotalGb": 7.9,
  "Windows": {
    "ProductName": "Windows 10 Pro", "EditionId": "Professional", "DisplayVersion": "22H2", "Build": 19045, "Ubr": 6456,
    "WindowsVersion": "Windows 10", "Elevated": true, "FirmwareType": "UEFI", "SecureBoot": "si", "SecureBootSource": "Confirm-SecureBootUEFI",
    "TpmPresent": "si", "TpmEnabled": "no", "TpmActivated": "no", "TpmSpecVersion": "2.0, 0, 1.38",
    "RamGb": 8, "SystemDiskGb": 238.47, "CpuName": "Intel(R) Core(TM) i5-8250U CPU @ 1.60GHz",
    "PxHlpa64": "no está", "AmdProcessorPackage": "no aplica"
  }
}
'@

Test-SmokeFunction 'Win11Readiness' 'handler [8]: snapshot con bloque Windows (Win11 24H2 Home) -> seccion Windows en llano, sin jerga de operador' {
    [string] $html = Invoke-Hd3ClientReportHarness -SnapshotJson $script:W11SnapWin11Json
    foreach ($want in @('sub-title">Windows<', 'Windows 11 Home, versión 24H2', 'dejó de recibir actualizaciones de seguridad el 13/10/2026', 'versión 26H2')) {
        if ($html -notmatch [regex]::Escape($want)) { throw ('falta "{0}" en el HTML del [8]' -f $want) }
    }
    foreach ($jerga in @('AMD.Power', 'chipset', 'CPPC', 'PxHlpa', 'enablement', 'HVCI', 'heurística')) {
        if ($html -match [regex]::Escape($jerga)) { throw ('jerga de operador en el papel del cliente: {0}' -f $jerga) }
    }
}

Test-SmokeFunction 'Win11Readiness' 'handler [8]: Win10 22H2 apto con BIOS -> texto de BIOS + ESU al cliente' {
    [string] $html = Invoke-Hd3ClientReportHarness -SnapshotJson $script:W11SnapWin10Json
    foreach ($want in @('Windows 10 Pro, versión 22H2', 'después de activar opciones de seguridad', '12/10/2027', 'Configuración &gt; Windows Update')) {
        if ($html -notmatch [regex]::Escape($want)) { throw ('falta "{0}" en el HTML del [8]' -f $want) }
    }
}

Test-SmokeFunction 'Win11Readiness' 'handler [8]: snapshot VIEJO sin bloque Windows no rompe (StrictMode) y no dibuja la seccion' {
    [string] $html = Invoke-Hd3ClientReportHarness -SnapshotJson $script:Hd3OldSnapJson
    if ($html -notmatch 'Tu equipo') { throw 'el [8] no dibujo la ficha con el snapshot viejo' }
    if ($html -match 'sub-title">Windows<') { throw 'snapshot sin bloque Windows: la seccion no se dibuja' }
}

Test-SmokeFunction 'Win11Readiness' 'job real de telemetria (solo Telemetry.ps1): el snapshot trae el bloque Windows con estados validos (T-N1)' {
    [object] $snap = (Get-Hd3JobSnapshotJson) | ConvertFrom-Json
    if ($null -eq $snap.PSObject.Properties['Windows'] -or $null -eq $snap.Windows) { throw 'el snapshot del job no trae Windows: el lector no esta al alcance del job (T-N1)' }
    $w = $snap.Windows
    if ([int] $w.Build -le 0) { throw 'Windows.Build vacio en el job' }
    [string[]] $estados = @('si', 'no', 'sin acceso', 'no determinado')
    foreach ($k in @('TpmPresent', 'TpmEnabled', 'TpmActivated', 'SecureBoot')) {
        [object] $val = $w.PSObject.Properties[$k].Value
        if ($val -isnot [string] -or $estados -notcontains $val) { throw ('Windows.{0} fuera del vocabulario: "{1}"' -f $k, $val) }
    }
    if (-not [bool] $w.Elevated -and [string] $w.TpmPresent -ne 'sin acceso') { throw ('sin admin el TPM es "sin acceso"; got {0}' -f $w.TpmPresent) }
}

Test-SmokeFunction 'Win11Readiness' 'guard: lector y evaluacion de #154 sin cmdlets que escriban (AST, barre core\ y modules\)' {
    [string] $root = Split-Path -Parent $PSScriptRoot
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [int] $nFn = 0
    foreach ($dir in @('core', 'modules')) {
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $root $dir) -Filter '*.ps1' -File)) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $null, [ref] $null)
            foreach ($fn in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -match 'Win11|WindowsReadiness' }, $true))) {
                $nFn++
                foreach ($c in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                    [string] $cn = [string] $c.GetCommandName()
                    if ($cn -match '^(Set|New|Remove|Clear|Enable|Disable|Install|Uninstall|Add|Initialize|Register|Unregister|Rename|Move|Copy|Start|Stop|Restart|Update|Out|Export)-' -or $cn -eq 'Invoke-CimMethod') {
                        $hits.Add(('{0}:{1} {2} -> {3}' -f $file.Name, $c.Extent.StartLineNumber, $fn.Name, $cn))
                    }
                }
            }
        }
    }
    if ($nFn -lt 10) { throw ('el guard encontro {0} funciones de #154: se vacio (se mudo el codigo?)' -f $nFn) }
    if ($hits.Count -gt 0) { throw ('cmdlets que escriben en el lector/evaluacion: {0}' -f ($hits -join '; ')) }
}

# ─── #155: HVCI que Windows vuelve a prender: quien la prendio, sin inventar ────
# No hay fuente primaria que diga que significa cada valor de WasEnabledBy, asi que
# la tabla de produccion esta VACIA. Los casos "Windows"/"usuario" se prueban con
# una tabla SINTETICA (901/902, valores que no existen) para ejercitar el cableado.
function New-Hvci155DeniedException {
    # Mensaje en ingles a proposito: el clasificador no puede depender del idioma.
    return [System.Security.SecurityException]::new('Requested registry access is not allowed.')
}
function Invoke-Hvci155Reader {
    # Corre el lector REAL con Get-ItemProperty sombreado. -Values $null = sin la key.
    param([AllowNull()] [hashtable] $Values, [object] $Throw = $null)
    function Get-ItemProperty {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath, [string] $Name)
        if ($null -ne $Throw) { throw $Throw }
        if ($null -eq $Values) { throw [System.Management.Automation.ItemNotFoundException]::new('no existe') }
        return [PSCustomObject] $Values
    }
    return (Get-HvciRegistryFacts)
}
function Get-Hvci155Html {
    param([AllowNull()] [object] $Registry, [bool] $Running = $true)
    $snap = [ordered]@{
        Phase = 'Post'; ComputerName = 'PC-155'; CPU = @{ Name = 'AMD Ryzen 5 5600G'; Cores = 6; Threads = 12 }; RamTotalGb = 16
        DeviceGuard = @{ VbsConfigured = $true; VbsRunning = $true; HvciRunning = $Running; CredentialGuardRunning = $false }
    }
    if ($null -ne $Registry) { $snap['HvciRegistry'] = $Registry }
    return (Invoke-Hd3ClientReportHarness -SnapshotJson (([PSCustomObject] $snap) | ConvertTo-Json -Depth 5))
}
$script:Hvci155ClientText = 'Integridad de memoria (una protección de Windows) la activó una actualización de Windows; puede bajar el rendimiento en juegos.'

Test-SmokeFunction 'Hvci155' 'atribucion: sin fuente primaria la tabla esta vacia y todo valor da "origen no documentado" con el crudo' {
    if ((Get-HvciOriginTable).Count -ne 0) { throw 'la tabla de origenes tiene valores: cada uno necesita fuente primaria de Microsoft' }
    foreach ($val in @(0, 1, 2, 5, 'no está', 'sin acceso', 'no determinado')) {
        $a = Get-HvciOrigin -Facts ([PSCustomObject]@{ Enabled = 1; WasEnabledBy = $val; ChangedInBootCycle = 'no está' })
        if ([string] $a.Origen -ne 'origen no documentado') { throw ('WasEnabledBy={0}: origen inventado "{1}"' -f $val, $a.Origen) }
        if ([string] $a.Valor -ne [string] $val) { throw ('WasEnabledBy={0}: se perdio el valor crudo (got "{1}")' -f $val, $a.Valor) }
    }
    if ([string] (Get-HvciOrigin -Facts $null).Origen -ne 'origen no documentado') { throw 'sin datos: esperaba origen no documentado' }
}

Test-SmokeFunction 'Hvci155' 'atribucion: con una tabla (sintetica) distingue Windows de usuario' {
    function Get-HvciOriginTable { return @{ '901' = 'Windows'; '902' = 'usuario' } }
    foreach ($case in @(@(901, 'Windows'), @(902, 'usuario'), @(903, 'origen no documentado'))) {
        $a = Get-HvciOrigin -Facts ([PSCustomObject]@{ WasEnabledBy = $case[0] })
        if ([string] $a.Origen -ne $case[1]) { throw ('{0}: esperaba {1}; got {2}' -f $case[0], $case[1], $a.Origen) }
    }
}

Test-SmokeFunction 'Hvci155' 'lector: numero crudo; ausente = "no está"; acceso denegado = "sin acceso" (nunca 0 ni false)' {
    $r = Invoke-Hvci155Reader -Values @{ Enabled = 1; WasEnabledBy = 7; ChangedInBootCycle = 3 }
    if ($r.Enabled -ne 1 -or $r.WasEnabledBy -ne 7 -or $r.ChangedInBootCycle -ne 3) { throw ('crudos: {0}' -f ($r | ConvertTo-Json -Compress)) }
    $r = Invoke-Hvci155Reader -Values @{ Enabled = 0 }
    if (-not ($r.Enabled -is [int]) -or $r.Enabled -ne 0 -or $r.WasEnabledBy -ne 'no está' -or $r.ChangedInBootCycle -ne 'no está') { throw ('valores ausentes: {0}' -f ($r | ConvertTo-Json -Compress)) }
    $cases = @(
        @((Invoke-Hvci155Reader -Values $null), 'no está'),
        @((Invoke-Hvci155Reader -Values $null -Throw (New-Hvci155DeniedException)), 'sin acceso'),
        @((Invoke-Hvci155Reader -Values $null -Throw ([System.UnauthorizedAccessException]::new('denied'))), 'sin acceso'),
        @((Invoke-Hvci155Reader -Values $null -Throw ([System.IO.IOException]::new('otra cosa'))), 'no determinado'))
    foreach ($c in $cases) {
        foreach ($k in @('Enabled', 'WasEnabledBy', 'ChangedInBootCycle')) {
            [object] $v = $c[0].PSObject.Properties[$k].Value
            if ($v -isnot [string] -or $v -ne $c[1]) { throw ('{0}: esperaba "{1}"; got "{2}"' -f $k, $c[1], $v) }
        }
    }
}

Test-SmokeFunction 'Hvci155' 'Get-CoreIsolationStatus suma los crudos y la atribucion (registro y CIM sombreados)' {
    function Get-CimInstance {
        [CmdletBinding()] param([string] $Namespace, [string] $ClassName)
        if ($ClassName -eq 'Win32_DeviceGuard') { return [PSCustomObject]@{ VirtualizationBasedSecurityStatus = 2; SecurityServicesConfigured = @(2); SecurityServicesRunning = @(2) } }
        return [PSCustomObject]@{ HypervisorPresent = $true }
    }
    function Get-ItemProperty {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath)
        return [PSCustomObject]@{ Enabled = 1; WasEnabledBy = 7 }
    }
    $s = Get-CoreIsolationStatus
    if (-not $s.HvciRunning -or $s.HvciRegistryEnabled -ne 1) { throw 'cambio lo que ya devolvia' }
    if ($s.HvciRegistry.WasEnabledBy -ne 7 -or $s.HvciRegistry.ChangedInBootCycle -ne 'no está') { throw ('crudos: {0}' -f ($s.HvciRegistry | ConvertTo-Json -Compress)) }
    if ([string] $s.HvciOrigin.Origen -ne 'origen no documentado') { throw ('origen: {0}' -f $s.HvciOrigin.Origen) }
}

Test-SmokeFunction 'Hvci155' 'handler [8]: HVCI corriendo y atribuida a Windows -> renglon al cliente, sin jerga' {
    function Get-HvciOriginTable { return @{ '901' = 'Windows'; '902' = 'usuario' } }
    [string] $html = Get-Hvci155Html -Registry (Invoke-Hvci155Reader -Values @{ Enabled = 1; WasEnabledBy = 901 })
    if ($html -notmatch [regex]::Escape($script:Hvci155ClientText)) { throw 'falta el renglon de Integridad de memoria' }
    foreach ($jerga in @('HVCI', '\bVBS\b', 'WasEnabledBy')) { if ($html -match $jerga) { throw ('jerga en el papel: {0}' -f $jerga) } }
}

Test-SmokeFunction 'Hvci155' 'handler [8]: usuario, apagada o sin dato -> sin renglon' {
    function Get-HvciOriginTable { return @{ '901' = 'Windows'; '902' = 'usuario' } }
    foreach ($case in @(
            @{ N = 'usuario';    Reg = (Invoke-Hvci155Reader -Values @{ Enabled = 1; WasEnabledBy = 902 }); Run = $true },
            @{ N = 'apagada';    Reg = (Invoke-Hvci155Reader -Values @{ Enabled = 0; WasEnabledBy = 901 }); Run = $false },
            @{ N = 'sin acceso'; Reg = (Invoke-Hvci155Reader -Values $null -Throw (New-Hvci155DeniedException)); Run = $true })) {
        [string] $html = Get-Hvci155Html -Registry $case.Reg -Running $case.Run
        if ($html -match 'Integridad de memoria') { throw ('{0}: no se le dice nada al cliente' -f $case.N) }
    }
}

Test-SmokeFunction 'Hvci155' 'handler [8]: con la tabla REAL ningun valor llega al cliente; snapshot viejo sin los campos no rompe' {
    foreach ($val in @(0, 1, 2)) {
        [string] $html = Get-Hvci155Html -Registry (Invoke-Hvci155Reader -Values @{ Enabled = 1; WasEnabledBy = $val })
        if ($html -match 'Integridad de memoria') { throw ('WasEnabledBy={0}: origen no documentado no va al cliente' -f $val) }
    }
    [string] $html = Get-Hvci155Html -Registry $null
    if ($html -notmatch 'Tu equipo' -or $html -match 'Integridad de memoria') { throw 'snapshot sin HvciRegistry: ficha si, renglon no' }
    $html = Invoke-Hd3ClientReportHarness -SnapshotJson $script:Hd3OldSnapJson
    if ($html -notmatch 'Tu equipo' -or $html -match 'Integridad de memoria') { throw 'snapshot viejo: ficha si, renglon no' }
}

Test-SmokeFunction 'Hvci155' 'job real de telemetria (solo Telemetry.ps1): el snapshot trae HvciRegistry con estados validos' {
    [object] $snap = (Get-Hd3JobSnapshotJson) | ConvertFrom-Json
    if ($null -eq $snap.PSObject.Properties['HvciRegistry'] -or $null -eq $snap.HvciRegistry) { throw 'el snapshot del job no trae HvciRegistry' }
    foreach ($k in @('Enabled', 'WasEnabledBy', 'ChangedInBootCycle')) {
        $p = $snap.HvciRegistry.PSObject.Properties[$k]
        if ($null -eq $p -or $null -eq $p.Value) { throw ('falta HvciRegistry.{0}' -f $k) }
        if ($p.Value -is [bool]) { throw ('HvciRegistry.{0} es booleano' -f $k) }
        if ($p.Value -is [string] -and @('no está', 'sin acceso', 'no determinado') -notcontains $p.Value) { throw ('HvciRegistry.{0} fuera del vocabulario: "{1}"' -f $k, $p.Value) }
    }
}

Test-SmokeFunction 'Hvci155' 'guard: lector, atribucion y texto de #155 sin cmdlets que escriban (AST, barre core\ y modules\)' {
    [string] $root = Split-Path -Parent $PSScriptRoot
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    [int] $nFn = 0
    foreach ($dir in @('core', 'modules')) {
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $root $dir) -Filter '*.ps1' -File)) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $null, [ref] $null)
            foreach ($fn in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -match 'Hvci|CoreIsolationStatus' -and $n.Name -notmatch '^(Disable|Enable)-Hvci$' }, $true))) {
                $nFn++
                foreach ($c in @($fn.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                    [string] $cn = [string] $c.GetCommandName()
                    if ($cn -match '^(Set|New|Remove|Clear|Enable|Disable|Install|Uninstall|Add|Initialize|Register|Unregister|Rename|Move|Copy|Start|Stop|Restart|Update|Out|Export)-' -or $cn -eq 'Invoke-CimMethod') {
                        $hits.Add(('{0}:{1} {2} -> {3}' -f $file.Name, $c.Extent.StartLineNumber, $fn.Name, $cn))
                    }
                }
            }
        }
    }
    if ($nFn -lt 5) { throw ('el guard encontro {0} funciones de #155: se vacio (se mudo el codigo?)' -f $nFn) }
    if ($hits.Count -gt 0) { throw ('cmdlets que escriben: {0}' -f ($hits -join '; ')) }
}

# --- #52: hive privado para el listado Win32 (sin tocar el registro de la PC) ---
# Get-InstalledWin32Apps lee el registro por .NET desde #52, asi que ya no hay un
# Get-ItemProperty que shadowear para inyectar apps. En su lugar: adentro del PROCESO
# DEL JOB (y solo ahi) se carga un hive privado con RegLoadAppKey (archivo en %TEMP%)
# y se redirigen HKLM y HKCU a ese hive con RegOverridePredefKey. El job lo arma el
# Start-Win32AppsJob REAL; aca solo se le antepone ese preludio al scriptblock, asi
# que el cuerpo de Get-InstalledWin32Apps, Start-Job y Wait-ToolkitJobs corren reales.
# Cada app: @{ Root = 'HKLM'|'WOW'|'HKCU'; Key = '<subclave>'; <Valor> = ... }
#   [string] -> REG_SZ · [int] -> REG_DWORD de 4 bytes ·
#   @{ Type = <REG_*>; Bytes = [byte[]] } -> crudo (para armar valores mal formados).
function New-SmokeUninstallHivePrelude {
    param([string] $HivePath, [object[]] $Apps)
    [hashtable] $roots = @{
        HKLM = 'm\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
        WOW  = 'm\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\'
        HKCU = 'u\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\'
    }
    $q = { param([string] $s) "'" + $s.Replace("'", "''") + "'" }
    $sb = [System.Text.StringBuilder]::new()
    [void] $sb.AppendLine(@'
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class Pctk52AppHive {
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] public static extern int RegLoadAppKey(string file, out IntPtr hkey, int sam, int options, int reserved);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] public static extern int RegCreateKeyEx(IntPtr hkey, string sub, int r, string cls, int opt, int sam, IntPtr sa, out IntPtr res, out int disp);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] public static extern int RegSetValueEx(IntPtr hkey, string name, int reserved, int type, byte[] data, int cb);
  [DllImport("advapi32.dll")] public static extern int RegOverridePredefKey(IntPtr hkey, IntPtr newKey);
}
"@
# Los modulos se cargan ANTES de redirigir HKLM: el autoload lee HKLM y falla.
Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
function New-P52Key([string] $sub) {
    [IntPtr] $k = [IntPtr]::Zero; [int] $d = 0
    [int] $rc = [Pctk52AppHive]::RegCreateKeyEx($p52Root, $sub, 0, $null, 0, 0xF003F, [IntPtr]::Zero, [ref] $k, [ref] $d)
    if ($rc -ne 0) { throw "RegCreateKeyEx $sub rc=$rc" }
    return $k
}
function Set-P52Value([IntPtr] $k, [string] $name, [int] $type, [byte[]] $data) {
    [int] $rc = [Pctk52AppHive]::RegSetValueEx($k, $name, 0, $type, $data, $data.Length)
    if ($rc -ne 0) { throw "RegSetValueEx $name rc=$rc" }
}
'@)
    [void] $sb.AppendLine('[IntPtr] $p52Root = [IntPtr]::Zero')
    [void] $sb.AppendLine('[int] $p52rc = [Pctk52AppHive]::RegLoadAppKey(' + (& $q $HivePath) + ', [ref] $p52Root, 0xF003F, 0, 0)')
    [void] $sb.AppendLine('if ($p52rc -ne 0) { throw "RegLoadAppKey rc=$p52rc" }')
    [void] $sb.AppendLine('$p52Lm = New-P52Key ''m''')
    [void] $sb.AppendLine('$p52Cu = New-P52Key ''u''')
    foreach ($app in $Apps) {
        [void] $sb.AppendLine('$p52k = New-P52Key ' + (& $q ($roots[[string] $app.Root] + [string] $app.Key)))
        foreach ($name in @($app.Keys | Where-Object { $_ -ne 'Root' -and $_ -ne 'Key' })) {
            $v = $app[$name]
            [int] $type = 0
            [byte[]] $bytes = @()
            if ($v -is [string]) { $type = 1; $bytes = [Text.Encoding]::Unicode.GetBytes($v + [char]0) }
            elseif ($v -is [int]) { $type = 4; $bytes = [BitConverter]::GetBytes([int] $v) }
            else { $type = [int] $v.Type; $bytes = [byte[]] $v.Bytes }
            [void] $sb.AppendLine(('Set-P52Value $p52k {0} {1} ([byte[]]@({2}))' -f (& $q $name), $type, ($bytes -join ',')))
        }
    }
    [void] $sb.AppendLine('$null = [Pctk52AppHive]::RegOverridePredefKey([IntPtr]0x80000002, $p52Lm)   # HKEY_LOCAL_MACHINE')
    [void] $sb.AppendLine('$null = [Pctk52AppHive]::RegOverridePredefKey([IntPtr]0x80000001, $p52Cu)   # HKEY_CURRENT_USER')
    return $sb.ToString()
}

# Corre $Body con el job Win32AppsLoad apuntado a un hive privado con $Apps.
function Invoke-SmokeWithUninstallHive {
    param([object[]] $Apps, [scriptblock] $Body)
    [string] $hive = Join-Path $env:TEMP ('pctk52-' + [guid]::NewGuid().ToString('N') + '.dat')
    $script:Hive52 = @{
        Prelude = New-SmokeUninstallHivePrelude -HivePath $hive -Apps $Apps
        # Sin restaurar el override el proceso del job muere al cerrarse (PSSessionStateBroken).
        Postlude = @'
$null = [Pctk52AppHive]::RegOverridePredefKey([IntPtr]0x80000002, [IntPtr]::Zero)
$null = [Pctk52AppHive]::RegOverridePredefKey([IntPtr]0x80000001, [IntPtr]::Zero)
'@
        OrigJob = ${function:Invoke-AsyncToolkitJob}
    }
    try {
        function Invoke-AsyncToolkitJob { param([scriptblock] $ScriptBlock, [string] $JobName, [object[]] $ArgumentList)
            if ($JobName -eq 'Win32AppsLoad') {
                $ScriptBlock = [scriptblock]::Create($script:Hive52.Prelude + "`ntry {`n" +
                    $ScriptBlock.ToString() + "`n} finally {`n" + $script:Hive52.Postlude + "`n}")
            }
            return & $script:Hive52.OrigJob -ScriptBlock $ScriptBlock -JobName $JobName }
        & $Body
    }
    finally {
        Remove-Variable -Name Hive52 -Scope Script -ErrorAction SilentlyContinue
        # El proceso del job puede seguir vivo un instante con el hive tomado: reintentar.
        foreach ($f in @($hive, "$hive.LOG1", "$hive.LOG2")) {
            for ([int] $i = 0; $i -lt 30 -and (Test-Path -LiteralPath $f); $i++) {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $f) { Start-Sleep -Milliseconds 100 }
            }
        }
    }
}

Test-SmokeFunction 'Apps' '#52: un REG_DWORD de 8 bytes en Uninstall no tumba el listado ni pierde la app (handler + job real)' {
    # POR QUE ESTE TEST: causa confirmada de #52 (PC de Lucio, 2026-08-24). Un
    # REG_DWORD con mas de 4 bytes en una subclave Uninstall hace que el provider de
    # registro de PS 5.1 (Get-ItemProperty) tire InvalidCastException TERMINANTE, por
    # encima de -ErrorAction SilentlyContinue. El job termina 'Completed' con ese error
    # adentro y el Receive-Job de Wait-ToolkitJobs lo sube como crash del handler.
    # Corre el HANDLER con el job real contra un hive privado (ver el helper de arriba).
    $ErrorActionPreference = 'Stop'   # espejar main.ps1
    Set-StrictMode -Version Latest

    [object[]] $apps = @(
        @{ Root = 'HKLM'; Key = 'AppSana'; DisplayName = 'PCTk52 App Sana'; DisplayVersion = '1.2.3'; Publisher = 'PCTk52 Pub'; UninstallString = 'C:\x\unins.exe' }
        # El valor que rompe: REG_DWORD (tipo 4) con 8 bytes de datos (2048 KB).
        @{ Root = 'HKLM'; Key = 'AppRota'; DisplayName = 'PCTk52 App Rota'; DisplayVersion = '9.9'; Publisher = 'PCTk52 Pub'; UninstallString = 'C:\x\unins.exe'
           EstimatedSize = @{ Type = 4; Bytes = [byte[]](0,8,0,0,0,0,0,0) } }
        @{ Root = 'WOW';  Key = 'AppWow';  DisplayName = 'PCTk52 App Wow';  DisplayVersion = '3.0'; Publisher = 'PCTk52 Pub'; UninstallString = 'C:\x\unins.exe' }
        @{ Root = 'HKCU'; Key = 'AppHkcu'; DisplayName = 'PCTk52 App Hkcu'; DisplayVersion = '4.0'; Publisher = 'PCTk52 Pub'; UninstallString = 'C:\x\unins.exe' }
    )
    $script:App52 = @{
        Host  = [System.Collections.Generic.List[string]]::new()
        Audit = [System.Collections.Generic.List[string]]::new()
    }
    try {
        function Read-Host { param([string]$Prompt) return 'V' }   # 'V' = volver; NO desinstala nada
        function Write-Host { param($Object) $script:App52.Host.Add([string] ($Object -join ' ')) }
        function Write-PctkWork { }
        function Write-PctkHint { }
        function Write-PctkWarn { }
        function Write-PctkErr  { }
        function Write-PctkLine { }
        function Write-ActionAudit { param($Action, $Status, $Summary, $Details)
            $script:App52.Audit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }

        # Con el bug: el handler tira aca (RemoteException desde Receive-Job).
        Invoke-SmokeWithUninstallHive -Apps $apps -Body {
            Invoke-ActionApps -MachineProfile ([PSCustomObject]@{ Dummy = $true })
        }

        # Y no alcanza con no tirar: la app del valor roto y las de las 3 raices tienen
        # que estar (un fix que saltee la clave rota o la rama entera da FAIL aca).
        [string[]] $ok = @($script:App52.Audit | Where-Object { $_ -like 'Apps.List|Success|*' })
        if ($ok.Count -ne 1 -or $ok[0] -notmatch '\|Win32=4 ') {
            throw ('se esperaban 4 apps Win32 del hive de prueba; audit: {0}' -f ($script:App52.Audit -join ' ; '))
        }
        [string] $listado = $script:App52.Host -join "`n"
        foreach ($esperada in @('PCTk52 App Rota', 'PCTk52 App Sana', 'PCTk52 App Wow', 'PCTk52 App Hkcu')) {
            if ($listado -notmatch [regex]::Escape($esperada)) { throw ('falta en el listado: ' + $esperada) }
        }
        # Mismos campos que antes para una clave sana (version y editor llegan al render).
        if ($listado -notmatch 'PCTk52 App Sana\s+1\.2\.3\s+PCTk52 Pub') {
            throw ('la fila de la app sana no trae version/editor: ' + $listado)
        }
    }
    finally {
        Remove-Variable -Name App52 -Scope Script -ErrorAction SilentlyContinue
    }
}

# ─── #77: desinstalador de Apps.ps1 (parser, 3010/1641, componentes del sistema, UI) ───
# Harness: corre el HANDLER REAL (Invoke-ActionApps) con Win32AppsJob/UwpAppsJob/
# Invoke-JobWithProgress, Read-Host, Confirm-Action, Start-Process y Write-* shadoweados.
# Invoke-Win32Uninstall, _Invoke-UninstallCommand y _Parse-UninstallCommand corren REALES.
function Invoke-Apps77Harness {
    param(
        [object[]]    $Win32,
        [string[]]    $Answers,
        [scriptblock] $ExitFor = { param($f, $a) 0 },
        [switch]      $Unattended,
        [object[]]    $Uwp = @()
    )
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest

    $ev = [System.Collections.Generic.List[string]]::new()
    $script:Apps77 = @{
        Ev = $ev; Audit = [System.Collections.Generic.List[object]]::new()
        Sp = [System.Collections.Generic.List[object]]::new()
        Appx = [System.Collections.Generic.List[object]]::new()
        Jobs = [System.Collections.Generic.List[bool]]::new()
        Answers = [System.Collections.Generic.Queue[string]]::new()
        Win32 = $Win32; Uwp = $Uwp; ExitFor = $ExitFor
    }
    foreach ($x in $Answers) { $script:Apps77.Answers.Enqueue($x) }

    function Read-Host { param([string]$Prompt)
        if ($script:Apps77.Answers.Count -eq 0) { return 'V' }
        return $script:Apps77.Answers.Dequeue() }
    function Confirm-Action { param($Title, $Lines, $DefaultYes) return $true }
    function Write-Host { param($Object) $script:Apps77.Ev.Add('host:' + ($Object -join ' ')) }
    function Write-PctkWork { param($Text) $script:Apps77.Ev.Add('work:' + $Text) }
    function Write-PctkHint { param($Text) $script:Apps77.Ev.Add('hint:' + $Text) }
    function Write-PctkWarn { param($Text) $script:Apps77.Ev.Add('warn:' + $Text) }
    function Write-PctkOk   { param($Text) $script:Apps77.Ev.Add('ok:' + $Text) }
    function Write-PctkErr  { param($Text) $script:Apps77.Ev.Add('err:' + $Text) }
    function Write-PctkLine { param($Text, $Color, [switch]$NoNewline) $script:Apps77.Ev.Add('line:' + $Text) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details)
        $script:Apps77.Audit.Add([PSCustomObject]@{ Action = $Action; Status = $Status; Summary = $Summary; Details = $Details }) }
    function Start-Win32AppsJob { param([switch]$IncludeSystemComponents)
        $script:Apps77.Jobs.Add([bool]$IncludeSystemComponents)
        return [PSCustomObject]@{ Kind = 'w32'; Sys = [bool]$IncludeSystemComponents } }
    function Start-UwpAppsJob { return [PSCustomObject]@{ Kind = 'uwp'; Sys = $false } }
    function Invoke-JobWithProgress { param($Jobs, $Activity, $TimeoutSeconds)
        $out = @()
        foreach ($j in @($Jobs)) {
            if ($j.Kind -eq 'w32') {
                $out += , @($script:Apps77.Win32 | Where-Object { $j.Sys -or -not $_.IsSystemComponent })
            } else { $out += , @($script:Apps77.Uwp) }
        }
        return , $out }
    # #83: nunca el Remove-AppxPackage real. Registra el $ProgressPreference que ve
    # el cmdlet al ser llamado (resolucion dinamica: el del scope de Invoke-UwpUninstall).
    function Remove-AppxPackage { [CmdletBinding()] param([string]$Package)   # CmdletBinding: acepta -ErrorAction
        $script:Apps77.Appx.Add([PSCustomObject]@{ Package = $Package; PP = [string] $ProgressPreference })
        $script:Apps77.Ev.Add('appx:' + $Package) }
    function Start-Process { param($FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru, [switch]$NoNewWindow)
        $script:Apps77.Sp.Add([PSCustomObject]@{ FilePath = $FilePath; Args = $ArgumentList })
        $script:Apps77.Ev.Add('sp:' + $FilePath)
        return [PSCustomObject]@{ ExitCode = [int](& $script:Apps77.ExitFor $FilePath $ArgumentList) } }

    Invoke-ActionApps -MachineProfile ([PSCustomObject]@{ Dummy = $true }) -Unattended:$Unattended
    $res = $script:Apps77
    Remove-Variable -Name Apps77 -Scope Script -ErrorAction SilentlyContinue
    return $res
}

function New-Apps77Fixture {
    # Arbol real en %TEMP% con espacios en la ruta: "pctk 77 <guid>\Program Files X\Foo App\unins000.exe"
    [string] $root = Join-Path $env:TEMP ('pctk 77 ' + [guid]::NewGuid().ToString('N'))
    [string] $dir  = Join-Path $root 'Program Files X\Foo App'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [string] $exe = Join-Path $dir 'unins000.exe'
    [System.IO.File]::WriteAllBytes($exe, [byte[]](0x4D, 0x5A))
    return [PSCustomObject]@{ Root = $root; Exe = $exe }
}

function New-Apps77App {
    param([string]$Name, [string]$Uninstall, [string]$Quiet = '', [bool]$Sys = $false)
    return [PSCustomObject]@{ Name = $Name; Version = '1.0'; Publisher = 'Acme'; UninstallString = $Uninstall
                              QuietUninstallString = $Quiet; SizeMB = $null; IsSystemComponent = $Sys }
}

Test-SmokeFunction 'Apps' '#77 parser: ruta SIN comillas con espacios, con comillas, y MsiExec' {
    $ErrorActionPreference = 'Stop'
    $fx = New-Apps77Fixture
    try {
        # sin comillas, con espacios, con argumentos
        $p = _Parse-UninstallCommand -CmdStr ($fx.Exe + ' /S /norestart')
        if (-not $p.Success)            { throw ('sin comillas: Success=false ({0})' -f $p.Error) }
        if ($p.Executable -ne $fx.Exe)  { throw ('sin comillas: exe={0}' -f $p.Executable) }
        if ($p.Arguments -ne '/S /norestart') { throw ('sin comillas: args={0}' -f $p.Arguments) }
        # sin comillas, sin argumentos
        $p = _Parse-UninstallCommand -CmdStr $fx.Exe
        if (-not $p.Success -or $p.Executable -ne $fx.Exe -or $p.Arguments -ne '') { throw 'sin comillas ni args: mal parseado' }
        # con comillas: sin cambios
        $p = _Parse-UninstallCommand -CmdStr ('"' + $fx.Exe + '" /x')
        if (-not $p.Success -or $p.Executable -ne $fx.Exe -or $p.Arguments -ne '/x') { throw 'con comillas: mal parseado' }
        # ruta sin comillas que no existe: falla limpio (no inventa 'C:\Program')
        $p = _Parse-UninstallCommand -CmdStr 'C:\Program Files\NoExiste\x.exe /S'
        if ($p.Success) { throw 'ruta inexistente no debe dar Success' }
        # MsiExec: el preview lo toma como MSI con el GUID
        $pv = Get-Win32UninstallPreview -App (New-Apps77App 'M' 'MsiExec.exe /X{12345678-1234-1234-1234-1234567890AB}')
        if ($pv.Method -ne 'MSI' -or $pv.Arguments -notmatch '^/X\{12345678-1234-1234-1234-1234567890AB\} /qn') { throw ('MsiExec mal: {0} {1}' -f $pv.Method, $pv.Arguments) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Apps' '#77 handler: sin comillas con espacios llega a Start-Process con el exe correcto' {
    $ErrorActionPreference = 'Stop'
    $fx = New-Apps77Fixture
    try {
        $app = New-Apps77App 'Foo' ($fx.Exe + ' /x')
        $r = Invoke-Apps77Harness -Win32 @($app) -Answers @('0')
        if ($r.Sp.Count -ne 1)                 { throw ('Start-Process x{0}, esperaba 1' -f $r.Sp.Count) }
        if ($r.Sp[0].FilePath -ne $fx.Exe)     { throw ('FilePath={0}' -f $r.Sp[0].FilePath) }
        if ($r.Sp[0].Args -ne '/x')            { throw ('Args={0}' -f $r.Sp[0].Args) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Apps' '#77 handler: 3010 y 1641 = exito con UN aviso de reinicio; el audit distingue ok de ok-reinicio' {
    $ErrorActionPreference = 'Stop'
    $a1 = New-Apps77App 'A3010' 'MsiExec.exe /X{AAAAAAAA-1234-1234-1234-1234567890AB}'
    $a2 = New-Apps77App 'B1641' 'MsiExec.exe /X{BBBBBBBB-1234-1234-1234-1234567890AB}'
    $a3 = New-Apps77App 'C0'    'MsiExec.exe /X{CCCCCCCC-1234-1234-1234-1234567890AB}'
    $exit = { param($f, $a) if ($a -match 'AAAAAAAA') { 3010 } elseif ($a -match 'BBBBBBBB') { 1641 } else { 0 } }
    $r = Invoke-Apps77Harness -Win32 @($a1, $a2, $a3) -Answers @('0,1,2') -ExitFor $exit
    $per = @($r.Audit | Where-Object { $_.Action -eq 'Apps.Uninstall' })
    if ($per.Count -ne 3) { throw ('audit por app x{0}' -f $per.Count) }
    if (@($per | Where-Object { $_.Status -eq 'Success' }).Count -ne 3) { throw '3010/1641/0 deben ser Success' }
    if ($per[0].Details.Outcome -ne 'ok-reinicio' -or $per[1].Details.Outcome -ne 'ok-reinicio') { throw 'Outcome ok-reinicio faltante en 3010/1641' }
    if ($per[2].Details.Outcome -ne 'ok') { throw ('Outcome de exit 0 = {0}' -f $per[2].Details.Outcome) }
    $avisos = @($r.Ev | Where-Object { $_ -match 'REINICIAR' })
    if ($avisos.Count -ne 1) { throw ('aviso de reinicio x{0}, esperaba exactamente 1' -f $avisos.Count) }
    $batch = @($r.Audit | Where-Object { $_.Action -eq 'Apps.Uninstall.Batch' })[0]
    if ($batch.Summary -notmatch 'OK=3 .*OkReinicio=2') { throw ('batch: {0}' -f $batch.Summary) }
}

Test-SmokeFunction 'Apps' '#77 handler: exit de fallo real sigue siendo fallo, y sin reinicio no hay aviso' {
    $ErrorActionPreference = 'Stop'
    $a1 = New-Apps77App 'Rota' 'MsiExec.exe /X{DDDDDDDD-1234-1234-1234-1234567890AB}'
    $r = Invoke-Apps77Harness -Win32 @($a1) -Answers @('0') -ExitFor { param($f, $a) 1603 }   # coleccion de 1
    $per = @($r.Audit | Where-Object { $_.Action -eq 'Apps.Uninstall' })
    if ($per.Count -ne 1 -or $per[0].Status -ne 'Failed') { throw 'exit 1603 debe quedar Failed' }
    if (@($r.Ev | Where-Object { $_ -match 'REINICIAR' }).Count -ne 0) { throw 'aviso de reinicio sin 3010/1641' }
}

Test-SmokeFunction 'Apps' '#77 handler: desatendido NO lanza la UI (queda manual); interactivo avisa ANTES de lanzar' {
    $ErrorActionPreference = 'Stop'
    $fx = New-Apps77Fixture
    try {
        $app = New-Apps77App 'ConUI' ('"' + $fx.Exe + '"')   # solo UninstallString: prioridad 3
        # desatendido
        $u = Invoke-Apps77Harness -Win32 @($app) -Answers @('0') -Unattended
        if ($u.Sp.Count -ne 0) { throw ('desatendido llamo a Start-Process x{0}' -f $u.Sp.Count) }
        $man = @($u.Audit | Where-Object { $_.Action -eq 'Apps.Uninstall' -and $_.Status -eq 'Manual' })
        if ($man.Count -ne 1) { throw 'desatendido: falta audit Status=Manual' }
        if (@($u.Ev | Where-Object { $_ -match '^hint:\s+- ConUI' }).Count -ne 1) { throw 'desatendido: la app no figura en el resumen manual' }
        # interactivo
        $i = Invoke-Apps77Harness -Win32 @($app) -Answers @('0')
        if ($i.Sp.Count -ne 1) { throw ('interactivo Start-Process x{0}, esperaba 1' -f $i.Sp.Count) }
        [int] $iw = [array]::FindIndex([string[]]$i.Ev.ToArray(), [Predicate[string]]{ param($s) $s -match '^warn:.*Se va a abrir el desinstalador de ConUI' })
        [int] $isp = [array]::FindIndex([string[]]$i.Ev.ToArray(), [Predicate[string]]{ param($s) $s -like 'sp:*' })
        if ($iw -lt 0)    { throw 'interactivo: falta el aviso previo' }
        if ($iw -gt $isp) { throw 'interactivo: el aviso salio DESPUES de lanzar el desinstalador' }
        # y una app con metodo silencioso (MSI) se desinstala igual en desatendido
        $msi = New-Apps77App 'Msi' 'MsiExec.exe /X{EEEEEEEE-1234-1234-1234-1234567890AB}'
        $m = Invoke-Apps77Harness -Win32 @($msi) -Answers @('0') -Unattended
        if ($m.Sp.Count -ne 1) { throw 'desatendido: el MSI silencioso debe lanzarse igual' }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Apps' '#77 handler: toggle [C] de componentes del sistema (off por default; ON los muestra marcados)' {
    $ErrorActionPreference = 'Stop'
    $n = New-Apps77App 'Normal App' 'x'
    $s = New-Apps77App 'Sys Comp'   'x' -Sys $true
    # off: no pide componentes, no los muestra
    $off = Invoke-Apps77Harness -Win32 @($n, $s) -Answers @('V')
    if ($off.Jobs.Count -ne 1 -or $off.Jobs[0]) { throw 'la carga inicial debe ser SIN componentes del sistema (off por default)' }
    if (@($off.Ev | Where-Object { $_ -match 'Sys Comp' }).Count -ne 0) { throw 'off: aparecio el componente del sistema' }
    # on: C + V -> recarga con el flag y lo muestra marcado
    $on = Invoke-Apps77Harness -Win32 @($n, $s) -Answers @('C', 'V')
    if ($on.Jobs.Count -ne 2 -or -not $on.Jobs[1]) { throw 'C debe recargar con -IncludeSystemComponents' }
    $row = @($on.Ev | Where-Object { $_ -match 'Sys Comp' })
    if ($row.Count -ne 1 -or $row[0] -notmatch 'componente del sistema') { throw 'on: falta la fila marcada como componente del sistema' }
    # C dos veces -> vuelve a off (la lista final vuelve a no tenerlo)
    $twice = Invoke-Apps77Harness -Win32 @($n, $s) -Answers @('C', 'C', 'V')
    if ($twice.Jobs.Count -ne 3 -or $twice.Jobs[2]) { throw 'segundo C debe recargar SIN el flag' }
}

Test-SmokeFunction 'Apps' '#83 handler: Remove-AppxPackage corre con progreso suprimido y $ProgressPreference no se filtra al llamador' {
    # POR QUE: un cliente real vio en [A][8] el bloque de progreso de deployment de
    # AppX dibujado encima del menu al volver. El fix suprime el progreso LOCAL a
    # Invoke-UwpUninstall. Corre el HANDLER (Invoke-ActionApps), no la funcion suelta.
    # (a) el cmdlet ve SilentlyContinue; (b) el llamador sigue viendo lo que veia
    # antes: ni $global: ni $script: cambiaron (un fix que se filtra apaga TODO el
    # progreso del toolkit de ahi en adelante).
    $ErrorActionPreference = 'Stop'
    [string] $prevGlobal = [string] $global:ProgressPreference
    $global:ProgressPreference = 'Continue'
    try {
        $sv = Get-Variable -Name ProgressPreference -Scope Script -ErrorAction SilentlyContinue
        [string] $scriptBefore = '<sin variable>'
        if ($null -ne $sv) { $scriptBefore = [string] $sv.Value }
        [string] $seenBefore = [string] $ProgressPreference

        $app = [PSCustomObject]@{ DisplayName = 'Foo UWP'; Name = 'Foo.Uwp'; IsMicrosoft = $false
                                  PackageFullName = 'Foo.Uwp_1.0.0.0_x64__8wekyb3d8bbwe' }
        $r = Invoke-Apps77Harness -Win32 @() -Uwp @($app) -Answers @('0')   # coleccion de 1

        if ($r.Appx.Count -ne 1) { throw ('Remove-AppxPackage x{0}, esperaba 1' -f $r.Appx.Count) }
        if ($r.Appx[0].Package -ne $app.PackageFullName) { throw ('Package={0}' -f $r.Appx[0].Package) }
        if ($r.Appx[0].PP -ne 'SilentlyContinue') {
            throw ('(a) Remove-AppxPackage vio $ProgressPreference={0}; esperaba SilentlyContinue' -f $r.Appx[0].PP)
        }

        $sv = Get-Variable -Name ProgressPreference -Scope Script -ErrorAction SilentlyContinue
        [string] $scriptAfter = '<sin variable>'
        if ($null -ne $sv) { $scriptAfter = [string] $sv.Value }
        if ([string] $global:ProgressPreference -ne 'Continue') {
            throw ('(b) se filtro a $global:ProgressPreference={0}' -f $global:ProgressPreference)
        }
        if ($scriptAfter -ne $scriptBefore) { throw ('(b) se filtro a $script:ProgressPreference: {0} -> {1}' -f $scriptBefore, $scriptAfter) }
        if ([string] $ProgressPreference -ne $seenBefore) { throw ('(b) el llamador veia {0} y ahora ve {1}' -f $seenBefore, $ProgressPreference) }

        $per = @($r.Audit | Where-Object { $_.Action -eq 'Apps.Uninstall' })
        if ($per.Count -ne 1 -or $per[0].Status -ne 'Success') { throw 'la desinstalacion UWP debe auditar Success' }
    }
    finally { $global:ProgressPreference = $prevGlobal }
}

Test-SmokeFunction 'Apps' '#77 Get-InstalledWin32Apps: SystemComponent fuera por default, dentro con el switch (coleccion de 1)' {
    # Desde #52 el listado lee el registro por .NET: las fixtures van a un hive privado
    # (Invoke-SmokeWithUninstallHive) en vez de shadowear Get-ItemProperty, y corre el job real.
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [object[]] $apps = @(
        @{ Root = 'HKLM'; Key = 'Visible'; DisplayName = 'Visible App'; DisplayVersion = '1'; UninstallString = 'x' }
        @{ Root = 'HKLM'; Key = 'Hidden';  DisplayName = 'Hidden Comp'; SystemComponent = 1; UninstallString = 'y' }
    )
    [object[]] $off = @()
    [object[]] $on  = @()
    Invoke-SmokeWithUninstallHive -Apps $apps -Body {
        $script:Off77 = @((Invoke-JobWithProgress -Jobs @((Start-Win32AppsJob)) -Activity 'smoke #77 off' -TimeoutSeconds 120)[0])
        $script:On77  = @((Invoke-JobWithProgress -Jobs @((Start-Win32AppsJob -IncludeSystemComponents)) -Activity 'smoke #77 on' -TimeoutSeconds 120)[0])
    }
    try { $off = @($script:Off77); $on = @($script:On77) }
    finally { Remove-Variable -Name Off77, On77 -Scope Script -ErrorAction SilentlyContinue }
    if ($off.Count -ne 1 -or $off[0].Name -ne 'Visible App') { throw ('off: {0} items' -f $off.Count) }
    if ($off[0].IsSystemComponent) { throw 'Visible App marcada como componente' }
    if ($on.Count -ne 2) { throw ('on: {0} items' -f $on.Count) }
    $h = @($on | Where-Object Name -eq 'Hidden Comp')
    if ($h.Count -ne 1 -or -not $h[0].IsSystemComponent) { throw 'on: Hidden Comp no marcado' }
}

Test-SmokeFunction 'Apps' '#77 Start-Win32AppsJob -IncludeSystemComponents: el job REAL (clausura + interpolacion del flag)' {
    # POR QUE: el flag viaja por un here-string que se interpola ("Get-InstalledWin32Apps$sysFlag")
    # y corre en un runspace fresco. Probar Get-InstalledWin32Apps directo no lo ejercita
    # (CLAUDE.md: "serializar la clausura COMPLETA" / el test corre el job real).
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    function Get-JobErr { param($Job)
        [string[]] $e = @()
        foreach ($c in @($Job.ChildJobs)) { foreach ($er in @($c.Error)) { $e += [string]$er } }
        return $e
    }
    $jobOff = Start-Win32AppsJob
    $rOff = @((Invoke-JobWithProgress -Jobs @($jobOff) -Activity 'smoke #77 off' -TimeoutSeconds 120)[0])
    $jobOn = Start-Win32AppsJob -IncludeSystemComponents
    $rOn = @((Invoke-JobWithProgress -Jobs @($jobOn) -Activity 'smoke #77 on' -TimeoutSeconds 120)[0])
    foreach ($j in @($jobOff, $jobOn)) {
        $err = Get-JobErr $j
        foreach ($m in $err) {
            if ($m -match 'CommandNotFound|no se reconoce|ParameterBinding|no se encuentra un par|parameter cannot be found') { throw ('error en el job: ' + $m) }
        }
        if ($j.State -eq 'Failed') { throw 'el job termino Failed' }
    }
    if ($rOn.Count -eq 0 -or $null -eq $rOn[0]) { throw 'con el flag el job no devolvio apps (murio?)' }
    if ($null -eq $rOn[0].PSObject.Properties['IsSystemComponent']) { throw 'el resultado no trae IsSystemComponent' }
    if ($rOn.Count -lt $rOff.Count) { throw ('con flag {0} < sin flag {1}' -f $rOn.Count, $rOff.Count) }
}

Test-SmokeFunction 'Apps' '#52: SizeMB es numerico o null, nunca revienta por un EstimatedSize raro' {
    # EstimatedSize es DWORD por convencion pero el registro no lo garantiza: con
    # REG_BINARY / REG_MULTI_SZ la division tiraba ("no contiene op_Division") y con
    # un REG_SZ no numerico tiraba al convertir a Double, matando el job entero.
    # LIMITE CONOCIDO: no se puede inyectar un EstimatedSize corrupto sin escribir en
    # el registro real, asi que esto verifica la invariante sobre las entradas de ESTA
    # PC. Es una red que atrapa en la PC del cliente, no una prueba del caso raro.
    $ErrorActionPreference = 'Stop'
    foreach ($a in @(Get-InstalledWin32Apps)) {
        if ($null -eq $a.SizeMB) { continue }
        if (($a.SizeMB -isnot [double]) -and ($a.SizeMB -isnot [int]) -and ($a.SizeMB -isnot [decimal])) {
            throw ('SizeMB de "{0}" no es numerico: {1}' -f $a.Name, $a.SizeMB.GetType().Name)
        }
    }
}

Test-SmokeFunction 'Router' 'Defender [V]: lee .Paths del objeto, no imprime el objeto crudo' {
    # Get-CustomDefenderExclusions devuelve { Available; Paths[] }. Iterarlo como si
    # fuera un array de strings imprimia "@{Available=True; Paths=System.String[]}"
    # en pantalla (cazado por Mateo probando a mano, 2026-07-26).
    # Lee core\ entero: el handler vive en ActionHandlers.ps1 desde #26-B.
    [string] $router = Get-CoreSourceText
    if ($router -match '@\(Get-CustomDefenderExclusions\)') {
        throw 'El handler vuelve a envolver el objeto en @(): imprime el objeto crudo'
    }
    if ($router -notmatch "Properties\['Paths'\]") {
        throw 'El handler no lee la propiedad Paths'
    }
}

Test-SmokeFunction 'ClientReport' 'Datos del tecnico salen de data\tecnico.json (no hardcodeados)' {
    $ErrorActionPreference = 'Stop'
    [string] $tecPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'data\tecnico.json'
    if (-not (Test-Path -LiteralPath $tecPath)) { throw 'Falta data\tecnico.json' }
    $tec = Get-Content -LiteralPath $tecPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace([string]$tec.nombre)) { throw 'tecnico.json sin nombre' }
    # El modulo NO debe tener el nombre ni el telefono escritos a mano
    [string] $src = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'modules\ClientReport.ps1') -Raw -Encoding UTF8
    # Los literales salen del propio tecnico.json: si el numero cambia, el guard
    # sigue mirando el valor vigente y no uno que ya nadie usa.
    if ($src -match [regex]::Escape("'" + $tec.nombre + "'") -or $src -match [regex]::Escape("'" + $tec.telefono + "'")) {
        throw 'ClientReport.ps1 volvio a tener los datos del tecnico hardcodeados'
    }
}

Test-SmokeFunction 'ClientReport' 'Termica y plan de energia: salen con dato, se omiten sin dato' {
    $ErrorActionPreference = 'Stop'
    [string] $o1 = Join-Path $env:TEMP ('pctk-t1-' + [System.Guid]::NewGuid().ToString('N') + '.html')
    [string] $o2 = Join-Path $env:TEMP ('pctk-t2-' + [System.Guid]::NewGuid().ToString('N') + '.html')
    try {
        $conDatos = [PSCustomObject]@{
            ComputerName = 'PC'; RamTotalGb = 8.0
            CPU = [PSCustomObject]@{ Name = 'CPU'; Cores = 4; Threads = 8 }
            CpuTempC = 94.3
            PowerPlan = [PSCustomObject]@{ ActiveGuid = 'x'; ActiveName = 'Economizador' }
        }
        $null = New-ClientReport -PostSnapshot $conDatos -OutputPath $o1
        [string] $h1 = Get-Content -LiteralPath $o1 -Raw -Encoding UTF8
        if ($h1 -notmatch 'Temperatura')   { throw 'Falta el panel de temperatura con dato presente' }
        if ($h1 -notmatch 'pasta termica') { throw 'A 94 C deberia sugerir cambio de pasta' }
        if ($h1 -notmatch 'Economizador')  { throw 'Falta el plan de energia' }

        # Sin sensores (desktop tipico / VM): NO inventar secciones vacias
        $sinDatos = [PSCustomObject]@{
            ComputerName = 'PC'; RamTotalGb = 8.0
            CPU = [PSCustomObject]@{ Name = 'CPU'; Cores = 4; Threads = 8 }
        }
        $null = New-ClientReport -PostSnapshot $sinDatos -OutputPath $o2
        [string] $h2 = Get-Content -LiteralPath $o2 -Raw -Encoding UTF8
        if ($h2 -match 'Temperatura') { throw 'Dibujo el panel de temperatura sin dato' }
        if ($h2 -match 'Plan activo') { throw 'Dibujo el plan de energia sin dato' }
    } finally {
        Remove-Item -LiteralPath $o1, $o2 -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Debloat' 'Rollback + lista de UN elemento no crashea (trampa PS5.1)' {
    $ErrorActionPreference = 'Stop'
    # DOS cosas a la vez:
    # 1) El shape del rollback (estado previo para poder revertir).
    # 2) La trampa de CLAUDE.md: `$v = if (c) { $lista }` desenrolla una coleccion
    #    de UN elemento a escalar -> `.Count` tira PropertyNotFoundStrict. Antes de
    #    2026-07-25, pasar UN solo servicio crasheaba la funcion (y con ella el
    #    pipeline auto si una receta tenia un unico servicio a desactivar).
    #    Por eso la fixture es de largo 1: es el caso que rompe.
    $r = Disable-BloatServices -ServicesList @('PctkServicioQueNoExiste_ZZZ')
    if (-not $r.PSObject.Properties['Rollback']) { throw 'Falta el campo Rollback' }
    if ($null -eq $r.Rollback) { throw 'Rollback es null (deberia ser array vacio)' }
    if (@($r.Rollback).Count -ne 0) { throw 'No se toco nada: Rollback deberia estar vacio' }
    if ($r.TotalTargeted -ne 1) { throw ('TotalTargeted esperado 1; got {0}' -f $r.TotalTargeted) }
    if ($r.Skipped -ne 1) { throw ('El servicio inexistente deberia contar como Skipped; got {0}' -f $r.Skipped) }
}

Test-SmokeFunction 'JobManager' 'Invoke-ModuleJob borrado (dead code con Invoke-Expression)' {
    if (Get-Command -Name 'Invoke-ModuleJob' -CommandType Function -ErrorAction SilentlyContinue) {
        throw 'Invoke-ModuleJob volvio a existir: era dead code y usaba Invoke-Expression'
    }
}

Test-SmokeFunction 'Router' 'Huerfanas cableadas: Autoruns, exclusiones dev, grado de bufferbloat' {
    foreach ($fn in @('Open-Autoruns', 'Add-WslDefenderExclusions', 'Remove-WslDefenderExclusions',
                      'Get-CustomDefenderExclusions', 'Get-BufferbloatGrade')) {
        if (-not (Get-Command -Name $fn -CommandType Function -ErrorAction SilentlyContinue)) {
            throw ("{0} no esta definida" -f $fn)
        }
    }
    # Que esten LLAMADAS desde la capa de router, no solo definidas: es justo lo
    # que fallaba. Se lee core\ entero porque desde #26-B las llamadas viven en
    # ActionHandlers.ps1, no en Router.ps1.
    [string] $router = Get-CoreSourceText
    foreach ($fn in @('Open-Autoruns', 'Add-WslDefenderExclusions', 'Remove-WslDefenderExclusions',
                      'Get-CustomDefenderExclusions', 'Get-BufferbloatGrade')) {
        if ($router -notmatch [regex]::Escape($fn)) {
            throw ("{0} sigue huerfana: la capa de router no la llama" -f $fn)
        }
    }
}

# ═══════════════════════════════════════════════════════════════════════════════
#  v2.5.0 - unificacion [L]/[U] + #40 claves BitLocker + remate #28
# ═══════════════════════════════════════════════════════════════════════════════

Test-SmokeFunction 'ServiceState' 'el bundle se lleva la comparacion COMPLETA, no solo el puntaje' {
    # Compare-Snapshot arma la lista de mejoras en criollo. Hasta v2.7.0 se
    # corria, se tomaba SOLO el numero para el meta y la lista se tiraba -- asi
    # que del otro lado (el CRM) no habia con que armar el cajon "lo que mejoro"
    # y habria habido que RECALCULARLO en otro lenguaje. Dos definiciones de lo
    # mismo divergiendo en silencio, que es lo que ya paso con los mutex.
    #
    # Entra por Invoke-CloseService, el handler que corre cuando se aprieta [L].
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-cmp-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-cmpd-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-08-07.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }
        function Compare-Snapshot {
            [PSCustomObject]@{
                Score        = 2
                ScoreMax     = 6
                Improvements = @('Espacio liberado: 12,4 GB', 'Programas de inicio removidos: 3')
                TotalFreedGb = 12.4
            }
        }

        $r = Invoke-CloseService -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                 -TimestampOverride '20260807-100000'
        if ($r.Status -ne 'OK') { throw ('esperaba Status OK; got {0}' -f $r.Status) }

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [string] $contenido = ''
        [bool]   $tieneCompare = $false
        $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
        try {
            foreach ($e in $za.Entries) {
                if ($e.FullName -match 'compare\.json$') {
                    $tieneCompare = $true
                    $sr = New-Object System.IO.StreamReader($e.Open())
                    try { $contenido = $sr.ReadToEnd() } finally { $sr.Dispose() }
                }
            }
        } finally { $za.Dispose() }

        if (-not $tieneCompare) { throw 'el ZIP no lleva compare.json: la lista de mejoras se sigue tirando' }
        if ($contenido -notmatch 'Espacio liberado') {
            throw 'compare.json no trae las mejoras en criollo, que es el punto'
        }
        # Y que sea JSON de verdad, no texto que parece.
        $obj = $contenido | ConvertFrom-Json
        if ($obj.Score -ne 2) { throw ('el Score no viajo bien; got {0}' -f $obj.Score) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'sin comparacion NO se escribe un compare.json vacio' {
    # Un diagnostico sin cierre no tiene antes/despues. Escribir el archivo igual
    # se leeria del otro lado como "no mejoro nada", que es distinto de "no habia
    # con que comparar". Es el caso de Guille Voss (03/08): compare_score N/A.
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-cmpn-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-cmpnd-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-08-07.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }
        function Compare-Snapshot { return $null }

        $r = Invoke-CloseService -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                 -TimestampOverride '20260807-110000'
        if ($r.Status -ne 'OK') { throw ('esperaba Status OK; got {0}' -f $r.Status) }

        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [bool] $tieneCompare = $false
        $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
        try { foreach ($e in $za.Entries) { if ($e.FullName -match 'compare\.json$') { $tieneCompare = $true } } }
        finally { $za.Dispose() }

        if ($tieneCompare) { throw 'sin comparacion no tendria que haber compare.json' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'si la comparacion falla, el cierre NO se cae' {
    # Nunca traba el cierre de un service: es la misma regla que la subida al CRM.
    # Sin esto el bundle sale igual, sin el detalle.
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-cmpf-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-cmpfd-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-08-07.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }
        function Compare-Snapshot { throw 'la comparacion se rompio (simulado)' }

        $r = Invoke-CloseService -OutputRootOverride $tmpRoot -DestDirOverride $tmpDest `
                                 -TimestampOverride '20260807-120000'
        if ($r.Status -ne 'OK') { throw ('el cierre se cayo por la comparacion; Status={0}' -f $r.Status) }
        if (-not (Test-Path -LiteralPath $r.ZipPath)) { throw 'no quedo el ZIP' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Marcador de bundle: round-trip, otro host no cuenta, JSON roto no tira' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-lb-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path $tmpRoot -ItemType Directory -Force | Out-Null
    try {
        if (Test-BundleAlreadyTaken -OutputRootOverride $tmpRoot) { throw 'sin marcador debe dar $false' }

        [string] $p = Set-LastBundleMarker -ZipPath 'C:\Fake\Desktop\bundle.zip' `
                                           -OutputRootOverride $tmpRoot `
                                           -ClosedAtOverride ((Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'))
        if ([string]::IsNullOrEmpty($p))  { throw 'Set-LastBundleMarker no devolvio ruta' }
        if (-not (Test-Path -LiteralPath $p)) { throw 'el marcador no se escribio a disco' }

        $m = Get-LastBundleMarker -OutputRootOverride $tmpRoot
        if ($null -eq $m) { throw 'Get-LastBundleMarker devolvio $null' }
        if ([string]$m.zip_path -ne 'C:\Fake\Desktop\bundle.zip') { throw 'zip_path no round-trippea' }
        if (-not (Test-BundleAlreadyTaken -OutputRootOverride $tmpRoot)) { throw 'con marcador de esta PC debe dar $true' }

        # USB del tecnico que viene de OTRO cliente: ese marcador no cuenta.
        [string] $mp = Get-LastBundleMarkerPath -OutputRootOverride $tmpRoot
        Set-Content -LiteralPath $mp -Encoding UTF8 `
            -Value '{"schema_version":"1.0","hostname":"OTRA-PC","closed_at":"x","zip_path":"y"}'
        if (Test-BundleAlreadyTaken -OutputRootOverride $tmpRoot) { throw 'marcador de otro host NO debe contar' }

        # JSON corrupto: $null sin tirar, y no se toma como "ya empaquetado"
        # (equivocarse para ese lado deja al cliente sin paquete).
        Set-Content -LiteralPath $mp -Value '{"hostname": "roto' -Encoding UTF8
        if ($null -ne (Get-LastBundleMarker -OutputRootOverride $tmpRoot)) { throw 'JSON corrupto debe dar $null' }
        if (Test-BundleAlreadyTaken -OutputRootOverride $tmpRoot) { throw 'JSON corrupto no debe contar como tomado' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' '[L] y despues [U]: UN solo ZIP en el Escritorio del cliente' {
    # EL bug que motiva la unificacion: [L] cierra el service y [U] empaquetaba
    # igual, asi que el flujo natural (me llevo el paquete y dejo la PC limpia)
    # dejaba DOS ZIP, y el segundo peor -- sin POST, "bundle parcial".
    # Este test corre los DOS handlers reales, no los helpers.
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-lu-'      + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-lu-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'output\audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-07-26.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        # Sin POST real (requiere el sistema completo y muta output\snapshots\).
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }

        # --- [L] Cerrar service ---
        $rl = Invoke-CloseService -OutputRootOverride (Join-Path $tmpRoot 'output') `
                                  -ToolkitRootOverride $tmpRoot `
                                  -DestDirOverride $tmpDest `
                                  -TimestampOverride '20260726-100000' `
                                  -AnyDeskConfPaths @((Join-Path $env:TEMP 'no-existe\system.conf'))
        [string] $st = if ($null -eq $rl) { 'null' } else { [string]$rl.Status }
        if ($st -ne 'OK') { throw ('el [L] no armo el bundle (Status={0})' -f $st) }
        if (-not (Test-BundleAlreadyTaken -OutputRootOverride $tmpRoot)) {
            throw 'el [L] no dejo el marcador del bundle: el [U] va a re-empaquetar'
        }

        # --- [U] Desinstalar (la parte que preserva/empaqueta) ---
        $ru = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpDest
        if ($null -eq $ru) { throw 'Save-PreUninstallArtifacts devolvio $null' }

        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -ne 1) {
            throw ('Se esperaba UN solo ZIP tras [L]+[U]; hay {0}. Volvio el bug de los dos paquetes.' -f $zips.Count)
        }
        if ([string]$ru.ZipPath -ne [string]$rl.ZipPath) {
            throw ('El [U] deberia reportar el ZIP del [L]; got "{0}" vs "{1}"' -f $ru.ZipPath, $rl.ZipPath)
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallPreserve' '[U] sin [L] previo: SI empaqueta (no romper el atajo)' {
    # La contracara del test de arriba: el [U] directo ("no hubo service, solo
    # saco el toolkit") tiene que seguir armando el paquete con lo que haya.
    $ErrorActionPreference = 'Stop'
    [string] $tmpRoot  = Join-Path $env:TEMP ('pctk-uonly-'      + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest  = Join-Path $env:TEMP ('pctk-uonly-dest-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $auditDir = Join-Path $tmpRoot 'output\audit'
    New-Item -Path $auditDir -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest  -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $auditDir '2026-07-26.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Start-TelemetryJob { param([string]$Phase); return $null }
        function Invoke-JobWithProgress { param([object[]]$Jobs, [string]$Activity, [int]$TimeoutSeconds); return @() }

        $ru = Save-PreUninstallArtifacts -InstallRoot $tmpRoot -ZipDestOverride $tmpDest
        if ($null -eq $ru) { throw 'Save-PreUninstallArtifacts devolvio $null' }

        [object[]] $zips = @(Get-ChildItem -LiteralPath $tmpDest -Filter '*.zip' -File -ErrorAction SilentlyContinue)
        if ($zips.Count -ne 1) { throw ('el [U] directo deberia dejar 1 ZIP; hay {0}' -f $zips.Count) }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'Invoke-CloseService no pregunta por desinstalar (evita recursion con el [U])' {
    # Save-PreUninstallArtifacts (el [U]) llama a Invoke-CloseService para armar el
    # paquete. Si la pregunta "dejar PCTk instalado?" viviera adentro de
    # Invoke-CloseService, el [U] preguntaria por desinstalar en medio de una
    # desinstalacion -> recursion. Por eso vive en Invoke-ServiceClose (el Router).
    [string] $def = (Get-Command Invoke-CloseService -CommandType Function).Definition
    if ($def -match 'Invoke-UninstallToolkit') {
        throw 'Invoke-CloseService llama al [U]: recursion con Save-PreUninstallArtifacts'
    }
    # El [L] tiene que poder SALIR de PCTk: si desinstala sin cerrarse, el deleter
    # espera al PID 30s y despues intenta borrar una instalacion en uso. #72: eso lo
    # dice la tabla (Salida = TerminaSiTrue); que Show-MainMenu lo cumpla lo prueba
    # el test del despacho por el handler.
    $e = Get-MainMenuEntry -Choice 'L'
    if ($null -eq $e -or [string]$e.Salida -ne 'TerminaSiTrue') {
        throw 'Show-MainMenu no intercepta la [L]: el [L] no puede cerrar PCTk al desinstalar'
    }
}

Test-SmokeFunction 'UninstallToolkit' '#40: con claves BitLocker guardadas el [U] frena (handler completo)' {
    # #40: Save-PreUninstallArtifacts preserva clients\ + audit\ + el ZIP, pero
    # output\recovery\ no aparecia en ningun lado y el deleter borra el InstallRoot
    # entero. Capturar una clave con [A][18][C] y desinstalar la destruia: si el
    # disco pide recovery despues, el cliente queda afuera de su propia PC.
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-40-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path (Join-Path $tmpRoot 'core')            -ItemType Directory -Force | Out-Null
    New-Item -Path (Join-Path $tmpRoot 'output\recovery') -ItemType Directory -Force | Out-Null
    try {
        # El handler valida que el root parezca una instalacion PCTk antes de nada.
        Set-Content -LiteralPath (Join-Path $tmpRoot 'main.ps1')        -Value '# fixture' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $tmpRoot 'core\Router.ps1') -Value '# fixture' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $tmpRoot 'output\recovery\bitlocker-recovery-PC.txt') `
                    -Value @('Key ID  : 1a2b3c4d', 'Clave   : 111111-222222-333333') -Encoding UTF8

        # El operador NO confirma que guardo la clave.
        function Read-Host { param([string]$Prompt) return 'siguiente' }
        # Redes: si el gate no frena, estas cazan el paso ANTES de que borre nada.
        function Confirm-Action { param([string]$Title, [string[]]$Lines, [bool]$DefaultYes = $true)
            throw 'el [U] paso el gate de claves BitLocker SIN confirmacion' }
        function Start-Process { throw 'el [U] lanzo el deleter con claves BitLocker sin confirmar' }

        [bool] $r = Invoke-UninstallToolkit -InstallRootOverride $tmpRoot
        if ($r) { throw 'el [U] devolvio $true: habria borrado la instalacion con la clave adentro' }
        if (-not (Test-Path -LiteralPath (Join-Path $tmpRoot 'output\recovery\bitlocker-recovery-PC.txt'))) {
            throw 'la clave se borro'
        }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'UninstallToolkit' '#40: sin claves guardadas el [U] sigue al flujo normal' {
    # La contracara: el gate no debe frenar una desinstalacion comun.
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmpRoot = Join-Path $env:TEMP ('pctk-40b-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path (Join-Path $tmpRoot 'core') -ItemType Directory -Force | Out-Null
    try {
        Set-Content -LiteralPath (Join-Path $tmpRoot 'main.ps1')        -Value '# fixture' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $tmpRoot 'core\Router.ps1') -Value '# fixture' -Encoding UTF8

        $script:pctk40Llego = $false
        function Confirm-Action { param([string]$Title, [string[]]$Lines, [bool]$DefaultYes = $true)
            $script:pctk40Llego = $true; return $false }
        function Read-Host { param([string]$Prompt) return '' }

        [bool] $r = Invoke-UninstallToolkit -InstallRootOverride $tmpRoot
        if (-not $script:pctk40Llego) { throw 'el gate #40 freno una desinstalacion sin claves guardadas' }
        if ($r) { throw 'se cancelo en la confirmacion: deberia devolver $false' }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'MachineProfile' 'Get-OemDisplayValue: placeholders del SMBIOS -> fallback' {
    $ErrorActionPreference = 'Stop'
    foreach ($p in @('To Be Filled By O.E.M.', 'Default string', 'System Product Name',
                     'System Serial Number', 'None', 'Not Specified', '', '   ')) {
        [string] $got = Get-OemDisplayValue -Value $p
        if ($got -ne 'N/A') { throw ("placeholder '{0}' no se normalizo (got '{1}')" -f $p, $got) }
    }
    if ((Get-OemDisplayValue -Value '82K2')   -ne '82K2') { throw 'un modelo real no debe tocarse' }
    if ((Get-OemDisplayValue -Value ' 82K2 ') -ne '82K2') { throw 'deberia trimear' }
    # Match EXACTO: un modelo que contenga la palabra no es un placeholder.
    if ((Get-OemDisplayValue -Value 'Nonetype X1') -ne 'Nonetype X1') { throw 'match parcial: no debe normalizar' }
    if ((Get-OemDisplayValue -Value '' -Fallback '') -ne '') { throw 'el fallback debe ser configurable' }
}

Test-SmokeFunction 'Router' '#28: el banner muestra modelo y Service Tag (handler, no la funcion pura)' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:pctkBannerRows = $null
    function Write-PctkMachineBanner { param([object[]]$Rows, [string]$Tier, [string]$VmLine = '')
        $script:pctkBannerRows = $Rows }

    [PSCustomObject] $mp = [PSCustomObject]@{
        IsWin11 = $true; IsHome = $false; Build = 22631; RamMB = 16384
        GpuNames = @('Intel UHD'); HasIGpuOnly = $true; HasDGpu = $false
        Manufacturer = 'LENOVO'; Tier = 'Mid'; CpuClass = 'Modern'
        Model = '82K2'; SerialNumber = 'PF3ABCDE'
    }
    Show-MachineBanner -MachineProfile $mp
    if ($null -eq $script:pctkBannerRows) { throw 'el banner no rendereo filas' }
    [object[]] $rows = @($script:pctkBannerRows)

    [object[]] $oem = @($rows | Where-Object { $_.Label -eq 'OEM' })
    if ($oem.Count -ne 1) { throw 'falta la fila OEM' }
    if ([string]$oem[0].Value -notmatch '82K2') { throw ('la fila OEM no muestra el modelo (#28): {0}' -f $oem[0].Value) }

    [object[]] $sn = @($rows | Where-Object { $_.Label -eq 'S/N' })
    if ($sn.Count -ne 1) { throw 'falta la fila S/N (#28)' }
    if ([string]$sn[0].Value -ne 'PF3ABCDE') { throw ('S/N incorrecto: {0}' -f $sn[0].Value) }

    # Perfil sparse (sin Model ni SerialNumber): no debe tirar bajo StrictMode.
    $script:pctkBannerRows = $null
    [PSCustomObject] $mpSparse = [PSCustomObject]@{
        IsWin11 = $false; IsHome = $true; Build = 19045; RamMB = 8192
        GpuNames = @(); HasIGpuOnly = $false; HasDGpu = $false; Manufacturer = ''
    }
    Show-MachineBanner -MachineProfile $mpSparse
    [object[]] $rows2 = @($script:pctkBannerRows)
    [object[]] $sn2 = @($rows2 | Where-Object { $_.Label -eq 'S/N' })
    if ($sn2.Count -ne 1)                  { throw 'la fila S/N desaparece con perfil sparse' }
    if ([string]$sn2[0].Value -ne 'N/A')   { throw ('sin serial deberia decir N/A; got {0}' -f $sn2[0].Value) }
}

# ─── #129: el banner respeta el ancho de la ventana (+ nit #54 A) ─────────────
# Gate Sandbox v2.12.0: en conhost de ~120 cols la fila GPU (3 adaptadores) mandaba
# el ancho de la caja y cada linea wrapeaba a 2 filas. Se testea el render REAL
# (no el shadow), con el ancho de ventana shadoweado.

function Get-Smoke129Rows {
    return @(
        @{ Label = 'OS';  Value = 'Win11 25H2 (Build 26200) x64' },
        @{ Label = 'CPU'; Value = 'AMD Ryzen 7 5800H with Radeon Graphics (8C/16T)' },
        @{ Label = 'GPU'; Value = ('NVIDIA GeForce RTX 3050 Laptop GPU | AMD Radeon(TM) Graphics | Microsoft Basic Display Adapter | Intel(R) UHD Graphics 770  [dGPU 4 GB VRAM]') }
    )
}

function Assert-Smoke129Ancho {
    param([string[]] $Lines, [int] $Max, [string] $Ctx)
    [string[]] $plain = @($Lines | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;]*m', '' })
    foreach ($l in $plain) {
        if ($l.Length -gt $Max) { throw ("{0}: linea de {1} cols > {2}: {3}" -f $Ctx, $l.Length, $Max, $l) }
    }
    [string[]] $box = @($plain | Where-Object { $_ -match '^  [╔║╠╚]' })
    if ($box.Count -gt 0) {
        [int[]] $lens = @($box | ForEach-Object { $_.Length } | Select-Object -Unique)
        if ($lens.Count -ne 1) { throw ("{0}: la caja quedo rota, anchos distintos: {1}" -f $Ctx, ($lens -join ',')) }
    }
    $gpu = @($plain | Where-Object { $_ -match 'GPU' -and $_ -notmatch 'PCTk' } | Select-Object -First 1)
    if ($gpu.Count -eq 0) { throw "$Ctx`: no hay fila GPU" }
    if (([string]$gpu[0]).TrimEnd(' ', [char]0x2551) -notmatch '\.\.\.$') { throw ("{0}: la fila GPU no termina en '...': {1}" -f $Ctx, $gpu[0]) }
}

Test-SmokeFunction 'ConsoleTheme' '#129 T-129a banner VT on: ninguna linea pasa ancho-1 y la caja queda entera' {
    $lines = [System.Collections.Generic.List[string]]::new()
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $lines.Add([string]$Object) }
    function Get-PctkConsoleWindowWidth { return 120 }
    [bool] $vtBefore = $script:PctkVT; [bool] $flagBefore = $script:PctkBannerCompact
    try {
        $script:PctkVT = $true; $script:PctkBannerCompact = $false
        Write-PctkMachineBanner -Rows (Get-Smoke129Rows) -Tier 'MID' -VmLine 'VirtualBox'
        Assert-Smoke129Ancho -Lines @($lines) -Max 119 -Ctx 'VT on'
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $flagBefore }
}

Test-SmokeFunction 'ConsoleTheme' '#129 T-129b banner VT off: ninguna linea pasa ancho-1' {
    $lines = [System.Collections.Generic.List[string]]::new()
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $lines.Add([string]$Object) }
    function Get-PctkConsoleWindowWidth { return 120 }
    [bool] $vtBefore = $script:PctkVT; [bool] $flagBefore = $script:PctkBannerCompact
    try {
        $script:PctkVT = $false; $script:PctkBannerCompact = $false
        Write-PctkMachineBanner -Rows (Get-Smoke129Rows) -Tier 'MID' -VmLine 'VirtualBox'
        foreach ($l in @($lines)) { if ($l.Length -gt 119) { throw ("VT off: linea de {0} cols > 119: {1}" -f $l.Length, $l) } }
        if (-not (@($lines) | Where-Object { $_ -match 'GPU' -and $_ -match '\.\.\.$' })) { throw "VT off: la fila GPU no termina en '...'" }
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $flagBefore }
}

Test-SmokeFunction 'ConsoleTheme' '#129 T-129c banner sin ancho medible: la fila larga sale entera (como antes)' {
    $lines = [System.Collections.Generic.List[string]]::new()
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $lines.Add([string]$Object) }
    function Get-PctkConsoleWindowWidth { return 0 }
    [bool] $vtBefore = $script:PctkVT; [bool] $flagBefore = $script:PctkBannerCompact
    try {
        foreach ($vt in @($true, $false)) {
            $script:PctkVT = $vt; $script:PctkBannerCompact = $true; $lines.Clear()
            Write-PctkMachineBanner -Rows (Get-Smoke129Rows) -Tier 'MID'
            if (-not (($lines -join "`n") -match 'Intel\(R\) UHD Graphics 770  \[dGPU 4 GB VRAM\]')) { throw "VT=${vt}: con ancho 0 la fila GPU se recorto" }
            if (($lines -join "`n") -match '\.\.\.') { throw "VT=${vt}: con ancho 0 aparecio '...'" }
        }
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $flagBefore }
}

Test-SmokeFunction 'Router' '#129 handler: Show-MachineBanner con 4 GPUs a 120 cols no pasa ancho-1' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $lines = [System.Collections.Generic.List[string]]::new()
    function Write-Host { param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch] $NoNewline) $lines.Add([string]$Object) }
    function Get-PctkConsoleWindowWidth { return 120 }
    function Get-PctkBannerCim { return [PSCustomObject]@{ Os = $null; Cpu = $null } }
    [PSCustomObject] $mp = [PSCustomObject]@{
        IsWin11 = $true; IsHome = $false; Build = 26200; RamMB = 16384
        GpuNames = @('NVIDIA GeForce RTX 3050 Laptop GPU', 'AMD Radeon(TM) Graphics', 'Microsoft Basic Display Adapter', 'Intel(R) UHD Graphics 770')
        HasIGpuOnly = $false; HasDGpu = $true; DGpuVramMb = 4096
        Manufacturer = 'LENOVO'; Tier = 'Mid'; CpuClass = 'Modern'
        Model = '82K2'; SerialNumber = 'PF3ABCDE'
    }
    [bool] $vtBefore = $script:PctkVT; [bool] $flagBefore = $script:PctkBannerCompact
    try {
        foreach ($vt in @($true, $false)) {
            $script:PctkVT = $vt; $script:PctkBannerCompact = $false; $lines.Clear()
            Show-MachineBanner -MachineProfile $mp
            foreach ($l in @($lines | ForEach-Object { ([string]$_) -replace '\x1b\[[0-9;]*m', '' })) {
                if ($l.Length -gt 119) { throw ("VT={0}: linea de {1} cols > 119: {2}" -f $vt, $l.Length, $l) }
            }
        }
    } finally { $script:PctkVT = $vtBefore; $script:PctkBannerCompact = $flagBefore }
}

Test-SmokeFunction 'DefenderDiag' '#54 nit: AMServiceEnabled apagado NO afirma que hay otro antivirus' {
    $ErrorActionPreference = 'Stop'
    function Get-MpComputerStatus { param($ErrorAction) return [PSCustomObject]@{ AMServiceEnabled = $false } }
    $r = Get-DefenderDiagStatus
    if ($r.Available) { throw 'con AMServiceEnabled=false no deberia estar disponible' }
    if ([string]$r.Reason -match 'otro antivirus') { throw ('el motivo infiere una causa: {0}' -f $r.Reason) }
    if ([string]$r.Reason -notmatch 'AMServiceEnabled') { throw ('el motivo perdio el hecho: {0}' -f $r.Reason) }
}

# ─── #28 (remate): SystemSku + SystemFamily ──────────────────────────────────
# En Lenovo y HP el Model del SMBIOS viene enmascarado ("82K2", "15-fd0xxx") y
# no alcanza para identificar el equipo ni para auto-seleccionar un recipe.

Test-SmokeFunction 'MachineProfile' '#28 Get-ModelDisplayName: Lenovo real, SystemFamily ya viene limpio' {
    # Caso testigo MEDIDO en HW (notebook de Mateo, 2026-08-07).
    [string] $r = Get-ModelDisplayName -Model '82K2' -Family 'IdeaPad Gaming 3 15ACH6' `
                                       -Sku 'LENOVO_MT_82K2_BU_idea_FM_IdeaPad Gaming 3 15ACH6'
    if ($r -ne 'IdeaPad Gaming 3 15ACH6') { throw ('esperaba el nombre comercial; got {0}' -f $r) }
}

Test-SmokeFunction 'MachineProfile' '#28 Get-ModelDisplayName: sin Family cae al _FM_ del SKU' {
    [string] $r = Get-ModelDisplayName -Model '82K2' -Family '' `
                                       -Sku 'LENOVO_MT_82K2_BU_idea_FM_IdeaPad Gaming 3 15ACH6'
    if ($r -ne 'IdeaPad Gaming 3 15ACH6') { throw ('el respaldo del SKU no salio; got {0}' -f $r) }
}

Test-SmokeFunction 'MachineProfile' '#28 Get-ModelDisplayName: sin nada mejor devuelve el Model' {
    foreach ($caso in @(
        @{ M = 'Inspiron 15 3525'; F = '';                       S = ''; E = 'Inspiron 15 3525'; Q = 'Dell, sin family ni sku' },
        @{ M = '82K2';             F = '82K2';                   S = ''; E = '82K2';             Q = 'family que repite el model' },
        @{ M = 'Latitude 5420';    F = 'To Be Filled By O.E.M.'; S = ''; E = 'Latitude 5420';    Q = 'family placeholder del SMBIOS' },
        @{ M = '';                 F = '';                       S = ''; E = '';                 Q = 'todo vacio' }
    )) {
        [string] $r = Get-ModelDisplayName -Model $caso.M -Family $caso.F -Sku $caso.S
        if ($r -ne $caso.E) { throw ('{0}: esperaba "{1}"; got "{2}"' -f $caso.Q, $caso.E, $r) }
    }
}

Test-SmokeFunction 'Router' '#28 el banner muestra el nombre comercial Y el codigo entre parentesis' {
    # El nombre para que el operador sepa que equipo tiene delante; el codigo
    # porque ES lo que se tipea en el soporte del fabricante para sacar despiece.
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:pctkBannerRows = $null
    function Write-PctkMachineBanner { param([object[]]$Rows, [string]$Tier, [string]$VmLine = '')
        $script:pctkBannerRows = $Rows }

    [PSCustomObject] $mp = [PSCustomObject]@{
        IsWin11 = $true; IsHome = $false; Build = 22631; RamMB = 16384
        GpuNames = @('NVIDIA RTX 3050'); HasIGpuOnly = $false; HasDGpu = $true
        Manufacturer = 'LENOVO'; Tier = 'Mid'; CpuClass = 'Modern'
        Model = '82K2'; SerialNumber = 'PF3ABCDE'
        SystemSku = 'LENOVO_MT_82K2_BU_idea_FM_IdeaPad Gaming 3 15ACH6'
        Family    = 'IdeaPad Gaming 3 15ACH6'
    }
    Show-MachineBanner -MachineProfile $mp

    [object[]] $rows = @($script:pctkBannerRows)
    [object[]] $oem  = @($rows | Where-Object { $_.Label -eq 'OEM' })
    if ($oem.Count -ne 1) { throw 'falta la fila OEM' }

    [string] $v = [string] $oem[0].Value
    if ($v -notmatch 'IdeaPad Gaming 3 15ACH6') { throw ('el banner no muestra el nombre comercial: {0}' -f $v) }
    if ($v -notmatch '\(82K2\)') { throw ('el banner perdio el codigo, que es lo que se tipea en el soporte: {0}' -f $v) }
}

Test-SmokeFunction 'ResearchPrompt' '#28 el prompt lleva el nombre comercial y SIGUE sin el Service Tag' {
    # Extiende el canario de arriba: al agregar campos nuevos al prompt, el
    # serial tiene que seguir afuera.
    $ErrorActionPreference = 'Stop'
    [PSCustomObject] $mp = [PSCustomObject]@{
        Manufacturer = 'LENOVO'; Model = '82K2'; SerialNumber = 'PF3ABCDE'
        SystemSku = 'LENOVO_MT_82K2_BU_idea_FM_IdeaPad Gaming 3 15ACH6'
        Family    = 'IdeaPad Gaming 3 15ACH6'
        Tier = 'Mid'; IsLaptop = $true; IsWin11 = $true; IsHome = $false; Build = 22631
    }
    [PSCustomObject] $snap = [PSCustomObject]@{
        ComputerName = 'PC-DEL-CLIENTE'; CPU = [PSCustomObject]@{ Name = 'i5' }
    }
    $r = New-ResearchPrompt -Template Optimization -Snapshot $snap -MachineProfile $mp
    if ($null -eq $r -or -not $r.Success) { throw 'New-ResearchPrompt fallo' }
    try {
        [string] $txt = Get-Content -LiteralPath $r.FilePath -Raw -Encoding UTF8
        if ($txt -notmatch 'IdeaPad Gaming 3 15ACH6') { throw 'el prompt no lleva el nombre comercial (#28)' }
        if ($txt -notmatch '82K2')                    { throw 'el prompt perdio el codigo del modelo' }
        if ($txt -match 'PF3ABCDE') { throw 'FUGA: el Service Tag salio en el prompt que se pega en un LLM externo' }
    } finally {
        Remove-Item -LiteralPath $r.FilePath -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'MachineProfile' '#28 el perfil expone SystemSku y Family' {
    $ErrorActionPreference = 'Stop'
    [object] $mp = Get-MachineProfile
    foreach ($campo in @('Model', 'SerialNumber', 'SystemSku', 'Family')) {
        if ($null -eq $mp.PSObject.Properties[$campo]) {
            throw ('falta el campo {0} en el machine profile' -f $campo)
        }
    }
}

Test-SmokeFunction 'ResearchPrompt' '#28: el prompt [R] lleva el modelo y NUNCA el Service Tag' {
    # El texto del [R] se copia al portapapeles para pegarlo en un LLM de terceros.
    # El modelo lo comparten millones de equipos; el serial identifica el del
    # cliente. Este canario existe para que nadie lo agregue "por completitud".
    $ErrorActionPreference = 'Stop'
    [PSCustomObject] $mp = [PSCustomObject]@{
        Manufacturer = 'LENOVO'; Model = '82K2'; SerialNumber = 'PF3ABCDE'
        Tier = 'Mid'; IsLaptop = $true; IsWin11 = $true; IsHome = $false; Build = 22631
    }
    [PSCustomObject] $snap = [PSCustomObject]@{
        ComputerName = 'PC-DEL-CLIENTE'; CPU = [PSCustomObject]@{ Name = 'i5' }
    }
    $r = New-ResearchPrompt -Template Optimization -Snapshot $snap -MachineProfile $mp
    if ($null -eq $r -or -not $r.Success) { throw 'New-ResearchPrompt fallo' }
    try {
        [string] $txt = Get-Content -LiteralPath $r.FilePath -Raw -Encoding UTF8
        if ($txt -notmatch '82K2')     { throw 'el prompt no lleva el modelo (#28)' }
        if ($txt -match 'PF3ABCDE')    { throw 'FUGA: el Service Tag salio en el prompt que se pega en un LLM externo' }
    } finally {
        Remove-Item -LiteralPath $r.FilePath -Force -ErrorAction SilentlyContinue
    }
}

# ─── #41: el bundle del [L] sube solo al CRM ──────────────────────────────────
# La regla que estos tests protegen es UNA: esto nunca traba el cierre de un
# service. Por eso casi todos afirman "no tiro y devolvio algo", no "funciono".

Test-SmokeFunction 'CrmUpload' 'el codigo de conexion se parsea y se rechaza lo dudoso' {
    $ok = ConvertFrom-CrmConnectionString -Text 'https://pctk-crm.ejemplo.workers.dev|UNTOKEN'
    if (-not $ok.Ok) { throw ('un codigo valido fue rechazado: {0}' -f $ok.Error) }
    if ($ok.Url -ne 'https://pctk-crm.ejemplo.workers.dev') { throw ('url mal parseada: {0}' -f $ok.Url) }
    if ($ok.Token -ne 'UNTOKEN') { throw 'token mal parseado' }

    # La barra de sobra se saca: si no, el endpoint queda con doble barra.
    $conBarra = ConvertFrom-CrmConnectionString -Text 'https://x.dev/|T'
    if ($conBarra.Url -ne 'https://x.dev') { throw ('no limpio la barra final: {0}' -f $conBarra.Url) }

    # http NO: el token viaja en una cabecera y en la casa de un cliente el que
    # esta en el medio puede ser cualquiera.
    if ((ConvertFrom-CrmConnectionString -Text 'http://x.dev|T').Ok) { throw 'acepto http' }
    if ((ConvertFrom-CrmConnectionString -Text 'https://x.dev').Ok)  { throw 'acepto un codigo sin token' }
    if ((ConvertFrom-CrmConnectionString -Text 'https://x.dev|').Ok) { throw 'acepto token vacio' }
    if ((ConvertFrom-CrmConnectionString -Text '').Ok)               { throw 'acepto vacio' }
}

Test-SmokeFunction 'CrmUpload' 'el id del bundle sale del nombre del ZIP y es estable' {
    # Estable = reintentar sube el MISMO id y el CRM contesta "ya lo tenia" en vez
    # de guardar una segunda copia. Con un id al azar, decir que no y subirlo
    # despues dejaria dos bundles iguales.
    [string] $a = Get-BundleUploadId -ZipPath 'C:\x\HOST_20260801-021500_cierre.zip'
    [string] $b = Get-BundleUploadId -ZipPath 'C:\otra\ruta\HOST_20260801-021500_cierre.zip'
    if ($a -ne $b) { throw 'el mismo nombre dio dos ids distintos' }
    if ($a -ne 'HOST_20260801-021500_cierre') { throw ('id inesperado: {0}' -f $a) }

    # Lo que el CRM descartaria de un id no puede quedar acá: si se fuera del
    # lado del servidor, dos ZIP distintos podrian colapsar en el mismo id.
    [string] $raro = Get-BundleUploadId -ZipPath 'C:\x\..\PC del cliente (1).zip'
    if ($raro -match '[^A-Za-z0-9._-]') { throw ('quedaron caracteres que el CRM tira: {0}' -f $raro) }
    if ($raro -match '\.\.')            { throw ('quedo un ".." adentro: {0}' -f $raro) }
}

Test-SmokeFunction 'CrmUpload' 'la config va y vuelve, y un JSON roto no tira' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-crm-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        $null = New-Item -ItemType Directory -Path $tmp -Force

        if ($null -ne (Get-CrmConfig -OutputRootOverride $tmp)) { throw 'devolvio config donde no hay nada' }

        if (-not (Save-CrmConfig -Url 'https://x.dev' -Token 'TOK' -OutputRootOverride $tmp)) {
            throw 'Save-CrmConfig dijo que no pudo guardar'
        }
        $leida = Get-CrmConfig -OutputRootOverride $tmp
        if ($null -eq $leida)          { throw 'no releyo lo que acababa de guardar' }
        if ($leida.Token -ne 'TOK')    { throw 'el token no sobrevivio la vuelta' }

        # Un archivo corrupto tiene que dar $null y seguir, no tirar: si tirara,
        # un crm.json roto impediria cerrar un service.
        Set-Content -LiteralPath (Get-CrmConfigPath -OutputRootOverride $tmp) -Value '{ esto no es json' -Encoding UTF8
        if ($null -ne (Get-CrmConfig -OutputRootOverride $tmp)) { throw 'un JSON roto paso como config valida' }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'Send-BundleToCrm nunca tira: ni sin archivo ni sin servidor' {
    $sinArchivo = Send-BundleToCrm -ZipPath 'C:\no\existe\nada.zip' -Url 'https://x.dev' -Token 'T'
    if ($null -eq $sinArchivo)  { throw 'devolvio $null en vez de un resultado' }
    if ($sinArchivo.Ok)         { throw 'dijo que subio un archivo que no existe' }

    # Servidor inalcanzable (puerto 1 de loopback = conexion rechazada al toque).
    # Es el caso de la PC de un cliente sin internet, que tiene que terminar en un
    # aviso legible y no en una excepcion que corte el cierre del service.
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'contenido de prueba' -Encoding ASCII
        $sinRed = Send-BundleToCrm -ZipPath $zip -Url 'https://127.0.0.1:1' -Token 'T' -TimeoutSeconds 5
        if ($null -eq $sinRed) { throw 'devolvio $null con el servidor caido' }
        if ($sinRed.Ok)        { throw 'dijo que subio con el servidor caido' }
        if ([string]::IsNullOrWhiteSpace($sinRed.Message)) { throw 'fallo sin decir por que' }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'un 200 con HTML NO cuenta como subido (falso exito)' {
    # LA REGRESION QUE ESTE TEST CUIDA, cazada el 2026-08-01 probando contra el
    # CRM real: .NET sigue las redirecciones solo. Si la ruta de subida quedara
    # detras de Cloudflare Access, el 302 al login se seguiria hasta la pantalla
    # de Cloudflare, que contesta 200 con HTML -- y la version anterior de esto
    # tomaba cualquier 2xx como exito. O sea que le habria dicho al operador
    # "el paquete ya esta en el CRM" sin haber subido nada. Decir que algo se
    # guardo cuando no se guardo es peor que fallar: se descubre cuando vas a
    # buscar el bundle y no esta.
    $login = ConvertFrom-CrmRespuesta -Code 200 -Cuerpo '<html><body>Sign in with Google</body></html>'
    if ($login.Confirmado) { throw 'una pantalla de login paso como subida exitosa' }

    $vacio = ConvertFrom-CrmRespuesta -Code 200 -Cuerpo ''
    if ($vacio.Confirmado) { throw 'una respuesta vacia paso como subida exitosa' }

    $sinOk = ConvertFrom-CrmRespuesta -Code 200 -Cuerpo '{"algo":"otra cosa"}'
    if ($sinOk.Confirmado) { throw 'un JSON sin ok paso como subida exitosa' }

    $redir = ConvertFrom-CrmRespuesta -Code 302 -Cuerpo '{"ok":true}'
    if ($redir.Confirmado) { throw 'un 302 paso como subida exitosa' }

    # Y lo que SI tiene que pasar, con su detalle.
    $bueno = ConvertFrom-CrmRespuesta -Code 201 -Cuerpo '{"ok":true,"clave":"bundles/2026/08/x.zip","duplicado":false}'
    if (-not $bueno.Confirmado)                        { throw 'una subida buena no se reconocio' }
    if ($bueno.Key -ne 'bundles/2026/08/x.zip')        { throw 'perdio la clave' }
    if ($bueno.Duplicate)                              { throw 'marco duplicado una subida nueva' }

    $rep = ConvertFrom-CrmRespuesta -Code 200 -Cuerpo '{"ok":true,"clave":"k","duplicado":true}'
    if (-not $rep.Confirmado) { throw 'un reintento valido no se reconocio' }
    if (-not $rep.Duplicate)  { throw 'no marco el reintento como duplicado' }
}

Test-SmokeFunction 'CrmUpload' 'el aviso de "quedo detras del login" se entiende' {
    # El error mas confuso posible: parece del toolkit y es del servidor.
    [string] $m = Get-CrmMensajeDeRespuestaRara -Code 302 -Cuerpo ''
    if ($m -notmatch 'login')  { throw ('el mensaje no nombra el login: {0}' -f $m) }
    if ($m -notmatch 'Access') { throw ('el mensaje no dice donde mirar: {0}' -f $m) }

    # Si el CRM se tomo el trabajo de explicar el rechazo, gana su mensaje.
    [string] $propio = Get-CrmMensajeDeRespuestaRara -Code 401 -Cuerpo '{"error":"Token de subida invalido o dado de baja."}'
    if ($propio -ne 'Token de subida invalido o dado de baja.') { throw ('piso el mensaje del CRM: {0}' -f $propio) }
}

Test-SmokeFunction 'CrmUpload' 'decir que NO no intenta nada' {
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'contenido' -Encoding ASCII
        function Test-PctkInteractiveConsole { $true }
        function Read-Host { param([string] $Prompt) 'n' }

        $r = Invoke-CrmUploadOffer -ZipPath $zip
        if ($r.Intentado) { throw 'intento subir despues de que el operador dijo que no' }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'en consola no interactiva se saltea sin preguntar' {
    # Un Read-Host en un gate automatizado cuelga el proceso esperando a nadie.
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'contenido' -Encoding ASCII
        function Test-PctkInteractiveConsole { $false }
        function Read-Host { param([string] $Prompt) throw 'pregunto en una consola no interactiva' }

        $r = Invoke-CrmUploadOffer -ZipPath $zip
        if ($r.Motivo -ne 'no-interactiva') { throw ('motivo inesperado: {0}' -f $r.Motivo) }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'el HANDLER del [L] ofrece subir y no desinstala nada' {
    # Este es el test que importa: entra por Invoke-ServiceClose, el mismo camino
    # que corre cuando el operador aprieta [L]. Probar Invoke-CrmUploadOffer suelta
    # dejaria sin ejercitar el cableado, que es donde viven los bugs que llegan a
    # produccion (leccion del [A][5] D de v2.3.0: helpers verdes, wiring roto).
    #
    # SE SHADOWEA Send-BundleToCrm, Y NO ES OPCIONAL. Sin eso este test SUBE UN
    # PAQUETE AL CRM DE VERDAD en cuanto la PC donde corre el smoke tenga la
    # conexion configurada -- que es justo lo que pasa en la PC de Mateo desde el
    # 2026-08-01. El dia que se escribio, su PC todavia no la tenia y el test
    # pasaba por el camino de "codigo invalido"; el mismo test, sin tocar una
    # linea, se volvio peligroso solo. Un test que muta produccion segun el estado
    # de la maquina donde corre no es un test.
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'contenido' -Encoding ASCII

        function Invoke-CloseService { [PSCustomObject]@{ Status = 'OK'; ZipPath = $zip } }
        function Test-PctkInteractiveConsole { $true }
        function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
        # Sin paquete pendiente: se ejercita el camino normal (empaquetar y ofrecer).
        function Get-BundlePendienteDeSubir { $null }
        function Send-BundleToCrm { throw 'el smoke intento SUBIR ALGO A LA RED' }
        function Read-Host { param([string] $Prompt) 'S' }

        [bool] $r = Invoke-ServiceClose
        if ($r) { throw 'Invoke-ServiceClose devolvio $true: habria cerrado PCTk para desinstalar' }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'con un paquete sin subir, el [L] ofrece ESE y no arma otro' {
    # El caso de campo del 2026-08-01: la subida no salio, el operador apreto [L]
    # otra vez y quedaron dos ZIP a 41 segundos uno del otro en el Escritorio del
    # cliente -- con la proteccion anti-duplicados del CRM sin poder ayudar,
    # porque el identificador sale del nombre del archivo.
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41p-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'el paquete que quedo sin subir' -Encoding ASCII
        $script:subidoDe = ''

        # #48: el paquete es de hace 7 dias, y ESO tiene que estar en pantalla
        # (no solo el nombre del archivo con la fecha embebida).
        $script:enPantalla = @()
        [string] $hace7 = (Get-Date).AddDays(-7).ToString('yyyy-MM-ddTHH:mm:sszzz')

        function Get-BundlePendienteDeSubir { [PSCustomObject]@{ ZipPath = $zip; ClosedAt = $hace7 } }
        function Write-PctkWarn { param([string] $Message) $script:enPantalla += $Message }
        function Write-PctkHint { param([string] $Message) $script:enPantalla += $Message }
        function Invoke-CrmUploadOffer { param([string] $ZipPath, [string] $OutputRootOverride = '', [switch] $YaConfirmado)
            $script:subidoDe = $ZipPath
            return [PSCustomObject]@{ Intentado = $true; Ok = $true; Motivo = '' } }
        function Invoke-CloseService { throw 'RE-EMPAQUETO teniendo un paquete sin subir' }
        function Invoke-ExportClientLogs { throw 'RE-EMPAQUETO teniendo un paquete sin subir' }
        function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
        function Read-Host { param([string] $Prompt) 'S' }

        [bool] $r = Invoke-ServiceClose
        if ($r) { throw 'Invoke-ServiceClose devolvio $true' }
        if ($script:subidoDe -ne $zip) {
            throw ('subio otra cosa (o nada): "{0}"' -f $script:subidoDe)
        }

        # #48 por el handler, no por el helper suelto (regla del repo).
        [string] $todo = $script:enPantalla -join ' | '
        if ($todo -notmatch 'hace 7 dias') { throw ('la edad del paquete no salio en pantalla: {0}' -f $todo) }
        if ($todo -notmatch 'NO se arma un paquete nuevo') { throw ('no avisa que aceptar termina ahi: {0}' -f $todo) }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' 'decir que NO al pendiente vuelve a empaquetar (no se decide por el operador)' {
    [string] $zip = Join-Path $env:TEMP ('pctk-smoke-41n-{0}.zip' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        Set-Content -LiteralPath $zip -Value 'viejo' -Encoding ASCII
        $script:empaqueto = $false

        function Get-BundlePendienteDeSubir { [PSCustomObject]@{ ZipPath = $zip; ClosedAt = '' } }
        function Invoke-CloseService { $script:empaqueto = $true; [PSCustomObject]@{ Status = 'OK'; ZipPath = $zip } }
        function Test-PctkInteractiveConsole { $false }   # sin preguntas de subida
        function Invoke-UninstallToolkit { throw 'lanzo el DESINSTALADOR' }
        function Send-BundleToCrm { throw 'el smoke intento SUBIR ALGO A LA RED' }
        # 'N' al pendiente, y despues 'N' a "dejar PCTk instalado" seria desinstalar:
        # por eso el segundo prompt responde 'S'. El contador dice cual es cual.
        $script:prompts = 0
        function Read-Host { param([string] $Prompt) $script:prompts++; if ($script:prompts -eq 1) { 'N' } else { 'S' } }

        $null = Invoke-ServiceClose
        if (-not $script:empaqueto) { throw 'dijo que no al pendiente y tampoco empaqueto: se quedo sin hacer nada' }
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' '#142: un ZIP que el CRM rechazo (422) el [L] no lo vuelve a ofrecer' {
    # El defecto: el CRM valida el ZIP desde #110 y contesta 422 si llego roto o
    # truncado. Ese ZIP seguia figurando como "pendiente" y el [L] lo ofrecia en
    # CADA cierre, para siempre, hasta que alguien armara otro a mano.
    #
    # Corre por el HANDLER (Invoke-ServiceClose) con el marcador REAL en disco:
    # Get-BundlePendienteDeSubir, Invoke-CrmUploadOffer y la marca son los de
    # produccion. Lo unico shadoweado es el borde: la red (Send-BundleToCrm), la
    # conexion guardada, el teclado y la ruta del marcador (a una carpeta temporal,
    # para no tocar el output\state del toolkit donde corre el smoke).
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-142-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    # El nombre NO puede contener las palabras que se buscan en pantalla
    # ('roto', 'nuevo'): se imprime el nombre del ZIP y el assert pasaria solo.
    [string] $zip = Join-Path $tmp 'paquete-422.zip'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'output\state') -Force
        Set-Content -LiteralPath $zip -Value 'zip truncado' -Encoding ASCII
        $null = Set-LastBundleMarker -ZipPath $zip -OutputRootOverride $tmp

        function Get-LastBundleMarkerPath { param([string] $OutputRootOverride = '') Join-Path $tmp 'output\state\last-bundle.json' }
        function Get-CrmConfig { param([string] $OutputRootOverride = '') [PSCustomObject]@{ Url = 'https://crm.invalid'; Token = 't' } }
        $script:envios = 0
        function Send-BundleToCrm { param([string] $ZipPath, [string] $Url, [string] $Token)
            $script:envios++
            [PSCustomObject]@{ Ok = $false; Duplicate = $false; Key = ''; StatusCode = 422
                               Message = 'El paquete llego incompleto o no es un ZIP valido.' } }
        function Write-ActionAudit { param([string] $Action, [string] $Status, [string] $Summary) }
        function Test-PctkInteractiveConsole { $true }
        $script:enPantalla = @()
        function Write-PctkWarn { param([string] $Message) $script:enPantalla += $Message }
        function Write-PctkHint { param([string] $Message) $script:enPantalla += $Message }
        $script:empaqueto = 0
        # 'ERROR' para que el handler corte ahi: lo que se mide es QUE fue a armar uno nuevo.
        function Invoke-CloseService { $script:empaqueto++; [PSCustomObject]@{ Status = 'ERROR' } }
        function Invoke-ExportClientLogs { throw 'fue por el camino viejo de empaquetar' }
        function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
        function Read-Host { param([string] $Prompt) 'S' }

        # ── Primera pasada: se ofrece el pendiente, se sube, el CRM lo rechaza ──
        $null = Invoke-ServiceClose
        if ($script:envios -ne 1) { throw ('primera pasada: se esperaba 1 envio, hubo {0}' -f $script:envios) }

        [string] $todo = $script:enPantalla -join ' | '
        if ($todo -notmatch 'roto')        { throw ('no le dice al operador que el paquete esta roto: {0}' -f $todo) }
        if ($todo -notmatch 'uno nuevo')   { throw ('no le dice que hay que armar uno nuevo: {0}' -f $todo) }
        if ($script:empaqueto -ne 1)       { throw 'despues del rechazo no siguio a armar un paquete nuevo' }
        if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) { throw 'borro el ZIP rechazado (tiene que quedar como evidencia)' }

        # ── Segunda pasada: ese ZIP ya NO es pendiente ──
        $script:enPantalla = @()
        $script:empaqueto  = 0
        $null = Invoke-ServiceClose
        if ($script:envios -ne 1) { throw ('segunda pasada: volvio a ofrecer y subir el ZIP rechazado ({0} envios)' -f $script:envios) }
        if (($script:enPantalla -join ' | ') -match 'todavia no subiste') { throw 'segunda pasada: lo volvio a ofrecer como pendiente' }
        if ($script:empaqueto -ne 1) { throw 'segunda pasada: no fue derecho a armar un paquete nuevo' }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' '#144: con pendiente, el [L] pregunta UNA sola vez si subir (y el cierre normal tambien)' {
    # El defecto: el handler preguntaba "Subir ESE en vez de armar otro?" y, con
    # el si, Invoke-CrmUploadOffer volvia a preguntar "Subir el paquete al CRM?".
    # Dos preguntas para una sola decision.
    #
    # Corre por el HANDLER (Invoke-ServiceClose) en los dos caminos: con un
    # pendiente (el del bug) y sin pendiente (paquete recien armado: tiene que
    # seguir preguntando UNA vez, porque ahi nadie pregunto antes). El teclado
    # anota cada pregunta; la red es un doble que cuenta y no sale a ningun lado.
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-144-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    [string] $zip = Join-Path $tmp 'paquete.zip'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'output\state') -Force
        Set-Content -LiteralPath $zip -Value 'zip sano' -Encoding ASCII

        function Get-LastBundleMarkerPath { param([string] $OutputRootOverride = '') Join-Path $tmp 'output\state\last-bundle.json' }
        function Get-CrmConfig { param([string] $OutputRootOverride = '') [PSCustomObject]@{ Url = 'https://crm.invalid'; Token = 't' } }
        $script:envios = 0
        function Send-BundleToCrm { param([string] $ZipPath, [string] $Url, [string] $Token)
            $script:envios++
            [PSCustomObject]@{ Ok = $true; Duplicate = $false; Key = 'k'; StatusCode = 201; Message = '' } }
        # Y si algo esquivara el doble de arriba, que tampoco llegue a la red.
        function Invoke-WebRequest { throw 'el smoke intento SALIR A LA RED' }
        function Invoke-RestMethod { throw 'el smoke intento SALIR A LA RED' }
        function Write-ActionAudit { param([string] $Action, [string] $Status, [string] $Summary) }
        function Test-PctkInteractiveConsole { $true }
        function Write-PctkWarn { param([string] $Message) }
        function Write-PctkHint { param([string] $Message) }
        function Write-PctkOk   { param([string] $Message) }
        function Write-PctkWork { param([string] $Message) }
        function Invoke-ExportClientLogs { throw 'fue por el camino viejo de empaquetar' }
        function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
        # 'S' a todo: a subir y a "dejar PCTk instalado" (o sea, no desinstalar).
        $script:preguntas = New-Object System.Collections.Generic.List[string]
        function Read-Host { param([string] $Prompt) $script:preguntas.Add($Prompt); 'S' }

        # ── Con pendiente: una sola pregunta de subir, y la subida sale igual ──
        $null = Set-LastBundleMarker -ZipPath $zip -OutputRootOverride $tmp
        function Invoke-CloseService { throw 'con el si al pendiente igual armo un paquete nuevo' }

        $null = Invoke-ServiceClose
        [string[]] $deSubir = @($script:preguntas | Where-Object { $_ -match 'Subir' })
        if ($deSubir.Count -ne 1) {
            throw ('con pendiente pregunto {0} veces si subir: {1}' -f $deSubir.Count, ($deSubir -join ' | '))
        }
        if ($script:envios -ne 1) { throw ('con pendiente: se esperaba 1 subida, hubo {0}' -f $script:envios) }

        # ── Sin pendiente (paquete recien armado): sigue preguntando UNA vez ──
        $script:preguntas.Clear()
        $script:envios = 0
        function Get-BundlePendienteDeSubir { param([string] $OutputRootOverride = '') $null }
        function Invoke-CloseService { [PSCustomObject]@{ Status = 'OK'; ZipPath = $zip } }

        $null = Invoke-ServiceClose
        $deSubir = @($script:preguntas | Where-Object { $_ -match 'Subir' })
        if ($deSubir.Count -ne 1) {
            throw ('sin pendiente pregunto {0} veces si subir (tiene que ser 1): {1}' -f $deSubir.Count, ($deSubir -join ' | '))
        }
        if ($script:envios -ne 1) { throw ('sin pendiente: se esperaba 1 subida, hubo {0}' -f $script:envios) }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'CrmUpload' '#142: un 500 o la red caida NO marcan el ZIP como rechazado (son reintentables)' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-142r-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    [string] $zip = Join-Path $tmp 'paquete.zip'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'output\state') -Force
        Set-Content -LiteralPath $zip -Value 'zip sano' -Encoding ASCII

        function Get-LastBundleMarkerPath { param([string] $OutputRootOverride = '') Join-Path $tmp 'output\state\last-bundle.json' }
        function Get-CrmConfig { param([string] $OutputRootOverride = '') [PSCustomObject]@{ Url = 'https://crm.invalid'; Token = 't' } }
        function Write-ActionAudit { param([string] $Action, [string] $Status, [string] $Summary) }
        function Test-PctkInteractiveConsole { $true }
        function Write-PctkWarn { param([string] $Message) }
        function Write-PctkHint { param([string] $Message) }
        function Invoke-CloseService { throw 'RE-EMPAQUETO por un fallo reintentable' }
        function Invoke-ExportClientLogs { throw 'RE-EMPAQUETO por un fallo reintentable' }
        function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
        function Read-Host { param([string] $Prompt) 'S' }

        # 500 = el servidor se cayo; 0 = no se llego (sin internet); 302 = login de Access.
        foreach ($code in @(500, 0, 302)) {
            $null = Set-LastBundleMarker -ZipPath $zip -OutputRootOverride $tmp
            $script:codigo = $code
            function Send-BundleToCrm { param([string] $ZipPath, [string] $Url, [string] $Token)
                [PSCustomObject]@{ Ok = $false; Duplicate = $false; Key = ''; StatusCode = $script:codigo
                                   Message = 'fallo reintentable' } }

            $null = Invoke-ServiceClose
            $p = Get-BundlePendienteDeSubir -OutputRootOverride $tmp
            if ($null -eq $p) { throw ('con codigo {0} el ZIP dejo de ser pendiente: se pierde el reintento' -f $code) }
            if ($p.ZipPath -ne $zip) { throw ('con codigo {0} el pendiente cambio de ruta' -f $code) }
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' 'el marcador distingue "hecho" de "subido"' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-mk-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    [string] $zip = Join-Path $tmp 'paquete.zip'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'output\state') -Force
        Set-Content -LiteralPath $zip -Value 'x' -Encoding ASCII

        $null = Set-LastBundleMarker -ZipPath $zip -OutputRootOverride $tmp
        $p = Get-BundlePendienteDeSubir -OutputRootOverride $tmp
        if ($null -eq $p) { throw 'un paquete recien hecho y sin subir tiene que figurar como pendiente' }
        if ($p.ZipPath -ne $zip) { throw 'devolvio otra ruta' }

        if (-not (Set-BundleUploadedMarker -OutputRootOverride $tmp)) { throw 'no pudo anotar la subida' }
        if ($null -ne (Get-BundlePendienteDeSubir -OutputRootOverride $tmp)) {
            throw 'sigue figurando como pendiente despues de subirlo'
        }

        # Anotar la subida NO puede romper lo que el [U] lee del mismo archivo.
        $m = Get-LastBundleMarker -OutputRootOverride $tmp
        if ([string]$m.zip_path -ne $zip)                { throw 'se perdio zip_path' }
        if ([string]$m.hostname -ne $env:COMPUTERNAME)   { throw 'se perdio hostname' }
        if ([string]::IsNullOrWhiteSpace([string]$m.closed_at)) { throw 'se perdio closed_at' }
        if (-not (Test-BundleAlreadyTaken -OutputRootOverride $tmp)) { throw 'el [U] dejo de ver el marcador' }

        # Si el ZIP ya no esta (el operador se lo llevo y lo borro), no se ofrece
        # subir un archivo que no existe.
        $null = Set-LastBundleMarker -ZipPath $zip -OutputRootOverride $tmp
        Remove-Item -LiteralPath $zip -Force
        if ($null -ne (Get-BundlePendienteDeSubir -OutputRootOverride $tmp)) {
            throw 'ofrecio subir un ZIP que ya no esta'
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' '#142: el rechazo marca SOLO ese ZIP y no rompe lo que lee el [U]' {
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-142m-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    [string] $viejo = Join-Path $tmp 'viejo.zip'
    [string] $nuevo = Join-Path $tmp 'nuevo.zip'
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'output\state') -Force
        Set-Content -LiteralPath $viejo -Value 'x' -Encoding ASCII
        Set-Content -LiteralPath $nuevo -Value 'y' -Encoding ASCII

        # Entre medio se armo otro paquete: el rechazo del viejo no tapa al nuevo.
        $null = Set-LastBundleMarker -ZipPath $nuevo -OutputRootOverride $tmp
        if (Set-BundleRejectedMarker -ZipPath $viejo -OutputRootOverride $tmp) { throw 'marco como rechazado un ZIP que no es el del marcador' }
        if ($null -eq (Get-BundlePendienteDeSubir -OutputRootOverride $tmp)) { throw 'el rechazo de otro ZIP tapo al pendiente actual' }

        if (-not (Set-BundleRejectedMarker -ZipPath $nuevo -OutputRootOverride $tmp)) { throw 'no pudo anotar el rechazo' }
        if ($null -ne (Get-BundlePendienteDeSubir -OutputRootOverride $tmp)) { throw 'rechazado y sigue pendiente' }

        $m = Get-LastBundleMarker -OutputRootOverride $tmp
        if ([string]$m.zip_path -ne $nuevo) { throw 'se perdio zip_path' }
        if (-not (Test-BundleAlreadyTaken -OutputRootOverride $tmp)) { throw 'el [U] dejo de ver el marcador' }
        if (-not (Test-Path -LiteralPath $nuevo -PathType Leaf)) { throw 'borro el ZIP rechazado' }

        # Un paquete nuevo arranca limpio: la marca no se hereda.
        $null = Set-LastBundleMarker -ZipPath $viejo -OutputRootOverride $tmp
        if ($null -eq (Get-BundlePendienteDeSubir -OutputRootOverride $tmp)) { throw 'el paquete nuevo heredo el rechazo del anterior' }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'ServiceState' '#48: la edad del paquete pendiente se dice en criollo' {
    # Casos borde del helper (el camino por el handler ya se prueba arriba).
    [datetime] $hoy = [datetime]'2026-08-08'

    [string] $d = Get-BundlePendienteDescripcion -ClosedAt '2026-08-01T02:54:30-03:00' -Ahora $hoy
    if ($d -notmatch 'del 01/08' -or $d -notmatch 'hace 7 dias') { throw ('7 dias: "{0}"' -f $d) }

    $d = Get-BundlePendienteDescripcion -ClosedAt '2026-08-08T09:00:00-03:00' -Ahora $hoy
    if ($d -notmatch 'HOY') { throw ('hoy: "{0}"' -f $d) }

    $d = Get-BundlePendienteDescripcion -ClosedAt '2026-08-07T23:59:00-03:00' -Ahora $hoy
    if ($d -notmatch 'AYER') { throw ('ayer: "{0}"' -f $d) }

    # Sin fecha o con basura: NADA, no una edad inventada.
    if ((Get-BundlePendienteDescripcion -ClosedAt '') -ne '')          { throw 'sin fecha tiene que callar' }
    if ((Get-BundlePendienteDescripcion -ClosedAt 'no-es-fecha') -ne '') { throw 'con basura tiene que callar' }
}

Test-SmokeFunction 'CrmUpload' 'el [L] sigue cableado a la subida (no se desconecto sin querer)' {
    # Chequeo por AST, no por texto: busca la llamada de verdad adentro de
    # Invoke-ServiceClose. Si alguien saca esa linea, el [L] vuelve a dejar el ZIP
    # en el Escritorio y nadie se entera hasta que Mateo lo note en un cliente.
    [string] $routerPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'core\Router.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($routerPath, [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $n.Name -eq 'Invoke-ServiceClose' }, $true)
    if ($null -eq $fn) { throw 'no encontre Invoke-ServiceClose en Router.ps1' }

    $llamada = $fn.Find({ param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -and
        $n.GetCommandName() -eq 'Invoke-CrmUploadOffer' }, $true)
    if ($null -eq $llamada) { throw 'Invoke-ServiceClose ya no llama a Invoke-CrmUploadOffer' }
}

# ─── #160 T1: el [L] manda los datos del service con el paquete (datos.json) ──
# Todo por los HANDLERS ([L] = Invoke-CloseService / Invoke-ServiceClose) sobre una
# raiz temporal propia. El segundo pedido corre contra un servidor HTTP REAL en
# localhost. Ningun dato real: nombres, rutas e ids inventados.
function New-T1Root {
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-t1-' + [guid]::NewGuid().ToString('N'))
    foreach ($d in @('output\snapshots', 'output\state', 'output\audit', 'modules', 'zip')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $root $d) -Force
    }
    return $root
}
function Invoke-T1 {
    param([scriptblock] $Body)
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = New-T1Root
    try { & $Body $root } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
function Add-T1Snap {
    param([string] $Root, [string] $Name, [string] $Stamp, [datetime] $Write, [hashtable] $Extra = @{})
    $obj = [ordered]@{
        Timestamp = $Stamp; ComputerName = 'PC-T1'
        CPU = [ordered]@{ Name = 'CPU-' + $Name; Cores = 8; Threads = 16 }
        RamTotalGb = 16.0
        RamSlots = @([ordered]@{ Slot = 'DIMM0'; CapacityGb = 16; SpeedMhz = 3200 })
        Disks = @([ordered]@{ Name = 'Disco inventado'; SizeGb = 480; MediaType = 'SSD'; HealthStatus = 'Healthy' })
        Volumes = @(); Services = [ordered]@{ RunningCount = 10; BloatRunning = @() }
        StartupCount = 5; MultipleAvProblem = $false; UptimeHours = 5.0; Battery = $null
        TopProcesses = @([ordered]@{ Name = 'secreto-de-uso'; WorkingSetMb = 1 })
        Steam = [ordered]@{ Installed = $true }
        MachineIds = [ordered]@{ BoardUuid = '11111111-2222-3333-4444-555555555555'; MachineGuid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' }
    }
    foreach ($k in $Extra.Keys) { $obj[$k] = $Extra[$k] }
    [string] $p = Join-Path $Root ('output\snapshots\' + $Name)
    ($obj | ConvertTo-Json -Depth 8) | Out-File -LiteralPath $p -Encoding UTF8
    (Microsoft.PowerShell.Management\Get-Item -LiteralPath $p).LastWriteTime = $Write
}
function Add-T1Audit {
    param([string] $Root, [string] $Day, [string] $Time, [string] $Action, [string] $Status = 'Success', [string] $Summary = '', [object] $Details = $null)
    $e = [ordered]@{ Timestamp = ('{0}T{1}-03:00' -f $Day, $Time); Action = $Action; Status = $Status; Summary = $Summary; Details = $Details }
    [System.IO.File]::AppendAllText((Join-Path $Root ('output\audit\{0}.jsonl' -f $Day)),
        (($e | ConvertTo-Json -Compress -Depth 8) + "`r`n"), (New-Object System.Text.UTF8Encoding $false))
}
function New-T1Profile {
    param([string[]] $Advisories = @('aviso unico'))
    return [PSCustomObject]@{
        Tier = 'Mid'; DGpuVramMb = 6144; RamConfiguredMhz = 2933; Hags = 'On'; Advisories = $Advisories
        Win11Readiness = [PSCustomObject]@{ Veredicto = 'apto'; Motivo = ''; WindowsVersion = 'Windows 10'
            Items = [object[]] @([PSCustomObject]@{ Id = 'CPU'; Estado = 'si' }); Alertas = [object[]] @(); Cppc = 'no verificable'
            PxHlpa64 = 'no'; Facts = [PSCustomObject]@{ SecretoDeFacts = 'no-debe-viajar' } }
    }
}
function Read-T1ZipEntry {
    param([string] $Zip, [string] $Name)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $za = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($e in $za.Entries) {
            if ($e.FullName -ne $Name) { continue }
            $ms = New-Object System.IO.MemoryStream
            $s = $e.Open()
            try { $s.CopyTo($ms) } finally { $s.Dispose() }
            return ,($ms.ToArray())
        }
    } finally { $za.Dispose() }
    return $null
}
# Handler del [L] (Invoke-CloseService) con Compare-Snapshot REAL sobre la raiz temporal.
function Invoke-T1Close {
    param([string] $Root, [object] $MachineProfile = $null)
    function Start-TelemetryJob { param([string] $Phase) return $null }
    function Invoke-JobWithProgress { param([object[]] $Jobs, [string] $Activity, [int] $TimeoutSeconds) return @() }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    $old = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $Root 'modules\Telemetry.ps1'
        $r = Invoke-CloseService -OutputRootOverride (Join-Path $Root 'output') -DestDirOverride (Join-Path $Root 'zip') `
                                 -ToolkitRootOverride $Root -TimestampOverride ('t1-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) `
                                 -AnyDeskConfPaths @((Join-Path $Root 'no-hay.conf')) -MachineProfile $MachineProfile
    } finally { $script:TelemetryModulePath = $old }
    if ($r.Status -ne 'OK') { throw ('[L] Status={0}' -f $r.Status) }
    $bytes = Read-T1ZipEntry -Zip $r.ZipPath -Name 'datos.json'
    [string] $text = ''
    $sobre = $null
    if ($null -ne $bytes) {
        if ($bytes[0] -eq 0xEF) { throw 'datos.json salio con BOM' }
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        $sobre = $text | ConvertFrom-Json
    }
    return [PSCustomObject]@{ Result = $r; Text = $text; Sobre = $sobre }
}

Test-SmokeFunction 'DatosService' 'T1 (a) snapshot real por el job: SchemaVersion 2, MachineIds, campos viejos en el mismo orden' {
    Invoke-T1 { param($root)
        Copy-Item -LiteralPath (Join-Path $repoRoot 'modules\Telemetry.ps1') -Destination (Join-Path $root 'modules')
        $old = $script:TelemetryModulePath
        try {
            $script:TelemetryModulePath = Join-Path $root 'modules\Telemetry.ps1'
            $job = Start-TelemetryJob -Phase Pre
        } finally { $script:TelemetryModulePath = $old }
        try {
            $null = Wait-Job -Job $job -Timeout 120
            $res = Receive-Job -Job $job -ErrorAction Stop
        } finally { Remove-Job -Job $job -Force }
        $snap = Get-Content -LiteralPath $res.FilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        [string[]] $names = @($snap.PSObject.Properties | ForEach-Object { $_.Name })
        [string[]] $expected = @('Phase','Timestamp','ComputerName','Manufacturer','Model','SerialNumber','SystemSku','Family','CPU','GPU',
            'RamTotalGb','RamSlots','Disks','Volumes','PageFile','Services','StartupCount','TopProcesses','Battery','Antivirus',
            'MultipleAvProblem','CpuTempC','UptimeHours','DeviceGuard','UsbDevices','HidDevices','DnsServers','ThermalZones',
            'InstalledPrograms','Steam','PowerPlan','IsVirtualMachine','VmVendor','QueryTimings','Energy','Events','Windows',
            'HvciRegistry','SchemaVersion','MachineIds')
        if (($names -join ',') -ne ($expected -join ',')) { throw ('forma del snapshot: ' + ($names -join ',')) }
        if ($snap.SchemaVersion -ne 2) { throw ('SchemaVersion={0}' -f $snap.SchemaVersion) }
        [string] $ids = (@($snap.MachineIds.PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
        if ($ids -ne 'BoardUuid,MachineGuid') { throw ('MachineIds: ' + $ids) }
        if ([string]::IsNullOrWhiteSpace([string] $snap.MachineIds.MachineGuid)) { throw 'MachineGuid vacio en esta PC' }
        if ($null -eq $snap.QueryTimings.PSObject.Properties['Win32_ComputerSystemProduct']) { throw 'falta el renglon de QueryTimings' }
        if ($null -ne $snap.Battery) {
            [string[]] $bn = @($snap.Battery.PSObject.Properties | ForEach-Object { $_.Name })
            if (($bn[-2..-1] -join ',') -ne 'DesignCapacityMwh,FullChargeCapacityMwh') { throw ('Battery: ' + ($bn -join ',')) }
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 bateria: mWh desde Get-BatteryHealth; sin dato queda null, nunca 0' {
    Invoke-T1 { param($root)
        function Get-CimInstance {
            [CmdletBinding()] param([string] $ClassName, [string] $Namespace, [uint32] $OperationTimeoutSec, [string] $Filter)
            if ($ClassName -eq 'Win32_SystemEnclosure') { return [PSCustomObject]@{ ChassisTypes = @(10) } }
            if ($ClassName -eq 'Win32_Battery') { return [PSCustomObject]@{ EstimatedChargeRemaining = 80; BatteryStatus = 2 } }
            CimCmdlets\Get-CimInstance @PSBoundParameters
        }
        function Test-IsVirtualMachine { param($ComputerSystem, $Bios) [PSCustomObject]@{ IsVirtual = $false; Vendor = '' } }
        $script:t1Health = [PSCustomObject]@{ Percent = 78.6; Source = 'x'; CycleCount = 3; DesignedMwh = 45000; FullChargedMwh = 35380 }
        function Get-BatteryHealth { param([int] $TimeoutSeconds) $script:t1Health }
        $b = (Get-SystemSnapshot -Phase Pre).Battery
        if ($b.DesignCapacityMwh -ne 45000 -or $b.FullChargeCapacityMwh -ne 35380) { throw ('mWh: {0}/{1}' -f $b.DesignCapacityMwh, $b.FullChargeCapacityMwh) }
        foreach ($h in @($null, [PSCustomObject]@{ Percent = 90; Source = 'x'; CycleCount = $null; DesignedMwh = 0; FullChargedMwh = $null })) {
            $script:t1Health = $h
            $b = (Get-SystemSnapshot -Phase Pre).Battery
            if ($null -ne $b.DesignCapacityMwh -or $null -ne $b.FullChargeCapacityMwh) { throw 'sin dato tiene que ser null' }
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 perfil: RamConfiguredMhz = la menor > 0; 0 si no se pudo leer' {
    $ErrorActionPreference = 'Stop'
    function Get-RamAdvisories { param($Modules) }
    function Get-CimInstance {
        [CmdletBinding()] param([string] $ClassName, [string] $Namespace, [uint32] $OperationTimeoutSec, [string] $Filter)
        if ($ClassName -eq 'Win32_PhysicalMemory') {
            foreach ($mhz in $script:t1Mhz) {
                [PSCustomObject]@{ Capacity = 8GB; Speed = 3200; ConfiguredClockSpeed = $mhz; BankLabel = 'B'; DeviceLocator = 'D' }
            }
            return
        }
        CimCmdlets\Get-CimInstance @PSBoundParameters
    }
    $script:t1Mhz = @(3200, 0, 2666)
    [int] $got = (Get-MachineProfile).RamConfiguredMhz
    if ($got -ne 2666) { throw ('esperaba 2666; got {0}' -f $got) }
    $script:t1Mhz = @(0)
    $got = (Get-MachineProfile).RamConfiguredMhz
    if ($got -ne 0) { throw ('sin dato esperaba 0; got {0}' -f $got) }
}
Test-SmokeFunction 'DatosService' 'T1 (b) handler [L]: datos.json con las claves, sin TopProcesses/Steam ni nombres de usuario' {
    Invoke-T1 { param($root)
        $events = [ordered]@{ Categories = @([ordered]@{ Key = 'k'; Count = 1; LastMessage = 'fallo en C:\Users\Juan Perez\AppData\x.exe y D:\Users\O''Brien & Co\y.dll y C:/Users/Juan Perez/z' }) }
        Add-T1Snap -Root $root -Name '2026-12-30_090000_pre.json' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00') `
            -Extra @{ Events = $events; Services = [ordered]@{ RunningCount = 11; BloatRunning = @('c:\users\Juan Perez\svc') } }
        Add-T1Snap -Root $root -Name '2026-12-30_110000_post.json' -Stamp '2026-12-30 11:00:00' -Write ([datetime]'2026-12-30 11:00') -Extra @{ Events = $events }
        Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Cleanup.Run' -Summary 'borrado C:\Users\O''Brien & Co\Temp y C:/Users/Juan Perez/Temp'
        $r = Invoke-T1Close -Root $root -MachineProfile (New-T1Profile -Advisories @('perfil en C:\Users\Juan Perez'))
        if ($null -eq $r.Sobre) { throw 'el ZIP no trae datos.json' }
        [string] $keys = (@($r.Sobre.PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
        if ($keys -ne 'esquema,pctk,equipo,pre,post,compare,perfil,receta,acciones') { throw ('claves: ' + $keys) }
        if ($r.Sobre.esquema -ne 2) { throw 'esquema' }
        if ($r.Sobre.pctk -ne (Get-Content -LiteralPath (Join-Path $repoRoot 'VERSION') -Raw).Trim()) { throw ('pctk=' + $r.Sobre.pctk) }
        [string] $eq = (@($r.Sobre.equipo.PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
        if ($eq -ne 'board_uuid,machine_guid,hostname') { throw ('equipo: ' + $eq) }
        if ($r.Sobre.equipo.board_uuid -ne '11111111-2222-3333-4444-555555555555') { throw 'board_uuid' }
        [string] $pf = (@($r.Sobre.perfil.PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
        if ($pf -ne 'tier,vram_gb,ram_mhz_real,hags,avisos,win11') { throw ('perfil: ' + $pf) }
        if ($r.Sobre.perfil.vram_gb -ne 6 -or $r.Sobre.perfil.ram_mhz_real -ne 2933) { throw 'perfil: valores' }
        if ($r.Sobre.perfil.win11.Veredicto -ne 'apto') { throw 'win11' }
        if ($null -eq $r.Sobre.pre -or $null -eq $r.Sobre.post -or $null -eq $r.Sobre.compare) { throw 'faltan pre/post/compare' }
        foreach ($bad in @('TopProcesses', '"Steam"', 'secreto-de-uso', 'Juan', 'Perez', 'Brien', 'no-debe-viajar', 'Facts')) {
            if ($r.Text.Contains($bad)) { throw ("datos.json contiene '$bad'") }
        }
        if (-not $r.Sobre.pre.Events.Categories[0].LastMessage.Contains('C:\Users\***\AppData\x.exe')) { throw ('tapado: ' + $r.Sobre.pre.Events.Categories[0].LastMessage) }
        if (-not $r.Sobre.pre.Events.Categories[0].LastMessage.Contains('D:\Users\***\y.dll y C:/Users/***/z')) { throw ('tapado: ' + $r.Sobre.pre.Events.Categories[0].LastMessage) }
        if (-not $r.Sobre.acciones[0].resumen.Contains('C:\Users\***\Temp y C:/Users/***/Temp')) { throw ('tapado en acciones: ' + $r.Sobre.acciones[0].resumen) }
        if (-not (($r.Sobre.compare.Improvements -join ' ').Contains('users\***\svc'))) { throw ('tapado en compare: ' + ($r.Sobre.compare.Improvements -join ' ')) }
        $meta = [System.Text.Encoding]::UTF8.GetString((Read-T1ZipEntry -Zip $r.Result.ZipPath -Name 'bundle-meta.json')).TrimStart([char]0xFEFF) | ConvertFrom-Json
        if ($meta.toolkit_version -ne $r.Sobre.pctk) { throw 'bundle-meta sin toolkit_version' }
        if (Test-Path -LiteralPath (Join-Path $root 'output\state\datos.json')) { throw 'datos.json quedo en state' }
    }
}
Test-SmokeFunction 'DatosService' 'T1 tapado sobre texto JSON: apostrofo, comilla que cierra, barras dobles, idempotente, sin romper el JSON' {
    $ErrorActionPreference = 'Stop'
    [string[]] $casos = @(
        "C:\Users\O'Brien & Co\x", "no se hallo 'C:\Users\Ana' en disco", "linea`r`nE:\Users\Juan Perez",
        "{\""p\"":\""C:\\Users\\Juan Perez\\a\""}", "C:\Users`r`notra cosa", "C:\Users\***\ya", "\\servidor\Users\ana\b"
    )
    foreach ($c in $casos) {
        [string] $json = ([ordered]@{ t = $c } | ConvertTo-Json -Compress)
        [string] $out = Protect-DatosRutas -Text $json -EsJson
        $back = ($out | ConvertFrom-Json).t
        foreach ($n in @('Brien', 'Juan', 'Perez', 'Ana', 'ana')) {
            if ($back -cmatch ('(?<![A-Za-z])' + $n)) { throw ("quedo '$n' en: $back") }
        }
        if ((Protect-DatosRutas -Text $out -EsJson) -ne $out) { throw ('no es idempotente: ' + $out) }
    }
    [string] $q = ((Protect-DatosRutas -Text ([ordered]@{ t = $casos[1] } | ConvertTo-Json -Compress) -EsJson) | ConvertFrom-Json).t
    if ($q -ne "no se hallo 'C:\Users\***' en disco") { throw ('se comio la comilla: ' + $q) }
    [string] $sin = 'una tira ' + ('\' * 20000) + ' larga'
    if ((Protect-DatosRutas -Text $sin) -ne $sin) { throw 'toco lo que no era' }
}
Test-SmokeFunction 'DatosService' 'T1 (c) handler [L]: POST viejo -> post/compare null; solo PRE; solo POST; carpeta vacia' {
    $casos = @(
        @{ N = 'PRE de hoy y POST viejo'; Pre = $true; Post = '2026-06-01'; WantPre = $true; WantPost = $false }
        @{ N = 'solo PRE';  Pre = $true;  Post = '';           WantPre = $true;  WantPost = $false }
        @{ N = 'solo POST'; Pre = $false; Post = '2026-12-30'; WantPre = $false; WantPost = $true }
        @{ N = 'vacio';     Pre = $false; Post = '';           WantPre = $false; WantPost = $false }
    )
    foreach ($c in $casos) {
        Invoke-T1 { param($root)
            if ($c.Pre) { Add-T1Snap -Root $root -Name 'a_pre.json' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00') }
            if ($c.Post) { Add-T1Snap -Root $root -Name 'a_post.json' -Stamp ($c.Post + ' 11:00:00') -Write ([datetime]($c.Post + ' 11:00')) }
            Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Cleanup.Run'
            $r = Invoke-T1Close -Root $root
            if ($null -eq $r.Sobre) { throw ($c.N + ': sin datos.json') }
            if (($null -ne $r.Sobre.pre) -ne $c.WantPre) { throw ($c.N + ': pre') }
            if (($null -ne $r.Sobre.post) -ne $c.WantPost) { throw ($c.N + ': post') }
            if ($null -ne $r.Sobre.compare) { throw ($c.N + ': compare tenia que ser null') }
            if ($null -ne $r.Sobre.perfil) { throw ($c.N + ': sin perfil -> null') }
            if ($null -ne $r.Sobre.receta) { throw ($c.N + ': sin receta -> null') }
            if ($r.Text -notmatch '"acciones":\s*\[') { throw ($c.N + ': acciones no es arreglo') }
            [int] $want = if ($c.Pre -or $c.Post) { 1 } else { 0 }
            if (@($r.Sobre.acciones).Count -ne $want) { throw ('{0}: acciones={1}' -f $c.N, @($r.Sobre.acciones).Count) }
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (d) handler [L]: un disco, un modulo, un aviso, un salteo, una accion -> arreglos de uno' {
    Invoke-T1 { param($root)
        Add-T1Snap -Root $root -Name 'a_pre.json' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
        Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Profile.Apply.Office' -Details ([ordered]@{
            UseCase = 'office'; Tier = 'Low'; Debloat = [ordered]@{ SkippedNames = @('SvcX') } })
        $r = Invoke-T1Close -Root $root -MachineProfile (New-T1Profile)
        foreach ($c in @(
            @('pre.Disks', $r.Sobre.pre.Disks), @('pre.RamSlots', $r.Sobre.pre.RamSlots), @('perfil.avisos', $r.Sobre.perfil.avisos),
            @('receta.salteos', $r.Sobre.receta.salteos), @('acciones', $r.Sobre.acciones), @('win11.Items', $r.Sobre.perfil.win11.Items))) {
            if ($c[1] -isnot [System.Array] -or $c[1].Count -ne 1) { throw ($c[0] + ' no es un arreglo de uno') }
        }
        if ($r.Text -notmatch '"Alertas":\s*\[') { throw 'arreglo vacio tiene que seguir siendo arreglo' }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (e) acciones: desde el dia entero del PRE, sin Service.Close, lineas rotas fuera, <=200 y ultimas 800' {
    Invoke-T1 { param($root)
        Add-T1Snap -Root $root -Name 'a_pre.json' -Stamp '2026-12-29 15:00:00' -Write ([datetime]'2026-12-29 15:00')
        Add-T1Audit -Root $root -Day '2026-12-28' -Time '23:59:59' -Action 'Dia.Anterior'
        Add-T1Audit -Root $root -Day '2026-12-29' -Time '09:00:00' -Action 'Antes.Del.Pre' -Summary ('x' * 500)
        [System.IO.File]::AppendAllText((Join-Path $root 'output\audit\2026-12-29.jsonl'), "{esto esta roto`r`n`r`n")
        Add-T1Audit -Root $root -Day '2026-12-29' -Time '16:00:00' -Action 'Service.Close' -Status 'Started'
        Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Dia.Siguiente'
        $r = Invoke-T1Close -Root $root
        [string] $got = (@($r.Sobre.acciones | ForEach-Object { $_.accion }) -join ',')
        if ($got -ne 'Antes.Del.Pre,Dia.Siguiente') { throw ('acciones: ' + $got) }
        if ($r.Sobre.acciones[0].resumen.Length -ne 200) { throw ('resumen: ' + $r.Sobre.acciones[0].resumen.Length) }
        [string] $f = (@($r.Sobre.acciones[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ',')
        if ($f -ne 'cuando,accion,estado,resumen') { throw ('campos: ' + $f) }
        if ($r.Sobre.acciones[0].cuando -ne '2026-12-29T09:00:00-03:00') { throw ('cuando: ' + $r.Sobre.acciones[0].cuando) }
    }
    Invoke-T1 { param($root)
        Add-T1Snap -Root $root -Name 'a_pre.json' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
        $sb = New-Object System.Text.StringBuilder
        foreach ($i in 1..850) { $null = $sb.AppendLine('{"Timestamp":"2026-12-30T10:00:00-03:00","Action":"A' + $i + '","Status":"Success","Summary":"","Details":null}') }
        [System.IO.File]::WriteAllText((Join-Path $root 'output\audit\2026-12-30.jsonl'), $sb.ToString())
        $r = Invoke-T1Close -Root $root
        if ($r.Sobre.acciones.Count -ne 800 -or $r.Sobre.acciones[0].accion -ne 'A51' -or $r.Sobre.acciones[799].accion -ne 'A850') {
            throw ('tope: {0} desde {1}' -f $r.Sobre.acciones.Count, $r.Sobre.acciones[0].accion)
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (e) receta: auto, nombrada (la ultima gana), ninguna, con sus salteos' {
    $perf = [ordered]@{ PowerPlan = [ordered]@{ Success = $false; Skipped = $true; Reason = 'sin plan' }
                        Visuals = [ordered]@{ Success = $true; Skipped = $false; Reason = '' }; PSShowComputerName = $false }
    Invoke-T1 { param($root)
        Add-T1Snap -Root $root -Name 'a_pre.json' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
        Add-T1Audit -Root $root -Day '2026-12-29' -Time '10:00:00' -Action 'Profile.Apply.Study' -Details ([ordered]@{ UseCase = 'study'; Tier = 'Low' })
        $r = Invoke-T1Close -Root $root
        if ($null -ne $r.Sobre.receta) { throw 'una receta de otra visita no es de este service' }

        Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Profile.Apply.Gaming' -Details ([ordered]@{
            UseCase = 'gaming'; Tier = 'High'; Debloat = [ordered]@{ SkippedNames = @('SvcX', 'SvcY') }; Performance = $perf
            Privacy = [ordered]@{ Path = 'skipped'; Success = $true; Detail = $null } })
        $r = Invoke-T1Close -Root $root
        $rc = $r.Sobre.receta
        if ((@($rc.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') -ne 'nombre,nivel,origen,salteos') { throw 'campos de receta' }
        if ($rc.nombre -ne 'gaming' -or $rc.nivel -ne 'High' -or $rc.origen -ne 'auto') { throw ('auto: {0}/{1}/{2}' -f $rc.nombre, $rc.nivel, $rc.origen) }
        [string] $pasos = (@($rc.salteos | ForEach-Object { $_.paso }) -join ',')
        if ($pasos -ne 'Debloat.SvcX,Debloat.SvcY,Performance.PowerPlan,Privacy') { throw ('salteos: ' + $pasos) }
        if ($rc.salteos[2].motivo -ne 'sin plan') { throw 'motivo' }

        Add-T1Audit -Root $root -Day '2026-12-30' -Time '11:00:00' -Action 'Profile.Apply.Named' -Details ([ordered]@{
            UseCase = 'named'; Tier = 'Mid'; Name = 'La de prueba'; Debloat = [ordered]@{ SkippedNames = @() }
            Privacy = [ordered]@{ Path = 'oosu10'; Success = $true; Detail = $null }
            GamingTweaks = [ordered]@{
                Hvci = [ordered]@{ Applied = $false; Skipped = $true; Detail = 'no tocar (ausente)' }
                Wslconfig = [ordered]@{ Applied = $false; Skipped = $true; Detail = 'WSL no instalado' }
                OosuProfile = [ordered]@{ Applied = $false; Skipped = $true; Detail = 'via core privacy (level=x)' }
                RebootNeeded = $false; Success = $true } })
        $r = Invoke-T1Close -Root $root
        $rc = $r.Sobre.receta
        if ($rc.nombre -ne 'La de prueba' -or $rc.origen -ne 'nombrada' -or $rc.nivel -ne 'Mid') { throw 'nombrada' }
        $pasos = (@($rc.salteos | ForEach-Object { $_.paso + '=' + $_.motivo }) -join ',')
        if ($pasos -ne 'GamingTweaks.Wslconfig=WSL no instalado') { throw ('salteos nombrada: ' + $pasos) }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (f) armar el sobre tira -> el ZIP sale OK y el service se cierra' {
    Invoke-T1 { param($root)
        Add-T1Audit -Root $root -Day '2026-12-30' -Time '10:00:00' -Action 'Cleanup.Run'
        $null = Open-ServiceState -OutputRootOverride $root
        Set-Content -LiteralPath (Join-Path $root 'output\state\datos.json') -Value '{"viejo":1}'
        $script:t1Warn = @()
        function New-DatosService { throw 'armado roto (simulado)' }
        function Write-PctkWarn { param([string] $Text) $script:t1Warn += $Text }
        $r = Invoke-T1Close -Root $root
        if ($null -ne $r.Sobre) { throw 'el ZIP lleva un datos.json viejo' }
        if (($script:t1Warn -join '|') -notmatch 'datos del service') { throw 'no aviso' }
        $st = Get-ServiceState -OutputRootOverride $root
        if ($null -ne $st -and [bool] $st.open) { throw 'el service quedo abierto' }
    }
}

# ── Segundo pedido: servidor HTTP real en localhost, en otro runspace ─────────
function Start-T1Server {
    $listener = $null
    foreach ($try in 1..20) {
        [int] $port = Get-Random -Minimum 20000 -Maximum 60000
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add(('http://localhost:{0}/' -f $port))
        try { $listener.Start(); break } catch { $listener.Close(); $listener = $null }
    }
    if ($null -eq $listener) { throw 'no pude abrir un HttpListener en localhost' }
    $cfg = [hashtable]::Synchronized(@{ Datos = 'ok'; Dup = $false; Token = 'BUENO'; Reqs = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
    $ps = [powershell]::Create()
    [void] $ps.AddScript({
        param($l, $cfg)
        while ($l.IsListening) {
            try { $c = $l.GetContext() } catch { break }
            try {
                $ms = New-Object System.IO.MemoryStream
                $c.Request.InputStream.CopyTo($ms)
                [string] $path = $c.Request.Url.AbsolutePath
                [void] $cfg.Reqs.Add([PSCustomObject]@{
                    Method = $c.Request.HttpMethod; Path = $path; Auth = [string] $c.Request.Headers['Authorization']
                    Length = [string] $c.Request.Headers['Content-Length']; Type = [string] $c.Request.ContentType; Body = $ms.ToArray() })
                [int] $code = 201
                [string] $json = '{"ok":true,"id":"ID-DEVUELTO","clave":"bundles/x.zip","duplicado":' + ([string] [bool] $cfg.Dup).ToLower() + '}'
                if ($c.Request.Headers['Authorization'] -ne ('Bearer ' + $cfg.Token)) {
                    $code = 401; $json = '{"error":"Token de subida invalido."}'
                } elseif ($path -like '*/datos') {
                    $code = 200; $json = '{"ok":true}'
                    switch ([string] $cfg.Datos) {
                        '404'  { $code = 404; $json = 'Not found' }
                        '500'  { $code = 500; $json = '{"error":"se rompio"}' }
                        'slow' { Start-Sleep -Seconds 5 }
                        'cut'  {
                            $c.Response.ContentLength64 = 500
                            $c.Response.OutputStream.Write([byte[]] (123, 34, 111), 0, 3)
                            $c.Response.OutputStream.Flush()
                            $c.Response.Abort()
                            continue
                        }
                    }
                }
                [byte[]] $b = [System.Text.Encoding]::UTF8.GetBytes($json)
                $c.Response.StatusCode = $code
                $c.Response.ContentLength64 = $b.Length
                $c.Response.OutputStream.Write($b, 0, $b.Length)
                $c.Response.Close()
            } catch { }
        }
    }).AddArgument($listener).AddArgument($cfg)
    [void] $ps.BeginInvoke()
    return [PSCustomObject]@{ Url = ('http://localhost:{0}' -f $port); Cfg = $cfg; Listener = $listener; Ps = $ps }
}
function Stop-T1Server {
    param($Server)
    try { $Server.Listener.Stop(); $Server.Listener.Close() } catch { }
    try { $Server.Ps.Dispose() } catch { }
}
function New-T1Zip {
    param([string] $Path, [string] $Datos = '')
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $za = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entries = @{ 'bundle-meta.json' = '{}' }
        if ($Datos -ne '') { $entries['datos.json'] = $Datos }
        foreach ($k in $entries.Keys) {
            $s = $za.CreateEntry($k).Open()
            [byte[]] $b = [System.Text.Encoding]::UTF8.GetBytes($entries[$k])
            try { $s.Write($b, 0, $b.Length) } finally { $s.Dispose() }
        }
    } finally { $za.Dispose() }
}
# El [L] entero (Invoke-ServiceClose) con un paquete ya armado. Pendiente = reintento.
function Invoke-T1ServiceClose {
    param([string] $Root, [string] $Zip, [string] $Url, [switch] $Pendiente, [string] $Token = 'BUENO')
    $script:t1Zip = $Zip
    $script:t1Root = $Root
    $script:t1Out = @()
    $script:t1Audit = @()
    $script:t1Profile = $null
    $script:t1RealPend = ${function:Get-BundlePendienteDeSubir}
    $script:t1RealUp = ${function:Set-BundleUploadedMarker}
    if (-not (Save-CrmConfig -Url $Url -Token $Token -OutputRootOverride $Root)) { throw 'no guardo la config' }
    $null = Set-LastBundleMarker -ZipPath $Zip -OutputRootOverride $Root
    $script:t1Cfg = Get-CrmConfig -OutputRootOverride $Root
    function Get-CrmConfig { param([string] $OutputRootOverride = '') $script:t1Cfg }
    function Test-PctkInteractiveConsole { $true }
    function Invoke-UninstallToolkit { throw 'el handler lanzo el DESINSTALADOR en el smoke' }
    function Read-Host { param([string] $Prompt) 'S' }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:t1Audit += ('{0}|{1}|{2}' -f $Action, $Status, $Summary) }
    function Write-PctkOk { param([string] $Text) $script:t1Out += ('OK ' + $Text) }
    function Write-PctkHint { param([string] $Text) $script:t1Out += ('HINT ' + $Text) }
    function Write-PctkWarn { param([string] $Text) $script:t1Out += ('WARN ' + $Text) }
    function Write-PctkWork { param([string] $Text) }
    function Set-BundleUploadedMarker { param([string] $OutputRootOverride = '') & $script:t1RealUp -OutputRootOverride $script:t1Root }
    if ($Pendiente) {
        function Get-BundlePendienteDeSubir { & $script:t1RealPend -OutputRootOverride $script:t1Root }
        function Invoke-CloseService { throw 'RE-EMPAQUETO teniendo un paquete sin subir' }
    } else {
        function Get-BundlePendienteDeSubir { $null }
        function Invoke-CloseService { param($MachineProfile) $script:t1Profile = $MachineProfile; [PSCustomObject]@{ Status = 'OK'; ZipPath = $script:t1Zip } }
    }
    [bool] $r = Invoke-ServiceClose -MachineProfile ([PSCustomObject]@{ Tier = 'perfil-del-menu' })
    if ($r) { throw 'Invoke-ServiceClose devolvio $true' }
    $marker = Get-LastBundleMarker -OutputRootOverride $Root
    return [PSCustomObject]@{
        Out = ($script:t1Out -join "`n"); Audit = ($script:t1Audit -join "`n"); Profile = $script:t1Profile
        Subido = ($null -ne $marker.PSObject.Properties['subido_en'] -and [string] $marker.subido_en -ne '')
    }
}
function Invoke-T1Net {
    # $NetBody y no $Body: adentro del bloque, $Body es el de Invoke-T1 (scope dinámico) y se llamaría a sí mismo sin fin.
    param([scriptblock] $NetBody)
    Invoke-T1 { param($root)
        $srv = Start-T1Server
        try { & $NetBody $root $srv } finally { Stop-T1Server $srv }
    }
}

Test-SmokeFunction 'DatosService' 'T1 (g) segundo pedido: id devuelto, Authorization, Content-Length = bytes, cuerpo = el del ZIP' {
    Invoke-T1Net { param($root, $srv)
        [string] $datos = '{"esquema":2,"pctk":"t","nota":"' + [char]0x00F1 + 'and' + [char]0x00FA + '"}'
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
        New-T1Zip -Path $zip -Datos $datos
        $r = Invoke-T1ServiceClose -Root $root -Zip $zip -Url $srv.Url
        if ($r.Profile.Tier -ne 'perfil-del-menu') { throw 'el [L] no le pasa el perfil a Invoke-CloseService' }
        if ($srv.Cfg.Reqs.Count -ne 2) { throw ('pedidos: {0}' -f $srv.Cfg.Reqs.Count) }
        $q = $srv.Cfg.Reqs[1]
        if ($q.Method -ne 'PUT' -or $q.Path -ne '/api/subida/bundles/ID-DEVUELTO/datos') { throw ('{0} {1}' -f $q.Method, $q.Path) }
        if ($q.Auth -ne 'Bearer BUENO') { throw 'Authorization' }
        [byte[]] $want = [System.Text.Encoding]::UTF8.GetBytes($datos)
        if ($q.Type -ne 'application/json') { throw ('Content-Type: ' + $q.Type) }
        if ($q.Length -ne [string] $want.Length -or $q.Body.Length -ne $want.Length) { throw ('Content-Length {0} / {1} / {2}' -f $q.Length, $q.Body.Length, $want.Length) }
        if ([Convert]::ToBase64String($q.Body) -ne [Convert]::ToBase64String($want)) { throw 'el cuerpo no es el del ZIP' }
        if (-not $r.Subido) { throw 'sin marca de subido' }
        if ($r.Out -notmatch 'OK .*datos del service') { throw ('falta la linea [OK]: ' + $r.Out) }
        if ($r.Audit -notmatch 'Crm\.Datos\|Success\|HTTP 200') { throw ('audit: ' + $r.Audit) }
        if ($r.Audit.Contains('BUENO') -or $r.Audit.Contains('nota')) { throw 'el audit lleva token o contenido' }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (h) 404, 500, timeout y corte a mitad: el [L] termina OK y el paquete queda subido' {
    foreach ($modo in @('404', '500', 'slow', 'cut')) {
        Invoke-T1Net { param($root, $srv)
            $srv.Cfg.Datos = $modo
            [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
            New-T1Zip -Path $zip -Datos '{"esquema":2}'
            $old = $script:CrmDatosTimeoutSeconds
            if ($old -ne 20) { throw ('el timeout del segundo pedido es {0}, no 20' -f $old) }
            try {
                $script:CrmDatosTimeoutSeconds = 2
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-T1ServiceClose -Root $root -Zip $zip -Url $srv.Url
                if ($modo -eq 'slow' -and $sw.Elapsed.TotalSeconds -gt 4.5) { throw 'no corto por timeout' }
            } finally { $script:CrmDatosTimeoutSeconds = $old }
            if ($srv.Cfg.Reqs.Count -ne 2) { throw ('{0}: pedidos {1}' -f $modo, $srv.Cfg.Reqs.Count) }
            if (-not $r.Subido) { throw ($modo + ': sin marca de subido') }
            if ($r.Out -notmatch 'OK .*ya esta en el CRM') { throw ($modo + ': el [L] no salio OK: ' + $r.Out) }
            if ($r.Out -match 'WARN ') { throw ($modo + ': es una pista, no un error: ' + $r.Out) }
            if ($r.Out -notmatch 'HINT .*datos') { throw ($modo + ': falta la pista') }
            if ($r.Audit -notmatch 'Crm\.Upload\|Success' -or $r.Audit -notmatch 'Crm\.Datos\|Failed') { throw ($modo + ' audit: ' + $r.Audit) }

            # Y el resultado del ofrecimiento no cambia.
            function Test-PctkInteractiveConsole { $true }
            function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
            $o = Invoke-CrmUploadOffer -ZipPath $zip -OutputRootOverride $root -YaConfirmado
            if (-not $o.Ok -or $o.Motivo -ne '') { throw ($modo + ': el segundo pedido cambio el resultado del [L]') }
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (h) duplicado manda los datos; ZIP viejo sin datos.json o mas de 512 KB: un solo pedido, sin error' {
    Invoke-T1Net { param($root, $srv)
        $srv.Cfg.Dup = $true
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
        New-T1Zip -Path $zip -Datos '{"esquema":2}'
        $r = Invoke-T1ServiceClose -Root $root -Zip $zip -Url $srv.Url
        if ($srv.Cfg.Reqs.Count -ne 2) { throw 'duplicado: no mando los datos' }
        foreach ($datos in @('', ('{"x":"' + ('a' * 525000) + '"}'))) {
            $srv.Cfg.Reqs.Clear()
            [string] $z = Join-Path $root ('zip\pc-t1_cierre_' + [guid]::NewGuid().ToString('N') + '.zip')
            New-T1Zip -Path $z -Datos $datos
            $r = Invoke-T1ServiceClose -Root $root -Zip $z -Url $srv.Url
            if ($srv.Cfg.Reqs.Count -ne 1) { throw ('pedidos: {0}' -f $srv.Cfg.Reqs.Count) }
            if (-not $r.Subido) { throw 'sin marca' }
            if ($r.Out -match 'WARN |datos del service') { throw ('no tiene que avisar: ' + $r.Out) }
        }
    }
}
Test-SmokeFunction 'DatosService' 'T1 (i) reintento de un pendiente: manda los datos de ESE ZIP' {
    Invoke-T1Net { param($root, $srv)
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_pendiente.zip'
        New-T1Zip -Path $zip -Datos '{"esquema":2,"cual":"el-pendiente"}'
        New-T1Zip -Path (Join-Path $root 'zip\pc-t1_cierre_otro.zip') -Datos '{"esquema":2,"cual":"otro"}'
        $r = Invoke-T1ServiceClose -Root $root -Zip $zip -Url $srv.Url -Pendiente
        if ($srv.Cfg.Reqs.Count -ne 2) { throw ('pedidos: {0}' -f $srv.Cfg.Reqs.Count) }
        if ([System.Text.Encoding]::UTF8.GetString($srv.Cfg.Reqs[1].Body) -ne '{"esquema":2,"cual":"el-pendiente"}') { throw 'mando otros datos' }
        if (-not $r.Subido) { throw 'sin marca' }
    }
}

# ── #165: el codigo de conexion ───────────────────────────────────────────────
# El parser exige https; el servidor de prueba es http en localhost. Se sombrea SOLO
# el parser ("url|token"), el resto del handler corre igual.
function Invoke-T1Offer {
    param([string] $Root, [string] $Zip, [string[]] $Answers)
    $script:t1Answers = New-Object System.Collections.Queue
    foreach ($a in $Answers) { $script:t1Answers.Enqueue($a) }
    $script:t1Out = @()
    function ConvertFrom-CrmConnectionString { param([string] $Text) $p = $Text.Split('|'); [PSCustomObject]@{ Ok = $true; Url = $p[0]; Token = $p[1]; Error = '' } }
    function Test-PctkInteractiveConsole { $true }
    function Read-Host { param([string] $Prompt) if ($script:t1Answers.Count -eq 0) { throw ('pregunta de mas: ' + $Prompt) }; $script:t1Answers.Dequeue() }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    function Write-PctkOk { param([string] $Text) $script:t1Out += $Text }
    function Write-PctkHint { param([string] $Text) $script:t1Out += $Text }
    function Write-PctkWarn { param([string] $Text) $script:t1Out += $Text }
    function Write-PctkWork { param([string] $Text) }
    $o = Invoke-CrmUploadOffer -ZipPath $Zip -OutputRootOverride $Root -YaConfirmado
    if ($script:t1Answers.Count -ne 0) { throw ('quedaron respuestas sin preguntar: {0}' -f $script:t1Answers.Count) }
    return [PSCustomObject]@{ Result = $o; Out = ($script:t1Out -join "`n"); Cfg = (Get-CrmConfig -OutputRootOverride $Root) }
}

Test-SmokeFunction 'DatosService' '#165 401 con codigo nuevo: no se guarda, se dice lo del CRM y se ofrece otro una sola vez' {
    Invoke-T1Net { param($root, $srv)
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
        New-T1Zip -Path $zip
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @(($srv.Url + '|MALO'), '')
        if ($null -ne $r.Cfg -or (Test-Path -LiteralPath (Get-CrmConfigPath -OutputRootOverride $root))) { throw 'guardo un codigo rechazado' }
        if ($r.Result.Ok) { throw 'Ok' }
        if ($r.Out -notmatch 'Token de subida invalido') { throw ('no dice lo que contesto el CRM: ' + $r.Out) }
        if ($r.Out -notmatch 'Llaves de subida') { throw 'no dice de donde sale el codigo' }
        if ($r.Out -match 'nuevo-token') { throw 'sigue recomendando el script' }

        # El segundo tambien malo: no hay tercera pregunta.
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @(($srv.Url + '|MALO'), ($srv.Url + '|PEOR'))
        if ($null -ne $r.Cfg) { throw 'guardo el segundo codigo rechazado' }

        # El segundo bueno: se guarda ese.
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @(($srv.Url + '|MALO'), ($srv.Url + '|BUENO'))
        if (-not $r.Result.Ok -or $r.Cfg.Token -ne 'BUENO') { throw 'el segundo codigo bueno no quedo' }
    }
}
Test-SmokeFunction 'DatosService' '#165 401 con llave guardada: pide otra y la buena la reemplaza' {
    Invoke-T1Net { param($root, $srv)
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
        New-T1Zip -Path $zip
        $null = Save-CrmConfig -Url $srv.Url -Token 'VENCIDO' -OutputRootOverride $root
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @('')
        if ($r.Out -notmatch 'ya no sirve') { throw ('no dice que la llave ya no sirve: ' + $r.Out) }
        if ($r.Cfg.Token -ne 'VENCIDO') { throw 'Enter no tiene que tocar la config' }
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @(($srv.Url + '|BUENO'))
        if (-not $r.Result.Ok) { throw ('no subio con la buena: ' + $r.Out) }
        if ($r.Cfg.Token -ne 'BUENO') { throw 'la buena no reemplazo a la mala' }
    }
}
Test-SmokeFunction 'DatosService' 'T1 el [L] del menu y el paso 10 del guiado llevan el perfil hasta el cierre' {
    # Si se pierde en el camino, el sobre sale con perfil null y nadie se entera.
    $script:t1PerfilVisto = $null
    function Get-BundlePendienteDeSubir { param([string] $OutputRootOverride = '') return $null }
    function Invoke-CloseService { param([object] $MachineProfile = $null) $script:t1PerfilVisto = $MachineProfile; throw 't1-corte' }
    function Read-Host { param([string] $Prompt) return '' }
    function Write-Host { }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    [PSCustomObject] $perfil = (New-SmokeMenuFixture).Profile
    [object[]] $paso10 = @((Get-ServiceGuiadoSpec).Pasos | Where-Object { $_.Paso -eq 10 })
    foreach ($via in @('menu', 'guiado')) {
        $script:t1PerfilVisto = $null
        try {
            if ($via -eq 'menu') { $null = Invoke-MainMenuDispatch -Choice 'L' -MachineProfile $perfil -PassThru }
            else { $null = & $paso10[0].Accion $perfil }
        } catch { if ($_.Exception.Message -ne 't1-corte') { throw } }
        if (-not [object]::ReferenceEquals($script:t1PerfilVisto, $perfil)) { throw ('por {0}, el perfil no llego a Invoke-CloseService' -f $via) }
    }
}

Test-SmokeFunction 'DatosService' '#165 sin poder saberlo (sin red) el codigo se guarda' {
    Invoke-T1 { param($root)
        [string] $zip = Join-Path $root 'zip\pc-t1_cierre_1.zip'
        New-T1Zip -Path $zip
        $r = Invoke-T1Offer -Root $root -Zip $zip -Answers @('http://localhost:1|QUIZAS')
        if ($null -eq $r.Cfg -or $r.Cfg.Token -ne 'QUIZAS') { throw 'sin red no guardo el codigo' }
        if ($r.Result.Ok) { throw 'Ok sin red' }
    }
}

# ─── VaultUpload: el deposito de la clave de BitLocker en la boveda ──────────

Test-SmokeFunction 'VaultUpload' 'base64url de JWK -> bytes (el alfabeto con - y _)' {
    # Vector conocido: el exponente RSA estandar 65537 viaja en JWK como AQAB.
    [byte[]] $e = ConvertFrom-PctkBase64Url -Text 'AQAB'
    if ($e.Length -ne 3 -or $e[0] -ne 1 -or $e[1] -ne 0 -or $e[2] -ne 1) { throw 'AQAB tiene que dar 01 00 01' }

    # Y el alfabeto entero: 0..255 en base64 trae + y / seguro; la vuelta por
    # base64url (con - y _, sin relleno) tiene que devolver los mismos bytes.
    [byte[]] $todos = 0..255
    [string] $b64url = [Convert]::ToBase64String($todos).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    [byte[]] $vuelta = ConvertFrom-PctkBase64Url -Text $b64url
    if ($vuelta.Length -ne 256) { throw ('se perdieron bytes: {0}' -f $vuelta.Length) }
    for ($i = 0; $i -lt 256; $i++) {
        if ($vuelta[$i] -ne $todos[$i]) { throw ('byte {0} distinto' -f $i) }
    }
}

Test-SmokeFunction 'VaultUpload' 'el sobre cierra con la publica JWK y abre con la privada (round-trip real)' {
    # Criptografia de verdad, no un doble: el mismo camino que va a correr en la
    # PC de un cliente. [RSA]::Create(2048) devuelve RSACng, que es el proveedor
    # que soporta OAEP-SHA256 (el default legacy revienta recien al ejecutar).
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $p = $rsa.ExportParameters($false)
        $jwk = [PSCustomObject]@{
            n = [Convert]::ToBase64String($p.Modulus).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            e = [Convert]::ToBase64String($p.Exponent).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        [string] $clave = '484934-291043-113355-002211-887766-554433-221100-998877'
        [string] $sobre = Protect-PctkSecret -Secret $clave -Publica $jwk

        # Un sobre RSA-2048 mide SIEMPRE 344 en base64: es la forma que el CRM
        # verifica para rechazar un secreto que llegue en claro.
        if ($sobre.Length -ne 344) { throw ('el sobre mide {0}, no 344' -f $sobre.Length) }
        if ($sobre.Contains($clave)) { throw 'el sobre contiene el secreto en claro' }

        [byte[]] $abierto = $rsa.Decrypt([Convert]::FromBase64String($sobre), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        if ([System.Text.Encoding]::UTF8.GetString($abierto) -ne $clave) { throw 'el secreto no volvio igual' }
    } finally {
        $rsa.Dispose()
    }
}

Test-SmokeFunction 'VaultUpload' 'un secreto de mas de 190 bytes falla CLARO, no se trunca' {
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $p = $rsa.ExportParameters($false)
        $jwk = [PSCustomObject]@{
            n = [Convert]::ToBase64String($p.Modulus).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            e = [Convert]::ToBase64String($p.Exponent).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        [bool] $tiro = $false
        try {
            $null = Protect-PctkSecret -Secret ('x' * 191) -Publica $jwk
        } catch {
            $tiro = $true
            if ($_.Exception.Message -notmatch '190') { throw ('el error no dice el tope: {0}' -f $_.Exception.Message) }
            if ($_.Exception.Message -notmatch 'cort') { throw ('el error no dice que NO trunca: {0}' -f $_.Exception.Message) }
        }
        if (-not $tiro) { throw 'un secreto que no entra tiene que tirar, no truncarse' }
    } finally {
        $rsa.Dispose()
    }
}

Test-SmokeFunction 'VaultUpload' 'sin publica cargada no hay oferta (el archivo shippea en blanco)' {
    # NO se mira el data\vault-publica.json del repo: el dia que se cargue la
    # publica real, un test atado a ese archivo cambiaria de resultado solo.
    # Se prueban las DOS variantes con fixtures propias.
    [string] $tmp = Join-Path $env:TEMP ('pctk-smoke-vault-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
    try {
        $null = New-Item -ItemType Directory -Path (Join-Path $tmp 'data') -Force
        [string] $f = Join-Path $tmp 'data\vault-publica.json'

        Set-Content -LiteralPath $f -Value '{"kty":"RSA","n":"","e":""}' -Encoding ASCII
        if ($null -ne (Get-VaultPublica -RootOverride $tmp)) { throw 'con n y e vacios tiene que dar $null' }

        Set-Content -LiteralPath $f -Value 'esto no es json' -Encoding ASCII
        if ($null -ne (Get-VaultPublica -RootOverride $tmp)) { throw 'ilegible tiene que dar $null, no tirar' }

        Set-Content -LiteralPath $f -Value '{"kty":"RSA","n":"abc123","e":"AQAB"}' -Encoding ASCII
        $pub = Get-VaultPublica -RootOverride $tmp
        if ($null -eq $pub -or $pub.n -ne 'abc123' -or $pub.e -ne 'AQAB') { throw 'una publica cargada tiene que volver' }

        # Y con la publica ausente, la oferta se saltea SIN preguntar ni salir a
        # la red -- la clave sigue en pantalla y en output\recovery\.
        function Get-VaultPublica { param([string] $RootOverride = '') $null }
        function Test-PctkInteractiveConsole { $true }
        function Read-Host { param([string] $Prompt) throw 'pregunto sin tener boveda configurada' }
        function Send-VaultSecretToCrm { throw 'salio a la red sin publica' }

        $r = Invoke-VaultDepositOffer -Keys @([PSCustomObject]@{ KeyId8 = 'AAAA1111'; RecoveryPassword = 'x' })
        if ($r.Motivo -ne 'sin-publica') { throw ('motivo inesperado: {0}' -f $r.Motivo) }
        if ($r.Intentado) { throw 'no tenia que intentar nada' }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'VaultUpload' 'la respuesta del CRM se juzga con la MISMA vara que los bundles' {
    # Send-VaultSecretToCrm reusa ConvertFrom-CrmRespuesta: un 2xx sin ok=true
    # (pantalla de login, portal de wifi) NO cuenta como depositado. Chequeo por
    # AST que la llamada siga ahi -- si alguien la reemplaza por un parseo
    # propio, las dos definiciones divergen en silencio.
    [string] $mod = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules\VaultUpload.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($mod, [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $n.Name -eq 'Send-VaultSecretToCrm' }, $true)
    if ($null -eq $fn) { throw 'no encontre Send-VaultSecretToCrm' }

    foreach ($compartida in @('ConvertFrom-CrmRespuesta', 'Get-CrmMensajeDeRespuestaRara')) {
        $llamada = $fn.Find({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            $n.GetCommandName() -eq $compartida }, $true)
        if ($null -eq $llamada) { throw ('Send-VaultSecretToCrm dejo de usar {0}' -f $compartida) }
    }
}

Test-SmokeFunction 'VaultUpload' 'el HANDLER del [A][18][C] deposita y LO QUE VIAJA VA CIFRADO' {
    # El test que importa: entra por Invoke-ActionEncryption, el mismo camino que
    # corre cuando el operador aprieta [C] (los helpers verdes con el wiring roto
    # son la leccion repetida del repo). Y el assert central es el guard por
    # mutacion del plan: si a Protect-PctkSecret le sacaran el cifrado, aca lo
    # que viaja seria la clave pelada y este test se pone ROJO.
    #
    # SE SHADOWEA Send-VaultSecretToCrm, Y NO ES OPCIONAL: sin eso, en cuanto
    # esta PC tenga la conexion al CRM configurada, el smoke DEPOSITARIA un
    # sobre de verdad en la boveda (misma trampa que la subida de bundles).
    $ErrorActionPreference = 'Stop'   # espejo de main.ps1; el smoke corre igual

    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $p = $rsa.ExportParameters($false)
        $script:jwkPrueba = [PSCustomObject]@{
            n = [Convert]::ToBase64String($p.Modulus).TrimEnd('=').Replace('+', '-').Replace('/', '_')
            e = [Convert]::ToBase64String($p.Exponent).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }
        [string] $script:claveReal = '111111-222222-333333-444444-555555-666666-777777-888888'
        $script:sobreQueViajo = ''
        $script:etiquetaQueViajo = ''

        function Get-DiskEncryptionStatus { param([string] $DriveLetter = 'C:')
            [PSCustomObject]@{
                Encryptable = $true; IsEncrypted = $true; ConversionLabel = 'FullyEncrypted'
                EncryptionPct = 100; EncryptionMethod = 'XtsAes128'; ProtectionOn = $true
                HasRecoveryProtector = $true
            } }
        # OJO: sin coma adelante. La funcion real devuelve el array PLANO (el
        # pipeline lo desenrolla y el @() del handler lo vuelve a juntar); un
        # doble con `, @(...)` mete un array adentro de otro y el KeyId8 se
        # pierde en PSObject.Properties aunque RecoveryPassword resuelva por
        # enumeracion de miembros -- exactamente el FAIL que tuvo este test.
        function Get-BitLockerRecoveryKey { param([string] $DriveLetter = 'C:')
            @([PSCustomObject]@{ KeyProtectorId = '{ABCD}'; KeyId8 = 'ABCD1234'; RecoveryPassword = $script:claveReal }) }
        function Save-BitLockerRecoveryKey { param([object[]] $Keys, [string] $OutputRootOverride = '', [string] $TimestampOverride = '') '' }
        function Get-VaultPublica { param([string] $RootOverride = '') $script:jwkPrueba }
        function Get-CrmConfig { param([string] $OutputRootOverride = '')
            [PSCustomObject]@{ Url = 'https://crm.de.prueba'; Token = 'token-de-prueba' } }
        function Test-PctkInteractiveConsole { $true }
        function Send-VaultSecretToCrm { param([string] $Url, [string] $Token, [string] $Tipo, [string] $SobreB64, [string] $Etiqueta = '', [string] $ComputerNameOverride = '', [int] $TimeoutSeconds = 60)
            $script:sobreQueViajo = $SobreB64
            $script:etiquetaQueViajo = $Etiqueta
            [PSCustomObject]@{ Ok = $true; Duplicate = $false; Message = 'Depositado.'; StatusCode = 201 } }
        # Primer prompt: la opcion del submenu ([C]). Segundo: depositar? (S).
        $script:prompts = 0
        function Read-Host { param([string] $Prompt) $script:prompts++; if ($script:prompts -eq 1) { 'C' } else { 'S' } }

        Invoke-ActionEncryption -MachineProfile ([PSCustomObject]@{ IsHome = $false }) | Out-Null

        if ($script:sobreQueViajo -eq '') { throw 'el handler no ofrecio depositar (el wiring se corto)' }
        if ($script:sobreQueViajo.Length -ne 344) {
            throw ('lo que viajo NO es un sobre RSA-2048 (mide {0}, no 344)' -f $script:sobreQueViajo.Length)
        }
        if ($script:sobreQueViajo.Contains($script:claveReal)) { throw 'LA CLAVE VIAJO EN CLARO' }
        if ($script:etiquetaQueViajo -notmatch 'ABCD1234') { throw 'la etiqueta perdio el Key ID' }

        # Y el sobre abre con la privada del test: es EL secreto, cifrado, no
        # cualquier cosa de 344 caracteres.
        [byte[]] $abierto = $rsa.Decrypt([Convert]::FromBase64String($script:sobreQueViajo), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        if ([System.Text.Encoding]::UTF8.GetString($abierto) -ne $script:claveReal) { throw 'el sobre no contiene la clave capturada' }
    } finally {
        $rsa.Dispose()
    }
}

Test-SmokeFunction 'VaultUpload' 'en consola no interactiva el deposito se saltea sin preguntar' {
    function Test-PctkInteractiveConsole { $false }
    function Read-Host { param([string] $Prompt) throw 'pregunto en una consola no interactiva' }
    function Send-VaultSecretToCrm { throw 'el smoke intento salir a la red' }

    $r = Invoke-VaultDepositOffer -Keys @([PSCustomObject]@{ KeyId8 = 'AAAA1111'; RecoveryPassword = 'x' })
    if ($r.Motivo -ne 'no-interactiva') { throw ('motivo inesperado: {0}' -f $r.Motivo) }
}

Test-SmokeFunction 'VaultUpload' 'el [A][18][C] sigue cableado al deposito (no se desconecto sin querer)' {
    # Chequeo por AST y preguntandole a la CARPETA, no a un archivo puntual: el
    # guard atado a un path se vacia en silencio cuando el codigo se muda
    # (leccion del split de Router.ps1).
    [string] $coreDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'core'
    $fn = $null
    foreach ($f in (Get-ChildItem -Path (Join-Path $coreDir '*.ps1') -File)) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
        $hit = $ast.Find({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Invoke-ActionEncryption' }, $true)
        if ($null -ne $hit) { $fn = $hit; break }
    }
    if ($null -eq $fn) { throw 'no encontre Invoke-ActionEncryption en core\' }

    $llamada = $fn.Find({ param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -and
        $n.GetCommandName() -eq 'Invoke-VaultDepositOffer' }, $true)
    if ($null -eq $llamada) { throw 'Invoke-ActionEncryption ya no llama a Invoke-VaultDepositOffer' }
}

# --- tools al dia: manifest + runtime .NET 8 de BCU + checker -----------------
Test-SmokeFunction 'ToolsAlDia' 'manifest: sha256 solo en pinned; los 5 bumps pinneados llevan hash; "requires" conocido' {
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($t in @($m.tools)) {
        [string] $pol = if ($t.PSObject.Properties['updatePolicy']) { [string]$t.updatePolicy } else { 'latest' }
        [string] $sha = if ($t.PSObject.Properties['sha256']) { [string]$t.sha256 } else { '' }
        if ($pol -ne 'pinned' -and $sha -ne '') { throw ('{0}: sha256 en una entry {1} (un hash fijo rompe la descarga en la proxima version)' -f $t.name, $pol) }
        if ($sha -ne '' -and $sha -notmatch '^[0-9a-f]{64}$') { throw ('{0}: sha256 mal formado' -f $t.name) }
        if ($t.PSObject.Properties['requires'] -and @('dotnet-desktop-8') -notcontains [string]$t.requires) {
            throw ('{0}: requires desconocido "{1}"' -f $t.name, $t.requires)
        }
    }
    foreach ($n in @('bcu', 'bleachbit', 'presentmon', 'wiztree', 'cpuz')) {
        $t = @($m.tools | Where-Object { $_.name -eq $n }) | Select-Object -First 1
        if ($null -eq $t) { throw ('{0} no esta en el manifest' -f $n) }
        if ([string]$t.sha256 -notmatch '^[0-9a-f]{64}$') { throw ('{0}: pinned sin sha256' -f $n) }
    }
}

Test-SmokeFunction 'ToolsAlDia' 'manifest: bcu 6.3 net8 en la org nueva, con requires' {
    [string] $manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\manifest.json'
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $t = @($m.tools | Where-Object { $_.name -eq 'bcu' }) | Select-Object -First 1
    if ([string]$t.url -notmatch '^https://github\.com/BCUninstaller/.*_net8\.0-windows.*\.zip$') { throw ('url inesperada: {0}' -f $t.url) }
    if ([string]$t.checkUpdate -notmatch 'repos/BCUninstaller/') { throw ('checkUpdate en la org vieja: {0}' -f $t.checkUpdate) }
    if ([string]$t.requires -ne 'dotnet-desktop-8') { throw 'bcu sin requires=dotnet-desktop-8' }
    if ([string]$t.version -ne '6.3.0') { throw ('version {0}' -f $t.version) }
}

function New-ToolsAlDiaFixture {
    param([string[]] $RuntimeVersions = @())
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-tad-' + [guid]::NewGuid().ToString('N'))
    [string] $bin  = Join-Path $root 'bin'
    [string] $dn   = Join-Path $root 'dotnet'
    New-Item -ItemType Directory -Path (Join-Path $bin 'BCUninstaller') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $bin 'Plain') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $bin 'BCUninstaller\BCUninstaller.exe') -Value 'x'
    Set-Content -LiteralPath (Join-Path $bin 'Plain\plain.exe') -Value 'x'
    foreach ($v in $RuntimeVersions) {
        New-Item -ItemType Directory -Path (Join-Path $dn ('shared\Microsoft.WindowsDesktop.App\' + $v)) -Force | Out-Null
    }
    return [PSCustomObject]@{
        Root = $root; Bin = $bin; DotNet = $dn
        Bcu   = [PSCustomObject]@{ name = 'bcu';   launchExe = 'BCUninstaller\BCUninstaller.exe'; requires = 'dotnet-desktop-8' }
        Plain = [PSCustomObject]@{ name = 'plain'; launchExe = 'Plain\plain.exe' }
    }
}

Test-SmokeFunction 'ToolsAlDia' 'deteccion .NET Desktop: 0, 1 y 2+ carpetas de version (y 9.x no vale para 8)' {
    $f0 = New-ToolsAlDiaFixture
    $f1 = New-ToolsAlDiaFixture -RuntimeVersions @('8.0.11')
    $f2 = New-ToolsAlDiaFixture -RuntimeVersions @('8.0.11', '9.0.2')
    $f9 = New-ToolsAlDiaFixture -RuntimeVersions @('9.0.2')
    try {
        if ((Get-DotNetDesktopRuntimeVersion -DotNetRoot $f0.DotNet).Count -ne 0) { throw '0 carpetas: esperaba 0' }
        if ((Get-DotNetDesktopRuntimeVersion -DotNetRoot $f1.DotNet).Count -ne 1) { throw '1 carpeta: esperaba Count 1 (trampa @() de 1 elemento)' }
        if ((Get-DotNetDesktopRuntimeVersion -DotNetRoot $f2.DotNet).Count -ne 2) { throw '2 carpetas: esperaba 2' }
        if (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $f0.DotNet) { throw '0 carpetas: dijo que hay 8' }
        if (-not (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $f1.DotNet)) { throw '1 carpeta 8.0.11: dijo que no hay 8' }
        if (-not (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $f2.DotNet)) { throw '8+9: dijo que no hay 8' }
        if (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $f9.DotNet) { throw 'solo 9.x: acepto como 8 (BCU no tiene rollForward)' }
    } finally {
        foreach ($f in @($f0, $f1, $f2, $f9)) { Remove-Item -LiteralPath $f.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Handler: Invoke-ToolLaunch es lo que corre la flecha-derecha del selector.
# Se shadowean winget, Start-Process, Get-Command y Write-ActionAudit; NUNCA corre winget real.
Test-SmokeFunction 'ToolsAlDia' 'lanzador: runtime presente -> no instala y abre' {
    $fx = New-ToolsAlDiaFixture -RuntimeVersions @('8.0.11')
    $script:wgCalls = 0; $script:spCalls = 0
    function winget { $script:wgCalls++; $global:LASTEXITCODE = 0 }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Bcu -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'opened') { throw ('resultado {0}' -f $r) }
        if ($script:wgCalls -ne 0) { throw 'instalo con el runtime ya presente' }
        if ($script:spCalls -ne 1) { throw ('Start-Process x{0}' -f $script:spCalls) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'lanzador: ausente + winget ok + re-deteccion ok -> instala con los flags y abre' {
    $fx = New-ToolsAlDiaFixture
    $script:wgArgs = @(); $script:spCalls = 0; $script:audit = @()
    $script:dnRoot = $fx.DotNet
    function winget {
        $script:wgArgs = @($args)
        New-Item -ItemType Directory -Path (Join-Path $script:dnRoot 'shared\Microsoft.WindowsDesktop.App\8.0.11') -Force | Out-Null
        $global:LASTEXITCODE = 0
    }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:audit += ('{0}:{1}' -f $Action, $Status) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Bcu -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'opened') { throw ('resultado {0}' -f $r) }
        [string] $a = $script:wgArgs -join ' '
        foreach ($need in @('install', '--id Microsoft.DotNet.DesktopRuntime.8', '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements')) {
            if ($a -notmatch [regex]::Escape($need)) { throw ('a winget le falta "{0}": {1}' -f $need, $a) }
        }
        if ($script:spCalls -ne 1) { throw 'no abrio tras instalar' }
        if ($script:audit -notcontains 'Tools.RuntimeInstall:Success') { throw 'sin audit Success' }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'lanzador: ausente + winget exit != 0 -> NO abre (aunque EAP=Stop)' {
    $fx = New-ToolsAlDiaFixture
    $script:spCalls = 0; $script:audit = @()
    function winget { $global:LASTEXITCODE = 1603 }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:audit += ('{0}:{1}' -f $Action, $Status) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Bcu -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'blocked') { throw ('resultado {0}' -f $r) }
        if ($script:spCalls -ne 0) { throw 'abrio BCU sin runtime' }
        if ($script:audit -notcontains 'Tools.RuntimeInstall:Failed') { throw 'sin audit Failed' }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'lanzador: winget "ok" pero el runtime no aparece -> NO abre (el exit code no alcanza)' {
    $fx = New-ToolsAlDiaFixture
    $script:spCalls = 0
    function winget { $global:LASTEXITCODE = 0 }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Bcu -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'blocked' -or $script:spCalls -ne 0) { throw ('resultado {0}, Start-Process x{1}' -f $r, $script:spCalls) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'lanzador: ausente sin winget -> NO abre' {
    $fx = New-ToolsAlDiaFixture
    $script:spCalls = 0; $script:wgCalls = 0
    function Get-Command { param($Name, $ErrorAction) if ($Name -eq 'winget') { return $null }; Microsoft.PowerShell.Core\Get-Command @PSBoundParameters }
    function winget { $script:wgCalls++ }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Bcu -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'blocked' -or $script:spCalls -ne 0 -or $script:wgCalls -ne 0) { throw ('resultado {0}, Start-Process x{1}, winget x{2}' -f $r, $script:spCalls, $script:wgCalls) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'lanzador: tool SIN requires abre como siempre, sin tocar winget' {
    $fx = New-ToolsAlDiaFixture
    $script:spCalls = 0; $script:wgCalls = 0
    function winget { $script:wgCalls++ }
    function Start-Process { param($FilePath, $WorkingDirectory, $ArgumentList) $script:spCalls++ }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    try {
        $r = Invoke-ToolLaunch -Tool $fx.Plain -BinDir $fx.Bin -DotNetRoot $fx.DotNet
        if ($r -ne 'opened' -or $script:spCalls -ne 1 -or $script:wgCalls -ne 0) { throw ('resultado {0}, Start-Process x{1}, winget x{2}' -f $r, $script:spCalls, $script:wgCalls) }
    } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ToolsAlDia' 'el selector (flecha-derecha) abre por Invoke-ToolLaunch, y nadie mas lanza launchExe' {
    [string] $root = Split-Path -Parent $PSScriptRoot
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'core\Router.ps1'), [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ToolsMenuInteractive' }, $true)
    if ($null -eq $fn) { throw 'no encontre Invoke-ToolsMenuInteractive' }
    $call = $fn.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-ToolLaunch' }, $true)
    if ($null -eq $call) { throw 'el selector ya no abre por Invoke-ToolLaunch: se saltea el chequeo de requires' }
    [string[]] $otros = @()
    foreach ($d in @('core', 'modules', 'utils')) {
        foreach ($f in @(Get-ChildItem -Path (Join-Path $root $d) -Filter '*.ps1' -File)) {
            if ($f.Name -eq 'Router.ps1') { continue }
            if ((Get-Content -LiteralPath $f.FullName -Raw) -match 'launchExe') { $otros += $f.Name }
        }
    }
    if ($otros.Count -gt 0) { throw ('otro archivo toca launchExe sin pasar por Invoke-ToolLaunch: {0}' -f ($otros -join ', ')) }
}

Test-SmokeFunction 'ToolsAlDia' 'checker: reconoce el asset net8.0 de BCU 6.3 (y no el .7z ni el pack de idioma)' {
    [string] $chk = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\Check-ToolUpdates.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($chk, [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq '_Get-GithubAssetVersion' }, $true)
    if ($null -eq $fn) { throw 'no encontre _Get-GithubAssetVersion en Check-ToolUpdates.ps1' }
    . ([scriptblock]::Create($fn.Extent.Text))
    # nombres literales del release v6.3, con el .7z primero a proposito
    [string[]] $v63 = @('BCUninstaller_6.3.0_portable.7z', 'BCUninstaller_6.3.0_setup.exe', 'Localisation_Pack_6.3.0.zip', 'BCUninstaller_6.3.0_net8.0-windows10.0.18362.0.zip')
    $r = _Get-GithubAssetVersion -Assets $v63
    if ($null -eq $r -or $r.Version -ne '6.3.0') { throw 'no saco 6.3.0 del release 6.3' }
    if ($r.Asset -ne 'BCUninstaller_6.3.0_net8.0-windows10.0.18362.0.zip') { throw ('gano otro asset: {0}' -f $r.Asset) }
    $r = _Get-GithubAssetVersion -Assets @('BCUninstaller_6.1.0.1_portable.zip')
    if ($null -eq $r -or $r.Version -ne '6.1.0.1') { throw 'rompio el formato viejo _portable.zip (1 solo asset)' }
    if ($null -ne (_Get-GithubAssetVersion -Assets @('PresentMon-2.6.0-x64.exe'))) { throw 'matcheo un asset de otro repo (PresentMon)' }
    if ($null -ne (_Get-GithubAssetVersion -Assets @('BCUninstaller_6.3.0_portable.7z'))) { throw 'el .7z no debe ganar' }
    $call = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq '_Get-GithubAssetVersion' }, $true)
    if ($null -eq $call) { throw 'el checker ya no llama a _Get-GithubAssetVersion' }
}

# --- #86: rutas con espacios a Start-Process + guard StrictMode del menu de tools ---
# PS 5.1 une -ArgumentList con ' ' SIN comillas: una ruta con espacios (PCTk en una
# carpeta con espacios, un perfil de usuario "Juan Perez" en %TEMP%) le llega al
# exe partida en varios argumentos. Se prueba el HANDLER con Start-Process
# shadoweado, uniendo los argumentos como los une PS 5.1.
Test-SmokeFunction 'Robustez86' '#86a OOSU: el .cfg en ruta con espacios llega entrecomillado (Invoke-OOSU10Profile)' {
    [string] $cfg = 'C:\Carpeta Con Espacios\x.cfg'
    $script:r86SpArgs = $null
    function Get-ShutUp10Path { 'C:\fake\OOSU10.exe' }
    function Test-Path { param([string] $LiteralPath, [string] $Path) $true }
    function Start-Process {
        [CmdletBinding()]
        param($FilePath, $ArgumentList, [switch] $PassThru, $WindowStyle)
        $script:r86SpArgs = @($ArgumentList)
        $p = [PSCustomObject]@{ ExitCode = 0 }
        $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) $true }
        $p | Add-Member -MemberType ScriptMethod -Name Kill -Value { }
        return $p
    }
    $r = Invoke-OOSU10Profile -Path $cfg
    if ($null -eq $script:r86SpArgs) { throw ('no llamo a Start-Process (Reason: {0})' -f $r.Reason) }
    [string] $joined = $script:r86SpArgs -join ' '
    if (-not $joined.Contains(('"{0}"' -f $cfg))) { throw ('la ruta del .cfg llega partida a OOSU10: {0}' -f $joined) }
    if ($joined -notmatch '/quiet') { throw ('se perdio /quiet: {0}' -f $joined) }
    if (-not $r.Success) { throw ('Success=$false: {0}' -f $r.Reason) }
}

Test-SmokeFunction 'Robustez86' '#86a selector: una tool .ps1 en carpeta con espacios llega entrecomillada a -File (Invoke-ToolLaunch)' {
    [string] $bin = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk 86 ' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $bin -Force)
    [string] $ps1 = Join-Path $bin 'mi tool.ps1'
    [System.IO.File]::WriteAllText($ps1, '# fixture #86')
    $script:r86SpArgs = $null
    function Start-Process { param($FilePath, $ArgumentList, $WorkingDirectory) $script:r86SpArgs = @($ArgumentList) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    try {
        $tool = [PSCustomObject]@{ name = 't86'; category = 'setup'; filename = 'mi tool.ps1' }
        $r = Invoke-ToolLaunch -Tool $tool -BinDir $bin
        if ($r -ne 'opened') { throw ('resultado {0}' -f $r) }
        [string] $joined = $script:r86SpArgs -join ' '
        if (-not $joined.Contains(('-File "{0}"' -f $ps1))) { throw ('la ruta del .ps1 llega partida a powershell -File: {0}' -f $joined) }
    } finally { Remove-Item -LiteralPath $bin -Recurse -Force -ErrorAction SilentlyContinue }
}

# El handler del [T] es Show-ToolsMenu. Bajo StrictMode, leer $manifest.tools o
# $t.category de un manifest que no los trae tira PropertyNotFoundStrict y se
# lleva el menu (y bajo EAP=Stop, el toolkit). Se shadowea la lectura del
# manifest, la consola (no interactiva) y el input ('B' = volver).
function New-R86ToolsMenuRun {
    param([string] $ManifestJson)
    Set-StrictMode -Version Latest
    $script:r86Json  = $ManifestJson
    $script:r86Lines = [System.Collections.Generic.List[string]]::new()
    $script:r86Warn  = [System.Collections.Generic.List[string]]::new()
    function Get-Content { param($Path, [switch] $Raw) $script:r86Json }
    function Test-PctkInteractiveConsole { $false }
    function Read-Host { param($Prompt) 'B' }
    function Write-Host { }
    function Write-PctkActionTitle { param($Title) }
    function Write-PctkLine { param([string] $Text, [string] $Kind) $script:r86Lines.Add($Text) }
    function Write-PctkWarn { param([string] $Text) $script:r86Warn.Add($Text) }
    function Write-PctkErr  { param([string] $Text) $script:r86Warn.Add($Text) }
    function Write-PctkHint { param([string] $Text) }
    Show-ToolsMenu -MachineProfile ([PSCustomObject]@{})
    return [PSCustomObject]@{ Lines = @($script:r86Lines); Warn = @($script:r86Warn) }
}

Test-SmokeFunction 'Robustez86' '#86b Show-ToolsMenu: manifest SIN tools degrada con aviso, no crashea (StrictMode)' {
    $o = New-R86ToolsMenuRun -ManifestJson '{ "version": 5 }'
    if (@($o.Warn).Count -lt 1) { throw 'no aviso que el manifest no trae herramientas' }
}

Test-SmokeFunction 'Robustez86' '#86b Show-ToolsMenu: tool SIN category se saltea con aviso; las sanas se listan (StrictMode)' {
    [string] $j = '{ "version": 5, "tools": [ { "name": "sana86", "category": "disco", "filename": "s.exe" }, { "name": "sincat86", "filename": "x.exe" } ] }'
    $o = New-R86ToolsMenuRun -ManifestJson $j
    if (-not (@($o.Lines) -match 'sana86'))    { throw 'la tool sana no se listo' }
    if (@($o.Lines) -match 'sincat86')         { throw 'la tool sin category se listo igual' }
    if (-not (@($o.Warn) -match 'sincat86'))   { throw 'no aviso que salteo la tool sin category' }
}

# Lint por AST (no por texto): un Start-Process cuyo -ArgumentList (nombrado o
# posicional, resuelto con StaticParameterBinder) lleva una variable o propiedad
# SUELTA -- sola o como elemento de un array -- pasa ese valor sin comillas. Si es
# una ruta, se parte en los espacios. Arreglo: ('"{0}"' -f $ruta).
# No mira splats (@params): ahi el binder no ve -ArgumentList (Apps.ps1, #77).
function Get-R86UnquotedStartProcessArg {
    param([System.Management.Automation.Language.Ast] $Ast, [string] $Label)
    [System.Collections.Generic.List[string]] $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($c in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        [string] $name = ''
        try { $name = [string] $c.GetCommandName() } catch { }
        if ($name -ne 'Start-Process') { continue }
        $b = [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($c, $true)
        if ($null -eq $b -or -not $b.BoundParameters.ContainsKey('ArgumentList')) { continue }
        [System.Collections.Generic.List[object]] $pend = [System.Collections.Generic.List[object]]::new()
        $pend.Add($b.BoundParameters['ArgumentList'].Value)
        while ($pend.Count -gt 0) {
            $e = $pend[0]; $pend.RemoveAt(0)
            if ($e -is [System.Management.Automation.Language.VariableExpressionAst] -or
                $e -is [System.Management.Automation.Language.MemberExpressionAst]) {
                [void] $hits.Add(('{0}:{1} -> {2}' -f $Label, $e.Extent.StartLineNumber, $e.Extent.Text))
            } elseif ($e -is [System.Management.Automation.Language.ArrayLiteralAst]) {
                foreach ($x in $e.Elements) { $pend.Add($x) }
            } elseif ($e -is [System.Management.Automation.Language.ArrayExpressionAst]) {
                foreach ($s in $e.SubExpression.Statements) { $pend.Add($s) }
            } elseif ($e -is [System.Management.Automation.Language.PipelineAst]) {
                if ($e.PipelineElements.Count -eq 1 -and $e.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                    $pend.Add($e.PipelineElements[0].Expression)
                }
            }
        }
    }
    return $hits.ToArray()   # los que llaman envuelven en @(): 0/1/N
}

Test-SmokeFunction 'StaticCheck' '#86 lint Start-Process: tiene diente (marca suelta/posicional/en array; no marca entrecomillada)' {
    [string] $src = @'
Start-Process -FilePath $e -ArgumentList @($Path, '/quiet')
Start-Process explorer.exe $Dir
Start-Process powershell.exe -ArgumentList '-File', $f.FullName
Start-Process -FilePath $e -ArgumentList ('"{0}"' -f $Path)
Start-Process powershell.exe -ArgumentList @('-File', ('"{0}"' -f $p))
Start-Process -FilePath 'msiexec.exe' -ArgumentList "/X{$guid} /qn"
Start-Process @startParams
Start-Process $url
'@
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref] $null, [ref] $null)
    [string[]] $h = @(Get-R86UnquotedStartProcessArg -Ast $ast -Label 'fx')
    [string] $got = $h -join ' | '
    foreach ($need in @('fx:1 -> $Path', 'fx:2 -> $Dir', 'fx:3 -> $f.FullName')) {
        if ($h -notcontains $need) { throw ('no marco {0}; marco: {1}' -f $need, $got) }
    }
    if ($h.Count -ne 3) { throw ('falsos positivos: {0}' -f $got) }
}

Test-SmokeFunction 'StaticCheck' '#86 Start-Process -ArgumentList sin variables sueltas (rutas sin comillas) en core/modules/utils/raiz' {
    [string] $rRoot = Split-Path -Parent $PSScriptRoot
    [string[]] $patterns = @('core\*.ps1', 'modules\*.ps1', 'utils\*.ps1',
                             'main.ps1', 'Launch.ps1', 'Release.ps1', 'Bootstrap-Tools.ps1')
    [System.Collections.Generic.List[string]] $all = [System.Collections.Generic.List[string]]::new()
    [int] $files = 0
    foreach ($p in $patterns) {
        foreach ($f in @(Get-ChildItem -Path (Join-Path $rRoot $p) -File -ErrorAction SilentlyContinue)) {
            $files++
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $null, [ref] $null)
            if ($null -eq $ast) { continue }
            foreach ($x in @(Get-R86UnquotedStartProcessArg -Ast $ast -Label $f.Name)) { [void] $all.Add($x) }
        }
    }
    if ($files -lt 20) { throw ('barrio solo {0} archivos: glob roto?' -f $files) }
    if ($all.Count -gt 0) {
        throw ('Start-Process con argumento suelto (una ruta con espacios se parte en PS 5.1): {0}. Usar (''"{{0}}"'' -f $ruta).' -f ($all -join ', '))
    }
}


# ─── #90 (4) MedicionFps: kit de medicion de FPS en CS2 (PresentMon + A/B) ────
# Fixtures SINTETICOS generados aca, con frametimes conocidos y resultados
# calculados a mano. Definiciones bajo prueba (las de modules\MedicionFps.ps1):
#   FPS promedio = 1000 / promedio(frametime ms)           (= frames / tiempo)
#   p99 frametime = rango-cercano: ordenado[min(n-1, floor(n*0.99))]
#   1 % low       = 1000 / p99 frametime
# Ojo: NINGUN test de este bloque lanza PresentMon ni mira el cs2.exe real. Si
# Mateo tiene CS2 abierto mientras corre el smoke, nada tiene que capturar:
# Get-Process y Start-Process van SIEMPRE shadowed (test seguro por diseño, no
# por casualidad del ambiente).
function New-SmokeFpsCsv {
    param(
        [Parameter(Mandatory)] [string]   $Path,
        [Parameter(Mandatory)] [ValidateSet('v2', 'v1', 'displayonly', 'unknown')] [string] $Schema,
        [Parameter(Mandatory)] [double[]] $FrameTimes,
        [string] $SwapChain = '0x000001A0',
        [switch] $LeadingNA,
        [double[]] $OtherSwapChainFrames = @()
    )
    [System.Collections.Generic.List[string]] $lines = [System.Collections.Generic.List[string]]::new()
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    switch ($Schema) {
        'v2' {
            $lines.Add('Application,ProcessID,SwapChainAddress,PresentRuntime,SyncInterval,PresentFlags,AllowsTearing,PresentMode,CPUStartTime,FrameTime,CPUBusy,CPUWait,GPULatency,GPUTime,GPUBusy,GPUWait,DisplayLatency,DisplayedTime')
            [double] $t = 0
            if ($LeadingNA) { $lines.Add(('cs2.exe,4242,{0},DXGI,0,0,1,Hardware: Independent Flip,0.0,NA,NA,NA,NA,NA,NA,NA,NA,NA' -f $SwapChain)) }
            foreach ($ft in $FrameTimes) {
                $t += $ft
                $lines.Add(('cs2.exe,4242,{0},DXGI,0,0,1,Hardware: Independent Flip,{1},{2},1.5,0.1,0.2,3.0,2.9,0.1,6.0,{2}' -f $SwapChain, $t.ToString($inv), $ft.ToString($inv)))
            }
            foreach ($ft in $OtherSwapChainFrames) {
                $lines.Add(('cs2.exe,4242,0x0000FFFF,DXGI,0,0,1,Composed: Flip,{0},{1},1.5,0.1,0.2,3.0,2.9,0.1,6.0,{1}' -f $t.ToString($inv), $ft.ToString($inv)))
            }
        }
        'v1' {
            $lines.Add('Application,ProcessID,SwapChainAddress,Runtime,SyncInterval,PresentFlags,AllowsTearing,PresentMode,TimeInSeconds,MsInPresentAPI,MsBetweenPresents,MsBetweenDisplayChange,MsUntilRenderComplete,MsUntilDisplayed')
            [double] $t = 0
            foreach ($ft in $FrameTimes) {
                $t += $ft / 1000
                $lines.Add(('cs2.exe,4242,{0},DXGI,0,0,1,Hardware: Independent Flip,{1},0.2,{2},{2},3.1,5.0' -f $SwapChain, $t.ToString($inv), $ft.ToString($inv)))
            }
        }
        'displayonly' {
            $lines.Add('Application,ProcessID,SwapChainAddress,PresentMode,MsBetweenDisplayChange')
            foreach ($ft in $FrameTimes) { $lines.Add(('cs2.exe,4242,{0},Hardware: Independent Flip,{1}' -f $SwapChain, $ft.ToString($inv))) }
        }
        'unknown' {
            $lines.Add('Application,ProcessID,Foo,Bar')
            foreach ($ft in $FrameTimes) { $lines.Add(('cs2.exe,4242,1,{0}' -f $ft.ToString($inv))) }
        }
    }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray())
}

function New-SmokeFpsPass {
    param([double] $Avg, [double] $Low = 0)
    if ($Low -eq 0) { $Low = $Avg * 0.6 }
    return [PSCustomObject]@{ AvgFps = $Avg; Low1Fps = $Low; Frames = 1000; Valid = $true }
}

function Assert-SmokeNear {
    param([double] $Got, [double] $Want, [string] $What, [double] $Tol = 0.01)
    if ([math]::Abs($Got - $Want) -gt $Tol) { throw ('{0}: esperado {1}, got {2}' -f $What, $Want, $Got) }
}

# 99 frames de 10 ms + 1 de 50 ms: promedio 10,4 ms -> 96,1538 fps; p99 = ordenado[99] = 50 ms -> 1 % low 20 fps.
[double[]] $script:SmokeFpsFtA = @(@(10.0) * 99) + @(50.0)
# 196 frames de 5 ms + 4 de 20 ms: promedio 5,3 ms -> 188,679 fps; p99 = ordenado[198] = 20 ms -> 1 % low 50 fps.
[double[]] $script:SmokeFpsFtB = @(@(5.0) * 196) + @(@(20.0) * 4)

Test-SmokeFunction 'MedicionFps' 'columna de frametime: FrameTime (2.x) > MsBetweenPresents (1.x / 2.6 default) > MsBetweenDisplayChange' {
    if ((Get-FpsFrametimeColumn -Header @('Application', 'FrameTime', 'MsBetweenPresents')) -ne 'FrameTime') { throw '2.x: no eligio FrameTime' }
    if ((Get-FpsFrametimeColumn -Header @('Application', 'MsBetweenPresents', 'MsBetweenDisplayChange')) -ne 'MsBetweenPresents') { throw '1.x: no eligio MsBetweenPresents' }
    if ((Get-FpsFrametimeColumn -Header @('Application', 'MsBetweenDisplayChange')) -ne 'MsBetweenDisplayChange') { throw 'solo display: no cayo a MsBetweenDisplayChange' }
    if ((Get-FpsFrametimeColumn -Header @('Application', 'Foo')) -ne '') { throw 'sin columna conocida tiene que devolver vacio' }
}

Test-SmokeFunction 'MedicionFps' 'resumen CSV 2.x (FrameTime): promedio y 1 % low calculados a mano, NA y otra swapchain fuera, en es-AR' {
    [string] $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-{0}.csv' -f [guid]::NewGuid().ToString('N'))
    $prevCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        # es-AR usa coma decimal: si el parser usa la cultura actual, 10.4 se lee mal.
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('es-AR')
        New-SmokeFpsCsv -Path $tmp -Schema 'v2' -FrameTimes $script:SmokeFpsFtA -LeadingNA -OtherSwapChainFrames @(1000.0, 1000.0, 1000.0)
        $s = Get-PresentMonCsvSummary -Path $tmp
        if ($s.Column -ne 'FrameTime') { throw ('columna: {0}' -f $s.Column) }
        if ($s.Frames -ne 100) { throw ('frames: esperado 100 (sin la fila NA ni la otra swapchain), got {0}' -f $s.Frames) }
        Assert-SmokeNear $s.AvgFps 96.1538 'AvgFps'
        Assert-SmokeNear $s.Low1Fps 20 'Low1Fps'
        Assert-SmokeNear $s.P99FrametimeMs 50 'P99FrametimeMs'
        if (-not $s.Valid) { throw ('100 frames tiene que ser valido: {0}' -f $s.Reason) }
    }
    finally {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'MedicionFps' 'resumen CSV 1.x (MsBetweenPresents): promedio y 1 % low calculados a mano' {
    [string] $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-{0}.csv' -f [guid]::NewGuid().ToString('N'))
    try {
        New-SmokeFpsCsv -Path $tmp -Schema 'v1' -FrameTimes $script:SmokeFpsFtB
        $s = Get-PresentMonCsvSummary -Path $tmp
        if ($s.Column -ne 'MsBetweenPresents') { throw ('columna: {0}' -f $s.Column) }
        if ($s.Frames -ne 200) { throw ('frames: {0}' -f $s.Frames) }
        Assert-SmokeNear $s.AvgFps 188.6792 'AvgFps'
        Assert-SmokeNear $s.Low1Fps 50 'Low1Fps'
        Assert-SmokeNear $s.P99FrametimeMs 20 'P99FrametimeMs'
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'resumen: columnas desconocidas = error claro; menos de 100 frames = no valido' {
    [string] $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-{0}.csv' -f [guid]::NewGuid().ToString('N'))
    try {
        New-SmokeFpsCsv -Path $tmp -Schema 'unknown' -FrameTimes @(10.0, 10.0)
        [bool] $threw = $false
        try { $null = Get-PresentMonCsvSummary -Path $tmp } catch { $threw = $true; if ($_.Exception.Message -notmatch 'columna') { throw ('mensaje poco claro: {0}' -f $_.Exception.Message) } }
        if (-not $threw) { throw 'un CSV sin columna de frametime tiene que tirar' }
        New-SmokeFpsCsv -Path $tmp -Schema 'displayonly' -FrameTimes (@(10.0) * 50)
        $s = Get-PresentMonCsvSummary -Path $tmp
        if ($s.Valid) { throw '50 frames no alcanzan para un 1 % low: tiene que dar Valid=$false' }
        if ([string]::IsNullOrWhiteSpace([string]$s.Reason)) { throw 'Valid=$false sin motivo' }
        Assert-SmokeNear $s.AvgFps 100 'AvgFps con 50 frames de 10 ms'
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'A/B: mejora clara (umbral default)' {
    $r = Compare-FpsAB -Base1 @((New-SmokeFpsPass 98), (New-SmokeFpsPass 100), (New-SmokeFpsPass 103)) `
                       -Variant @((New-SmokeFpsPass 124), (New-SmokeFpsPass 125), (New-SmokeFpsPass 126)) `
                       -Base2 @((New-SmokeFpsPass 101), (New-SmokeFpsPass 102), (New-SmokeFpsPass 104))
    if ($r.Verdict -ne 'mejora') { throw ('veredicto: {0} (delta {1})' -f $r.Verdict, $r.DeltaPct) }
    Assert-SmokeNear $r.BaseRef 101 'BaseRef'
    Assert-SmokeNear $r.DeltaPct 23.7624 'DeltaPct'
    Assert-SmokeNear $r.DriftPct 1.9802 'DriftPct'
    if (-not $r.Reliable) { throw 'deriva 2 % con umbral 10 tiene que ser confiable' }
}

Test-SmokeFunction 'MedicionFps' 'A/B: dentro del ruido (umbral default 10 %)' {
    $r = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100) -Variant @(New-SmokeFpsPass 104) -Base2 @(New-SmokeFpsPass 101)
    if ($r.ThresholdPct -ne 10) { throw ('umbral default: esperado 10, got {0}' -f $r.ThresholdPct) }
    if ($r.Verdict -ne 'dentro del ruido') { throw ('veredicto: {0} (delta {1})' -f $r.Verdict, $r.DeltaPct) }
    Assert-SmokeNear $r.DeltaPct 3.4826 'DeltaPct'
}

Test-SmokeFunction 'MedicionFps' 'A/B: empeora' {
    $r = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100) -Variant @(New-SmokeFpsPass 80) -Base2 @(New-SmokeFpsPass 99)
    if ($r.Verdict -ne 'empeora') { throw ('veredicto: {0} (delta {1})' -f $r.Verdict, $r.DeltaPct) }
    Assert-SmokeNear $r.DeltaPct -19.5980 'DeltaPct'
}

Test-SmokeFunction 'MedicionFps' 'A/B: deriva base-base alta = medicion no confiable (aunque la variante "mejore")' {
    $r = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100) -Variant @(New-SmokeFpsPass 130) -Base2 @(New-SmokeFpsPass 120)
    if ($r.Verdict -ne 'medicion no confiable, repetir') { throw ('veredicto: {0} (deriva {1})' -f $r.Verdict, $r.DriftPct) }
    if ($r.Reliable) { throw 'Reliable tiene que ser $false' }
    Assert-SmokeNear $r.DriftPct 18.1818 'DriftPct'
}

Test-SmokeFunction 'MedicionFps' 'A/B: umbral parametrizable y metrica 1 % low' {
    # Los mismos datos del caso "ruido" con umbral 2 % ya son mejora.
    $r = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100) -Variant @(New-SmokeFpsPass 104) -Base2 @(New-SmokeFpsPass 101) -ThresholdPct 2
    if ($r.Verdict -ne 'mejora') { throw ('umbral 2: veredicto {0}' -f $r.Verdict) }
    # Y la deriva de 18 % con umbral 25 deja de invalidar.
    $r2 = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100) -Variant @(New-SmokeFpsPass 130) -Base2 @(New-SmokeFpsPass 120) -ThresholdPct 25
    if ($r2.Verdict -ne 'dentro del ruido') { throw ('umbral 25: veredicto {0}' -f $r2.Verdict) }
    # Metrica 1 % low: el promedio no cambia, el 1 % low empeora.
    $r3 = Compare-FpsAB -Base1 @(New-SmokeFpsPass 100 60) -Variant @(New-SmokeFpsPass 100 40) -Base2 @(New-SmokeFpsPass 100 61) -Metric 'Low1Fps'
    if ($r3.Verdict -ne 'empeora') { throw ('1 % low: veredicto {0}' -f $r3.Verdict) }
    if ($r3.Metric -ne 'Low1Fps') { throw ('metrica: {0}' -f $r3.Metric) }
}

Test-SmokeFunction 'MedicionFps' 'A/B: lote de 1 pasada pasado como escalar (trampa del 1 elemento, StrictMode)' {
    Set-StrictMode -Version Latest
    $r = Compare-FpsAB -Base1 (New-SmokeFpsPass 100) -Variant (New-SmokeFpsPass 125) -Base2 (New-SmokeFpsPass 100)
    if ($r.Verdict -ne 'mejora') { throw ('veredicto: {0}' -f $r.Verdict) }
}

Test-SmokeFunction 'MedicionFps' 'guia en pantalla: Workshop FPS Benchmark, settings fijos, pasadas, no tocar; sin prometer numeros' {
    [string] $g = (Get-FpsBenchGuide) -join "`n"
    foreach ($need in @('Workshop', 'FPS Benchmark', 'settings', 'pasadas', 'no toques')) {
        if ($g -notmatch [regex]::Escape($need)) { throw ('a la guia le falta: {0}' -f $need) }
    }
    if ($g -match '\d+\s*%\s*(mas|más)') { throw 'la guia promete un porcentaje de mejora' }
}

function Invoke-SmokeFpsShadowed {
    # Corre $Body con PresentMon / cs2 / pausas shadowed. Start-Process escribe el
    # CSV fixture A en el --output_file que recibe, como lo haria PresentMon.
    param([scriptblock] $Body, [bool] $Cs2Running = $true)
    $script:SmokeFpsOut       = [System.Collections.Generic.List[string]]::new()
    $script:SmokeFpsStarts    = [System.Collections.Generic.List[string]]::new()
    $script:SmokeFpsCs2       = $Cs2Running
    function Get-Process {
        [CmdletBinding()] param([string[]] $Name, [int[]] $Id)
        if ($script:SmokeFpsCs2 -and @($Name) -contains 'cs2') { return [PSCustomObject]@{ Name = 'cs2'; Id = 4242 } }
        if (-not $PSBoundParameters.ContainsKey('Name')) { return @() }
        return $null
    }
    function Start-Process {
        [CmdletBinding()] param([string] $FilePath, [object] $ArgumentList, [switch] $PassThru, [switch] $Wait, [string] $WindowStyle, [string] $WorkingDirectory, [switch] $NoNewWindow)
        [string] $a = [string]$ArgumentList
        $script:SmokeFpsStarts.Add($a)
        if ($a -match '--output_file "([^"]+)"') { New-SmokeFpsCsv -Path $Matches[1] -Schema 'v2' -FrameTimes $script:SmokeFpsFtA }
        $p = [PSCustomObject]@{ Id = 9999; HasExited = $true; ExitCode = 0 }
        $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($ms) return $true }
        return $p
    }
    function Start-Sleep { param([int] $Seconds, [int] $Milliseconds) }
    function Test-FpsElevated { return $true }
    function Set-FpsKeepAwake { param([bool] $On) }
    # tools\bin no existe en el repo: el exe se finge, y la descarga NUNCA corre en un test.
    function Get-PresentMonExePath { return 'C:\pctk-smoke-fake\PresentMon.exe' }
    function Invoke-PresentMonDownload { throw 'el smoke intento bajar PresentMon' }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    function Write-PctkLine { param([AllowEmptyString()][string] $Text, [string] $Kind) $script:SmokeFpsOut.Add($Text) }
    function Write-Host { param([object] $Object, $ForegroundColor, [switch] $NoNewline) $script:SmokeFpsOut.Add([string]$Object) }
    function Clear-Host { }
    & $Body
}

Test-SmokeFunction 'MedicionFps' 'handler [F] completo bajo StrictMode: captura un lote (PresentMon shadowed), imprime el resumen y deja CSV + lote.json' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-h-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        Invoke-SmokeFpsShadowed -Body {
            $script:SmokeFpsQ = [System.Collections.Generic.Queue[string]]::new()
            foreach ($k in @('1', 'B')) { $script:SmokeFpsQ.Enqueue($k) }
            function Read-PctkMenuChoice { param($Rows, $RenderHeader, $Prompt) return $script:SmokeFpsQ.Dequeue() }
            function Read-Host { param([string] $Prompt) return '' }
            Invoke-FpsMeasurement -MachineProfile ([PSCustomObject]@{ Dummy = $true }) -OutputRootOverride $root
            if ($script:SmokeFpsQ.Count -ne 0) { throw 'el submenu no consumio la B' }
        }
        [string] $all = $script:SmokeFpsOut -join "`n"
        if ($all -notmatch '96[,.]\d') { throw ('el resumen impreso no muestra el promedio (96,x fps):' + "`n" + $all) }
        if ($all -notmatch '1 % low') { throw 'el resumen impreso no muestra el 1 % low' }
        [object[]] $lotes = @(Get-ChildItem -LiteralPath (Join-Path $root 'medicion-fps') -Directory)
        if ($lotes.Count -ne 1) { throw ('lotes creados: {0}' -f $lotes.Count) }
        [object[]] $csvs = @(Get-ChildItem -LiteralPath $lotes[0].FullName -Filter 'pasada-*.csv')
        if ($csvs.Count -ne 3) { throw ('pasadas default: esperadas 3, CSV encontrados {0}' -f $csvs.Count) }
        $j = Get-Content -LiteralPath (Join-Path $lotes[0].FullName 'lote.json') -Raw | ConvertFrom-Json
        if (@($j.Passes).Count -ne 3) { throw 'lote.json sin las 3 pasadas' }
        Assert-SmokeNear ([double]$j.AvgFps) 96.1538 'lote.json AvgFps'
        # Antes de capturar se corta una sesion colgada (patron del ayudante medido).
        if (@($script:SmokeFpsStarts | Where-Object { $_ -match '--terminate_existing_session' }).Count -lt 1) { throw 'no corta la sesion ETW previa' }
        if (@($script:SmokeFpsStarts | Where-Object { $_ -match '--process_name cs2\.exe' -and $_ -match '--timed \d+' -and $_ -match '--terminate_after_timed' -and $_ -match '--delay \d+' }).Count -ne 3) {
            throw ('argumentos de PresentMon inesperados: {0}' -f ($script:SmokeFpsStarts -join ' || '))
        }
        # #42: el dir del lote lleva el sello de PCTk (yyyy-MM-dd_HHmm) + etiqueta.
        if ($lotes[0].Name -cnotmatch '^\d{4}-\d{2}-\d{2}_\d{4}_[a-z0-9-]+(-\d+)?$') { throw ('dir del lote "{0}"' -f $lotes[0].Name) }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'handler [F] sin cs2.exe: mensaje claro, sin crash, sin lanzar PresentMon ni crear archivos' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-n-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        Invoke-SmokeFpsShadowed -Cs2Running $false -Body {
            $script:SmokeFpsQ = [System.Collections.Generic.Queue[string]]::new()
            foreach ($k in @('1', 'B')) { $script:SmokeFpsQ.Enqueue($k) }
            function Read-PctkMenuChoice { param($Rows, $RenderHeader, $Prompt) return $script:SmokeFpsQ.Dequeue() }
            function Read-Host { param([string] $Prompt) return '' }
            Invoke-FpsMeasurement -MachineProfile ([PSCustomObject]@{ Dummy = $true }) -OutputRootOverride $root
        }
        [string] $all = $script:SmokeFpsOut -join "`n"
        if ($all -notmatch 'CS2 no esta abierto') { throw ('falta el mensaje claro:' + "`n" + $all) }
        if ($script:SmokeFpsStarts.Count -ne 0) { throw 'lanzo PresentMon sin cs2 corriendo' }
        if (Test-Path -LiteralPath (Join-Path $root 'medicion-fps\*\pasada-1.csv')) { throw 'creo una pasada sin cs2' }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'handler [F] comparar: 3 lotes guardados -> veredicto impreso y comparacion a archivo' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-c-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        Invoke-SmokeFpsShadowed -Body {
            $script:SmokeFpsQ = [System.Collections.Generic.Queue[string]]::new()
            foreach ($k in @('1', '1', '1', '2', 'B')) { $script:SmokeFpsQ.Enqueue($k) }
            function Read-PctkMenuChoice { param($Rows, $RenderHeader, $Prompt) return $script:SmokeFpsQ.Dequeue() }
            function Read-Host { param([string] $Prompt) return '' }
            Invoke-FpsMeasurement -MachineProfile ([PSCustomObject]@{ Dummy = $true }) -OutputRootOverride $root
        }
        [string] $all = $script:SmokeFpsOut -join "`n"
        # Los 3 lotes son el mismo fixture: deriva 0, delta 0.
        if ($all -notmatch 'dentro del ruido') { throw ('falta el veredicto:' + "`n" + $all) }
        if (@(Get-ChildItem -LiteralPath (Join-Path $root 'medicion-fps') -Filter 'comparacion-*.txt').Count -ne 1) { throw 'no escribio la comparacion a archivo' }
        # #42: comparacion-yyyy-MM-dd_HHmmss.txt (con segundos: no hay otra proteccion contra pisarse)
        [string] $cn = @(Get-ChildItem -LiteralPath (Join-Path $root 'medicion-fps') -Filter 'comparacion-*.txt')[0].Name
        if ($cn -cnotmatch '^comparacion-\d{4}-\d{2}-\d{2}_\d{6}(-\d+)?\.txt$') { throw ('comparacion "{0}"' -f $cn) }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'gate HW (Invoke-FpsGate): sin CS2 falla limpio con "abri CS2" y escribe FAIL a archivo' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-g-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        $g = $null
        Invoke-SmokeFpsShadowed -Cs2Running $false -Body { $script:SmokeFpsGate = Invoke-FpsGate -OutputRootOverride $root }
        $g = $script:SmokeFpsGate
        if ($g.Pass) { throw 'sin CS2 dio PASS' }
        [string] $txt = Get-Content -LiteralPath $g.ReportPath -Raw
        if ($txt -notmatch 'FAIL' -or $txt -notmatch 'abri CS2') { throw ('reporte del gate: ' + $txt) }
        if ($script:SmokeFpsStarts.Count -ne 0) { throw 'el gate lanzo PresentMon sin CS2' }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'gate HW (Invoke-FpsGate): con CS2 y PresentMon shadowed hace 3 capturas y escribe PASS + resumen' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-fps-g2-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        # El fixture A dura 1,04 s: el gate pide 1 s de captura para que la duracion cuadre.
        Invoke-SmokeFpsShadowed -Body { $script:SmokeFpsGate = Invoke-FpsGate -OutputRootOverride $root -Seconds 1 -DelaySeconds 0 }
        $g = $script:SmokeFpsGate
        [string] $txt = Get-Content -LiteralPath $g.ReportPath -Raw
        if (-not $g.Pass) { throw ('con todo shadowed dio FAIL: ' + $txt) }
        # #42: gate-yyyy-MM-dd_HHmm.txt
        if ([System.IO.Path]::GetFileName([string] $g.ReportPath) -cnotmatch '^gate-\d{4}-\d{2}-\d{2}_\d{4}\.txt$') { throw ('reporte del gate "{0}"' -f $g.ReportPath) }
        if ($txt -notmatch 'PASS') { throw 'el reporte no dice PASS' }
        if (@($script:SmokeFpsStarts | Where-Object { $_ -match '--output_file' }).Count -ne 3) { throw 'no hizo 3 capturas' }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'MedicionFps' 'menu principal: [F] en DIAGNOSTICO y el dispatch llega a Invoke-FpsMeasurement; nunca dentro del [1]' {
    [object[]] $rows = Get-MainMenuRows
    if (-not @($rows | Where-Object { $_.Kind -eq 'Item' -and $_.Key -eq 'F' })) { throw 'el menu principal no tiene [F]' }
    $script:SmokeFpsCalled = $false
    function Invoke-FpsMeasurement { param($MachineProfile, $OutputRootOverride) $script:SmokeFpsCalled = $true }
    Invoke-MainMenuDispatch -Choice 'f' -MachineProfile ([PSCustomObject]@{ Dummy = $true })
    if (-not $script:SmokeFpsCalled) { throw '[F] no despacha a Invoke-FpsMeasurement' }
    # La medicion nunca corre sola dentro del pipeline automatico.
    foreach ($f in @(Get-ChildItem -Path (Join-Path $repoRoot 'core') -Filter '*.ps1' -File)) {
        if ($f.Name -eq 'Router.ps1') { continue }
        if ((Get-Content -LiteralPath $f.FullName -Raw) -match 'Invoke-FpsMeasurement|Invoke-FpsCapture') { throw ('la medicion aparece en {0}' -f $f.Name) }
    }
}


# ─── #42: un solo formato de fecha en los nombres que escribe PCTk ────────────
# Convencion: yyyy-MM-dd_HHmm (con segundos SOLO donde el productor puede pisarse
# en el mismo minuto). UNA definicion: Get-PctkStamp (utils\Stamp.ps1). El guard
# lee el AST (los comentarios que describen un formato no cuentan) y distingue
# nombre de contenido por un hecho duro: un formato con HH y con ':' NO puede ser
# un nombre de archivo en Windows (pantalla, ISO 8601), uno con HH y sin ':' si.

# Devuelve las violaciones de un AST: 'linea: motivo'.
function Get-Smoke42Violations {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast)
    [System.Collections.Generic.List[string]] $out = [System.Collections.Generic.List[string]]::new()
    # Formato "de nombre": lleva la hora (HH) y ningun ':' en la parte de formato.
    $esNombre = { param([string] $f) ($f -cmatch 'HH') -and ($f -notmatch ':') }

    # (a) Get-Date -Format / -UFormat
    foreach ($c in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        if ([string] $c.GetCommandName() -ne 'Get-Date') { continue }
        $els = @($c.CommandElements)
        for ($i = 1; $i -lt $els.Count; $i++) {
            $e = $els[$i]
            if ($e -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
            [string] $pn = $e.ParameterName
            if (-not ('format'.StartsWith($pn, [System.StringComparison]::OrdinalIgnoreCase) -or
                      'uformat'.StartsWith($pn, [System.StringComparison]::OrdinalIgnoreCase))) { continue }
            $arg = if ($null -ne $e.Argument) { $e.Argument } elseif ($i + 1 -lt $els.Count) { $els[$i + 1] } else { $null }
            if ($arg -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                if (& $esNombre ([string] $arg.Value)) { [void] $out.Add(('{0}: Get-Date -Format ''{1}''' -f $c.Extent.StartLineNumber, $arg.Value)) }
            } else {
                [void] $out.Add(('{0}: Get-Date -Format con argumento no constante (no se puede verificar)' -f $c.Extent.StartLineNumber))
            }
        }
    }
    # (b) <x>.ToString('...HH...')
    foreach ($m in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))) {
        if ($m.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
        if ([string] $m.Member.Value -ne 'ToString') { continue }
        if ($null -eq $m.Arguments -or @($m.Arguments).Count -eq 0) { continue }
        $a0 = @($m.Arguments)[0]
        if ($a0 -is [System.Management.Automation.Language.StringConstantExpressionAst] -and (& $esNombre ([string] $a0.Value))) {
            [void] $out.Add(('{0}: .ToString(''{1}'')' -f $m.Extent.StartLineNumber, $a0.Value))
        }
    }
    # (c) '{0:...HH...}' (operador -f y [string]::Format)
    foreach ($s in @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
        [string] $v = [string] $s.Value
        foreach ($mm in [regex]::Matches($v, '\{\d+:([^}]*)\}')) {
            if (& $esNombre ([string] $mm.Groups[1].Value)) { [void] $out.Add(('{0}: formato compuesto ''{1}''' -f $s.Extent.StartLineNumber, $mm.Value)) }
        }
    }
    return , $out
}

function Get-Smoke42SourceViolations {
    param([Parameter(Mandatory)] [string] $Source)
    $perr = $null; $tok = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref] $tok, [ref] $perr)
    return , (Get-Smoke42Violations -Ast $ast)
}

Test-SmokeFunction 'Stamp' 'guard de fecha: reconoce los formatos de nombre (AST) y deja pasar contenido, fecha sola y comentarios' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $malos = [ordered]@{
        'Get-Date -Format'          = "`$x = Get-Date -Format 'yyyyMMdd-HHmmss'"
        '-Format con guion bajo'    = "`$x = (Get-Date -Format 'yyyy-MM-dd_HHmmss')"
        '-f con ToString'           = "`$x = (Get-Date).ToString('yyyy-MM-dd_HHmm')"
        'String.Format'             = "`$x = [string]::Format('{0:yyyyMMdd-HHmm}', `$d)"
        'operador -f'               = "`$x = '{0:yyyy-MM-dd_HHmm}' -f `$d"
        'dentro de string expandible' = "`$x = `"a `$((Get-Date).ToString('yyyyMMdd-HHmmss'))`""
        'argumento no constante'    = "`$x = Get-Date -Format `$fmt"
        'parametro abreviado'       = "`$x = Get-Date -f 'yyyyMMdd-HHmmss'"
    }
    foreach ($k in $malos.Keys) {
        if ((Get-Smoke42SourceViolations -Source $malos[$k]).Count -lt 1) { throw ('el guard NO caza: {0}' -f $k) }
    }
    $buenos = [ordered]@{
        'fecha sola'                = "`$x = Get-Date -Format 'yyyy-MM-dd'"
        'contenido con dos puntos'  = "`$x = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'"
        'ISO'                       = "`$x = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')"
        'round-trip'                = "`$x = (Get-Date).ToString('o')"
        'compuesto con dos puntos'  = "`$x = '{0:dd/MM/yyyy HH:mm}' -f `$d"
        'comentario'                = "# Get-Date -Format 'yyyyMMdd-HHmmss'`n`$x = 1"
        'string comun'              = "`$x = 'yyyyMMdd-HHmmss'"
    }
    foreach ($k in $buenos.Keys) {
        $v = Get-Smoke42SourceViolations -Source $buenos[$k]
        if ($v.Count -gt 0) { throw ('el guard marca algo valido ({0}): {1}' -f $k, ($v -join ' | ')) }
    }
}

# Sitios permitidos por lista explicita (archivo relativo, motivo). Hoy ninguno:
# los dos productores que corren en job (Backup-Drivers, Save-Snapshot) reciben el
# sello como argumento, calculado afuera.
$script:Smoke42Allow = @()

Test-SmokeFunction 'Stamp' 'guard de fecha: ningun producto formatea fecha+hora para un NOMBRE fuera de Get-PctkStamp' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Split-Path -Parent $PSScriptRoot
    [System.Collections.Generic.List[string]] $files = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File)) { [void] $files.Add($f.FullName) }
    foreach ($d in @('core', 'modules', 'utils', 'tools')) {
        $p = Join-Path $root $d
        if (Test-Path -LiteralPath $p -PathType Container) {
            foreach ($f in @(Get-ChildItem -LiteralPath $p -Filter '*.ps1' -File -Recurse)) { [void] $files.Add($f.FullName) }
        }
    }
    # Sin esto el guard queda verde por vacuidad si alguien mueve las carpetas.
    if ($files.Count -lt 40) { throw ('el guard solo vio {0} archivos: se movieron las carpetas del producto?' -f $files.Count) }
    [string] $helper = Join-Path $root 'utils\Stamp.ps1'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'falta utils\Stamp.ps1 (Get-PctkStamp)' }
    [System.Collections.Generic.List[string]] $bad = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $files) {
        if ($path -eq $helper) { continue }
        [string] $rel = $path.Substring($root.Length + 1)
        if ($script:Smoke42Allow -contains $rel) { continue }
        $perr = $null; $tok = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tok, [ref] $perr)
        foreach ($v in (Get-Smoke42Violations -Ast $ast)) { [void] $bad.Add(('{0}:{1}' -f $rel, $v)) }
    }
    if ($bad.Count -gt 0) { throw ('formato de fecha+hora para nombre fuera de Get-PctkStamp: ' + ($bad -join ' ;; ')) }
}

Test-SmokeFunction 'Stamp' 'Get-PctkStamp: yyyy-MM-dd_HHmm exacto, -Seconds agrega segundos, cultura invariante' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    if (-not (Get-Command -Name 'Get-PctkStamp' -CommandType Function -ErrorAction SilentlyContinue)) { throw 'no existe Get-PctkStamp' }
    [datetime] $d = [datetime]::new(2026, 10, 9, 4, 5, 7)
    [string] $a = Get-PctkStamp -Date $d
    if ($a -cne '2026-10-09_0405') { throw ('sin segundos: "{0}"' -f $a) }
    [string] $b = Get-PctkStamp -Date $d -Seconds
    if ($b -cne '2026-10-09_040507') { throw ('con segundos: "{0}"' -f $b) }
    if ((Get-PctkStamp) -notmatch '^\d{4}-\d{2}-\d{2}_\d{4}$') { throw 'default (ahora) no respeta el formato' }
    if ((Get-PctkStamp -Seconds) -notmatch '^\d{4}-\d{2}-\d{2}_\d{6}$') { throw '-Seconds (ahora) no respeta el formato' }
    # Una cultura con otro calendario/digitos no tiene que colarse.
    $prev = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('ar-SA')
        [string] $c = Get-PctkStamp -Date $d
        if ($c -cne '2026-10-09_0405') { throw ('cultura ar-SA cambio el sello: "{0}"' -f $c) }
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $prev }
}

# ─── #42 validadores: todo tests\*.ps1 que dot-sourcea sueltos de core\/modules\ carga utils\ por loop ───
# Un validador de Sandbox con lista a mano se queda atras de cada dependencia nueva (#90: detectores;
# #42: Get-PctkStamp). Se le pregunta a la carpeta, por AST (los comentarios no cuentan).
# Excepciones por archivo, con motivo.
$script:Smoke42ValidatorAllow = @{
    'uninstall-validate.ps1' = 'T1 corre en un runspace aparte con _stub + UninstallToolkit en un root falso: sale por el guard antes de Get-PctkStamp'
}

Test-SmokeFunction 'Stamp' 'validadores de tests\: si dot-sourcean sueltos de core\/modules\, cargan utils\ completo por loop' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Split-Path -Parent $PSScriptRoot
    [int] $seen = 0
    [System.Collections.Generic.List[string]] $bad = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root 'tests') -Filter '*.ps1' -File)) {
        if ($script:Smoke42ValidatorAllow.ContainsKey($f.Name)) { continue }
        $perr = $null; $tok = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref] $tok, [ref] $perr)
        # dot-source (`. expr`) cuyo argumento nombra un archivo suelto core\X.ps1 / modules\X.ps1
        [object[]] $loose = @($ast.FindAll({
            param($n)
            if ($n -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
            if ($n.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Dot) { return $false }
            [object[]] $s = @($n.FindAll({
                param($m)
                ($m -is [System.Management.Automation.Language.StringConstantExpressionAst]) -and
                ($m.Value -match '^(core|modules)\\[^\\]+\.ps1$')
            }, $true))
            return ($s.Count -gt 0)
        }, $true))
        if ($loose.Count -eq 0) { continue }
        $seen++
        # carga utils\ por loop: Get-ChildItem sobre una ruta que nombra 'utils' (literal, no comentario)
        [bool] $loop = $false
        foreach ($c in @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst]) -and ($n.GetCommandName() -in @('Get-ChildItem', 'gci', 'dir', 'ls')) }, $true))) {
            [object[]] $u = @($ast.FindAll({
                param($m)
                ($m -is [System.Management.Automation.Language.StringConstantExpressionAst]) -and ($m.Value -ceq 'utils')
            }, $true) | Where-Object { $_.Extent.StartOffset -ge $c.Extent.StartOffset -and $_.Extent.EndOffset -le $c.Extent.EndOffset })
            [object[]] $folderLoop = @($ast.FindAll({
                param($m)
                ($m -is [System.Management.Automation.Language.ForEachStatementAst]) -and
                ($m.Extent.StartOffset -le $c.Extent.StartOffset) -and ($m.Extent.EndOffset -ge $c.Extent.EndOffset) -and
                (@($m.Condition.FindAll({ param($k) ($k -is [System.Management.Automation.Language.StringConstantExpressionAst]) -and ($k.Value -ceq 'utils') }, $true)).Count -gt 0)
            }, $true))
            if ($u.Count -gt 0 -or $folderLoop.Count -gt 0) { $loop = $true; break }
        }
        if (-not $loop) { [void] $bad.Add($f.Name) }
    }
    # Piso contra vacuidad: hoy snapshot-vm-validate.ps1 es de este tipo.
    if ($seen -lt 1) { throw 'no se encontro ningun validador con dot-source suelto de core\/modules\: el test quedo vacio' }
    if ($bad.Count -gt 0) { throw ('validador(es) que dot-sourcean sueltos de core\/modules\ sin cargar utils\ por loop: ' + ($bad -join ', ')) }
}

# ─── #42 productores: cada uno escribe su nombre con el sello nuevo ───────────
$script:Smoke42Host = [string] $env:COMPUTERNAME.ToLowerInvariant()

Test-SmokeFunction 'Stamp' 'Save-BitLockerRecoveryKey: dir <host-en-minusculas>_yyyy-MM-dd_HHmmss (con segundos: una clave no se pisa)' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [object[]] $one = @([PSCustomObject]@{ KeyProtectorId = '{1}'; KeyId8 = '12345678'; RecoveryPassword = '111111-222222' })
    [string] $tmp = Join-Path $env:TEMP ('pctk-s42-enc-' + [System.Guid]::NewGuid().ToString('N'))
    try {
        [string] $path = Save-BitLockerRecoveryKey -Keys $one -OutputRootOverride $tmp
        [string] $dirName = Split-Path -Leaf (Split-Path -Parent $path)
        if ($dirName -cnotmatch ('^' + [regex]::Escape($script:Smoke42Host) + '_\d{4}-\d{2}-\d{2}_\d{6}$')) { throw ('dir "{0}"' -f $dirName) }
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } }
}

Test-SmokeFunction 'Stamp' 'Invoke-ExportClientLogs: ZIP <host-en-minusculas>_yyyy-MM-dd_HHmm.zip en el Escritorio' {
    $ErrorActionPreference = 'Stop'
    [string] $tmpOut  = Join-Path $env:TEMP ('pctk-s42-out-'  + [System.Guid]::NewGuid().ToString('N'))
    [string] $tmpDest = Join-Path $env:TEMP ('pctk-s42-dest-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -Path (Join-Path $tmpOut 'audit') -ItemType Directory -Force | Out-Null
    New-Item -Path $tmpDest -ItemType Directory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $tmpOut 'audit\2026-10-19.jsonl') -Value '{"Action":"test"}' -Encoding UTF8
    try {
        function Read-Host { '' }
        $r = Invoke-ExportClientLogs -OutputRootOverride $tmpOut -DestDirOverride $tmpDest
        if ($r.Status -ne 'OK') { throw ('Status {0}' -f $r.Status) }
        [string] $n = [System.IO.Path]::GetFileName($r.ZipPath)
        if ($n -cnotmatch ('^' + [regex]::Escape($script:Smoke42Host) + '_\d{4}-\d{2}-\d{2}_\d{4}\.zip$')) { throw ('zip "{0}"' -f $n) }
    } finally {
        Remove-Item -LiteralPath $tmpOut  -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpDest -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Stamp' 'New-RawAuditReport: audit_<host-en-minusculas>_yyyy-MM-dd_HHmm.txt' {
    $ErrorActionPreference = 'Stop'
    if ($null -eq $script:_snapshotResult) { $script:_snapshotResult = Get-SystemSnapshot -Phase Pre }
    [PSCustomObject] $snap = $script:_snapshotResult.PSObject.Copy()
    $snap.ComputerName = 'PC_De-Prueba'
    [string] $name = ''
    $ra = $null
    try {
        $ra = New-RawAuditReport -Snapshot $snap
        if ($null -eq $ra -or [string]::IsNullOrEmpty([string] $ra.FilePath)) { throw 'New-RawAuditReport no devolvio FilePath' }
        $name = [System.IO.Path]::GetFileName([string] $ra.FilePath)
    } finally {
        if ($null -ne $ra -and $ra.FilePath -and (Test-Path -LiteralPath $ra.FilePath)) { Remove-Item -LiteralPath $ra.FilePath -Force -ErrorAction SilentlyContinue }
    }
    if ($name -cnotmatch '^audit_pc-de-prueba_\d{4}-\d{2}-\d{2}_\d{4}\.txt$') { throw ('audit "{0}"' -f $name) }
}

Test-SmokeFunction 'Stamp' 'Save-NamedProfile: la receta sin nombre se guarda como receta-yyyy-MM-dd_HHmmss' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmp = Join-Path $env:TEMP ('pctk-s42-np-' + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $realDir = ${function:Get-NamedProfileDir}
    try {
        function Get-NamedProfileDir { return $tmp }
        [string] $p = Save-NamedProfile -Profile ([PSCustomObject]@{ name = 'x' }) -Slug '!!!'
        [string] $bn = [System.IO.Path]::GetFileNameWithoutExtension($p)
        if ($bn -cnotmatch '^receta-\d{4}-\d{2}-\d{2}_\d{6}$') { throw ('slug "{0}"' -f $bn) }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'Stamp' 'handler [8] (Invoke-ClientReport): el HTML se llama reporte-cliente_yyyy-MM-dd_HHmm.html' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:S42Out = $null
    function Test-Path {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath, [string] $PathType)
        [string] $p = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
        if ($p -match '[\\/]output[\\/](snapshots|reports)$') { return $true }
        return (Microsoft.PowerShell.Management\Test-Path @PSBoundParameters)
    }
    function Compare-Snapshot { return $null }
    function Start-Process { param([Parameter(Position = 0)] [string] $FilePath) }
    function New-ClientReport {
        [CmdletBinding()] param([object] $PostSnapshot, [object] $Compare, [object] $Result, [string] $OutputPath, [switch] $OpenAfter)
        $script:S42Out = $OutputPath
        return [PSCustomObject]@{ Success = $true; FilePath = $OutputPath }
    }
    Invoke-ClientReport -MachineProfile ([PSCustomObject]@{ IsLaptop = $false; RamMB = 8192; Tier = 'Mid'; IsHome = $true }) | Out-Null
    if ([string]::IsNullOrEmpty($script:S42Out)) { throw 'el handler no llamo a New-ClientReport' }
    [string] $n = [System.IO.Path]::GetFileName($script:S42Out)
    if ($n -cnotmatch '^reporte-cliente_\d{4}-\d{2}-\d{2}_\d{4}\.html$') { throw ('html "{0}"' -f $n) }
}

Test-SmokeFunction 'Stamp' 'New-ResearchPrompt: prompt_<plantilla>_yyyy-MM-dd_HHmmss.md (con segundos: mismos params, otra pregunta)' {
    $ErrorActionPreference = 'Stop'
    $snap = [PSCustomObject]@{ CPU = [PSCustomObject]@{ Name = 'x' } }
    $r = New-ResearchPrompt -Template Optimization -Snapshot $snap -MachineProfile ([PSCustomObject]@{ })
    try {
        if ($null -eq $r -or -not $r.Success) { throw 'New-ResearchPrompt fallo' }
        [string] $n = [System.IO.Path]::GetFileName([string] $r.FilePath)
        if ($n -cnotmatch '^prompt_optimization_\d{4}-\d{2}-\d{2}_\d{6}\.md$') { throw ('prompt "{0}"' -f $n) }
    } finally {
        if ($null -ne $r -and $r.FilePath -and (Test-Path -LiteralPath $r.FilePath)) { Remove-Item -LiteralPath $r.FilePath -Force -ErrorAction SilentlyContinue }
    }
}

# ─── #42 productores en job: el sello viaja como argumento ────────────────────
Test-SmokeFunction 'Stamp' 'Start-TelemetryJob: calcula el sello afuera (con segundos) y lo pasa al job' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:S42Args = $null
    function Invoke-AsyncToolkitJob { param([scriptblock] $ScriptBlock, [string] $JobName, [object[]] $ArgumentList) $script:S42Args = @($ArgumentList); return 'job-falso' }
    $null = Start-TelemetryJob -Phase Pre
    if ($null -eq $script:S42Args -or @($script:S42Args).Count -lt 3) { throw ('ArgumentList sin el sello: {0}' -f (@($script:S42Args) -join ' | ')) }
    if ([string] @($script:S42Args)[2] -notmatch '^\d{4}-\d{2}-\d{2}_\d{6}$') { throw ('3er argumento no es el sello con segundos: "{0}"' -f @($script:S42Args)[2]) }
}

Test-SmokeFunction 'Stamp' 'Save-Snapshot en un job REAL (solo Telemetry.ps1, sin utils\): el archivo se llama <sello que viaja como argumento>_post.json' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $null = Get-Hd3JobSnapshotJson
    [string] $n = [string] $script:Hd3JobFileName
    if ($n -cne ($script:Hd3JobStamp + '_post.json')) { throw ('archivo "{0}", esperado "{1}_post.json"' -f $n, $script:Hd3JobStamp) }
    if ($script:Hd3JobStamp -notmatch '^\d{4}-\d{2}-\d{2}_\d{6}$') { throw ('sello "{0}"' -f $script:Hd3JobStamp) }
}

Test-SmokeFunction 'Stamp' 'Backup-Drivers en un job REAL (sin utils\): la carpeta lleva el sello que viaja como argumento' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $script:S42Block = $null
    function Invoke-AsyncToolkitJob { param([scriptblock] $ScriptBlock, [string] $JobName, [object[]] $ArgumentList) $script:S42Block = $ScriptBlock; return 'job-falso' }
    [string] $root = Join-Path $env:TEMP ('pctk-s42-drv-' + [guid]::NewGuid().ToString('N'))
    $null = Start-DriverBackupJob -OutputRoot $root
    if ($null -eq $script:S42Block) { throw 'Start-DriverBackupJob no armo el job' }
    [string] $text = $script:S42Block.ToString()
    # El sello viaja EMBEBIDO en la llamada (con segundos: dos backups seguidos no se mezclan).
    if ($text -notmatch "Backup-Drivers\s+-OutputRoot\s+'[^']*'\s+-Stamp\s+'\d{4}-\d{2}-\d{2}_\d{6}'") { throw ('el job no lleva -Stamp con el sello: ' + $text) }
    # Runspace fresco como Start-Job: ni Get-PctkStamp ni Get-WindowsDriver reales.
    $j = Start-Job -ScriptBlock {
        param([string] $Text)
        Set-StrictMode -Version Latest
        function Get-WindowsDriver { param([switch] $Online, [switch] $All) }
        & ([scriptblock]::Create($Text))
    } -ArgumentList @($text)
    try {
        if (-not (Wait-Job $j -Timeout 120)) { throw 'el job no termino' }
        $d = Receive-Job $j -ErrorAction Stop
    } finally { Remove-Job $j -Force -ErrorAction SilentlyContinue }
    try {
        if ($null -eq $d) { throw 'el job no devolvio resultado' }
        [string] $leaf = Split-Path -Leaf ([string] $d.Destination)
        if ($leaf -cnotmatch '^\d{4}-\d{2}-\d{2}_\d{6}$') { throw ('carpeta "{0}"' -f $leaf) }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# ─── #42 lectores: aceptan nombre VIEJO y NUEVO (puede haber un PRE de una visita
# vieja y un POST de hoy). Ninguno parsea la fecha del nombre: glob por sufijo +
# orden por LastWriteTime. Esto lo fija para que no se rompa.
function New-Smoke42SnapFixture {
    param([string] $Dir, [string] $Name, [string] $Computer, [datetime] $When)
    $obj = [ordered]@{
        Phase = 'x'; ComputerName = $Computer; Volumes = @(); Services = [ordered]@{ RunningCount = 10; BloatRunning = @() }
        StartupCount = 5; MultipleAvProblem = $false; UptimeHours = 5.0; Battery = $null; Timestamp = '2026-10-19 10:00:00'
    }
    [string] $p = Join-Path $Dir $Name
    ($obj | ConvertTo-Json -Depth 5) | Out-File -FilePath $p -Encoding UTF8
    (Get-Item -LiteralPath $p).LastWriteTime = $When
}

Test-SmokeFunction 'Stamp' 'Compare-Snapshot lee PRE/POST con nombre viejo (yyyy-MM-dd_HHmmss) y nuevo mezclados: gana el mas reciente por fecha del archivo' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmp = Join-Path $env:TEMP ('pctk-s42-cmp-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $snap = Join-Path $tmp 'output\snapshots'
    New-Item -ItemType Directory -Path $snap -Force | Out-Null
    $prevMod = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $tmp 'modules\Telemetry.ps1'
        # Viejo mas nuevo en fecha que el nuevo: tiene que ganar el de MTIME, no el que "se ve" mas nuevo por nombre.
        New-Smoke42SnapFixture -Dir $snap -Name '2026-10-01_090000_pre.json'  -Computer 'A' -When ([datetime]'2026-10-01 09:00')
        New-Smoke42SnapFixture -Dir $snap -Name '2026-10-19_1000_pre.json'    -Computer 'A' -When ([datetime]'2026-10-19 10:00')
        New-Smoke42SnapFixture -Dir $snap -Name '2026-10-19_1030_post.json'   -Computer 'A' -When ([datetime]'2026-10-19 10:30')
        New-Smoke42SnapFixture -Dir $snap -Name '2026-10-02_110000_post.json' -Computer 'A' -When ([datetime]'2026-10-02 11:00')
        $r = Compare-Snapshot
        if ([string] $r.PreFile  -ne '2026-10-19_1000_pre.json')  { throw ('PRE elegido: {0}'  -f $r.PreFile) }
        if ([string] $r.PostFile -ne '2026-10-19_1030_post.json') { throw ('POST elegido: {0}' -f $r.PostFile) }
        # Y al reves: el viejo es el mas reciente.
        (Get-Item -LiteralPath (Join-Path $snap '2026-10-01_090000_pre.json')).LastWriteTime = [datetime]'2026-10-20 08:00'
        (Get-Item -LiteralPath (Join-Path $snap '2026-10-02_110000_post.json')).LastWriteTime = [datetime]'2026-10-20 09:00'
        $r2 = Compare-Snapshot
        if ([string] $r2.PreFile  -ne '2026-10-01_090000_pre.json')  { throw ('PRE (viejo ganador): {0}'  -f $r2.PreFile) }
        if ([string] $r2.PostFile -ne '2026-10-02_110000_post.json') { throw ('POST (viejo ganador): {0}' -f $r2.PostFile) }
    } finally {
        $script:TelemetryModulePath = $prevMod
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Stamp' 'handler [8] lee el POST con nombre viejo y con nombre nuevo (el mas reciente gana; sin POST cae al PRE)' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $tmp = Join-Path $env:TEMP ('pctk-s42-h8-' + [System.Guid]::NewGuid().ToString('N'))
    [string] $snapDir = Join-Path $tmp 'snapshots'
    New-Item -ItemType Directory -Path $snapDir -Force | Out-Null
    $script:S42Seen = $null
    function Test-Path {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath, [string] $PathType)
        [string] $p = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
        if ($p -match '[\\/]output[\\/](snapshots|reports)$') { return $true }
        return (Microsoft.PowerShell.Management\Test-Path @PSBoundParameters)
    }
    function Get-ChildItem {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $Filter, [switch] $File)
        if ($Path -match '[\\/]output[\\/]snapshots$') { $PSBoundParameters['Path'] = $snapDir }
        Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
    }
    function Compare-Snapshot { return $null }
    function Start-Process { param([Parameter(Position = 0)] [string] $FilePath) }
    function New-ClientReport {
        [CmdletBinding()] param([object] $PostSnapshot, [object] $Compare, [object] $Result, [string] $OutputPath, [switch] $OpenAfter)
        $script:S42Seen = [string] $PostSnapshot.ComputerName
        return [PSCustomObject]@{ Success = $true; FilePath = $OutputPath }
    }
    try {
        $mp = [PSCustomObject]@{ IsLaptop = $false; RamMB = 8192; Tier = 'Mid'; IsHome = $true }
        # POST viejo (nombre viejo, mas viejo) vs POST nuevo (nombre nuevo, mas reciente)
        New-Smoke42SnapFixture -Dir $snapDir -Name '2026-10-01_090000_post.json' -Computer 'POST-VIEJO' -When ([datetime]'2026-10-01 09:00')
        New-Smoke42SnapFixture -Dir $snapDir -Name '2026-10-19_1030_post.json'   -Computer 'POST-NUEVO' -When ([datetime]'2026-10-19 10:30')
        Invoke-ClientReport -MachineProfile $mp | Out-Null
        if ($script:S42Seen -ne 'POST-NUEVO') { throw ('leyo "{0}", esperaba POST-NUEVO' -f $script:S42Seen) }
        (Microsoft.PowerShell.Management\Get-Item -LiteralPath (Join-Path $snapDir '2026-10-01_090000_post.json')).LastWriteTime = [datetime]'2026-10-20 08:00'
        Invoke-ClientReport -MachineProfile $mp | Out-Null
        if ($script:S42Seen -ne 'POST-VIEJO') { throw ('leyo "{0}", esperaba POST-VIEJO (el mas reciente)' -f $script:S42Seen) }
        # Sin POST: cae al PRE, tambien con nombre viejo y nuevo
        Microsoft.PowerShell.Management\Remove-Item -Path (Join-Path $snapDir '*_post.json') -Force
        New-Smoke42SnapFixture -Dir $snapDir -Name '2026-10-01_090000_pre.json' -Computer 'PRE-VIEJO' -When ([datetime]'2026-10-01 09:00')
        New-Smoke42SnapFixture -Dir $snapDir -Name '2026-10-19_1000_pre.json'   -Computer 'PRE-NUEVO' -When ([datetime]'2026-10-19 10:00')
        Invoke-ClientReport -MachineProfile $mp | Out-Null
        if ($script:S42Seen -ne 'PRE-NUEVO') { throw ('sin POST leyo "{0}", esperaba PRE-NUEVO' -f $script:S42Seen) }
    } finally { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ─── #160 T0: el antes y el despues son del mismo service ────────────────────
# Una visita con PRE y sin POST no puede mostrar, guardar ni subir datos del POST
# de una visita vieja (desde #161 la PC conserva el historial). Todo por los
# HANDLERS ([5], [8], [L]) con Compare-Snapshot REAL sobre una raiz temporal.
function New-T0Root {
    [string] $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pctk-t0-' + [guid]::NewGuid().ToString('N'))
    foreach ($d in @('output\snapshots', 'output\state', 'output\audit', 'modules', 'zip')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $root $d) -Force
    }
    Set-Content -LiteralPath (Join-Path $root 'output\audit\a.jsonl') -Value '{"Action":"x"}' -Encoding UTF8
    return $root
}
# $Stamp '' = snapshot sin la propiedad Timestamp. $Write = LastWriteTime del archivo.
function Add-T0Snap {
    param([string] $Root, [string] $Name, [string] $Cpu, [string] $Stamp, [datetime] $Write)
    $obj = [ordered]@{
        ComputerName = 'PC-T0'; CPU = [ordered]@{ Name = $Cpu; Cores = 8; Threads = 16 }; RamTotalGb = 16.0
        Disks = @(); Volumes = @(); Services = [ordered]@{ RunningCount = 10; BloatRunning = @() }
        StartupCount = 5; MultipleAvProblem = $false; UptimeHours = 5.0; Battery = $null
    }
    if ($Stamp -ne '') { $obj['Timestamp'] = $Stamp }
    [string] $p = Join-Path $Root ('output\snapshots\' + $Name)
    ($obj | ConvertTo-Json -Depth 5) | Out-File -LiteralPath $p -Encoding UTF8
    (Microsoft.PowerShell.Management\Get-Item -LiteralPath $p).LastWriteTime = $Write
}
# Visita vieja completa (PRE+POST) y hoy solo PRE.
function Add-T0StaleHistory {
    param([string] $Root)
    Add-T0Snap -Root $Root -Name '2026-06-01_090000_pre.json'  -Cpu 'CPU-PRE-VIEJO'  -Stamp '2026-06-01 09:00:00' -Write ([datetime]'2026-06-01 09:00')
    Add-T0Snap -Root $Root -Name '2026-06-01_110000_post.json' -Cpu 'CPU-POST-VIEJO' -Stamp '2026-06-01 11:00:00' -Write ([datetime]'2026-06-01 11:00')
    Add-T0Snap -Root $Root -Name '2026-12-30_090000_pre.json'  -Cpu 'CPU-PRE-HOY'    -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
}
# Handler del [5].
function Invoke-T0Compare {
    param([string] $Root)
    $script:T0Shown = @()
    $script:T0Audit = @()
    $script:T0Warn = @()
    function Show-SnapshotComparison { param($Diff) $script:T0Shown += $Diff }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:T0Audit += ('{0}|{1}|{2}' -f $Action, $Status, $Summary) }
    function Write-PctkWarn { $script:T0Warn += ($args -join ' ') }
    $old = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $Root 'modules\Telemetry.ps1'
        Invoke-DiagnosticCompare -MachineProfile ([PSCustomObject]@{ IsLaptop = $false }) | Out-Null
    } finally { $script:TelemetryModulePath = $old }
    [string] $last = [string] ($script:T0Audit | Select-Object -Last 1)
    return [PSCustomObject]@{ Ok = ($last -match '^Snapshot\.Compare\|Success\|'); Audit = $last; Shown = @($script:T0Shown); Warn = ($script:T0Warn -join "`n") }
}
# Handler del [8] con New-ClientReport REAL; output\ del repo redirigido al temp.
function Invoke-T0ClientReport {
    param([string] $Root)
    [string] $snapDir = Join-Path $Root 'output\snapshots'
    [string] $htmlOut = Join-Path $Root 'reporte-cliente.html'
    $script:T0Hint = @()
    $realRender = ${function:New-ClientReport}
    function Test-Path {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $LiteralPath, [string] $PathType)
        [string] $p = if ($PSBoundParameters.ContainsKey('LiteralPath')) { $LiteralPath } else { $Path }
        if ($p -match '[\\/]output[\\/](snapshots|reports)$') { return $true }
        return (Microsoft.PowerShell.Management\Test-Path @PSBoundParameters)
    }
    function Get-ChildItem {
        [CmdletBinding()] param([Parameter(Position = 0)] [string] $Path, [string] $Filter, [switch] $File)
        if ($Path -match '[\\/]output[\\/]snapshots$') { $PSBoundParameters['Path'] = $snapDir }
        Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
    }
    function Start-Process { param([Parameter(Position = 0)] [string] $FilePath) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    function Write-PctkHint { $script:T0Hint += ($args -join ' ') }
    function New-ClientReport {
        [CmdletBinding()] param([object] $PostSnapshot, [object] $Compare, [object] $Result, [string] $OutputPath, [switch] $OpenAfter)
        $PSBoundParameters['OutputPath'] = $htmlOut
        & $realRender @PSBoundParameters
    }
    $old = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $Root 'modules\Telemetry.ps1'
        Invoke-ClientReport -MachineProfile ([PSCustomObject]@{ IsLaptop = $false; RamMB = 8192; Tier = 'Mid'; IsHome = $true }) | Out-Null
    } finally { $script:TelemetryModulePath = $old }
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $htmlOut)) { throw 'el handler [8] no genero el HTML' }
    return [PSCustomObject]@{ Html = (Get-Content -LiteralPath $htmlOut -Raw -Encoding UTF8); Hint = ($script:T0Hint -join "`n") }
}
# Handler del [L]. Devuelve las entradas del ZIP, el score del meta y si quedo compare.json en state.
function Invoke-T0Close {
    param([string] $Root)
    function Start-TelemetryJob { param([string] $Phase) return $null }
    function Invoke-JobWithProgress { param([object[]] $Jobs, [string] $Activity, [int] $TimeoutSeconds) return @() }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) }
    $old = $script:TelemetryModulePath
    try {
        $script:TelemetryModulePath = Join-Path $Root 'modules\Telemetry.ps1'
        $r = Invoke-CloseService -OutputRootOverride (Join-Path $Root 'output') -DestDirOverride (Join-Path $Root 'zip') `
                                 -TimestampOverride '2026-12-30_1200' -AnyDeskConfPaths @((Join-Path $Root 'no-hay.conf'))
    } finally { $script:TelemetryModulePath = $old }
    if ($r.Status -ne 'OK') { throw ('[L] Status={0}' -f $r.Status) }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [string[]] $names = @()
    [string] $meta = ''
    $za = [System.IO.Compression.ZipFile]::OpenRead($r.ZipPath)
    try {
        $names = @($za.Entries | ForEach-Object { $_.FullName })
        foreach ($e in $za.Entries) {
            if ($e.FullName -ne 'bundle-meta.json') { continue }
            $sr = New-Object System.IO.StreamReader($e.Open())
            try { $meta = $sr.ReadToEnd() } finally { $sr.Dispose() }
        }
    } finally { $za.Dispose() }
    return [PSCustomObject]@{
        Names = $names
        Score = [string] ($meta | ConvertFrom-Json).compare_score
        Left  = (Test-Path -LiteralPath (Join-Path $Root 'output\state\compare.json'))
    }
}
function Invoke-T0 {
    param([scriptblock] $Body)
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = New-T0Root
    try { & $Body $root } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-SmokeFunction 'ParPrePost' 'T0 (a) handler [8]: POST de una visita vieja + PRE de hoy -> sin antes/despues y ficha del PRE de hoy' {
    Invoke-T0 { param($root)
        Add-T0StaleHistory -Root $root
        $r = Invoke-T0ClientReport -Root $root
        if ($r.Html -notmatch 'Comparacion PRE/POST no disponible') { throw 'el panel antes/despues comparo contra un POST viejo' }
        if ($r.Html -notmatch 'CPU-PRE-HOY') { throw 'la ficha no sale del PRE de hoy' }
        if ($r.Html -match 'CPU-POST-VIEJO') { throw 'la ficha trae datos del POST viejo' }
        if ($r.Hint -notmatch 'la ficha del equipo sale del PRE') { throw ('falta el aviso de ficha desde PRE: ' + $r.Hint) }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 (b) handler [5]: POST de una visita vieja + PRE de hoy -> aviso con fecha y opcion [4], sin diff, audit Failed' {
    Invoke-T0 { param($root)
        Add-T0StaleHistory -Root $root
        $r = Invoke-T0Compare -Root $root
        if ($r.Shown.Count -ne 0) { throw 'mostro un diff contra un POST viejo' }
        if ($r.Audit -notmatch '^Snapshot\.Compare\|Failed\|') { throw ('audit: ' + $r.Audit) }
        foreach ($want in @('service anterior', '2026-06-01 11:00:00', '[4]')) {
            if (-not $r.Warn.Contains($want)) { throw ("el aviso no dice '$want': " + $r.Warn) }
        }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 (c) handler [L]: POST viejo + PRE de hoy -> score N/A, sin compare.json viejo en state ni en el ZIP' {
    Invoke-T0 { param($root)
        Add-T0StaleHistory -Root $root
        Set-Content -LiteralPath (Join-Path $root 'output\state\compare.json') -Value '{"Score":5,"ScoreMax":6}' -Encoding UTF8
        $r = Invoke-T0Close -Root $root
        if ($r.Score -ne 'N/A') { throw ('compare_score={0}' -f $r.Score) }
        if (@($r.Names | Where-Object { $_ -match 'compare\.json$' }).Count -ne 0) { throw 'el ZIP lleva compare.json sin par valido' }
        if ($r.Left) { throw 'quedo en state el compare.json de la visita anterior' }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 (d) handler [5]: Timestamp manda sobre LastWriteTime (carpeta copiada); sin o ilegible -> LastWriteTime; mismo segundo vale' {
    Invoke-T0 { param($root)
        $cases = @(
            @{ N = 'Timestamp viejo, archivo nuevo';  Pre = '2026-12-30 09:00:00'; PreW = '2026-12-30 09:00'; Post = '2026-06-01 11:00:00'; PostW = '2026-12-30 10:00'; Ok = $false }
            @{ N = 'Timestamp nuevo, archivo viejo';  Pre = '2026-12-30 09:00:00'; PreW = '2026-12-30 10:00'; Post = '2026-12-30 11:00:00'; PostW = '2026-12-30 08:00'; Ok = $true }
            @{ N = 'sin Timestamp, POST mas viejo';   Pre = '';                    PreW = '2026-12-30 09:00'; Post = '2026-12-30 11:00:00'; PostW = '2026-06-01 11:00'; Ok = $false }
            @{ N = 'sin Timestamp, POST mas nuevo';   Pre = '2026-12-30 09:00:00'; PreW = '2026-12-30 09:00'; Post = '';                    PostW = '2026-12-30 11:00'; Ok = $true }
            @{ N = 'Timestamp ilegible, POST viejo';  Pre = '2026-12-30 09:00:00'; PreW = '2026-12-30 09:00'; Post = '30/12/2026 11:00';    PostW = '2026-06-01 11:00'; Ok = $false }
            @{ N = 'mismo segundo';                   Pre = '2026-12-30 09:00:00'; PreW = '2026-12-30 09:00'; Post = '2026-12-30 09:00:00'; PostW = '2026-12-30 08:00'; Ok = $true }
        )
        foreach ($c in $cases) {
            Add-T0Snap -Root $root -Name 'x_pre.json'  -Cpu 'A' -Stamp $c.Pre  -Write ([datetime]$c.PreW)
            Add-T0Snap -Root $root -Name 'x_post.json' -Cpu 'B' -Stamp $c.Post -Write ([datetime]$c.PostW)
            $r = Invoke-T0Compare -Root $root
            if ($r.Ok -ne $c.Ok) { throw ('{0}: Ok={1}, esperado {2} ({3})' -f $c.N, $r.Ok, $c.Ok, $r.Audit) }
        }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 handler [8]: la ficha sale del mas nuevo por Timestamp, no por LastWriteTime' {
    Invoke-T0 { param($root)
        Add-T0Snap -Root $root -Name 'x_pre.json'  -Cpu 'CPU-PRE-HOY'    -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
        Add-T0Snap -Root $root -Name 'x_post.json' -Cpu 'CPU-POST-VIEJO' -Stamp '2026-06-01 11:00:00' -Write ([datetime]'2026-12-30 10:00')
        $r = Invoke-T0ClientReport -Root $root
        if ($r.Html -notmatch 'CPU-PRE-HOY' -or $r.Html -match 'CPU-POST-VIEJO') { throw 'la ficha siguio la fecha del archivo y no el Timestamp' }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 PRE y POST de hoy sobre historial viejo -> compara los de hoy (handlers [5], [8], [L])' {
    Invoke-T0 { param($root)
        Add-T0StaleHistory -Root $root
        Add-T0Snap -Root $root -Name '2026-12-30_110000_post.json' -Cpu 'CPU-POST-HOY' -Stamp '2026-12-30 11:00:00' -Write ([datetime]'2026-12-30 11:00')
        $r = Invoke-T0Compare -Root $root
        if (-not $r.Ok -or $r.Shown.Count -ne 1) { throw ('el [5] no comparo: ' + $r.Audit) }
        if ($r.Shown[0].PreFile -ne '2026-12-30_090000_pre.json' -or $r.Shown[0].PostFile -ne '2026-12-30_110000_post.json') {
            throw ('par equivocado: {0} / {1}' -f $r.Shown[0].PreFile, $r.Shown[0].PostFile)
        }
        $h = Invoke-T0ClientReport -Root $root
        if ($h.Html -match 'Comparacion PRE/POST no disponible') { throw 'el [8] no muestra el antes/despues de hoy' }
        if ($h.Html -notmatch 'CPU-POST-HOY') { throw 'la ficha no sale del POST de hoy' }
        $z = Invoke-T0Close -Root $root
        if ($z.Score -notmatch '^\d/6$') { throw ('compare_score={0}' -f $z.Score) }
        if (@($z.Names | Where-Object { $_ -match 'compare\.json$' }).Count -ne 1 -or -not $z.Left) { throw 'falta compare.json con par valido' }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 solo PRE, solo POST y carpeta vacia -> como hoy' {
    Invoke-T0 { param($root)
        $r = Invoke-T0Compare -Root $root
        if ($r.Ok -or $r.Warn -notmatch 'No se encontro snapshot PRE.*\[3\]') { throw ('vacia: ' + $r.Warn) }
        $h = Invoke-T0ClientReport -Root $root
        if ($h.Html -notmatch 'Informacion del equipo no disponible') { throw 'vacia: el [8] invento una ficha' }

        Add-T0Snap -Root $root -Name 'x_pre.json' -Cpu 'CPU-SOLO-PRE' -Stamp '2026-12-30 09:00:00' -Write ([datetime]'2026-12-30 09:00')
        $r = Invoke-T0Compare -Root $root
        if ($r.Ok -or $r.Warn -notmatch 'No se encontro snapshot POST.*\[4\]') { throw ('solo PRE: ' + $r.Warn) }
        $h = Invoke-T0ClientReport -Root $root
        if ($h.Html -notmatch 'CPU-SOLO-PRE' -or $h.Hint -notmatch 'Sin snapshot POST') { throw 'solo PRE: ficha o aviso' }

        Remove-Item -LiteralPath (Join-Path $root 'output\snapshots\x_pre.json') -Force
        Add-T0Snap -Root $root -Name 'x_post.json' -Cpu 'CPU-SOLO-POST' -Stamp '2026-12-30 11:00:00' -Write ([datetime]'2026-12-30 11:00')
        $r = Invoke-T0Compare -Root $root
        if ($r.Ok -or $r.Warn -notmatch 'No se encontro snapshot PRE') { throw ('solo POST: ' + $r.Warn) }
        $h = Invoke-T0ClientReport -Root $root
        if ($h.Html -notmatch 'CPU-SOLO-POST' -or $h.Hint -match 'sale del PRE') { throw 'solo POST: ficha o aviso' }
    }
}
Test-SmokeFunction 'ParPrePost' 'T0 rutas explicitas -> Compare-Snapshot no valida fechas' {
    Invoke-T0 { param($root)
        Add-T0StaleHistory -Root $root
        [string] $s = Join-Path $root 'output\snapshots'
        $d = Compare-Snapshot -PrePath (Join-Path $s '2026-12-30_090000_pre.json') -PostPath (Join-Path $s '2026-06-01_110000_post.json')
        if ($d.PostFile -ne '2026-06-01_110000_post.json') { throw ('PostFile={0}' -f $d.PostFile) }
    }
}

Test-SmokeFunction 'Stamp' 'MedicionFps Get-FpsBatches: lotes con dir viejo (yyyyMMdd-HHmmss_) y nuevo (yyyy-MM-dd_HHmm_) conviven, ordenados por CreatedAt del JSON' {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [string] $root = Join-Path $env:TEMP ('pctk-s42-fps-' + [System.Guid]::NewGuid().ToString('N'))
    try {
        $base = Join-Path $root 'medicion-fps'
        foreach ($x in @(@('20261001-090000_base', '2026-10-01T09:00:00'), @('2026-10-19_1000_reflex', '2026-10-19T10:00:00'))) {
            $dd = Join-Path $base $x[0]
            New-Item -ItemType Directory -Path $dd -Force | Out-Null
            ([ordered]@{ CreatedAt = $x[1]; Label = 'l' } | ConvertTo-Json) | Out-File -FilePath (Join-Path $dd 'lote.json') -Encoding UTF8
        }
        [object[]] $b = @(Get-FpsBatches -OutputRootOverride $root)
        if ($b.Count -ne 2) { throw ('lotes: {0}' -f $b.Count) }
        if ([string] $b[0].DirName -ne '20261001-090000_base' -or [string] $b[1].DirName -ne '2026-10-19_1000_reflex') { throw ('orden: {0} / {1}' -f $b[0].DirName, $b[1].DirName) }
    } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# ─── #158: bugs re-verificados por el mapa de codigo (2026-12-08) ─────────────
# Cada test corre el HANDLER que dispara el bug, con lo que muta o lee el sistema
# sombreado y Read-Host contestando desde una cola.

# (a) [A][19][Q] quitaba las exclusiones de Defender sin preguntar y decia OK sin
# mirar el resultado. Remove-WslDefenderExclusions va sombreada: cuenta llamadas.
function Invoke-Bug158DefenderQ {
    param([string[]] $Answers, [PSCustomObject] $RemoveResult)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:B158Answers = [System.Collections.Generic.Queue[string]]::new()
    foreach ($a in $Answers) { $script:B158Answers.Enqueue($a) }
    $script:B158Removes = 0
    $script:B158Remove  = $RemoveResult
    $script:B158Audit   = [System.Collections.Generic.List[string]]::new()
    $script:B158Out     = [System.Collections.Generic.List[string]]::new()
    function Read-Host { param([object] $Prompt) if ($script:B158Answers.Count -eq 0) { throw ('Read-Host de mas: {0}' -f $Prompt) }; return $script:B158Answers.Dequeue() }
    function Remove-WslDefenderExclusions { param([switch] $IncludeSteam, [string] $SteamPath) $script:B158Removes++; return $script:B158Remove }
    function Add-WslDefenderExclusions { throw 'no debia agregar exclusiones' }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:B158Audit.Add(('{0}|{1}' -f $Action, $Status)) }
    function Write-PctkOk   { param([AllowEmptyString()][string] $Text) $script:B158Out.Add(('ok:{0}' -f $Text)) }
    function Write-PctkHint { param([AllowEmptyString()][string] $Text) $script:B158Out.Add(('hint:{0}' -f $Text)) }
    function Write-PctkWarn { param([AllowEmptyString()][string] $Text) $script:B158Out.Add(('warn:{0}' -f $Text)) }
    Invoke-ActionDefenderScan -MachineProfile ([PSCustomObject]@{}) *>&1 | Out-Null
    return [PSCustomObject]@{ Removes = $script:B158Removes; Audit = @($script:B158Audit); Text = ($script:B158Out -join "`n"); Left = $script:B158Answers.Count }
}
[PSCustomObject] $script:B158RemoveOk = [PSCustomObject]@{ Success = $true; Skipped = $false; Applied = @('Path removido: C:\x'); Errors = @(); Reason = 'Exclusiones de Defender removidas (best-effort).' }

Test-SmokeFunction 'Bugs158' '#158a [A][19][Q]: contestar N o Enter NO toca Defender y audita Cancelled' {
    foreach ($ans in @('n', '')) {
        $r = Invoke-Bug158DefenderQ -Answers @('Q', $ans) -RemoveResult $script:B158RemoveOk
        if ($r.Removes -ne 0) { throw ('con "{0}" quito las exclusiones igual ({1} llamadas)' -f $ans, $r.Removes) }
        if ($r.Left -ne 0) { throw ('con "{0}" no pregunto confirmacion (quedaron {1} respuestas)' -f $ans, $r.Left) }
        if ($r.Audit -notcontains 'Defender.Exclusions.Undo|Cancelled') { throw ('audit con "{0}": {1}' -f $ans, ($r.Audit -join ' / ')) }
        if ($r.Text -match 'ok:') { throw ('con "{0}" dijo OK sin hacer nada: {1}' -f $ans, $r.Text) }
    }
}
Test-SmokeFunction 'Bugs158' '#158a [A][19][Q]: contestar S quita una vez; Defender ausente (Skipped) no dice OK' {
    $r = Invoke-Bug158DefenderQ -Answers @('Q', 's') -RemoveResult $script:B158RemoveOk
    if ($r.Removes -ne 1) { throw ('con "s" esperaba 1 llamada, hubo {0}' -f $r.Removes) }
    if ($r.Audit -notcontains 'Defender.Exclusions.Undo|Success') { throw ('audit: {0}' -f ($r.Audit -join ' / ')) }
    $sk = [PSCustomObject]@{ Success = $true; Skipped = $true; Reason = 'Defender no disponible. Nada que remover.'; Applied = @(); Errors = @() }
    $r2 = Invoke-Bug158DefenderQ -Answers @('Q', 's') -RemoveResult $sk
    if ($r2.Text -match 'ok:') { throw ('Skipped y dijo OK: {0}' -f $r2.Text) }
    if ($r2.Text -notmatch 'Defender no disponible') { throw ('Skipped sin el motivo: {0}' -f $r2.Text) }
    if ($r2.Audit -notcontains 'Defender.Exclusions.Undo|Info') { throw ('audit Skipped: {0}' -f ($r2.Audit -join ' / ')) }
}

# (b) DiskHealth: una prediccion de falla SMART marcaba CRIT a TODOS los discos.
# Handler [7] (Invoke-DiagnosticDiskHealth) con 2 discos sanos y la prediccion en
# el disco 1. La instancia WMI es el PNPDeviceID de Win32_DiskDrive + '_0' (con
# otra capitalizacion, como en HW real) y Win32_DiskDrive.Index = PhysicalDisk.DeviceId.
# Invoke-WithTimeout corre en el proceso: el real abre un runspace sin las sombras.
function Invoke-Bug158DiskHealth {
    param([string] $FailInstance)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:B158FailInstance = $FailInstance
    $script:B158DiskData = $null
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) if ($Status -eq 'Success') { $script:B158DiskData = $Details } elseif ($Status -ne 'Started') { throw ('audit {0}: {1}' -f $Status, $Summary) } }
    function Test-IsVirtualMachine { [PSCustomObject]@{ IsVirtual = $false } }
    function Invoke-WithTimeout {
        param([scriptblock] $ScriptBlock, [int] $TimeoutSeconds, [object] $Default = $null, [object[]] $ArgumentList = @())
        [PSCustomObject]@{ Ok = $true; TimedOut = $false; Value = @(& $ScriptBlock @ArgumentList) }
    }
    function Get-PhysicalDisk {
        [CmdletBinding()] param()
        [PSCustomObject]@{ DeviceId = '0'; FriendlyName = 'Samsung SSD 870'; HealthStatus = 'Healthy'; MediaType = 'SSD'; Size = [uint64]500GB }
        [PSCustomObject]@{ DeviceId = '1'; FriendlyName = 'WDC WD10EZEX';    HealthStatus = 'Healthy'; MediaType = 'HDD'; Size = [uint64]1000GB }
    }
    function Get-StorageReliabilityCounter {
        [CmdletBinding()] param([Parameter(ValueFromPipeline)] $PhysicalDisk)
        process { [PSCustomObject]@{ Temperature = 35; Wear = 3; ReadErrorsTotal = 0; WriteErrorsTotal = 0 } }
    }
    function Get-CimInstance {
        [CmdletBinding()] param($Namespace, $ClassName, $Filter)
        if ($ClassName -eq 'MSStorageDriver_FailurePredictStatus') {
            return @(
                [PSCustomObject]@{ InstanceName = 'SCSI\Disk&Ven_Samsung&Prod_SSD_870\4&1a2b3c&0&000000_0'; PredictFailure = $false }
                [PSCustomObject]@{ InstanceName = $script:B158FailInstance; PredictFailure = $true }
            )
        }
        if ($ClassName -eq 'Win32_DiskDrive') {
            return @(
                [PSCustomObject]@{ Index = [uint32]0; PNPDeviceID = 'SCSI\DISK&VEN_SAMSUNG&PROD_SSD_870\4&1A2B3C&0&000000' }
                [PSCustomObject]@{ Index = [uint32]1; PNPDeviceID = 'SCSI\DISK&VEN_WDC&PROD_WD10EZEX\4&1A2B3C&0&010000' }
            )
        }
        throw ('Get-CimInstance inesperado: {0}' -f $ClassName)
    }
    Invoke-DiagnosticDiskHealth -MachineProfile ([PSCustomObject]@{}) *>&1 | Out-Null
    if ($null -eq $script:B158DiskData) { throw 'el handler no audito Success con los datos' }
    return $script:B158DiskData
}

Test-SmokeFunction 'Bugs158' '#158b handler [7]: la prediccion de falla marca CRIT SOLO al disco que la tiene' {
    $d = Invoke-Bug158DiskHealth -FailInstance 'SCSI\Disk&Ven_WDC&Prod_WD10EZEX\4&1a2b3c&0&010000_0'
    [object[]] $disks = @($d.Disks)
    if ($disks.Count -ne 2) { throw ('esperaba 2 discos, hay {0}' -f $disks.Count) }
    [string] $a0 = $disks[0].Alert; [string] $a1 = $disks[1].Alert
    if ($a1 -ne 'CRIT') { throw ('el disco que predice falla quedo {0}, no CRIT' -f $a1) }
    if ($a0 -ne 'OK') { throw ('el disco sano quedo {0} por la prediccion del otro' -f $a0) }
    if ([int] $d.AlertCount -ne 1) { throw ('AlertCount {0}, esperaba 1' -f $d.AlertCount) }
}
Test-SmokeFunction 'Bugs158' '#158b handler [7]: prediccion que no se puede atribuir a un disco -> CRIT a todos (nunca esconderla)' {
    $d = Invoke-Bug158DiskHealth -FailInstance 'IDE\DiskRaroSinMatch\5&999&0&0_0'
    [object[]] $disks = @($d.Disks)
    foreach ($x in $disks) { if ([string] $x.Alert -ne 'CRIT') { throw ('{0} quedo {1}: una prediccion sin dueno no puede bajar a OK' -f $x.Name, $x.Alert) } }
}

# (c) [A][7] backup de drivers informaba cuantos habia en la lista filtrada, no
# cuantos exporto. Handler completo: el bloque del job corre en un job REAL (como
# Start-Job en produccion) con DISM y pnputil sombreados. Fixture: 4 drivers OEM
# (1 de Microsoft no-Net, fuera del filtro) y Export-WindowsDriver -Online, que
# exporta TODOS los OEM, devuelve solo 2 (los que exporto de verdad).
Test-SmokeFunction 'Bugs158' '#158c handler [A][7]: informa lo que Export-WindowsDriver exporto, no el largo de la lista filtrada' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:B158Block = $null
    $script:B158Dest  = ''
    $script:B158Audit = [System.Collections.Generic.List[string]]::new()
    function Invoke-AsyncToolkitJob { param([scriptblock] $ScriptBlock, [string] $JobName, [object[]] $ArgumentList) $script:B158Block = $ScriptBlock; return 'job-falso' }
    function Invoke-JobWithProgress {
        param($Jobs, $Activity, $TimeoutSeconds)
        if ($null -eq $script:B158Block) { throw 'el handler no armo el job' }
        $j = Start-Job -ScriptBlock {
            param([string] $Text)
            Set-StrictMode -Version Latest
            function Get-WindowsDriver {
                [CmdletBinding()] param([switch] $Online, [switch] $All)
                [PSCustomObject]@{ Driver = 'oem1.inf'; ProviderName = 'NVIDIA';    ClassName = 'Display' }
                [PSCustomObject]@{ Driver = 'oem2.inf'; ProviderName = 'Realtek';   ClassName = 'Net' }
                [PSCustomObject]@{ Driver = 'oem3.inf'; ProviderName = 'Intel';     ClassName = 'System' }
                [PSCustomObject]@{ Driver = 'oem4.inf'; ProviderName = 'Microsoft'; ClassName = 'Printer' }
            }
            function Export-WindowsDriver {
                [CmdletBinding()] param([switch] $Online, [string] $Destination)
                [PSCustomObject]@{ Driver = 'oem1.inf'; OriginalFileName = 'nv_dispi.inf' }
                [PSCustomObject]@{ Driver = 'oem2.inf'; OriginalFileName = 'rt640x64.inf' }
            }
            function pnputil { throw 'no debia caer a pnputil: la exportacion masiva anduvo' }
            & ([scriptblock]::Create($Text))
        } -ArgumentList @($script:B158Block.ToString())
        try {
            if (-not (Wait-Job $j -Timeout 120)) { throw 'el job no termino' }
            $d = Receive-Job $j -ErrorAction Stop
        } finally { Remove-Job $j -Force -ErrorAction SilentlyContinue }
        if ($null -ne $d -and $d.PSObject.Properties['Destination']) { $script:B158Dest = [string] $d.Destination }
        return , @($d)
    }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:B158Audit.Add(('{0}|{1}|{2}' -f $Action, $Status, $Summary)) }
    try {
        Invoke-ActionDriverBackup -MachineProfile ([PSCustomObject]@{}) *>&1 | Out-Null
        [string[]] $au = @($script:B158Audit | Where-Object { $_ -like 'Drivers.Backup|Success|*' })
        if ($au.Count -ne 1) { throw ('audit: {0}' -f ($script:B158Audit -join ' / ')) }
        # 2 exportados de 4 OEM (Export-WindowsDriver -Online exporta todos los OEM, no solo los filtrados).
        if ($au[0] -ne 'Drivers.Backup|Success|2/4 drivers') { throw ('esperaba "2/4 drivers"; el handler informo: {0}' -f $au[0]) }
    } finally {
        if ($script:B158Dest -like '*driver_backup*') { Remove-Item -LiteralPath $script:B158Dest -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# (d) Editor de receta nombrada: "(actual: N/A)" en HVCI, HAGS y USB porque pedia
# propiedades que esas funciones no devuelven. Handler [2][1] (Invoke-NamedProfileNew)
# hasta el "Guardar?", que se contesta N (no escribe la receta). Los Get-*Status
# devuelven la FORMA REAL de cada funcion con valores fijos.
Test-SmokeFunction 'Bugs158' '#158d handler [2][1]: el editor muestra el estado actual de HVCI, HAGS, USB y Game Mode (no N/A)' {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $script:B158Work  = [System.Collections.Generic.List[string]]::new()
    $script:B158Audit = [System.Collections.Generic.List[string]]::new()
    function Read-Host { param([object] $Prompt) if ([string] $Prompt -like '*Confirmar*') { return 'n' }; return '' }
    function Write-PctkWork { param([AllowEmptyString()][string] $Text) $script:B158Work.Add($Text) }
    function Write-ActionAudit { param($Action, $Status, $Summary, $Details) $script:B158Audit.Add(('{0}|{1}' -f $Action, $Status)) }
    function Save-NamedProfile { throw 'no debia guardar: el Guardar? se contesto N' }
    function Get-InstalledGames { return @() }
    function Get-NamedProfilePreviewLines { param($Profile, $MachineProfile) return @('preview') }
    function Get-CoreIsolationStatus {
        [PSCustomObject]@{ VbsConfigured = $true; VbsRunning = $true; HvciConfigured = $true; HvciRunning = $true; HypervisorPresent = $true
                           HvciRegistryEnabled = 1; VbsRegistryEnabled = 1; SecurityServicesConfigured = @(2); SecurityServicesRunning = @(2) }
    }
    function Get-HagsStatus { [PSCustomObject]@{ Mode = 'Off'; RawValue = 1; RegistryPath = 'HKLM:\x'; RestartPending = $false } }
    function Get-UsbSelectiveSuspendStatus { [PSCustomObject]@{ AcValueIndex = 1; DcValueIndex = 1; RegistryGlobalDisabled = $null; IsHiddenInGui = $false; SubgroupGuid = 'g'; SettingGuid = 's' } }
    function Get-GameModeStatus { [PSCustomObject]@{ AutoGameModeEnabled = $true; AllowAutoGameMode = $true; EffectiveState = 'On'; RegistryPath = 'HKCU:\x' } }
    Invoke-NamedProfileNew -MachineProfile ([PSCustomObject]@{ Tier = 'Mid' }) *>&1 | Out-Null
    if ($script:B158Audit -notcontains 'Profile.Apply.Named|Cancelled') { throw ('no llego al Guardar? del handler: {0}' -f ($script:B158Audit -join ' / ')) }
    foreach ($want in @(@('HVCI', 'On'), @('HAGS', 'Off'), @('USB Selective Suspend', 'On'), @('Game Mode', 'On'))) {
        [string[]] $line = @($script:B158Work | Where-Object { $_ -like ('*{0}*(actual:*' -f $want[0]) })
        if ($line.Count -ne 1) { throw ('linea de {0}: {1} coincidencias' -f $want[0], $line.Count) }
        if ($line[0] -notmatch ('\(actual: {0}\)' -f [regex]::Escape($want[1]))) { throw ('{0}: esperaba "(actual: {1})"; got "{2}"' -f $want[0], $want[1], $line[0].Trim()) }
    }
}

# ─── #156: OOSU10 se verifica por firma Authenticode (Bootstrap-Tools.ps1) ────
# Corre el FLUJO real de Bootstrap-Tools.ps1 (copia en un dir temporal, manifest
# propio, descarga contra un HttpListener en loopback) con Get-AuthenticodeSignature
# shadoweado. No baja nada de internet ni ejecuta OOSU10.
function Invoke-Boot156 {
    param(
        [string] $Status = 'Valid', [string] $Cn = 'O&O Software GmbH',
        [string] $Sha256 = '', [string] $Signer = 'O&O Software GmbH',
        [string] $Validated = '99.0.0.0', [switch] $RequireHash
    )
    [string] $tmp = Join-Path $env:TEMP ('pctk-b156-' + [System.Guid]::NewGuid().ToString('N'))
    [void] (New-Item -ItemType Directory -Path (Join-Path $tmp 'tools') -Force)
    [string] $srcExe = Join-Path $env:SystemRoot 'System32\whoami.exe'
    [byte[]] $payload = [System.IO.File]::ReadAllBytes($srcExe)
    if ($Sha256 -eq 'CORRECTO') { $Sha256 = (Get-FileHash -LiteralPath $srcExe -Algorithm SHA256).Hash }
    $listener = $null; $ps = $null
    try {
        [int] $port = 0
        foreach ($try in 1..20) {
            $port = Get-Random -Minimum 20000 -Maximum 60000
            $listener = [System.Net.HttpListener]::new()
            $listener.Prefixes.Add(('http://127.0.0.1:{0}/' -f $port))
            try { $listener.Start(); break } catch { $listener.Close(); $listener = $null }
        }
        if ($null -eq $listener) { throw 'no pude abrir un HttpListener en loopback' }
        $ps = [powershell]::Create()
        [void] $ps.AddScript({
            param($l, $bytes)
            while ($l.IsListening) {
                try { $c = $l.GetContext() } catch { break }
                $c.Response.ContentLength64 = $bytes.Length
                $c.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $c.Response.Close()
            }
        }).AddArgument($listener).AddArgument($payload)
        [void] $ps.BeginInvoke()

        $entry = [ordered]@{
            name = 'fake156'; filename = 'FAKE156.exe'; launchExe = 'FAKE156.exe'
            url = ('http://127.0.0.1:{0}/FAKE156.exe' -f $port)
            updatePolicy = 'latest'; sha256 = $Sha256
        }
        if ($Signer) { $entry['signer'] = $Signer; $entry['validatedVersion'] = $Validated }
        [System.IO.File]::WriteAllText((Join-Path $tmp 'tools\manifest.json'),
            ([ordered]@{ tools = @($entry) } | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Copy-Item -LiteralPath (Join-Path $repoRoot 'Bootstrap-Tools.ps1') -Destination (Join-Path $tmp 'Bootstrap-Tools.ps1')

        $global:Sig156 = @{ Status = $Status; Cn = $Cn }
        function Get-AuthenticodeSignature {
            param([string] $FilePath, [string] $LiteralPath)
            $cert = $null
            if ($global:Sig156.Cn) {
                $cert = [PSCustomObject]@{}
                $cert | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value { param($type, $issuer) return $global:Sig156.Cn }
            }
            [PSCustomObject]@{ Status = $global:Sig156.Status; StatusMessage = ('shadow:' + $global:Sig156.Status); SignerCertificate = $cert }
        }
        [string] $bootPath = Join-Path $tmp 'Bootstrap-Tools.ps1'
        [object[]] $raw = @()
        if ($RequireHash) { $raw = @(& $bootPath -RequireHash *>&1) } else { $raw = @(& $bootPath *>&1) }
        [string[]] $lines = @($raw | ForEach-Object { [string] $_ })
        [string] $joined = $lines -join "`n"
        [PSCustomObject]@{
            Out    = $joined
            Exists = (Test-Path -LiteralPath (Join-Path $tmp 'tools\bin\FAKE156.exe'))
            Failed = ($joined -match '\b1 fallido')
        }
    } finally {
        if ($null -ne $listener) { try { $listener.Stop(); $listener.Close() } catch { } }
        if ($null -ne $ps) { $ps.Dispose() }
        Remove-Variable -Name Sig156 -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-SmokeFunction 'Firma156' '#156 Valid + CN esperado: pasa, avisa firma OK y el archivo queda' {
    $r = Invoke-Boot156
    if (-not $r.Exists) { throw ('el archivo no quedo: ' + $r.Out) }
    if ($r.Out -notmatch 'firma OK') { throw ('falta "firma OK": ' + $r.Out) }
    if ($r.Failed) { throw ('conto un fallido: ' + $r.Out) }
}
Test-SmokeFunction 'Firma156' '#156 Valid + OTRO CN: rechaza y el archivo no queda' {
    $r = Invoke-Boot156 -Cn 'Otro Editor SA'
    if ($r.Exists) { throw 'el archivo con CN ajeno quedo en bin' }
    if (-not $r.Failed) { throw ('no conto el fallido: ' + $r.Out) }
    if ($r.Out -notmatch 'Otro Editor SA') { throw ('el mensaje no dice el CN obtenido: ' + $r.Out) }
}
Test-SmokeFunction 'Firma156' '#156 NotSigned: rechaza y el archivo no queda' {
    $r = Invoke-Boot156 -Status 'NotSigned' -Cn ''
    if ($r.Exists) { throw 'un binario sin firma quedo en bin' }
    if (-not $r.Failed) { throw ('no conto el fallido: ' + $r.Out) }
    if ($r.Out -notmatch 'NotSigned') { throw ('el mensaje no dice el Status: ' + $r.Out) }
    # el Status se chequea aparte del CN: NotSigned con el CN esperado tambien se rechaza
    $r2 = Invoke-Boot156 -Status 'NotSigned'
    if ($r2.Exists) { throw 'NotSigned con CN esperado quedo en bin: el Status no se chequea por separado' }
}
Test-SmokeFunction 'Firma156' '#156 HashMismatch (firma rota con CN correcto): rechaza' {
    $r = Invoke-Boot156 -Status 'HashMismatch'
    if ($r.Exists) { throw 'un binario con HashMismatch quedo en bin' }
    if (-not $r.Failed) { throw ('no conto el fallido: ' + $r.Out) }
}
Test-SmokeFunction 'Firma156' '#156 FileVersion > validatedVersion: aviso amarillo, NO bloquea' {
    $r = Invoke-Boot156 -Validated '1.0.0.0'
    if (-not $r.Exists) { throw ('el aviso bloqueo la descarga: ' + $r.Out) }
    if ($r.Out -notmatch 'no se validaron contra la versi') { throw ('falta el aviso de version: ' + $r.Out) }
    $r2 = Invoke-Boot156 -Validated '99.0.0.0'
    if ($r2.Out -match 'no se validaron contra la versi') { throw ('aviso de version con FileVersion <= validada: ' + $r2.Out) }
}
Test-SmokeFunction 'Firma156' '#156 -RequireHash con signer verificado no lo rechaza; sin hash ni signer sigue rechazando' {
    $r = Invoke-Boot156 -RequireHash
    if (-not $r.Exists) { throw ('-RequireHash rechazo una entrada con firma verificada: ' + $r.Out) }
    $r2 = Invoke-Boot156 -RequireHash -Signer ''
    if ($r2.Exists) { throw '-RequireHash dejo pasar una entrada sin hash ni signer' }
}
Test-SmokeFunction 'Firma156' '#156 entrada con sha256: sigue el camino del hash (no consulta la firma)' {
    $r = Invoke-Boot156 -Sha256 'CORRECTO' -Status 'NotSigned' -Cn ''
    if (-not $r.Exists) { throw ('hash correcto rechazado por la firma: ' + $r.Out) }
    if ($r.Out -notmatch 'hash OK') { throw ('falta "hash OK": ' + $r.Out) }
    $r2 = Invoke-Boot156 -Sha256 ('0' * 64)
    if ($r2.Exists) { throw 'hash distinto: el archivo quedo' }
    if ($r2.Out -notmatch 'hash no coincide') { throw ('falta "hash no coincide": ' + $r2.Out) }
}
Test-SmokeFunction 'Firma156' '#156 manifest real: shutup10 trae signer y validatedVersion' {
    $m = Get-Content -LiteralPath (Join-Path $repoRoot 'tools\manifest.json') -Raw | ConvertFrom-Json
    $t = @($m.tools | Where-Object { $_.name -eq 'shutup10' })
    if ($t.Count -ne 1) { throw 'shutup10 no esta (o esta repetido) en el manifest' }
    if ($null -eq $t[0].PSObject.Properties['signer'] -or $t[0].signer -ne 'O&O Software GmbH') { throw 'shutup10 sin signer = "O&O Software GmbH"' }
    if ($null -eq $t[0].PSObject.Properties['validatedVersion'] -or $t[0].validatedVersion -ne '3.7.1143') { throw 'shutup10 sin validatedVersion = 3.7.1143' }
}

# ─── #98: lector de eventos del sistema (tests en tests/eventos.ps1) ──────────
. (Join-Path $PSScriptRoot 'eventos.ps1')

# ─── #161: actualizar no borra los datos del operador (tests/install-update.ps1) ─
# El archivo solo corre los 9 casos (~100 s); aca A, C, F, I y un k de cada dos en G.
Test-SmokeFunction 'InstallUpdate' '#161 instalador real: datos a salvo ante fallo o corte (A,C,F,G/2,I)' {
    $ErrorActionPreference = 'Continue'   # el stderr del hijo no es el veredicto
    $out = (& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'install-update.ps1') -Case 'A,C,F,G,I' -GStep 2 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw $out.Trim() }
}

# ─── Reporte ──────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '────────────────────────────────────────────────────────────────────'
Write-Host '  SMOKE TEST RESULTS'
Write-Host '────────────────────────────────────────────────────────────────────'

[int] $skipCount = @($results | Where-Object { $_.Status -eq 'SKIP' }).Count

# Guard: en headless TODO test corre. Un SKIP aca es un bug del mecanismo (una
# condicion de skip rota, o un test que se saltea solo) y vuelve rojo el smoke.
# No depende de la condicion de Test-SmokeFunction: cuenta lo que quedo registrado.
if ($script:SmokeHeadless -and $skipCount -gt 0) {
    $results.Add([PSCustomObject]@{
        Module     = 'SmokeHarness'
        Function   = 'corrida headless sin SKIP'
        Status     = 'FAIL'
        DurationMs = 0
        Error      = ('{0} test(s) en SKIP en una corrida headless: el mecanismo de skip esta roto' -f $skipCount)
    })
}

$results | Format-Table -AutoSize -Property Module, Function, Status, DurationMs

[int] $failCount = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
[int] $okCount   = @($results | Where-Object { $_.Status -eq 'OK' }).Count

# El resumen va a consola y, con -ResultPath, a archivo. SKIP se muestra SIEMPRE
# (tambien en 0): 'SKIP: 0' es la evidencia de que la corrida fue headless
# completa, y la linea tiene la misma forma en todo entorno (grepeable).
[string] $headlessCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/smoke.ps1 < /dev/null   (desde Bash)'
[System.Collections.Generic.List[string]] $summary = [System.Collections.Generic.List[string]]::new()
[void] $summary.Add(('  Entorno: {0} (stdin redirigido={1}, stdout redirigido={2}{3})' -f
    $(if ($script:SmokeHeadless) { 'headless' } else { 'consola interactiva' }),
    $script:SmokeInputRedirected, $script:SmokeOutputRedirected,
    $(if ($ForceInteractive) { ', simulada con -ForceInteractive' } else { '' })))
[void] $summary.Add(('  OK: {0}  FAIL: {1}  SKIP: {2}' -f $okCount, $failCount, $skipCount))
if ($skipCount -gt 0) {
    [void] $summary.Add('')
    if (-not $script:SmokeHeadless) {
        [void] $summary.Add(('  La corrida NO fue headless: {0} test(s) que asumen stdin/stdout redirigidos quedaron en SKIP.' -f $skipCount))
        [void] $summary.Add(('  Corrida canonica (todos corren): {0}' -f $headlessCmd))
    }
    [void] $summary.Add('  Salteados:')
    foreach ($s in @($results | Where-Object { $_.Status -eq 'SKIP' })) {
        [void] $summary.Add(('    [{0}::{1}] {2}' -f $s.Module, $s.Function, $s.Error))
    }
}
if ($failCount -gt 0) {
    [void] $summary.Add('')
    [void] $summary.Add('  Errores:')
    foreach ($f in @($results | Where-Object { $_.Status -eq 'FAIL' })) {
        [void] $summary.Add(('    [{0}::{1}] {2}' -f $f.Module, $f.Function, $f.Error))
    }
}

Write-Host ''
[string] $summaryColor = if ($failCount -gt 0) { 'Red' } elseif ($skipCount -gt 0) { 'Yellow' } else { 'Green' }
foreach ($line in $summary) { Write-Host $line -ForegroundColor $summaryColor }

if (-not [string]::IsNullOrWhiteSpace($ResultPath)) {
    try {
        [string[]] $fileLines = @(('PCTk smoke {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))) + @($summary)
        # .NET resuelve rutas relativas contra el cwd del PROCESO, no el de PS.
        [string] $resultFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
        [System.IO.File]::WriteAllLines($resultFull, $fileLines, (New-Object System.Text.UTF8Encoding($true)))
        Write-Host ('  Resumen escrito en {0}' -f $resultFull) -ForegroundColor DarkGray
    } catch {
        Write-Host ('  No se pudo escribir el resumen en {0}: {1}' -f $ResultPath, $_.Exception.Message) -ForegroundColor Red
        exit 1
    }
}

if ($failCount -gt 0) { exit 1 }

exit 0
