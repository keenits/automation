# Kollect.ps1 (KIT Profile Migration Assistant: Snapshot)
# Collects QOL settings for every user profile on the machine.
# Runs as SYSTEM (Backstage or Automate). Output: C:\ProgramData\Automation\Kollect\<profile folder name>\

# Release number, shared with Konnect.ps1; bump both and publish a GitHub release on every change
$KitVersion = '1.2.3'

# Relaunch in 64-bit PowerShell if started from a 32-bit host (e.g. a 32-bit RMM agent)
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    & 'C:\Windows\sysnative\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass -File $MyInvocation.MyCommand.Path
    exit $LASTEXITCODE
}

$OutRoot = 'C:\ProgramData\Automation\Kollect'

# Profiles to skip, by profile folder name under C:\Users (not case-sensitive)
# Wildcards allowed (e.g. '~*aeadmin*' matches AutoElevate's temporary admin profiles)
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

# Folders on C:\ and in the user's profile that never hold user data, so the Heads up doesn't list them.
# Hidden folders (ProgramData, AppData, Recovery) and empty folders are always skipped. Wildcards allowed.
$SkipRootFolders = @(
    'Windows*', 'Program Files*', 'Users', 'PerfLogs', 'inetpub', 'OneDriveTemp'
    'temp', 'tmp', 'Autodesk'
    'Dell', 'HP', 'SWSetup', 'Lenovo', 'Intel', 'AMD', 'NVIDIA', 'Drivers'
)
$SkipProfileFolders = @('.*', 'OneDrive*', 'Contacts', 'Links', 'Saved Games', 'Searches', 'Favorites', '3D Objects')

function Test-Excluded ($Name) { [bool]($ExcludeUsers | Where-Object { $Name -like $_ }) }

New-Item -Path $OutRoot -ItemType Directory -Force | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Manual checks to do on the source machine before it is retired (written into each user's folder and the log)
$ComputerName = [System.Net.Dns]::GetHostName()
$ToDoBeforeRetire = @(
    'Third Wall: check for exceptions for this user/device and record them in the Notes file before retiring it'
    "AutoElevate rules ($ComputerName): check for rules for this user/device and record them in the Notes file before retiring it"
)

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
    Write-Output $line
    Add-Content -Path "$OutRoot\Collect.log" -Value $line
}

# Banner only when someone is watching (Backstage console); skipped when Automate runs it unattended
if ([Environment]::UserInteractive -and $Host.Name -eq 'ConsoleHost') {
    $Host.UI.RawUI.BackgroundColor = 'Black'
    Clear-Host
    # Letters stored as plain placeholders (# = | [ ] { }) and swapped for box-drawing characters when printed,
    # so this file stays plain ASCII for PowerShell 5.1
    $banner = @'
##]  ##] ######] ##]     ##]     #######] ######]########]
##| ##[}##[===##]##|     ##|     ##[====}##[====}{==##[==}
#####[} ##|   ##|##|     ##|     #####]  ##|        ##|
##[=##] ##|   ##|##|     ##|     ##[==}  ##|        ##|
##|  ##]{######[}#######]#######]#######]{######]   ##|
{=}  {=} {=====} {======}{======}{======} {=====}   {=}
'@
    $boxMap = @{ '#' = 0x2588; '=' = 0x2550; '|' = 0x2551; '[' = 0x2554; ']' = 0x2557; '{' = 0x255A; '}' = 0x255D }
    foreach ($k in $boxMap.Keys) { $banner = $banner.Replace($k, [string][char]$boxMap[$k]) }
    $bLines  = @('') + ($banner -split "`r?`n")
    $bWidth  = ($bLines | Measure-Object Length -Maximum).Maximum
    $tagline = "KIT Profile Migration Assistant  |  Snapshot  |  v$KitVersion"
    $bLines += '', ((' ' * [math]::Max(0, [int](($bWidth - $tagline.Length) / 2))) + $tagline), ''
    # Console color, not escape codes: tools like reg.exe reset escape-code colors partway through a run
    foreach ($l in $bLines) { Write-Host "  $l" -ForegroundColor DarkYellow }
}
Write-Log "Kollect v$KitVersion on $ComputerName"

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

# Files that couldn't be collected, by item (reset for each profile). Every file goes to Collect.log; the Heads up gets a short version.
$Missed = [ordered]@{}
function Add-Missed ($Item, $File, $Reason) {
    if (-not $Missed.Contains($Item)) { $Missed[$Item] = New-Object System.Collections.Generic.List[string] }
    $Missed[$Item].Add("$(Split-Path $File -Leaf): $Reason")
    Add-Content -Path "$OutRoot\Collect.log" -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')   NOT COLLECTED ($Item): $File ($Reason)"
}

# Copies a file or folder and records anything that fails
function Copy-Collected ($Item, $From, $To) {
    Copy-Item -LiteralPath $From -Destination $To -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable copyErrors
    foreach ($e in $copyErrors | Sort-Object { "$($_.TargetObject) $($_.Exception.Message)" } -Unique) {   # PowerShell can report one failure twice
        $m = $e.Exception.Message
        $reason = if ($m -match 'used by another process') { 'in use' } elseif ($m -match 'denied') { 'access denied, possibly encrypted' } else { $m }
        Add-Missed $Item $(if ($e.TargetObject) { "$($e.TargetObject)" } else { $From }) $reason
    }
}

# Copies an app's settings folder with robocopy: locked files are skipped instead of retried (the app may be open),
# and embedded browser caches (WebView2) are left out, since they are large and rebuilt by the app
function Copy-AppSettings ($Item, $From, $To) {
    $result = robocopy $From $To /E /R:0 /W:0 /XJ /XD .WebView2 EBWebView WebCache GPUCache 'Code Cache' /NFL /NDL /NJH /NJS /NP
    if ($LASTEXITCODE -lt 8) { return }   # 8 and up means something wasn't copied
    $code = $LASTEXITCODE
    $failed = @($result | Where-Object { $_ -match 'ERROR (\d+) \(0x[0-9A-F]+\) .*?((?:[A-Z]:|\\)\\.*)$' } | ForEach-Object {
        $null = $_ -match 'ERROR (\d+) \(0x[0-9A-F]+\) .*?((?:[A-Z]:|\\)\\.*)$'
        [pscustomobject]@{ File = $Matches[2].Trim(); Code = $Matches[1] }
    })
    foreach ($f in $failed) {
        $reason = switch ($f.Code) { '32' { 'in use' } '5' { 'access denied, possibly encrypted' } default { "robocopy error $_" } }
        Add-Missed $Item $f.File $reason
    }
    if (-not $failed.Count) { Add-Missed $Item $From "robocopy exit code $code" }
}

