Set-StrictMode -Version Latest

# ─── Confirm-Action (preview + S/n prompt centralizado) ──────────────────────
function Confirm-Action {
    <#
    .SYNOPSIS
        Imprime un preview de lo que la accion va a hacer y pide confirmacion.
        Retorna $true si el operador confirma, $false si cancela.

        Default es 'S' — Enter sin escribir nada = confirmar. Para no-default
        pasar -DefaultYes:$false. El prompt usa [S/n] o [s/N] segun.

    .EXAMPLE
        if (-not (Confirm-Action -Title 'Aplicar perfil Balanced?' -Lines @(
            'Visuales: 9 toggles',
            'PowerPlan: Balanced (previo: Ultimate Performance)',
            'Tweaks: hibernacion off, SvcHost, shutdown timeout, Game DVR off'
        ))) { return }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $Title,
        [Parameter()] [string[]] $Lines = @(),
        [Parameter()] [bool] $DefaultYes = $true
    )

    Write-Host ''
    Write-PctkWork ('  {0}' -f $Title)
    foreach ($l in $Lines) {
        Write-PctkHint ('    - {0}' -f $l)
    }
    [string] $defaultLabel = if ($DefaultYes) { '[S/n]' } else { '[s/N]' }
    [string] $ans = (Read-Host ('  Confirmar? ' + $defaultLabel)).Trim().ToUpperInvariant()

    if ($DefaultYes) {
        return ([string]::IsNullOrEmpty($ans) -or $ans -eq 'S' -or $ans -eq 'SI' -or $ans -eq 'Y' -or $ans -eq 'YES')
    } else {
        return ($ans -eq 'S' -or $ans -eq 'SI' -or $ans -eq 'Y' -or $ans -eq 'YES')
    }
}

# ─── Write-ActionAudit (helper centralizado) ──────────────────────────────────
function Write-ActionAudit {
    <#
    .SYNOPSIS
        Wrapper sobre Write-ToolkitAuditLog para handlers del Router.
        Marca cada accion del menu en output/audit/<date>.jsonl. Defensivo:
        si ToolkitSupport no esta dot-sourced (caso edge), no rompe.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Action,
        [Parameter()]          [string] $Status = 'Started',
        [Parameter()]          [string] $Summary = '',
        [Parameter()]          [object] $Details = $null
    )

    if (Get-Command -Name 'Write-ToolkitAuditLog' -CommandType Function -ErrorAction SilentlyContinue) {
        Write-ToolkitAuditLog -Action $Action -Status $Status -Summary $Summary -Details $Details
    }
}

# ─── Write-DispatchCrash (guard de los loops de menu) ─────────────────────────
function Write-DispatchCrash {
    <#
    .SYNOPSIS
        Reporta una excepcion que se escapo de un handler y la deja escrita en
        el audit. La llaman los try/catch de Show-MainMenu y de
        Show-IndividualActionsSubmenu.
    .DESCRIPTION
        Hasta v2.8.0 NINGUN dispatch tenia try/catch, y main.ps1 corre con
        $ErrorActionPreference = 'Stop' y un try/finally SIN catch: cualquier
        excepcion de cualquiera de los 20+ handlers CERRABA PCTk entero, en la
        cara del cliente y sin dejar rastro del error.

        Por eso el crash del listado de apps (#52, campo 2026-08-24) se
        reporto "sin texto de error": no es que no se anoto, es que la consola
        se cerraba antes de poder leerlo.

        Esta funcion es el fix y el instrumento a la vez: imprime el detalle
        completo Y lo persiste en output\audit\<fecha>.jsonl, asi el error
        sobrevive al scroll de una sesion AnyDesk y se puede leer despues.

        NUNCA lanza: si algo falla aca adentro, el loop del menu tiene que
        seguir vivo igual. Por eso cada acceso al ErrorRecord va con guarda
        (StrictMode: una prop ausente tira PropertyNotFoundStrict).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $ErrorRecord,
        [Parameter()]          [string] $Choice    = '?',
        [Parameter()]          [string] $MenuLabel = 'menu'
    )

    [string] $type  = 'Desconocido'
    [string] $msg   = 'Sin mensaje'
    [string] $fqeid = ''
    [string] $pos   = ''
    [string] $stack = ''
    [string] $inner = ''

    try {
        if ($null -ne $ErrorRecord) {
            [object] $ex = $ErrorRecord.Exception
            if ($null -ne $ex) {
                $type = [string] $ex.GetType().FullName
                $msg  = [string] $ex.Message
                if ($null -ne $ex.InnerException) { $inner = [string] $ex.InnerException.Message }
            }
            $fqeid = [string] $ErrorRecord.FullyQualifiedErrorId
            if ($null -ne $ErrorRecord.InvocationInfo) {
                $pos = [string] $ErrorRecord.InvocationInfo.PositionMessage
            }
            $stack = [string] $ErrorRecord.ScriptStackTrace
        }
    }
    catch { }

    try {
        Write-Host ''
        Write-PctkErr  ('  [!] La opcion [{0}] del {1} fallo y quedo cancelada.' -f $Choice, $MenuLabel)
        Write-PctkHint  '      PCTk sigue abierto: podes seguir con otra opcion.'
        Write-Host ''
        Write-PctkHint  '      Detalle tecnico (copiar si hay que reportarlo):'
        Write-PctkHint ('        Tipo:   {0}' -f $type)
        Write-PctkHint ('        Error:  {0}' -f $msg)
        if (-not [string]::IsNullOrWhiteSpace($inner)) { Write-PctkHint ('        Causa:  {0}' -f $inner) }
        if (-not [string]::IsNullOrWhiteSpace($fqeid)) { Write-PctkHint ('        Id:     {0}' -f $fqeid) }
        if (-not [string]::IsNullOrWhiteSpace($pos)) {
            [string] $posFlat = ($pos -replace '[\r\n]+', ' ').Trim()
            Write-PctkHint ('        Donde:  {0}' -f $posFlat)
        }
        Write-PctkHint  '      Queda registrado en output\audit del dia.'
    }
    catch { }

    try {
        Write-ActionAudit -Action 'Dispatch.Crash' -Status 'Failed' `
            -Summary ('[{0}] {1}: {2}' -f $Choice, $type, $msg) `
            -Details ([PSCustomObject]@{
                Menu       = $MenuLabel
                Choice     = $Choice
                Type       = $type
                Message    = $msg
                Inner      = $inner
                ErrorId    = $fqeid
                Position   = $pos
                StackTrace = $stack
            })
    }
    catch { }
}

# ─── Get-PctkBannerCim ────────────────────────────────────────────────────────
function Get-PctkBannerCim {
    <#
    .SYNOPSIS
        Los dos objetos CIM que necesita el banner, cacheados por sesion.

    .DESCRIPTION
        #46 -- MEDIDO el 2026-09-09 en la maquina de Mateo (Ryzen 7 5800H), 3
        corridas: Win32_OperatingSystem 165/28/28 ms, **Win32_Processor
        1070/1041/1034 ms**. Total ~1122 ms de PROMEDIO por llamada.

        Show-MachineBanner corre en el $RenderHeader de los tres menus, o sea en
        CADA redibujo completo. Con el fix de paginacion de #46 el redibujo
        completo dejo de ser raro (una vez, al entrar) y paso a ser rutina (uno
        por deslizamiento de pagina): el costo ya existia, pero la frecuencia se
        multiplico. Sintoma que reporto Mateo en la verificacion visual: bajando
        de a una tecla "carga bien, quiza un poco lento"; apretando dos seguidas
        la segunda se ENCOLA mientras corre el CIM de la primera, y con mas
        teclas la cola crece mas rapido de lo que se drena -- se ve como un
        bucle de redibujos, y en realidad es una cola vaciandose a ~1 frame por
        segundo.

        Lo que devuelve esta funcion es hardware ESTATICO: nombre del CPU, sus
        nucleos e hilos, y la arquitectura del SO. Nada de eso cambia durante
        una sesion, asi que cachearlo es seguro. Lo que SI cambia (RAM
        disponible) no sale de aca: viene de $MachineProfile, que el caller
        refresca por su cuenta.

        Ojo: NO se cachea "el objeto vino null". Si la consulta falla (WMI roto,
        servicio caido), la proxima llamada reintenta -- una falla transitoria no
        deja el banner mutilado para el resto de la sesion.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param()

    if (-not (Test-Path 'variable:script:PctkBannerCimCache')) { $script:PctkBannerCimCache = $null }

    [bool] $cacheOk = $null -ne $script:PctkBannerCimCache -and
                      $null -ne $script:PctkBannerCimCache.Os -and
                      $null -ne $script:PctkBannerCimCache.Cpu
    if (-not $cacheOk) {
        $osQuery  = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
        $cpuQuery = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
        $script:PctkBannerCimCache = [PSCustomObject]@{ Os = $osQuery; Cpu = $cpuQuery }
    }
    return $script:PctkBannerCimCache
}

