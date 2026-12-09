#Requires -Version 5.1
<#
.SYNOPSIS
    Gate HW de #154 (+ #132), UN comando: el lector REAL de Windows / aptitud Win11 / parches / CPPC
    en la PC donde corre (la notebook de Mateo). Solo lectura: no escribe nada en el sistema.
.DESCRIPTION
    Precondiciones: PowerShell 5.1 Desktop, ruta del repo (main.ps1 + los dos modulos de #154) y el
    estado de elevacion contra el modo pedido.
    Sin -Elevated (consola COMUN): pase "sin admin" por los dos caminos de produccion:
      - perfil: Get-MachineProfile (el relevo) -> .Win11Readiness
      - job:    un Start-Job que dot-sourcea SOLO modules\Telemetry.ps1 (como Start-TelemetryJob) y
                llama Get-WindowsReadinessFacts como lo llama Get-SystemSnapshot; se evalua en la sesion.
      Exige TPM 'sin acceso' (string, nunca $false ni 'no') y que el veredicto NO sea apto.
    Con -Elevated (consola ADMIN): pase "con admin" por los dos caminos (TPM leido de verdad, Secure
    Boot confirmado con Confirm-SecureBootUEFI en UEFI) + un pase "sin admin" del perfil con
    Test-WindowsReadinessElevated en $false (simulado: desde una consola admin no hay token sin admin).
    Escribe PASS/FAIL + el objeto completo (JSON) a tests\out\win11-readiness-gate-<sello>.txt.
    Exit 0 solo si todo pasa.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\Mateo\Documents\Dev\Toolkit\tests\win11-readiness-gate.ps1
.EXAMPLE
    (consola admin) powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\Mateo\Documents\Dev\Toolkit\tests\win11-readiness-gate.ps1 -Elevated
#>
[CmdletBinding()]
param([switch] $Elevated)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'   # espejo de main.ps1

[string] $repoRoot = Split-Path -Parent $PSScriptRoot
[System.Collections.Generic.List[string]] $fails = [System.Collections.Generic.List[string]]::new()
[System.Collections.Generic.List[string]] $log = [System.Collections.Generic.List[string]]::new()

# --- Precondiciones (antes de cargar nada) ----------------------------------------------
[string] $psVer = $PSVersionTable.PSVersion.ToString()
[string] $psEd = 'Desktop'
if ($null -ne $PSVersionTable['PSEdition']) { $psEd = [string] $PSVersionTable['PSEdition'] }
if ($PSVersionTable.PSVersion.Major -ne 5 -or $psEd -ne 'Desktop') { $fails.Add(('precondicion: PowerShell {0} {1}; el gate es de Windows PowerShell 5.1' -f $psVer, $psEd)) }
foreach ($rel in @('main.ps1', 'modules\Telemetry.ps1', 'modules\Win11Readiness.ps1', 'core\MachineProfile.ps1')) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot $rel))) { $fails.Add(('precondicion: falta {0} en {1} (no es la ruta del repo)' -f $rel, $repoRoot)) }
}

if ($fails.Count -eq 0) {
    foreach ($folder in @('utils', 'core', 'modules')) {
        Get-ChildItem -Path (Join-Path $repoRoot $folder) -Filter '*.ps1' -File | ForEach-Object { . $_.FullName }
    }
}

[bool] $isAdmin = $false
try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { $isAdmin = $false }
if ($Elevated -and -not $isAdmin) { $fails.Add('precondicion: -Elevated pide una consola ADMIN y esta no lo es') }
if (-not $Elevated -and $isAdmin) { $fails.Add('precondicion: consola elevada sin -Elevated: el pase "sin admin" no seria sin admin (correr desde una consola comun, o pasar -Elevated)') }

[string] $outDir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path -LiteralPath $outDir)) { $null = New-Item -ItemType Directory -Path $outDir -Force }
[string] $stamp = ''
if (Get-Command -Name 'Get-PctkStamp' -ErrorAction SilentlyContinue) { $stamp = Get-PctkStamp -Seconds }
else { $stamp = 'sin-sello-{0}' -f ([guid]::NewGuid().ToString('N').Substring(0, 8)) }
[string] $gatePath = Join-Path $outDir ('win11-readiness-gate-{0}.txt' -f $stamp)