# Exports a key under the user's hive and swaps the SID for a placeholder so Restore can retarget it
function Export-UserKey ($Sid, $SubKey, $File) {
    if (-not (Test-Path "Registry::HKEY_USERS\$Sid\$SubKey")) { return }
    reg export "HKU\$Sid\$SubKey" $File /y | Out-Null
    if ($LASTEXITCODE -ne 0) { Add-Missed 'Registry settings' $SubKey 'export failed'; return }
    (Get-Content $File -Raw -Encoding Unicode).Replace("HKEY_USERS\$Sid", 'HKEY_USERS\__SID__') | Set-Content $File -Encoding Unicode
}

# ---- Machine-wide data (gathered once) ----
# App folder (reference for Konnect's pin check): InstallLocation, else the folder of DisplayIcon or
# UninstallString. MSI and Windows Installer paths are skipped since they aren't the app's own folder.
function Get-InstallPath ($App) {
    if ($App.InstallLocation) { return $App.InstallLocation.Trim('" ').TrimEnd('\') }
    foreach ($v in $App.DisplayIcon, $App.UninstallString) {
        if (-not $v) { continue }
        $file = if ($v -match '^"([^"]+)"') { $Matches[1] } else { ($v -split ',')[0] -replace '\s+/.*$', '' }
        if ($file -match 'msiexec|\\Windows\\Installer\\') { continue }
        if ($file -match '\.(exe|ico|dll)$') { return Split-Path $file }
    }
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

# Extension IDs a Chromium browser profile has registered (Preferences / Secure Preferences). Uninstalled or
# never-enabled extensions can leave folders behind; only registered ones are listed. $null = settings unreadable,
# in which case every folder is listed as before.
function Get-RegisteredExtIds ($ProfileDir) {
    $ids = @(); $read = $false
    foreach ($f in 'Secure Preferences', 'Preferences') {
        try { $j = Get-Content "$ProfileDir\$f" -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json; $read = $true } catch { continue }
        if ($j.extensions.settings) { $ids += $j.extensions.settings.PSObject.Properties.Name }
    }
    if ($read -and $ids.Count) { , $ids } else { $null }   # no IDs at all = format changed; fall back to folders
}

$machineApps = foreach ($path in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
    Get-ItemProperty -Path $path -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 } |
        Select-Object DisplayName, DisplayVersion, Publisher, @{n='Scope';e={'Machine'}}, @{n='InstallPath';e={Get-InstallPath $_}}
}

$ports = @{}
Get-PrinterPort -ErrorAction SilentlyContinue | ForEach-Object { $ports[$_.Name] = $_.PrinterHostAddress }
$localPrinters = Get-Printer -ErrorAction SilentlyContinue

# Monitors (machine-wide): model, serial, connection type, adapter
# Keys are strings: the internal-panel code (0x80000000) doesn't fit a 32-bit signed integer
$types = @{ '0'='VGA'; '4'='DVI'; '5'='HDMI'; '6'='LVDS (internal)'; '10'='DisplayPort'; '11'='DisplayPort (internal)'
            '15'='Miracast (wireless)'; '16'='USB display'; '2147483648'='Internal panel' }
$ids = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction SilentlyContinue
$monitors = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorConnectionParams -ErrorAction SilentlyContinue | ForEach-Object {
    $c  = $_
    $id = $ids | Where-Object InstanceName -eq $c.InstanceName
    $pnpId    = $c.InstanceName -replace '_\d+$', ''
    $parent   = (Get-PnpDeviceProperty -InstanceId $pnpId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue).Data
    $adapter  = if ($parent) { (Get-PnpDevice -InstanceId $parent -ErrorAction SilentlyContinue).FriendlyName }
    $vot      = "$($c.VideoOutputTechnology)"
    $reported = if ($types.ContainsKey($vot)) { $types[$vot] } else { "Other ($vot)" }
    $conn = $reported; $note = ''
    if ($parent -like 'USB\*' -or $adapter -match 'USB|DisplayLink') {
        $conn = 'USB'
        $note = "Not HDMI or DisplayPort from the computer; likely connection is USB through $adapter (driver reports $reported)"
    }
    [pscustomobject]@{
        Monitor    = (-join [char[]]($id.UserFriendlyName | Where-Object { $_ }))
        Maker      = (-join [char[]]($id.ManufacturerName | Where-Object { $_ }))
        Serial     = (-join [char[]]($id.SerialNumberID   | Where-Object { $_ }))
        Connection = $conn
        Adapter    = $adapter
        Note       = $note
    }
}

# Scanners and other imaging devices (machine-wide)
$scanners = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Image'" -ErrorAction SilentlyContinue |
    Select-Object Name, Manufacturer, Status, PNPDeviceID

# Store apps for all users, filtered per user below (Get-AppxPackage -User fails on Entra SIDs)
$allStoreApps = Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
    Where-Object { -not $_.IsFramework -and -not $_.NonRemovable -and $_.SignatureKind -eq 'Store' }

# Wi-Fi profile names only (no keys)
$wifi = netsh wlan show profiles 2>$null | Select-String 'All User Profile\s+:\s(.+)$' |
    ForEach-Object { [pscustomobject]@{ Profile = $_.Matches[0].Groups[1].Value.Trim() } }

# Sage 300 shared data path (user screen settings live in its USER folder)
$sageCfg    = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\ACCPAC International, Inc.\ACCPAC\Configuration' -ErrorAction SilentlyContinue
$sageShared = if ($sageCfg) { ($sageCfg.PSObject.Properties | Where-Object { $_.Name -like 'Shared*Data' } | Select-Object -First 1).Value }

# Folders that hold at least one visible file, minus the skip list
function Get-OtherFolders ($Path, $SkipNames) {
    Get-ChildItem $Path -Directory -ErrorAction SilentlyContinue | Where-Object {
        $name = $_.Name
        -not ($SkipNames | Where-Object { $name -like $_ }) -and
            (Get-ChildItem -LiteralPath $_.FullName -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1)
    } | ForEach-Object FullName
}
$rootFolders = @(Get-OtherFolders 'C:\' $SkipRootFolders)

# App install list from the repo (which apps install via ImmyBot, Automate or manually); section skipped if unavailable
$AppListUrl = 'https://raw.githubusercontent.com/keenits/automation/main/utilities/Kollect/ImmyApps.csv'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try   { $appList = @((Invoke-WebRequest "$AppListUrl`?t=$(Get-Date -Format yyyyMMddHHmmss)" -UseBasicParsing -ErrorAction Stop).Content | ConvertFrom-Csv) }
catch { $appList = $null; Write-Log "WARNING: could not download the app list ($AppListUrl); app install section skipped" }

# Matches a user's installed apps against the app list and picks the ImmyBot entry (by year or version where needed)
function Get-AppInstallPlan ($Apps) {
    $rows = foreach ($a in $appList) {
        foreach ($i in $Apps) {
            $m = [regex]::Match("$($i.DisplayName)", $a.MatchPattern)
            if (-not $m.Success) { continue }
            $action = $a.Action; $immy = $a.ImmyName; $notes = $a.Notes
            if ($a.VersionFrom) {
                $v = if ($a.VersionFrom -eq 'Name') { $m.Groups[$m.Groups.Count - 1].Value } else { ("$($i.DisplayVersion)" -split '\.')[0] }
                if ($a.VersionMap) {
                    $map = @{}; foreach ($pair in $a.VersionMap -split ';') { $k, $val = $pair -split '=', 2; $map[$k] = $val }
                    $v = if ($map.ContainsKey("$v")) { $map["$v"] } else { '' }
                }
                $immy = $a.ImmyName -split ';' | Where-Object { $v -and $_ -like "* $v" } | Select-Object -First 1
                if (-not $immy) { $action = 'Manual'; $notes = (@('This version is not in ImmyBot') + @($a.Notes | Where-Object { $_ })) -join '. ' }
            }
            $url = if ($action -eq 'Manual') { $a.DownloadUrl } else { '' }
            [pscustomobject]@{ App = $a.App; Installed = "$($i.DisplayName) $($i.DisplayVersion)".Trim(); Action = $action; ImmyName = $immy; Notes = $notes; DownloadUrl = $url }
        }
    }
    # One row per app to install (an app can be listed under machine and user scope)
    $rows | Group-Object Action, App, ImmyName | ForEach-Object {
        $f = $_.Group[0]
        [pscustomobject]@{ App = $f.App; Installed = (@($_.Group.Installed) | Sort-Object -Unique) -join '; '; Action = $f.Action; ImmyName = $f.ImmyName; Notes = $f.Notes; DownloadUrl = $f.DownloadUrl }
    } | Sort-Object Action, App, ImmyName
}

# ---- User profiles (domain S-1-5-21 and Entra S-1-12-1) ----
$profiles = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' |
    Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' } |
    ForEach-Object { [pscustomobject]@{ Sid = $_.PSChildName; Path = $_.GetValue('ProfileImagePath') } } |
    Where-Object { $_.Path -and (Test-Path $_.Path) -and -not (Test-Excluded (Split-Path $_.Path -Leaf)) }

# ---- Profile choice (interactive runs only; unattended runs collect every profile) ----
$profiles = @($profiles)
if ($profiles.Count -gt 1 -and [Environment]::UserInteractive -and $Host.Name -eq 'ConsoleHost') {
    $wmi = @{}
    Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | ForEach-Object { $wmi[$_.SID] = $_ }
    Write-Host ''
    Write-Host '  Profiles found:'
    for ($i = 0; $i -lt $profiles.Count; $i++) {
        $w    = $wmi[$profiles[$i].Sid]
        $last = if ($w.LastUseTime) { $w.LastUseTime.ToString('yyyy-MM-dd') } else { 'unknown' }
        Write-Host ("    {0}. {1,-24} last used {2}{3}" -f ($i + 1), (Split-Path $profiles[$i].Path -Leaf), $last, $(if ($w.Loaded) { '   (signed in)' }))
    }
    do {
        $answer = Read-Host '  Enter numbers to collect (e.g. 1,3), or press Enter for all'
        $picks  = @($answer -split '[,\s]+' | Where-Object { $_ })
        $valid  = -not ($picks | Where-Object { $_ -notmatch '^\d+$' -or [int]$_ -lt 1 -or [int]$_ -gt $profiles.Count })
        if (-not $valid) { Write-Host '  Use numbers from the list, separated by commas.' -ForegroundColor Yellow }
    } until ($valid)
    if ($picks) {
        $chosenSids = @($picks | ForEach-Object { $profiles[[int]$_ - 1].Sid } | Sort-Object -Unique)
        foreach ($s in $profiles | Where-Object { $chosenSids -notcontains $_.Sid }) { Write-Log "Skipped by tech: $(Split-Path $s.Path -Leaf)" }
        $profiles = @($profiles | Where-Object { $chosenSids -contains $_.Sid })
    }
    Write-Host ''
}

$Problems = @()   # profiles with missing files or no zip, for the last line
foreach ($p in $profiles) {
    $Missed   = [ordered]@{}
    $sid      = $p.Sid
    $user     = Split-Path $p.Path -Leaf
    $out      = "$OutRoot\$user"
    $appRoam  = "$($p.Path)\AppData\Roaming"
    $appLocal = "$($p.Path)\AppData\Local"
    $hive     = "Registry::HKEY_USERS\$sid"

    Write-Log "Collecting $user ($sid)"
    if (Test-Path $out) { Remove-Item $out -Recurse -Force }
    New-Item -Path $out -ItemType Directory -Force | Out-Null

    # Load hive if user is not signed in
    $loaded = $false; $hiveFailed = $false
    if (-not (Test-Path $hive)) {
        reg load "HKU\$sid" "$($p.Path)\NTUSER.DAT" | Out-Null
        if ($LASTEXITCODE -eq 0) { $loaded = $true } else { $hiveFailed = $true; Write-Log "  WARNING: could not load the registry hive, registry items skipped" }
    }

    # Installed apps
    $userApps = Get-ItemProperty "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\*" -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 } |
        Select-Object DisplayName, DisplayVersion, Publisher, @{n='Scope';e={'User'}}, @{n='InstallPath';e={Get-InstallPath $_}}
    $storeApps = $allStoreApps |
        Where-Object { $_.PackageUserInformation | Where-Object { "$_" -like "*$sid*" -and "$_" -like '*Installed*' } } |
        Select-Object @{n='DisplayName';e={$_.Name}}, @{n='DisplayVersion';e={$_.Version}}, Publisher, @{n='Scope';e={'Store'}}, @{n='InstallPath';e={$_.InstallLocation}}
    @($machineApps) + @($userApps) + @($storeApps) | Sort-Object Scope, DisplayName |
        Export-Csv "$out\InstalledApps.csv" -NoTypeInformation -Encoding UTF8

    # Default apps (reference for Konnect's to-do)
    $defApps = @(Get-DefaultApps $hive)
    if ($defApps) { $defApps | Export-Csv "$out\DefaultApps.csv" -NoTypeInformation -Encoding UTF8 }

    # Taskbar pins
    $tb = "$appRoam\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
    if (Test-Path $tb) { Copy-Collected 'Taskbar pins' $tb "$out\TaskBar" }
    Export-UserKey $sid 'Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband' "$out\Taskband.reg"

    # Mapped drives
    Export-UserKey $sid 'Network' "$out\Network.reg"
    $drives = Get-ChildItem "$hive\Network" -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{ Drive = "$($_.PSChildName.ToUpper()):"; Path = (Get-ItemProperty $_.PSPath).RemotePath }
    }
    if ($drives) { $drives | Export-Csv "$out\MappedDrives.csv" -NoTypeInformation -Encoding UTF8 }

    # Printers (reference only)
    $default = ((Get-ItemProperty "$hive\Software\Microsoft\Windows NT\CurrentVersion\Windows" -ErrorAction SilentlyContinue).Device -split ',')[0]
    $connections = Get-ChildItem "$hive\Printers\Connections" -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName.Replace(',', '\') }
    $printerRows = @(
        foreach ($pr in $localPrinters) {
            [pscustomobject]@{ Type='Local'; Name=$pr.Name; Driver=$pr.DriverName; Port=$pr.PortName; Host=$ports[$pr.PortName]; Default=($pr.Name -eq $default) }
        }
        foreach ($c in $connections) {
            [pscustomobject]@{ Type='Shared'; Name=$c; Driver=''; Port=''; Host=($c -split '\\')[2]; Default=($c -eq $default) }
        }
    )
    $printerRows | Export-Csv "$out\Printers.csv" -NoTypeInformation -Encoding UTF8

    # Wi-Fi (reference only)
    if ($wifi) { $wifi | Export-Csv "$out\WiFi.csv" -NoTypeInformation -Encoding UTF8 }

    # Known folder paths (the files are counted further down, after the hive is unloaded)
    $folderPaths = [ordered]@{}
    $usf = Get-Item "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction SilentlyContinue
    if ($usf) {
        $folderNames = [ordered]@{ Desktop='Desktop'; Documents='Personal'; Pictures='My Pictures'; Downloads='{374DE290-123F-4565-9164-39C4925E467B}'; Videos='My Video'; Music='My Music' }
        foreach ($f in $folderNames.Keys) {
            $raw = $usf.GetValue($folderNames[$f], $null, 'DoNotExpandEnvironmentNames')
            if ($raw) { $folderPaths[$f] = $raw -ireplace '%USERPROFILE%', $p.Path }
        }
        $usf.Close()
    }

    # Monitors (reference only)
    if ($monitors) { $monitors | Export-Csv "$out\Monitors.csv" -NoTypeInformation -Encoding UTF8 }

    # Scanners (reference only)
    if ($scanners) { $scanners | Export-Csv "$out\Scanners.csv" -NoTypeInformation -Encoding UTF8 }

    # Outlook (classic) profile: attached PST files and configured accounts (reference only)
    $olRows = Get-ChildItem "$hive\Software\Microsoft\Office\16.0\Outlook\Profiles" -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        $key    = $_
        $olProf = ($key.Name -split '\\Profiles\\')[1].Split('\')[0]
        $pst    = $key.GetValue('001f6700')
        if ($pst -is [byte[]]) {
            $pstPath = [Text.Encoding]::Unicode.GetString($pst).TrimEnd([char]0)
            $pstFile = Get-Item -LiteralPath $pstPath -ErrorAction SilentlyContinue
            [pscustomobject]@{
                OutlookProfile = $olProf; Type = 'PST file'; Value = $pstPath
                SizeMB   = if ($pstFile) { [math]::Round($pstFile.Length / 1MB, 1) } else { 'Not found' }
                Location = if ($pstPath -like '*OneDrive*') { 'OneDrive' } elseif ($pstPath -like '\\*') { 'Network' } else { 'Local' }
            }
        }
        if ($key.Name -like '*\9375CFF0413111d3B88A00104B2A6676\*') {
            $acct = $key.GetValue('Account Name')
            if ($acct -is [byte[]]) { $acct = [Text.Encoding]::Unicode.GetString($acct).TrimEnd([char]0) }
            if ($acct) { [pscustomobject]@{ OutlookProfile = $olProf; Type = 'Account'; Value = $acct; SizeMB = ''; Location = '' } }
        }
    }
    if ($olRows) { $olRows | Sort-Object OutlookProfile, Type, Value -Unique | Export-Csv "$out\Outlook.csv" -NoTypeInformation -Encoding UTF8 }

    # OneDrive accounts (reference only)
    $odRows = Get-ChildItem "$hive\Software\Microsoft\OneDrive\Accounts" -ErrorAction SilentlyContinue | ForEach-Object {
        $a = Get-ItemProperty $_.PSPath
        if ($a.UserEmail -or $a.UserFolder) {
            [pscustomobject]@{ Account = $_.PSChildName; Email = $a.UserEmail; DisplayName = $a.DisplayName; Folder = $a.UserFolder; TenantId = $a.ConfiguredTenantId }
        }
    }
    if ($odRows) { $odRows | Export-Csv "$out\OneDrive.csv" -NoTypeInformation -Encoding UTF8 }

    # SharePoint libraries synced through OneDrive: names, URL and IDs from OneDrive's settings files, so Konnect can re-add them (TenantAutoMount)
    $scopeRx = '^libraryScope = \d+ \S+ \d+ "(?<site>[^"]*)" "(?<list>[^"]*)" (?<type>\d+) "(?<url>[^"]*)" "(?<tenant>[^"]*)" (?<siteId>[0-9a-f]{32}) (?<webId>[0-9a-f]{32}) (?<listId>[0-9a-f]{32}) \d+ "(?<path>[^"]*)"'
    $spRows = foreach ($od in $odRows) {
        $iniLines = Get-ChildItem "$appLocal\Microsoft\OneDrive\settings\$($od.Account)\*.ini" -ErrorAction SilentlyContinue | Get-Content -Encoding Unicode -ErrorAction SilentlyContinue
        foreach ($line in $iniLines) {
            if ($line -notmatch $scopeRx) { continue }
            $m = $Matches.Clone()
            if ($m.type -eq '2') { continue }   # type 2 is the user's own OneDrive
            $ids = foreach ($k in 'siteId', 'webId', 'listId') { "$k=%7B$(([guid]$m[$k]).ToString())%7D" }
            $url = [uri]::EscapeDataString($m.url) -replace '\.', '%2E' -replace '-', '%2D'
            [pscustomobject]@{
                Name      = "$($m.site) - $($m.list)"
                WebUrl    = $m.url
                LocalPath = $m.path
                LibraryId = "tenantId=$($m.tenant)&$($ids -join '&')&webUrl=$url&version=1"
            }
        }
    }
    $spRows = @($spRows | Sort-Object LibraryId -Unique)
    if ($spRows.Count) { $spRows | Export-Csv "$out\SharePoint.csv" -NoTypeInformation -Encoding UTF8 }

    # Wallpaper
    $wp = "$appRoam\Microsoft\Windows\Themes\TranscodedWallpaper"
    if (Test-Path $wp) {
        Copy-Collected 'Wallpaper' $wp "$out\Wallpaper.jpg"
        $desk = Get-ItemProperty "$hive\Control Panel\Desktop" -ErrorAction SilentlyContinue
        [pscustomobject]@{ WallpaperStyle = $desk.WallpaperStyle; TileWallpaper = $desk.TileWallpaper } |
            ConvertTo-Json | Set-Content "$out\Wallpaper.json"
    }

    # Theme, accent color, Explorer options, desktop icon positions
    New-Item "$out\Settings" -ItemType Directory -Force | Out-Null
    $settingsKeys = [ordered]@{
        Personalize      = 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        Accent           = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Accent'
        DWM              = 'Software\Microsoft\Windows\DWM'
        ExplorerAdvanced = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
        DesktopIcons     = 'Software\Microsoft\Windows\Shell\Bags\1\Desktop'
    }
    foreach ($k in $settingsKeys.Keys) { Export-UserKey $sid $settingsKeys[$k] "$out\Settings\$k.reg" }

    # Per-user fonts (only fonts the user installed; most profiles have none)
    $fontDir = "$appLocal\Microsoft\Windows\Fonts"
    $fontKey = Get-Item "$hive\Software\Microsoft\Windows NT\CurrentVersion\Fonts" -ErrorAction SilentlyContinue
    if ((Test-Path $fontDir) -and $fontKey) {
        $fontMap = foreach ($name in $fontKey.GetValueNames()) {
            $val = $fontKey.GetValue($name)
            if (-not $val) { continue }
            $file = Split-Path $val -Leaf
            if (Test-Path "$fontDir\$file") { [pscustomobject]@{ Name = $name; File = $file } }
        }
        if ($fontMap) {
            New-Item "$out\Fonts" -ItemType Directory -Force | Out-Null
            $fontMap | ForEach-Object { Copy-Collected 'Per-user fonts' "$fontDir\$($_.File)" "$out\Fonts" }
            $fontMap | Export-Csv "$out\Fonts.csv" -NoTypeInformation -Encoding UTF8
        }
    }
    if ($fontKey) { $fontKey.Close() }

    # Unload hive before file copies
    if ($loaded) {
        # Release registry handles held by script variables, then retry the unload
        $key = $null; $usf = $null; $fontKey = $null
        [gc]::Collect(); [gc]::WaitForPendingFinalizers(); [gc]::Collect()
        $unloaded = $false
        for ($i = 0; $i -lt 5 -and -not $unloaded; $i++) {
            Start-Sleep -Seconds 2
            reg unload "HKU\$sid" 2>$null | Out-Null
            $unloaded = ($LASTEXITCODE -eq 0)
        }
        if (-not $unloaded) { Write-Log "  WARNING: could not unload the registry hive for $user. Reboot this machine before $user signs in on it." }
    }

    # Known folders (reference only, shows OneDrive redirection and size)
    if ($folderPaths.Count) {
        $folderRows = foreach ($f in $folderPaths.Keys) {
            $path  = $folderPaths[$f]
            $files = if (Test-Path -LiteralPath $path) { Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue }
            [pscustomobject]@{
                Folder   = $f
                Path     = $path
                OneDrive = ($path -like '*OneDrive*')
                Files    = @($files).Count
                SizeMB   = [math]::Round(($files | Measure-Object Length -Sum).Sum / 1MB, 1)
            }
        }
        $folderRows | Export-Csv "$out\Folders.csv" -NoTypeInformation -Encoding UTF8
    }

    # Other folders that may hold user data (names only): C:\ plus this profile, minus known folders and synced libraries
    $syncPaths  = @($odRows | ForEach-Object Folder) + @($spRows | ForEach-Object LocalPath) | Where-Object { $_ }
    $otherFolders = $rootFolders + @(Get-OtherFolders $p.Path $SkipProfileFolders | Where-Object {
        $dir = $_
        @($folderPaths.Values) -notcontains $dir -and -not ($syncPaths | Where-Object { "$_\".StartsWith("$dir\", 'OrdinalIgnoreCase') })
    })

    # Edge / Chrome bookmarks
    $browsers = @{ Edge = "$appLocal\Microsoft\Edge\User Data"; Chrome = "$appLocal\Google\Chrome\User Data" }
    foreach ($b in $browsers.Keys) {
        Get-ChildItem $browsers[$b] -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path "$($_.FullName)\Bookmarks" } |
            ForEach-Object {
                $dest = "$out\$b\$($_.Name)"
                New-Item $dest -ItemType Directory -Force | Out-Null
                Copy-Collected "$b bookmarks" "$($_.FullName)\Bookmarks" $dest
            }
    }

    # Edge / Chrome extensions (reference only)
    $regCache = @{}
    $extRows = foreach ($b in $browsers.Keys) {
        Get-ChildItem "$($browsers[$b])\*\Extensions\*" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $profDir = $_.Parent.Parent.FullName
            if (-not $regCache.ContainsKey($profDir)) { $regCache[$profDir] = Get-RegisteredExtIds $profDir }
            if ($null -ne $regCache[$profDir] -and $regCache[$profDir] -notcontains $_.Name) { return }   # leftover folder
            $ver = Get-ChildItem $_.FullName -Directory | Sort-Object Name -Descending | Select-Object -First 1
            if (-not $ver) { return }
            try { $m = Get-Content "$($ver.FullName)\manifest.json" -Raw | ConvertFrom-Json } catch { return }
            $extName = $m.name
            if ($extName -match '^__MSG_(.+)__$' -and $m.default_locale) {
                $key = $Matches[1]
                try { $extName = (Get-Content "$($ver.FullName)\_locales\$($m.default_locale)\messages.json" -Raw | ConvertFrom-Json).$key.message } catch {}
            }
            [pscustomobject]@{ Browser = $b; Profile = $_.Parent.Parent.Name; Name = $extName; Id = $_.Name; Version = $ver.Name }
        }
    }
    # Browser sign-in and password sync, from each profile's Preferences (settings only; password data is never opened).
    # Anything unexpected reports "couldn't read" so a browser change shows up instead of going quiet.
    $pwSync = foreach ($b in $browsers.Keys) {
        Get-ChildItem $browsers[$b] -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(Default|Profile \d+)$' -and (Test-Path "$($_.FullName)\Preferences") } | ForEach-Object {
            $label = "$b '$($_.Name)'"
            try { $pref = Get-Content "$($_.FullName)\Preferences" -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { "$label`: password sync status couldn't be read; check it in the browser"; return }
            $email = @($pref.account_info | ForEach-Object { $_.email } | Where-Object { $_ })[0]
            if (-not $email) { "$label`: not signed in to the browser, so any saved passwords won't follow the user; confirm in the browser before retiring the machine"; return }
            $setup = $pref.sync.has_setup_completed
            $pw    = if ($pref.sync.keep_everything_synced -eq $true) { $true } else { $pref.sync.passwords }
            if ($null -eq $setup -or $null -eq $pw) { "$label`: password sync status couldn't be read (signed in as $email); check it in the browser" }
            elseif (-not $setup -or -not $pw) { "$label`: password sync appears OFF (signed in as $email); confirm in the browser before retiring the machine" }
        }
    }

    # Firefox extensions (user-installed only, from each profile's extensions.json)
    $ffRows = Get-ChildItem "$appRoam\Mozilla\Firefox\Profiles" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $profName = $_.Name
        try { $addons = (Get-Content "$($_.FullName)\extensions.json" -Raw -ErrorAction Stop | ConvertFrom-Json).addons } catch { return }
        $addons | Where-Object { $_.type -eq 'extension' -and $_.location -eq 'app-profile' } | ForEach-Object {
            [pscustomobject]@{ Browser = 'Firefox'; Profile = $profName; Name = $_.defaultLocale.name; Id = $_.id; Version = $_.version }
        }
    }
    $extRows = @($extRows) + @($ffRows) | Where-Object { $_ }
    if ($extRows) { $extRows | Export-Csv "$out\Extensions.csv" -NoTypeInformation -Encoding UTF8 }

    # Firefox bookmarks (newest automatic backup per profile)
    Get-ChildItem "$appRoam\Mozilla\Firefox\Profiles" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $latest = Get-ChildItem "$($_.FullName)\bookmarkbackups\*.jsonlz4" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) {
            $dest = "$out\Firefox\$($_.Name)"
            New-Item $dest -ItemType Directory -Force | Out-Null
            Copy-Collected 'Firefox bookmarks' $latest.FullName $dest
        }
    }

    # Outlook signatures (classic Outlook)
    $sig = "$appRoam\Microsoft\Signatures"
    if (Test-Path $sig) { Copy-Collected 'Outlook signatures' $sig "$out\Signatures" }

    # Office templates (Normal.dotm, custom templates; skips the LiveContent download cache)
    $tpl = "$appRoam\Microsoft\Templates"
    if (Test-Path $tpl) {
        New-Item "$out\Templates" -ItemType Directory -Force | Out-Null
        Get-ChildItem $tpl -Exclude LiveContent | ForEach-Object { Copy-Collected 'Office templates' $_.FullName "$out\Templates" }
    }

    # Excel Personal Macro Workbook and other startup files
    $xlStart = "$appRoam\Microsoft\Excel\XLSTART"
    if (Get-ChildItem $xlStart -File -ErrorAction SilentlyContinue) { Copy-Collected 'Excel XLSTART' $xlStart "$out\XLSTART" }

    # Teams (new) custom backgrounds
    $teamsBg = "$appLocal\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams\Backgrounds\Uploads"
    if (Get-ChildItem $teamsBg -File -ErrorAction SilentlyContinue) { Copy-Collected 'Teams backgrounds' $teamsBg "$out\TeamsBackgrounds" }

    # Bluebeam Revu (profiles, tool sets, stamps on 21.10+; all version folders)
    $bb = "$appRoam\Bluebeam Software\Revu"
    if (Test-Path $bb) {
        Copy-AppSettings 'Bluebeam' $bb "$out\Bluebeam\Revu"
    }
    # Pre-21.10 / Revu 20 stamps live in ProgramData
    Get-ChildItem 'C:\ProgramData\Bluebeam Software\Bluebeam Revu\*\Stamps' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $dest = "$out\Bluebeam\ProgramDataStamps\$($_.Parent.Name)"
        New-Item (Split-Path $dest) -ItemType Directory -Force | Out-Null
        Copy-Collected 'Bluebeam' $_.FullName $dest
    }

    # Autodesk (raw backup only; restore with Autodesk's Import Settings tool or manually)
    $adsk = "$appRoam\Autodesk"
    if (Test-Path $adsk) { Copy-AppSettings 'Autodesk' $adsk "$out\Autodesk" }

    # Sage 300 (record shared data path; back up USER folder only if shared data is local)
    if ($sageShared) {
        New-Item "$out\Sage300" -ItemType Directory -Force | Out-Null
        Set-Content "$out\Sage300\SharedDataPath.txt" -Value $sageShared
        if ($sageShared -notlike '\\*' -and (Test-Path "$sageShared\USER")) {
            Copy-Collected 'Sage 300' "$sageShared\USER" "$out\Sage300\USER"
        }
    }

    # Quick Access pins
    $qa = "$appRoam\Microsoft\Windows\Recent\AutomaticDestinations\f01b4d95cf55d32a.automaticDestinations-ms"
    if (Test-Path $qa) { Copy-Collected 'Quick Access pins' $qa $out }

    # Windows VPN connections (phonebook entries only; saved credentials and pre-shared keys are not in these files)
    $pbks = [ordered]@{ User = "$appRoam\Microsoft\Network\Connections\Pbk\rasphone.pbk"; AllUsers = 'C:\ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk' }
    $vpnRows = foreach ($scope in $pbks.Keys) {
        $entries = @(Get-VpnEntries $pbks[$scope])
        if (-not $entries.Count) { continue }
        New-Item "$out\VPN" -ItemType Directory -Force | Out-Null
        Copy-Collected 'VPN connections' $pbks[$scope] "$out\VPN\$scope.pbk"
        foreach ($e in $entries) { [pscustomobject]@{ Name = $e.Name; Scope = $(if ($scope -eq 'User') { 'User' } else { 'All users' }); Type = $e.VpnType; Server = $e.Server } }
    }
    if ($vpnRows) { $vpnRows | Export-Csv "$out\VPN.csv" -NoTypeInformation -Encoding UTF8 }

    # Office ribbon / QAT customizations
    $officeUI = Get-ChildItem "$appLocal\Microsoft\Office\*.officeUI" -ErrorAction SilentlyContinue
    if ($officeUI) {
        New-Item "$out\OfficeUI" -ItemType Directory -Force | Out-Null
        $officeUI | ForEach-Object { Copy-Collected 'Office ribbon / QAT' $_.FullName "$out\OfficeUI" }
    }

    # HTML report (travels in the zip)
    $csvList = [ordered]@{
        'Installed apps'                  = 'InstalledApps.csv'
        'Printers'                        = 'Printers.csv'
        'Monitors'                        = 'Monitors.csv'
        'Scanners'                        = 'Scanners.csv'
        'Outlook (PST files and accounts)'= 'Outlook.csv'
        'OneDrive accounts'               = 'OneDrive.csv'
        'SharePoint libraries'            = 'SharePoint.csv'
        'Known folders'                   = 'Folders.csv'
        'Mapped drives'                   = 'MappedDrives.csv'
        'Wi-Fi networks'                  = 'WiFi.csv'
        'VPN connections'                 = 'VPN.csv'
        'Browser extensions'              = 'Extensions.csv'
        'Default apps'                    = 'DefaultApps.csv'
        'Per-user fonts'                  = 'Fonts.csv'
    }
    $lists = [ordered]@{}
    foreach ($k in $csvList.Keys) { $lists[$k] = if (Test-Path "$out\$($csvList[$k])") { @(Import-Csv "$out\$($csvList[$k])") } else { @() } }

    # Apps to install on the target machine (only apps on the source machine that are on the app list)
    $appHtml = '<h2>Apps to install on the target machine</h2>'
    if ($null -eq $appList) {
        $appHtml += '<p>App list unavailable when this ran; check Installed apps below.</p>'
    } else {
        $plan = @(Get-AppInstallPlan $lists['Installed apps'])
        if ($plan.Count) { $plan | Export-Csv "$out\AppInstall.csv" -NoTypeInformation -Encoding UTF8 }
        $fmt = { param($r, $name) "$name (source machine: $($r.Installed))" + $(if ($r.Notes) { ". $($r.Notes)" }) + $(if ($r.DownloadUrl) { ". Download: $($r.DownloadUrl)" }) }
        $immyApps   = @($plan | Where-Object Action -eq 'Immy')
        $autoApps   = @($plan | Where-Object Action -eq 'Automate')
        $manualApps = @($plan | Where-Object Action -eq 'Manual')
        if (-not $plan.Count) { $appHtml += '<p>No apps from the install list were found on this machine.</p>' }
        if ($immyApps.Count) {
            $appHtml += '<p><b>Available in ImmyBot:</b></p>' + (ConvertTo-HtmlList ($immyApps | ForEach-Object { & $fmt $_ $_.ImmyName }) '')
            $appHtml += '<p>To install from ImmyBot:</p>' + '<ol><li>Go to ImmyBot &gt; Computers &gt; [target machine] &gt; Software tab.</li><li>Select the software from the dropdown list.</li><li>Leave any optional settings at their defaults.</li><li>Choose "Suppress Reboots", then hit Deploy.</li></ol>'
        }
        if ($autoApps.Count)   { $appHtml += '<p><b>Install through Automate:</b></p>' + (ConvertTo-HtmlList ($autoApps | ForEach-Object { & $fmt $_ $_.App }) '') }
        if ($manualApps.Count) { $appHtml += '<p><b>Install manually (not in ImmyBot):</b></p>' + ((ConvertTo-HtmlList ($manualApps | ForEach-Object { & $fmt $_ $_.App }) '') -replace '(https?://[^\s<]+)', '<a href="$1" target="_blank">$1</a>') }
        Write-Log "  Apps to install: $($immyApps.Count) via ImmyBot, $($autoApps.Count) via Automate, $($manualApps.Count) manually"
    }
    $restoreItems = [ordered]@{
        'Taskbar pins' = 'TaskBar'; 'Quick Access pins' = 'f01b4d95cf55d32a.automaticDestinations-ms'
        'Theme / Explorer / desktop icons' = 'Settings'; 'Wallpaper' = 'Wallpaper.jpg'; 'Mapped drives' = 'Network.reg'
        'Edge bookmarks' = 'Edge'; 'Chrome bookmarks' = 'Chrome'; 'Firefox bookmarks' = 'Firefox'
        'Outlook signatures' = 'Signatures'; 'Office templates' = 'Templates'; 'Excel XLSTART' = 'XLSTART'
        'Office ribbon / QAT' = 'OfficeUI'; 'Teams backgrounds' = 'TeamsBackgrounds'; 'Bluebeam' = 'Bluebeam'
        'Autodesk' = 'Autodesk'; 'Sage 300' = 'Sage300'; 'VPN connections' = 'VPN'
    }
    $restoreRows = foreach ($k in $restoreItems.Keys) {
        $path   = "$out\$($restoreItems[$k])"
        $failed = $Missed.Contains($k) -or ($hiveFailed -and $restoreItems[$k] -in 'Settings', 'Network.reg')
        # Nothing got through: drop the empty folder so Konnect doesn't try to restore it
        if ($failed -and (Test-Path $path -PathType Container) -and -not (Get-ChildItem $path -Recurse -File -Force | Select-Object -First 1)) { Remove-Item $path -Recurse -Force }
        $there  = Test-Path $path
        [pscustomobject]@{ Item = $k; Status = if ($there -and $failed) { 'Partly collected' } elseif ($there) { 'Collected' } elseif ($failed) { 'FAILED' } else { 'Not found' } }
    }
    $counts = ($lists.Keys | ForEach-Object { "$_`: $($lists[$_].Count)" }) -join ' | '

    # Heads up: things a tech should act on, pulled from the lists above
    $heads = @()
    if ($hiveFailed) { $heads += "This user's registry could not be read, so the taskbar layout, theme, mapped drives, OneDrive and Outlook details are missing. Have the user sign in, then run Kollect again" }
    foreach ($k in $Missed.Keys) {
        $m = $Missed[$k]
        $heads += "$k`: $($m.Count) not collected ($(@($m | Select-Object -First 3) -join '; ')$(if ($m.Count -gt 3) { '; full list in Collect.log' })). If in use, close the app and run Kollect again; otherwise copy from the user's session before retiring this device"
    }
    if ($null -eq $appList) { $heads += 'The app install list could not be downloaded, so there are no app install to-dos. Compare the installed apps by hand' }
    foreach ($f in $lists['Known folders'] | Where-Object { $_.OneDrive -ne 'True' -and [int]$_.Files -gt 0 }) {
        $heads += "$($f.Folder): $($f.SizeMB) MB in $($f.Files) files is NOT in OneDrive ($($f.Path)); copy it separately"
    }
    if ($otherFolders) { $heads += "Other folders that may hold user data: $($otherFolders -join ', '). Check them before retiring this device" }
    $psts = @($lists['Outlook (PST files and accounts)'] | Where-Object { $_.Type -eq 'PST file' })
    if ($psts.Count) {
        $heads += "$($psts.Count) PST file(s) attached in Outlook: " + (($psts | ForEach-Object { "$($_.Value) ($($_.SizeMB) MB, $($_.Location))" }) -join '; ')
    }
    $pwm = @($lists['Browser extensions'] | Where-Object { $_.Name -match 'Bitwarden|LastPass|1Password|Dashlane|Keeper|NordPass|RoboForm|Proton Pass|Enpass|Zoho Vault|KeePass|Password Manager' } |
        ForEach-Object { "$($_.Name) ($($_.Browser))" } | Sort-Object -Unique)
    if ($pwm.Count) { $heads += "Password manager extension(s): $($pwm -join ', '). User will need to sign back in" }
    foreach ($line in @($pwSync)) { $heads += $line }
    $mons = @($lists['Monitors'])
    if (@($mons | Where-Object { 'LVDS (internal)', 'DisplayPort (internal)', 'Internal panel' -notcontains $_.Connection }).Count) {   # skip laptops with only their own screen
        $byConn = ($mons | Group-Object Connection | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
        $heads += "$($mons.Count) monitor(s): $byConn"
    }
    $defPrn = @($lists['Printers'] | Where-Object { $_.Default -eq 'True' -and $_.Type -eq 'Local' })
    foreach ($dp in $defPrn) {
        if ($dp.Host) { $heads += "Default printer '$($dp.Name)' is a direct-IP printer ($($dp.Host)); re-add it on the target machine" }
        else          { $heads += "Default printer '$($dp.Name)' is locally attached (port $($dp.Port)); the device and driver need moving" }
    }
    $userApps = @($lists['Installed apps'] | Where-Object { $_.Scope -eq 'User' -and $_.DisplayName -notmatch '^(Microsoft OneDrive|Photos)$' })   # these two always install per-user
    if ($userApps.Count) {
        $heads += "$($userApps.Count) app(s) installed only for this user (reinstall under their account): " + (($userApps | Select-Object -ExpandProperty DisplayName) -join ', ')
    }
    if ($heads) { $heads | Set-Content "$out\HeadsUp.txt" -Encoding UTF8 }   # travels in the zip for Konnect
    if (-not $heads) { $heads = @('Nothing flagged') }
    # Source machine and collection time (Konnect shows these in its report)
    [pscustomobject]@{ Computer = $ComputerName; User = $user; Sid = $sid; Collected = (Get-Date -Format 'yyyy-MM-dd HH:mm'); KollectVersion = $KitVersion } | Export-Csv "$out\Source.csv" -NoTypeInformation -Encoding UTF8
    $body  = "<h1>Kollect: $(ConvertTo-HtmlText $user)</h1>"
    $body += "<p class=""meta"">Kollect v$KitVersion | Computer: $(ConvertTo-HtmlText ([System.Net.Dns]::GetHostName())) | Collected: $(Get-Date -Format 'yyyy-MM-dd HH:mm')</p>"
    $body += '<h2>To do before retiring this device</h2>' + (ConvertTo-HtmlList $ToDoBeforeRetire 'warn')
    $body += '<h2>Heads up</h2>' + (ConvertTo-HtmlList $heads 'warn')
    $body += $appHtml
    $body += '<h2>At a glance</h2><p>' + (ConvertTo-HtmlText $counts) + '</p>'
    $body += '<h2>Collected for restore</h2>' + ((($restoreRows | ConvertTo-Html -Fragment) -join '') -replace '<td>Not found</td>', '<td class="notfound">Not found</td>' -replace '<tr>(<td>[^<]*</td><td>(FAILED|Partly collected)</td>)', '<tr class="missing">$1')
    $body += '<h2>Reference lists</h2>'
    foreach ($k in $lists.Keys) { $body += ConvertTo-HtmlSection $k @($lists[$k] | Select-Object * -ExcludeProperty InstallPath) }   # InstallPath stays in the CSV only
    New-HtmlPage "Kollect - $user" $body | Set-Content "$out\Kollect_$user.html" -Encoding UTF8

    # Manual to-do list (travels in the zip)
    @("Kollect to-do for $user on $([System.Net.Dns]::GetHostName()), before retiring this device:") +
        ($ToDoBeforeRetire | ForEach-Object { "  - $_" }) | Set-Content "$out\ToDo_BeforeRetire.txt" -Encoding UTF8

    # Zip for transfer (folder kept for review on this machine)
    $zip = "$OutRoot\$user.zip"
    $zipOk = $true
    try {
        if (Test-Path $zip) { Remove-Item $zip -Force -ErrorAction Stop }
        [System.IO.Compression.ZipFile]::CreateFromDirectory($out, $zip)
    } catch {
        $zipOk = $false; $zipError = $_.Exception.Message
        Remove-Item $zip -Force -ErrorAction SilentlyContinue   # a partial zip opens normally, so don't leave one behind
    }

    # Notes template for the tech (next to the zip, not inside it; never overwritten)
    $notesFile = "$OutRoot\Notes_$user.txt"
    if (-not (Test-Path $notesFile)) {
        @(
            "# Kollect notes for $user ($([System.Net.Dns]::GetHostName()), $(Get-Date -Format 'yyyy-MM-dd'))"
            '#'
            '# HOW TO USE'
            "#  1. Check Third Wall exceptions and AutoElevate rules ($ComputerName) for this user or device."
            '#  2. Write each one on its own line below this header. Anything else the next tech should'
            '#     know about this user''s setup can go here too.'
            '#  3. Copy this file to C:\ProgramData\Automation\Kollect on the target machine, next to the zip.'
            '#'
            '# Lines starting with # (like these) are instructions and are ignored.'
            '# Every other line shows up as a to-do item in the Konnect summary and report.'
            '#'
            '# Write entries plainly and professionally; the reports may be read outside the team.'
            '# Never include passwords, license keys or other secrets.'
            ''
        ) | Set-Content $notesFile
    }

    foreach ($k in $Missed.Keys) { Write-Log "  WARNING: $k`: $($Missed[$k].Count) not collected (see Heads up in the report)" }
    if ($zipOk) { Write-Log "  Done: $out and $zip" }
    else        { Write-Log "  ZIP FAILED ($zipError). Copy the folder $out to the target machine instead" }
    $issues = @(
        if ($hiveFailed)   { 'registry not read' }
        if ($Missed.Count) { "$($Missed.Count) item(s) with missing files" }
        if (-not $zipOk)   { 'no zip' }
    )
    if ($issues) { $Problems += "$user ($($issues -join ', '))" }
}

if ($Problems) { Write-Log "Collect complete, with problems: $($Problems -join '; '). Check the Heads up in the report before retiring this machine" }
else           { Write-Log 'Collect complete' }