# ─── Show-MachineBanner ───────────────────────────────────────────────────────
function Show-MachineBanner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $MachineProfile,
        # #72 paso 4: sin PRE, la fila PRE suma '-> tomar PRE [3] antes de trabajar'
        # (reemplaza la linea suelta que dibujaba el menu principal). Lo pasa solo el
        # menu principal: es donde estaba el aviso y donde esta el [3].
        [switch] $PreAviso
    )

    # #46: NO consultar CIM aca -- ver Get-PctkBannerCim (1122 ms medidos por
    # llamada, y esto corre en cada redibujo completo del menu).
    $bannerCim = Get-PctkBannerCim
    $osInfo  = $bannerCim.Os
    $cpuInfo = $bannerCim.Cpu

    [string] $osName = if ($MachineProfile.IsWin11) { 'Win11' } else { 'Windows' }
    if ($MachineProfile.IsHome) { $osName = "$osName Home" }

    [string] $build = if ($MachineProfile.Build -gt 0) { [string] $MachineProfile.Build } else { 'N/A' }
    [string] $arch  = if ($osInfo -and $osInfo.OSArchitecture) { [string] $osInfo.OSArchitecture } else { 'x64' }

    [string] $cpuName    = if ($cpuInfo -and $cpuInfo.Name) { ([string]$cpuInfo.Name).Trim() } else { 'CPU no detectada' }
    [string] $cpuCores   = if ($cpuInfo -and $cpuInfo.NumberOfCores) { [string]$cpuInfo.NumberOfCores } else { '?' }
    [string] $cpuThreads = if ($cpuInfo -and $cpuInfo.NumberOfLogicalProcessors) { [string]$cpuInfo.NumberOfLogicalProcessors } else { '?' }

    [double] $ramTotalGb = [math]::Round(([double]$MachineProfile.RamMB / 1024), 2)
    [string] $ramTotalLabel = if ($MachineProfile.RamMB -gt 0) { ('{0:N2} GB total' -f $ramTotalGb) } else { 'N/A total' }

    [string] $ramFreeLabel = 'N/A disponible'
    if ($osInfo -and $osInfo.FreePhysicalMemory) {
        [double] $freeGb = [math]::Round((([double]$osInfo.FreePhysicalMemory * 1KB) / 1GB), 2)
        $ramFreeLabel = ('{0:N2} GB disponible' -f $freeGb)
    }

    [string[]] $gpuNames = @()
    if ($MachineProfile.PSObject.Properties['GpuNames']) {
        $gpuNames = @($MachineProfile.GpuNames)
    }
    [string] $gpuLabel = if ($gpuNames.Count -gt 0) { $gpuNames -join ' | ' } else { 'GPU no detectada' }
    if ($MachineProfile.HasIGpuOnly) {
        $gpuLabel = "$gpuLabel  [iGPU only]"
    }
    elseif ($MachineProfile.HasDGpu) {
        [string] $vramTag = ''
        if ($MachineProfile.PSObject.Properties['DGpuVramMb'] -and $MachineProfile.DGpuVramMb -gt 0) {
            $vramTag = (' {0} GB VRAM' -f [math]::Round($MachineProfile.DGpuVramMb / 1024, 1))
        }
        $gpuLabel = "$gpuLabel  [dGPU$vramTag]"
    }

    [string] $manufacturer = if ([string]::IsNullOrWhiteSpace([string]$MachineProfile.Manufacturer)) { 'Unknown' } else { [string]$MachineProfile.Manufacturer }

    # #28: modelo y Service Tag a la vista. El perfil ya los traia (salen de las
    # mismas queries CIM que se hacian igual) pero no se mostraban en ningun lado:
    # con el modelo entras al soporte del fabricante a buscar drivers y despiece,
    # y con el Service Tag a la garantia y a la config con la que salio de fabrica.
    # Antes habia que sacarlos con wmic a mano en cada visita (caso Olivo).
    [string] $model = ''
    if ($MachineProfile.PSObject.Properties['Model']) {
        $model = Get-OemDisplayValue -Value ([string]$MachineProfile.Model) -Fallback ''
    }

    # #28 (remate): "82K2" no le dice nada a nadie. Con SystemFamily / el tramo
    # _FM_ del SKU el banner muestra el nombre comercial, y el codigo queda
    # entre parentesis porque ES lo que se tipea en el soporte del fabricante
    # para sacar el despiece. Un perfil viejo (sin estos campos) cae al Model de
    # siempre: se preguntan por PSObject.Properties, no se leen directo.
    [string] $family = ''
    [string] $sku    = ''
    if ($MachineProfile.PSObject.Properties['Family'])    { $family = [string] $MachineProfile.Family }
    if ($MachineProfile.PSObject.Properties['SystemSku']) { $sku    = [string] $MachineProfile.SystemSku }

    [string] $modelDisplay = Get-ModelDisplayName -Model $model -Family $family -Sku $sku

    [string] $modelLabel = $modelDisplay
    if (-not [string]::IsNullOrWhiteSpace($modelDisplay) -and
        -not [string]::IsNullOrWhiteSpace($model) -and
        $modelDisplay -ne $model) {
        $modelLabel = ('{0} ({1})' -f $modelDisplay, $model)
    }

    [string] $oemLabel = if ([string]::IsNullOrWhiteSpace($modelLabel)) { $manufacturer } else { ('{0} {1}' -f $manufacturer, $modelLabel) }

    [string] $serialLabel = 'N/A'
    if ($MachineProfile.PSObject.Properties['SerialNumber']) {
        $serialLabel = Get-OemDisplayValue -Value ([string]$MachineProfile.SerialNumber) -Fallback 'N/A'
    }

    [string] $oemSuffix = '  [sin catalogo OEM]'
    if ($MachineProfile.PSObject.Properties['OemCatalogPath'] -and -not [string]::IsNullOrWhiteSpace([string]$MachineProfile.OemCatalogPath)) {
        if (Test-Path -Path ([string]$MachineProfile.OemCatalogPath) -PathType Leaf) {
            $oemSuffix = '  [catalogo OEM disponible]'
        }
    }

    [string] $tierLabel = if ($MachineProfile.PSObject.Properties['Tier']) { [string]$MachineProfile.Tier } else { 'N/A' }
    [string] $cpuClass  = if ($MachineProfile.PSObject.Properties['CpuClass']) { [string]$MachineProfile.CpuClass } else { 'Unknown' }

    # Render via tema PCTk (banner block + caja doble). Si VT off -> estilo clasico.
    [object[]] $rows = @()
    $rows += [PSCustomObject]@{ Label = 'OS';  Value = ('{0} Build {1} {2}' -f $osName, $build, $arch) }
    $rows += [PSCustomObject]@{ Label = 'CPU'; Value = ('{0}  {1} nucleos / {2} hilos  [{3}]' -f $cpuName, $cpuCores, $cpuThreads, $cpuClass) }
    $rows += [PSCustomObject]@{ Label = 'RAM'; Value = ('{0}  |  {1}' -f $ramTotalLabel, $ramFreeLabel) }
    $rows += [PSCustomObject]@{ Label = 'GPU'; Value = [string]$gpuLabel }
    $rows += [PSCustomObject]@{ Label = 'OEM'; Value = ('{0}{1}' -f $oemLabel, $oemSuffix) }
    $rows += [PSCustomObject]@{ Label = 'S/N'; Value = $serialLabel }

    # Indicador "ultimo PRE" (D2 recolector-plan): siempre visible en el banner.
    # Permite saber de un vistazo si ya se tomo el PRE en esta visita.
    # Get-ServiceState nunca tira (devuelve $null si no hay state o está roto).
    [string] $preLabel = 'sin PRE'
    if (Get-Command -Name 'Get-ServiceState' -CommandType Function -ErrorAction SilentlyContinue) {
        $svcState = Get-ServiceState
        if ($null -ne $svcState -and $null -ne $svcState.PSObject.Properties['pre_taken_at'] -and
            -not [string]::IsNullOrEmpty([string]$svcState.pre_taken_at) -and
            [string]$svcState.pre_taken_at -ne 'null') {
            # Mostrar solo fecha+hora (sin timezone) para que quepa en el banner
            [string] $rawPre = [string]$svcState.pre_taken_at
            # Formato ISO: "2026-06-14T10:05:00-03:00" -> tomar solo los primeros 16 chars
            [string] $preLabel = if ($rawPre.Length -ge 16) { $rawPre.Substring(0, 16).Replace('T', ' ') } else { $rawPre }
        }
    }
    if ($PreAviso -and $preLabel -eq 'sin PRE') { $preLabel = 'sin PRE  -> tomar PRE [3] antes de trabajar' }
    $rows += [PSCustomObject]@{ Label = 'PRE'; Value = $preLabel }

    [string] $vmLine = ''
    if ($MachineProfile.PSObject.Properties['IsVirtualMachine'] -and [bool]$MachineProfile.IsVirtualMachine) {
        [string] $vmVendorLabel = if ($MachineProfile.PSObject.Properties['VmVendor'] -and -not [string]::IsNullOrWhiteSpace([string]$MachineProfile.VmVendor)) {
            [string]$MachineProfile.VmVendor
        } else { 'VM' }
        $vmLine = ('{0}  [modo VM - SMART/PnP/ACPI omitidos]' -f $vmVendorLabel)
    }

    Write-PctkMachineBanner -Rows $rows -Tier $tierLabel -VmLine $vmLine

    # #23b: avisos de HW (single-channel / XMP off / UMA chico). Cacheados en el
    # profile (cero costo por redibujo); solo aparecen cuando hay hallazgo.
    if ($MachineProfile.PSObject.Properties['Advisories']) {
        foreach ($adv in @($MachineProfile.Advisories)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$adv)) {
                Write-PctkWarn ('  [HW] {0}' -f [string]$adv)
            }
        }
    }
}