# Identidad del artefacto gateado: commit + si el arbol tiene cambios sin commitear.
[string] $head = 'desconocido'; [string] $dirty = 'desconocido'
try {
    $ErrorActionPreference = 'Continue'
    [string] $h = (& git -C $repoRoot rev-parse HEAD 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $h -ne '') { $head = $h }
    [string] $st = (& git -C $repoRoot status --porcelain 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -eq 0) { $dirty = 'no'; if ($st -ne '') { $dirty = 'si' } }
} catch { $head = 'desconocido' }
$ErrorActionPreference = 'Stop'

[string] $modo = 'sin admin (consola comun)'
if ($Elevated) { $modo = 'con admin (-Elevated)' }
[System.Collections.Generic.List[string]] $summary = [System.Collections.Generic.List[string]]::new()

function Save-Win11Gate {
    param([string] $Verdict)
    [string[]] $all = @(
        ('{0}: win11-readiness-gate' -f $Verdict),
        ('commit: {0} (cambios sin commitear: {1})' -f $head, $dirty),
        ('repo: {0}' -f $repoRoot),
        ('PowerShell: {0} {1}' -f $psVer, $psEd),
        ('modo: {0}; elevado: {1}' -f $modo, $isAdmin),
        ('fecha: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    ) + @($summary) + @($fails | ForEach-Object { 'FAIL: ' + $_ }) + @('') + @($log)
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($gatePath, $all, $enc)
    Write-Host ('  {0}  -> {1}' -f $Verdict, $gatePath)
    foreach ($s in @($summary)) { Write-Host ('  ' + $s) }
    foreach ($f in @($fails)) { Write-Host ('  FAIL: ' + $f) }
}

if ($fails.Count -gt 0) { Save-Win11Gate -Verdict 'FAIL'; exit 1 }

# --- Chequeos sobre un resultado (Facts + veredicto) ---------------------------------------
[string[]] $vocabEstado = @('si', 'no', 'sin acceso', 'no determinado')
[string[]] $vocabVeredicto = @('apto', 'apto con BIOS', 'no apto', 'no se pudo determinar')

function Test-Win11GatePass {
    param([string] $Name, [object] $Verdict, [bool] $ExpectAdmin)
    [int] $before = $fails.Count
    if ($null -eq $Verdict) { $fails.Add(('{0}: sin resultado' -f $Name)); return }
    $f = $Verdict.Facts
    if ($null -eq $f) { $fails.Add(('{0}: el veredicto no trae Facts' -f $Name)); return }
    if ([int] $f.Build -le 0) { $fails.Add(('{0}: Build no leido ({1})' -f $Name, $f.Build)) }
    if (@('Windows 10', 'Windows 11') -notcontains [string] $Verdict.WindowsVersion) { $fails.Add(('{0}: WindowsVersion "{1}"' -f $Name, $Verdict.WindowsVersion)) }
    if ([bool] $f.Elevated -ne $ExpectAdmin) { $fails.Add(('{0}: Facts.Elevated={1}, se esperaba {2}' -f $Name, $f.Elevated, $ExpectAdmin)) }
    if (@('UEFI', 'Legacy') -notcontains [string] $f.FirmwareType) { $fails.Add(('{0}: FirmwareType "{1}"' -f $Name, $f.FirmwareType)) }
    if ([double] $f.RamGb -le 0) { $fails.Add(('{0}: RamGb {1}' -f $Name, $f.RamGb)) }
    if ([double] $f.SystemDiskGb -le 0) { $fails.Add(('{0}: SystemDiskGb {1}' -f $Name, $f.SystemDiskGb)) }
    if ([string]::IsNullOrWhiteSpace([string] $f.CpuName)) { $fails.Add(('{0}: CpuName vacio' -f $Name)) }
    if ($vocabEstado -notcontains [string] $f.SecureBoot) { $fails.Add(('{0}: SecureBoot fuera de vocabulario "{1}"' -f $Name, $f.SecureBoot)) }
    if ($vocabVeredicto -notcontains [string] $Verdict.Veredicto) { $fails.Add(('{0}: veredicto fuera de vocabulario "{1}"' -f $Name, $Verdict.Veredicto)) }
    foreach ($p in @('TpmPresent', 'TpmEnabled', 'TpmActivated', 'TpmSpecVersion', 'SecureBoot', 'PxHlpa64', 'AmdProcessorPackage')) {
        if ($f.$p -isnot [string]) { [string] $tn = 'null'; if ($null -ne $f.$p) { $tn = $f.$p.GetType().Name }; $fails.Add(('{0}: {1} no es string ({2})' -f $Name, $p, $tn)) }
    }
    if ([string] $f.PxHlpa64 -notmatch '^\d+\.\d+\.\d+\.\d+$|^no está$|^sin acceso$|^no determinado$') { $fails.Add(('{0}: PxHlpa64 "{1}"' -f $Name, $f.PxHlpa64)) }
    [bool] $ryzenW11 = Test-PctkRyzenWin11 -CpuName ([string] $f.CpuName) -Build ([int] $f.Build)
    if ($ryzenW11) {
        if ([string] $f.AmdProcessorPackage -notmatch '^\d+(\.\d+){1,3}$|^no está$|^sin acceso$|^no verificable$') { $fails.Add(('{0}: AmdProcessorPackage "{1}" (Ryzen + Win11)' -f $Name, $f.AmdProcessorPackage)) }
    }
    elseif ([string] $f.AmdProcessorPackage -ne 'no aplica') { $fails.Add(('{0}: AmdProcessorPackage "{1}" sin Ryzen + Win11 (se esperaba no aplica)' -f $Name, $f.AmdProcessorPackage)) }

    if (-not $ExpectAdmin) {
        # Regla dura: sin admin el TPM es 'sin acceso', nunca $false / 'no'; y el veredicto no puede ser apto.
        foreach ($p in @('TpmPresent', 'TpmEnabled', 'TpmActivated', 'TpmSpecVersion')) {
            if ([string] $f.$p -ne 'sin acceso') { $fails.Add(('{0}: sin admin {1}="{2}" (se esperaba sin acceso)' -f $Name, $p, $f.$p)) }
        }
        if (@('apto', 'apto con BIOS') -contains [string] $Verdict.Veredicto) { $fails.Add(('{0}: sin admin el veredicto no puede ser "{1}"' -f $Name, $Verdict.Veredicto)) }
    }
    else {
        if (@('si', 'no') -notcontains [string] $f.TpmPresent) { $fails.Add(('{0}: con admin TpmPresent="{1}" (se esperaba si/no)' -f $Name, $f.TpmPresent)) }
        if ([string] $f.TpmPresent -eq 'si') {
            if ([string]::IsNullOrWhiteSpace([string] $f.TpmSpecVersion) -or [string] $f.TpmSpecVersion -eq 'sin acceso') { $fails.Add(('{0}: con admin TpmSpecVersion "{1}"' -f $Name, $f.TpmSpecVersion)) }
            foreach ($p in @('TpmEnabled', 'TpmActivated')) {
                if (@('si', 'no') -notcontains [string] $f.$p) { $fails.Add(('{0}: con admin {1}="{2}"' -f $Name, $p, $f.$p)) }
            }
        }
        if ([string] $f.FirmwareType -eq 'UEFI' -and [string] $f.SecureBootSource -ne 'Confirm-SecureBootUEFI') { $fails.Add(('{0}: con admin + UEFI, SecureBootSource "{1}" (se esperaba Confirm-SecureBootUEFI)' -f $Name, $f.SecureBootSource)) }
    }

    [string] $res = 'PASS'
    if ($fails.Count -gt $before) { $res = 'FAIL' }
    $summary.Add(('{0}: {1} | {2} {3} build {4} | veredicto: {5} | TPM {6}/{7} spec {8} | SB {9} ({10}) | PxHlpa64 {11} | CPPC {12} | alertas {13}' -f $Name, $res, $Verdict.WindowsVersion, $f.DisplayVersion, $f.Build, $Verdict.Veredicto, $f.TpmPresent, $f.TpmEnabled, $f.TpmSpecVersion, $f.SecureBoot, $f.SecureBootSource, $f.PxHlpa64, $Verdict.Cppc, @($Verdict.Alertas).Count))
    $log.Add(('===== {0} =====' -f $Name))
    $log.Add(($Verdict | ConvertTo-Json -Depth 6))
    $log.Add('')
}

# --- Camino 1: perfil (relevo) -------------------------------------------------------------
function Invoke-Win11GateProfile {
    param([string] $Name, [bool] $ExpectAdmin)
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $prof = Get-MachineProfile
        $sw.Stop()
        $log.Add(('{0}: Get-MachineProfile {1} ms' -f $Name, $sw.ElapsedMilliseconds))
        if ($null -eq $prof.PSObject.Properties['Win11Readiness'] -or $null -eq $prof.Win11Readiness) { $fails.Add(('{0}: el perfil no trae Win11Readiness' -f $Name)); return }
        foreach ($a in @($prof.Advisories)) { $log.Add(('{0}: [HW] {1}' -f $Name, $a)) }
        Test-Win11GatePass -Name $Name -Verdict $prof.Win11Readiness -ExpectAdmin $ExpectAdmin
    } catch { $fails.Add(('{0}: tiro {1}' -f $Name, $_.Exception.Message)) }
}

# --- Camino 2: job del snapshot (solo Telemetry.ps1 en el runspace) -------------------------
function Invoke-Win11GateJob {
    param([string] $Name, [bool] $ExpectAdmin)
    $job = $null
    try {
        [string] $cpu = ''
        $cpuRaw = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $cpuRaw) { $cpu = [string] $cpuRaw.Name }
        [double] $ram = 0
        foreach ($m in @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop)) { $ram += [double] $m.Capacity / 1GB }
        [string] $tel = Join-Path $repoRoot 'modules\Telemetry.ps1'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $job = Start-Job -ScriptBlock {
            param([string] $ModPath, [string] $Cpu, [double] $Ram)
            Set-StrictMode -Version Latest
            $ErrorActionPreference = 'Stop'
            . $ModPath
            Get-WindowsReadinessFacts -CpuName $Cpu -RamGb $Ram | ConvertTo-Json -Depth 4
        } -ArgumentList @($tel, $cpu, $ram)
        $null = Wait-Job -Job $job -Timeout 120
        $sw.Stop()
        if ($job.State -ne 'Completed') { $fails.Add(('{0}: el job termino en {1}' -f $Name, $job.State)); return }
        [string] $json = (@(Receive-Job -Job $job -ErrorAction Stop) -join "`n")
        $log.Add(('{0}: job {1} ms' -f $Name, $sw.ElapsedMilliseconds))
        $facts = $json | ConvertFrom-Json
        Test-Win11GatePass -Name $Name -Verdict (Get-Win11ReadinessVerdict -Facts $facts) -ExpectAdmin $ExpectAdmin
    } catch { $fails.Add(('{0}: tiro {1}' -f $Name, $_.Exception.Message)) }
    finally { if ($null -ne $job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } }
}

if (-not $Elevated) {
    Invoke-Win11GateProfile -Name 'perfil sin admin' -ExpectAdmin $false
    Invoke-Win11GateJob -Name 'job sin admin' -ExpectAdmin $false
}
else {
    Invoke-Win11GateProfile -Name 'perfil con admin' -ExpectAdmin $true
    Invoke-Win11GateJob -Name 'job con admin' -ExpectAdmin $true
    # Sin admin simulado: el mismo lector con la prueba de elevacion en $false (shadow por scope).
    & {
        function Test-WindowsReadinessElevated { return $false }
        Invoke-Win11GateProfile -Name 'perfil sin admin (simulado)' -ExpectAdmin $false
    }
}

if ($fails.Count -gt 0) { Save-Win11Gate -Verdict 'FAIL'; exit 1 }
Save-Win11Gate -Verdict 'PASS'
exit 0
