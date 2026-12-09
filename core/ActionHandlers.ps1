Set-StrictMode -Version Latest

# â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•
#  ActionHandlers - los handlers de las acciones individuales [A][1]-[19]
# â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•â•
# #26 Parte B: salieron de core/Router.ps1, que era el unico god-file del repo
# (2.737 LOC, 42 funciones, 15% del codigo). El Router se quedo con lo que es:
# render de menu + dispatch. Aca viven los handlers que ese dispatch invoca.
#
# NO hay cambio de comportamiento: las funciones se movieron TAL CUAL, sin
# tocarles una linea. main.ps1 dot-sourcea todos los .ps1 de core/ a nivel de
# script (Get-ChildItem ordenado por nombre), asi que este archivo se carga solo
# sin tocar el cargador, y las funciones quedan en el MISMO scope que antes.
#
# QUE se movio: los 19 Invoke-Action* mas sus tres ayudantes propios
# (Show-OrphanModuleResult, Show-RecoveryKeysOnScreen, Invoke-EncryptionGate).
#
# QUE NO: Confirm-Action y Write-ActionAudit. Estos handlers las usan en cada
# accion, pero tambien las usa el resto del Router: se quedaron alla y se ven
# igual porque el dot-source de main.ps1 comparte el scope.
#
# POR QUE el corte era seguro: el bloque no usaba NINGUNA variable $script:
# (verificado antes de mover). La unica del Router, $script:PctkBannerProfile,
# vive fuera de este bloque y se quedo alla.
# ─── Action handlers (Stage 1 C6) ─────────────────────────────────────────────
# Cada handler es defensivo (try/catch) y reporta success/failure de manera
# uniforme. Audit log per-action se distribuye en C7.

function Invoke-ActionDebloat {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    [string[]] $bloatList = @(
        'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc',
        'Spooler (cola de impresion)', 'PrintNotify', 'Fax', 'WMPNetworkSvc',
        'RemoteRegistry', 'RemoteAccess', 'DiagTrack (telemetria)', 'dmwappushservice'
    )
    if (-not (Confirm-Action -Title 'Aplicar Debloat: deshabilitar 12 servicios bloat?' -Lines @(
        ($bloatList -join ', '),
        'Reversible: Set-Service -Name <X> -StartupType Automatic; Start-Service <X>',
        'OJO con Spooler/PrintNotify si imprimis desde esta PC.'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Debloat' -Status 'Cancelled'
        return
    }

    Write-ActionAudit -Action 'Debloat' -Status 'Started'
    Write-PctkWork '  Deshabilitando servicios bloat...'
    $job = Start-DebloatProcess
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Debloat' -TimeoutSeconds 120)[0]
    if ($null -eq $r) {
        Write-PctkWarn '  [!] Sin resultado.'
        Write-ActionAudit -Action 'Debloat' -Status 'Failed' -Summary 'No result'
        return
    }
    Write-PctkWork ('  Servicios objetivo: {0}' -f $r.TotalTargeted)
    Write-PctkOk ('    [OK]            Deshabilitados ahora:   {0}' -f $r.Disabled)
    Write-PctkHint ('    [SKIP]          Ya estaban disabled:    {0}' -f $r.AlreadyDisabled)
    Write-PctkHint ('    [SKIP]          No existen en sistema:  {0}' -f $r.Skipped)
    Write-PctkLine ('    [FAIL]          Errores:                {0}' -f $r.Failed) $(if ($r.Failed -gt 0) { 'warn' } else { 'hint' })
    if ($r.SkippedNames.Count -gt 0) {
        Write-PctkHint ('  Omitidos (no existen): {0}' -f ($r.SkippedNames -join ', '))
    }
    if ($r.Errors.Count -gt 0) {
        Write-PctkWarn '  Errores:'
        foreach ($e in $r.Errors) { Write-PctkHint ('    - {0}' -f $e) }
    }
    # Mostrar COMO revertir, con el StartType real que tenia cada servicio. Antes
    # el preview decia generico "volver a Automatic", que para Spooler/RemoteRegistry
    # es adivinar. Esto sale del rollback capturado por Disable-BloatServices.
    if ($r.PSObject.Properties['Rollback'] -and @($r.Rollback).Count -gt 0) {
        Write-Host ''
        Write-PctkHint '  Para revertir (estado exacto que tenia cada uno):'
        foreach ($rb in $r.Rollback) {
            Write-PctkValue ('    {0}' -f $rb.RestoreCommand)
        }
        Write-PctkHint '  (tambien queda en el audit log, dentro del ZIP del cierre)'
    }
    Write-ActionAudit -Action 'Debloat' -Status 'Success' -Summary ('Disabled={0} AlreadyDisabled={1} Skipped={2} Failed={3}' -f $r.Disabled, $r.AlreadyDisabled, $r.Skipped, $r.Failed) -Details $r
}

function Invoke-ActionCleanup {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-PctkValue '  [P]review (escanea sin borrar)  /  [R]un (borra)  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($sub -eq 'P') {
        Write-ActionAudit -Action 'Cleanup.Preview' -Status 'Started'
        Write-PctkWork '  Escaneando rutas de limpieza...'
        $job = Start-CleanupPreviewJob
        $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Escaneo temporales' -TimeoutSeconds 180)[0]
        if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Cleanup.Preview' -Status 'Failed'; return }
        Write-PctkOk ('  Total a liberar: {0} MB ({1} GB)' -f $r.TotalMB, $r.TotalGB)
        foreach ($f in $r.Folders) {
            Write-PctkValue ('    {0,-50}  {1,8} MB' -f $f.Label, $f.SizeMB)
        }
        Write-ActionAudit -Action 'Cleanup.Preview' -Status 'Success' -Summary ('Estimate {0} MB' -f $r.TotalMB) -Details $r
        return
    }
    if ($sub -eq 'R') {
        # Confirmacion obligatoria: este es el unico path del toolkit que borra
        # archivos del usuario de forma IRREVERSIBLE (no va a la papelera), y
        # hasta 2026-07-25 no pedia confirmacion -- todas las demas acciones
        # destructivas (debloat, apps, disco, BitLocker) si lo hacen.
        if (-not (Confirm-Action -Title 'Borrar temporales y caches? (NO va a la papelera)' -Lines @(
            'Windows: Temp, Prefetch, SoftwareDistribution\Download',
            'Temp de TODOS los perfiles de usuario de esta PC',
            'Caches de Chrome / Edge / Brave / Opera / Firefox (todos los perfiles)',
            'IRREVERSIBLE: se borra directo, sin papelera',
            'Tip: [P]review primero para ver cuanto espacio libera'
        ) -DefaultYes:$false)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'Cleanup.Run' -Status 'Cancelled'
            return
        }
        Write-ActionAudit -Action 'Cleanup.Run' -Status 'Started'
        Write-PctkWork '  Limpiando temporales y caches...'
        $job = Start-CleanupProcess
        $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Limpieza de disco' -TimeoutSeconds 300)[0]
        if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Cleanup.Run' -Status 'Failed'; return }
        Write-PctkOk ('  [OK] Liberado: {0} MB ({1} GB)  |  Errores: {2}' -f $r.FreedMB, $r.FreedGB, $r.SoftErrors)
        Write-ActionAudit -Action 'Cleanup.Run' -Status 'Success' -Summary ('Freed {0} MB' -f $r.FreedMB) -Details $r
        return
    }
}

function Invoke-ActionMaintenance {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    Write-PctkWarn '  DISM + SFC toma 10-20 minutos. Confirma [S/n]:'
    [string] $ans = (Read-Host).Trim().ToUpperInvariant()
    if ($ans -ne 'S' -and $ans -ne '') { Write-PctkHint '  Cancelado.'; Write-ActionAudit -Action 'Maintenance' -Status 'Cancelled'; return }
    Write-ActionAudit -Action 'Maintenance' -Status 'Started'
    Write-PctkWork '  Ejecutando DISM RestoreHealth + SFC scannow...'
    $job = Start-MaintenanceProcess
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'DISM + SFC' -TimeoutSeconds 1800)[0]
    if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Maintenance' -Status 'Failed'; return }
    Write-PctkOk ('  [OK] DISM exit={0}  SFC exit={1}' -f $r.DismExitCode, $r.SfcExitCode)
    Write-ActionAudit -Action 'Maintenance' -Status 'Success' -Summary ('DISM={0} SFC={1}' -f $r.DismExitCode, $r.SfcExitCode)
}

function Invoke-ActionRestorePoint {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    Write-ActionAudit -Action 'RestorePoint' -Status 'Started'
    Write-PctkWork '  Creando punto de restauracion...'
    $job = Start-RestorePointProcess
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Restore Point' -TimeoutSeconds 180)[0]
    if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'RestorePoint' -Status 'Failed'; return }

    if ($r.Success) {
        Write-PctkOk ('  [OK] {0}' -f $r.Message)
        if ($r.Bypassed) {
            Write-PctkHint '  (Cooldown bypaseado via registry temporal)'
        }
        Write-ActionAudit -Action 'RestorePoint' -Status 'Success' -Summary $r.Message -Details $r
        return
    }

    # Caso cooldown: mostrar info del RP existente y ofrecer bypass.
    if ($r.PSObject.Properties['CooldownActive'] -and $r.CooldownActive -and $null -ne $r.LatestRp) {
        Write-PctkWarn ('  [!] Cooldown activo: ya hay un RP reciente.')
        Write-PctkHint ('       Ultimo RP: "{0}" creado hace {1} horas (SequenceNumber={2})' -f $r.LatestRp.Description, $r.LatestRp.HoursAgo, $r.LatestRp.SequenceNumber)
        Write-PctkHint ('       CreationTime: {0}' -f $r.LatestRp.CreationTime)
        Write-Host ''
        if (Confirm-Action -Title 'Forzar creacion de RP nuevo? (bypass cooldown via registry temporal)' -Lines @(
            'Va a modificar HKLM\...\SystemRestore\SystemRestorePointCreationFrequency=0 temporalmente',
            'Despues de crear el RP, el registry se restaura al valor previo',
            'El RP existente queda intacto, se suma uno nuevo'
        ) -DefaultYes $false) {
            Write-PctkWork '  Forzando nuevo RP...'
            $bypassJob = Start-RestorePointProcess -BypassCooldown
            $r2 = (Invoke-JobWithProgress -Jobs @($bypassJob) -Activity 'Restore Point bypass' -TimeoutSeconds 180)[0]
            if ($null -ne $r2 -and $r2.Success) {
                Write-PctkOk ('  [OK] {0}  (bypass aplicado)' -f $r2.Message)
                Write-ActionAudit -Action 'RestorePoint' -Status 'Success' -Summary 'Created with bypass' -Details $r2
            } else {
                [string] $em = if ($null -ne $r2) { $r2.Message } else { 'sin resultado' }
                Write-PctkWarn ('  [!] Bypass fallo: {0}' -f $em)
                Write-ActionAudit -Action 'RestorePoint' -Status 'Failed' -Summary ('Bypass failed: ' + $em)
            }
        } else {
            Write-PctkHint '  OK, te quedas con el RP existente como fallback.'
            Write-ActionAudit -Action 'RestorePoint' -Status 'Cancelled' -Summary 'Cooldown - operator kept existing RP' -Details $r
        }
        return
    }

    # Cualquier otro fallo (System Restore disabled, etc.)
    [string] $msg = if ($r.PSObject.Properties['Reason']) { $r.Reason } else { $r.Message }
    Write-PctkWarn ('  [!] {0}' -f $msg)
    Write-ActionAudit -Action 'RestorePoint' -Status 'Failed' -Summary $msg
}