# ─── Invoke-ServiceClose ([L]) ────────────────────────────────────────────────
function Invoke-ServiceClose {
    <#
    .SYNOPSIS
        Handler del [L]: cierra el service (POST automatico + bundle + cierra el
        estado) y despues ofrece dejar la PC limpia en el mismo movimiento.

        POR QUE la pregunta vive ACA y no adentro de Invoke-CloseService:
        Save-PreUninstallArtifacts (o sea, el [U]) llama a Invoke-CloseService
        para armar el paquete. Si la pregunta viviera ahi, el [U] preguntaria
        "desinstalar?" en medio de una desinstalacion -> recursion.

        Y POR QUE captura el resultado: Invoke-CloseService devuelve un objeto de
        datos. Llamarlo suelto en el dispatch lo imprimia crudo en la consola del
        cliente (misma clase de bug que el [A][19][V]).
    .OUTPUTS
        [bool] $true si se lanzo el desinstalador y PCTk tiene que cerrarse ya.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        # #160 T1: el perfil de la maquina viaja en los datos del paquete.
        [Parameter()] [object] $MachineProfile = $null
    )

    # ── Backlog #41: reintentar la subida SIN armar otro paquete ──────────────
    #
    # EL CASO REAL, medido en la notebook de Mateo el 2026-08-01: la subida no
    # salio (todavia no estaba el codigo de conexion pegado), y para reintentar
    # apreto el [L] de nuevo. Eso arma un paquete NUEVO -> dos ZIP a 41 segundos
    # uno del otro en el Escritorio del cliente. Y peor: la proteccion
    # anti-duplicados del CRM no puede ayudar, porque el identificador sale del
    # nombre del archivo y el archivo es otro.
    #
    # Asi que antes de empaquetar se mira si ya hay un paquete de ESTA PC sin
    # subir. Si lo hay, se ofrece subir ESE. Re-empaquetar sigue disponible
    # contestando que no: no se decide por el operador, se le muestra la opcion
    # barata primero.
    if ((Get-Command -Name 'Get-BundlePendienteDeSubir' -CommandType Function -ErrorAction SilentlyContinue) -and
        (Get-Command -Name 'Invoke-CrmUploadOffer' -CommandType Function -ErrorAction SilentlyContinue)) {

        $pendiente = Get-BundlePendienteDeSubir
        if ($null -ne $pendiente) {
            Write-Host ''
            Write-PctkWarn '  Hay un paquete de esta PC que todavia no subiste al CRM.'
            # #48: la EDAD a la vista, no solo el nombre del archivo (la fecha
            # embebida en MATEO-NOTEBOOK_20260801-... hay que decodificarla
            # leyendo, y asi se subio un paquete de hacia una semana creyendo
            # que era el de hoy).
            if (Get-Command -Name 'Get-BundlePendienteDescripcion' -CommandType Function -ErrorAction SilentlyContinue) {
                [string] $edadPend = Get-BundlePendienteDescripcion -ClosedAt ([string]$pendiente.ClosedAt)
                if (-not [string]::IsNullOrWhiteSpace($edadPend)) { Write-PctkWarn ('  {0}' -f $edadPend) }
            }
            Write-PctkHint ('  {0}' -f (Split-Path -Leaf ([string]$pendiente.ZipPath)))
            # Y decir que aceptar TERMINA ACA: subir el viejo no arma otro nuevo.
            Write-PctkHint '  Si lo subis, el cierre termina aca: NO se arma un paquete nuevo de hoy.'
            [string] $ansPend = (Read-Host '  Subir ESE en vez de armar otro? [S/n]').Trim().ToUpperInvariant()

            if ($ansPend -ne 'N') {
                # #144: -YaConfirmado porque la pregunta de subir ya se hizo
                # arriba; sin el switch el operador contestaba lo mismo dos veces.
                $subidaPend = Invoke-CrmUploadOffer -ZipPath ([string]$pendiente.ZipPath) -YaConfirmado

                # #142: el CRM lo rechazo por roto (422). Ese ZIP ya no sirve, asi
                # que en vez de terminar aca se sigue a armar el paquete nuevo de
                # hoy -- que es lo que el operador habria tenido que hacer a mano.
                [string] $motivoPend = ''
                if ($null -ne $subidaPend -and $null -ne $subidaPend.PSObject.Properties['Motivo']) {
                    $motivoPend = [string]$subidaPend.Motivo
                }
                if ($motivoPend -ne 'rechazado') {
                    Write-Host ''
                    Write-PctkHint '  Podes dejar la PC del cliente limpia ahora.'
                    [string] $ansU = (Read-Host '  Dejar PCTk instalado en esta PC? [S/n]').Trim().ToUpperInvariant()
                    if ($ansU -ne 'N') { return $false }
                    return (Invoke-UninstallToolkit)
                }

                Write-Host ''
                Write-PctkHint '  Armo el paquete nuevo de hoy.'
            }
        }
    }

    $result = $null
    if (Get-Command -Name 'Invoke-CloseService' -CommandType Function -ErrorAction SilentlyContinue) {
        $result = Invoke-CloseService -MachineProfile $MachineProfile
    } else {
        $result = Invoke-ExportClientLogs
    }

    [string] $status = if ($null -ne $result -and $null -ne $result.PSObject.Properties['Status']) {
        [string] $result.Status
    } else { '' }

    # Si el bundle no salio, el service queda ABIERTO para reintentar el [L].
    # Ofrecer desinstalar ahi seria ofrecer perder el service.
    if ($status -ne 'OK') { return $false }

    # Backlog #41: ofrecer subir el paquete al CRM antes de preguntar por la
    # desinstalacion. El orden importa -- si se preguntara despues, el operador
    # que dice "no dejes PCTk instalado" se llevaria la PC sin la chance de subir,
    # y la configuracion del CRM vive en output\state\, que el [U] borra.
    #
    # POR QUE ACA Y NO ADENTRO DE Invoke-CloseService: por lo mismo que la
    # pregunta de la desinstalacion (ver el SYNOPSIS). El [U] llama a
    # Invoke-CloseService para armar su paquete; si la subida viviera ahi,
    # preguntaria en medio de una desinstalacion.
    #
    # Todo lo que puede salir mal adentro es un aviso, nunca un throw: el ZIP ya
    # esta hecho y el cierre del service no se negocia por un problema de red.
    if (Get-Command -Name 'Invoke-CrmUploadOffer' -CommandType Function -ErrorAction SilentlyContinue) {
        [string] $zipPath = ''
        if ($null -ne $result -and $null -ne $result.PSObject.Properties['ZipPath']) {
            $zipPath = [string]$result.ZipPath
        }
        if (-not [string]::IsNullOrWhiteSpace($zipPath)) {
            $null = Invoke-CrmUploadOffer -ZipPath $zipPath
        }
    }

    Write-Host ''
    Write-PctkHint '  El paquete ya esta hecho. Podes dejar la PC del cliente limpia ahora.'
    [string] $ans = (Read-Host '  Dejar PCTk instalado en esta PC? [S/n]').Trim().ToUpperInvariant()
    if ($ans -ne 'N') { return $false }

    # El [U] NO re-empaqueta: el marcador que acaba de dejar el cierre se lo dice.
    return (Invoke-UninstallToolkit)
}

# ─── Show-MainMenu ────────────────────────────────────────────────────────────
function Show-MainMenu {
    <#
    .SYNOPSIS
        Loop principal del menu. Layout Opcion A (decidido en plan-v2.md sec 11):
        cuatro secciones — PERFILES, DIAGNOSTICO, ACCIONES MANUALES, HERRAMIENTAS.
        Las 15 acciones individuales viejas viven detras de [A] (submenu).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $MachineProfile
    )

    # #72: el menu es una tabla (Get-MainMenuSpec): de ahi salen las filas y el despacho.
    $menuSpec = Get-MainMenuSpec
    [object[]] $rows = ConvertTo-PctkMenuRows -Spec $menuSpec
    # NO usar el closure dinamico (GetNewClosure): ata el scriptblock a un modulo que SOLO ve
    # funciones globales. Con '& main.ps1' (vs powershell -File) las funciones de
    # main.ps1 quedan en un script-scope hijo, no global -> el closure no resuelve
    # Show-MachineBanner (CommandNotFound). Scriptblock plano + $script:var: el lookup
    # dinamico camina la pila y encuentra la funcion; la var resuelve por script-scope.
    $script:PctkBannerProfile = $MachineProfile
    [scriptblock] $renderHeader = {
        Clear-Host
        Show-MachineBanner -MachineProfile $script:PctkBannerProfile -PreAviso

        # Pieza B (recolector): evaluacion del estado del service al redibujar el menu.
        # Muestra UNA linea debajo del banner con el estado actual, sin bloquear el flujo.
        # Sin state no hay linea: el aviso de tomar PRE va en la fila PRE del banner
        # (-PreAviso, #72 paso 4), asi el menu en dos columnas entra a 120x30.
        if (Get-Command -Name 'Get-ServiceState' -CommandType Function -ErrorAction SilentlyContinue) {
            $pctkSvcState = Get-ServiceState
            if ($null -eq $pctkSvcState) {
                # Sin state: nada (el aviso esta en el banner)
            } elseif (Get-Command -Name 'Test-ServiceStateStale' -CommandType Function -ErrorAction SilentlyContinue) {
                if (Test-ServiceStateStale) {
                    # State de otra PC: cerrar el stale y avisar
                    Write-PctkWarn '  Service de otra PC detectado; se cierra para empezar limpio. Recomendado PRE nuevo [3].'
                    if (Get-Command -Name 'Close-ServiceState' -CommandType Function -ErrorAction SilentlyContinue) {
                        try { Close-ServiceState -WriteClosedLog $false } catch { }
                    }
                } else {
                    # Service abierto para esta PC: mostrar desde cuando
                    [string] $pctkOpenedAt = if ($null -ne $pctkSvcState.PSObject.Properties['opened_at']) {
                        $pctkSvcState.opened_at
                    } else { '?' }
                    [string] $pctkPreAt = if ($null -ne $pctkSvcState.PSObject.Properties['pre_taken_at'] -and
                                                -not [string]::IsNullOrEmpty([string]$pctkSvcState.pre_taken_at) -and
                                                [string]$pctkSvcState.pre_taken_at -ne 'null') {
                        [string]$pctkSvcState.pre_taken_at
                    } else { 'sin PRE' }
                    Write-PctkHint ('  Service en curso desde {0}  (PRE: {1}).' -f $pctkOpenedAt, $pctkPreAt)
                }
            }
        }
    }

    # #166: antes del primer menu y fuera del loop: una sola vez por arranque.
    if (Get-Command -Name 'Resolve-ServiceStateOtherDay' -CommandType Function -ErrorAction SilentlyContinue) {
        Resolve-ServiceStateOtherDay
    }

    do {
        [string] $choice = Read-PctkMenuChoice -Rows $rows -RenderHeader $renderHeader

        # Enter vacio = re-mostrar el menu
        if ([string]::IsNullOrEmpty($choice)) { continue }

        # #72: como sigue el menu despues de la accion lo dice la tabla (Salida),
        # no un if por tecla. Una tecla que no esta en la tabla se despacha igual:
        # el despacho dice "Opcion invalida." y el menu pausa.
        $entry = Get-PctkMenuEntry -Spec $menuSpec -Choice $choice
        [string] $salida = 'Pausa'
        if ($null -ne $entry) { $salida = [string] $entry.Salida }

        if ($salida -eq 'TerminaSiTrue') {
            # [U] y [L]: pueden terminar en desinstalacion, y ahi PCTk tiene que
            # CERRARSE para que el deleter pueda borrar la instalacion (espera al
            # PID, max 30s). -PassThru: el menu necesita el resultado de la accion.
            [bool] $ok = $false
            try {
                $ok = Invoke-MainMenuDispatch -Choice $choice -MachineProfile $MachineProfile -PassThru
            }
            catch { Write-DispatchCrash -ErrorRecord $_ -Choice $choice -MenuLabel 'menu principal' }
            if ($ok) { return 'U' }
        } else {
            try {
                Invoke-MainMenuDispatch -Choice $choice -MachineProfile $MachineProfile
            }
            catch { Write-DispatchCrash -ErrorRecord $_ -Choice $choice -MenuLabel 'menu principal' }
            if ($salida -eq 'Termina') { return 'X' }
        }
        Write-Host ''
        Read-Host '  [Enter] para continuar' | Out-Null
    }
    while ($true)
}

# ─── Invoke-MainMenuDispatch ──────────────────────────────────────────────────
function Invoke-MainMenuDispatch {
    <#
    .SYNOPSIS
        Despacha una tecla del menu principal desde la tabla (Get-MainMenuSpec):
        busca la entrada por Tecla (sin importar mayusculas) e invoca su Accion.
        Sin entrada -> "Opcion invalida.".
    .PARAMETER PassThru
        Devuelve el resultado de la Accion. Lo usa Show-MainMenu para las entradas
        TerminaSiTrue ([U] y [L]), que deciden si PCTk se cierra.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Choice,

        [Parameter(Mandatory)]
        [PSCustomObject] $MachineProfile,

        [switch] $PassThru
    )

    $entry = Get-PctkMenuEntry -Spec (Get-MainMenuSpec) -Choice $Choice
    if ($null -eq $entry) {
        Write-PctkErr '  Opcion invalida.'
        return
    }
    if ($PassThru) {
        return (& $entry.Accion $MachineProfile)
    }
    if ([string] $entry.Salida -eq 'TerminaSiTrue') {
        # El $null = es obligatorio: [U] y [L] devuelven un resultado, y sin el
        # se imprime crudo en la consola del cliente.
        $null = & $entry.Accion $MachineProfile
        return
    }
    & $entry.Accion $MachineProfile
}

