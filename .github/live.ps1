param(
    [Parameter(Mandatory)][string]$Script,
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Ps,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$TaskName = 'timer-resolution-utility-holder'
$KernelKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel'
$GlobalValue = 'GlobalTimerResolutionRequests'
$Script = (Resolve-Path -LiteralPath $Script).Path
$Ps = (Get-Command $Ps).Source
$app = Join-Path $Root 'app'
$appScript = Join-Path $app (Split-Path $Script -Leaf)
New-Item -ItemType Directory -Path $app -Force | Out-Null
Copy-Item -LiteralPath $Script -Destination $appScript -Force
$grid = Join-Path $Root 'grid.ps1'
$gridBody = @'
param([string]$Script, [string]$Pick, [Parameter(ValueFromRemainingArguments)][string[]]$Rest)
$pickIds = @($Pick -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
function Out-GridView {
    param([string]$Title, [switch]$PassThru)
    $rows = @($input)
    Write-Host "grid rows: $(($rows | ForEach-Object Id) -join ' ')"
    if ($pickIds -contains 'all') { $rows }
    else { $rows | Where-Object { $pickIds -contains $_.Id } }
}
$forward = @{}
$parameters = (Get-Command -Name $Script).Parameters
for ($i = 0; $i -lt $Rest.Count; $i++) {
    $name = $Rest[$i].TrimStart('-')
    if (-not $parameters[$name]) { throw "the script takes no -$name" }
    if ($parameters[$name].SwitchParameter) { $forward[$name] = $true }
    else { $i++; $forward[$name] = $Rest[$i] }
}
& $Script @forward
if ($LASTEXITCODE) { exit $LASTEXITCODE }
exit 0
'@
[IO.File]::WriteAllText($grid, $gridBody, [Text.UTF8Encoding]::new($false))
$problems = New-Object 'Collections.Generic.List[string]'
$notes = New-Object 'Collections.Generic.List[string]'
$label = 'start'

function Say([object[]]$Lines) { foreach ($l in $Lines) { Write-Host "$l" } }
function Add-Problem([string]$Text) { $problems.Add("$label - $Text"); Say "PROBLEM: $Text" }
function Add-Note([string]$Text) { $notes.Add("$label - $Text"); Say "NOTE: $Text" }
function Bcd([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $o = & bcdedit @Arguments 2>&1
    [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($o | ForEach-Object { "$_" }) -join [Environment]::NewLine) }
}
function Get-BcdLines {
    $r = Bcd @('/enum', 'all')
    if ($r.Code) { throw "bcdedit /enum all failed: $($r.Text)" }
    @($r.Text -split '\r?\n' | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Trim() })
}
function Get-BcdValue([string[]]$Lines, [string]$Name) {
    foreach ($l in $Lines) {
        if ($l -match ('^\s*{0}\s+(\S+)\s*$' -f [regex]::Escape($Name))) { return $Matches[1] }
    }
    $null
}
function Compare-Set([string[]]$Before, [string[]]$After) {
    $b = New-Object 'Collections.Generic.HashSet[string]'; foreach ($x in $Before) { [void]$b.Add($x) }
    $a = New-Object 'Collections.Generic.HashSet[string]'; foreach ($x in $After) { [void]$a.Add($x) }
    foreach ($x in $Before) { if (-not $a.Contains($x)) { "  - $x" } }
    foreach ($x in $After) { if (-not $b.Contains($x)) { "  + $x" } }
}
function Get-Global { (Get-ItemProperty -Path $KernelKey -Name $GlobalValue -ErrorAction SilentlyContinue).$GlobalValue }
function Get-HolderTask { Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
function Get-Holders {
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match '\s-Hold\b' })
}
function Wait-Holders([int]$Count, [int]$Seconds) {
    $t = 0
    while (@(Get-Holders).Count -ne $Count -and $t -lt $Seconds) { Start-Sleep -Seconds 5; $t += 5 }
    @(Get-Holders).Count
}
function Get-UndoFiles {
    @(Get-ChildItem -LiteralPath $app -Filter 'timer_undo_*.json' | Where-Object { $_.Name -notmatch '\.applied\.json$' })
}
function Invoke-Script([string[]]$Switches, [string]$Pick = 'none', [string]$Answer = '') {
    $ErrorActionPreference = 'Continue'
    Say "> timer-resolution-utility.ps1 $($Switches -join ' ') pick=[$Pick]"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $grid, '-Script', $appScript, '-Pick', $Pick) + $Switches
    $out = if ($Answer) { $Answer | & $Ps @all 2>&1 } else { & $Ps @all 2>&1 }
    $lines = @($out | ForEach-Object { ("$_" -replace '\x1b\[[0-9;]*m', '') })
    Say (@($lines | ForEach-Object { "  $_" }))
    if ($LASTEXITCODE) { Add-Problem "exit $LASTEXITCODE" }
    if ($errors = @($lines | Where-Object { $_ -match '^ERROR: ' })) { Add-Problem "the script reported: $($errors -join ' | ')" }
    $lines
}
function Test-Output([string[]]$Lines, [string]$Pattern, [string]$What) {
    if (-not @($Lines | Where-Object { $_ -match $Pattern }).Count) { Add-Problem "no line saying $What" }
}
function Test-UndoCount([int]$Count) {
    $n = (Get-UndoFiles).Count
    if ($n -ne $Count) { Add-Problem "$n undo file(s) after the run, expected $Count" }
}
function Test-BcdSame([string[]]$Before, [string]$What) {
    $d = @(Compare-Set $Before @(Get-BcdLines))
    if ($d.Count) { Add-Problem "$What left BCD changes:"; Say $d }
}
function Test-BcdValue([string]$Name, [string]$Expected) {
    $v = Get-BcdValue @(Get-BcdLines) $Name
    $good = if ($Expected -eq 'Yes') { $v -match '^(yes|\u0434\u0430|oui|ja|s[i\u00ed]|sim|tak|evet)$' } else { "$v" -ceq $Expected }
    if (-not $good) { Add-Problem "$Name reads '$v', expected '$Expected'" }
}
function Test-Holders([int]$Count, [int]$Seconds, [string]$What) {
    $n = Wait-Holders $Count $Seconds
    if ($n -ne $Count) { Add-Problem "$n holder process(es) $Seconds s after $What, expected $Count" }
}

