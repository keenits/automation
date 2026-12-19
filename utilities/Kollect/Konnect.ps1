# Konnect.ps1 (KIT Migration Restore)
# Restores QOL settings collected by Kollect.ps1 to the currently signed-in user.
# Run interactively in the user's session (e.g. Automate Console Execute). Elevates itself if needed.
# Expects exactly one user folder or one user zip in C:\ProgramData\Automation\Kollect (copied from the source machine).

# Release number, shared with Kollect.ps1; bump both and publish a GitHub release on every change
$KitVersion = '1.2.2'

# No desktop session (e.g. run as SYSTEM by the Automate agent): prompts cannot be shown, so exit
if ((Get-Process -Id $PID).SessionId -eq 0) {
    Write-Output 'KIT Migration Restore must be run interactively in the user session (e.g. Automate Console Execute). Exiting.'
    exit 1
}

# Elevate if needed (UAC / AutoElevate)
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process "$PSHOME\powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

# Relaunch in 64-bit PowerShell if started from a 32-bit host
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    & 'C:\Windows\sysnative\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$Source = 'C:\ProgramData\Automation\Kollect'
# Older runs used C:\temp\Kollect: use it only when the new folder holds no snapshot and the old one does (remove once everyone has switched)
$LegacySource = 'C:\temp\Kollect'
function Test-Snapshot ($Path) { [bool](@(Get-ChildItem $Path -Directory -ErrorAction SilentlyContinue) + @(Get-ChildItem "$Path\*.zip" -ErrorAction SilentlyContinue)) }
$usingLegacy = -not (Test-Snapshot $Source) -and (Test-Snapshot $LegacySource)
if ($usingLegacy) { $Source = $LegacySource }

# Profiles ignored when finding the signed-in user, by profile folder name (keep in sync with Kollect.ps1)
$ExcludeUsers = @(
    '~*aeadmin*'
	'defaultuser*'
	'WDAGUtilityAccount'
	'WsiAccount'
	'keenadmin*'
    'svc_automate*'
	'administrator*'
	'svc_scan*'
)

function Test-Excluded ($Name) { [bool]($ExcludeUsers | Where-Object { $Name -like $_ }) }

# Restored / to-do items for the summary file, picked up from log lines
$Restored = New-Object System.Collections.Generic.List[string]
$ToDo     = New-Object System.Collections.Generic.List[string]

# ---- HTML report helpers ----
$ReportCss = 'body{font-family:Segoe UI,Arial,sans-serif;font-size:13px;margin:20px;color:#222}h1{font-size:18px;margin-bottom:4px}h2{font-size:15px;margin:18px 0 6px}table{border-collapse:collapse;margin:6px 0}th,td{border:1px solid #ccc;padding:3px 8px;text-align:left;vertical-align:top}th{background:#eee}summary{cursor:pointer;font-weight:600;margin-top:8px}.meta{color:#555}.missing td{color:#a00;font-weight:600}.notfound{color:#888}.warn li{color:#a60}'
function ConvertTo-HtmlText ($Text) { [System.Net.WebUtility]::HtmlEncode("$Text") }
function ConvertTo-HtmlList ($Items, $Class) {
    $i = @($Items | Where-Object { $_ })
    if (-not $i.Count) { return '<p>None</p>' }
    "<ul class=""$Class"">" + (($i | ForEach-Object { '<li>' + (ConvertTo-HtmlText $_) + '</li>' }) -join '') + '</ul>'
}
function ConvertTo-HtmlSection ($Title, $Rows, [switch]$Open) {
    $r = @($Rows | Where-Object { $_ })
    $o = if ($Open) { ' open' } else { '' }
    if (-not $r.Count) { return "<details$o><summary>$Title (0)</summary><p>None</p></details>" }
    $table = ($r | ConvertTo-Html -Fragment) -join ''
    "<details$o><summary>$Title ($($r.Count))</summary>$table</details>"
}
function New-HtmlPage ($Title, $Body) {
    "<!DOCTYPE html><html><head><meta charset=""utf-8""><title>$(ConvertTo-HtmlText $Title)</title><style>$ReportCss</style></head><body>$Body</body></html>"
}

function Write-Log ($Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message"
    Write-Host $line
    Add-Content -Path "$Source\Restore.log" -Value $line
    if ($Message -like '  MANUAL: *')         { $ToDo.Add($Message.Substring(10)) }
    elseif ($Message -like '  Import failed*') { $ToDo.Add("FAILED: $($Message.Trim())") }
    elseif ($Message -like '  *restored*')     { $Restored.Add($Message.Trim()) }
}

# 'a, b and c' from a list (to-dos and tech notes)
function Join-NoteList ($Items) {
    $i = @($Items)
    if ($i.Count -le 1) { "$i" } else { ($i[0..($i.Count - 2)] -join ', ') + ' and ' + $i[-1] }
}

# Logs, waits for the tech, then exits
function Stop-Restore ($Message) {
    Write-Log $Message
    Read-Host 'Press Enter to close'
    exit 1
}

# Swaps the SID placeholder for the target user's SID and imports
# Reads the VPN entries (Type=2) from a rasphone.pbk phonebook; Lines keeps each raw section for restore
function Get-VpnEntries ($Path) {
    if (-not (Test-Path $Path)) { return @() }
    $entries = @(); $cur = $null
    foreach ($line in Get-Content $Path) {
        if ($line -match '^\[(.+)\]$') {
            if ($cur) { $entries += $cur }
            $cur = [pscustomobject]@{ Name = $Matches[1]; Lines = @($line); Fields = @{} }
        } elseif ($cur) {
            $cur.Lines += $line
            if ($line -match '^([^=]+)=(.*)$' -and -not $cur.Fields.ContainsKey($Matches[1])) { $cur.Fields[$Matches[1]] = $Matches[2] }
        }
    }
    if ($cur) { $entries += $cur }
    $types = @{ '1' = 'PPTP'; '2' = 'PPTP'; '3' = 'L2TP'; '4' = 'L2TP'; '5' = 'SSTP'; '6' = 'SSTP'; '7' = 'IKEv2'; '8' = 'IKEv2'; '14' = 'IKEv2' }
    $entries | Where-Object { $_.Fields['Type'] -eq '2' } | ForEach-Object {
        $s = "$($_.Fields['VpnStrategy'])"
        $_ | Add-Member Server $_.Fields['PhoneNumber'] -PassThru | Add-Member VpnType $(if ($types.ContainsKey($s)) { $types[$s] } else { 'Automatic' }) -PassThru
    }
}

function Import-UserReg ($File) {
    if (-not (Test-Path $File)) { return }
    $tmp = "$Source\import.reg"
    (Get-Content $File -Raw -Encoding Unicode).Replace('HKEY_USERS\__SID__', "HKEY_USERS\$sid") | Set-Content $tmp -Encoding Unicode
    reg import $tmp 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Log "  Import failed: $File" }
    Remove-Item $tmp -Force
}

# Black console to match the brand colors
$Host.UI.RawUI.BackgroundColor = 'Black'
Clear-Host