# ─── Diagnostic actions del menu principal ────────────────────────────────────

function Invoke-DiagnosticSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('Pre', 'Post')] [string] $Phase,
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile
    )
    $null = $MachineProfile
    [string] $action = "Snapshot.$Phase"
    Write-ActionAudit -Action $action -Status 'Started'
    Write-PctkWork ('  Capturando snapshot {0}-service...' -f $Phase)
    $job = Start-TelemetryJob -Phase $Phase
    $results = Invoke-JobWithProgress -Jobs @($job) -Activity ('Snapshot {0}' -f $Phase) -TimeoutSeconds 120
    if ($null -ne $results -and $results.Count -gt 0 -and $null -ne $results[0]) {
        $r = $results[0]
        Write-PctkOk ('  [OK] Snapshot guardado: {0}' -f $r.FileName)
        Write-PctkHint ('       {0}' -f $r.FilePath)
        Write-ActionAudit -Action $action -Status 'Success' -Summary $r.FileName -Details $r

        # Pieza B (recolector): al tomar el PRE, abrir el service y sellar pre_taken_at.
        # Esto registra el inicio del service para el flujo [L] Cerrar service.
        # Get-ServiceState/Open-ServiceState nunca tiran (defensivas).
        if ($Phase -eq 'Pre' -and
            (Get-Command -Name 'Open-ServiceState' -CommandType Function -ErrorAction SilentlyContinue)) {
            try {
                $null = Open-ServiceState
                $null = Set-ServiceStatePreTaken
            } catch {
                # El service no es critico: si falla el registro, el snapshot ya se guardo
                Write-PctkHint ('  [i] Service state no actualizado: {0}' -f $_.Exception.Message)
            }
        }
    } else {
        Write-PctkWarn '  [!] No se obtuvo resultado del snapshot.'
        Write-ActionAudit -Action $action -Status 'Failed' -Summary 'No result'
    }
}

function Invoke-DiagnosticCompare {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    Write-ActionAudit -Action 'Snapshot.Compare' -Status 'Started'
    try {
        $diff = Compare-Snapshot
        Show-SnapshotComparison -Diff $diff
        Write-ActionAudit -Action 'Snapshot.Compare' -Status 'Success' -Summary ('Score {0}/{1}' -f $diff.Score, $diff.ScoreMax) -Details $diff
    }
    catch {
        Write-PctkWarn ('  [!] {0}' -f $_.Exception.Message)
        Write-ActionAudit -Action 'Snapshot.Compare' -Status 'Failed' -Summary $_.Exception.Message
    }
}

