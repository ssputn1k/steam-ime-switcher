$ErrorActionPreference='Stop'
$watcher=Join-Path (Split-Path -Parent $PSScriptRoot) 'steam-ime-switcher.ps1'
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($watcher,[ref]$tokens,[ref]$errors)
if($errors.Count){throw "Watcher parse failed: $($errors[0])"}
$wanted=@('Get-DefaultEnabled','Apply-LogLine','Get-EnabledRunningAppIds','Save-GameRulesFromGrid','Update-Transitions')
$functions=$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name},$true)
foreach($function in $functions){Invoke-Expression $function.Extent.Text}
function Write-WatcherLog([string]$Message) {}
function Update-TrayStatus {}
function Save-Rules {}
function Set-InputProfile([string]$Name){$script:Switches+=,$Name;return $true}
$targets=@{Microsoft=@{};Doubao=@{}}
$script:Rules=@{}
$script:ActiveByApp=@{}
$script:ValidationWarning=''
$script:LogWarning=''
$script:CatalogWarning=''
$script:Switches=@()
$script:StartProfile='Microsoft'
$script:ExitProfile='Doubao'
$image=(Get-Process -Id $PID).Path
$install=Split-Path -Parent $image
$script:CatalogById=@{
  '1172470'=[pscustomobject]@{InstallPath=$install}
  '381210'=[pscustomobject]@{InstallPath=$install}
  '431960'=[pscustomobject]@{InstallPath=$install}
}
$pidText=[string]$PID
$quoted='""{0}" -smoke' -f $image

# Default global targets: first enabled game start, last enabled game exit.
Apply-LogLine ("AppID 1172470 adding PID {0} as a tracked process {1}" -f $pidText,$quoted)
Apply-LogLine ("AppID 381210 adding PID {0} as a tracked process" -f $pidText)
if(@(Get-EnabledRunningAppIds).Count -ne 2){throw 'Two active game records were not detected.'}
$script:LastActiveState=$false
Update-Transitions
if($script:Switches.Count -ne 1 -or $script:Switches[0] -ne 'Microsoft'){throw 'Default start target was not used.'}
Apply-LogLine ("AppID 1172470 no longer tracking PID {0}, exit code 0" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 1){throw 'One game exiting switched away too early.'}
Apply-LogLine ("AppID 381210 no longer tracking PID {0}, exit code 0" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 2 -or $script:Switches[1] -ne 'Doubao'){throw 'Default last-game exit target was not used.'}

# Changing profiles while a game remains active does not switch immediately.
$script:ActiveByApp=@{}
$script:LastActiveState=$false
Apply-LogLine ("AppID 1172470 adding PID {0} as a tracked process {1}" -f $pidText,$quoted)
Update-Transitions
if($script:Switches.Count -ne 3 -or $script:Switches[2] -ne 'Microsoft'){throw 'Default start target was not used for the next cycle.'}
Save-GameRulesFromGrid @() 'Doubao' 'Microsoft'
if($script:Switches.Count -ne 3){throw 'Saving changed profiles switched the active game immediately.'}
Apply-LogLine ("AppID 1172470 no longer tracking PID {0}, exit code 0" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 4 -or $script:Switches[3] -ne 'Microsoft'){throw 'New exit target was not applied when the last game exited.'}

# Reversed targets with concurrent games: only the first start and last exit switch.
$script:StartProfile='Doubao'
$script:ExitProfile='Microsoft'
$script:ActiveByApp=@{}
$script:LastActiveState=$false
Apply-LogLine ("AppID 1172470 adding PID {0} as a tracked process {1}" -f $pidText,$quoted)
Apply-LogLine ("AppID 381210 adding PID {0} as a tracked process" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 5 -or $script:Switches[4] -ne 'Doubao'){throw 'Reversed start target was not used.'}
Apply-LogLine ("AppID 1172470 no longer tracking PID {0}, exit code 0" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 5){throw 'A concurrent game exit switched away too early.'}
Apply-LogLine ("AppID 381210 no longer tracking PID {0}, exit code 0" -f $pidText)
Update-Transitions
if($script:Switches.Count -ne 6 -or $script:Switches[5] -ne 'Microsoft'){throw 'Reversed last-game exit target was not used.'}

# Listener starts while a game is already running: apply the chosen start target.
$script:StartProfile='Doubao'
$script:ActiveByApp=@{}
Apply-LogLine ("AppID 381210 adding PID {0} as a tracked process" -f $pidText)
$script:LastActiveState=$null
Update-Transitions
if($script:Switches.Count -ne 7 -or $script:Switches[6] -ne 'Doubao'){throw 'Startup with a running game did not use the selected start target.'}

# Listener starts with no game: leave the current IME alone.
$script:ActiveByApp=@{}
$script:LastActiveState=$null
$before=$script:Switches.Count
Update-Transitions
if($script:Switches.Count -ne $before){throw 'Startup with no game changed the current IME.'}

# Wallpaper Engine remains excluded by default and follows the global targets when enabled.
$script:StartProfile='Microsoft'
$script:ExitProfile='Doubao'
$script:LastActiveState=$false
$script:ActiveByApp=@{}
Apply-LogLine ("AppID 431960 adding PID {0} as a tracked process {1}" -f $pidText,$quoted)
Update-Transitions
if($script:Switches.Count -ne $before){throw 'Wallpaper Engine should be off by default.'}
$script:Rules['431960']=$true
Update-Transitions
if($script:Switches.Count -ne ($before+1) -or $script:Switches[-1] -ne 'Microsoft'){throw 'Enabling Wallpaper Engine did not use the selected start target.'}
$script:Rules['431960']=$false
Update-Transitions
if($script:Switches.Count -ne ($before+2) -or $script:Switches[-1] -ne 'Doubao'){throw 'Disabling an active game did not use the selected exit target.'}
'Steam game transition profiles, persistence timing, concurrent games, startup state, and Wallpaper Engine smoke checks OK'