function Invoke-ActionNetwork {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-Host '  [D]iagnostico (read-only)  /  [O]ptimizar  /  [T]est de latencia (bufferbloat)  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($sub -eq 'D') {
        Write-ActionAudit -Action 'Network.Diagnostics' -Status 'Started'
        Write-PctkWork '  Recopilando diagnostico de red...'
        $job = Start-NetworkDiagnosticsProcess
        $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Diagnostico de red' -TimeoutSeconds 60)[0]
        if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Network.Diagnostics' -Status 'Failed'; return }
        Write-Host ('  TCP AutoTuning : {0}{1}' -f $r.TcpAutoTuning, $(if ($r.TcpAutoTuning -ieq 'normal') { '   (default correcto)' } else { '' }))
        Write-Host ('  Ping idle      : {0} ms (8.8.8.8)' -f $r.PingMs)
        if ($r.PSObject.Properties['NetworkThrottlingIndex']) {
            Write-Host ('  NetThrottlIdx  : {0}   (cambiarlo NO mejora gaming - mito)' -f $r.NetworkThrottlingIndex)
        }
        foreach ($a in $r.Adapters) {
            [string] $drv = ''
            if ($a.PSObject.Properties['DriverVersion'] -and $a.DriverVersion) {
                $drv = '  driver ' + $a.DriverVersion + $(if ($a.PSObject.Properties['DriverDate'] -and $a.DriverDate) { ' (' + $a.DriverDate + ')' } else { '' })
            }
            Write-Host ('  Adapter        : {0,-22} {1,-12} [{2}]{3}' -f $a.Name, $a.LinkSpeed, $a.MediaType, $drv)
            if ($a.PSObject.Properties['LinkSuspect'] -and $a.LinkSuspect) {
                Write-PctkWarn '    [!] link bajo (<=100 Mbps en Ethernet) - revisar cable/puerto'
            }
            if ($a.PSObject.Properties['Eee'] -and $a.Eee -ne 'n/d') {
                Write-Host ('    EEE/ahorro   : {0}{1}' -f $a.Eee, $(if ($a.Eee -eq 'on') { '  (apagable con [O])' } else { '' }))
            }
            if ($a.PSObject.Properties['InterruptModeration'] -and $a.InterruptModeration -ne 'n/d') {
                Write-Host ('    Int.Moderat. : {0}  (dejar asi; deshabilitar puede empeorar el DPC)' -f $a.InterruptModeration)
            }
            if ($a.PSObject.Properties['SpeedDuplex'] -and $a.SpeedDuplex) {
                Write-Host ('    Duplex       : {0}' -f $a.SpeedDuplex)
            }
        }
        foreach ($k in $r.DnsServers.Keys) { Write-Host ('  DNS {0,-15}: {1}' -f $k, ($r.DnsServers[$k] -join ', ')) }
        Write-ActionAudit -Action 'Network.Diagnostics' -Status 'Success' -Summary ('Tuning={0} Ping={1}ms' -f $r.TcpAutoTuning, $r.PingMs) -Details $r
        return
    }
    if ($sub -eq 'O') {
        # Listar adapters fisicos detectados para preview
        # Filtrar por HardwareInterface (NIC real), no por PhysicalMediaType:
        # excluye VBox/ZeroTier que reportan 802.3 (hallazgo HW 2026-06-11).
        [string[]] $eligible = @(
            Get-NetAdapter -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface } |
                ForEach-Object { ('{0} ({1})' -f $_.Name, $_.PhysicalMediaType) }
        )
        [string[]] $previewLines = @(
            ('Adapters fisicos activos: {0}' -f $(if ($eligible.Count -gt 0) { $eligible -join ', ' } else { '(ninguno detectado)' })),
            'Va a deshabilitar en cada adapter (si aplica): EEE, Green Ethernet, PowerSavingMode, EnablePME, ULPMode',
            'TCP global: autotuninglevel=normal (skip si ya es normal), fastopen=enabled (best-effort)',
            'ipconfig /flushdns',
            'NO se tocan: NetworkThrottlingIndex ni Interrupt Moderation (mitos / pueden empeorar).',
            'Reversible manual: Device Manager > adapter > Advanced/Power Management.'
        )
        if (-not (Confirm-Action -Title 'Aplicar Network Optimize?' -Lines $previewLines)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'Network.Optimize' -Status 'Cancelled'
            return
        }
        Write-ActionAudit -Action 'Network.Optimize' -Status 'Started'
        Write-PctkWork '  Optimizando red (NIC power props + TCP global)...'
        $job = Start-NetworkProcess
        $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Optimizar red' -TimeoutSeconds 120)[0]
        if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Network.Optimize' -Status 'Failed'; return }
        if ($r.AdaptersOptimized.Count -eq 0) {
            Write-PctkWarn '  [i] No se encontraron adapters fisicos (802.3 Ethernet / Wi-Fi 802.11) para optimizar.'
            Write-PctkHint '      Esto es esperable en Windows Sandbox o VMs (solo tienen adapter virtual).'
        } else {
            foreach ($a in $r.AdaptersOptimized) {
                Write-Host ('  [{0}] {1}  changes={2}' -f $(if ($a.ChangesMade -gt 0) { 'OK' } else { '--' }), $a.Name, $a.ChangesMade)
            }
        }
        if ($r.PSObject.Properties['NetshIssues'] -and $r.NetshIssues.Count -gt 0) {
            foreach ($i in $r.NetshIssues) { Write-PctkWarn ('  [!] {0}' -f $i) }
        }
        Write-ActionAudit -Action 'Network.Optimize' -Status 'Success' -Summary ('{0} adapters' -f $r.AdaptersOptimized.Count) -Details $r
        return
    }
    if ($sub -eq 'T') {
        # Bufferbloat: PCTk mide el ping idle al gateway y DELEGA la medicion bajo
        # carga a waveform.com (el operador lee el grado). El bufferbloat vive en el
        # modem/router, no en la PC -> no se puede arreglar desde aca, solo medir/guiar.
        Write-ActionAudit -Action 'Network.Bufferbloat' -Status 'Started'
        Write-PctkWork '  Midiendo ping en reposo al gateway (~10s)...'
        $bb = Get-NetworkBufferbloat
        Write-Host ('  Gateway        : {0}' -f $bb.Gateway)
        Write-Host ('  Ping idle      : avg {0} ms / max {1} ms' -f $bb.IdleAvgMs, $bb.IdleMaxMs)

        # Estabilidad en reposo: cuanto salta la latencia SIN carga (max - avg).
        # Usa Get-BufferbloatGrade, que estaba escrita y testeada pero sin ningun
        # caller (el grado real lo tipeaba el operador a mano). La escala es de
        # delta de latencia, asi que aplicarla al spread idle es semanticamente
        # correcto -- NO seria correcto aplicarla al ping absoluto.
        # Esto NO reemplaza el test de waveform: una linea puede ser estable en
        # reposo y colapsar bajo carga. Es una senal previa, gratis y local.
        [int] $idleSpread = [int] ($bb.IdleMaxMs - $bb.IdleAvgMs)
        if ($idleSpread -ge 0) {
            [string] $spreadGrade = Get-BufferbloatGrade -DeltaMs $idleSpread
            Write-PctkLine ('  Estabilidad    : grado {0} en reposo (salto de {1} ms entre pico y promedio)' -f $spreadGrade, $idleSpread) $(
                switch ($spreadGrade) { 'A' { 'ok' } 'B' { 'hint' } 'C' { 'warn' } default { 'err' } }
            )
        }
        Write-Host ''
        Write-PctkHint '  El bufferbloat (latencia que sube cuando la red se satura) vive en el'
        Write-PctkHint '  modem/router, no en la PC. Lo mide bien waveform.com:'
        Write-Host ('    1) Abri {0}' -f $bb.WaveformUrl)
        Write-Host '    2) Apreta "Start Test", espera ~30s, y anota el GRADO (A a F).'
        Write-Host ''
        [string] $open = (Read-Host '  Abrir waveform en el navegador ahora? [S/n]').Trim().ToUpperInvariant()
        if ($open -ne 'N') {
            try { Start-Process $bb.WaveformUrl | Out-Null }
            catch { Write-PctkWarn ('  [!] No pude abrir el navegador: {0}. Abrilo a mano.' -f $_.Exception.Message) }
        }
        [string] $grade = (Read-Host '  Grado que leiste (A/B/C/D/F, Enter para saltar)').Trim().ToUpperInvariant()
        [string] $gradeFinal = if ($grade -match '^[ABCDF]$') { $grade } else { 'sin dato' }
        $bbResult = [PSCustomObject]@{
            Gateway   = $bb.Gateway
            IdleAvgMs = $bb.IdleAvgMs
            IdleMaxMs = $bb.IdleMaxMs
            Grade     = $gradeFinal
        }
        if ($gradeFinal -ne 'sin dato') {
            Write-Host ('  Bufferbloat    : grado {0} (medido en waveform)' -f $gradeFinal)
            if ($gradeFinal -eq 'C' -or $gradeFinal -eq 'D' -or $gradeFinal -eq 'F') {
                Write-PctkWarn '  [!] Bufferbloat alto -> conviene QoS/SQM en el modem (capa guia de modems).'
            } else {
                Write-PctkOk '  [OK] Bufferbloat bajo control.'
            }
        } else {
            Write-PctkHint '  Sin grado registrado (lo podes correr despues).'
        }
        Write-ActionAudit -Action 'Network.Bufferbloat' -Status 'Success' -Summary ('Idle avg {0}ms, grado {1}' -f $bb.IdleAvgMs, $gradeFinal) -Details $bbResult
        return
    }
}