function Invoke-DiagnosticBsod {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    Write-ActionAudit -Action 'Diagnostics.BsodHistory' -Status 'Started'
    Write-PctkWork '  Analizando Event Log (ultimos 90 dias)...'
    $job = Start-BsodHistoryJob -Days 90
    $results = Invoke-JobWithProgress -Jobs @($job) -Activity 'Historial BSOD' -TimeoutSeconds 120
    if ($null -ne $results -and $results.Count -gt 0 -and $null -ne $results[0]) {
        $bsodData = $results[0]
        Show-BsodHistory -Data $bsodData

        # PERSISTIR el detalle (2026-07-25). Antes solo se pintaba en consola y el
        # audit guardaba un resumen de UNA linea sin -Details: al cerrar la consola
        # se perdian los stop codes y los nombres de los minidumps, y habia que
        # re-sacarlos a mano con Get-WinEvent (paso con Olivo). El handler de disco
        # ya pasaba -Details; esto lo empareja.
        [int] $bsodN  = if ($bsodData.PSObject.Properties['BsodCount'])  { [int] $bsodData.BsodCount }  else { -1 }
        [int] $powerN = if ($bsodData.PSObject.Properties['PowerCount']) { [int] $bsodData.PowerCount } else { -1 }
        [string] $sum = 'BSOD={0} Apagones={1} TotalEventos={2} en {3} dias' -f `
            $bsodN, $powerN, $bsodData.TotalCrashes, $bsodData.DaysScanned
        Write-ActionAudit -Action 'Diagnostics.BsodHistory' -Status 'Success' -Summary $sum -Details $bsodData
    } else {
        Write-PctkWarn '  [!] No se pudo leer el Event Log.'
        Write-ActionAudit -Action 'Diagnostics.BsodHistory' -Status 'Failed' -Summary 'No result'
    }
}

function Invoke-RawAuditReport {
    <#
    .SYNOPSIS
        Menu [I]: informe tecnico legible del equipo (.txt).

        POR QUE EXISTE ESTE HANDLER: `New-RawAuditReport` (modules\RawAudit.ps1)
        estaba escrito, funcionando y COMPLETAMENTE HUERFANO -- ni menu, ni caller,
        ni test. 230 lineas que vuelcan CPU/RAM/discos/termica/USB/programas/Steam
        a un .txt legible, apagadas. Cableado el 2026-07-25 tras el mapa del codigo.

        Se diferencia del [8]: el [8] es el reporte para EL CLIENTE (HTML, 3 paneles
        honestos, imprimible). Este es para EL TECNICO: crudo, completo, sin maquillar.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-ActionAudit -Action 'Report.RawAudit' -Status 'Started'
    Write-PctkWork '  Generando informe tecnico (toma ~30-60s, escanea el equipo)...'

    try {
        $r = New-RawAuditReport -OpenAfter
        if ($null -ne $r -and $r.Success) {
            Write-PctkOk  ('  [OK] Informe generado: {0}' -f $r.FileName)
            Write-PctkHint ('       {0}  ({1} KB)' -f $r.FilePath, [math]::Round($r.FileSize / 1KB, 1))
            Write-ActionAudit -Action 'Report.RawAudit' -Status 'Success' -Summary $r.FilePath
        } else {
            Write-PctkWarn '  [!] No se pudo generar el informe.'
            Write-ActionAudit -Action 'Report.RawAudit' -Status 'Failed' -Summary 'Sin resultado'
        }
    } catch {
        Write-PctkWarn ('  [!] Error al generar el informe: {0}' -f $_.Exception.Message)
        Write-ActionAudit -Action 'Report.RawAudit' -Status 'Failed' -Summary $_.Exception.Message
    }
}

function Invoke-DiagnosticDiskHealth {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    Write-ActionAudit -Action 'Diagnostics.DiskHealth' -Status 'Started'
    Write-PctkWork '  Leyendo salud de discos (SMART / wear)...'
    try {
        $data = Get-DiskHealth
        Show-DiskHealth -Data $data
        Write-ActionAudit -Action 'Diagnostics.DiskHealth' -Status 'Success' -Summary ('{0} discos, {1} alertas' -f @($data.Disks).Count, $data.AlertCount) -Details $data
    }
    catch {
        Write-PctkWarn ('  [!] {0}' -f $_.Exception.Message)
        Write-ActionAudit -Action 'Diagnostics.DiskHealth' -Status 'Failed' -Summary $_.Exception.Message
    }
}

# ─── Reporte cliente handler (menu [8]) ──────────────────────────────────────

function Invoke-ClientReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-ActionAudit -Action 'Report.Client' -Status 'Started'
    Write-PctkWork '  Preparando reporte para el cliente...'

    # Directorio de salida
    [string] $reportsDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'output\reports'
    if (-not (Test-Path -LiteralPath $reportsDir)) {
        $null = New-Item -ItemType Directory -Path $reportsDir -Force
    }
    [string] $stamp    = (Get-PctkStamp)   # minutos: regenerar en el mismo minuto reemplaza por uno mas nuevo (#42)
    [string] $outPath  = Join-Path $reportsDir ('reporte-cliente_{0}.html' -f $stamp)

    # Intentar Compare desde ultimos PRE/POST
    [PSCustomObject] $compareResult = $null
    try {
        $compareResult = Compare-Snapshot
    } catch {
        Write-PctkHint ('  [i] Compare no disponible: {0}' -f $_.Exception.Message)
    }

    # Leer el snapshot mas reciente para la ficha del equipo.
    # #29/#30: en una visita de DIAGNOSTICO no hay POST y la ficha sale del PRE, que
    # trae los mismos datos del equipo. #160 T0: manda el mas NUEVO, sea PRE o POST
    # (un POST de una visita vieja no describe el equipo de hoy).
    # HONESTIDAD (regla de New-ClientReport: "nunca se fabrica un delta"): esto
    # SOLO alimenta la ficha; el panel Antes/Despues depende del Compare.
    [PSCustomObject] $fichaSnap = $null
    try {
        [string] $snapshotsDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'output\snapshots'
        if (Test-Path -LiteralPath $snapshotsDir) {
            [hashtable] $last = @{}
            foreach ($fase in @('pre', 'post')) {
                [object[]] $files = @(Get-ChildItem -Path $snapshotsDir -Filter ('*_{0}.json' -f $fase) -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending)
                if ($files.Count -eq 0) { continue }
                try {
                    $last[$fase] = @{
                        Path = [string] $files[0].FullName
                        Snap = (Get-Content -LiteralPath $files[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json)
                    }
                } catch {
                    Write-PctkHint ('  [i] Snapshot ilegible: {0}' -f $_.Exception.Message)
                }
            }
            if ($last.ContainsKey('pre') -and (-not $last.ContainsKey('post') -or
                    (Test-SnapshotNewer -SnapshotA $last['pre'].Snap -PathA $last['pre'].Path -SnapshotB $last['post'].Snap -PathB $last['post'].Path))) {
                $fichaSnap = $last['pre'].Snap
                [string] $porque = 'Sin snapshot POST'
                if ($last.ContainsKey('post')) { $porque = 'El ultimo POST es anterior al PRE' }
                Write-PctkHint ('  [i] {0}: la ficha del equipo sale del PRE (estado actual).' -f $porque)
            } elseif ($last.ContainsKey('post')) {
                $fichaSnap = $last['post'].Snap
            }
        }
    } catch {
        Write-PctkHint ('  [i] Snapshot no encontrado: {0}' -f $_.Exception.Message)
    }

    try {
        $r = New-ClientReport `
            -PostSnapshot $fichaSnap `
            -Compare      $compareResult `
            -OutputPath   $outPath `
            -OpenAfter

        if ($r.Success) {
            Write-PctkOk ('  [OK] Reporte generado: {0}' -f $r.FilePath)
            Write-ActionAudit -Action 'Report.Client' -Status 'Success' -Summary $r.FilePath
        } else {
            Write-PctkWarn '  [!] El reporte no pudo generarse.'
            Write-ActionAudit -Action 'Report.Client' -Status 'Failed' -Summary 'New-ClientReport retorno Success=false'
        }
    } catch {
        Write-PctkWarn ('  [!] Error al generar reporte: {0}' -f $_.Exception.Message)
        Write-ActionAudit -Action 'Report.Client' -Status 'Failed' -Summary $_.Exception.Message
    }
}

# ─── Research prompt handler ──────────────────────────────────────────────────

function Invoke-ResearchPrompt {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)

    Write-PctkSection '  PLANTILLAS DE PROMPT'
    [object[]] $templates = @(Get-ResearchPromptTemplates)
    for ([int] $i = 0; $i -lt $templates.Count; $i++) {
        Write-Host ('  [{0}] {1}' -f ($i + 1), $templates[$i].Label)
        Write-PctkHint ('      {0}' -f $templates[$i].Description)
    }
    Write-Host ''
    [string] $choice = (Read-Host '  Numero de plantilla (Enter para cancelar)').Trim()
    if ([string]::IsNullOrWhiteSpace($choice)) { return }
    [int] $idx = -1
    if (-not [int]::TryParse($choice, [ref] $idx) -or $idx -lt 1 -or $idx -gt $templates.Count) {
        Write-PctkErr '  Opcion invalida.'
        return
    }
    [string] $tplKey = $templates[$idx - 1].Key

    [string] $useCase = (Read-Host '  Use-case del cliente (opcional, Enter para skip)').Trim()
    # Privacidad: este prompt sale de la PC del CLIENTE y termina pegado en un LLM
    # de terceros (ademas del archivo, se copia al portapapeles). Lleva datos reales
    # del equipo. Hasta 2026-07-25 solo se preguntaba si el OS NO era Home -- o sea,
    # en la mayoria de las PCs de cliente (Home) el nombre del equipo salia en claro
    # SIN avisar. Ahora se pregunta SIEMPRE y el default es scrubear.
    Write-PctkWarn '  Este prompt se copia al portapapeles para pegarlo en un LLM externo.'
    Write-PctkHint '  Incluye datos reales del equipo del cliente (hardware, programas, antivirus).'
    [string] $ans = (Read-Host '  Incluir identificadores del equipo (nombre de PC)? [s/N]').Trim().ToUpperInvariant()
    [bool] $includeId = ($ans -eq 'S')
    if (-not $includeId) {
        Write-PctkHint '  Identificadores scrubeados.'
    }

    Write-ActionAudit -Action 'Research.Prompt' -Status 'Started' -Summary $tplKey

    [hashtable] $params = @{
        Template       = $tplKey
        MachineProfile = $MachineProfile
    }
    if (-not [string]::IsNullOrWhiteSpace($useCase)) { $params['UseCase'] = $useCase }
    if ($includeId) { $params['IncludeIdentifiers'] = $true }

    Write-PctkWork '  Generando snapshot + prompt (puede tardar ~30s)...'
    $r = New-ResearchPrompt @params

    if ($null -eq $r -or -not $r.Success) {
        Write-PctkWarn '  [!] No se pudo generar el prompt.'
        Write-ActionAudit -Action 'Research.Prompt' -Status 'Failed'
        return
    }

    Write-PctkOk ('  [OK] Prompt generado: {0}' -f $r.FileName)
    Write-PctkHint ('       {0}' -f $r.FilePath)
    if ($r.ClipboardSet) {
        Write-PctkOk '  [OK] Copiado al clipboard. Pegalo en Claude/ChatGPT/Perplexity con web search habilitado.'
    } else {
        Write-PctkWarn '  [!] No se pudo copiar al clipboard. Abri el archivo manualmente.'
    }
    if ($r.Scrubbed) {
        Write-PctkHint '  [i] ComputerName/dominio scrubeados. Pasar -IncludeIdentifiers para incluirlos.'
    }
    Write-ActionAudit -Action 'Research.Prompt' -Status 'Success' -Summary ('{0} ({1} bytes)' -f $tplKey, $r.FileSize) -Details $r
}

# ─── Helper: estado de instalacion liviano (D-TS1) ────────────────────────────
# Devuelve $true si la herramienta parece instalada en $BinDir, SIN descargar.
# Para tools tipo zip usa extractDir; para el resto usa filename.
function Get-ToolStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Tool,
        [Parameter(Mandatory)] [string]         $BinDir
    )
    $prop = $Tool.PSObject.Properties['extractDir']
    if ($null -ne $prop -and -not [string]::IsNullOrWhiteSpace($prop.Value)) {
        return [bool] (Test-Path (Join-Path $BinDir $prop.Value) -PathType Container)
    }
    # #86: sin filename (manifest malformado) -> "falta", no PropertyNotFoundStrict
    $fn = $Tool.PSObject.Properties['filename']
    if ($null -eq $fn -or [string]::IsNullOrWhiteSpace([string] $fn.Value)) { return $false }
    return [bool] (Test-Path (Join-Path $BinDir ([string] $fn.Value)) -PathType Leaf)
}

# ─── Requisitos de runtime de una tool (campo "requires" del manifest) ────────
# Hoy: 'dotnet-desktop-8' (BCU 6.3 build net8.0). El runtimeconfig.json de BCU
# declara Microsoft.WindowsDesktop.App 8.0.0 SIN rollForward => roll-forward
# default (Minor): sirve cualquier 8.x, NO 9/10. Por eso se exige 8.*.
function Get-DotNetDesktopRuntimeVersion {
    <#
    .SYNOPSIS
        Versiones instaladas de Microsoft.WindowsDesktop.App (carpetas bajo
        <DotNetRoot>\shared\Microsoft.WindowsDesktop.App\). Sin exe nativo.
        -DotNetRoot es inyectable para fixtures. Siempre devuelve string[].
    #>
    [CmdletBinding()]
    param([string] $DotNetRoot = (Join-Path $env:ProgramFiles 'dotnet'))

    [string] $baseDir = Join-Path $DotNetRoot 'shared\Microsoft.WindowsDesktop.App'
    [string[]] $versions = @()
    if (Test-Path -LiteralPath $baseDir -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $baseDir -Directory -ErrorAction SilentlyContinue)) {
            if ($d.Name -match '^\d+\.\d+\.\d+') { $versions += $d.Name }
        }
    }
    return , $versions
}

function Test-DotNetDesktopRuntime {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [int] $Major,
        [string] $DotNetRoot = (Join-Path $env:ProgramFiles 'dotnet')
    )
    [string[]] $versions = Get-DotNetDesktopRuntimeVersion -DotNetRoot $DotNetRoot
    foreach ($v in $versions) {
        if ($v -match ('^{0}\.' -f $Major)) { return $true }
    }
    return $false
}

function Resolve-ToolRequirement {
    <#
    .SYNOPSIS
        Garantiza el runtime que declara la tool en "requires" ANTES de abrirla.
        Devuelve $true si se puede abrir. Si falta .NET 8 Desktop Runtime lo
        instala con winget SIN preguntar (decision de Mateo 2026-10-13) y
        re-detecta; si no hay winget o falla, NO abre y muestra el link.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Tool,
        [string] $DotNetRoot = (Join-Path $env:ProgramFiles 'dotnet')
    )

    [object] $reqProp = $Tool.PSObject.Properties['requires']
    if ($null -eq $reqProp -or [string]::IsNullOrWhiteSpace([string]$reqProp.Value)) { return $true }
    [string] $req = [string]$reqProp.Value

    if ($req -ne 'dotnet-desktop-8') {
        Write-PctkWarn ('  [!] {0}: requisito desconocido "{1}"; no se abre.' -f $Tool.name, $req)
        return $false
    }

    if (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $DotNetRoot) { return $true }

    [string] $dlUrl = 'https://dotnet.microsoft.com/download/dotnet/8.0'
    Write-PctkWork ('  {0} necesita .NET 8 Desktop Runtime (no esta instalado). Instalando con winget...' -f $Tool.name)

    [bool] $haveWinget = $null -ne (Get-Command -Name 'winget' -ErrorAction SilentlyContinue)
    [bool] $installed  = $false
    [string] $why      = ''
    if (-not $haveWinget) {
        $why = 'winget no disponible'
    } else {
        # Exe nativo bajo EAP=Stop: el stderr se vuelve NativeCommandError terminante.
        # EAP local (auto-revierte al return) y se decide por $LASTEXITCODE.
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        try {
            & winget install --id Microsoft.DotNet.DesktopRuntime.8 -e --silent --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        } catch { }
        [int] $wingetExit = [int] $global:LASTEXITCODE
        # El exit code de winget no alcanza: se re-detecta.
        if (Test-DotNetDesktopRuntime -Major 8 -DotNetRoot $DotNetRoot) {
            $installed = $true
        } else {
            $why = ('winget termino con codigo {0} y el runtime sigue sin aparecer' -f $wingetExit)
        }
    }

    if ($installed) {
        Write-PctkOk '  [OK] .NET 8 Desktop Runtime instalado.'
        Write-ActionAudit -Action 'Tools.RuntimeInstall' -Status 'Success' -Summary ('{0}: dotnet-desktop-8 via winget' -f $Tool.name)
        return $true
    }

    Write-PctkErr ('  [!] No se pudo instalar .NET 8 Desktop Runtime ({0}). {1} no se abre.' -f $why, $Tool.name)
    Write-PctkHint ('      Instalarlo a mano (Desktop Runtime x64): {0}' -f $dlUrl)
    Write-ActionAudit -Action 'Tools.RuntimeInstall' -Status 'Failed' -Summary ('{0}: {1}' -f $Tool.name, $why)
    return $false
}

function Invoke-ToolLaunch {
    <#
    .SYNOPSIS
        Abre una tool descargada de tools\bin (la flecha-derecha del selector).
        Unico camino que lanza launchExe. Respeta el campo "requires" del manifest.
        Devuelve 'opened' | 'blocked' (requisito no cumplido: NO se abrio) | 'missing'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Tool,
        [Parameter(Mandatory)] [string]         $BinDir,
        [string] $DotNetRoot = (Join-Path $env:ProgramFiles 'dotnet')
    )

    [string] $exeRel = if ($Tool.PSObject.Properties['launchExe'] -and -not [string]::IsNullOrWhiteSpace([string]$Tool.launchExe)) { [string]$Tool.launchExe }
                       elseif ($Tool.PSObject.Properties['filename']) { [string]$Tool.filename }
                       else { '' }
    if ($exeRel -eq '') { return 'missing' }
    [string] $exePath = Join-Path $BinDir $exeRel
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) { return 'missing' }

    if (-not (Resolve-ToolRequirement -Tool $Tool -DotNetRoot $DotNetRoot)) { return 'blocked' }

    [string] $ext     = ([System.IO.Path]::GetExtension($exePath)).ToLowerInvariant()
    [string] $workDir = Split-Path -Parent $exePath
    try {
        if ($ext -eq '.ps1') {
            # un .ps1 se EJECUTA con powershell (Start-Process directo lo abriria en el editor)
            # ruta entrecomillada: PS 5.1 une -ArgumentList sin comillas (#86)
            Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $exePath)) -WorkingDirectory $workDir
        } else {
            Start-Process -FilePath $exePath -WorkingDirectory $workDir
        }
    } catch {}
    return 'opened'
}

function Invoke-ToolFetchAndLaunch {
    <#
    .SYNOPSIS
        #136: baja una tool del manifest si falta (el mismo Bootstrap-Tools.ps1
        -ToolName que usa [T]) y la abre (Invoke-ToolLaunch). Lo usa el paso 6 del
        service guiado para BCUninstaller. Devuelve 'opened' | 'blocked' | 'missing'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $Name)

    [string] $toolkitRoot  = Split-Path -Parent $PSScriptRoot
    [string] $binDir       = Join-Path $toolkitRoot 'tools\bin'
    [string] $bootstrap    = Join-Path $toolkitRoot 'Bootstrap-Tools.ps1'
    [string] $manifestPath = Join-Path $toolkitRoot 'tools\manifest.json'

    $tool = $null
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($null -ne $manifest -and $null -ne $manifest.PSObject.Properties['tools']) {
            $tool = @($manifest.tools | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['name'] -and [string]$_.name -eq $Name })[0]
        }
    } catch {
        Write-PctkErr ('  [!] Error leyendo manifest.json: {0}' -f $_.Exception.Message)
        return 'missing'
    }
    if ($null -eq $tool) {
        Write-PctkErr ('  [!] {0} no esta en tools\manifest.json.' -f $Name)
        return 'missing'
    }

    if (-not (Get-ToolStatus -Tool $tool -BinDir $binDir)) {
        if (-not (Test-Path -LiteralPath $bootstrap)) {
            Write-PctkErr ('  [!] Bootstrap-Tools.ps1 no encontrado en {0}' -f $bootstrap)
            return 'missing'
        }
        Write-PctkWork ('  {0} no esta descargado: bajandolo...' -f $Name)
        & $bootstrap -ToolName $Name
    }
    [string] $r = Invoke-ToolLaunch -Tool $tool -BinDir $binDir
    if ($r -eq 'opened') {
        Write-PctkOk ('  [OK] {0} abierto.' -f $Name)
    } elseif ($r -eq 'missing') {
        Write-PctkWarn ('  [!] {0} sigue sin estar descargado; probar desde [T].' -f $Name)
    }
    Write-ActionAudit -Action 'Tools.FetchAndLaunch' -Status $(if ($r -eq 'opened') { 'Success' } else { 'Failed' }) -Summary ('{0}: {1}' -f $Name, $r)
    return $r
}

# ─── Tools menu (selector interactivo D-TS1) ──────────────────────────────────
function Invoke-ToolsMenuInteractive {
    <#
    .SYNOPSIS
        Modo interactivo del menu de herramientas: multi-seleccion con flechas +
        Espacio (marca varias) + Enter (baja las marcadas). Mantiene F (toggle
        -Force), O (abrir carpeta), T (marca todas), B/Esc (volver). Reusa
        Read-PctkMultiChoice. El estado OK/falta se recalcula cada vuelta.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Tools,
        [Parameter(Mandatory)] [string]   $BinDir,
        [Parameter(Mandatory)] [string]   $Bootstrap,
        # #136: names del manifest que arrancan marcados (paquete de campo del guiado).
        [string[]] $Preselect = @()
    )

    [bool[]] $checked = [bool[]]::new($Tools.Count)
    for ([int] $i = 0; $i -lt $Tools.Count; $i++) { $checked[$i] = ($Preselect -contains [string]$Tools[$i].name) }
    [bool]   $force   = $false
    [int]    $hi      = 0

    while ($true) {
        [object[]] $items = @()
        for ([int] $i = 0; $i -lt $Tools.Count; $i++) {
            $t   = $Tools[$i]
            $ok  = Get-ToolStatus -Tool $t -BinDir $BinDir
            [string] $lbl = ('[{0,2}] {1,-26} [{2,-12}] {3}' -f ($i + 1), $t.name, $t.category, $(if ($ok) { 'OK' } else { 'falta' }))
            $items += [PSCustomObject]@{ Label = $lbl; Color = $(if ($ok) { 'Green' } else { 'DarkYellow' }) }
        }
        [string] $legend = ('  Espacio/Num:marca  Enter:baja  ->:abre  [F]orce:{0}  [O]carpeta  [T]odas  [B]volver' -f $(if ($force) { 'ON' } else { 'off' }))
        [scriptblock] $rh = {
            Clear-Host
            Write-PctkActionTitle 'HERRAMIENTAS EXTERNAS'
        }

        $res = Read-PctkMultiChoice -Items $items -RenderHeader $rh -Checked $checked -InitialHighlight $hi -LegendLine $legend -ActionKeys @('F', 'O', 'T')
        $checked = $res.Checked
        $hi      = [int] $res.HiIdx

        switch ($res.Action) {
            'cancel'   { return }
            'fallback' { return }
            'F' { $force = -not $force; continue }
            'O' {
                if (-not (Test-Path $BinDir)) { New-Item -ItemType Directory -Path $BinDir -Force | Out-Null }
                Start-Process explorer.exe -ArgumentList ('"{0}"' -f $BinDir)
                continue
            }
            'open' {
                # flecha derecha: abrir la tool resaltada SI esta descargada; si no, nada.
                [int] $oi = [int] $res.HiIdx
                if ($oi -ge 0 -and $oi -lt $Tools.Count) {
                    $ot = $Tools[$oi]
                    if (Get-ToolStatus -Tool $ot -BinDir $BinDir) {
                        [string] $launch = Invoke-ToolLaunch -Tool $ot -BinDir $BinDir
                        if ($launch -eq 'blocked') { Read-Host '  [Enter] para continuar' | Out-Null }
                    }
                }
                continue
            }
            'T' {
                for ([int] $i = 0; $i -lt $checked.Count; $i++) { $checked[$i] = $true }
                continue
            }
            'submit' {
                [System.Collections.Generic.List[int]] $sel = [System.Collections.Generic.List[int]]::new()
                for ([int] $i = 0; $i -lt $checked.Count; $i++) { if ($checked[$i]) { $sel.Add($i) } }
                if ($sel.Count -eq 0) { continue }
                if (-not (Test-Path $Bootstrap)) {
                    Write-PctkErr ('  [!] Bootstrap-Tools.ps1 no encontrado en {0}' -f $Bootstrap)
                    Read-Host '  [Enter] para continuar' | Out-Null
                    continue
                }
                Clear-Host
                foreach ($idx in $sel) {
                    $t = $Tools[$idx]
                    Write-PctkWork ('  Procesando: {0}...' -f $t.name)
                    if ($force) { & $Bootstrap -ToolName $t.name -Force }
                    else        { & $Bootstrap -ToolName $t.name }
                }
                Write-Host ''
                Read-Host '  [Enter] para continuar' | Out-Null
                $checked = [bool[]]::new($Tools.Count)
                continue
            }
        }
    }
}

function Show-ToolsMenu {
    <#
    .SYNOPSIS
        Handler del [T]. -Preselect (#136, paso 4 del service guiado): names del
        manifest que arrancan marcados y se pueden desmarcar. Sin el, igual que siempre.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile,
        [string[]] $Preselect = @()
    )
    $null = $MachineProfile

    [string] $toolkitRoot  = Split-Path -Parent $PSScriptRoot
    [string] $binDir       = Join-Path $toolkitRoot 'tools\bin'
    [string] $bootstrap    = Join-Path $toolkitRoot 'Bootstrap-Tools.ps1'
    [string] $manifestPath = Join-Path $toolkitRoot 'tools\manifest.json'
    [bool]   $forceToggle  = $false

    if (-not (Test-Path $manifestPath)) {
        Write-PctkErr ('  [!] tools\manifest.json no encontrado en {0}' -f $manifestPath)
        return
    }

    $manifest = $null
    try   { $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json }
    catch { Write-PctkErr ('  [!] Error leyendo manifest.json: {0}' -f $_.Exception.Message); return }

    # #86: guard de PSObject.Properties. Bajo StrictMode, leer $manifest.tools o
    # $t.category de un manifest malformado tira PropertyNotFoundStrict y se lleva
    # el menu. Sin 'tools' -> lista vacia; tool sin name/category/archivo -> se
    # saltea con aviso y las sanas se listan igual.
    [object[]] $tools = @()
    if ($null -ne $manifest -and $null -ne $manifest.PSObject.Properties['tools']) {
        [int] $pos = 0
        foreach ($cand in @($manifest.tools)) {
            $pos++
            [string[]] $faltan = @()
            foreach ($req in @('name', 'category')) {
                if ($null -eq $cand -or $null -eq $cand.PSObject.Properties[$req] -or
                    [string]::IsNullOrWhiteSpace([string] $cand.PSObject.Properties[$req].Value)) { $faltan += $req }
            }
            if ($null -eq $cand -or ($null -eq $cand.PSObject.Properties['filename'] -and
                                     $null -eq $cand.PSObject.Properties['extractDir'])) { $faltan += 'filename' }
            if ($faltan.Count -gt 0) {
                [string] $quien = if ($null -ne $cand -and $null -ne $cand.PSObject.Properties['name']) { [string] $cand.PSObject.Properties['name'].Value } else { ('#{0}' -f $pos) }
                Write-PctkWarn ('  [!] manifest.json: tool "{0}" salteada (le falta {1}).' -f $quien, ($faltan -join ', '))
                continue
            }
            $tools += $cand
        }
    }
    if ($tools.Count -eq 0) {
        Write-PctkWarn '  [!] manifest.json no contiene herramientas.'
        return
    }

    # Consola interactiva -> multi-seleccion con flechas. Si no (headless/smoke/
    # redirigido) -> cae al loop tipeado original de abajo (cero regresion).
    if (Test-PctkInteractiveConsole) {
        Invoke-ToolsMenuInteractive -Tools $tools -BinDir $binDir -Bootstrap $bootstrap -Preselect $Preselect
        return
    }

    # #136: en el modo tipeado el paquete premarcado se baja con [P].
    [int[]] $preIdx = @()
    for ([int] $i = 0; $i -lt $tools.Count; $i++) { if ($Preselect -contains [string]$tools[$i].name) { $preIdx += $i } }

    do {
        Write-PctkActionTitle 'HERRAMIENTAS EXTERNAS'

        for ([int] $i = 0; $i -lt $tools.Count; $i++) {
            $t     = $tools[$i]
            $ok    = Get-ToolStatus -Tool $t -BinDir $binDir
            $label = if ($ok) { 'OK   ' } else { 'falta' }
            $clr   = if ($ok) { 'ok' } else { 'warn' }
            [string] $pm = if ($preIdx -contains $i) { '*' } else { ' ' }
            Write-PctkLine ('  [{0,2}]{4} {1,-26}  [{2,-12}]  {3}' -f ($i + 1), $t.name, $t.category, $label, $pm) $clr
        }

        Write-Host ''
        [string] $fLabel = if ($forceToggle) { 'ON ' } else { 'off' }
        if ($preIdx.Count -gt 0) { Write-Host '  [P] Bajar el paquete de campo (las marcadas con *)' }
        Write-Host ('  [T] Todas  [F] -Force: {0}  [O] Abrir carpeta  [B] Volver' -f $fLabel)
        Write-PctkHint ('  Binarios: {0}' -f $binDir)
        Write-Host ''
        [string] $raw = (Read-Host '  Seleccion (numero/s, T/F/O/B)').Trim()

        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        [string] $up = $raw.ToUpperInvariant()

        if ($up -eq 'B') { return }

        if ($up -eq 'P' -and $preIdx.Count -gt 0) {
            if (-not (Test-Path $bootstrap)) {
                Write-PctkErr ('  [!] Bootstrap-Tools.ps1 no encontrado en {0}' -f $bootstrap)
                continue
            }
            foreach ($idx in $preIdx) {
                $t = $tools[$idx]
                Write-PctkWork ('  Procesando: {0}...' -f $t.name)
                if ($forceToggle) { & $bootstrap -ToolName $t.name -Force }
                else              { & $bootstrap -ToolName $t.name }
            }
            continue
        }

        if ($up -eq 'F') {
            $forceToggle = -not $forceToggle
            Write-PctkWork ('  -Force: {0}' -f $(if ($forceToggle) { 'ON' } else { 'off' }))
            continue
        }

        if ($up -eq 'O') {
            if (-not (Test-Path $binDir)) { New-Item -ItemType Directory -Path $binDir -Force | Out-Null }
            Start-Process explorer.exe -ArgumentList ('"{0}"' -f $binDir)
            continue
        }

        if ($up -eq 'T') {
            if (-not (Test-Path $bootstrap)) {
                Write-PctkErr ('  [!] Bootstrap-Tools.ps1 no encontrado en {0}' -f $bootstrap)
            } elseif ($forceToggle) {
                & $bootstrap -Force
            } else {
                & $bootstrap
            }
            continue
        }

        # Parsear numero/s: "1,3,5" o "1 3 5" o mezcla
        [string[]] $tokens = $raw -split '[,\s]+' | Where-Object { $_ -ne '' }
        [System.Collections.Generic.List[int]] $sel = [System.Collections.Generic.List[int]]::new()
        [bool] $valid = $true
        foreach ($tok in $tokens) {
            [int] $n = 0
            if ([int]::TryParse($tok, [ref] $n) -and $n -ge 1 -and $n -le $tools.Count) {
                if (-not $sel.Contains($n - 1)) { $sel.Add($n - 1) }
            } else {
                Write-PctkErr ('  [!] "{0}" no valido (1-{1}, T, F, O, B).' -f $tok, $tools.Count)
                $valid = $false; break
            }
        }
        if (-not $valid -or $sel.Count -eq 0) { continue }

        if (-not (Test-Path $bootstrap)) {
            Write-PctkErr ('  [!] Bootstrap-Tools.ps1 no encontrado en {0}' -f $bootstrap)
            continue
        }

        foreach ($idx in $sel) {
            $t = $tools[$idx]
            Write-PctkWork ('  Procesando: {0}...' -f $t.name)
            if ($forceToggle) { & $bootstrap -ToolName $t.name -Force }
            else              { & $bootstrap -ToolName $t.name }
        }

    } while ($true)
}

# ─── Show-IndividualActionsSubmenu ────────────────────────────────────────────
function Show-IndividualActionsSubmenu {
    <#
    .SYNOPSIS
        Submenu [A] con las acciones individuales del PCTk v1. No se mostraban
        antes desde el menu principal porque competian con los perfiles, pero
        siguen siendo utiles cuando el operador quiere correr SOLO una accion.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject] $MachineProfile
    )

    # #72: el submenu es una tabla (Get-IndividualActionSpec): de ahi salen las
    # filas, el despacho y las teclas que vuelven (Salida = 'Vuelve': B, y X oculta).
    $menuSpec = Get-IndividualActionSpec
    [object[]] $rows = ConvertTo-PctkMenuRows -Spec $menuSpec
    $script:PctkBannerProfile = $MachineProfile   # ver nota en Show-MainMenu (no GetNewClosure)
    [scriptblock] $renderHeader = { Clear-Host; Show-MachineBanner -MachineProfile $script:PctkBannerProfile }

    do {
        [string] $choice = Read-PctkMenuChoice -Rows $rows -RenderHeader $renderHeader

        # Enter vacio = re-mostrar el submenu
        if ([string]::IsNullOrEmpty($choice)) { continue }

        $entry = Get-PctkMenuEntry -Spec $menuSpec -Choice $choice
        if ($null -ne $entry -and [string] $entry.Salida -eq 'Vuelve') { return }

        try {
            Invoke-IndividualActionDispatch -Choice $choice -MachineProfile $MachineProfile
        }
        catch { Write-DispatchCrash -ErrorRecord $_ -Choice $choice -MenuLabel 'submenu [A]' }
        Write-Host ''
        Read-Host '  [Enter] para continuar' | Out-Null
    }
    while ($true)
}

# ─── Invoke-IndividualActionDispatch ──────────────────────────────────────────
function Invoke-IndividualActionDispatch {
    <#
    .SYNOPSIS
        Despacha una tecla del submenu [A] desde la tabla (Get-IndividualActionSpec):
        busca la entrada por Tecla (sin importar mayusculas) e invoca su Accion.
        Sin entrada, o una entrada sin Accion (las que vuelven) -> "Opcion
        invalida.". Cada handler usa el JobManager (Start-* / Wait-ToolkitJobs)
        para correr async y mostrar el resumen al final.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Choice,
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile
    )

    $entry = Get-PctkMenuEntry -Spec (Get-IndividualActionSpec) -Choice $Choice
    if ($null -eq $entry -or $null -eq $entry.Accion) {
        Write-PctkErr '  Opcion invalida.'
        return
    }
    & $entry.Accion $MachineProfile
}

# ─── Invoke-ApplyAutoProfile (handler [1] del menu principal) ────────────────
function Invoke-ApplyAutoProfile {
    <#
    .SYNOPSIS
        Receta rapida: paso 8 del service guiado (#136; hasta ahi era el [1] del
        menu principal). Muestra selector de use-case, carga la receta
        segun el tier detectado, pide confirmacion y ejecuta Invoke-AutoProfile.
        Separacion UI/orquestacion: este handler NO hace las mutaciones — se las delega
        al engine (ProfileEngine.ps1).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile
    )

    [string] $detectedTier = 'Mid'
    [object] $tierProp = $MachineProfile.PSObject.Properties['Tier']
    if ($null -ne $tierProp) { $detectedTier = [string]$tierProp.Value }

    Write-PctkActionTitle 'APLICAR PERFIL AUTOMATICO'
    Write-PctkWarn ("  Tier detectado: {0}" -f $detectedTier)
    Write-Host ''
    Write-Host '  [1]  Generic         (PC de servicio sin contexto claro)'
    Write-Host '  [2]  Work            (oficina/estudio: Office/Outlook/Teams, browser, impresion)'
    Write-Host '  [3]  Multimedia      (streaming: series/deportes/peliculas, Game Pass casual)'
    Write-Host '  [B]  Volver'
    Write-Host ''
    [string] $ucChoice = (Read-Host '  Selecciona').Trim().ToUpperInvariant()

    [string] $useCase = ''
    switch ($ucChoice) {
        'B'     { return }
        '1'     { $useCase = 'generic' }
        '2'     { $useCase = 'work' }
        '3'     { $useCase = 'multimedia' }
        default { Write-PctkErr '  Opcion invalida.'; return }
    }

    # ── Cargar receta para el use-case (v2.0: sin tier en el path) ────────────
    [string] $profPath = Get-AutoProfilePath -UseCase $useCase

    [string] $auditAction = ('Profile.Apply.' + (([string]$useCase).Substring(0,1).ToUpperInvariant() + ([string]$useCase).Substring(1)))

    [PSCustomObject] $profile = $null
    try {
        $profile = Import-AutoProfile -Path $profPath
    } catch {
        Write-PctkErr ("  [!] No se pudo cargar la receta: {0}" -f $_.Exception.Message)
        Write-ActionAudit -Action $auditAction -Status 'Failed' -Summary $_.Exception.Message
        return
    }

    # ── Preview + Confirm ─────────────────────────────────────────────────────
    [string[]] $previewLines = Get-AutoProfilePreviewLines -Profile $profile -MachineProfile $MachineProfile
    [string] $useCaseLabel = ([string]$useCase).Substring(0,1).ToUpperInvariant() + ([string]$useCase).Substring(1)
    if (-not (Confirm-Action -Title ('Aplicar perfil {0} ({1})?' -f $useCaseLabel, $detectedTier) -Lines $previewLines)) {
        Write-ActionAudit -Action $auditAction -Status 'Cancelled'
        return
    }

    # ── Identificador de cliente ──────────────────────────────────────────────
    Write-Host ''
    [string] $rawSlug = (Read-Host '  Identificador del cliente (ej. juan-perez, Enter para autogenerar)').Trim()
    [string] $clientSlug = ''
    if ([string]::IsNullOrWhiteSpace($rawSlug)) {
        $clientSlug = 'cliente-' + $env:COMPUTERNAME.ToLowerInvariant()
    } else {
        $clientSlug = $rawSlug.ToLowerInvariant()
        $clientSlug = $clientSlug -replace '\s+', '-'
        $clientSlug = $clientSlug -replace '[^a-z0-9-]', ''
        $clientSlug = ($clientSlug -replace '-{2,}', '-').Trim('-')
        if ([string]::IsNullOrWhiteSpace($clientSlug)) {
            $clientSlug = 'cliente-' + $env:COMPUTERNAME.ToLowerInvariant()
        }
    }
    Write-PctkHint ("  Cliente: {0}" -f $clientSlug)

    # ── Gate Restore Point ────────────────────────────────────────────────────
    [bool] $createRp = Confirm-Action `
        -Title 'Crear Restore Point automaticamente?' `
        -Lines @(
            'Crea un punto de restauracion de Windows antes de aplicar la receta.',
            'Permite revertir los cambios con System Restore si algo sale mal.',
            'Recomendado para la mayoria de los servicios.'
        ) `
        -DefaultYes:$true

    # ── Ejecutar pipeline ─────────────────────────────────────────────────────
    Write-Host ''
    Write-PctkWork '  Iniciando pipeline...'
    $result = Invoke-AutoProfile `
        -Profile       $profile `
        -MachineProfile $MachineProfile `
        -ClientSlug    $clientSlug `
        -SkipRestorePoint:(-not $createRp) `
        -ShowProgress

    # ── Mostrar resumen final ─────────────────────────────────────────────────
    Write-Host ''
    [string] $statusKind = switch ($result.Status) {
        'Success' { 'ok'   }
        'Partial' { 'warn' }
        default   { 'err'  }
    }
    Write-PctkLine ('  === Resultado: {0} | Duracion: {1}s ===' -f $result.Status, $result.DurationSec) $statusKind

    [object] $crDir = $result.ClientRun.PSObject.Properties['Dir']
    if ($null -ne $crDir -and -not [string]::IsNullOrWhiteSpace([string]$crDir.Value)) {
        Write-PctkWork ('  Carpeta de run: {0}' -f [string]$crDir.Value)
    }
}

# ─── Invoke-NamedProfileMenu (handler [2] — receta nombrada / gaming) ─────────
function Invoke-NamedProfileMenu {
    <#
    .SYNOPSIS
        Submenu de recetas nombradas (Stage 4): Nueva / Cargar / Reaplicar
        ultima. Reusa Confirm-Action, prompt de cliente y gate RP (mismo patron
        que Invoke-ApplyAutoProfile). Invoke-NamedProfile escribe la entrada de
        audit consolidada; aca solo se auditan Cancelled/Failed.
    .NOTES
        #72: el submenu es una tabla (Get-NamedProfileSpec): de ahi salen las filas
        y el despacho. De un solo disparo, sin pausa propia (la pone el menu
        principal). Las opciones son Invoke-NamedProfileNew e
        Invoke-NamedProfileLoad (-Reapply).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile
    )

    $menuSpec = Get-NamedProfileSpec
    $script:PctkBannerProfile = $MachineProfile   # ver nota en Show-MainMenu (no GetNewClosure)
    [scriptblock] $npRenderHeader = { Clear-Host; Show-MachineBanner -MachineProfile $script:PctkBannerProfile }
    [string] $c = Read-PctkMenuChoice -Rows (ConvertTo-PctkMenuRows -Spec $menuSpec) -RenderHeader $npRenderHeader

    $entry = Get-PctkMenuEntry -Spec $menuSpec -Choice $c
    if ($null -eq $entry) {
        Write-PctkErr '  Opcion invalida.'
        return
    }
    if ([string] $entry.Salida -eq 'Vuelve') { return }
    & $entry.Accion $MachineProfile
}

# Helpers de la receta nombrada ([2]). Antes vivian adentro de
# Invoke-NamedProfileMenu; con las opciones en funciones propias (#72) pasan a
# nivel de archivo.
function script:_Np_ClientSlug {
    [string] $raw = (Read-Host '  Identificador del cliente (Enter para autogenerar)').Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { return 'cliente-' + $env:COMPUTERNAME.ToLowerInvariant() }
    [string] $s = $raw.ToLowerInvariant()
    $s = $s -replace '\s+', '-'
    $s = $s -replace '[^a-z0-9-]', ''
    $s = ($s -replace '-{2,}', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($s)) { return 'cliente-' + $env:COMPUTERNAME.ToLowerInvariant() }
    return $s
}
function script:_Np_RpGate {
    return (Confirm-Action -Title 'Crear Restore Point automaticamente?' -Lines @(
        'Crea un punto de restauracion antes de aplicar la receta.',
        'Permite revertir con System Restore si algo sale mal.',
        'Recomendado.') -DefaultYes:$true)
}
function script:_Np_ShowResult($r) {
    [string] $st = if ($null -ne $r -and $r.PSObject.Properties['NamedStatus']) { [string]$r.NamedStatus }
                   elseif ($null -ne $r -and $r.PSObject.Properties['Status']) { [string]$r.Status }
                   else { 'Unknown' }
    [string] $npKind = switch ($st) { 'Success' { 'ok' } 'Partial' { 'warn' } default { 'err' } }
    Write-Host ''
    Write-PctkLine ('  === Resultado receta nombrada: {0} ===' -f $st) $npKind
    if ($null -ne $r -and $r.PSObject.Properties['RebootNeeded'] -and [bool]$r.RebootNeeded) {
        Write-PctkWarn '  [i] Requiere REINICIO para efecto pleno (HVCI/HAGS).'
    }
    if ($null -ne $r -and $r.PSObject.Properties['ClientRun'] -and $null -ne $r.ClientRun) {
        [object] $d = $r.ClientRun.PSObject.Properties['Dir']
        if ($null -ne $d -and -not [string]::IsNullOrWhiteSpace([string]$d.Value)) {
            Write-PctkWork ('  Carpeta de run: {0}' -f [string]$d.Value)
        }
    }
}

function Invoke-NamedProfileNew {
    <#
    .SYNOPSIS
        [2][1] Nueva receta: editor (con o sin preset gaming), preview, guardar y,
        si el operador quiere, aplicarla en el acto.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile
    )

    [bool] $useGamingPreset = [bool] (Confirm-Action -Title 'Usar preset gaming HW-smart? (pre-llena los toggles segun tu hardware; podes sobreescribir cada uno)' -DefaultYes:$true)
    [PSCustomObject] $prof = New-NamedProfileInteractive -MachineProfile $MachineProfile -UseGamingPreset:$useGamingPreset
    [string[]] $lines = Get-NamedProfilePreviewLines -Profile $prof -MachineProfile $MachineProfile
    if (-not (Confirm-Action -Title ("Guardar receta '{0}'?" -f [string]$prof._name) -Lines $lines)) {
        Write-ActionAudit -Action 'Profile.Apply.Named' -Status 'Cancelled'
        return
    }
    [string] $slug = (Read-Host '  Nombre de archivo (slug, ej. pc-carlos-cs2)').Trim()
    [string] $path = Save-NamedProfile -Profile $prof -Slug $slug
    Write-PctkOk ('  [OK] Guardada: {0}' -f $path)
    if (Confirm-Action -Title 'Aplicar la receta ahora?' -DefaultYes:$true) {
        [string] $cs = _Np_ClientSlug
        [bool]   $rp = _Np_RpGate
        Write-Host ''
        Write-PctkWork '  Iniciando pipeline (core + gaming_tweaks)...'
        $r = Invoke-NamedProfile -Profile $prof -MachineProfile $MachineProfile `
            -ClientSlug $cs -SourcePath $path -SkipRestorePoint:(-not $rp) -ShowProgress
        _Np_ShowResult $r
    }
}