# Banner letters are stored as plain placeholders (# = | [ ] { }) and swapped for box-drawing characters when
# printed, so this file stays plain ASCII for PowerShell 5.1
$banner = @'
##]  ##] ######] ###]   ##]###]   ##]#######] ######]########]
##| ##[}##[===##]####]  ##|####]  ##|##[====}##[====}{==##[==}
#####[} ##|   ##|##[##] ##|##[##] ##|#####]  ##|        ##|
##[=##] ##|   ##|##|{##]##|##|{##]##|##[==}  ##|        ##|
##|  ##]{######[}##| {####|##| {####|#######]{######]   ##|
{=}  {=} {=====} {=}  {===}{=}  {===}{======} {=====}   {=}
'@
$boxMap = @{ '#' = 0x2588; '=' = 0x2550; '|' = 0x2551; '[' = 0x2554; ']' = 0x2557; '{' = 0x255A; '}' = 0x255D }
foreach ($k in $boxMap.Keys) { $banner = $banner.Replace($k, [string][char]$boxMap[$k]) }
$bLines  = @('') + ($banner -split "`r?`n")
$bWidth  = ($bLines | Measure-Object Length -Maximum).Maximum
$tagline = "KIT Profile Migration Assistant  |  Restore  |  v$KitVersion"
$bLines += '', ((' ' * [math]::Max(0, [int](($bWidth - $tagline.Length) / 2))) + $tagline), ''
# Brand orange (true color where the console supports it, DarkYellow otherwise)
$esc = [char]27
foreach ($l in $bLines) {
    if ($Host.UI.SupportsVirtualTerminal) { Write-Host "  $esc[38;2;255;130;0m$l$esc[0m" }
    else { Write-Host "  $l" -ForegroundColor DarkYellow }
}

if ($usingLegacy) {
    Write-Host "  Using the old location $LegacySource. From now on, copy snapshots to C:\ProgramData\Automation\Kollect." -ForegroundColor Yellow
    Write-Host ''
}

try {
    New-Item -Path $Source -ItemType Directory -Force -ErrorAction Stop | Out-Null
} catch {
    Write-Host "Cannot create $Source ($($_.Exception.Message)). Check EFS or permissions. Exiting." -ForegroundColor Red
    Read-Host 'Press Enter to close'
    exit 1
}

# ---- Source folder ----
$userFolders = @(Get-ChildItem $Source -Directory -ErrorAction SilentlyContinue)

# No folder copied over: extract the zip if there is exactly one
if ($userFolders.Count -eq 0) {
    $zips = @(Get-ChildItem "$Source\*.zip" -ErrorAction SilentlyContinue)
    if ($zips.Count -eq 1) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $dest = "$Source\$($zips[0].BaseName)"
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zips[0].FullName, $dest)
        Write-Log "Extracted $($zips[0].Name)"
        $userFolders = @(Get-Item $dest)
    }
}

if ($userFolders.Count -ne 1) {
    Stop-Restore "Expected exactly one user folder (or one zip) in $Source, found $($userFolders.Count) folders. Exiting."
}
$in = $userFolders[0].FullName

