#requires -Version 5.1
<#
  VEGA RUSH - Windows 11 optimalizáló
  Célgép: AMD Ryzen 3 5300U + Radeon Vega 6 + 16 GB RAM
  - 50 biztonságos, egyenként visszaállítható beállítás
  - Fortnite Performance Mode
  - Enable All / Disable All / Restore Defaults
  - FPS-mérés (PresentMon segítségével)
  Minden módosítás előtt az eredeti érték el van mentve: %ProgramData%\VegaRush\backup.xml
#>

# ---------- Rendszergazdai jog ----------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class VrMem {
    [DllImport("psapi.dll")] public static extern int EmptyWorkingSet(IntPtr h);
}
'@

$script:Root       = Split-Path -Parent $PSCommandPath
$script:DataDir    = Join-Path $env:ProgramData 'VegaRush'
$script:BackupFile = Join-Path $script:DataDir 'backup.xml'
$script:LogFile    = Join-Path $script:DataDir 'vegarush.log'
$script:LogBox     = $null
$script:RpDone     = $false
$script:FnMode     = $false
$script:FnApplied  = @()
$script:FnSeenPid  = 0
$script:FpsCancel  = $false
New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null

# ---------- Napló és mentés ----------
function Write-Log([string]$m) {
    $line = '{0:HH:mm:ss}  {1}' -f (Get-Date), $m
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 } catch {}
    if ($script:LogBox) { $script:LogBox.AppendText($line + "`r`n") }
}

$script:Backup = @{}
if (Test-Path $script:BackupFile) {
    try { $script:Backup = Import-Clixml -Path $script:BackupFile; if ($script:Backup -isnot [hashtable]) { $script:Backup = @{} } } catch { $script:Backup = @{} }
}
function Save-Backup { Export-Clixml -Path $script:BackupFile -InputObject $script:Backup }

# ---------- Műveleti típusok ----------
function RegOp($p, $n, $v, $k = 'DWord') { @{ T = 'reg'; P = $p; N = $n; V = $v; K = $k } }
function SvcOp($n, $v)                   { @{ T = 'svc'; N = $n; V = $v } }
function PowOp($sub, $set, $v)           { @{ T = 'pow'; Sub = $sub; Set = $set; V = $v } }
function CustomOp($n)                    { @{ T = 'custom'; N = $n } }