function Invoke-ActionPerformance {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)

    [string] $defaultProfile = if ($MachineProfile.IsLowRam) { 'Full' } else { 'Balanced' }
    Write-Host ('  Perfiles disponibles: [B]alanced  [F]ull (max performance)  [R]estore (defaults)  [T]weaksOnly (sin visuales)')
    Write-PctkHint ('  Default sugerido segun tu hardware: {0}' -f $defaultProfile)
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    [string] $vp = switch ($sub) {
        'B' { 'Balanced' }
        'F' { 'Full' }
        'R' { 'Restore' }
        'T' { 'TweaksOnly' }
        default { '' }
    }
    if ([string]::IsNullOrWhiteSpace($vp)) { Write-PctkHint '  Opcion invalida o cancelada.'; return }

    # Mostrar plan de energia actual ANTES de tocar nada — el usuario lo necesita para revertir si no le gusta.
    [string] $currentPlanLabel = '(desconocido)'
    try {
        [string] $activeOut = (& powercfg /getactivescheme 2>&1) -join "`n"
        if ($activeOut -match ':\s*([0-9a-f-]{36})\s*\(([^)]+)\)') {
            $currentPlanLabel = ('{0}  (GUID: {1})' -f $Matches[2].Trim(), $Matches[1])
        }
    } catch { }

    [string] $targetPlanHint = if ($MachineProfile.IsLaptop) { 'Balanced (laptop con TDP locked)' } else { 'Ultimate Performance o High Performance (desktop)' }
    [string[]] $visualsDescription = @(switch ($vp) {
        'Balanced'   { @('Deshabilita animaciones, sombras, transparencias. Conserva ClearType, thumbnails, drag-fullwindow.') }
        'Full'       { @('Max Performance: TODO el efecto visual off. Equivale a "Adjust for best performance".') }
        'Restore'    { @('Restaura visuales a Windows defaults (efectos activos).') }
        'TweaksOnly' { @('NO toca visuales. Solo aplica system tweaks + power plan.') }
    })

    if (-not (Confirm-Action -Title ('Aplicar perfil Performance: {0}?' -f $vp) -Lines @(
        ('Plan de energia actual: {0}' -f $currentPlanLabel),
        ('Plan de energia objetivo: {0}' -f $targetPlanHint),
        ('Visuales: ' + ($visualsDescription -join ' / ')),
        'System tweaks: hibernacion off, SvcHost (si RAM<=8GB), shutdown timeout 2000ms, Game DVR off',
        'Reversible: re-correr con [R]estore para volver a defaults.',
        'Plan de energia previo se imprime al terminar (anotalo).'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Performance' -Status 'Cancelled' -Summary $vp
        return
    }

    Write-ActionAudit -Action 'Performance' -Status 'Started' -Summary ('Profile={0}' -f $vp)
    Write-PctkWork ('  Aplicando perfil {0} + power plan + system tweaks...' -f $vp)
    $job = Start-PerformanceProcess -VisualProfile $vp
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Rendimiento' -TimeoutSeconds 120)[0]
    if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Performance' -Status 'Failed'; return }
    if ($null -ne $r.Visuals)    { Write-Host ('  Visuales:  Success={0}  Applied={1}' -f $r.Visuals.Success, $r.Visuals.Applied.Count) }
    if ($null -ne $r.PowerPlan)  {
        Write-Host ('  PowerPlan: {0}  ({1})' -f $r.PowerPlan.PlanName, $r.PowerPlan.Reason)
        if (-not [string]::IsNullOrWhiteSpace($r.PowerPlan.PreviousName)) {
            Write-PctkHint ('             Plan previo: {0}  (GUID: {1})' -f $r.PowerPlan.PreviousName, $r.PowerPlan.PreviousGuid)
            Write-PctkHint ('             Para revertir: powercfg /setactive {0}' -f $r.PowerPlan.PreviousGuid)
        }
    }
    if ($null -ne $r.Tweaks)     { Write-Host ('  Tweaks:    Success={0}  Applied={1}' -f $r.Tweaks.Success, $r.Tweaks.Applied.Count) }
    Write-ActionAudit -Action 'Performance' -Status 'Success' -Summary $vp -Details $r
}

function Invoke-ActionDriverBackup {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile
    [string] $toolkitRoot = Split-Path -Parent $PSScriptRoot
    [string] $outDir = Join-Path $toolkitRoot 'output\driver_backup'
    Write-ActionAudit -Action 'Drivers.Backup' -Status 'Started'
    Write-PctkWork ('  Exportando drivers a {0}...' -f $outDir)
    $job = Start-DriverBackupJob -OutputRoot $outDir
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Backup drivers' -TimeoutSeconds 600)[0]
    if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Drivers.Backup' -Status 'Failed'; return }
    # #88: el resultado viene deserializado de un job y bajo StrictMode leer una
    # propiedad ausente tira PropertyNotFoundStrict. Se lee todo por PSObject.Properties.
    [bool]   $ok       = $false
    [int]    $exported = 0
    [int]    $total    = 0
    [string] $msg      = ''
    [string] $dest     = ''
    if ($r.PSObject.Properties['Success'])     { $ok = [bool] $r.Success }
    if ($r.PSObject.Properties['Exported'])    { $exported = [int] $r.Exported }
    if ($r.PSObject.Properties['Message'])     { $msg = [string] $r.Message }
    if ($r.PSObject.Properties['Destination']) { $dest = [string] $r.Destination }
    if ($r.PSObject.Properties['Total'])       { $total = [int] $r.Total } else { $total = $exported }
    if ($ok -and $exported -eq 0) {
        # 0 candidatos (Sandbox, o DISM sin respuesta): no hubo nada que exportar.
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = 'No se encontraron drivers de terceros para exportar.' }
        Write-PctkWarn ('  [!] {0}' -f $msg)
        Write-ActionAudit -Action 'Drivers.Backup' -Status 'Success' -Summary $msg -Details $r
    } elseif ($ok) {
        Write-PctkOk ('  [OK] {0} drivers exportados de {1} candidatos. {2}' -f $exported, $total, $msg)
        Write-PctkHint ('       {0}' -f $dest)
        Write-ActionAudit -Action 'Drivers.Backup' -Status 'Success' -Summary ('{0}/{1} drivers' -f $exported, $total) -Details $r
    } else {
        Write-PctkWarn ('  [!] {0}' -f $msg)
        Write-ActionAudit -Action 'Drivers.Backup' -Status 'Failed' -Summary $msg
    }
}

