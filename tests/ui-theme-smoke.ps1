$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class SteamImeWindowDrag { [DllImport("user32.dll")] static extern bool ReleaseCapture(); [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd,int message,IntPtr wParam,IntPtr lParam); public static void Begin(IntPtr hWnd){ReleaseCapture();SendMessage(hWnd,0xA1,new IntPtr(2),IntPtr.Zero);} }' -Language CSharp
$watcher=Join-Path (Split-Path -Parent $PSScriptRoot) 'steam-ime-switcher.ps1'
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($watcher,[ref]$tokens,[ref]$errors)
if($errors.Count){throw "Watcher parse failed: $($errors[0])"}
$wanted=@('Get-DefaultEnabled','Load-Rules','Save-Rules','Save-GameRulesFromGrid','Set-GameRuleFilter','Show-GameRulesWindow')
$nodes=$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name},$true)
foreach($node in $nodes){$body=$node.Extent.Text;if($node.Name -eq 'Show-GameRulesWindow'){$body=$body.Replace('[void]$form.ShowDialog()','$form')};Invoke-Expression $body}

$targets=@{Microsoft=@{};Doubao=@{}}
$rulesPath='mock-rules.json'
$script:MockRulesJson='{"version":1,"overrides":{"1172470":false,"431960":true}}'
$script:MockSavedRulesJson=''
$script:SaveWriteCount=0
function Test-Path { param([string]$LiteralPath) return $true }
function Get-Content { param([string]$LiteralPath,[switch]$Raw) return $script:MockRulesJson }
function Set-Content { param([string]$LiteralPath,[string]$Encoding) process { $script:MockSavedRulesJson=[string]$_; $script:SaveWriteCount++ } }
function Write-WatcherLog([string]$Message) {}
function Update-Transitions {}
function Update-TrayStatus {}

# Version 1 rules keep their per-game overrides and use the historical profile defaults.
Load-Rules
if($script:StartProfile -ne 'Microsoft' -or $script:ExitProfile -ne 'Doubao'){throw 'Legacy settings did not receive Microsoft/Doubao defaults.'}
if(-not $script:Rules['1172470'] -eq $false -or -not $script:Rules['431960']){throw 'Legacy per-game overrides were not retained.'}
# New values and existing overrides round-trip through the settings writer/reader.
$script:StartProfile='Doubao'; $script:ExitProfile='Microsoft'
Save-Rules
$saved=ConvertFrom-Json $script:MockSavedRulesJson
if($saved.version -ne 2 -or $saved.startProfile -ne 'Doubao' -or $saved.exitProfile -ne 'Microsoft'){throw 'Global profiles were not written to settings.'}
if([bool]$saved.overrides.'1172470' -ne $false -or [bool]$saved.overrides.'431960' -ne $true){throw 'Saving profiles lost existing game overrides.'}
$script:MockRulesJson=$script:MockSavedRulesJson
Load-Rules
if($script:StartProfile -ne 'Doubao' -or $script:ExitProfile -ne 'Microsoft'){throw 'Saved global profiles did not round-trip.'}