$nt = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Say "$($nt.ProductName) $($nt.DisplayVersion), build $($nt.CurrentBuild).$($nt.UBR), $($cpu.Name.Trim()), $env:PROCESSOR_ARCHITECTURE"
Say "PowerShell $($PSVersionTable.PSVersion) runs the check and the script"
Say "Elevated: $elevated"
if (-not $elevated) { Say 'PROBLEM: not elevated, the script would ask for UAC here.'; exit 1 }
$levels = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Server\ServerLevels' -ErrorAction SilentlyContinue
Say "Server-Gui-Shell: $(if ($levels) { $levels.'Server-Gui-Shell' } else { 'not a server (no ServerLevels key)' })"
Say ((Bcd @('/enum', 'all')).Text)
Say "Holder task before: $(if (Get-HolderTask) { 'installed' } else { 'not installed' }); $GlobalValue before: $(if ($null -ne (Get-Global)) { Get-Global } else { 'absent' })"
if ($CheckOnly) { exit 0 }

$bcdPristine = @(Get-BcdLines)
$clock0 = Get-BcdValue $bcdPristine 'useplatformclock'
if ($null -ne $clock0) { Add-Note "useplatformclock was '$clock0' before this check ran; the check puts that back at the end" }
$label = 'the check forces the HPET clock so the grid offers the row that removes it'
$forced = Bcd @('/set', 'useplatformclock', 'yes')
if ($forced.Code) { Add-Problem "bcdedit /set useplatformclock yes failed: $($forced.Text)" }
$bcd0 = @(Get-BcdLines)
$global0 = Get-Global

$label = '-Status on the untouched system'
$out = @(Invoke-Script @('-Status'))
Test-Output $out 'Timer resolution\s+:' 'the timer resolution'
Test-Output $out 'Dynamic tick\s+:' 'the dynamic tick state'
Test-Output $out 'Holder task\s+: not installed' 'that the holder task is not installed'
Test-UndoCount 0
Test-BcdSame $bcd0 '-Status'