function Invoke-ActionApps {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile,
        # #77: mismo vocabulario que ProfileEngine. Desatendido = las apps cuyo unico
        # metodo abre una UI de desinstalacion NO se lanzan: quedan como "manual".
        [Parameter()] [switch] $Unattended
    )
    $null = $MachineProfile
    [bool] $showSysComp = $false   # #77: toggle [C], apagado por default

    Write-ActionAudit -Action 'Apps.List' -Status 'Started'
    Write-PctkWork '  Listando apps Win32 + UWP (puede tardar)...'
    $win32Job   = Start-Win32AppsJob
    $uwpJob     = Start-UwpAppsJob
    $jobResults = Invoke-JobWithProgress -Jobs @($win32Job, $uwpJob) -Activity 'Listado de apps' -TimeoutSeconds 180

    [PSCustomObject[]] $win32 = @()
    [PSCustomObject[]] $uwp   = @()
    if ($jobResults.Count -ge 1 -and $null -ne $jobResults[0]) { $win32 = @($jobResults[0]) }
    if ($jobResults.Count -ge 2 -and $null -ne $jobResults[1]) { $uwp   = @($jobResults[1]) }
    Write-ActionAudit -Action 'Apps.List' -Status 'Success' -Summary ('Win32={0} UWP={1}' -f $win32.Count, $uwp.Count)

    if ($win32.Count -eq 0 -and $uwp.Count -eq 0) {
        Write-PctkWarn '  Sin apps instaladas detectadas.'
        return
    }

    [string] $raw = ''
    while ($true) {
    # Build unified index list: Win32 first, UWP after (se rearma al alternar [C])
    $allApps = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($a in $win32) { $allApps.Add([PSCustomObject]@{ Type = 'Win32'; App = $a }) }
    foreach ($a in $uwp)   { $allApps.Add([PSCustomObject]@{ Type = 'UWP';   App = $a }) }

    Write-Host ''
    if ($win32.Count -gt 0) {
        Write-PctkWork ('  Win32 ({0}):' -f $win32.Count)
        for ([int] $i = 0; $i -lt $win32.Count; $i++) {
            $a = $win32[$i]
            [string] $nm  = ($a.Name -replace '[\r\n]', ' ')
            if ($nm.Length -gt 38) { $nm = $nm.Substring(0, 35) + '...' }
            [string] $ver = if (-not [string]::IsNullOrWhiteSpace($a.Version))   { $a.Version.Substring(0, [Math]::Min($a.Version.Length, 12)) }   else { '' }
            [string] $pub = if (-not [string]::IsNullOrWhiteSpace($a.Publisher)) { $a.Publisher.Substring(0, [Math]::Min($a.Publisher.Length, 28)) } else { '' }
            [string] $sysTag = if ($a.PSObject.Properties['IsSystemComponent'] -and $a.IsSystemComponent) { '  [componente del sistema]' } else { '' }
            Write-Host ('  [{0,3}] {1,-38}  {2,-12}  {3}{4}' -f $i, $nm, $ver, $pub, $sysTag)
        }
    }

    [int] $uwpOffset = $win32.Count
    if ($uwp.Count -gt 0) {
        Write-Host ''
        Write-PctkWork ('  UWP ({0}):' -f $uwp.Count)
        for ([int] $i = 0; $i -lt $uwp.Count; $i++) {
            $a       = $uwp[$i]
            [int]    $idx   = $uwpOffset + $i
            [string] $dn    = ($a.DisplayName -replace '[\r\n]', ' ')
            if ($dn.Length -gt 38) { $dn = $dn.Substring(0, 35) + '...' }
            [string] $msLbl = if ($a.IsMicrosoft) { '  (MS)' } else { '' }
            Write-Host ('  [{0,3}] {1}{2}' -f $idx, $dn, $msLbl)
        }
    }

    Write-Host ''
    Write-PctkHint ('  Total: {0} Win32 + {1} UWP = {2}. Numeros, lista (3,7), rango (4-8), [C] componentes del sistema: {3}, o V para volver:' -f $win32.Count, $uwp.Count, $allApps.Count, $(if ($showSysComp) { 'ON' } else { 'off' }))
    $raw = (Read-Host '  >').Trim()
    if ($raw.ToUpperInvariant() -eq 'C') {
        $showSysComp = -not $showSysComp
        Write-PctkWork ('  Componentes del sistema: {0}' -f $(if ($showSysComp) { 'ON' } else { 'off' }))
        $reload = (Invoke-JobWithProgress -Jobs @((Start-Win32AppsJob -IncludeSystemComponents:$showSysComp)) -Activity 'Listado de apps' -TimeoutSeconds 180)
        $win32 = @()
        if ($reload.Count -ge 1 -and $null -ne $reload[0]) { $win32 = @($reload[0]) }
        continue
    }
    break
    }
    if ([string]::IsNullOrWhiteSpace($raw) -or $raw.ToUpperInvariant() -eq 'V') { return }

    # Parse multi-selection: numeros sueltos, lista con coma/espacio, rangos N-M
    [string[]] $tokens = $raw -split '[,\s]+' | Where-Object { $_ -ne '' }
    [System.Collections.Generic.List[int]] $selIdx = [System.Collections.Generic.List[int]]::new()
    foreach ($tok in $tokens) {
        [int] $n = 0
        if ([int]::TryParse($tok, [ref] $n)) {
            if ($n -ge 0 -and $n -lt $allApps.Count) {
                if (-not $selIdx.Contains($n)) { $selIdx.Add($n) }
            } else {
                Write-PctkWarn ('  [!] "{0}" fuera de rango (0-{1}), ignorado.' -f $tok, ($allApps.Count - 1))
            }
        } elseif ($tok -match '^\d+-\d+$') {
            [string[]] $parts = $tok -split '-'
            [int] $from = [int] $parts[0]
            [int] $to   = [int] $parts[1]
            if ($from -gt $to) { [int] $tmp = $from; $from = $to; $to = $tmp }
            for ([int] $r = $from; $r -le $to; $r++) {
                if ($r -ge 0 -and $r -lt $allApps.Count) {
                    if (-not $selIdx.Contains($r)) { $selIdx.Add($r) }
                } else {
                    Write-PctkWarn ('  [!] Indice {0} fuera de rango (0-{1}), ignorado.' -f $r, ($allApps.Count - 1))
                }
            }
        } else {
            Write-PctkWarn ('  [!] "{0}" no valido, ignorado.' -f $tok)
        }
    }
    if ($selIdx.Count -eq 0) {
        Write-PctkHint '  Sin seleccion valida. Cancelado.'
        return
    }

    # Preview por app seleccionada
    Write-Host ''
    Write-PctkWork '  Preview:'
    [System.Collections.Generic.List[PSCustomObject]] $queue = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($idx in @($selIdx | Sort-Object)) {
        $entry = $allApps[$idx]
        if ($entry.Type -eq 'Win32') {
            $preview = Get-Win32UninstallPreview -App $entry.App
            [string] $appName = $entry.App.Name
        } else {
            $preview = Get-UwpUninstallPreview -App $entry.App
            [string] $appName = $entry.App.DisplayName
        }
        Write-PctkLine ('  [{0,3}] {1}' -f $idx, ($appName -replace '[\r\n]', ' ')) 'white'
        Write-PctkHint ('         Metodo:  {0}' -f $preview.MethodLabel)
        Write-PctkHint ('         Comando: {0}' -f $preview.CommandLine)
        if (-not $preview.Success) {
            Write-PctkWarn ('         AVISO:   {0}' -f $preview.Error)
        }
        $queue.Add([PSCustomObject]@{ Idx = $idx; Entry = $entry; Preview = $preview; AppName = $appName })
    }

    # Confirmacion unica — DefaultYes=$false (Enter = NO, seguro para PC de cliente)
    [string[]] $confirmLines = @($queue | ForEach-Object {
        [string]('{0} ({1}) via {2}' -f $_.AppName, $_.Entry.Type, $_.Preview.MethodLabel)
    })
    Write-Host ''
    if (-not (Confirm-Action -Title ('Desinstalar {0} app(s)?' -f $queue.Count) `
                             -Lines $confirmLines -DefaultYes $false)) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Apps.Uninstall' -Status 'Cancelled' -Summary ('Seleccion={0}' -f $queue.Count)
        return
    }

    # Desinstalar app por app
    Write-Host ''
    [int] $okCount   = 0
    [int] $failCount = 0
    [int] $rebootCount = 0
    [System.Collections.Generic.List[string]] $manualApps = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $queue) {
        if ($item.Entry.Type -eq 'Win32' -and -not $Unattended -and $item.Preview.Method -eq 'Interactive') {
            # #77: el desinstalador abre una UI y se espera sin timeout: avisar ANTES.
            Write-PctkWarn ('  [!] Se va a abrir el desinstalador de {0}; terminalo y volve.' -f $item.AppName)
        }
        Write-PctkLine ('  Desinstalando: {0}...' -f $item.AppName) 'work' -NoNewline
        if ($item.Entry.Type -eq 'Win32') {
            $r = Invoke-Win32Uninstall -App $item.Entry.App -Unattended:$Unattended
        } else {
            $r = Invoke-UwpUninstall -App $item.Entry.App
        }
        $rManual = ($null -ne $r.PSObject.Properties['ManualRequired'] -and $r.ManualRequired)
        $rReboot = ($null -ne $r.PSObject.Properties['RebootRequired'] -and $r.RebootRequired)
        if ($rManual) {
            $manualApps.Add([string] $item.AppName)
            Write-PctkWarn ' [manual] requiere desinstalacion manual'
            Write-ActionAudit -Action 'Apps.Uninstall' -Status 'Manual' `
                -Summary ('{0} via {1} [manual]' -f $item.AppName, $r.Method) -Details $r
        } elseif ($r.Success) {
            $okCount++
            if ($rReboot) {
                $rebootCount++
                Write-PctkOk ' [OK - reinicio pendiente]'
            } else {
                Write-PctkOk ' [OK]'
            }
            Write-ActionAudit -Action 'Apps.Uninstall' -Status 'Success' `
                -Summary ('{0} via {1} [{2}]' -f $item.AppName, $r.Method, $(if ($rReboot) { 'ok-reinicio' } else { 'ok' })) -Details $r
        } else {
            $failCount++
            Write-PctkErr (' [!] {0}' -f $r.Error)
            Write-ActionAudit -Action 'Apps.Uninstall' -Status 'Failed' `
                -Summary ('{0} via {1}' -f $item.AppName, $r.Method) -Details $r
        }
    }

    # Resumen + audit batch
    Write-Host ''
    Write-PctkLine ('  Resultado: {0} OK / {1} fallidas / {2} manuales' -f $okCount, $failCount, $manualApps.Count) $(if ($failCount -gt 0 -or $manualApps.Count -gt 0) { 'warn' } else { 'ok' })
    if ($manualApps.Count -gt 0) {
        Write-PctkWarn '  Requieren desinstalacion manual (no se lanzo su desinstalador):'
        foreach ($m in $manualApps) { Write-PctkHint ('    - {0}' -f $m) }
    }
    if ($rebootCount -gt 0) {
        Write-PctkWarn ('  [!] Hace falta REINICIAR la PC para terminar de desinstalar ({0} app(s) lo pidieron).' -f $rebootCount)
    }
    Write-ActionAudit -Action 'Apps.Uninstall.Batch' -Status 'Success' `
        -Summary ('OK={0} Failed={1} Manual={2} OkReinicio={3}' -f $okCount, $failCount, $manualApps.Count, $rebootCount)
}

function Invoke-ActionOosuGui {
    <#
    .SYNOPSIS
        Abre OOSU10 en su GUI para configurarlo a mano. Si no esta descargado,
        primero lo baja con el mismo mecanismo que [T] (Invoke-OOSUDownload ->
        Bootstrap-Tools.ps1 -ToolName shutup10). Lo usan el [A][9] O y el paso 5
        del service guiado (#136).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-ActionAudit -Action 'Privacy.OOSU10' -Status 'Started'
    if (-not (Test-ShutUp10Available)) {
        Write-PctkWork '  OOSU10 no esta descargado: bajandolo...'
        $dl = Invoke-OOSUDownload
        if (-not $dl.Success) {
            Write-PctkWarn ('  [!] No se pudo bajar OOSU10: {0}' -f $dl.Error)
            Write-ActionAudit -Action 'Privacy.OOSU10' -Status 'Failed' -Summary ('download_failed: {0}' -f $dl.Error)
            return
        }
        Write-ActionAudit -Action 'Privacy.OOSU.Download' -Status 'OK' -Summary $dl.ExePath
    }
    $r = Open-ShutUp10
    if ($r.Success) { Write-PctkOk ('  [OK] OOSU10 abierto: {0}' -f $r.Path); Write-ActionAudit -Action 'Privacy.OOSU10' -Status 'Success' -Summary $r.Path }
    else            { Write-PctkWarn ('  [!] {0}' -f $r.Error); Write-ActionAudit -Action 'Privacy.OOSU10' -Status 'Failed' -Summary $r.Error }
}

function Invoke-ActionPrivacy {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-Host '  Modo: [B]asic  [M]edium  [A]ggressive  [O]OSU10 GUI  [V]olver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    if ($sub -eq 'O') {
        # #136: el mismo helper que el paso 5 del service guiado (si falta, lo baja).
        Invoke-ActionOosuGui -MachineProfile $MachineProfile
        return
    }
    [string] $profile = switch ($sub) {
        'B' { 'Basic' }
        'M' { 'Medium' }
        'A' { 'Aggressive' }
        default { '' }
    }
    if ([string]::IsNullOrWhiteSpace($profile)) { return }

    [string[]] $profileDescription = @(switch ($profile) {
        'Basic' {
            @(
                'Telemetria (AllowTelemetry=0)',
                'Advertising ID off',
                'Bing en busqueda de inicio off',
                'Cortana consent off',
                'Feedback de Windows off',
                'Activity Feed off'
            )
        }
        'Medium' {
            @(
                'Todos los Basic',
                'Ubicacion global del sistema off',
                'Experiencias personalizadas con telemetria off',
                'Sugerencias en panel Inicio off',
                'Apps silenciosas instaladas por Microsoft off',
                'Actualizacion automatica de mapas off'
            )
        }
        'Aggressive' {
            @(
                'Todos los Medium',
                'OneDrive sync DESHABILITADO (policy) - OJO si usas OneDrive!',
                'Edge Startup Boost off',
                'Edge background mode off',
                'Consumer features de Windows off',
                'Tips y sugerencias de apps off',
                'Windows Error Reporting off'
            )
        }
    })
    Write-Host ''
    Write-PctkWarn '  [!] DEPRECATED: esta accion aplica tweaks privacy NATIVOS'
    Write-PctkWarn '       (registry hardcoded por el toolkit, NO mantenido upstream).'
    Write-PctkWarn '       Recomendado: [1] service guiado, paso 8 (receta rapida), que aplica'
    Write-PctkWarn '       OOSU10 con .cfg curadas (mantenido por el proyecto OOSU).'
    Write-Host ''
    [string] $depConfirm = (Read-Host '  Continuar con tweaks nativos igual? [s/N]').Trim().ToUpperInvariant()
    if ($depConfirm -ne 'S' -and $depConfirm -ne 'SI') {
        Write-PctkHint '  Cancelado (recomendado).'
        Write-ActionAudit -Action 'Privacy.Apply' -Status 'Cancelled' `
            -Summary ('DEPRECATED-skip: {0}' -f $profile)
        return
    }

    if (-not (Confirm-Action -Title ('Aplicar Privacy: perfil {0}?' -f $profile) -Lines $profileDescription)) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Privacy.Apply' -Status 'Cancelled' -Summary $profile
        return
    }

    Write-ActionAudit -Action 'Privacy.Apply' -Status 'Started' -Summary ('Profile={0}' -f $profile)
    Write-PctkWork ('  Aplicando perfil {0} (registry tweaks)...' -f $profile)
    $job = Start-PrivacyJob -Profile $profile
    $r = (Invoke-JobWithProgress -Jobs @($job) -Activity 'Privacidad' -TimeoutSeconds 120)[0]
    if ($null -eq $r) { Write-PctkWarn '  [!] Sin resultado.'; Write-ActionAudit -Action 'Privacy.Apply' -Status 'Failed'; return }
    Write-PctkOk ('  [OK] Aplicados: {0}  |  Errores: {1}' -f $r.Applied.Count, $r.Errors.Count)
    Write-ActionAudit -Action 'Privacy.Apply' -Status 'Success' -Summary ('{0}: Applied={1} Errors={2}' -f $profile, $r.Applied.Count, $r.Errors.Count) -Details $r
}