# ---- Target user (owner of explorer.exe) ----
$explorers = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")
if (-not $explorers) {
    Stop-Restore 'No signed-in user found (explorer.exe not running). Exiting.'
}
$profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$sids = @($explorers | ForEach-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid).Sid } | Sort-Object -Unique |
    Where-Object { -not (Test-Excluded ([string](Get-ItemProperty "$profileList\$_" -ErrorAction SilentlyContinue).ProfileImagePath).Split('\')[-1]) })
if ($sids.Count -eq 0) {
    Stop-Restore 'Only excluded (service) accounts are signed in. Sign in as the target user and re-run. Exiting.'
}
if ($sids.Count -gt 1) {
    Stop-Restore "Explorer is running for $($sids.Count) non-excluded users ($($sids -join ', ')). Sign out all users except the target and re-run. Exiting."
}
$sid         = $sids[0]
$profilePath = (Get-ItemProperty "$profileList\$sid").ProfileImagePath
$hive        = "Registry::HKEY_USERS\$sid"
$appRoam     = "$profilePath\AppData\Roaming"
$appLocal    = "$profilePath\AppData\Local"

# ---- Readiness check (warnings only; tech decides at the confirmation prompt) ----
$Readiness = New-Object System.Collections.Generic.List[string]
function Add-Check ($Ok, $Text) {
    if ($Ok) { Write-Host "    OK    $Text" -ForegroundColor Green }
    else     { Write-Host "    WARN  $Text" -ForegroundColor Yellow; $Readiness.Add($Text) }
}

# Default apps (browser, PDF, mail) the user picked; Windows protects these keys, so Konnect only compares them.
# Newer builds keep the choice under UserChoiceLatest, older ones under UserChoice.
function Get-AppFromProgId ($ProgId) {
    if (-not $ProgId) { return '' }
    switch -Regex ($ProgId) {
        '^Chrome'           { return 'Google Chrome' }
        '^MSEdge'           { return 'Microsoft Edge' }
        '^Firefox'          { return 'Mozilla Firefox' }
        '^Acrobat\.'        { return 'Adobe Acrobat' }
        '^AcroExch\.'       { return 'Adobe Acrobat Reader' }
        '^(Bluebeam|Revu)'  { return 'Bluebeam Revu' }
        '^Outlook\.'        { return 'Outlook (classic)' }
    }
    $name = (Get-ItemProperty "Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes\$ProgId\Application" -ErrorAction SilentlyContinue).ApplicationName
    if ($name -and $name -notlike '@*') { $name } else { $ProgId }
}
function Get-DefaultApps ($Hive) {
    $assoc = [ordered]@{
        'browser'  = "$Hive\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\http"
        'PDF app'  = "$Hive\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.pdf"
        'mail app' = "$Hive\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\mailto"
    }
    foreach ($t in $assoc.Keys) {
        $progId = $null
        foreach ($sub in 'UserChoiceLatest\ProgId', 'UserChoiceLatest', 'UserChoice') {
            if (-not $progId) { $progId = (Get-ItemProperty "$($assoc[$t])\$sub" -ErrorAction SilentlyContinue).ProgId }
        }
        if ($progId) { [pscustomobject]@{ Type = $t; ProgId = $progId; App = Get-AppFromProgId $progId } }
    }
}

# Installed apps on this machine (machine-wide and this user's per-user installs)
$here = foreach ($path in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                          'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                          "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\*") {
    Get-ItemProperty $path -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } | Select-Object -ExpandProperty DisplayName
}
$hereStore = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
    Where-Object { $_.PackageUserInformation | Where-Object { "$_" -like "*$sid*" -and "$_" -like '*Installed*' } } |
    Select-Object -ExpandProperty Name
function Test-Installed ($Pattern) { [bool](@($here) + @($hereStore) | Where-Object { $_ -like $Pattern }) }

# Loose app-name key: drops versions, architecture, language codes and bracketed text so
# "Zoom Workplace (64-bit) 6.2.3" and "Zoom Workplace" compare equal
function Get-AppKey ($Name) {
    $n = "$Name".ToLower()
    $n = $n -replace '\(.*?\)|\[.*?\]', ' '
    $n = $n -replace '\s-\s[a-z]{2}-[a-z]{2}\b', ' '
    $n = $n -replace '\b(x64|x86|amd64|arm64|64-bit|32-bit|64 bit|32 bit)\b', ' '
    $n = $n -replace '\bv?\d+(\.\d+)+\b', ' '
    ($n -replace '[^a-z0-9]+', ' ').Trim()
}
# Key -> name as installed here
$hereMap = @{}
foreach ($n in @($here) + @($hereStore)) { $k = Get-AppKey $n; if ($k -and -not $hereMap.ContainsKey($k)) { $hereMap[$k] = $n } }

# Returns the matching app name on this machine, or $null if not found
function Find-AppMatch ($Name) {
    $k = Get-AppKey $Name
    if (-not $k) { return $null }
    if ($hereMap.ContainsKey($k)) { return $hereMap[$k] }
    foreach ($h in $hereMap.Keys) {
        if ($k.Length -ge 6 -and $h.Length -ge 6 -and ($h.StartsWith($k) -or $k.StartsWith($h))) { return $hereMap[$h] }
    }
    $null
}
# Looser match for a different version: also drops a trailing whole number or year ("Snagit 13" and "Snagit 2024" both
# become "snagit"; "AutoCAD 2023 - English" and "AutoCAD 2025 - English" match too). Report and pin check only; readiness and the install list stay on exact matches (Autodesk years matter).
function Get-AppFamily ($Name) { ((Get-AppKey $Name) -replace '\b(19|20)\d\d\b', ' ' -replace '(\s+\d+)+$', '' -replace '\s+', ' ').Trim() }
$hereFamily = @{}
foreach ($n in @($here) + @($hereStore)) { $f = Get-AppFamily $n; if ($f.Length -ge 4 -and -not $hereFamily.ContainsKey($f)) { $hereFamily[$f] = $n } }
function Find-AppOtherVersion ($Name) { $f = Get-AppFamily $Name; if ($f.Length -ge 4 -and $hereFamily.ContainsKey($f)) { $hereFamily[$f] } }

Write-Host '  Readiness check:'

$officeData = (Test-Path "$in\Templates") -or (Test-Path "$in\XLSTART") -or (Test-Path "$in\OfficeUI")
if ($officeData -or (Test-Path "$in\Signatures")) {
    Add-Check ((Test-Installed 'Microsoft 365*') -or (Test-Installed 'Microsoft Office*')) 'Microsoft Office installed'
}
if (Test-Path "$in\Signatures") {
    Add-Check (Test-Path 'C:\Program Files\Microsoft Office\root\Office16\OUTLOOK.EXE') 'Classic Outlook installed (signatures)'
}
if (Test-Path "$in\TeamsBackgrounds") {
    Add-Check (Test-Path "$appLocal\Packages\MSTeams_8wekyb3d8bbwe") 'Teams set up for this user (backgrounds)'
}
if (Test-Path "$in\Bluebeam") {
    $bbInstalled = Test-Installed 'Bluebeam Revu*'
    Add-Check $bbInstalled 'Bluebeam Revu installed'
    if ($bbInstalled) {
        # Revu builds its settings folder on first launch (the sign-in screen is enough); restoring before that risks Revu writing defaults over the restored files
        $oldVers = @(Get-ChildItem "$in\Bluebeam\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name)
        $newVers = @(Get-ChildItem "$appRoam\Bluebeam Software\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name)
        if (-not $newVers.Count) { Add-Check $false 'Open Bluebeam Revu once (the sign-in screen is enough) and close it before restoring' }
        elseif ($oldVers.Count -and -not ($oldVers | Where-Object { $newVers -contains $_ })) { Add-Check $false "Source machine has Revu $($oldVers -join ', ') settings; this machine has Revu $($newVers -join ', ') (Revu only reads its own version folder)" }
        else { Add-Check $true 'Bluebeam Revu opened for this user' }
    }
}
if (Test-Path "$in\Chrome")   { Add-Check (Test-Installed 'Google Chrome*') 'Google Chrome installed' }
if (Test-Path "$in\Firefox")  { Add-Check (Test-Installed 'Mozilla Firefox*') 'Mozilla Firefox installed' }
if (Test-Path "$in\OneDrive.csv") {
    $odSignedIn = [bool](Get-ChildItem "$hive\Software\Microsoft\OneDrive\Accounts" -ErrorAction SilentlyContinue |
        Where-Object { (Get-ItemProperty $_.PSPath).UserEmail })
    Add-Check $odSignedIn 'OneDrive signed in'
}

# Taskbar pin targets (old profile paths remapped to this profile)
if (Test-Path "$in\TaskBar") {
    $oldProfile = "C:\Users\$(Split-Path $in -Leaf)"
    $wsh = New-Object -ComObject WScript.Shell
    # Old apps' install folders (zips from Kollect 1.2.0+), most specific first, to say which app a broken pin belonged to
    $appDirs = @(if (Test-Path "$in\InstalledApps.csv") {
        Import-Csv "$in\InstalledApps.csv" | Where-Object { $_.InstallPath -and ($_.InstallPath -split '\\').Count -ge 3 -and $_.InstallPath -notlike '*\Windows\*' } | ForEach-Object {
            $dir = $_.InstallPath.TrimEnd('\')
            if ($dir -like "$oldProfile\*") { $dir = $profilePath + $dir.Substring($oldProfile.Length) }
            [pscustomobject]@{ Name = $_.DisplayName; Dir = "$dir\" }
        } | Sort-Object { $_.Dir.Length } -Descending
    })
    $pinList = foreach ($lnk in Get-ChildItem "$in\TaskBar\*.lnk" -ErrorAction SilentlyContinue) {
        $target = $wsh.CreateShortcut($lnk.FullName).TargetPath
        if ($target -like "$oldProfile\*") { $target = $profilePath + $target.Substring($oldProfile.Length) }
        [pscustomobject]@{
            Pin    = $lnk.BaseName
            Status = if (-not $target) { 'Store or app pin' } elseif (Test-Path $target) { 'Found' } else {
                $owner = $appDirs | Where-Object { $target.StartsWith($_.Dir, 'OrdinalIgnoreCase') } | Select-Object -First 1
                if (-not $owner) { 'Not found (re-pin by hand)' }
                elseif (Find-AppMatch $owner.Name) { "Not found; $($owner.Name) is installed (re-pin)" }
                elseif (Find-AppOtherVersion $owner.Name) { "Not found; $($owner.Name) is installed as a different version (re-pin)" }
                else { "Not found; $($owner.Name) not installed" }
            }
            Target = $target
        }
    }
    $brokenPins = @($pinList | Where-Object { $_.Status -like 'Not found*' } | ForEach-Object Pin)
    Add-Check (-not $brokenPins) $(if ($brokenPins) { "$(@($brokenPins).Count) taskbar pins need re-pinning (see the pin list): $($brokenPins -join ', ')" } else { 'Taskbar pin targets installed' })
}

# Edge signed in (sync may merge with restored bookmarks)
$edgeSignedIn = $false
if (Test-Path "$in\Edge") {
    try {
        $prefs = Get-Content "$appLocal\Microsoft\Edge\User Data\Default\Preferences" -Raw -ErrorAction Stop | ConvertFrom-Json
        $edgeSignedIn = [bool]($prefs.account_info | Where-Object { $_.email })
    } catch {}
    Add-Check (-not $edgeSignedIn) 'Edge not signed in (if signed in, sync may duplicate restored bookmarks; consider skipping them)'
}

# External monitors: source machine vs this one (only useful if the monitors moved and are connected now)
if (Test-Path "$in\Monitors.csv") {
    $internal = 'LVDS (internal)', 'DisplayPort (internal)', 'Internal panel'
    $oldExt = @(Import-Csv "$in\Monitors.csv" | Where-Object { $internal -notcontains $_.Connection })
    if ($oldExt.Count) {
        $newExt = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorConnectionParams -ErrorAction SilentlyContinue | Where-Object { @(6, 11, 2147483648) -notcontains [int64]$_.VideoOutputTechnology })
        $byConn = ($oldExt | Group-Object Connection | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
        Add-Check ($newExt.Count -ge $oldExt.Count) "External monitors: source machine had $($oldExt.Count) ($byConn); $($newExt.Count) connected here"
    }
}

# Apps Kollect matched against the app list (AppInstall.csv in the zip): which are still missing here
$appsToInstall = @()
$installVia    = @{}
if (Test-Path "$in\AppInstall.csv") {
    $appPlan = @(Import-Csv "$in\AppInstall.csv")
    foreach ($a in $appPlan) {
        $via = switch ($a.Action) { 'Immy' { "ImmyBot: $($a.ImmyName)" } 'Automate' { 'Automate' } default { 'Manual' } }
        foreach ($name in $a.Installed -split '; ') { $installVia[$name] = $via }
    }
    $appsToInstall = @($appPlan | Where-Object { -not (@($_.Installed -split '; ') | Where-Object { Find-AppMatch $_ }) })
    $names = $appsToInstall | ForEach-Object { if ($_.Action -eq 'Immy') { $_.ImmyName } else { $_.App } }
    Add-Check (-not $appsToInstall.Count) $(if ($appsToInstall.Count) { "$($appsToInstall.Count) app(s) from the source machine still to install: $($names -join ', ')" } else { 'Apps flagged by Kollect are installed' })
}

# Source machine's app list with status on this machine (Missing first; names differ between machines, so expect some noise)
if (Test-Path "$in\InstalledApps.csv") {
    # Not needed: background components and Microsoft Store apps (mostly inbox apps the debloat removes on purpose)
    $noiseRx    = '^(Teams Machine-Wide Installer|Microsoft Update Health Tools|Microsoft Visual C\+\+|Copilot$|Microsoft Search in Bing|Autodesk (Access|Identity Manager|Genuine Service)|BluebeamOCR|Microsoft Edge (Update|WebView2)|Photos$|DolbyLaboratories\.|Update for Windows|Security Update for|Windows 1[01] Installation Assistant|Microsoft\.SkypeApp$)'
    # Hardware/OEM: drivers and vendor utilities tied to the source hardware (Store apps list a GUID publisher, so match their package names)
    $oemRx      = '^(Dell|Intel|NVIDIA|Realtek|AMD|Advanced Micro Devices|HP|Hewlett|Lenovo|Synaptics|Waves|Conexant|ELAN|Cirrus|Xerox)\b'
    $oemStoreRx = '^(DellInc\.|DB6EA5DB\.|AppUp\.|IntelCorp\.|NVIDIACorp\.|AD2F1837\.|E046963F\.|HONHAIPRECISION|MSWP\.|PortraitDisplays\.|XeroxCorp\.|RealtekSemiconductor|AdvancedMicroDevices|SynapticsIncorporated|WavesAudio|ELANMicroelectronics)'
    # Office registers under different names across versions ("Microsoft 365 Apps for enterprise", "Microsoft 365", "Microsoft Office")
    $officeHere = @($here) | Where-Object { $_ -match '^Microsoft (365|Office)\b' } | Select-Object -First 1
    $appStatus = Import-Csv "$in\InstalledApps.csv" | Where-Object { $_.DisplayName } | ForEach-Object {
        $match = Find-AppMatch $_.DisplayName
        if (-not $match -and $officeHere -and $_.DisplayName -match '^Microsoft (365|Office|OneNote)\b') { $match = $officeHere }
        $noise = ($_.Scope -eq 'Store' -and $_.Publisher -like 'CN=Microsoft*') -or $_.DisplayName -match $noiseRx
        $oem   = $_.Publisher -match $oemRx -or ($_.Scope -eq 'Store' -and $_.DisplayName -match $oemStoreRx)
        $other = if (-not $match) { Find-AppOtherVersion $_.DisplayName }
        [pscustomobject]@{
            Status         = if ($match) { 'Installed' } elseif ($noise) { 'Not needed' } elseif ($oem) { 'Hardware/OEM' } elseif ($other) { 'Installed (other version)' } else { 'MISSING' }
            Scope          = $_.Scope
            DisplayName    = $_.DisplayName
            OldVersion     = $_.DisplayVersion
            Publisher      = $_.Publisher
            MatchedHereAs  = if ($match) { $match } else { $other }
            InstallVia     = $installVia["$($_.DisplayName) $($_.DisplayVersion)".Trim()]
        }
    } | Sort-Object @{ e = { $_.Status -ne 'MISSING' } }, Scope, DisplayName
    $statusFile = "$Source\AppStatus_$(Split-Path $in -Leaf).csv"
    $appStatus | Export-Csv $statusFile -NoTypeInformation
    $missingCount = @($appStatus | Where-Object { $_.Status -eq 'MISSING' }).Count
    Write-Host "    INFO  $missingCount of $(@($appStatus).Count) apps from the source machine not found here (see $statusFile)" -ForegroundColor Cyan
}
Write-Host ''

# ---- Confirmation ----
$sourceName = Split-Path $in -Leaf
$targetName = Split-Path $profilePath -Leaf
try { $account = (New-Object Security.Principal.SecurityIdentifier($sid)).Translate([Security.Principal.NTAccount]).Value } catch { $account = $sid }
$items = (Get-ChildItem $in | Select-Object -ExpandProperty Name) -join ', '
# Domain and Entra accounts keep the same SID on every machine; local accounts never match
$src = if (Test-Path "$in\Source.csv") { Import-Csv "$in\Source.csv" | Select-Object -First 1 }
$sameAccount = [bool]($src.Sid -and $src.Sid -eq $sid)

Write-Host "  Source user:        $sourceName"
Write-Host "  Target account:     $account"
Write-Host "  Target profile:     $profilePath"
Write-Host "  Items found:        $items"
if ($src.Sid) {
    if ($sameAccount) { Write-Host '  Account check:      Same account as the source machine (SID match)' -ForegroundColor Green }
    else { Write-Host '  Account check:      SID differs (expected for local accounts; for domain or Entra this is a different account)' -ForegroundColor Yellow }
}
Write-Host ''

# Tech notes from the source machine (Notes_<user>.txt or Notes.txt next to the zip; # lines ignored)
$notesFile = @("$Source\Notes_$sourceName.txt", "$Source\Notes.txt") | Where-Object { Test-Path $_ } | Select-Object -First 1
$Notes = @()
# Heads up items from Kollect (source machine)
$HeadsUp = @()
if (Test-Path "$in\HeadsUp.txt") { $HeadsUp = @(Get-Content "$in\HeadsUp.txt" | Where-Object { $_.Trim() }) }
if ($notesFile) { $Notes = @(Get-Content $notesFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) }
if ($Notes.Count) {
    Write-Host '  Tech notes from the source machine:' -ForegroundColor Yellow
    $Notes | ForEach-Object { Write-Host "    - $_" -ForegroundColor Yellow }
    Write-Host ''
}

if ($sourceName -ieq $targetName -or $sameAccount) {
    $answer = Read-Host 'Type Y to restore'
    if ($answer -ne 'Y') { Stop-Restore 'Cancelled by tech. Nothing was changed.' }
} else {
    Write-Host "  WARNING: source '$sourceName' does not match target profile '$targetName'." -ForegroundColor Yellow
    $answer = Read-Host "Type the target profile name ($targetName) to restore anyway"
    if ($answer -ine $targetName) { Stop-Restore 'Cancelled by tech (name not confirmed). Nothing was changed.' }
}

# SharePoint libraries Kollect found (rows with a library ID; zips from older Kollect runs have none)
$spLibs = if (Test-Path "$in\SharePoint.csv") { @(Import-Csv "$in\SharePoint.csv" | Where-Object { $_.LibraryId }) } else { @() }

# ---- Optional items (tech can skip) ----
$optional = [ordered]@{
    Taskbar      = @{ Label = 'Taskbar pins (replaces current)';      Found = Test-Path "$in\TaskBar" }
    QuickAccess  = @{ Label = 'Quick Access pins (replaces current)'; Found = Test-Path "$in\f01b4d95cf55d32a.automaticDestinations-ms" }
    Theme        = @{ Label = 'Theme / accent color / dark mode';     Found = [bool](Get-ChildItem "$in\Settings\Personalize.reg","$in\Settings\Accent.reg","$in\Settings\DWM.reg" -ErrorAction SilentlyContinue) }
    Explorer     = @{ Label = 'File Explorer options';                Found = Test-Path "$in\Settings\ExplorerAdvanced.reg" }
    DesktopIcons = @{ Label = 'Desktop icon positions';               Found = Test-Path "$in\Settings\DesktopIcons.reg" }
    Wallpaper    = @{ Label = 'Wallpaper';                            Found = Test-Path "$in\Wallpaper.jpg"; Off = $true }
    EdgeBookmarks = @{ Label = 'Edge bookmarks (Edge is signed in)';  Found = (Test-Path "$in\Edge") -and $edgeSignedIn }
    VPN          = @{ Label = 'VPN connections (adds; keeps existing)'; Found = Test-Path "$in\VPN" }
    MappedDrives = @{ Label = 'Mapped drives (most clients map shared drives by GPO)'; Found = Test-Path "$in\Network.reg"; Off = $true }
    SharePoint   = @{ Label = 'SharePoint libraries (re-added through OneDrive)'; Found = [bool]$spLibs.Count }
}
$Skip    = @{}
$Skipped = New-Object System.Collections.Generic.List[string]
$choices = @($optional.Keys | Where-Object { $optional[$_].Found })
foreach ($k in $choices) { if ($optional[$k].Off) { $Skip[$k] = $true } }   # OFF by default
if ($choices) {
    Write-Host ''
    Write-Host '  Optional items:'
    for ($i = 0; $i -lt $choices.Count; $i++) { Write-Host "    $($i + 1). [$(if ($Skip[$choices[$i]]) { 'OFF' } else { 'ON ' })] $($optional[$choices[$i]].Label)" }
    $answer = Read-Host 'Enter numbers to switch ON/OFF (e.g. 2,5), or press Enter to keep as shown'
    foreach ($n in ($answer -split '[,\s]+' | Where-Object { $_ -match '^\d+$' })) {
        $idx = [int]$n - 1
        if ($idx -ge 0 -and $idx -lt $choices.Count) { $Skip[$choices[$idx]] = -not $Skip[$choices[$idx]] }
    }
    foreach ($k in @($Skip.Keys)) { if ($Skip[$k]) { $Skipped.Add($optional[$k].Label) } }
}

Write-Log "Restoring $in to $profilePath ($account, $sid)"
if ($Skipped.Count) { Write-Log "Skipped (tech choice or OFF by default): $($Skipped -join ', ')" }
foreach ($n in $Notes) { Write-Log "  MANUAL: Tech note: $n" }
foreach ($h in $HeadsUp) { Write-Log "  MANUAL: From Kollect: $h" }
foreach ($a in $appsToInstall) {
    $note = if ($a.Notes) { ". $($a.Notes)" } else { '' }
    switch ($a.Action) {
        'Immy'     { Write-Log "  MANUAL: Install $($a.ImmyName) from ImmyBot (Software tab, Suppress Reboots)$note" }
        'Automate' { Write-Log "  MANUAL: Install $($a.App) through Automate$note" }
        default    { Write-Log "  MANUAL: Install $($a.App) manually (not in ImmyBot)$note$(if ($a.DownloadUrl) { ". Download: $($a.DownloadUrl)" })" }
    }
}

# Browsers must be closed to replace bookmark files; Revu writes its settings on exit, so it is closed too
Stop-Process -Name msedge, chrome, firefox, Revu -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

# Taskbar pins (replaces existing pins)
if ((Test-Path "$in\TaskBar") -and -not $Skip.Taskbar) {
    $tb = "$appRoam\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
    New-Item $tb -ItemType Directory -Force | Out-Null
    Remove-Item "$tb\*" -Recurse -Force -ErrorAction SilentlyContinue
    Copy-Item "$in\TaskBar\*" $tb -Recurse -Force
    Remove-Item "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband" -Recurse -Force -ErrorAction SilentlyContinue
    Import-UserReg "$in\Taskband.reg"
    Write-Log '  Taskbar pins restored'
}

# Mapped drives (OFF by default; applies at next sign-in)
if ((Test-Path "$in\Network.reg") -and -not $Skip.MappedDrives) {
    Import-UserReg "$in\Network.reg"
    Write-Log '  Mapped drives restored'
} elseif (Test-Path "$in\Network.reg") {
    Write-Log '  MANUAL: Mapped drives were not restored; after the user signs in, confirm their drives appear (compare with MappedDrives.csv)'
}

# Windows VPN connections (adds entries missing here; credentials and pre-shared keys were never collected)
if ((Test-Path "$in\VPN") -and -not $Skip.VPN) {
    $pbks = [ordered]@{ User = "$appRoam\Microsoft\Network\Connections\Pbk\rasphone.pbk"; AllUsers = 'C:\ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk' }
    foreach ($scope in $pbks.Keys) {
        $target = $pbks[$scope]
        $src = @(Get-VpnEntries "$in\VPN\$scope.pbk")
        if (-not $src.Count) { continue }
        New-Item (Split-Path $target) -ItemType Directory -Force | Out-Null
        $names = @(Select-String -Path $target -Pattern '^\[(.+)\]$' -ErrorAction SilentlyContinue | ForEach-Object { $_.Matches[0].Groups[1].Value })
        $bytes = if (Test-Path $target) { [IO.File]::ReadAllBytes($target) | Select-Object -First 2 } else { @() }
        $enc   = if ($bytes.Count -eq 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { 'Unicode' } else { 'Default' }
        foreach ($e in $src) {
            if ($names -contains $e.Name) { Write-Log "  VPN '$($e.Name)' already exists here; left as is"; continue }
            Add-Content $target -Value (@('') + $e.Lines) -Encoding $enc
            Write-Log "  VPN restored: $($e.Name) ($($e.VpnType), $($e.Server))"
            $what = if ($e.VpnType -eq 'L2TP') { "enter the pre-shared key and the user's sign-in" } else { "enter the user's sign-in" }
            Write-Log "  MANUAL: VPN '$($e.Name)': $what, then test the connection"
        }
    }
}

# SharePoint libraries via the TenantAutoMount policy (machine-wide; OneDrive only mounts libraries the signed-in account can access)
if ($spLibs.Count -and -not $Skip.SharePoint) {
    $tam = 'HKLM:\SOFTWARE\Policies\Microsoft\OneDrive\TenantAutoMount'
    if (-not (Test-Path $tam)) { New-Item $tam -Force | Out-Null }
    $existing = @((Get-ItemProperty $tam).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { "$($_.Value)" })
    foreach ($l in $spLibs) {
        $listId = [regex]::Match($l.LibraryId, 'listId=%7B([0-9a-fA-F-]+)%7D').Groups[1].Value
        if ($listId -and ($existing | Where-Object { $_ -like "*$listId*" })) { Write-Log "  SharePoint library '$($l.Name)' already set to mount here"; continue }
        New-ItemProperty $tam -Name $l.Name -Value $l.LibraryId -PropertyType String -Force | Out-Null
        Write-Log "  SharePoint library set to mount: $($l.Name)"
    }
    # TimerAutoMount shortens OneDrive's auto-mount wait (normally up to 8 hours); only possible once OneDrive is signed in
    $od1 = "$hive\Software\Microsoft\OneDrive\Accounts\Business1"
    if (Test-Path $od1) {
        New-ItemProperty $od1 -Name TimerAutoMount -Value 1 -PropertyType QWord -Force | Out-Null
        Write-Log '  MANUAL: SharePoint libraries mount shortly (restart OneDrive if they do not appear); confirm them in File Explorer'
    } else {
        Write-Log '  MANUAL: SharePoint libraries mount after OneDrive is signed in (can take up to 8 hours); confirm them in File Explorer'
    }
}

# Theme, accent color, Explorer options, desktop icon positions
$settingsSkip = @()
if ($Skip.Theme)        { $settingsSkip += 'Personalize', 'Accent', 'DWM' }
if ($Skip.Explorer)     { $settingsSkip += 'ExplorerAdvanced' }
if ($Skip.DesktopIcons) { $settingsSkip += 'DesktopIcons' }
Get-ChildItem "$in\Settings\*.reg" -ErrorAction SilentlyContinue | Where-Object { $settingsSkip -notcontains $_.BaseName } | ForEach-Object {
    Import-UserReg $_.FullName
    Write-Log "  Settings restored: $($_.BaseName)"
}

# Per-user fonts
if (Test-Path "$in\Fonts.csv") {
    $fontDir = "$appLocal\Microsoft\Windows\Fonts"
    $fontReg = "$hive\Software\Microsoft\Windows NT\CurrentVersion\Fonts"
    New-Item $fontDir -ItemType Directory -Force | Out-Null
    if (-not (Test-Path $fontReg)) { New-Item $fontReg -Force | Out-Null }
    Import-Csv "$in\Fonts.csv" | ForEach-Object {
        Copy-Item "$in\Fonts\$($_.File)" $fontDir -Force
        Set-ItemProperty $fontReg -Name $_.Name -Value "$fontDir\$($_.File)"
    }
    Write-Log '  Per-user fonts restored'
}

# Wallpaper (applies at next sign-in)
if ((Test-Path "$in\Wallpaper.jpg") -and -not $Skip.Wallpaper) {
    $themes = "$appRoam\Microsoft\Windows\Themes"
    New-Item $themes -ItemType Directory -Force | Out-Null
    Copy-Item "$in\Wallpaper.jpg" "$themes\MigratedWallpaper.jpg" -Force
    Copy-Item "$in\Wallpaper.jpg" "$themes\TranscodedWallpaper" -Force
    $desk = "$hive\Control Panel\Desktop"
    Set-ItemProperty $desk -Name Wallpaper -Value "$themes\MigratedWallpaper.jpg"
    if (Test-Path "$in\Wallpaper.json") {
        $style = Get-Content "$in\Wallpaper.json" -Raw | ConvertFrom-Json
        if ($null -ne $style.WallpaperStyle) { Set-ItemProperty $desk -Name WallpaperStyle -Value $style.WallpaperStyle }
        if ($null -ne $style.TileWallpaper)  { Set-ItemProperty $desk -Name TileWallpaper -Value $style.TileWallpaper }
    }
    Write-Log '  Wallpaper restored'
}

# Edge / Chrome bookmarks (Default always; other profiles only if they already exist here)
$browsers = @{ Edge = "$appLocal\Microsoft\Edge\User Data"; Chrome = "$appLocal\Google\Chrome\User Data" }
foreach ($b in $browsers.Keys) {
    if ($b -eq 'Edge' -and $Skip.EdgeBookmarks) { continue }
    Get-ChildItem "$in\$b" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $dest = "$($browsers[$b])\$($_.Name)"
        if ($_.Name -ne 'Default' -and -not (Test-Path $dest)) {
            Write-Log "  MANUAL: $b profile '$($_.Name)' does not exist here. Bookmarks file is in $($_.FullName)"
            return
        }
        New-Item $dest -ItemType Directory -Force | Out-Null
        Copy-Item "$($_.FullName)\Bookmarks" $dest -Force
        Write-Log "  $b '$($_.Name)' bookmarks restored"
    }
}

# Firefox (manual import)
Get-ChildItem "$in\Firefox\*\*.jsonlz4" -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Log "  MANUAL: Firefox bookmarks: Library > Import and Backup > Restore > Choose File > $($_.FullName)"
}

# Outlook signatures
if (Test-Path "$in\Signatures") {
    $sig = "$appRoam\Microsoft\Signatures"
    New-Item $sig -ItemType Directory -Force | Out-Null
    Copy-Item "$in\Signatures\*" $sig -Recurse -Force
    Write-Log '  Outlook signatures restored'
}

# Office templates
if (Test-Path "$in\Templates") {
    $tpl = "$appRoam\Microsoft\Templates"
    New-Item $tpl -ItemType Directory -Force | Out-Null
    Copy-Item "$in\Templates\*" $tpl -Recurse -Force
    Write-Log '  Office templates restored'
}

# Excel Personal Macro Workbook and other startup files
if (Test-Path "$in\XLSTART") {
    $xlStart = "$appRoam\Microsoft\Excel\XLSTART"
    New-Item $xlStart -ItemType Directory -Force | Out-Null
    Copy-Item "$in\XLSTART\*" $xlStart -Recurse -Force
    Write-Log '  Excel XLSTART restored'
}

# Teams (new) custom backgrounds
if (Test-Path "$in\TeamsBackgrounds") {
    $teamsPkg = "$appLocal\Packages\MSTeams_8wekyb3d8bbwe"
    if (Test-Path $teamsPkg) {
        $teamsBg = "$teamsPkg\LocalCache\Microsoft\MSTeams\Backgrounds\Uploads"
        New-Item $teamsBg -ItemType Directory -Force | Out-Null
        Copy-Item "$in\TeamsBackgrounds\*" $teamsBg -Force
        Write-Log '  Teams backgrounds restored'
    } else {
        Write-Log "  MANUAL: Teams has not been launched for this user yet. Launch it once, then copy $in\TeamsBackgrounds\* to $teamsPkg\LocalCache\Microsoft\MSTeams\Backgrounds\Uploads (or re-run Restore)"
    }
}

# Bluebeam Revu (Revu must be closed)
if (Test-Path "$in\Bluebeam") {
    Stop-Process -Name Revu -Force -ErrorAction SilentlyContinue
    if (Test-Path "$in\Bluebeam\Revu") {
        $bb = "$appRoam\Bluebeam Software\Revu"
        New-Item $bb -ItemType Directory -Force | Out-Null
        Copy-Item "$in\Bluebeam\Revu\*" $bb -Recurse -Force
    }
    Get-ChildItem "$in\Bluebeam\ProgramDataStamps" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $dest = "C:\ProgramData\Bluebeam Software\Bluebeam Revu\$($_.Name)\Stamps"
        New-Item $dest -ItemType Directory -Force | Out-Null
        Copy-Item "$($_.FullName)\*" $dest -Recurse -Force
    }
    # Newer Revu doesn't read an older version's folder, so a major upgrade (e.g. 20 to 21) needs an import in Revu
    $bbOld = @(Get-ChildItem "$in\Bluebeam\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name | Sort-Object { [int]$_ })
    $bbNew = @(Get-ChildItem "$appRoam\Bluebeam Software\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name | Sort-Object { [int]$_ })
    if ($bbOld.Count -and $bbNew.Count -and [int]$bbNew[-1] -gt [int]$bbOld[-1]) {
        $from = $bbOld[-1]; $to = $bbNew[-1]
        Write-Log "  Bluebeam settings copied (Revu $from folder; Revu $to does not read it)"
        Write-Log "  MANUAL: Bluebeam upgraded from Revu $from to $to. In Revu, Profiles > Manage Profiles > Import the .bpx files from $appRoam\Bluebeam Software\Revu\$from, then Tool Chest > Manage Tool Sets > Import the .btx files from the same folder"
    } else {
        Write-Log '  Bluebeam settings restored'
        Write-Log '  MANUAL: Bluebeam: open Revu, confirm the active profile (Revu > Profiles) and tool sets'
    }
}

# Autodesk (not restored automatically)
if (Test-Path "$in\Autodesk") {
    Write-Log "  MANUAL: Autodesk settings backed up in $in\Autodesk (raw copy). After installing the same year on this machine: for AutoCAD, bring menus and palettes over with the CUI Transfer tool, or copy that year's folder into AppData\Roaming\Autodesk with the app closed; for Revit, copy KeyboardShortcuts.xml"
}

# Sage 300 (not restored automatically)
if (Test-Path "$in\Sage300\SharedDataPath.txt") {
    $sageOld = Get-Content "$in\Sage300\SharedDataPath.txt" -Raw
    if (Test-Path "$in\Sage300\USER") {
        Write-Log "  MANUAL: Sage 300 shared data was local on the source machine ($($sageOld.Trim())). Screen settings backed up in $in\Sage300\USER; copy the user's folder into the new shared data USER folder after workstation setup"
    } else {
        Write-Log "  MANUAL: Sage 300 shared data is on the server ($($sageOld.Trim())). Point workstation setup at the same path and screen settings follow automatically"
    }
}

# Quick Access pins
$qaFile = "$in\f01b4d95cf55d32a.automaticDestinations-ms"
if ((Test-Path $qaFile) -and -not $Skip.QuickAccess) {
    $qa = "$appRoam\Microsoft\Windows\Recent\AutomaticDestinations"
    New-Item $qa -ItemType Directory -Force | Out-Null
    Copy-Item $qaFile $qa -Force
    Write-Log '  Quick Access pins restored'
}

# Office ribbon / QAT customizations
if (Test-Path "$in\OfficeUI") {
    $office = "$appLocal\Microsoft\Office"
    New-Item $office -ItemType Directory -Force | Out-Null
    Copy-Item "$in\OfficeUI\*" $office -Force
    Write-Log '  Office UI customizations restored'
}

# Force-kill Explorer so it reloads pins without saving its current state; Winlogon restarts it
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue

# Default apps: the source machine's choices vs this user's (no choice here = Windows default, Edge for browser and PDF)
if (Test-Path "$in\DefaultApps.csv") {
    $defNow = @{ 'browser' = 'Microsoft Edge'; 'PDF app' = 'Microsoft Edge' }
    foreach ($d in Get-DefaultApps $hive) { $defNow[$d.Type] = $d.App }
    foreach ($d in Import-Csv "$in\DefaultApps.csv" | Where-Object { $_.App }) {
        if ($defNow[$d.Type] -ne $d.App) {
            Write-Log "  MANUAL: Set the default $($d.Type) to $($d.App) (Settings > Apps > Default apps); currently $(if ($defNow[$d.Type]) { $defNow[$d.Type] } else { 'not set' })"
        }
    }
}

Write-Log "  MANUAL: Review InstalledApps.csv, Printers.csv, Scanners.csv, Monitors.csv, MappedDrives.csv, VPN.csv, Outlook.csv, Folders.csv, OneDrive.csv, SharePoint.csv, WiFi.csv and Extensions.csv in $in"
# Only what was restored here needs a sign-out to apply
$signOut = @(
    if ($Restored -contains 'Mapped drives restored') { 'mapped drives' }
    if ($Restored -contains 'Wallpaper restored') { 'wallpaper' }
    if ($Restored -match '^Settings restored: (Personalize|Accent|DWM)$') { 'theme' }
    if ($Restored -contains 'Per-user fonts restored') { 'fonts' }
)
if ($signOut) { Write-Log "  MANUAL: Sign out and back in to apply $(Join-NoteList $signOut)" }
if (-not $Notes.Count) {
    Write-Log '  MANUAL: No notes file found. Third Wall / AutoElevate: recreate any exceptions or rules this user had on the source machine, if needed'
}
Write-Log 'Restore complete'

# Summary file
$summaryFile = "$Source\RestoreSummary_$sourceName.txt"
$summary = @(
    "KIT Migration Restore Summary (Konnect v$KitVersion)"
    "Date:            $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
    "Computer:        $([System.Net.Dns]::GetHostName())"
    "Source user:     $sourceName"
    "Target account:  $account"
    "Target profile:  $profilePath"
    ''
    'RESTORED'
    ($Restored | ForEach-Object { "  - $_" })
    ''
    'READINESS WARNINGS'
    $(if ($Readiness.Count) { $Readiness | ForEach-Object { "  - $_" } } else { '  - None' })
    ''
    'TO DO'
    ($ToDo | ForEach-Object { "  - $_" })
    ''
    'SKIPPED BY TECH'
    $(if ($Skipped.Count) { $Skipped | ForEach-Object { "  - $_" } } else { '  - None' })
)
$summary | Set-Content $summaryFile

# ---- Tech notes for the ticket ----
# Profile name goes in brackets for the tech to swap for the user's name. Apps are the source machine's apps now
# installed here, minus our agents and Windows/Office built-ins. Extensions come from the source machine's list.
$dot    = [char]0x2022
$who    = "[$($targetName -replace '\..*$')]"
$srcInfo = if (Test-Path "$in\Source.csv") { Import-Csv "$in\Source.csv" | Select-Object -First 1 }
$oldPc  = if ($srcInfo.Computer) { $srcInfo.Computer } else { '[OLD WORKSTATION]' }
$noteAppSkipRx = '^(ScreenConnect|Sentinel Agent|Archon Agent|AutoElevate|Liongard|Backup Manager|Timus|ZTAC|Third Wall|Blumira|BeachheadSecure|Mailprotector|ImmyBot|ConnectWise|Printer Installer Client|EZ Deploy|Microsoft (Edge|OneDrive|365|Office|OneNote|Teams|Windows Desktop Runtime|\.NET|Visual C|Update Health)|Aplicaciones de Microsoft 365)'
$noteApps = @($appStatus | Where-Object { $_.Status -like 'Installed*' -and $_.Scope -ne 'Store' -and $_.DisplayName -notmatch $noteAppSkipRx -and $_.MatchedHereAs -notmatch $noteAppSkipRx } |
    ForEach-Object { ($_.MatchedHereAs -replace '\((x64|x86|64-bit|32-bit)\)|\b(x64|x86)\b', '' -replace '\s+v?\d+(\.\d+)+$', '' -replace '\s{2,}', ' ').Trim() } |
    Select-Object -Unique)
# Generic extensions, plus ones we don't list in client-visible notes (CyberSight)
$noteExtSkipRx = '^(Google Docs Offline|Chrome Web Store Payments|Edge relevant text changes|Microsoft Edge PDF Viewer|Google Translate|CyberSight)'
$noteExt = if (Test-Path "$in\Extensions.csv") {
    @(Import-Csv "$in\Extensions.csv" | ForEach-Object { ($_.Name -replace '\s+v?\d+(\.\d+)+$', '' -replace '\s+Extension$', '').Trim() } |
        Where-Object { $_ -and $_ -notmatch $noteExtSkipRx } | Sort-Object -Unique)
}
$noteLabels = [ordered]@{
    '^Taskbar pins'                                 = 'Taskbar pins'
    '^Settings restored: (Personalize|Accent|DWM)$' = 'Theme and accent color'
    '^Settings restored: DesktopIcons$'             = 'Desktop icon layout'
    '^Settings restored: ExplorerAdvanced$'         = 'File Explorer settings'
    '^Wallpaper'                                    = 'Wallpaper'
    '^Per-user fonts'                               = 'Fonts'
    "^(Edge|Chrome) '.*' bookmarks"                 = '{0} bookmarks'
    '^VPN restored'                                 = 'VPN connections'
    '^Outlook signatures'                           = 'Outlook signatures'
    '^Office templates'                             = 'Office templates'
    '^Excel XLSTART'                                = 'Excel startup files'
    '^Office UI'                                    = 'Office ribbon customizations'
    '^Teams backgrounds'                            = 'Teams backgrounds'
    '^Bluebeam'                                     = 'Bluebeam settings'
    '^Quick Access'                                 = 'Quick Access pins'
}
$noteRestored = @(foreach ($rx in $noteLabels.Keys) {
    $Restored | ForEach-Object { if ($_ -match $rx) { $noteLabels[$rx] -f $Matches[1] } }
}) | Select-Object -Unique
$bm = @($noteRestored | Where-Object { $_ -like '* bookmarks' })   # "Edge and Chrome bookmarks" on one line
if ($bm.Count -gt 1) { $noteRestored = @($noteRestored | ForEach-Object { if ($_ -eq $bm[0]) { "$(Join-NoteList ($bm -replace ' bookmarks$')) bookmarks" } elseif ($bm -notcontains $_) { $_ } }) }
if ($spLibs.Count -and -not $Skip.SharePoint) { $noteRestored = @($noteRestored) + 'SharePoint library sync' }
$techNotes = @(
    'Tech notes:'
    ''
    "$dot Installed Windows with the latest security patches"
    "$dot Added the workstation to the network"
    "$dot Created profile and logged into M365 apps with $who's assistance"
    "$dot Set up Outlook, Teams and OneDrive"
    "$dot Used Kollect to stage a profile setup from $who's previous workstation, $oldPc"
    "$dot Installed required apps per SOP and the Kollect report$(if ($noteApps) { ', including ' + (Join-NoteList $noteApps) })"
    if ($noteExt) { "$dot Installed browser extensions for $(Join-NoteList $noteExt)" }
    if ((Test-Installed 'Printer Installer Client*') -or (Test-Installed '*PrinterLogic*')) { "$dot Configured printers with PrinterLogic" }
    "$dot Ran Konnect to restore the user's profile:"
    $noteRestored | ForEach-Object { "    $dot $_" }
    ''
    'After thorough testing, the workstation is certified for use.'
)
$techNotesFile = "$Source\TechNotes_$sourceName.txt"
$techNotes | Set-Content $techNotesFile -Encoding UTF8

# HTML report
$rBody  = "<h1>Konnect: $(ConvertTo-HtmlText $sourceName) to $(ConvertTo-HtmlText $account)</h1>"
$src = if (Test-Path "$in\Source.csv") { Import-Csv "$in\Source.csv" | Select-Object -First 1 }
$fromText = if ($src) { "Source: $($src.Computer), collected $($src.Collected)$(if ($src.KollectVersion) { " (Kollect v$($src.KollectVersion))" }) | " } else { '' }
$fromText = "Konnect v$KitVersion | $fromText"
$rBody += "<p class=""meta"">$(ConvertTo-HtmlText $fromText)Computer: $(ConvertTo-HtmlText ([System.Net.Dns]::GetHostName())) | Profile: $(ConvertTo-HtmlText $profilePath) | Restored: $(Get-Date -Format 'yyyy-MM-dd HH:mm')</p>"
if (Test-Path "$in\Kollect_$sourceName.html") { $rBody += "<p><a href=""$(ConvertTo-HtmlText "$sourceName/Kollect_$sourceName.html")"">Original Kollect report</a></p>" }
$rBody += '<h2>Tech notes for the ticket</h2><p class="meta">Swap the bracketed name for the user''s name and adjust as needed. Also saved as ' + (ConvertTo-HtmlText (Split-Path $techNotesFile -Leaf)) + '.</p>'
$rBody += '<pre style="white-space:pre-wrap;border:1px solid #ccc;padding:10px;font-family:Segoe UI,Arial,sans-serif">' + (ConvertTo-HtmlText ($techNotes -join "`n")) + '</pre>'
$rBody += '<h2>Readiness warnings</h2>' + (ConvertTo-HtmlList $Readiness 'warn')
$rBody += '<h2>To do</h2>' + ((ConvertTo-HtmlList $ToDo 'warn') -replace '(https?://[^\s<]+)', '<a href="$1" target="_blank">$1</a>')
if ($appsToInstall | Where-Object { $_.Action -eq 'Immy' }) {
    $rBody += '<p>To install from ImmyBot:</p><ol><li>Go to ImmyBot &gt; Computers &gt; ' + (ConvertTo-HtmlText ([System.Net.Dns]::GetHostName())) + ' &gt; Software tab.</li><li>Select the software from the dropdown list.</li><li>Leave any optional settings at their defaults.</li><li>Choose "Suppress Reboots", then hit Deploy.</li></ol>'
}
$rBody += '<h2>Restored</h2>' + (ConvertTo-HtmlList $Restored)
$rBody += '<h2>Skipped (tech choice or OFF by default)</h2>' + (ConvertTo-HtmlList $Skipped)
if ($pinList) {
    $rBody += '<h2>Taskbar pins from the source machine</h2><p class="meta">Order is not recorded; pins marked Not found need re-pinning by hand.</p>'
    $rBody += (($pinList | Sort-Object Status, Pin | ConvertTo-Html -Fragment) -join '') -replace '<tr><td>([^<]*)</td><td>Not found', '<tr class="missing"><td>$1</td><td>Not found'
}
if ($appStatus) {
    $missingN = @($appStatus | Where-Object { $_.Status -eq 'MISSING' }).Count
    $hiddenN  = @($appStatus | Where-Object { $_.Status -eq 'Not needed' }).Count
    $rBody += "<h2>Apps from the source machine ($missingN missing)</h2>"
    if ($hiddenN) { $rBody += "<p class=""meta"">$hiddenN background components and Microsoft Store apps not listed (see $(ConvertTo-HtmlText (Split-Path $statusFile -Leaf)))</p>" }
    $rBody += ((@($appStatus | Where-Object { $_.Status -notin 'Not needed', 'Hardware/OEM' }) | ConvertTo-Html -Fragment) -join '') -replace '<tr><td>MISSING</td>', '<tr class="missing"><td>MISSING</td>'
    $oemRows = @($appStatus | Where-Object { $_.Status -eq 'Hardware/OEM' })
    if ($oemRows.Count) { $rBody += ConvertTo-HtmlSection 'Hardware and OEM software from the source machine (not compared; tied to the source hardware)' ($oemRows | Select-Object Scope, DisplayName, OldVersion, Publisher) }
}
$reportFile = "$Source\Konnect_$sourceName.html"
New-HtmlPage "Konnect - $sourceName" $rBody | Set-Content $reportFile -Encoding UTF8
Write-Host ''
$summary | ForEach-Object { Write-Host $_ }
Write-Host ''
Write-Host "Summary saved to $summaryFile" -ForegroundColor Cyan
Write-Host "Report saved to $reportFile" -ForegroundColor Cyan
Write-Host "Tech notes saved to $techNotesFile" -ForegroundColor Cyan
Read-Host 'Press Enter to close'