$label = '-Measure, which needs no administrator'
$out = @(Invoke-Script @('-Measure', '-Samples', '5'))
Test-Output $out 'Sleep\(1\) after requesting the FINEST resolution' 'the second Sleep(1) run'
Test-UndoCount 0
Test-BcdSame $bcd0 '-Measure'

$label = 'apply every row of the grid'
$out = @(Invoke-Script @() 'all')
$rowIds = @(foreach ($l in $out) { if ($l -match '^grid rows: (.*)$') { $Matches[1] -split '\s+' } })
Say "rows: $($rowIds -join ' ')"
$ok = @($out | Where-Object { $_ -match '^\s*\[OK \]' }).Count
if ($err = @($out | Where-Object { $_ -match '^\s*\[ERR\]' })) { Add-Problem "$($err.Count) row(s) failed: $($err -join ' | ')" }
$expectedOk = @($rowIds | Where-Object { $_ -ne 'global-reg' -or $global0 -ne 1 }).Count
if ($ok -ne $expectedOk) { Add-Problem "$ok of $expectedOk rows report [OK ] ($($rowIds.Count) rows offered)" }
Test-UndoCount 1
if (-not @(Get-ChildItem -LiteralPath $app -Filter 'bcd_backup_*').Count) { Add-Problem 'no bcd_backup_ file next to the undo file' }
Say 'BCD changes of the run:'
Say @(Compare-Set $bcd0 @(Get-BcdLines))
if ($rowIds -contains 'dynamic-tick') { Test-BcdValue 'disabledynamictick' 'Yes' }
if ($rowIds -contains 'platform-tick') { Test-BcdValue 'useplatformtick' 'Yes' }
if ($rowIds -contains 'remove-platform-clock') { Test-BcdValue 'useplatformclock' '' }
else { Add-Problem 'the grid offered no row that removes useplatformclock although the value is set' }
if ($rowIds -contains 'global-reg') {
    if ((Get-Global) -ne 1) { Add-Problem "$GlobalValue reads '$(Get-Global)' after the run" }
} else { Add-Note 'the grid had no Windows 11 row (build below 22000)' }
if ($rowIds -contains 'holder-task') {
    Test-Holders 1 30 'the apply'
    $t = Get-HolderTask
    if (-not $t) { Add-Problem 'the holder task is not registered after the apply' }
    elseif ($t.State -ne 'Running') { Add-Problem "the holder task reads $($t.State) after Start-ScheduledTask" }
    $hold = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match '\s-Hold\b' } | Select-Object -First 1
    if ($hold) { Say "holder: $($hold.CommandLine)" }
}

$bcd1 = @(Get-BcdLines)
$global1 = Get-Global