$script:StartProfile='Microsoft'; $script:ExitProfile='Doubao'
$script:Games=@(
 [pscustomobject]@{AppId='1172470';Name='Apex Legends'},
 [pscustomobject]@{AppId='381210';Name='Dead by Daylight'},
 [pscustomobject]@{AppId='431960';Name='Wallpaper Engine'}
)
$script:Rules=@{}
$script:RuleWindow=$null
$script:SaveWriteCount=0
$form=Show-GameRulesWindow
if($form.StartPosition -ne [System.Windows.Forms.FormStartPosition]::Manual -or $form.Location.X -ne 870 -or $form.Location.Y -ne 271){throw 'The saved Steam Friends fallback position was not preserved.'}
$search=@($form.Controls|Where-Object {$_ -is [System.Windows.Forms.TextBox]})[0]
$list=@($form.Controls|Where-Object {$_ -is [System.Windows.Forms.FlowLayoutPanel]})[0]
$summary=@($form.Controls|Where-Object {$_ -is [System.Windows.Forms.Label] -and $_.Location.Y -eq 582})[0]
$startCombo=@($form.Controls|Where-Object {$_.Name -eq 'StartProfileCombo'})[0]
$exitCombo=@($form.Controls|Where-Object {$_.Name -eq 'ExitProfileCombo'})[0]
$saveButton=@($form.Controls|Where-Object {$_ -is [System.Windows.Forms.Button] -and $_.Text -eq '保存'})[0]
if(-not $startCombo -or -not $exitCombo){throw 'Both global input profile selectors are required.'}
if($startCombo.Items.Count -ne 2 -or $exitCombo.Items.Count -ne 2){throw 'Profile selectors must list Microsoft and Doubao.'}
if($startCombo.SelectedIndex -ne 0 -or $exitCombo.SelectedIndex -ne 1){throw 'The UI defaults must preserve Microsoft-start/Doubao-exit.'}
if($form.FormBorderStyle -ne [System.Windows.Forms.FormBorderStyle]::None){throw 'The native white title frame is still enabled.'}
if($form.ClientSize.Width -ne 300 -or $form.ClientSize.Height -ne 650){throw 'The portrait window must remain 300 x 650.'}
if($list.Controls.Count -ne 3 -or $summary.Text -notmatch '2 / 3'){throw 'Game rows or enabled count are incorrect.'}
if($list.Location.Y -lt 205 -or $list.Bottom -gt 546){throw 'The reduced game list does not fit the fixed layout.'}
$rows=@($list.Controls)
$wallpaperCheck=@($rows[2].Controls|Where-Object {$_ -is [System.Windows.Forms.CheckBox]})[0]
if($wallpaperCheck.Checked){throw 'Wallpaper Engine should be unchecked by default.'}
$firstCheck=@($rows[0].Controls|Where-Object {$_ -is [System.Windows.Forms.CheckBox]})[0]
$firstCheck.Checked=$false
if($summary.Text -notmatch '1 / 3'){throw 'Enabled count did not update after a checkbox change.'}
$search.Text='Apex'
$matching=@($form.Tag|Where-Object {$_.Matches})
if($matching.Count -ne 1 -or $matching[0].AppId -ne '1172470'){throw 'Search did not filter the game list.'}
$wallpaperCheck.Checked=$true

$form.StartPosition=[System.Windows.Forms.FormStartPosition]::Manual
$form.Location=[System.Drawing.Point]::new(-1800,-1800)
$form.Show()
[System.Windows.Forms.Application]::DoEvents()
if($form.ClientSize.Width -ne 300 -or $form.ClientSize.Height -ne 650){throw "Shown window changed size to $($form.ClientSize.Width) x $($form.ClientSize.Height)."}
if($list.Location.X -ne 0 -or $list.ClientSize.Width -ne 300){throw "Game list does not reach both window edges: x=$($list.Location.X), width=$($list.ClientSize.Width)."}
$cardWidths=@($form.Tag|ForEach-Object {$_.Panel.Width}|Select-Object -Unique)
if($cardWidths.Count -ne 1 -or $cardWidths[0] -ne 300){throw "Game cards do not fill the list width: $($cardWidths -join ', ')."}

$startCombo.SelectedIndex=1
$exitCombo.SelectedIndex=0
$saveButton.PerformClick()
[System.Windows.Forms.Application]::DoEvents()
if($script:StartProfile -ne 'Doubao' -or $script:ExitProfile -ne 'Microsoft'){throw 'Saving the UI did not apply the selected profiles.'}
$saved=ConvertFrom-Json $script:MockSavedRulesJson
if($saved.startProfile -ne 'Doubao' -or $saved.exitProfile -ne 'Microsoft'){throw 'The UI did not persist the selected profile pair.'}
if([bool]$saved.overrides.'1172470' -ne $false -or [bool]$saved.overrides.'431960' -ne $true){throw 'Saving the UI did not persist game checkboxes.'}

# Cancel a second set of edits and ensure it neither saves nor changes the active settings.
$form=Show-GameRulesWindow
$cancelStart=@($form.Controls|Where-Object {$_.Name -eq 'StartProfileCombo'})[0]
$cancelExit=@($form.Controls|Where-Object {$_.Name -eq 'ExitProfileCombo'})[0]
$cancelButton=@($form.Controls|Where-Object {$_ -is [System.Windows.Forms.Button] -and $_.Text -eq '取消'})[0]
$cancelStart.SelectedIndex=0; $cancelExit.SelectedIndex=1
$writesBeforeCancel=$script:SaveWriteCount
$form.StartPosition=[System.Windows.Forms.FormStartPosition]::Manual
$form.Location=[System.Drawing.Point]::new(-1800,-1800)
$form.Show()
[System.Windows.Forms.Application]::DoEvents()
$cancelButton.PerformClick()
[System.Windows.Forms.Application]::DoEvents()
if($script:SaveWriteCount -ne $writesBeforeCancel){throw 'Cancel wrote settings.'}
if($script:StartProfile -ne 'Doubao' -or $script:ExitProfile -ne 'Microsoft'){throw 'Cancel changed the active profiles.'}
$form.Dispose()
'Config compatibility, profile selectors, defaults, save/cancel, search, and Steam-style layout smoke checks OK'