function Invoke-ActionStartup {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-ActionAudit -Action 'Startup.List' -Status 'Started'
    [int]  $toggleCount = 0
    [bool] $listed      = $false

    do {
        [object[]] $entriesRaw = @(Get-StartupEntries)
        if ($entriesRaw.Count -eq 0) {
            Write-PctkHint '  Sin entradas de inicio.'
            if (-not $listed) { Write-ActionAudit -Action 'Startup.List' -Status 'Success' -Summary '0 entries' }
            return
        }

        # Agrupar: ON primero, OFF despues. Where-Object preserva el orden de
        # deteccion dentro de cada grupo (estable; Sort-Object -Stable no existe en
        # PS5.1). El indice [i] que tipea el operador sigue mapeando a $entries.
        [object[]] $on  = @($entriesRaw | Where-Object { $_.Enabled })
        [object[]] $off = @($entriesRaw | Where-Object { -not $_.Enabled })
        [object[]] $entries = @($on + $off)
        [int] $onCount = $on.Count

        Write-PctkActionTitle ('INICIO DEL SISTEMA  ({0} entradas detectadas)' -f $entries.Count)
        for ([int] $i = 0; $i -lt $entries.Count; $i++) {
            if ($i -eq 0 -and $onCount -gt 0)            { Write-PctkSection ('  ACTIVAS  ({0})' -f $onCount) }
            if ($i -eq $onCount -and $off.Count -gt 0)   { Write-Host ''; Write-PctkSection ('  DESACTIVADAS  ({0})' -f $off.Count) }
            [PSCustomObject] $e = $entries[$i]
            [string] $state = if ($e.Enabled) { 'ON ' } else { 'OFF' }
            [string] $extra = if (-not $e.CanToggle) { '  (RunOnce - no editable)' } else { '' }
            [string] $desc  = Get-StartupDescription -Name ([string]$e.Name)
            [string] $descTag = if (-not [string]::IsNullOrEmpty($desc)) { '  - ' + $desc } else { '' }
            # fila coloreada por estado: habilitada = slate (normal), deshabilitada = dim.
            [string] $row = ('  [{0,3}] {1}  {2,-16}  {3}{4}{5}' -f $i, $state, $e.Location, $e.Name, $extra, $descTag)
            if ($e.Enabled) { Write-PctkValue $row } else { Write-PctkHint $row }
        }
        if (-not $listed) {
            Write-ActionAudit -Action 'Startup.List' -Status 'Success' -Summary ('{0} entries' -f $entries.Count)
            $listed = $true
        }
        Write-Host ''
        Write-PctkHint "  Indice/s (ej: 3  o  1,4  o  2-5)  |  S = desactivar las 'seguro apagar'  |  A = abrir Autoruns  |  V para volver:"
        [string] $raw = (Read-Host '  >').Trim().ToUpperInvariant()

        if ($raw -eq 'V' -or [string]::IsNullOrEmpty($raw)) { break }

        # A: abrir Autoruns (Sysinternals) para los casos que este menu no cubre.
        # Open-Autoruns estaba escrita y huerfana: el [T] baja el exe y nada lo
        # lanzaba, mientras el propio modulo sugeria "descargalo desde [T]".
        if ($raw -eq 'A') {
            $ar = Open-Autoruns
            if ($null -ne $ar -and $ar.PSObject.Properties['Success'] -and [bool]$ar.Success) {
                Write-PctkOk '  [OK] Autoruns abierto.'
                Write-ActionAudit -Action 'Startup.Autoruns' -Status 'Success'
            } else {
                [string] $arMsg = if ($null -ne $ar -and $ar.PSObject.Properties['Error']) { [string]$ar.Error } else { 'no disponible' }
                Write-PctkWarn ('  [!] No se pudo abrir Autoruns: {0}' -f $arMsg)
                Write-PctkHint  '      Bajalo primero desde [T] Herramientas externas.'
                Write-ActionAudit -Action 'Startup.Autoruns' -Status 'Failed' -Summary $arMsg
            }
            continue
        }

        # S: bulk auto-disable de las entradas ACTIVAS marcadas "seguro apagar"
        # (updaters/relanzadores de fondo). Conservador: solo lo tagged, con lista
        # + confirm. Reusa Set-StartupEntry (reversible). No toca opcional/dejar/desconocido.
        if ($raw -eq 'S') {
            [object[]] $safe = @($on | Where-Object { $_.CanToggle -and (Test-StartupSafeToDisable -Name ([string]$_.Name)) })
            if ($safe.Count -eq 0) {
                Write-PctkHint '  No hay entradas activas marcadas "seguro apagar".'
                continue
            }
            [string[]] $safeLines = @($safe | ForEach-Object {
                ('OFF  [{0}]  {1}  - {2}' -f $_.Location, $_.Name, (Get-StartupDescription -Name ([string]$_.Name)))
            })
            if (-not (Confirm-Action -Title ('Desactivar {0} actualizador(es)/relanzador(es) seguros?' -f $safe.Count) `
                                     -Lines $safeLines -DefaultYes $false)) {
                Write-PctkHint '  Cancelado.'
                continue
            }
            foreach ($entry in $safe) {
                [PSCustomObject] $r = Set-StartupEntry -Entry $entry -Enabled $false
                if ($r.Success) {
                    Write-PctkOk ('  [OK] {0} {1} -> OFF' -f $entry.Location, $entry.Name)
                    $toggleCount++
                    Write-ActionAudit -Action 'Startup.AutoDisable' -Status 'Success' `
                        -Summary ('{0} {1}' -f $entry.Location, $entry.Name) -Details $r
                } else {
                    Write-PctkErr ('  [!] {0}: {1}' -f $entry.Name, $r.Error)
                    Write-ActionAudit -Action 'Startup.AutoDisable' -Status 'Failed' `
                        -Summary ('{0} {1}' -f $entry.Location, $entry.Name) -Details $r
                }
            }
            continue
        }

        # Parsear seleccion: individual, lista o rango
        [int[]] $selRaw = @()
        foreach ($part in ($raw -split ',')) {
            [string] $p = $part.Trim()
            if ($p -match '^(\d+)-(\d+)$') {
                [int] $from = [int] $Matches[1]
                [int] $to   = [int] $Matches[2]
                if ($from -gt $to) { [int] $tmp = $from; $from = $to; $to = $tmp }
                for ([int] $j = $from; $j -le $to; $j++) { $selRaw += $j }
            } elseif ($p -match '^\d+$') {
                $selRaw += [int] $p
            }
        }
        [object[]] $selIdx = @($selRaw | Sort-Object -Unique | Where-Object { $_ -ge 0 -and $_ -lt $entries.Count })
        if ($selIdx.Count -eq 0) {
            Write-PctkErr ('  [!] Sin indices validos entre 0 y {0}.' -f ($entries.Count - 1))
            continue
        }

        # Separar toggleables de no-toggleables
        [object[]] $toToggle = @($selIdx | ForEach-Object { $entries[$_] } | Where-Object { $_.CanToggle })
        [object[]] $skipped  = @($selIdx | ForEach-Object { $entries[$_] } | Where-Object { -not $_.CanToggle })
        foreach ($sk in $skipped) {
            Write-PctkHint ('  [skip] {0} ({1}): no se puede modificar.' -f $sk.Name, $sk.Location)
        }
        if ($toToggle.Count -eq 0) { continue }

        # Confirmar si alguna entrada va a deshabilitarse
        [object[]] $willDisable = @($toToggle | Where-Object { $_.Enabled })
        if ($willDisable.Count -gt 0) {
            [string[]] $confirmLines = @($toToggle | ForEach-Object {
                [string] $dir = if ($_.Enabled) { 'ON -> OFF' } else { 'OFF -> ON' }
                ('{0}  [{1}]  {2}' -f $dir, $_.Location, $_.Name)
            })
            if (-not (Confirm-Action -Title ('Alternar {0} entrada(s) de inicio?' -f $toToggle.Count) `
                                     -Lines $confirmLines -DefaultYes $false)) {
                Write-PctkHint '  Cancelado.'
                continue
            }
        }

        foreach ($entry in $toToggle) {
            [bool]           $target = -not $entry.Enabled
            [PSCustomObject] $r      = Set-StartupEntry -Entry $entry -Enabled $target

            if ($r.Success) {
                [string] $newState = if ($target) { 'ON' } else { 'OFF' }
                Write-PctkOk ('  [OK] {0} {1} -> {2}' -f $entry.Location, $entry.Name, $newState)
                $toggleCount++
                Write-ActionAudit -Action 'Startup.Toggle' -Status 'Success' `
                    -Summary ('{0} {1} -> {2}' -f $entry.Location, $entry.Name, $(if ($target) { 'ON' } else { 'OFF' })) `
                    -Details $r
            }
            else {
                Write-PctkErr ('  [!] {0}: {1}' -f $entry.Name, $r.Error)
                Write-ActionAudit -Action 'Startup.Toggle' -Status 'Failed' `
                    -Summary ('{0} {1}' -f $entry.Location, $entry.Name) -Details $r
            }
        }

    } while ($true)

    Write-ActionAudit -Action 'Startup.Toggle.Session' -Status 'Success' `
        -Summary ('{0} cambios en esta sesion' -f $toggleCount)
}

function Invoke-ActionWindowsUpdate {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    [bool] $isLtsc = $false
    if ($MachineProfile.PSObject.Properties['IsHome']) { $isLtsc = $false }
    Write-ActionAudit -Action 'WindowsUpdate.Status' -Status 'Started'
    $status = Get-WindowsUpdateStatus -IsLtsc $isLtsc
    Write-PctkSection '  ESTADO DE WINDOWS UPDATE'
    Write-Host ('  Ultima instalacion: {0}' -f $status.LastInstall)
    Write-Host ('  Ultima busqueda  : {0}' -f $status.LastCheck)
    Write-Host ('  Fuente           : {0}' -f $status.Source)
    Write-ActionAudit -Action 'WindowsUpdate.Status' -Status 'Success' -Summary ('LastInstall={0}' -f $status.LastInstall) -Details $status
}

# ─── Show-OrphanModuleResult (reporte uniforme de los handlers #11) ──────────
# Los 5 modulos huerfanos devuelven la misma forma: Success / Applied[] /
# Errors[] / RestartRequired / Reason (+ Skipped opcional). Reporter comun.
function Show-OrphanModuleResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Action,
        [Parameter()]          [object] $Result
    )
    if ($null -eq $Result) {
        Write-PctkWarn '  [!] Sin resultado.'
        Write-ActionAudit -Action $Action -Status 'Failed' -Summary 'No result'
        return
    }
    if ($Result.PSObject.Properties['Skipped'] -and $Result.Skipped) {
        Write-PctkWarn ('  [SKIP] {0}' -f $Result.Reason)
        Write-ActionAudit -Action $Action -Status 'Skipped' -Summary $Result.Reason -Details $Result
        return
    }
    foreach ($a in $Result.Applied) { Write-PctkOk ('  [OK]   {0}' -f $a) }
    foreach ($e in $Result.Errors)  { Write-PctkWarn ('  [FAIL] {0}' -f $e) }
    if ($Result.RestartRequired) {
        Write-PctkWork '  [i] Reinicio requerido para que el cambio tome efecto.'
    }
    if (-not [string]::IsNullOrWhiteSpace($Result.Reason)) {
        Write-PctkHint ('  {0}' -f $Result.Reason)
    }
    [string] $st = if ($Result.Success) { 'Success' } else { 'Failed' }
    Write-ActionAudit -Action $Action -Status $st -Summary ('Applied={0} Errors={1}' -f $Result.Applied.Count, $Result.Errors.Count) -Details $Result
}

# ─── Action handlers: modulos huerfanos expuestos en [A] (backlog #11) ───────
# CoreIsolation / HAGS / TimerResolution / ProcessPriority / UsbPower. Reusan
# las funciones Set de cada modulo DIRECTAMENTE (registry/powercfg sincrono,
# sub-segundo). NO usan JobManager: esos modulos no exponen wrappers
# Start-*Process; envolverlos en jobs seria logica nueva, fuera de scope #11.
function Invoke-ActionCoreIsolation {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    $st = Get-CoreIsolationStatus
    Write-PctkSection '  CORE ISOLATION / MEMORY INTEGRITY (HVCI)'
    Write-Host ('  VBS  : configurado={0}  corriendo={1}' -f $st.VbsConfigured, $st.VbsRunning)
    Write-Host ('  HVCI : configurado={0}  corriendo={1}  (Memory Integrity)' -f $st.HvciConfigured, $st.HvciRunning)
    Write-PctkHint ('  Hypervisor presente: {0}  (WSL2/Hyper-V dependen de esto, NO de HVCI)' -f $st.HypervisorPresent)
    Write-Host ''
    Write-Host '  [D]eshabilitar HVCI (preserva VBS -> WSL2/Hyper-V intactos)  /  [E]nable HVCI+VBS  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($sub -eq 'D') {
        # #27(a): aviso anti-cheat kernel ANTES de todo lo demas. Solo avisa: no
        # detecta juegos ni gatea. Default N (Enter vacio = no toca nada).
        # El texto sale de Get-HvciAntiCheatNotice (core\AntiCheatNotice.ps1), el
        # mismo que muestra el preview de recetas nombradas (#87).
        [string[]] $acTxt = @(Get-HvciAntiCheatNotice)
        Write-Host ''
        Write-PctkWarn ('  [!] ' + $acTxt[0])
        Write-PctkWarn ('      ' + $acTxt[1])
        Write-PctkHint ('      ' + $acTxt[2] + ' Se revierte con [E].')
        [string] $acAns = (Read-Host '  Deshabilitar HVCI igual? [s/N]').Trim().ToUpperInvariant()
        if (-not ($acAns -eq 'S' -or $acAns -eq 'SI' -or $acAns -eq 'Y' -or $acAns -eq 'YES')) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'CoreIsolation' -Status 'Cancelled' -Summary 'aviso anti-cheat'
            return
        }
        [string] $vbsAns = (Read-Host '  Tambien deshabilitar VBS? (rompe WSL2 si lo usas) [s/N]').Trim().ToUpperInvariant()
        [bool] $vbsToo = ($vbsAns -eq 'S' -or $vbsAns -eq 'SI' -or $vbsAns -eq 'Y' -or $vbsAns -eq 'YES')
        [string[]] $lines = @(
            'Registry: DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity Enabled=0',
            'Reinicio requerido para tomar efecto.'
        )
        if ($vbsToo) { $lines += 'TAMBIEN VBS=0: WSL2/Hyper-V se rompen si dependian de VBS.' }
        else         { $lines += 'VBS preservado: WSL2/Hyper-V siguen funcionando.' }
        if (-not (Confirm-Action -Title 'Deshabilitar HVCI (Memory Integrity)?' -Lines $lines -DefaultYes $false)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'CoreIsolation' -Status 'Cancelled'
            return
        }
        if (-not (Invoke-EncryptionGate)) {
            Write-PctkHint '  Cancelado por gate de encriptacion.'
            Write-ActionAudit -Action 'CoreIsolation' -Status 'Cancelled' -Summary 'encryption gate abort'
            return
        }
        Write-ActionAudit -Action 'CoreIsolation' -Status 'Started' -Summary ('Disable HVCI VbsToo={0}' -f $vbsToo)
        Write-PctkWork '  Deshabilitando HVCI...'
        if ($vbsToo) { $r = Disable-Hvci -DisableVbsToo } else { $r = Disable-Hvci }
        Show-OrphanModuleResult -Action 'CoreIsolation' -Result $r
        return
    }
    if ($sub -eq 'E') {
        if (-not (Confirm-Action -Title 'Re-habilitar HVCI + VBS (Memory Integrity)?' -Lines @(
            'Registry: HypervisorEnforcedCodeIntegrity Enabled=1 + EnableVirtualizationBasedSecurity=1',
            'Reinicio requerido. Memory Integrity activo tras el reboot.'
        ))) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'CoreIsolation' -Status 'Cancelled'
            return
        }
        if (-not (Invoke-EncryptionGate)) {
            Write-PctkHint '  Cancelado por gate de encriptacion.'
            Write-ActionAudit -Action 'CoreIsolation' -Status 'Cancelled' -Summary 'encryption gate abort'
            return
        }
        Write-ActionAudit -Action 'CoreIsolation' -Status 'Started' -Summary 'Enable HVCI+VBS'
        Write-PctkWork '  Habilitando HVCI + VBS...'
        $r = Enable-Hvci
        Show-OrphanModuleResult -Action 'CoreIsolation' -Result $r
        return
    }
    Write-PctkHint '  Cancelado.'
}