$label = 'apply every row again over the tweaked system'
$out = @(Invoke-Script @() 'all')
$ok = @($out | Where-Object { $_ -match '^\s*\[OK \]' }).Count
if ($ok -ne 1) { Add-Problem "$ok row(s) report [OK ] where every row but the holder is already in place, expected 1" }
if (-not @($out | Where-Object { $_ -match '^\s*\[OK \] Hold finest timer resolution' }).Count) { Add-Problem 'the holder row did not report [OK ] on the second apply' }
Test-UndoCount 2
$newest = Get-UndoFiles | Sort-Object Name | Select-Object -Last 1
$entries = Get-Content -LiteralPath $newest.FullName -Raw | ConvertFrom-Json
if ($entries.Count -ne 1 -or $entries[0].Kind -ne 'task' -or -not $entries[0].Xml) {
    Add-Problem "the undo file of the second apply holds $($entries.Count) record(s) instead of the holder alone with its definition: $(@($entries | ForEach-Object { "$($_.Kind) $($_.Name)$($_.Value) previous=[$($_.Previous)] xml=[$([bool]$_.Xml)]" }) -join '; ')"
}
Say "undo file of the second apply: $((Get-Content -LiteralPath $newest.FullName -Raw) -replace '"Xml":\s*"[^"]*"', '"Xml": "<...>"' -replace '\s+', ' ')"
Test-BcdSame $bcd1 'the second apply'
if ((Get-Global) -ne $global1) { Add-Problem "$GlobalValue reads '$(Get-Global)' after the second apply, was '$global1'" }

$label = 'a repeat without the holder'
$picks = @($rowIds | Where-Object { $_ -ne 'holder-task' })
if ($picks.Count) {
    $out = @(Invoke-Script @() ($picks -join ','))
    Test-Output $out 'already in place - no changes made, no undo file written' 'that everything is already in place and no undo file was written'
    Test-UndoCount 2
}

$label = 'reinstall the holder over a running one'
$out = @(Invoke-Script @() 'holder-task')
Test-Output $out '\[OK \] Hold finest timer resolution' 'that the holder row was applied'
Test-UndoCount 3
Test-Holders 1 60 'the reinstall'
if (-not (Get-HolderTask)) { Add-Problem 'the holder task is not registered after the reinstall' }

$label = '-Status with every tweak applied'
$out = @(Invoke-Script @('-Status'))
if ($rowIds -contains 'dynamic-tick') { Test-Output $out 'Dynamic tick\s+: DISABLED' 'that the dynamic tick is disabled' }
if ($rowIds -contains 'platform-tick') { Test-Output $out 'Platform tick\s+: FORCED' 'that the platform tick is forced' }
if ($rowIds -contains 'global-reg') { Test-Output $out 'Global timer res\s+: system-wide' 'that the requests are system-wide' }
Test-Output $out 'Holder task\s+: installed' 'that the holder task is installed'
Test-Output $out 'Forced HPET clock\s+: not forced' 'that the forced HPET clock is gone'
Test-UndoCount 3

$label = '-Undo of the newest file, which holds the holder as it was before the reinstall'
$out = @(Invoke-Script @('-Undo'))
Test-Output $out '\[task\] timer-resolution-utility-holder restored to previous definition and started' 'that the previous task definition was restored and started'
Test-UndoCount 2
if (-not (Get-HolderTask)) { Add-Problem 'the holder task is not registered after the first -Undo' }
Test-Holders 1 30 'the first undo'

$label = '-Undo of the second apply, which holds the holder as it was after the first apply'
$out = @(Invoke-Script @('-Undo'))
Test-Output $out '\[task\] timer-resolution-utility-holder restored to previous definition and started' 'that the previous task definition was restored and started'
if ($errors = @($out | Where-Object { $_ -match '\[bcd \]|\[reg \]' })) { Add-Problem "the undo of a holder-only file touched other state: $($errors -join ' | ')" }
Test-UndoCount 1
if (-not (Get-HolderTask)) { Add-Problem 'the holder task is not registered after the second -Undo' }
Test-Holders 1 30 'the second undo'

$label = '-Undo of the oldest file, which holds the original state'
$out = @(Invoke-Script @('-Undo'))
if ($rowIds -contains 'dynamic-tick') { Test-Output $out '\[bcd \] disabledynamictick' 'the disabledynamictick restore' }
if ($rowIds -contains 'global-reg' -and $global0 -ne 1) { Test-Output $out "\[reg \] $GlobalValue" 'the registry restore' }
if ($rowIds -contains 'holder-task') { Test-Output $out '\[task\] timer-resolution-utility-holder removed' 'that the task was removed' }
Test-Output $out '\[bcd \] useplatformclock -> yes' 'that the undo brought the forced HPET clock back'
Test-UndoCount 0
if (Get-HolderTask) { Add-Problem 'the holder task is still registered after the last -Undo' }
Test-Holders 0 60 'the last undo'
Test-BcdSame $bcd0 'the undo'
if ("$(Get-Global)" -ne "$global0") { Add-Problem "$GlobalValue reads '$(Get-Global)' after the undo, was '$global0'" }

$label = '-Undo with nothing left'
$out = @(Invoke-Script @('-Undo'))
Test-Output $out 'No timer_undo_\*\.json found' 'that there is nothing to undo'
Test-BcdSame $bcd0 '-Undo with nothing to undo'

$label = '-Reset on the untouched system'
$out = @(Invoke-Script @('-Reset') 'none' 'y')
Test-Output $out '\[bcd \] useplatformclock -> removed' 'that the reset removed the forced HPET clock'
if ($null -eq $global0) {
    if (@($out | Where-Object { $_ -match '\[reg \]' }).Count) { Add-Problem '-Reset touched the registry although the value was absent' }
} else {
    Add-Note "$GlobalValue was $global0 before this check ran, so -Reset clears it as well"
    Test-Output $out "\[reg \] $GlobalValue -> removed" 'that the reset removed the value the image ships with'
    if ($null -ne (Get-Global)) { Add-Problem "$GlobalValue still reads '$(Get-Global)' after the reset" }
}
Test-UndoCount 1
Test-BcdValue 'useplatformclock' ''
$out = @(Invoke-Script @('-Undo'))
Test-Output $out '\[bcd \] useplatformclock -> yes' 'that the undo brought the forced HPET clock back'
if ($null -ne $global0) { Test-Output $out "\[reg \] $GlobalValue -> $global0" 'that the undo brought the shipped value back' }
Test-UndoCount 0
if ($null -ne $global0 -and (Get-Global) -ne $global0) { Add-Problem "$GlobalValue reads '$(Get-Global)' after the undo, was '$global0'" }
Test-BcdSame $bcd0 'the reset on the untouched system'

$label = '-Reset over one tweak, then -Undo of the reset'
$out = @(Invoke-Script @() 'dynamic-tick')
Test-Output $out '\[OK \] Disable dynamic tick' 'that the dynamic tick was disabled'
Test-UndoCount 1
Test-BcdValue 'disabledynamictick' 'Yes'
$out = @(Invoke-Script @('-Reset') 'none' 'y')
Test-Output $out '\[bcd \] disabledynamictick -> removed' 'that the reset removed the value'
Test-Output $out '\[bcd \] useplatformclock -> removed' 'that the reset removed the forced HPET clock too'
Test-Output $out 'Undo file saved' 'that the reset saved a snapshot first'
Test-UndoCount 2
Test-BcdValue 'disabledynamictick' ''
$out = @(Invoke-Script @('-Undo'))
Test-Output $out '\[bcd \] disabledynamictick -> yes' 'that the undo brought the tweak back'
Test-Output $out '\[bcd \] useplatformclock -> yes' 'that the undo brought the forced HPET clock back'
Test-UndoCount 1
Test-BcdValue 'disabledynamictick' 'Yes'
$out = @(Invoke-Script @('-Undo'))
Test-Output $out '\[bcd \] disabledynamictick -> removed' 'that the undo of the original file removed the value'
Test-UndoCount 0
Test-BcdSame $bcd0 'the reset cycle'

$label = 'the check puts the BCD store back as it found it'
if ($null -eq $clock0) {
    $restored = Bcd @('/deletevalue', 'useplatformclock')
    if ($restored.Code) { Add-Problem "bcdedit /deletevalue useplatformclock failed: $($restored.Text)" }
} elseif ($clock0 -match '^(yes|\u0434\u0430|oui|ja|s[i\u00ed]|sim|tak|evet|no|\u043d\u0435\u0442|non|nein|n[a\u00e3]o|nie|hay[\u0131i]r)$') {
    $token = if ($clock0 -match '^(yes|\u0434\u0430|oui|ja|s[i\u00ed]|sim|tak|evet)$') { 'yes' } else { 'no' }
    $restored = Bcd @('/set', 'useplatformclock', $token)
    if ($restored.Code) { Add-Problem "bcdedit /set useplatformclock $token failed: $($restored.Text)" }
} else {
    Add-Note "useplatformclock was '$clock0' before this check ran, which bcdedit /set takes no token for, so the check leaves it removed"
}
Test-BcdSame $bcdPristine 'the whole check'

Say (@('', "Notes: $($notes.Count)") + $notes + "Problems: $($problems.Count)" + $problems)
exit [int]($problems.Count -gt 0)
