# Konnect.ps1 (KIT Profile Migration Assistant: Restore)
# Restores QOL settings collected by Kollect.ps1 to the currently signed-in user.
# Run interactively in the user's session (e.g. Automate Console Execute). Elevates itself if needed.
# For use before handoff only: it replaces the user's current settings (the old ones are saved to KonnectBackup).
# Expects one user zip, or one user folder, in C:\ProgramData\Automation\Kollect (copied from the source machine).

# Release number, shared with Kollect.ps1; bump both and publish a GitHub release on every change
$KitVersion = '1.2.3'

# No desktop session (e.g. run as SYSTEM by the Automate agent): prompts cannot be shown, so exit
if ((Get-Process -Id $PID).SessionId -eq 0) {
    Write-Output 'Konnect must be run interactively in the user session (e.g. Automate Console Execute). Exiting.'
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

# Registry keys Konnect restores (same list as Kollect.ps1); only these files are imported
$settingsKeys = [ordered]@{
    Personalize      = 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    Accent           = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Accent'
    DWM              = 'Software\Microsoft\Windows\DWM'
    ExplorerAdvanced = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    DesktopIcons     = 'Software\Microsoft\Windows\Shell\Bags\1\Desktop'
}

# Swaps the SID placeholder for the target user's SID and imports. Returns $true only if the whole file was imported.
# Files with keys outside the user's own registry are refused, since the import runs with admin rights.
function Import-UserReg ($File) {
    $name = Split-Path $File -Leaf
    $text = if (Test-Path $File) { Get-Content $File -Raw -Encoding Unicode -ErrorAction SilentlyContinue }
    if (-not $text) { Write-Log "  Import failed: $name (missing or unreadable in the snapshot)"; return $false }
    if ($text -split '\r?\n' | Where-Object { $_ -match '^\s*\[' -and $_ -notmatch '^\[-?HKEY_USERS\\__SID__[\\\]]' }) {
        Write-Log "  Import failed: $name (contains keys outside the user's registry, so it was not imported)"
        return $false
    }
    $tmp = "$Source\import.reg"
    $text.Replace('HKEY_USERS\__SID__', "HKEY_USERS\$sid") | Set-Content $tmp -Encoding Unicode
    reg import $tmp 2>&1 | Out-Null
    $ok = ($LASTEXITCODE -eq 0)
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    if (-not $ok) { Write-Log "  Import failed: $name (may be partly applied; check the setting by hand)" }
    $ok
}

# Backups of what a restore replaces, in the same folder layout as the profile. $Backup is set after the confirmation.
# A failed backup is reported but never stops the restore.
$BackupFailed = New-Object System.Collections.Generic.List[string]
function Save-File ($Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $rel = if ($Path.StartsWith("$profilePath\", 'OrdinalIgnoreCase')) { $Path.Substring($profilePath.Length + 1) } else { $Path -replace '^[A-Za-z]:\\', '' }
    try {
        New-Item (Split-Path "$Backup\$rel") -ItemType Directory -Force -ErrorAction Stop | Out-Null
        Copy-Item -LiteralPath $Path -Destination "$Backup\$rel" -Force -ErrorAction Stop
    } catch { $BackupFailed.Add($rel) }
}
function Save-Key ($Name, $SubKey) {
    if (-not (Test-Path "$hive\$SubKey")) { return }
    New-Item "$Backup\Registry" -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
    reg export "HKU\$sid\$SubKey" "$Backup\Registry\$Name.reg" /y 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $BackupFailed.Add("Registry\$Name.reg") }
}

# Copies one file over another, backing up the current one first. Returns nothing on success, or the reason it failed.
function Copy-WithBackup ($From, $To) {
    Save-File $To
    try {
        New-Item (Split-Path $To) -ItemType Directory -Force -ErrorAction Stop | Out-Null
        Copy-Item -LiteralPath $From -Destination $To -Force -ErrorAction Stop
    } catch {
        $m = $_.Exception.Message
        $why = if ($m -match 'used by another process') { 'in use' } elseif ($m -match 'denied') { 'access denied' } else { $m }
        "$(Split-Path $From -Leaf): $why"
    }
}

# Restores a file, or everything in a folder, into the folder $To. Returns $true if every file was copied; otherwise
# adds a to-do naming what failed.
function Restore-Files ($Item, $From, $To) {
    $isFile = Test-Path -LiteralPath $From -PathType Leaf
    $base   = if ($isFile) { Split-Path $From } else { $From }
    $files  = @(if ($isFile) { Get-Item -LiteralPath $From -Force } else { Get-ChildItem -LiteralPath $From -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable listErrors })
    $failed = @(foreach ($f in $files) { Copy-WithBackup $f.FullName "$To\$($f.FullName.Substring($base.Length).TrimStart('\'))" })
    foreach ($e in $listErrors) { $failed += $e.Exception.Message }
    if (-not $failed.Count) { return $true }
    $list = @($failed | Select-Object -First 3) -join '; '
    if ($failed.Count -gt 3) { $list += '; and more' }
    Write-Log "  MANUAL: $Item`: $($failed.Count) of $($files.Count) file(s) could not be copied ($list). Close the app that uses them, then copy from $From to $To"
    $false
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
# Console color, not escape codes: tools like reg.exe reset escape-code colors partway through a run
foreach ($l in $bLines) { Write-Host "  $l" -ForegroundColor DarkYellow }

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
# One zip or one folder. A zip replaces the folder of the same name (left from an earlier run); anything else is ambiguous, so stop.
$workDirs    = '_tmp', '_old'   # used while extracting
$userFolders = @(Get-ChildItem $Source -Directory -ErrorAction SilentlyContinue | Where-Object { $workDirs -notcontains $_.Name })
$zips        = @(Get-ChildItem "$Source\*.zip" -ErrorAction SilentlyContinue)
if (-not $userFolders.Count -and -not $zips.Count) {
    Stop-Restore "No snapshot found. Copy the user's zip from the source machine to $Source and run again. Exiting."
}
if ($zips.Count -gt 1 -or $userFolders.Count -gt 1 -or ($zips.Count -and $userFolders.Count -and $zips[0].BaseName -ne $userFolders[0].Name)) {
    Stop-Restore "More than one snapshot in $Source`: $(@($userFolders | ForEach-Object { "$($_.Name) (folder)" }) + @($zips | ForEach-Object Name) -join ', '). Keep only the one to restore and run again. Exiting."
}
if ($zips.Count) {
    # Extract to a temporary folder and swap it in only if that worked, so a bad zip can't leave a partial snapshot
    $dest = "$Source\$($zips[0].BaseName)"
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        foreach ($w in $workDirs) { if (Test-Path "$Source\$w") { Remove-Item "$Source\$w" -Recurse -Force -ErrorAction Stop } }
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zips[0].FullName, "$Source\_tmp")
        if (Test-Path -LiteralPath $dest) { Rename-Item -LiteralPath $dest '_old' -ErrorAction Stop }
        Rename-Item "$Source\_tmp" $zips[0].BaseName -ErrorAction Stop
    } catch {
        $why = $_.Exception.Message
        Remove-Item "$Source\_tmp" -Recurse -Force -ErrorAction SilentlyContinue
        Stop-Restore "Could not extract $($zips[0].Name): $why. Close any window open in $Source, copy the zip over again, and re-run. Exiting."
    }
    Remove-Item "$Source\_old" -Recurse -Force -ErrorAction SilentlyContinue
    Write-Log "Extracted $($zips[0].Name)"
    $in = $dest
} else {
    $in = $userFolders[0].FullName
}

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
# $FailText is what a failed check says (defaults to $Text when the wording works both ways)
function Add-Check ($Ok, $Text, $FailText = $Text) {
    if ($Ok) { Write-Host "    OK    $Text" -ForegroundColor Green }
    else     { Write-Host "    WARN  $FailText" -ForegroundColor Yellow; $Readiness.Add($FailText) }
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
        if ($h -match '\breader\b' -and $k -notmatch '\breader\b') { continue }   # Reader installed here doesn't cover full Acrobat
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
    Add-Check ((Test-Installed 'Microsoft 365*') -or (Test-Installed 'Microsoft Office*')) 'Microsoft Office installed' 'Microsoft Office not installed'
}
if ($officeData -or (Test-Path "$in\Signatures")) {
    $officeOpen = @(Get-Process WINWORD, EXCEL, OUTLOOK -ErrorAction SilentlyContinue | ForEach-Object { @{ WINWORD = 'Word'; EXCEL = 'Excel'; OUTLOOK = 'Outlook' }[$_.Name] } | Select-Object -Unique)
    if ($officeOpen) { Add-Check $false "$(Join-NoteList $officeOpen) open; close before restoring (open apps can block or overwrite restored files)" }
}
if (Test-Path "$in\Signatures") {
    Add-Check (Test-Path 'C:\Program Files\Microsoft Office\root\Office16\OUTLOOK.EXE') 'Classic Outlook installed (signatures)' 'Classic Outlook not installed (signatures need it)'
}
if (Test-Path "$in\TeamsBackgrounds") {
    Add-Check (Test-Path "$appLocal\Packages\MSTeams_8wekyb3d8bbwe") 'Teams set up for this user (backgrounds)' 'Teams not launched for this user yet (backgrounds need it)'
}
if (Test-Path "$in\Bluebeam") {
    $bbInstalled = Test-Installed 'Bluebeam Revu*'
    Add-Check $bbInstalled 'Bluebeam Revu installed' 'Bluebeam Revu not installed (settings were collected)'
    if ($bbInstalled) {
        # Revu builds its settings folder on first launch (the sign-in screen is enough); restoring before that risks Revu writing defaults over the restored files
        $oldVers = @(Get-ChildItem "$in\Bluebeam\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name)
        $newVers = @(Get-ChildItem "$appRoam\Bluebeam Software\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name)
        if (-not $newVers.Count) { Add-Check $false 'Open Bluebeam Revu once (the sign-in screen is enough) and close it before restoring' }
        elseif ($oldVers.Count -and -not ($oldVers | Where-Object { $newVers -contains $_ })) { Add-Check $false "Source machine has Revu $($oldVers -join ', ') settings; this machine has Revu $($newVers -join ', ') (Revu only reads its own version folder)" }
        else { Add-Check $true 'Bluebeam Revu opened for this user' }
    }
}
if (Test-Path "$in\Chrome")   { Add-Check (Test-Installed 'Google Chrome*') 'Google Chrome installed' 'Google Chrome not installed' }
if (Test-Path "$in\Firefox")  { Add-Check (Test-Installed 'Mozilla Firefox*') 'Mozilla Firefox installed' 'Mozilla Firefox not installed' }
if (Test-Path "$in\OneDrive.csv") {
    $odSignedIn = [bool](Get-ChildItem "$hive\Software\Microsoft\OneDrive\Accounts" -ErrorAction SilentlyContinue |
        Where-Object { (Get-ItemProperty $_.PSPath).UserEmail })
    Add-Check $odSignedIn 'OneDrive signed in' 'OneDrive not signed in'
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

# Edge signed in: no readiness warning (Entra-joined users are signed in automatically); it only labels the skip-menu item
$edgeSignedIn = $false
if (Test-Path "$in\Edge") {
    try {
        $prefs = Get-Content "$appLocal\Microsoft\Edge\User Data\Default\Preferences" -Raw -ErrorAction Stop | ConvertFrom-Json
        $edgeSignedIn = [bool]($prefs.account_info | Where-Object { $_.email })
    } catch {}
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
    $appStatus | Export-Csv $statusFile -NoTypeInformation -Encoding UTF8
    $missingCount = @($appStatus | Where-Object { $_.Status -eq 'MISSING' }).Count
    Write-Host "    INFO  $missingCount of $(@($appStatus).Count) apps from the source machine not found here (see $statusFile)" -ForegroundColor Cyan
}
Write-Host ''

# ---- Confirmation ----
$sourceName = Split-Path $in -Leaf
$targetName = Split-Path $profilePath -Leaf
try { $account = (New-Object Security.Principal.SecurityIdentifier($sid)).Translate([Security.Principal.NTAccount]).Value } catch { $account = $sid }
$items = "$(@(Get-ChildItem $in).Count) files and folders in $in"
# Domain and Entra accounts keep the same SID on every machine; local accounts never match
$src = if (Test-Path "$in\Source.csv") { Import-Csv "$in\Source.csv" | Select-Object -First 1 }
$sameAccount = [bool]($src.Sid -and $src.Sid -eq $sid)

Write-Host "  Snapshot:           $(if ($src) { "$($src.Computer), collected $($src.Collected)" } else { 'no details (older Kollect version)' })"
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

# What this run will do, shown right above the prompt
$summaryFile = "$Source\RestoreSummary_$sourceName.txt"
Write-Host "  Run Konnect before handoff only. It replaces the user's current settings." -ForegroundColor Yellow
if (Test-Path $summaryFile) {
    Write-Host "  Konnect already ran for this user on $((Get-Item $summaryFile).LastWriteTime.ToString('yyyy-MM-dd HH:mm')). Continuing replaces changes made since then." -ForegroundColor Yellow
}
$closing = @(
    if (Test-Path "$in\Edge")     { 'Edge' }
    if (Test-Path "$in\Chrome")   { 'Chrome' }
    if (Test-Path "$in\Bluebeam") { 'Revu' }
)
Write-Host "  This $(if ($closing) { "closes $(Join-NoteList $closing), and " })restarts File Explorer. Let any file copies finish first." -ForegroundColor Yellow
Write-Host ''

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

$Backup = "C:\ProgramData\Automation\KonnectBackup\${targetName}_$(Get-Date -Format 'yyyyMMdd-HHmmss')"   # outside $Source, where it would count as a snapshot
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

# Browsers must be closed to replace bookmark files; Revu writes its settings on exit, so it is closed too.
# Only the ones with something to restore (Firefox bookmarks are imported by hand)
$toClose = @(
    if ((Test-Path "$in\Edge") -and -not $Skip.EdgeBookmarks) { 'msedge' }
    if (Test-Path "$in\Chrome")   { 'chrome' }
    if (Test-Path "$in\Bluebeam") { 'Revu' }
)
if ($toClose) {
    Stop-Process -Name $toClose -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

# Taskbar pins (replaces existing pins)
if ((Test-Path "$in\TaskBar") -and -not $Skip.Taskbar) {
    if (-not (Test-Path "$in\Taskband.reg")) {
        Write-Log '  MANUAL: Taskbar layout is missing from the snapshot, so the current taskbar was left alone. Re-pin by hand from the pin list in the report'
    } else {
        $tb = "$appRoam\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
        $taskband = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband'
        Get-ChildItem $tb -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { Save-File $_.FullName }
        Save-Key 'Taskband' $taskband
        Remove-Item "$tb\*" -Recurse -Force -ErrorAction SilentlyContinue
        $filesOk = Restore-Files 'Taskbar pins' "$in\TaskBar" $tb
        Remove-Item "$hive\$taskband" -Recurse -Force -ErrorAction SilentlyContinue
        $regOk = Import-UserReg "$in\Taskband.reg"
        if ($filesOk -and $regOk) { Write-Log '  Taskbar pins restored' }
    }
}

# Mapped drives (OFF by default; applies at next sign-in)
if ((Test-Path "$in\Network.reg") -and -not $Skip.MappedDrives) {
    Save-Key 'Network' 'Network'
    if (Import-UserReg "$in\Network.reg") { Write-Log '  Mapped drives restored' }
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
            try { Add-Content $target -Value (@('') + $e.Lines) -Encoding $enc -ErrorAction Stop }
            catch { Write-Log "  MANUAL: VPN '$($e.Name)' could not be added ($($_.Exception.Message)); create it by hand (see VPN.csv)"; continue }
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
foreach ($k in $settingsKeys.Keys) {
    if ($settingsSkip -contains $k -or -not (Test-Path "$in\Settings\$k.reg")) { continue }
    Save-Key $k $settingsKeys[$k]
    if (Import-UserReg "$in\Settings\$k.reg") { Write-Log "  Settings restored: $k" }
}

# Per-user fonts
if (Test-Path "$in\Fonts.csv") {
    $fontDir = "$appLocal\Microsoft\Windows\Fonts"
    $fontReg = "$hive\Software\Microsoft\Windows NT\CurrentVersion\Fonts"
    New-Item $fontDir -ItemType Directory -Force | Out-Null
    if (-not (Test-Path $fontReg)) { New-Item $fontReg -Force | Out-Null }
    $fontsOk = Restore-Files 'Per-user fonts' "$in\Fonts" $fontDir
    Import-Csv "$in\Fonts.csv" | Where-Object { Test-Path -LiteralPath "$fontDir\$($_.File)" } | ForEach-Object {
        Set-ItemProperty $fontReg -Name $_.Name -Value "$fontDir\$($_.File)"
    }
    if ($fontsOk) { Write-Log '  Per-user fonts restored' }
}

# Wallpaper (applies at next sign-in)
if ((Test-Path "$in\Wallpaper.jpg") -and -not $Skip.Wallpaper) {
    $themes = "$appRoam\Microsoft\Windows\Themes"
    $wpFailed = @('MigratedWallpaper.jpg', 'TranscodedWallpaper' | ForEach-Object { Copy-WithBackup "$in\Wallpaper.jpg" "$themes\$_" })
    $desk = "$hive\Control Panel\Desktop"
    Save-Key 'Desktop' 'Control Panel\Desktop'
    Set-ItemProperty $desk -Name Wallpaper -Value "$themes\MigratedWallpaper.jpg"
    if (Test-Path "$in\Wallpaper.json") {
        $style = Get-Content "$in\Wallpaper.json" -Raw | ConvertFrom-Json
        if ($null -ne $style.WallpaperStyle) { Set-ItemProperty $desk -Name WallpaperStyle -Value $style.WallpaperStyle }
        if ($null -ne $style.TileWallpaper)  { Set-ItemProperty $desk -Name TileWallpaper -Value $style.TileWallpaper }
    }
    if ($wpFailed) { Write-Log "  MANUAL: Wallpaper could not be copied ($($wpFailed[0])); set it by hand from $in\Wallpaper.jpg" }
    else           { Write-Log '  Wallpaper restored' }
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
        if (Restore-Files "$b '$($_.Name)' bookmarks" "$($_.FullName)\Bookmarks" $dest) { Write-Log "  $b '$($_.Name)' bookmarks restored" }
    }
}

# Firefox (manual import)
Get-ChildItem "$in\Firefox\*\*.jsonlz4" -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Log "  MANUAL: Firefox bookmarks: Library > Import and Backup > Restore > Choose File > $($_.FullName)"
}

# Outlook signatures
if (Test-Path "$in\Signatures") {
    $sig = "$appRoam\Microsoft\Signatures"
    if (Restore-Files 'Outlook signatures' "$in\Signatures" $sig) { Write-Log '  Outlook signatures restored' }
}

# Office templates
if (Test-Path "$in\Templates") {
    $tpl = "$appRoam\Microsoft\Templates"
    if (Restore-Files 'Office templates' "$in\Templates" $tpl) { Write-Log '  Office templates restored' }
}

# Excel Personal Macro Workbook and other startup files
if (Test-Path "$in\XLSTART") {
    $xlStart = "$appRoam\Microsoft\Excel\XLSTART"
    if (Restore-Files 'Excel XLSTART' "$in\XLSTART" $xlStart) { Write-Log '  Excel XLSTART restored' }
}

# Teams (new) custom backgrounds
if (Test-Path "$in\TeamsBackgrounds") {
    $teamsPkg = "$appLocal\Packages\MSTeams_8wekyb3d8bbwe"
    if (Test-Path $teamsPkg) {
        $teamsBg = "$teamsPkg\LocalCache\Microsoft\MSTeams\Backgrounds\Uploads"
        if (Restore-Files 'Teams backgrounds' "$in\TeamsBackgrounds" $teamsBg) { Write-Log '  Teams backgrounds restored' }
    } else {
        Write-Log "  MANUAL: Teams has not been launched for this user yet. Launch it once, then copy $in\TeamsBackgrounds\* to $teamsPkg\LocalCache\Microsoft\MSTeams\Backgrounds\Uploads"
    }
}

# Bluebeam Revu (closed above)
if (Test-Path "$in\Bluebeam") {
    $bbOk = $true
    if (Test-Path "$in\Bluebeam\Revu") {
        $bb = "$appRoam\Bluebeam Software\Revu"
        if (-not (Restore-Files 'Bluebeam' "$in\Bluebeam\Revu" $bb)) { $bbOk = $false }
    }
    foreach ($d in Get-ChildItem "$in\Bluebeam\ProgramDataStamps" -Directory -ErrorAction SilentlyContinue) {
        if (-not (Restore-Files 'Bluebeam stamps' $d.FullName "C:\ProgramData\Bluebeam Software\Bluebeam Revu\$($d.Name)\Stamps")) { $bbOk = $false }
    }
    # Newer Revu doesn't read an older version's folder, so a major upgrade (e.g. 20 to 21) needs an import in Revu
    $bbOld = @(Get-ChildItem "$in\Bluebeam\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name | Sort-Object { [int]$_ })
    $bbNew = @(Get-ChildItem "$appRoam\Bluebeam Software\Revu" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object Name | Sort-Object { [int]$_ })
    if ($bbOld.Count -and $bbNew.Count -and [int]$bbNew[-1] -gt [int]$bbOld[-1]) {
        $from = $bbOld[-1]; $to = $bbNew[-1]
        if ($bbOk) { Write-Log "  Bluebeam settings copied (Revu $from folder; Revu $to does not read it)" }
        Write-Log "  MANUAL: Bluebeam upgraded from Revu $from to $to. In Revu, Profiles > Manage Profiles > Import the .bpx files from $appRoam\Bluebeam Software\Revu\$from, then Tool Chest > Manage Tool Sets > Import the .btx files from the same folder"
    } else {
        if ($bbOk) { Write-Log '  Bluebeam settings restored' }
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
    if (Restore-Files 'Quick Access pins' $qaFile $qa) { Write-Log '  Quick Access pins restored' }
}

# Office ribbon / QAT customizations
if (Test-Path "$in\OfficeUI") {
    $office = "$appLocal\Microsoft\Office"
    if (Restore-Files 'Office ribbon / QAT' "$in\OfficeUI" $office) { Write-Log '  Office UI customizations restored' }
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
$backupText = if (Test-Path $Backup) { "Replaced files and settings were saved to $Backup (same folder layout as the profile). To undo one, close the app and copy it back, or import the .reg file" } elseif ($BackupFailed.Count) { 'No backup could be saved' } else { 'Nothing was replaced, so there is no backup' }
if ($BackupFailed.Count) {
    $backupText += ". Not backed up, but still replaced: $(@($BackupFailed | Select-Object -First 5) -join ', ')$(if ($BackupFailed.Count -gt 5) { " and $($BackupFailed.Count - 5) more" })"
}
Write-Log $backupText
Write-Log 'Restore complete'

# Summary file
$summary = @(
    "Konnect Summary v$KitVersion"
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
    'BACKUP'
    "  - $backupText"
    ''
    'SKIPPED BY TECH'
    $(if ($Skipped.Count) { $Skipped | ForEach-Object { "  - $_" } } else { '  - None' })
)
$summary | Set-Content $summaryFile -Encoding UTF8

# ---- Tech notes for the ticket ----
# Profile name goes in brackets for the tech to swap for the user's name. Apps are the source machine's apps now
# installed here, minus our agents and Windows/Office built-ins. Extensions come from the source machine's list.
$dot    = [char]0x2022
$who    = "[$($targetName -replace '\..*$')]"
$srcInfo = if (Test-Path "$in\Source.csv") { Import-Csv "$in\Source.csv" | Select-Object -First 1 }
$oldPc  = if ($srcInfo.Computer) { $srcInfo.Computer } else { '[OLD WORKSTATION]' }
$noteAppSkipRx = '^(ScreenConnect|Sentinel Agent|Archon Agent|AutoElevate|Liongard|Backup Manager|Timus|ZTAC|Third Wall|Blumira|BeachheadSecure|Mailprotector|ImmyBot|ConnectWise|Printer Installer Client|EZ Deploy|Microsoft (Edge|OneDrive|365|Office|OneNote|Teams|Windows Desktop Runtime|Windows Application Compatibility|\.NET|ASP\.NET|Visual C|Update Health)|Aplicaciones de Microsoft 365|KYOCERA|Kyocera|Ricoh|Canon|Konica|Brother|Lexmark|Epson|Xerox)'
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
$rBody += '<h2>Backup</h2><p>' + (ConvertTo-HtmlText $backupText) + '</p>'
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