# ─── Encriptacion ([A][18]) + gate pre-HVCI ───────────────────────────────────
function Show-RecoveryKeysOnScreen {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object[]] $Keys)
    Write-Host ''
    Write-PctkSection '  CLAVE(S) DE RECUPERACION - FOTOGRAFIALA / ANOTALA AHORA'
    foreach ($k in $Keys) {
        Write-Host ('  Key ID : {0}' -f $k.KeyId8) -ForegroundColor Yellow
        Write-Host ('  Clave  : {0}' -f $k.RecoveryPassword) -ForegroundColor Yellow
        Write-Host ''
    }
    Write-PctkHint '  Matchea por Key ID en account.microsoft.com/devices/recoverykey.'
}

function Invoke-EncryptionGate {
    <#
    .SYNOPSIS
        Gate read-only ANTES de tocar HVCI. Si el disco esta cifrado, captura la
        clave (la muestra + la guarda) y deja pasar. Si no se puede capturar
        (sin recovery protector), frena con confirmar (default No). Devuelve
        $true para proseguir, $false para abortar.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()] [string] $DriveLetter = 'C:')

    $st = Get-DiskEncryptionStatus -DriveLetter $DriveLetter
    if (-not $st.IsEncrypted) { return $true }   # sin cifrar -> seguir, silencioso

    Write-PctkWarn '  [!] Disco cifrado (BitLocker/Device Encryption). Tocar HVCI puede'
    Write-PctkWarn '      disparar la pantalla de recuperacion en el proximo reinicio.'

    [object[]] $keys = @(Get-BitLockerRecoveryKey -DriveLetter $DriveLetter)
    if ($keys.Count -gt 0) {
        Show-RecoveryKeysOnScreen -Keys $keys
        [string] $path = Save-BitLockerRecoveryKey -Keys $keys
        if ($path) { Write-PctkOk ('  [OK] Clave capturada y guardada: {0}' -f $path) }
        Write-PctkHint '  Fotografiala/anotala ANTES de reiniciar. Hecho eso, es seguro tocar HVCI.'
        return $true
    }

    Write-PctkWarn '  [!] No pude capturar una clave de recuperacion (solo protector TPM).'
    Write-PctkHint '      Lo seguro: suspender 1 reinicio -> manage-bde -protectors -disable C: -RebootCount 1'
    return (Confirm-Action -Title 'No hay clave asegurada. Tocar HVCI igual?' -Lines @(
        'Si BitLocker pide recovery en el reboot y no hay clave, el cliente queda afuera.',
        'Cancela y suspende BitLocker, o consegui la clave primero.'
    ) -DefaultYes $false)
}

function Invoke-ActionEncryption {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)

    $st = Get-DiskEncryptionStatus
    Write-PctkSection '  ENCRIPTACION DE DISCO (BitLocker / Device Encryption)'

    if (-not $st.Encryptable) {
        Write-Host '  Estado: sin provider de cifrado (no soportado / VM / sin permisos).'
        Write-PctkHint '  Nada que hacer.'
        Write-ActionAudit -Action 'Encryption' -Status 'Info' -Summary 'not encryptable'
        return
    }

    [string] $edition = if ($MachineProfile.IsHome) { 'Home' } else { 'Pro/otra' }
    Write-Host ('  Cifrado  : {0}   ({1}, {2}%)' -f $(if ($st.IsEncrypted) { 'SI' } else { 'NO' }), $st.ConversionLabel, $st.EncryptionPct)
    Write-Host ('  Metodo   : {0}   Proteccion activa: {1}' -f $st.EncryptionMethod, $st.ProtectionOn)
    Write-Host ('  Recovery : protector presente={0}   Edicion: {1}' -f $st.HasRecoveryProtector, $edition)
    Write-Host ''

    if (-not $st.IsEncrypted) {
        Write-PctkHint '  Disco sin cifrar. Nada que hacer.'
        Write-ActionAudit -Action 'Encryption' -Status 'Info' -Summary 'not encrypted'
        return
    }

    Write-Host '  [C]apturar clave de recuperacion  /  [D]esactivar BitLocker  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($sub -eq 'C') {
        [object[]] $keys = @(Get-BitLockerRecoveryKey)
        if ($keys.Count -eq 0) {
            Write-PctkWarn '  [!] Sin clave de recuperacion legible (solo protector TPM).'
            Write-PctkHint '      Lo seguro: suspender 1 reinicio (manage-bde -protectors -disable C: -RebootCount 1)'
            Write-PctkHint '      o que el cliente cree+respalde una recovery key primero.'
            Write-ActionAudit -Action 'Encryption' -Status 'Info' -Summary 'capture: no recovery protector'
            return
        }
        Show-RecoveryKeysOnScreen -Keys $keys
        [string] $path = Save-BitLockerRecoveryKey -Keys $keys
        if ($path) { Write-PctkOk ('  [OK] Respaldo guardado: {0}' -f $path) }
        Write-ActionAudit -Action 'Encryption' -Status 'Success' -Summary ('captured {0} protector(s)' -f $keys.Count)
        # La boveda del CRM es una copia MAS, no un reemplazo: la pantalla y
        # output\recovery\ quedan igual, y si el deposito falla el service
        # sigue (misma regla que la subida del [L]).
        $null = Invoke-VaultDepositOffer -Keys $keys
        return
    }

    if ($sub -eq 'D') {
        # Captura-primero (red de seguridad) antes de descifrar.
        [object[]] $keys = @(Get-BitLockerRecoveryKey)
        if ($keys.Count -gt 0) {
            Show-RecoveryKeysOnScreen -Keys $keys
            [string] $path = Save-BitLockerRecoveryKey -Keys $keys
            if ($path) { Write-PctkOk ('  [OK] Clave capturada y guardada: {0}' -f $path) }
        } else {
            Write-PctkHint '  (Sin clave de recovery legible; el descifrado igual no la necesita.)'
        }
        if (-not (Confirm-Action -Title 'Desactivar BitLocker (descifra TODO el disco)?' -Lines @(
            'Descifra todo C:. Tarda (lee/reescribe cada bloque); en discos grandes/lentos, bastante.',
            'El cliente PIERDE la proteccion ante robo fisico del disco.',
            'Corre en segundo plano; segui el progreso con: manage-bde -status'
        ) -DefaultYes $false)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'Encryption' -Status 'Cancelled' -Summary 'disable cancelled'
            return
        }
        Write-ActionAudit -Action 'Encryption' -Status 'Started' -Summary 'disable (decrypt)'
        Write-PctkWork '  Iniciando descifrado...'
        $r = Start-BitLockerDecrypt
        if ($r.Started) {
            Write-PctkOk ('  [OK] {0}' -f $r.Message)
            Write-PctkHint '  Progreso: manage-bde -status   (la PC se sigue usando mientras descifra)'
            Write-ActionAudit -Action 'Encryption' -Status 'Success' -Summary 'decrypt started'
        } else {
            Write-PctkWarn ('  [!] {0}' -f $r.Message)
            Write-ActionAudit -Action 'Encryption' -Status 'Failed' -Summary $r.Message
        }
        return
    }

    Write-PctkHint '  Cancelado.'
}