# ---------- Energiaterv segédek ----------
function Get-ActiveScheme {
    $o = (powercfg /getactivescheme 2>&1 | Out-String)
    $m = [regex]::Match($o, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
    if ($m.Success) { return $m.Value }
    return $null
}
function Get-PowIdx([string]$scheme, [string]$sub, [string]$set) {
    $o = (powercfg /query $scheme $sub $set 2>&1 | Out-String)
    $m = [regex]::Matches($o, '0x[0-9a-fA-F]{8}')
    if ($m.Count -ge 2) { return [Convert]::ToInt32($m[$m.Count - 2].Value.Substring(2), 16) }
    return $null
}

# ---------- Eredeti állapot mentése ----------
function Get-OpState($op) {
    if ($op.T -eq 'reg') {
        $exists = $false; $val = $null; $kind = $null
        try {
            $key = Get-Item -Path $op.P -ErrorAction Stop
            if ($key.GetValueNames() -contains $op.N) {
                $exists = $true
                $val  = $key.GetValue($op.N, $null, 'DoNotExpandEnvironmentNames')
                $kind = $key.GetValueKind($op.N).ToString()
            }
        } catch {}
        return @{ T = 'reg'; P = $op.P; N = $op.N; Exists = $exists; Val = $val; Kind = $kind }
    }
    if ($op.T -eq 'svc') {
        $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$($op.N)"
        if (-not (Test-Path $k)) { return @{ T = 'svc'; N = $op.N; Exists = $false } }
        $p = Get-ItemProperty -Path $k
        $running = $false
        try { $running = ((Get-Service -Name $op.N -ErrorAction Stop).Status -eq 'Running') } catch {}
        return @{ T = 'svc'; N = $op.N; Exists = $true; Start = $p.Start; Delayed = $p.DelayedAutostart; Running = $running }
    }
    if ($op.T -eq 'pow') {
        $scheme = Get-ActiveScheme
        $old = $null
        if ($scheme) { $old = Get-PowIdx $scheme $op.Sub $op.Set }
        return @{ T = 'pow'; Sub = $op.Sub; Set = $op.Set; Scheme = $scheme; Old = $old; Supported = ($null -ne $old) }
    }
    if ($op.T -eq 'custom') {
        if ($op.N -eq 'plan') { return @{ T = 'custom'; N = 'plan'; Orig = (Get-ActiveScheme); Created = $null } }
        if ($op.N -eq 'mmcomp') {
            $v = $null
            try { $v = [bool](Get-MMAgent).MemoryCompression } catch {}
            return @{ T = 'custom'; N = 'mmcomp'; Old = $v }
        }
    }
    return @{ T = 'none' }
}

# ---------- Beállítás alkalmazása ----------
function Set-Op($op, $st) {
    if ($op.T -eq 'reg') {
        if (-not (Test-Path $op.P)) { New-Item -Path $op.P -Force | Out-Null }
        New-ItemProperty -Path $op.P -Name $op.N -Value $op.V -PropertyType $op.K -Force | Out-Null
        return
    }
    if ($op.T -eq 'svc') {
        if (-not $st.Exists) { return }
        $mode = 'demand'
        if ($op.V -eq 'Disabled') { $mode = 'disabled' }
        sc.exe config $op.N start= $mode | Out-Null
        if ($op.V -eq 'Disabled') { Stop-Service -Name $op.N -Force -ErrorAction SilentlyContinue }
        return
    }
    if ($op.T -eq 'pow') {
        if (-not $st.Supported) { Write-Log "Kihagyva (nem támogatott ezen a gépen): $($op.Set)"; return }
        powercfg /setacvalueindex $st.Scheme $op.Sub $op.Set $op.V | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'powercfg hiba' }
        $act = Get-ActiveScheme
        if ($act) { powercfg /setactive $act | Out-Null }
        return
    }
    if ($op.T -eq 'custom') {
        if ($op.N -eq 'plan') {
            $hp = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
            $null = powercfg /setactive $hp 2>&1
            if ($LASTEXITCODE -ne 0) {
                $o = (powercfg /duplicatescheme $hp 2>&1 | Out-String)
                $m = [regex]::Match($o, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
                if (-not $m.Success) { throw 'Nem sikerült létrehozni a Nagy teljesítmény energiatervet.' }
                $st.Created = $m.Value
                powercfg /setactive $m.Value | Out-Null
            }
            return
        }
        if ($op.N -eq 'mmcomp') {
            if ($st.Old -eq $true) { Disable-MMAgent -MemoryCompression -ErrorAction Stop }
            return
        }
    }
}

# ---------- Visszaállítás ----------
function Restore-Op($st) {
    if ($st.T -eq 'reg') {
        if ($st.Exists) {
            if (-not (Test-Path $st.P)) { New-Item -Path $st.P -Force | Out-Null }
            New-ItemProperty -Path $st.P -Name $st.N -Value $st.Val -PropertyType $st.Kind -Force | Out-Null
        } else {
            Remove-ItemProperty -Path $st.P -Name $st.N -ErrorAction SilentlyContinue
        }
        return
    }
    if ($st.T -eq 'svc') {
        if (-not $st.Exists) { return }
        $mode = 'demand'
        if ($st.Start -eq 2) { if ($st.Delayed -eq 1) { $mode = 'delayed-auto' } else { $mode = 'auto' } }
        elseif ($st.Start -eq 3) { $mode = 'demand' }
        elseif ($st.Start -eq 4) { $mode = 'disabled' }
        else { return }
        sc.exe config $st.N start= $mode | Out-Null
        if ($st.Running -and $mode -ne 'disabled') { Start-Service -Name $st.N -ErrorAction SilentlyContinue }
        return
    }
    if ($st.T -eq 'pow') {
        if (-not $st.Supported) { return }
        powercfg /setacvalueindex $st.Scheme $st.Sub $st.Set $st.Old | Out-Null
        $act = Get-ActiveScheme
        if ($act) { powercfg /setactive $act | Out-Null }
        return
    }
    if ($st.T -eq 'custom') {
        if ($st.N -eq 'plan') {
            if ($st.Orig) { powercfg /setactive $st.Orig | Out-Null }
            if ($st.Created) { powercfg /delete $st.Created | Out-Null }
            return
        }
        if ($st.N -eq 'mmcomp') {
            if ($st.Old -eq $true) { Enable-MMAgent -MemoryCompression -ErrorAction Stop }
            return
        }
    }
}

function Apply-Tweak($t) {
    if ($script:Backup.ContainsKey($t.Id)) { return $true }
    $states = @()
    foreach ($op in $t.Ops) { $states += , (Get-OpState $op) }
    $ok = $true
    for ($i = 0; $i -lt $t.Ops.Count; $i++) {
        try { Set-Op $t.Ops[$i] $states[$i] }
        catch { Write-Log ("HIBA [{0}] {1}: {2}" -f $t.Id, $t.Name, $_.Exception.Message); $ok = $false; break }
    }
    if ($ok) {
        $script:Backup[$t.Id] = $states
        Save-Backup
        Write-Log ("Bekapcsolva: {0}" -f $t.Name)
    } else {
        foreach ($st in $states) { try { Restore-Op $st } catch {} }
    }
    return $ok
}

function Restore-ById([string]$id) {
    $states = $script:Backup[$id]
    $ok = $true
    foreach ($st in $states) {
        try { Restore-Op $st } catch { Write-Log ("HIBA visszaállításkor [{0}]: {1}" -f $id, $_.Exception.Message); $ok = $false }
    }
    if ($ok) { $script:Backup.Remove($id); Save-Backup; Write-Log ("Visszaállítva: {0}" -f $id) }
    return $ok
}

function New-VrRestorePoint {
    if ($script:RpDone) { return }
    $script:RpDone = $true
    try {
        Checkpoint-Computer -Description 'Vega Rush - módosítás előtt' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Write-Log 'Rendszer-visszaállítási pont létrehozva.'
    } catch {
        Write-Log ('Visszaállítási pont nem készült (a Rendszervédelem ki lehet kapcsolva, vagy 24 órán belül már készült): ' + $_.Exception.Message)
    }
}

# =====================================================================
#  A 50 OPTIMALIZÁLÁS
# =====================================================================
$script:Tweaks = New-Object System.Collections.ArrayList
function Add-Tweak($id, $cat, $name, $ops, [bool]$reboot = $false) {
    [void]$script:Tweaks.Add(@{ Id = $id; Cat = $cat; Name = $name; Ops = $ops; Reboot = $reboot })
}

$ADV = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
$CDM = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
$MMP = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$GCS = 'HKCU:\System\GameConfigStore'
$C1 = 'Windows 11 optimalizálás'
$C2 = 'Játék / Fortnite'
$C3 = 'CPU / GPU energiagazdálkodás'
$C4 = 'RAM és háttérfolyamatok'

# --- Windows 11 (19) ---
Add-Tweak 'W01' $C1 'Átlátszósági effektek kikapcsolása' @(RegOp 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'EnableTransparency' 0)
Add-Tweak 'W02' $C1 'Ablak minimalizálás/maximalizálás animáció ki' @(RegOp 'HKCU:\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' 'String')
Add-Tweak 'W03' $C1 'Tálca animációk kikapcsolása' @(RegOp $ADV 'TaskbarAnimations' 0)
Add-Tweak 'W04' $C1 'Menük gyorsabb megjelenése (50 ms)' @(RegOp 'HKCU:\Control Panel\Desktop' 'MenuShowDelay' '50' 'String')
Add-Tweak 'W05' $C1 'Aero Peek (előnézet) kikapcsolása' @(RegOp 'HKCU:\Software\Microsoft\Windows\DWM' 'EnableAeroPeek' 0)
Add-Tweak 'W06' $C1 'Indítási programok késleltetésének megszüntetése' @(RegOp 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize' 'StartupDelayInMSec' 0)
Add-Tweak 'W07' $C1 'Widgetek letiltása' @(RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0)
Add-Tweak 'W08' $C1 'Chat / Teams ikon letiltása a tálcán' @(RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Chat' 'ChatIcon' 3)
Add-Tweak 'W09' $C1 'Copilot letiltása' @((RegOp 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1), (RegOp $ADV 'ShowCopilotButton' 0))
Add-Tweak 'W10' $C1 'Webes (Bing) keresés kikapcsolása a Start menüben' @(RegOp 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1)
Add-Tweak 'W11' $C1 'Start menü ajánlások és automatikus app-telepítés ki' @((RegOp $CDM 'SystemPaneSuggestionsEnabled' 0), (RegOp $CDM 'SubscribedContent-338388Enabled' 0), (RegOp $CDM 'SilentInstalledAppsEnabled' 0))
Add-Tweak 'W12' $C1 'Tippek és javaslatok értesítések kikapcsolása' @((RegOp $CDM 'SubscribedContent-338389Enabled' 0), (RegOp $CDM 'SoftLandingEnabled' 0))
Add-Tweak 'W13' $C1 'Hirdetési azonosító kikapcsolása' @(RegOp 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0)
Add-Tweak 'W14' $C1 'Tevékenységelőzmények kikapcsolása' @((RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0), (RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 0))
Add-Tweak 'W15' $C1 'Windows hibajelentés kikapcsolása' @(RegOp 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1)
Add-Tweak 'W16' $C1 'Telemetria minimálisra' @(RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 0)
Add-Tweak 'W17' $C1 'Kézbesítés-optimalizálás (P2P letöltés) kikapcsolása' @(RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0)
Add-Tweak 'W18' $C1 'Háttéralkalmazások futásának tiltása' @(RegOp 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1)
Add-Tweak 'W19' $C1 'Edge háttérfutás és Startup Boost kikapcsolása' @((RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0), (RegOp 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0))

# --- Játék / Fortnite (13) ---
Add-Tweak 'G01' $C2 'Windows Játékmód bekapcsolása' @((RegOp 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1), (RegOp 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1))
Add-Tweak 'G02' $C2 'Game DVR (háttérfelvétel) kikapcsolása' @(RegOp $GCS 'GameDVR_Enabled' 0)
Add-Tweak 'G03' $C2 'Game Bar felvétel (AppCapture) kikapcsolása' @(RegOp 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0)
Add-Tweak 'G04' $C2 'Game Bar indítópanel és tippek kikapcsolása' @((RegOp 'HKCU:\Software\Microsoft\GameBar' 'ShowStartupPanel' 0), (RegOp 'HKCU:\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0))
Add-Tweak 'G05' $C2 'Teljes képernyős optimalizálás finomhangolása' @((RegOp $GCS 'GameDVR_FSEBehaviorMode' 2), (RegOp $GCS 'GameDVR_HonorUserFSEBehaviorMode' 1), (RegOp $GCS 'GameDVR_DXGIHonorFSEWindowsCompatible' 1))
Add-Tweak 'G06' $C2 'Játék-prioritás az ütemezőben (MMCSS)' @((RegOp "$MMP\Tasks\Games" 'GPU Priority' 8), (RegOp "$MMP\Tasks\Games" 'Priority' 6), (RegOp "$MMP\Tasks\Games" 'Scheduling Category' 'High' 'String'), (RegOp "$MMP\Tasks\Games" 'SFIO Priority' 'High' 'String'))
Add-Tweak 'G07' $C2 'Rendszerreakció az előtérnek (SystemResponsiveness 10)' @(RegOp $MMP 'SystemResponsiveness' 10)
Add-Tweak 'G08' $C2 'Hálózati throttling kikapcsolása' @(RegOp $MMP 'NetworkThrottlingIndex' ([int]-1))
Add-Tweak 'G09' $C2 'Előtérben futó program CPU-prioritás növelése' @(RegOp 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38)
Add-Tweak 'G10' $C2 'Egérgyorsítás kikapcsolása (újrabejelentkezés kell)' @((RegOp 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'), (RegOp 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'), (RegOp 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String')) $true
Add-Tweak 'G11' $C2 'Ragadós billentyűk felugró ablak kikapcsolása' @((RegOp 'HKCU:\Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'String'), (RegOp 'HKCU:\Control Panel\Accessibility\Keyboard Response' 'Flags' '122' 'String'), (RegOp 'HKCU:\Control Panel\Accessibility\ToggleKeys' 'Flags' '58' 'String'))
Add-Tweak 'G12' $C2 'Power Throttling kikapcsolása' @(RegOp 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1) $true
Add-Tweak 'G13' $C2 'Fortnite magas CPU-prioritás (mindig High)' @(RegOp 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\FortniteClient-Win64-Shipping.exe\PerfOptions' 'CpuPriorityClass' 3)

# --- Energiagazdálkodás (9) - csak hálózati (töltős) üzemmódra ---
$PROC = '54533251-82be-4824-96c1-47b60b740d00'
Add-Tweak 'P01' $C3 'Nagy teljesítményű energiaterv aktiválása' @(CustomOp 'plan')
Add-Tweak 'P02' $C3 'CPU minimum állapot 100% (töltőn)' @(PowOp $PROC '893dee8e-2bef-41e0-89c6-b55d0929964c' 100)
Add-Tweak 'P03' $C3 'CPU Boost mód: agresszív (töltőn)' @(PowOp $PROC 'be337238-0d82-4146-a960-4f3749d470c7' 2)
Add-Tweak 'P04' $C3 'Aktív hűtési házirend (töltőn)' @(PowOp $PROC '94d3a615-a899-4ac5-ae2b-e4d8f634367f' 1)
Add-Tweak 'P05' $C3 'CPU Core Parking kikapcsolása (töltőn)' @(PowOp $PROC '0cc5b647-c1df-4637-891a-dec35c318583' 100)
Add-Tweak 'P06' $C3 'PCIe energiatakarékosság (ASPM) ki (töltőn)' @(PowOp '501a4d13-42af-4429-9fd1-a8218c268e20' 'ee12f906-d277-404b-b6da-e5fa1a576df5' 0)
Add-Tweak 'P07' $C3 'USB szelektív felfüggesztés ki (töltőn)' @(PowOp '2a737441-1930-4402-8d77-b2bebba308a3' '48e6b7a6-50f5-4782-a5d4-53bb8f07e226' 0)
Add-Tweak 'P08' $C3 'SSD/HDD ne kapcsoljon le (töltőn)' @(PowOp '0012ee47-9041-4b5d-9b77-535fba8b1442' '6738e2c4-e8a5-4a42-b16a-e040e769756e' 0)
Add-Tweak 'P09' $C3 'GPU (Vega 6) energiaprofil: teljesítmény (töltőn)' @(PowOp 'e276e160-7cb0-43c6-b20b-73f5dce39954' 'a1662ab2-9d34-4e53-ba8b-2639b9e20857' 2)

# --- RAM és háttér (9) ---
Add-Tweak 'R01' $C4 'Windows kernel a RAM-ban marad (16 GB-hoz, újraindítás kell)' @(RegOp 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' 'DisablePagingExecutive' 1) $true
Add-Tweak 'R02' $C4 'Memória-tömörítés kikapcsolása (újraindítás kell)' @(CustomOp 'mmcomp') $true
Add-Tweak 'R03' $C4 'SysMain (Superfetch) szolgáltatás leállítása' @(SvcOp 'SysMain' 'Disabled')
Add-Tweak 'R04' $C4 'Diagnosztikai követés (DiagTrack) leállítása' @(SvcOp 'DiagTrack' 'Disabled')
Add-Tweak 'R05' $C4 'WAP Push üzenetkezelő (dmwappushservice) leállítása' @(SvcOp 'dmwappushservice' 'Disabled')
Add-Tweak 'R06' $C4 'Letöltött térképek szolgáltatás (MapsBroker) leállítása' @(SvcOp 'MapsBroker' 'Disabled')
Add-Tweak 'R07' $C4 'Helymeghatározás szolgáltatás (lfsvc) leállítása' @(SvcOp 'lfsvc' 'Disabled')
Add-Tweak 'R08' $C4 'Windows Search: csak igény szerinti indítás' @(SvcOp 'WSearch' 'Manual')
Add-Tweak 'R09' $C4 'Gyorsabb leállítás (szolgáltatás timeout 2 mp)' @(RegOp 'HKLM:\SYSTEM\CurrentControlSet\Control' 'WaitToKillServiceTimeout' '2000' 'String')

# =====================================================================
#  RAM-felszabadítás és háttérfolyamatok
# =====================================================================
function Get-RamInfo {
    $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
    $tot = [double]$ci.TotalPhysicalMemory
    $av  = [double]$ci.AvailablePhysicalMemory
    return @{ TotalGB = $tot / 1GB; FreeGB = $av / 1GB; UsedGB = ($tot - $av) / 1GB; Pct = [int]((($tot - $av) / $tot) * 100) }
}

function Invoke-RamTrim {
    $before = (Get-RamInfo).FreeGB
    foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
        try { [void][VrMem]::EmptyWorkingSet($p.Handle) } catch {}
    }
    Start-Sleep -Milliseconds 600
    $after = (Get-RamInfo).FreeGB
    Write-Log ('RAM felszabadítás: szabad {0:N2} GB -> {1:N2} GB (átmeneti hatás)' -f $before, $after)
}

$script:BgApps = @(
    @('OneDrive', 'OneDrive', $true),
    @('Microsoft Teams', 'ms-teams,Teams', $true),
    @('Skype', 'Skype,SkypeApp,SkypeBackgroundHost', $true),
    @('Telefonkapcsolat (Phone Link)', 'PhoneExperienceHost,YourPhone', $true),
    @('Widgets', 'Widgets,WidgetService', $true),
    @('Spotify', 'Spotify', $false),
    @('Discord', 'Discord', $false),
    @('Steam', 'steam,steamwebhelper', $false),
    @('Microsoft Edge (a nem mentett munka elveszhet!)', 'msedge', $false),
    @('Google Chrome (a nem mentett munka elveszhet!)', 'chrome', $false)
)
$script:BgChecks = @()

function Close-BackgroundApps {
    $closed = 0
    foreach ($cb in $script:BgChecks) {
        if (-not $cb.Checked) { continue }
        foreach ($n in ($cb.Tag -split ',')) {
            foreach ($p in (Get-Process -Name $n -ErrorAction SilentlyContinue)) {
                try {
                    if ($p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow(); if (-not $p.WaitForExit(2500)) { $p.Kill() } }
                    else { $p.Kill() }
                    $closed++
                } catch {}
            }
        }
    }
    Write-Log "Háttérfolyamatok bezárva: $closed"
    return $closed
}

# =====================================================================
#  FPS-mérés (PresentMon)
# =====================================================================
function Find-PresentMon {
    $c = Get-ChildItem -Path $script:Root -Filter 'PresentMon*.exe' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($c) { return $c.FullName }
    return $null
}

function Get-FpsStats([string]$csv) {
    $rows = @(Import-Csv -Path $csv)
    if ($rows.Count -lt 10) { return $null }
    $names = $rows[0].PSObject.Properties.Name
    $col = $null
    foreach ($c in @('msBetweenPresents', 'FrameTime', 'msBetweenDisplayChange')) {
        $f = $names | Where-Object { $_ -ieq $c } | Select-Object -First 1
        if ($f) { $col = $f; break }
    }
    if (-not $col) { return $null }
    $ft = New-Object 'System.Collections.Generic.List[double]'
    foreach ($r in $rows) {
        $d = 0.0
        if ([double]::TryParse([string]$r.$col, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -and $d -gt 0) { $ft.Add($d) }
    }
    if ($ft.Count -lt 10) { return $null }
    $arr = $ft.ToArray(); $n = $arr.Length
    $sum = ($arr | Measure-Object -Sum).Sum
    $sorted = [double[]]($arr | Sort-Object -Descending)
    $k1  = [Math]::Max(1, [int][Math]::Ceiling($n * 0.01))
    $k01 = [Math]::Max(1, [int][Math]::Ceiling($n * 0.001))
    $avg1  = ($sorted[0..($k1 - 1)] | Measure-Object -Average).Average
    $avg01 = ($sorted[0..($k01 - 1)] | Measure-Object -Average).Average
    return @{
        Frames = $n
        Avg    = 1000.0 * $n / $sum
        Low1   = 1000.0 / $avg1
        Low01  = 1000.0 / $avg01
        Min    = 1000.0 / $sorted[0]
        Max    = 1000.0 / $sorted[$n - 1]
    }
}

# =====================================================================
#  FELÜLET
# =====================================================================
$bg     = [Drawing.Color]::FromArgb(20, 20, 28)
$panelC = [Drawing.Color]::FromArgb(30, 30, 42)
$accent = [Drawing.Color]::FromArgb(255, 87, 51)
$fg     = [Drawing.Color]::FromArgb(235, 235, 240)
$muted  = [Drawing.Color]::FromArgb(150, 150, 165)

function New-Btn([string]$text, [int]$x, [int]$y, [int]$w, [bool]$primary = $false) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object Drawing.Point($x, $y); $b.Size = New-Object Drawing.Size($w, 36)
    $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'
    $b.ForeColor = [Drawing.Color]::White
    if ($primary) { $b.BackColor = $accent } else { $b.BackColor = [Drawing.Color]::FromArgb(55, 55, 75) }
    return $b
}
function New-Lbl([string]$text, [int]$x, [int]$y, $color, [float]$size = 9, [bool]$bold = $false) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true; $l.Location = New-Object Drawing.Point($x, $y); $l.ForeColor = $color
    $style = [Drawing.FontStyle]::Regular; if ($bold) { $style = [Drawing.FontStyle]::Bold }
    $l.Font = New-Object Drawing.Font('Segoe UI', $size, $style)
    return $l
}

$form = New-Object Windows.Forms.Form
$form.Text = 'Vega Rush'
$form.Size = New-Object Drawing.Size(840, 860)
$form.MinimumSize = New-Object Drawing.Size(840, 700)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $bg
$form.Font = New-Object Drawing.Font('Segoe UI', 9)

# --- Fejléc ---
$head = New-Object Windows.Forms.Panel
$head.Dock = 'Top'; $head.Height = 74; $head.BackColor = $panelC
$cpuName = 'AMD Ryzen 3 5300U'
try { $cpuName = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim() } catch {}
$head.Controls.Add((New-Lbl 'VEGA RUSH' 16 6 $accent 20 $true))
$head.Controls.Add((New-Lbl ($cpuName + '  |  Radeon Vega 6  |  Windows 11') 18 46 $muted 9))
$lblLive = New-Lbl '' 520 28 $fg 9 $true
$lblLive.Anchor = 'Top, Right'
$head.Controls.Add($lblLive)

# --- Állapotsor ---
$statusP = New-Object Windows.Forms.Panel
$statusP.Dock = 'Bottom'; $statusP.Height = 34; $statusP.BackColor = $panelC
$lblStatus = New-Lbl 'Kész.' 12 8 $fg 9
$statusP.Controls.Add($lblStatus)
$progress = New-Object Windows.Forms.ProgressBar
$progress.Anchor = 'Top, Right'; $progress.Location = New-Object Drawing.Point(600, 8); $progress.Size = New-Object Drawing.Size(210, 18)
$statusP.Controls.Add($progress)

$tabs = New-Object Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$tabOpt = New-Object Windows.Forms.TabPage 'Optimalizálás'
$tabFn  = New-Object Windows.Forms.TabPage 'Fortnite Performance Mode'
$tabFps = New-Object Windows.Forms.TabPage 'FPS-mérés'
$tabLog = New-Object Windows.Forms.TabPage 'Napló'
foreach ($tp in @($tabOpt, $tabFn, $tabFps, $tabLog)) { $tp.BackColor = $bg; [void]$tabs.TabPages.Add($tp) }

# ---------------- Tab 1: Optimalizálás ----------------
$scroll = New-Object Windows.Forms.Panel
$scroll.Dock = 'Fill'; $scroll.AutoScroll = $true; $scroll.BackColor = $bg

$script:Checks = @{}
$y = 8; $lastCat = ''; $num = 0
foreach ($t in $script:Tweaks) {
    if ($t.Cat -ne $lastCat) {
        $lastCat = $t.Cat
        $scroll.Controls.Add((New-Lbl $t.Cat.ToUpper() 10 ($y + 4) $accent 10 $true))
        $y += 32
    }
    $num++
    $cb = New-Object Windows.Forms.CheckBox
    $txt = ('{0:00}. {1}' -f $num, $t.Name)
    $cb.Text = $txt
    $cb.Location = New-Object Drawing.Point(18, $y)
    $cb.Size = New-Object Drawing.Size(740, 24)
    $cb.ForeColor = $fg
    $cb.Checked = $script:Backup.ContainsKey($t.Id)
    $scroll.Controls.Add($cb)
    $script:Checks[$t.Id] = $cb
    $y += 26
}
$spacer = New-Object Windows.Forms.Label
$spacer.Location = New-Object Drawing.Point(0, ($y + 10)); $spacer.Size = New-Object Drawing.Size(10, 10)
$scroll.Controls.Add($spacer)

$btnP = New-Object Windows.Forms.Panel
$btnP.Dock = 'Bottom'; $btnP.Height = 52; $btnP.BackColor = $panelC
$btnAll   = New-Btn 'Enable All' 10 8 120
$btnNone  = New-Btn 'Disable All' 138 8 120
$btnApply = New-Btn 'Alkalmaz' 266 8 130 $true
$btnRest  = New-Btn 'Restore Defaults' 404 8 170
$btnP.Controls.AddRange(@($btnAll, $btnNone, $btnApply, $btnRest))
$tabOpt.Controls.Add($scroll)
$tabOpt.Controls.Add($btnP)

function Sync-Checks {
    foreach ($t in $script:Tweaks) { $script:Checks[$t.Id].Checked = $script:Backup.ContainsKey($t.Id) }
}

function Invoke-Selection {
    $toApply = @(); $toRevert = @()
    foreach ($t in $script:Tweaks) {
        $applied = $script:Backup.ContainsKey($t.Id)
        if ($script:Checks[$t.Id].Checked -and -not $applied) { $toApply += $t }
        elseif (-not $script:Checks[$t.Id].Checked -and $applied) { $toRevert += $t }
    }
    $total = $toApply.Count + $toRevert.Count
    if ($total -eq 0) { $lblStatus.Text = 'Nincs változtatás.'; return }
    if ($toApply.Count -gt 0) { $lblStatus.Text = 'Visszaállítási pont készítése...'; $form.Refresh(); New-VrRestorePoint }
    $progress.Maximum = $total; $progress.Value = 0
    $fail = 0; $reboot = $false; $form.Cursor = 'WaitCursor'
    foreach ($t in $toRevert) {
        $lblStatus.Text = 'Visszaállítás: ' + $t.Name; [Windows.Forms.Application]::DoEvents()
        if (-not (Restore-ById $t.Id)) { $fail++ }
        $progress.Value++
    }
    foreach ($t in $toApply) {
        $lblStatus.Text = 'Alkalmazás: ' + $t.Name; [Windows.Forms.Application]::DoEvents()
        if (Apply-Tweak $t) { if ($t.Reboot) { $reboot = $true } } else { $fail++ }
        $progress.Value++
    }
    $form.Cursor = 'Default'
    Sync-Checks
    $lblStatus.Text = ('Kész. Sikeres: {0}, hiba: {1}.' -f ($total - $fail), $fail)
    $msg = 'A módosítások elkészültek.'
    if ($fail -gt 0) { $msg += "`n$fail tétel nem sikerült (részletek a Napló fülön)." }
    if ($reboot) { $msg += "`nEgyes beállítások csak újraindítás / újrabejelentkezés után lépnek érvénybe." }
    [void][Windows.Forms.MessageBox]::Show($msg, 'Vega Rush', 'OK', 'Information')
}

$btnApply.Add_Click({ Invoke-Selection })
$btnAll.Add_Click({
    $r = [Windows.Forms.MessageBox]::Show("Mind az 50 optimalizálás bekapcsolása?`nElőtte visszaállítási pont és biztonsági mentés készül, bármikor visszaállíthatod.", 'Enable All', 'YesNo', 'Question')
    if ($r -eq 'Yes') { foreach ($t in $script:Tweaks) { $script:Checks[$t.Id].Checked = $true }; Invoke-Selection }
})
$btnNone.Add_Click({
    foreach ($t in $script:Tweaks) { $script:Checks[$t.Id].Checked = $false }
    Invoke-Selection
})

function Invoke-RestoreDefaults {
    $r = [Windows.Forms.MessageBox]::Show('Minden, a Vega Rush által módosított beállítás visszaáll az eredeti értékre. Folytatod?', 'Restore Defaults', 'YesNo', 'Warning')
    if ($r -ne 'Yes') { return }
    $ids = @($script:Backup.Keys)
    $progress.Maximum = [Math]::Max(1, $ids.Count); $progress.Value = 0
    $fail = 0; $form.Cursor = 'WaitCursor'
    foreach ($id in $ids) {
        $lblStatus.Text = 'Visszaállítás: ' + $id; [Windows.Forms.Application]::DoEvents()
        if (-not (Restore-ById $id)) { $fail++ }
        $progress.Value++
    }
    $form.Cursor = 'Default'
    $script:FnMode = $false; $script:FnApplied = @()
    $btnFn.Text = 'Fortnite Performance Mode: KI'; $btnFn.BackColor = [Drawing.Color]::FromArgb(55, 55, 75)
    Sync-Checks
    $lblStatus.Text = ('Eredeti beállítások visszaállítva. Hibák: {0}.' -f $fail)
    [void][Windows.Forms.MessageBox]::Show("Az eredeti beállítások visszaálltak.`nA teljes hatáshoz indítsd újra a gépet.", 'Vega Rush', 'OK', 'Information')
}
$btnRest.Add_Click({ Invoke-RestoreDefaults })

# ---------------- Tab 2: Fortnite Performance Mode ----------------
$FnPreset = @('G01', 'G02', 'G03', 'G05', 'G06', 'G07', 'G08', 'G09', 'G12', 'G13', 'P01', 'P02', 'P03', 'P05', 'P06')

$tabFn.Controls.Add((New-Lbl 'Egy gombos játékmód: a játék-, energia- és CPU-prioritás beállításokat kapcsolja be, majd KI-kapcsoláskor csak azokat állítja vissza.' 14 12 $muted 9))
$btnFn = New-Btn 'Fortnite Performance Mode: KI' 14 40 300 $false
$btnFn.Height = 44; $btnFn.Font = New-Object Drawing.Font('Segoe UI', 11, [Drawing.FontStyle]::Bold)
$tabFn.Controls.Add($btnFn)
$tabFn.Controls.Add((New-Lbl 'Ajánlott töltőn használni. Ha a Fortnite fut, a program automatikusan High prioritásra állítja.' 14 90 $muted 9))

$tabFn.Controls.Add((New-Lbl 'HÁTTÉRPROGRAMOK BEZÁRÁSA' 14 122 $accent 10 $true))
$fy = 150
foreach ($app in $script:BgApps) {
    $cb = New-Object Windows.Forms.CheckBox
    $cb.Text = $app[0]; $cb.Tag = $app[1]; $cb.Checked = $app[2]
    $cb.Location = New-Object Drawing.Point(20, $fy); $cb.Size = New-Object Drawing.Size(520, 22); $cb.ForeColor = $fg
    $tabFn.Controls.Add($cb); $script:BgChecks += $cb
    $fy += 24
}
$chkAuto = New-Object Windows.Forms.CheckBox
$chkAuto.Text = 'A kijelöltek bezárása automatikusan, amikor a Fortnite elindul (Performance Mode alatt)'
$chkAuto.Location = New-Object Drawing.Point(20, $fy + 4); $chkAuto.Size = New-Object Drawing.Size(700, 22); $chkAuto.ForeColor = $fg
$tabFn.Controls.Add($chkAuto)
$fy += 36
$btnClose = New-Btn 'Kijelöltek bezárása most' 20 $fy 210
$btnTrim  = New-Btn 'RAM felszabadítás' 238 $fy 170
$tabFn.Controls.Add($btnClose); $tabFn.Controls.Add($btnTrim)
$fy += 50

$tabFn.Controls.Add((New-Lbl 'JÁTÉKON BELÜLI BEÁLLÍTÁSOK (Fortnite -> Beállítások -> Videó)' 14 $fy $accent 10 $true))
$tipBox = New-Object Windows.Forms.TextBox
$tipBox.Multiline = $true; $tipBox.ReadOnly = $true; $tipBox.ScrollBars = 'Vertical'
$tipBox.Location = New-Object Drawing.Point(20, ($fy + 28)); $tipBox.Size = New-Object Drawing.Size(770, 150)
$tipBox.Anchor = 'Top, Left, Right, Bottom'
$tipBox.BackColor = $panelC; $tipBox.ForeColor = $fg; $tipBox.BorderStyle = 'None'
$tipBox.Text = ("- Renderelési mód: Teljesítmény (Performance / legalacsonyabb minőség)`r`n" +
    "- Képkockasebesség-korlát: 60 (ha ingadozik: 30-45 az egyenletesebb élményért)`r`n" +
    "- 3D felbontás: 75-85% (a Vega 6 iGPU-nál ez adja a legnagyobb FPS-nyereséget)`r`n" +
    "- Nanite, Lumen / globális megvilágítás, árnyékok, anti-aliasing: Ki / Alacsony`r`n" +
    "- Textúrák, effektek, utófeldolgozás: Alacsony; V-Sync: Ki`r`n" +
    "- Kétcsatornás (dual-channel) RAM jelentősen gyorsítja az integrált Vega GPU-t`r`n" +
    "- Az FPS-mérés fülön ellenőrizheted a hatást (előtte/utána)")
$tabFn.Controls.Add($tipBox)

$btnFn.Add_Click({
    if (-not $script:FnMode) {
        $script:FnApplied = @()
        foreach ($id in $FnPreset) { if (-not $script:Backup.ContainsKey($id)) { $script:FnApplied += $id } ; $script:Checks[$id].Checked = $true }
        Invoke-Selection
        $script:FnMode = $true
        $btnFn.Text = 'Fortnite Performance Mode: BE'; $btnFn.BackColor = $accent
        Write-Log 'Fortnite Performance Mode BE'
    } else {
        foreach ($id in $script:FnApplied) { $script:Checks[$id].Checked = $false }
        Invoke-Selection
        $script:FnApplied = @(); $script:FnMode = $false; $script:FnSeenPid = 0
        $btnFn.Text = 'Fortnite Performance Mode: KI'; $btnFn.BackColor = [Drawing.Color]::FromArgb(55, 55, 75)
        Write-Log 'Fortnite Performance Mode KI'
    }
})
$btnClose.Add_Click({ $n = Close-BackgroundApps; $lblStatus.Text = "Bezárt folyamatok: $n" })
$btnTrim.Add_Click({ $form.Cursor = 'WaitCursor'; Invoke-RamTrim; $form.Cursor = 'Default'; $lblStatus.Text = 'RAM felszabadítás kész.' })

$timerFn = New-Object Windows.Forms.Timer
$timerFn.Interval = 4000
$timerFn.Add_Tick({
    if (-not $script:FnMode) { return }
    $procs = @(Get-Process -Name 'FortniteClient-Win64-Shipping' -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        try {
            if ($p.PriorityClass -ne [Diagnostics.ProcessPriorityClass]::High) { $p.PriorityClass = [Diagnostics.ProcessPriorityClass]::High }
            if ($script:FnSeenPid -ne $p.Id) {
                $script:FnSeenPid = $p.Id
                Write-Log 'Fortnite észlelve: prioritás High.'
                if ($chkAuto.Checked) { [void](Close-BackgroundApps) }
            }
        } catch {}
    }
})
$timerFn.Start()

# ---------------- Tab 3: FPS-mérés ----------------
$tabFps.Controls.Add((New-Lbl 'Valós FPS-mérés a Microsoft PresentMon eszközzel (nyílt forráskódú, ingyenes).' 14 12 $fg 9 $true))
$lblPm = New-Lbl '' 14 36 $muted 9
$tabFps.Controls.Add($lblPm)
$tabFps.Controls.Add((New-Lbl 'Folyamat neve:' 14 74 $fg 9))
$txtProc = New-Object Windows.Forms.TextBox
$txtProc.Text = 'FortniteClient-Win64-Shipping.exe'; $txtProc.Location = New-Object Drawing.Point(130, 70); $txtProc.Size = New-Object Drawing.Size(300, 24)
$tabFps.Controls.Add($txtProc)
$tabFps.Controls.Add((New-Lbl 'Mérés hossza (mp):' 14 108 $fg 9))
$numDur = New-Object Windows.Forms.NumericUpDown
$numDur.Minimum = 10; $numDur.Maximum = 300; $numDur.Value = 30; $numDur.Location = New-Object Drawing.Point(150, 104); $numDur.Size = New-Object Drawing.Size(80, 24)
$tabFps.Controls.Add($numDur)
$tabFps.Controls.Add((New-Lbl 'Indítási késleltetés (mp):' 260 108 $fg 9))
$numDelay = New-Object Windows.Forms.NumericUpDown
$numDelay.Minimum = 0; $numDelay.Maximum = 30; $numDelay.Value = 8; $numDelay.Location = New-Object Drawing.Point(420, 104); $numDelay.Size = New-Object Drawing.Size(70, 24)
$tabFps.Controls.Add($numDelay)
$tabFps.Controls.Add((New-Lbl 'Címke:' 14 142 $fg 9))
$cmbLabel = New-Object Windows.Forms.ComboBox
$cmbLabel.DropDownStyle = 'DropDown'; [void]$cmbLabel.Items.AddRange(@('Előtte', 'Utána', 'Fortnite Mode', 'Teszt'))
$cmbLabel.Text = 'Előtte'; $cmbLabel.Location = New-Object Drawing.Point(130, 138); $cmbLabel.Size = New-Object Drawing.Size(200, 24)
$tabFps.Controls.Add($cmbLabel)

$btnFpsStart  = New-Btn 'Mérés indítása' 14 176 180 $true
$btnFpsCancel = New-Btn 'Megszakítás' 202 176 140
$btnFpsCancel.Enabled = $false
$tabFps.Controls.Add($btnFpsStart); $tabFps.Controls.Add($btnFpsCancel)
$tabFps.Controls.Add((New-Lbl 'Indítás után válts a játékra (a késleltetés alatt), a mérés a játék futása közben történik.' 14 220 $muted 9))

$fpsBox = New-Object Windows.Forms.TextBox
$fpsBox.Multiline = $true; $fpsBox.ReadOnly = $true; $fpsBox.ScrollBars = 'Vertical'
$fpsBox.Font = New-Object Drawing.Font('Consolas', 10)
$fpsBox.Location = New-Object Drawing.Point(14, 248); $fpsBox.Size = New-Object Drawing.Size(780, 300)
$fpsBox.Anchor = 'Top, Left, Right, Bottom'
$fpsBox.BackColor = $panelC; $fpsBox.ForeColor = $fg; $fpsBox.BorderStyle = 'None'
$tabFps.Controls.Add($fpsBox)

function Update-PmLabel {
    $pm = Find-PresentMon
    if ($pm) { $lblPm.Text = 'PresentMon megtalálva: ' + (Split-Path $pm -Leaf); $lblPm.ForeColor = [Drawing.Color]::FromArgb(110, 220, 130) }
    else {
        $lblPm.Text = 'PresentMon nincs a program mellett. Töltsd le: github.com/GameTechDev/PresentMon/releases  (PresentMon-*-x64.exe), és tedd a VegaRush.ps1 mellé.'
        $lblPm.ForeColor = $accent
    }
}
Update-PmLabel

$btnFpsCancel.Add_Click({ $script:FpsCancel = $true })
$btnFpsStart.Add_Click({
    Update-PmLabel
    $pm = Find-PresentMon
    if (-not $pm) { [void][Windows.Forms.MessageBox]::Show("A PresentMon nincs a VegaRush.ps1 mellett.`n`nTöltsd le a PresentMon konzolos exe-t (github.com/GameTechDev/PresentMon/releases), másold a script mellé, majd próbáld újra.", 'FPS-mérés', 'OK', 'Information'); return }
    $proc = $txtProc.Text.Trim()
    if ($proc -eq '') { return }
    $dur = [int]$numDur.Value; $delay = [int]$numDelay.Value
    $csv = Join-Path $env:TEMP ('vegarush_fps_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))
    $script:FpsCancel = $false
    $btnFpsStart.Enabled = $false; $btnFpsCancel.Enabled = $true
    $progress.Maximum = $delay + $dur; $progress.Value = 0

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $delay -and -not $script:FpsCancel) {
        $lblStatus.Text = ('Indulás {0} mp múlva - válts a játékra!' -f [int]($delay - $sw.Elapsed.TotalSeconds))
        $progress.Value = [Math]::Min($progress.Maximum, [int]$sw.Elapsed.TotalSeconds)
        [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200
    }
    $p = $null
    if (-not $script:FpsCancel) {
        $ver = 0
        try { $ver = (Get-Item $pm).VersionInfo.FileMajorPart } catch {}
        $isV2 = ($ver -ge 2) -or ((Split-Path $pm -Leaf) -match '2\.\d')
        if ($isV2) { $args = "--process_name `"$proc`" --output_file `"$csv`" --timed $dur --terminate_after_timed --stop_existing_session --no_console_stats" }
        else       { $args = "-process_name `"$proc`" -output_file `"$csv`" -timed $dur -terminate_after_timed -stop_existing_session" }
        try { $p = Start-Process -FilePath $pm -ArgumentList $args -WindowStyle Hidden -PassThru } catch { Write-Log ('PresentMon indítási hiba: ' + $_.Exception.Message) }
        $sw2 = [Diagnostics.Stopwatch]::StartNew()
        while ($p -and -not $p.HasExited -and -not $script:FpsCancel -and $sw2.Elapsed.TotalSeconds -lt ($dur + 20)) {
            $lblStatus.Text = ('Mérés folyamatban: {0} / {1} mp' -f [int]$sw2.Elapsed.TotalSeconds, $dur)
            $progress.Value = [Math]::Min($progress.Maximum, $delay + [int]$sw2.Elapsed.TotalSeconds)
            [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200
        }
        if ($p -and -not $p.HasExited) { try { $p.Kill() } catch {} }
        Start-Sleep -Milliseconds 400
    }
    $btnFpsStart.Enabled = $true; $btnFpsCancel.Enabled = $false; $progress.Value = 0

    if ($script:FpsCancel) { $lblStatus.Text = 'Mérés megszakítva.'; return }
    $stats = $null
    if (Test-Path $csv) { try { $stats = Get-FpsStats $csv } catch { Write-Log ('FPS elemzési hiba: ' + $_.Exception.Message) } }
    if (-not $stats) {
        $lblStatus.Text = 'Nincs mérési adat.'
        [void][Windows.Forms.MessageBox]::Show("Nem érkezett képkocka-adat.`nFut a játék a megadott folyamatnévvel? (Feladatkezelő -> Részletek)", 'FPS-mérés', 'OK', 'Warning')
        return
    }
    $line = ('[{0:HH:mm:ss}] {1,-14} Átlag: {2,6:N1} FPS | 1% low: {3,6:N1} | 0.1% low: {4,6:N1} | Min: {5,6:N1} | Max: {6,6:N1} | Képkockák: {7}' -f (Get-Date), $cmbLabel.Text, $stats.Avg, $stats.Low1, $stats.Low01, $stats.Min, $stats.Max, $stats.Frames)
    $fpsBox.AppendText($line + "`r`n`r`n")
    Write-Log ('FPS: ' + $line)
    try {
        $docs = [Environment]::GetFolderPath('MyDocuments'); $out = Join-Path $docs 'VegaRush_FPS.csv'
        if (-not (Test-Path $out)) { Add-Content -Path $out -Value 'Datum;Cimke;AtlagFPS;Low1;Low01;Min;Max;Kepkockak' -Encoding UTF8 }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        Add-Content -Path $out -Value ('{0:yyyy-MM-dd HH:mm:ss};{1};{2};{3};{4};{5};{6};{7}' -f (Get-Date), $cmbLabel.Text, $stats.Avg.ToString('F1', $inv), $stats.Low1.ToString('F1', $inv), $stats.Low01.ToString('F1', $inv), $stats.Min.ToString('F1', $inv), $stats.Max.ToString('F1', $inv), $stats.Frames) -Encoding UTF8
    } catch {}
    $lblStatus.Text = ('Átlag: {0:N1} FPS | 1% low: {1:N1} FPS' -f $stats.Avg, $stats.Low1)
})

# ---------------- Tab 4: Napló ----------------
$logBox = New-Object Windows.Forms.TextBox
$logBox.Multiline = $true; $logBox.ReadOnly = $true; $logBox.ScrollBars = 'Vertical'; $logBox.Dock = 'Fill'
$logBox.BackColor = $panelC; $logBox.ForeColor = $fg; $logBox.BorderStyle = 'None'; $logBox.Font = New-Object Drawing.Font('Consolas', 9)
$tabLog.Controls.Add($logBox)
$script:LogBox = $logBox

# ---------- Élő rendszerállapot ----------
$cpuCounter = $null
try { $cpuCounter = New-Object Diagnostics.PerformanceCounter('Processor Information', '% Processor Utility', '_Total'); [void]$cpuCounter.NextValue() }
catch { try { $cpuCounter = New-Object Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total'); [void]$cpuCounter.NextValue() } catch { $cpuCounter = $null } }
$timerLive = New-Object Windows.Forms.Timer
$timerLive.Interval = 3000
$timerLive.Add_Tick({
    try {
        $r = Get-RamInfo
        $cpu = 0; if ($cpuCounter) { $cpu = [Math]::Min(100, [int]$cpuCounter.NextValue()) }
        $lblLive.Text = ('CPU {0}%   |   RAM {1:N1}/{2:N1} GB ({3}%)' -f $cpu, $r.UsedGB, $r.TotalGB, $r.Pct)
    } catch {}
})
$timerLive.Start()

$form.Controls.Add($tabs)
$form.Controls.Add($head)
$form.Controls.Add($statusP)

# A Fortnite-mód állapota újraindítás után: ha a preset-tételek mind be vannak kapcsolva, jelezzük
$form.Add_Shown({
    Write-Log 'Vega Rush elindult.'
    $form.Activate()
})
$form.Add_FormClosing({ $timerLive.Stop(); $timerFn.Stop() })

try {
    [void][Windows.Forms.Application]::Run($form)
} catch {
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Vega Rush - hiba', 'OK', 'Error')
}
