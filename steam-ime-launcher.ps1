$ErrorActionPreference = 'Stop'
$watcherPath = Join-Path $PSScriptRoot 'steam-ime-switcher.ps1'
$watcherPattern = [regex]::Escape($watcherPath)
$existing = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -match ('-File\s+"?' + $watcherPattern) } |
    Select-Object -First 1

if (-not $existing) {
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -ArgumentList @('-NoProfile','-NonInteractive','-STA','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File',"`"$watcherPath`"") `
        -WindowStyle Hidden
} else {
    # If the watcher is already running with its tray icon hidden, asking the
    # launcher to run again restores the icon without starting a second watcher.
    try {
        $restoreIconEvent = [System.Threading.EventWaitHandle]::OpenExisting('Local\SteamImeSwitcherShowIcon')
        try { [void]$restoreIconEvent.Set() } finally { $restoreIconEvent.Dispose() }
    } catch {}
}