function Invoke-ActionDefenderScan {
    <#
    .SYNOPSIS
        [A][19] Defender: reagendar escaneo + exclusiones.

        Submenu agregado 2026-07-25. Antes esta accion solo reagendaba el escaneo,
        y TRES funciones utiles de Privacy.ps1 estaban huerfanas (escritas, andando,
        sin caller): Get-CustomDefenderExclusions, Add-WslDefenderExclusions y
        Remove-WslDefenderExclusions. Las exclusiones dev son justo lo que Mateo
        aplico a mano en el service de Olivo (notebook con WSL2 + Docker: el scan
        sincronico de Defender sobre el rootfs del LXSS es la causa #1 de lentitud
        en flujos de desarrollo).

        El nombre de la funcion queda por compatibilidad con el dispatch y el smoke.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject] $MachineProfile,
        # Solo para el smoke: donde cae el .txt de [M] y de donde cuelga la carpeta de la carga.
        [Parameter()] [string] $OutputRootOverride = '',
        [Parameter()] [string] $TempRootOverride = ''
    )
    $null = $MachineProfile

    Write-PctkSection '  DEFENDER'
    Write-Host '  [R]eagendar escaneo (anti-stutter)  /  [V]er exclusiones  /'
    Write-Host '  [D]ev: excluir WSL2+Docker+VSCode   /  [Q]uitar exclusiones dev  /'
    Write-Host '  [M]edir costo de Defender (4 pasos, solo lectura)  /  [G]rabar rutas caras (admin)  /  [B]volver'
    [string] $dsub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($dsub -eq 'B' -or [string]::IsNullOrEmpty($dsub)) { return }

    if ($dsub -eq 'G') {
        # #54 (B)+(C): grabacion real -> rutas caras -> exclusiones que Mateo tilda. Nunca en el [1].
        Show-DefenderPaths -OutputRootOverride $OutputRootOverride -TempRootOverride $TempRootOverride
        return
    }

    if ($dsub -eq 'M') {
        # #54 (A): diagnostico de costo. Solo lectura; no entra al [1] ni a recetas.
        Show-DefenderDiag -OutputRootOverride $OutputRootOverride -TempRootOverride $TempRootOverride
        return
    }

    if ($dsub -eq 'V') {
        # Get-CustomDefenderExclusions devuelve un OBJETO { Available; Paths[] },
        # no un array de strings. Iterar el objeto imprimia
        # "@{Available=True; Paths=System.String[]}" en la cara del operador.
        $exObj = Get-CustomDefenderExclusions
        [bool] $exAvail = ($null -ne $exObj -and $exObj.PSObject.Properties['Available'] -and [bool]$exObj.Available)
        [object[]] $exPaths = @()
        if ($null -ne $exObj -and $exObj.PSObject.Properties['Paths'] -and $null -ne $exObj.Paths) {
            $exPaths = @($exObj.Paths)
        }

        if (-not $exAvail) {
            Write-PctkHint '  Defender no disponible (AV de terceros o administrado por politica).'
        } elseif ($exPaths.Count -eq 0) {
            Write-PctkHint '  Sin exclusiones personalizadas configuradas.'
        } else {
            Write-PctkSection ('  Exclusiones actuales ({0}):' -f $exPaths.Count)
            foreach ($e in $exPaths) { Write-PctkValue ('    {0}' -f [string]$e) }
        }
        Write-ActionAudit -Action 'Defender.Exclusions.List' -Status 'Success' -Summary ('{0} exclusiones' -f $exPaths.Count)
        return
    }

    if ($dsub -eq 'D') {
        if (-not (Confirm-Action -Title 'Excluir de Defender las carpetas de desarrollo?' -Lines @(
            'Excluye el rootfs de WSL2 (Ubuntu), Docker Desktop y VS Code.',
            'Para que: el scan sincronico sobre esos archivos frena cada open de archivo.',
            'Solo tiene sentido en una PC que se usa para DESARROLLAR.',
            'Tamper Protection y proteccion en tiempo real siguen ON. Reversible con [Q].'
        ) -DefaultYes:$false)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'Defender.Exclusions.Dev' -Status 'Cancelled'
            return
        }
        $rx = Add-WslDefenderExclusions
        if ($rx.PSObject.Properties['Skipped'] -and [bool]$rx.Skipped) {
            Write-PctkHint ('  {0}' -f $rx.Reason)
            Write-ActionAudit -Action 'Defender.Exclusions.Dev' -Status 'Info' -Summary 'skipped'
            return
        }
        foreach ($a in $rx.Applied) { Write-PctkOk ('  [OK] {0}' -f $a) }
        foreach ($e in $rx.Errors)  { Write-PctkWarn ('  [!] {0}' -f $e) }
        Write-PctkHint ('  {0}' -f $rx.Reason)
        [string] $stX = if ($rx.Success) { 'Success' } else { 'Partial' }
        Write-ActionAudit -Action 'Defender.Exclusions.Dev' -Status $stX -Summary ('{0} exclusiones' -f @($rx.Applied).Count) -Details $rx
        return
    }

    if ($dsub -eq 'Q') {
        # #158: antes quitaba sin preguntar y decia OK sin mirar el resultado.
        # Muta la seguridad del cliente: confirmacion explicita, default NO.
        if (-not (Confirm-Action -Title 'Quitar de Defender las exclusiones de desarrollo?' -Lines @(
            'Quita las exclusiones de WSL2 (rootfs de las distros), Docker Desktop y VS Code que agrega [D].',
            'Defender vuelve a escanear esas carpetas y procesos en cada acceso.',
            'Exclusiones agregadas a mano por otras rutas no se tocan.'
        ) -DefaultYes:$false)) {
            Write-PctkHint '  Cancelado.'
            Write-ActionAudit -Action 'Defender.Exclusions.Undo' -Status 'Cancelled'
            return
        }
        $rq = Remove-WslDefenderExclusions
        if ($null -ne $rq -and $rq.PSObject.Properties['Skipped'] -and [bool]$rq.Skipped) {
            Write-PctkHint ('  {0}' -f $rq.Reason)
            Write-ActionAudit -Action 'Defender.Exclusions.Undo' -Status 'Info' -Summary 'skipped'
            return
        }
        Write-PctkOk '  [OK] Exclusiones de desarrollo quitadas.'
        Write-ActionAudit -Action 'Defender.Exclusions.Undo' -Status 'Success' -Details $rq
        return
    }

    if ($dsub -ne 'R') {
        Write-PctkHint '  Opcion invalida.'
        return
    }

    Write-PctkSection '  REAGENDAR ESCANEO DE DEFENDER (anti-stutter)'
    $st = Get-DefenderScanSchedule
    if (-not $st.Available) {
        Write-PctkHint '  Defender no disponible (AV de terceros o administrado por politica). Nada que hacer.'
        Write-ActionAudit -Action 'Defender.ScanSchedule' -Status 'Info' -Summary 'not available'
        return
    }

    Write-Host ('  Dia programado    : {0}' -f $st.DayLabel)
    Write-Host ('  Hora de escaneo   : {0}' -f $st.QuickScanLabel)
    Write-Host ('  Solo si inactiva  : {0}' -f $(if ($st.OnlyIfIdle) { 'SI' } else { 'NO' }))
    Write-Host ('  Tope de CPU       : {0}%' -f $st.AvgCpuLoad)
    Write-Host ''
    Write-PctkHint '  Un escaneo que cae mientras se juega cuesta 1-6% de FPS. Esto lo'
    Write-PctkHint '  reagenda (nocturno + solo con la PC inactiva). NO desactiva Defender.'

    if (-not (Confirm-Action -Title 'Reagendar el escaneo de Defender?' -Lines @(
        'Mueve el escaneo a las 03:00 y solo corre con la PC inactiva.',
        'Limita el uso de CPU del escaneo al 20%. Todo reversible.',
        'NO se desactiva Defender: proteccion en tiempo real y Tamper Protection siguen ON.'
    ) -DefaultYes $true)) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Defender.ScanSchedule' -Status 'Cancelled' -Summary 'user cancelled'
        return
    }

    $r = Set-DefenderScanSchedule
    if ($r.Skipped) {
        Write-PctkHint ('  {0}' -f $r.Reason)
        Write-ActionAudit -Action 'Defender.ScanSchedule' -Status 'Info' -Summary 'skipped (no defender)'
        return
    }
    foreach ($a in $r.Applied) { Write-PctkOk ('  [OK] {0}' -f $a) }
    foreach ($e in $r.Errors)  { Write-PctkWarn ('  [!] {0}' -f $e) }
    Write-PctkHint ('  {0}' -f $r.Reason)
    [string] $status = if ($r.Success) { 'Success' } else { 'Partial' }
    Write-ActionAudit -Action 'Defender.ScanSchedule' -Status $status `
        -Summary ('applied={0} errors={1}' -f $r.Applied.Count, $r.Errors.Count) -Details $r
}

function Invoke-ActionHags {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    $st = Get-HagsStatus
    [string] $rawTxt = if ($null -ne $st.RawValue) { [string]$st.RawValue } else { '(sin valor)' }
    Write-PctkSection '  HAGS - HARDWARE-ACCELERATED GPU SCHEDULING'
    Write-Host ('  Estado actual: {0}  (HwSchMode={1})' -f $st.Mode, $rawTxt)
    Write-PctkHint '  Trade-off: HAGS reserva ~1GB VRAM. Off recomendado en GPUs <8GB sin DLSS Frame Gen;'
    Write-PctkHint '             On requerido para DLSS Frame Generation (RTX 40+).'
    Write-Host ''
    Write-Host '  [E]nable (HwSchMode=2)  /  [D]eshabilitar (=1)  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    if ($sub -ne 'E' -and $sub -ne 'D') { Write-PctkHint '  Cancelado.'; return }

    [bool] $enable = ($sub -eq 'E')
    [string] $title = if ($enable) { 'Habilitar HAGS (HwSchMode=2)?' } else { 'Deshabilitar HAGS (HwSchMode=1)?' }
    if (-not (Confirm-Action -Title $title -Lines @(
        'Registry: GraphicsDrivers\HwSchMode (1=Off, 2=On)',
        'Reinicio requerido para tomar efecto.'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'Hags' -Status 'Cancelled'
        return
    }
    [string] $verb = if ($enable) { 'Enable' } else { 'Disable' }
    Write-ActionAudit -Action 'Hags' -Status 'Started' -Summary $verb
    Write-PctkWork '  Aplicando HAGS...'
    if ($enable) { $r = Enable-Hags } else { $r = Disable-Hags }
    Show-OrphanModuleResult -Action 'Hags' -Result $r
}

function Invoke-ActionTimerResolution {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    $st = Get-TimerResolutionStatus
    Write-PctkSection '  TIMER RESOLUTION GLOBAL (solo Win11)'
    Write-Host ('  Estado actual: Enabled={0}  (build Windows={1})' -f $st.Enabled, $st.WinBuild)
    if (-not $st.GateWin11) {
        Write-PctkWarn ('  [SKIP] Solo Win11 (build >= 22000). En esta PC (build {0}) GlobalTimerResolutionRequests' -f $st.WinBuild)
        Write-PctkWarn '         no tiene efecto documentado. No se aplica nada.'
        Write-ActionAudit -Action 'TimerResolution' -Status 'Skipped' -Summary ('build {0} sin gate Win11' -f $st.WinBuild)
        return
    }
    Write-PctkHint '  Cost-zero: solo registry, sin proceso residente. Reinicio para efecto pleno.'
    Write-Host ''
    Write-Host '  [O]n  /  [F] off  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    if ($sub -ne 'O' -and $sub -ne 'F') { Write-PctkHint '  Cancelado.'; return }

    [string] $state = if ($sub -eq 'O') { 'on' } else { 'off' }
    if (-not (Confirm-Action -Title ('Timer Resolution global = {0}?' -f $state) -Lines @(
        'Registry: Session Manager\kernel\GlobalTimerResolutionRequests',
        'Reinicio requerido para efecto pleno. Cost-zero (sin proceso residente).'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'TimerResolution' -Status 'Cancelled'
        return
    }
    Write-ActionAudit -Action 'TimerResolution' -Status 'Started' -Summary $state
    Write-PctkWork '  Aplicando Timer Resolution...'
    $r = Set-TimerResolutionRegistry -State $state
    Show-OrphanModuleResult -Action 'TimerResolution' -Result $r
}

function Invoke-ActionProcessPriority {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    $current = Get-ProcessPriorityIFEO
    Write-PctkSection '  PRIORIDAD DE PROCESO POR .EXE (IFEO)'
    Write-PctkHint '  AVISO: prioridad estatica via registry IFEO. NO es Process Lasso,'
    Write-PctkHint '         sin ProBalance dinamico, sin proceso residente (cost-zero).'
    Write-Host ''
    if ($current.Count -gt 0) {
        Write-Host '  Entradas actuales:'
        foreach ($k in ($current.Keys | Sort-Object)) {
            Write-Host ('    {0,-28} {1}' -f $k, $current[$k])
        }
    } else {
        Write-PctkHint '  (sin entradas IFEO de prioridad configuradas)'
    }
    Write-Host ''
    Write-Host '  [A]gregar/cambiar prioridad de un .exe  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    if ($sub -ne 'A') { Write-PctkHint '  Cancelado.'; return }

    [string] $exe = (Read-Host '  Nombre del ejecutable (ej. valorant.exe)').Trim()
    if ([string]::IsNullOrWhiteSpace($exe)) { Write-PctkHint '  Nombre vacio, cancelado.'; return }
    if ($exe -notmatch '(?i)\.exe$')        { Write-PctkWarn '  Debe terminar en .exe, cancelado.'; return }

    Write-Host '  Clase: [H]igh (maximo seguro)  /  [A]boveNormal  /  [N]ormal (default; resetea)'
    [string] $clsSub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    [string] $cls = switch ($clsSub) { 'H' { 'High' } 'A' { 'AboveNormal' } 'N' { 'Normal' } default { '' } }
    if ([string]::IsNullOrWhiteSpace($cls)) { Write-PctkHint '  Clase invalida, cancelado.'; return }

    if (-not (Confirm-Action -Title ('Setear prioridad IFEO {0} -> {1}?' -f $exe, $cls) -Lines @(
        'Registry: Image File Execution Options\<exe>\PerfOptions\CpuPriorityClass',
        'Prioridad estatica: Windows la aplica al arrancar el proceso. Sin reinicio.',
        'NO es Process Lasso / sin ProBalance dinamico.'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'ProcessPriority' -Status 'Cancelled'
        return
    }
    Write-ActionAudit -Action 'ProcessPriority' -Status 'Started' -Summary ('{0}={1}' -f $exe, $cls)
    Write-PctkWork '  Aplicando prioridad IFEO...'
    [hashtable] $map = @{}
    $map[$exe] = $cls
    $r = Set-ProcessPriorityIFEO -PriorityMap $map
    Show-OrphanModuleResult -Action 'ProcessPriority' -Result $r
}

function Invoke-ActionUsbPower {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    $st = Get-UsbSelectiveSuspendStatus
    [string] $acTxt  = if ($null -ne $st.AcValueIndex)           { [string]$st.AcValueIndex }           else { '-' }
    [string] $dcTxt  = if ($null -ne $st.DcValueIndex)           { [string]$st.DcValueIndex }           else { '-' }
    [string] $regTxt = if ($null -ne $st.RegistryGlobalDisabled) { [string]$st.RegistryGlobalDisabled } else { '(sin valor)' }
    Write-PctkSection '  USB SELECTIVE SUSPEND'
    Write-Host ('  Plan activo: AC={0}  DC={1}   (0=disabled, 1=enabled, - =oculto)' -f $acTxt, $dcTxt)
    Write-PctkHint ('  Registry global DisableSelectiveSuspend: {0}' -f $regTxt)
    if ($st.IsHiddenInGui) { Write-PctkHint '  (El setting esta oculto en Power Options; Win11 24H2 lo oculta por default)' }
    Write-Host ''
    Write-Host '  [D]eshabilitar (off - dongles 2.4GHz/HID/latencia)  /  [E]nable (default Windows)  /  [B]volver'
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()
    if ($sub -ne 'D' -and $sub -ne 'E') { Write-PctkHint '  Cancelado.'; return }

    [bool] $disable = ($sub -eq 'D')
    [string] $title = if ($disable) { 'Deshabilitar USB Selective Suspend?' } else { 'Re-habilitar USB Selective Suspend (default Windows)?' }
    if (-not (Confirm-Action -Title $title -Lines @(
        'powercfg: AC + DC value index del setting USB Selective Suspend',
        'Registry: Services\USB\DisableSelectiveSuspend',
        'Sin reinicio. Win11 24H2 oculta el setting; el modulo lo des-oculta para tocarlo.'
    ))) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'UsbPower' -Status 'Cancelled'
        return
    }
    [string] $verb = if ($disable) { 'Disable' } else { 'Enable' }
    Write-ActionAudit -Action 'UsbPower' -Status 'Started' -Summary $verb
    Write-PctkWork '  Aplicando USB Selective Suspend...'
    if ($disable) { $r = Disable-UsbSelectiveSuspend } else { $r = Enable-UsbSelectiveSuspend }
    Show-OrphanModuleResult -Action 'UsbPower' -Result $r
}

function Invoke-ActionEnergyLaptop {
    <#
    .SYNOPSIS
        Handler [A][20] (#78). Muestra el estado de energia (PERFBOOSTMODE,
        PROCTHROTTLEMIN, MMAgent, SysMain) y ofrece: [M] mostrar el setting oculto
        (cualquier PC, no cambia valores), [A] aplicar "laptop gaming" y [R] revertir
        (solo laptops). Mutante y por PC: NUNCA entra en la optimizacion automatica.
        Se separa [M] de [A] a proposito: ocultar/mostrar es solo visibilidad y
        mezclarlo con el valor volveria imposible un revert limpio.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)

    $st = Get-EnergyTuningState
    [scriptblock] $fmt = { param($v) if ($null -eq $v) { '-' } else { [string]$v } }
    Write-PctkSection '  ENERGIA (PERFBOOSTMODE / PROCTHROTTLEMIN / MMAgent)'
    Write-Host ('  PERFBOOSTMODE   : AC={0}  DC={1}   (2=Agresiva 4=Eficiencia agresiva)' -f (& $fmt $st.PerfBoostModeAc), (& $fmt $st.PerfBoostModeDc))
    Write-Host ('  PROCTHROTTLEMIN : AC={0}  DC={1}   (%)' -f (& $fmt $st.ProcThrottleMinAc), (& $fmt $st.ProcThrottleMinDc))
    if ($st.MmAgentAvailable) {
        Write-Host ('  MMAgent         : MemoryCompression={0}  ApplicationLaunchPrefetching={1}' -f (& $fmt $st.MemoryCompression), (& $fmt $st.ApplicationLaunchPrefetching))
    } else {
        Write-PctkHint '  MMAgent         : no disponible (requiere admin / Win10 viejo)'
    }
    Write-Host ('  SysMain         : {0} / inicio {1}   (PCTk nunca lo deshabilita)' -f $st.SysMainStatus, $st.SysMainStartType)
    Write-Host ''

    [bool] $offered = Test-EnergyLaptopOffered -MachineProfile $MachineProfile
    if ($offered) {
        Write-Host '  [M]ostrar setting oculto  /  [A]plicar laptop gaming (AC)  /  [R]evertir  /  [B]volver'
    } else {
        Write-PctkHint '  Laptop gaming: solo se ofrece si el chassis es laptop (no detectado en este equipo).'
        Write-Host '  [M]ostrar setting oculto  /  [B]volver'
    }
    [string] $sub = (Read-Host '  Opcion').Trim().ToUpperInvariant()

    if ($sub -eq 'M') {
        Write-ActionAudit -Action 'EnergyTuning.ShowHidden' -Status 'Started'
        $r = Show-PerfBoostModeSetting
        Show-OrphanModuleResult -Action 'EnergyTuning.ShowHidden' -Result $r
        return
    }
    if (-not $offered -or ($sub -ne 'A' -and $sub -ne 'R')) { Write-PctkHint '  Cancelado.'; return }

    [bool] $apply = ($sub -eq 'A')
    [string] $title = if ($apply) { 'Aplicar energia "laptop gaming" (solo AC)?' } else { 'Revertir energia "laptop gaming"?' }
    [string[]] $lines = @(if ($apply) {
        @('PERFBOOSTMODE AC -> 4 (Eficiencia agresiva) y PROCTHROTTLEMIN AC -> 5 en el esquema activo',
          'Antes se guardan los valores actuales para poder revertir. DC no se toca.')
    } else {
        @('Restaura PERFBOOSTMODE/PROCTHROTTLEMIN AC desde el respaldo; sin respaldo, PERFBOOSTMODE -> 2 y PROCTHROTTLEMIN queda como esta.')
    })
    if (-not (Confirm-Action -Title $title -Lines $lines)) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'EnergyTuning' -Status 'Cancelled'
        return
    }
    [string] $verb = if ($apply) { 'Apply' } else { 'Revert' }
    Write-ActionAudit -Action 'EnergyTuning' -Status 'Started' -Summary $verb -Details $st
    Write-PctkWork '  Aplicando energia...'
    if ($apply) { $r = Enable-LaptopGamingEnergy } else { $r = Restore-LaptopGamingEnergy }
    Show-OrphanModuleResult -Action 'EnergyTuning' -Result $r
}

function Invoke-ActionDiskMaintenance {
    <#
    .SYNOPSIS
        Handler [A][17]. Muestra plan de TRIM/defrag por volumen, pide confirmacion
        y lanza el job. TRIM para SSD (segundos), defrag para HDD (minutos).
        GUARDRAIL: nunca defragmenta un SSD.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [PSCustomObject] $MachineProfile)
    $null = $MachineProfile

    Write-PctkActionTitle 'MANTENIMIENTO DE DISCOS (TRIM / defrag)'

    # 1. Plan por volumen
    [object[]] $plan = @(Get-VolumeMaintenancePlan)

    foreach ($item in $plan) {
        [string] $sizeLabel = if ($item.SizeGb -gt 0) { ('{0:N1} GB' -f $item.SizeGb) } else { '? GB' }
        [string] $lineLabel  = if (-not [string]::IsNullOrWhiteSpace($item.Label)) { " ($($item.Label))" } else { '' }
        if ($item.Op -eq 'Skip') {
            Write-PctkLine ("  {0}:{1}  {2}  [{3}]  -> SKIP: {4}" -f $item.DriveLetter, $lineLabel, $sizeLabel, $item.MediaType, $item.Reason) 'hint'
        } else {
            Write-PctkLine ("  {0}:{1}  {2}  [{3}]  -> {4}" -f $item.DriveLetter, $lineLabel, $sizeLabel, $item.MediaType, $item.Op) 'ok'
        }
    }

    # 2. Informacion de la tarea programada de Windows
    $defragTask = Get-WindowsDefragTaskStatus
    if ($null -ne $defragTask -and $defragTask.Exists) {
        [string] $lastRun = if ($null -ne $defragTask.LastRunTime) { [string]$defragTask.LastRunTime } else { 'desconocida' }
        Write-PctkHint ("  [i] Windows ya optimiza automaticamente (tarea programada {0}, ultima corrida {1}). Esta corrida manual es para hacerlo AHORA y verificarlo." -f $defragTask.State, $lastRun)
    }

    # 3. Filtrar accionables
    [object[]] $actionable = @($plan | Where-Object { $_.Op -eq 'ReTrim' -or $_.Op -eq 'Defrag' })

    if ($actionable.Count -eq 0) {
        Write-PctkWarn '  Sin volumenes accionables (tipo de disco no determinado). En hardware real esto no deberia pasar.'
        Write-ActionAudit -Action 'DiskMaintenance' -Status 'Skipped' -Summary 'Sin volumenes accionables'
        return
    }

    # 4. Confirmar
    [string[]] $confirmLines = @($actionable | ForEach-Object {
        [string] $sz = if ($_.SizeGb -gt 0) { ('{0:N1} GB' -f $_.SizeGb) } else { '? GB' }
        ('{0}: [{1}] {2}' -f $_.DriveLetter, $_.MediaType, $_.Op)
    })
    $confirmLines += 'TRIM en SSD tarda segundos.'
    $confirmLines += 'defrag en HDD puede tardar 10-60+ min segun tamano/fragmentacion; es interrumpible sin riesgo.'

    if (-not (Confirm-Action -Title ('Optimizar {0} volumen(es)?' -f $actionable.Count) -Lines $confirmLines)) {
        Write-PctkHint '  Cancelado.'
        Write-ActionAudit -Action 'DiskMaintenance' -Status 'Cancelled'
        return
    }

    # 5. Ejecutar en job
    Write-ActionAudit -Action 'DiskMaintenance' -Status 'Started' -Summary ('Volumes={0}' -f $actionable.Count)
    Write-PctkWork '  Ejecutando TRIM/defrag...'
    $job = Start-DiskMaintenanceProcess -Plan $actionable
    [object[]] $results = @((Invoke-JobWithProgress -Jobs @($job) -Activity 'TRIM/defrag' -TimeoutSeconds 3600)[0])

    # Guard sin-resultado (idiom de la casa, como Debloat): timeout/crash del
    # job NO debe caer al resumen con 0 contadores y auditar Success.
    if ($results.Count -eq 0 -or ($results.Count -eq 1 -and $null -eq $results[0])) {
        Write-PctkWarn '  [!] Sin resultado del trabajo (timeout o fallo).'
        Write-ActionAudit -Action 'DiskMaintenance' -Status 'Failed' -Summary 'No result'
        return
    }

    # 6. Resumen
    [int] $okCount   = 0
    [int] $failCount = 0
    [int] $retrimCount = 0
    [int] $defragCount = 0

    if ($null -ne $results -and $results.Count -gt 0) {
        foreach ($res in $results) {
            if ($null -eq $res) { continue }
            if ($res.PSObject.Properties['Success'] -and [bool]$res.Success) {
                $okCount++
                if ([string]$res.Op -eq 'ReTrim') { $retrimCount++ }
                if ([string]$res.Op -eq 'Defrag')  { $defragCount++ }
                Write-PctkOk ('  [OK] {0}: {1}' -f $res.DriveLetter, $res.Op)
            } else {
                $failCount++
                [string] $errMsg = if ($res.PSObject.Properties['Error'] -and -not [string]::IsNullOrWhiteSpace([string]$res.Error)) { [string]$res.Error } else { 'error desconocido' }
                Write-PctkWarn ('  [FAIL] {0}: {1} - {2}' -f $res.DriveLetter, $res.Op, $errMsg)
            }
        }
    }

    [string] $summary = ('ReTrim={0} Defrag={1} Fail={2}' -f $retrimCount, $defragCount, $failCount)
    if ($failCount -eq 0) {
        Write-ActionAudit -Action 'DiskMaintenance' -Status 'Success' -Summary $summary
    } else {
        Write-ActionAudit -Action 'DiskMaintenance' -Status 'Failed' -Summary $summary
    }
}