function Invoke-NamedProfileLoad {
    <#
    .SYNOPSIS
        [2][2] Cargar existente (elegir de la lista) o, con -Reapply, [2][3]
        Reaplicar ultima (la de _last_applied mas reciente, headless).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile,
        [switch] $Reapply
    )

    [object[]] $list = @(Get-NamedProfileList)
    if ($Reapply) { $list = @($list | Where-Object { -not $_.IsSample }) }
    if ($list.Count -eq 0) {
        Write-PctkWarn '  No hay recetas nombradas guardadas.'
        return
    }

    [PSCustomObject] $sel = $null
    if ($Reapply) {
        # Reaplicar ultima: la de _last_applied mas reciente; si ninguna se
        # aplico, la de archivo mas nuevo.
        [object[]] $applied = @($list | Where-Object { $null -ne $_.LastApplied -and -not [string]::IsNullOrWhiteSpace([string]$_.LastApplied) })
        if ($applied.Count -gt 0) {
            $sel = ($applied | Sort-Object { [string]$_.LastApplied } -Descending | Select-Object -First 1)
        } else {
            $sel = ($list | Sort-Object { (Get-Item -LiteralPath $_.Path).LastWriteTime } -Descending | Select-Object -First 1)
        }
        Write-PctkWork ('  Ultima receta: {0}  (last_applied: {1})' -f $sel.Name, $(if ($sel.LastApplied) { $sel.LastApplied } else { 'nunca' }))
    } else {
        Write-Host ''
        for ($i = 0; $i -lt $list.Count; $i++) {
            [string] $tag = if ($list[$i].IsSample) { '  [fixture]' } else { '' }
            Write-Host ('  [{0}] {1}{2}' -f ($i + 1), $list[$i].Name, $tag)
        }
        Write-Host ''
        [string] $pick = (Read-Host '  Numero de receta').Trim()
        [int] $idx = 0
        if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $list.Count) {
            Write-PctkErr '  Seleccion invalida.'
            return
        }
        $sel = $list[$idx - 1]
    }

    [PSCustomObject] $prof = $null
    try {
        $prof = Import-NamedProfile -Path $sel.Path
    } catch {
        Write-PctkErr ('  [!] No se pudo cargar: {0}' -f $_.Exception.Message)
        Write-ActionAudit -Action 'Profile.Apply.Named' -Status 'Failed' -Summary $_.Exception.Message
        return
    }

    [string[]] $lines = Get-NamedProfilePreviewLines -Profile $prof -MachineProfile $MachineProfile
    if (-not (Confirm-Action -Title ("Aplicar receta '{0}'?" -f [string]$prof._name) -Lines $lines)) {
        Write-ActionAudit -Action 'Profile.Apply.Named' -Status 'Cancelled'
        return
    }

    [string] $cs = _Np_ClientSlug
    Write-Host ''
    Write-PctkWork '  Iniciando pipeline (core + gaming_tweaks)...'
    if ($Reapply) {
        # Reaplicar = headless (prereq #3): -Unattended evita que la falla
        # dura de RP cuelgue. RP igual se intenta (no -SkipRestorePoint).
        $r = Invoke-NamedProfile -Profile $prof -MachineProfile $MachineProfile `
            -ClientSlug $cs -SourcePath $sel.Path -Unattended
    } else {
        [bool] $rp = _Np_RpGate
        $r = Invoke-NamedProfile -Profile $prof -MachineProfile $MachineProfile `
            -ClientSlug $cs -SourcePath $sel.Path -SkipRestorePoint:(-not $rp) -ShowProgress
    }
    _Np_ShowResult $r
}
