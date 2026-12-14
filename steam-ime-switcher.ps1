# Steam per-game input switcher. Runs as a single per-user tray process.
$ErrorActionPreference = 'Stop'
$programFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
$steamCandidates = @(
    $env:STEAM_PATH,
    (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath,
    (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath,
    (Get-ItemProperty 'HKLM:\SOFTWARE\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath,
    (Join-Path $programFilesX86 'Steam')
) | Where-Object { $_ }
$steamRoot = $null
foreach ($candidate in $steamCandidates) {
    $candidatePath = [string]$candidate
    if (Test-Path -LiteralPath (Join-Path $candidatePath 'steam.exe')) {
        $steamRoot = [IO.Path]::GetFullPath($candidatePath)
        break
    }
}
if (-not $steamRoot) { throw 'Steam was not found. Set STEAM_PATH to its installation folder.' }
$logPath = Join-Path $PSScriptRoot 'steam-ime-switcher.log'
$rulesPath = Join-Path $PSScriptRoot 'steam-ime-game-rules.json'
New-Item -ItemType Directory -Path (Split-Path $logPath -Parent) -Force | Out-Null

function Write-WatcherLog([string]$Message) {
    Add-Content -LiteralPath $logPath -Value "$(Get-Date -Format s) $Message"
}

# Prevent duplicate watchers even if the launcher is invoked manually.
$script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Local\SteamImeGameSwitcher')
if (-not $script:InstanceMutex.WaitOne(0)) { exit 0 }
Write-WatcherLog 'Game watcher starting.'

# TSF IDs verified on this Windows profile. Keep the tested activation path.
$targets = @{
    Microsoft = @{ LangId = [UInt16]0x0804; Clsid = [Guid]'{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}'; Profile = [Guid]'{FA550B04-5AD7-411F-A5AC-CA038EC515D7}' }
    Doubao    = @{ LangId = [UInt16]0x0804; Clsid = [Guid]'{9D2B2E2B-3C93-4D2F-9D35-6EEB85F0D2B0}'; Profile = [Guid]'{2B4D4B3A-4D4F-4C0A-8E66-7F771A2B9C10}' }
}

$source = @'
using System;
using System.Runtime.InteropServices;
[ComImport, Guid("71C6E74C-0F28-11D8-A82A-00065B84435C"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ITfInputProcessorProfileMgr {
    [PreserveSig] int ActivateProfile(uint profileType, ushort langId, ref Guid clsid, ref Guid profile, IntPtr hkl, uint flags);
}
public static class SteamImeTsf {
    [DllImport("ole32.dll", ExactSpelling=true)] static extern int CoCreateInstance(ref Guid clsid, IntPtr outer, uint context, ref Guid iid, out ITfInputProcessorProfileMgr obj);
    [DllImport("ole32.dll", ExactSpelling=true)] static extern int CoInitializeEx(IntPtr reserved, uint coinit);
    [DllImport("ole32.dll", ExactSpelling=true)] static extern void CoUninitialize();
    public static int Activate(string clsidText, string profileText, ushort langId) {
        int init = CoInitializeEx(IntPtr.Zero, 0x2); bool uninit = init == 0 || init == 1;
        try {
            Guid coclass = new Guid("33C53A50-F456-4884-B049-85FD643ECFed");
            Guid iid = new Guid("71C6E74C-0F28-11D8-A82A-00065B84435C");
            ITfInputProcessorProfileMgr mgr;
            Marshal.ThrowExceptionForHR(CoCreateInstance(ref coclass, IntPtr.Zero, 1, ref iid, out mgr));
            Guid clsid = new Guid(clsidText); Guid profile = new Guid(profileText);
            return mgr.ActivateProfile(1, langId, ref clsid, ref profile, IntPtr.Zero, 0x20000000);
        } finally { if (uninit) CoUninitialize(); }
    }
}
'@
Add-Type -TypeDefinition $source -Language CSharp

$appInfoSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
public static class SteamImeAppInfo {
    static string ReadCString(BinaryReader reader, long end) {
        var bytes = new List<byte>();
        while (reader.BaseStream.Position < end) { byte value = reader.ReadByte(); if (value == 0) break; bytes.Add(value); }
        return Encoding.UTF8.GetString(bytes.ToArray());
    }
    static void Skip(BinaryReader reader, long end, long count) {
        long next = reader.BaseStream.Position + count;
        if (count < 0 || next > end) throw new InvalidDataException("AppInfo field exceeds record.");
        reader.BaseStream.Position = next;
    }
    static void ReadObject(BinaryReader reader, long end, string[] table, string parent, ref string appType, ref bool found, int depth) {
        if (depth > 64) throw new InvalidDataException("AppInfo nesting is too deep.");
        while (reader.BaseStream.Position < end) {
            byte valueType = reader.ReadByte();
            if (valueType == 8) return;
            string key;
            if (table != null) {
                uint index = reader.ReadUInt32();
                if (index >= table.Length) throw new InvalidDataException("Invalid AppInfo string index.");
                key = table[index];
            } else key = ReadCString(reader, end);
            string path = parent.Length == 0 ? key : parent + "/" + key;
            switch (valueType) {
                case 0: ReadObject(reader, end, table, path, ref appType, ref found, depth + 1); break;
                case 1: {
                    string text = ReadCString(reader, end);
                    if (parent.Equals("appinfo/common", StringComparison.OrdinalIgnoreCase) && key.Equals("type", StringComparison.OrdinalIgnoreCase)) { appType = text; found = true; }
                    break;
                }
                case 2: {
                    uint number = reader.ReadUInt32();
                    if (parent.Equals("appinfo/common", StringComparison.OrdinalIgnoreCase) && key.Equals("type", StringComparison.OrdinalIgnoreCase)) { appType = number.ToString(); found = true; }
                    break;
                }
                case 3: case 4: case 6: Skip(reader, end, 4); break;
                case 5: { int chars = reader.ReadInt32(); if (chars < 0) throw new InvalidDataException("Invalid AppInfo wide string."); Skip(reader, end, (long)chars * 2); break; }
                case 7: case 10: Skip(reader, end, 8); break;
                case 9: { uint length = reader.ReadUInt32(); Skip(reader, end, length); break; }
                default: throw new InvalidDataException("Unsupported AppInfo node type " + valueType + ".");
            }
        }
    }
    public static Dictionary<uint, string> ReadTypes(string path) {
        byte[] data = File.ReadAllBytes(path);
        var result = new Dictionary<uint, string>();
        using (var stream = new MemoryStream(data, false)) using (var reader = new BinaryReader(stream)) {
            if (data.Length < 8) throw new InvalidDataException("AppInfo file is too short.");
            uint magic = reader.ReadUInt32(); int version = (int)(magic & 255);
            if ((magic & 0xffffff00) != 0x07564400 || version < 39 || version > 41) throw new InvalidDataException("Unsupported AppInfo version.");
            reader.ReadUInt32(); string[] table = null;
            if (version == 41) {
                long tableOffset = reader.ReadInt64();
                if (tableOffset < 16 || tableOffset >= data.Length) throw new InvalidDataException("Invalid AppInfo string table.");
                long resume = stream.Position; stream.Position = tableOffset;
                uint count = reader.ReadUInt32(); if (count > 1000000) throw new InvalidDataException("AppInfo string table is too large.");
                table = new string[count];
                for (uint i = 0; i < count; i++) table[i] = ReadCString(reader, data.Length);
                stream.Position = resume;
            }
            int headerLength = version >= 40 ? 60 : 40;
            while (stream.Position + 8 <= data.Length) {
                long recordStart = stream.Position; uint appId = reader.ReadUInt32(); if (appId == 0) break;
                uint size = reader.ReadUInt32(); long recordEnd = recordStart + 8L + size;
                if (size < headerLength || recordEnd > data.Length) throw new InvalidDataException("Invalid AppInfo record length.");
                stream.Position = recordStart + 8 + headerLength;
                string appType = ""; bool found = false;
                ReadObject(reader, recordEnd, table, "", ref appType, ref found, 0);
                if (found) result[appId] = appType;
                stream.Position = recordEnd;
            }
        }
        return result;
    }
}
'@
Add-Type -TypeDefinition $appInfoSource -Language CSharp

$windowDragSource = @'
using System;
using System.Runtime.InteropServices;
public static class SteamImeWindowDrag {
    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int message, IntPtr wParam, IntPtr lParam);
    public static void Begin(IntPtr hWnd) { ReleaseCapture(); SendMessage(hWnd, 0xA1, new IntPtr(2), IntPtr.Zero); }
}
'@
Add-Type -TypeDefinition $windowDragSource -Language CSharp

function Set-InputProfile([string]$Name) {
    $profile = $targets[$Name]
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $hr = [SteamImeTsf]::Activate($profile.Clsid.ToString(), $profile.Profile.ToString(), $profile.LangId)
            $hrHex = [BitConverter]::ToUInt32([BitConverter]::GetBytes([Int32]$hr), 0)
            Write-WatcherLog ("TSF activation {0}: HRESULT 0x{1:X8}." -f $Name, $hrHex)
            if ($hr -ge 0) { return $true }
        } catch { Write-WatcherLog ("TSF activation {0} failed: {1}" -f $Name, $_.Exception.Message) }
        Start-Sleep -Milliseconds 700
    }
    return $false
}

$script:Rules = @{}
$script:Games = @()
$script:CatalogById = @{}
$script:AppTypes = @{}
$script:AppInfoPath = Join-Path $steamRoot 'appcache\appinfo.vdf'
$script:AppInfoStamp = ''
$script:ActiveByApp = @{}
$script:SteamLog = Join-Path $steamRoot 'logs\gameprocess_log.txt'
$script:LogStamp = ''
$script:LastCatalogCheck = [DateTime]::MinValue
$script:LastActiveState = $null
$script:LogWarning = ''
$script:CatalogWarning = ''
$script:ValidationWarning = ''
$script:Notify = $null
$script:ShowIconEvent = $null
$script:StatusItem = $null
$script:RuleWindow = $null

function Get-DefaultEnabled([string]$AppId) { return ($AppId -ne '431960') }

function Load-Rules {
    $script:Rules = @{}
    $script:StartProfile = 'Microsoft'
    $script:ExitProfile = 'Doubao'
    if (-not (Test-Path -LiteralPath $rulesPath)) { return }
    try {
        $saved = Get-Content -LiteralPath $rulesPath -Raw | ConvertFrom-Json
        $startProfile = [string]$saved.startProfile
        $exitProfile = [string]$saved.exitProfile
        if ($startProfile -and $targets.ContainsKey($startProfile)) { $script:StartProfile = $startProfile }
        if ($exitProfile -and $targets.ContainsKey($exitProfile)) { $script:ExitProfile = $exitProfile }
        if ($saved.overrides) {
            foreach ($property in $saved.overrides.PSObject.Properties) {
                $script:Rules[[string]$property.Name] = [bool]$property.Value
            }
        }
    } catch { Write-WatcherLog ("Rules file could not be read: {0}" -f $_.Exception.Message) }
}

function Save-Rules {
    $saved = [ordered]@{
        version = 2
        startProfile = $script:StartProfile
        exitProfile = $script:ExitProfile
        overrides = [ordered]@{}
    }
    foreach ($appId in ($script:Rules.Keys | Sort-Object)) { $saved.overrides[$appId] = [bool]$script:Rules[$appId] }
    $saved | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $rulesPath -Encoding UTF8
}

function Get-LibraryPaths {
    $paths = New-Object 'System.Collections.Generic.List[string]'
    [void]$paths.Add($steamRoot)
    $vdf = Join-Path $steamRoot 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $text = Get-Content -LiteralPath $vdf -Raw
        foreach ($match in [regex]::Matches($text, '"path"\s+"((?:\\.|[^"])*)"')) {
            $path = $match.Groups[1].Value.Replace('\\','\')
            if ($path -and -not $paths.Contains($path)) { [void]$paths.Add($path) }
        }
    }
    return $paths
}

function Refresh-AppTypes {
    if (-not (Test-Path -LiteralPath $script:AppInfoPath)) { throw 'Steam AppInfo cache is missing.' }
    $item = Get-Item -LiteralPath $script:AppInfoPath
    $stamp = '{0}:{1}' -f $item.Length, $item.LastWriteTimeUtc.Ticks
    if ($stamp -eq $script:AppInfoStamp -and $script:AppTypes.Count -gt 0) { return }
    $parsed = [SteamImeAppInfo]::ReadTypes($script:AppInfoPath)
    $script:AppTypes = @{}
    foreach ($entry in $parsed.GetEnumerator()) { $script:AppTypes[[string]$entry.Key] = [string]$entry.Value }
    $script:AppInfoStamp = $stamp
}

function Refresh-GameCatalog {
    try { Refresh-AppTypes; $script:CatalogWarning = '' }
    catch {
        $script:CatalogWarning = 'Steam 应用类型缓存读取失败'
        $script:LastCatalogCheck = Get-Date
        Write-WatcherLog ("AppInfo cache could not be read: {0}" -f $_.Exception.Message)
        Update-TrayStatus
        return
    }
    $catalog = @{}
    $unknownTypes = 0
    foreach ($library in (Get-LibraryPaths)) {
        $appsPath = Join-Path $library 'steamapps'
        if (-not (Test-Path -LiteralPath $appsPath)) { continue }
        foreach ($manifest in (Get-ChildItem -LiteralPath $appsPath -Filter 'appmanifest_*.acf' -ErrorAction SilentlyContinue)) {
            try {
                $text = Get-Content -LiteralPath $manifest.FullName -Raw
                $appId = ([regex]::Match($text, '"appid"\s+"(\d+)"')).Groups[1].Value
                $name = ([regex]::Match($text, '"name"\s+"([^"]+)"')).Groups[1].Value
                $installDir = ([regex]::Match($text, '"installdir"\s+"([^"]+)"')).Groups[1].Value
                if (-not $appId -or -not $name -or -not $installDir) { continue }
                if (-not $script:AppTypes.ContainsKey($appId)) { $unknownTypes++; continue }
                $appType = $script:AppTypes[$appId]
                # Wallpaper Engine is an Application in Steam metadata, but remains
                # visible so the user can opt in. Other non-game app types are omitted.
                if ($appId -ne '431960' -and $appType -ne 'Game') { continue }
                $catalog[$appId] = [pscustomobject]@{ AppId=$appId; Name=$name; InstallPath=(Join-Path (Join-Path $appsPath 'common') $installDir) }
            } catch { Write-WatcherLog ("Could not read manifest {0}: {1}" -f $manifest.Name, $_.Exception.Message) }
        }
    }
    $script:Games = @($catalog.Values | Sort-Object Name, AppId)
    $script:CatalogById = @{}
    foreach ($game in $script:Games) { $script:CatalogById[$game.AppId] = $game }
    if ($unknownTypes -gt 0) { $script:CatalogWarning = ("{0} 款已安装应用尚无类型资料" -f $unknownTypes) }
    $script:LastCatalogCheck = Get-Date
    Write-WatcherLog ("Game catalog refreshed: {0} installed apps." -f $script:Games.Count)
    Update-TrayStatus
}

function Apply-LogLine([string]$Line) {
    $add = [regex]::Match($Line, 'AppID\s+(\d+)\s+adding PID\s+(\d+)\s+as a tracked process')
    if (-not $add.Success) { $add = [regex]::Match($Line, 'Game process added\s*:\s*AppID\s+(\d+).*?ProcID\s+(\d+)') }
    if ($add.Success) {
        $appId = $add.Groups[1].Value; $pidText = $add.Groups[2].Value
        if (-not $script:ActiveByApp.ContainsKey($appId)) { $script:ActiveByApp[$appId] = @{} }
        $pathMatch = [regex]::Match($Line, '(?<path>[A-Za-z]:\\[^\"]+?\.exe)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $processPath = if ($pathMatch.Success) { $pathMatch.Groups['path'].Value } else { '' }
        $script:ActiveByApp[$appId][$pidText] = $processPath
        return
    }
    $remove = [regex]::Match($Line, 'AppID\s+(\d+)\s+no longer tracking PID\s+(\d+)')
    if (-not $remove.Success) { $remove = [regex]::Match($Line, 'Game process removed\s*:\s*AppID\s+(\d+).*?ProcID\s+(\d+)') }
    if ($remove.Success) {
        $appId = $remove.Groups[1].Value; $pidText = $remove.Groups[2].Value
        if ($script:ActiveByApp.ContainsKey($appId)) {
            [void]$script:ActiveByApp[$appId].Remove($pidText)
            if ($script:ActiveByApp[$appId].Count -eq 0) { [void]$script:ActiveByApp.Remove($appId) }
        }
        return
    }
    $clear = [regex]::Match($Line, '^\s*Remove\s+(\d+)\s+from running list')
    if ($clear.Success) { [void]$script:ActiveByApp.Remove($clear.Groups[1].Value) }
}

function Read-SteamGameLog {
    if (-not (Test-Path -LiteralPath $script:SteamLog)) {
        $script:LogStamp = ''
        $script:LogWarning = '找不到 Steam 游戏进程日志'
        return
    }
    try {
        $item = Get-Item -LiteralPath $script:SteamLog
        $stamp = '{0}:{1}:{2}' -f $item.CreationTimeUtc.Ticks, $item.Length, $item.LastWriteTimeUtc.Ticks
        if ($stamp -eq $script:LogStamp) { return }
        $lines = Get-Content -LiteralPath $script:SteamLog -ErrorAction Stop
        foreach ($line in $lines) { Apply-LogLine $line }
        $script:LogStamp = $stamp
        $script:LogWarning = ''
        $hasPidEvents = @($lines | Where-Object { $_ -match 'AppID\s+\d+.*\bPID\b' }).Count -gt 0
        $hasKnownPidEvents = @($lines | Where-Object { $_ -match 'AppID\s+\d+\s+(adding PID|no longer tracking PID)' }).Count -gt 0
        if ($hasPidEvents -and -not $hasKnownPidEvents) { $script:LogWarning = 'Steam game process log format is unrecognized' }
    } catch {
        $script:LogWarning = '读取 Steam 游戏进程日志失败'
        Write-WatcherLog ("Steam game log read failed: {0}" -f $_.Exception.Message)
    }
}

function Get-EnabledRunningAppIds {
    $active = New-Object 'System.Collections.Generic.List[string]'
    $script:ValidationWarning = ''
    foreach ($appId in @($script:ActiveByApp.Keys)) {
        if (-not $script:CatalogById.ContainsKey($appId)) { continue }
        if (-not $script:Rules.ContainsKey($appId) -and -not (Get-DefaultEnabled $appId)) { continue }
        if ($script:Rules.ContainsKey($appId) -and -not $script:Rules[$appId]) { continue }
        $game = $script:CatalogById[$appId]
        $valid = $false
        foreach ($pidText in @($script:ActiveByApp[$appId].Keys)) {
            $proc = Get-Process -Id ([int]$pidText) -ErrorAction SilentlyContinue
            if (-not $proc) { [void]$script:ActiveByApp[$appId].Remove($pidText); continue }
            $loggedPath = [string]$script:ActiveByApp[$appId][$pidText]
            $imagePath = ''
            try { $imagePath = [string]$proc.Path } catch {}
            if ($imagePath) {
                if ($loggedPath) {
                    try {
                        if ([IO.Path]::GetFullPath($imagePath).Equals([IO.Path]::GetFullPath($loggedPath), [StringComparison]::OrdinalIgnoreCase)) { $valid = $true }
                        else { [void]$script:ActiveByApp[$appId].Remove($pidText) }
                    } catch { [void]$script:ActiveByApp[$appId].Remove($pidText) }
                } else {
                    try {
                        $root = [IO.Path]::GetFullPath($game.InstallPath).TrimEnd('\') + '\'
                        if ([IO.Path]::GetFullPath($imagePath).StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $valid = $true }
                        else { [void]$script:ActiveByApp[$appId].Remove($pidText) }
                    } catch { [void]$script:ActiveByApp[$appId].Remove($pidText) }
                }
            } elseif ($loggedPath) {
                try {
                    $root = [IO.Path]::GetFullPath($game.InstallPath).TrimEnd('\') + '\'
                    if ([IO.Path]::GetFullPath($loggedPath).StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $valid = $true }
                    else { $script:ValidationWarning = 'Steam game process path could not be verified' }
                } catch { $script:ValidationWarning = 'Steam game process path could not be verified' }
            } else { $script:ValidationWarning = 'Steam game process path could not be verified' }
        }
        if ($valid) { [void]$active.Add($appId) }
        elseif ($script:ActiveByApp.ContainsKey($appId) -and $script:ActiveByApp[$appId].Count -eq 0) { [void]$script:ActiveByApp.Remove($appId) }
    }
    return @($active)
}

function Update-TrayStatus {
    if (-not $script:StatusItem) { return }
    $running = @(Get-EnabledRunningAppIds)
    $warnings = @(@($script:LogWarning, $script:CatalogWarning, $script:ValidationWarning) | Where-Object { $_ })
    if ($warnings.Count -gt 0) {
        $script:StatusItem.Text = "状态：$($warnings -join '；')"
        if ($script:Notify) { $script:Notify.Text = 'Steam 输入法切换器：需要检查' }
        return
    }
    if ($script:LogWarning) { $script:StatusItem.Text = "状态：$($script:LogWarning)" }
    elseif ($running.Count -gt 0) { $script:StatusItem.Text = "切换已启用：$($running.Count) 款游戏运行中" }
    else { $script:StatusItem.Text = '切换已启用：没有目标游戏运行' }
    if ($script:Notify) {
        $tip = if ($script:LogWarning) { 'Steam 输入法切换器：日志异常' } elseif ($running.Count) { "Steam 输入法切换器：$($running.Count) 款游戏运行中" } else { 'Steam 输入法切换器：待机' }
        $script:Notify.Text = $tip
    }
}

function Save-GameRulesFromGrid($Rows, [string]$StartProfile = $null, [string]$ExitProfile = $null) {
    $newRules = @{}
    foreach ($key in $script:Rules.Keys) { $newRules[$key] = [bool]$script:Rules[$key] }
    foreach ($row in $Rows) {
        $appId = [string]$row.AppId
        $enabled = [bool]$row.Enabled
        if ($enabled -eq (Get-DefaultEnabled $appId)) { [void]$newRules.Remove($appId) }
        else { $newRules[$appId] = $enabled }
    }
    $script:Rules = $newRules
    if ($StartProfile -and $targets.ContainsKey($StartProfile)) { $script:StartProfile = $StartProfile }
    if ($ExitProfile -and $targets.ContainsKey($ExitProfile)) { $script:ExitProfile = $ExitProfile }
    Save-Rules
    Update-Transitions
    Update-TrayStatus
}

function Set-GameRuleFilter($Rows, [string]$Query) {
    foreach ($entry in $Rows) {
        $entry.Matches = $entry.Name.IndexOf($Query, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $entry.AppId.Contains($Query)
        $entry.Panel.Visible = $entry.Matches
    }
}

function Show-GameRulesWindow {
    if ($script:RuleWindow -and -not $script:RuleWindow.IsDisposed) { $script:RuleWindow.Activate(); return }
    $background = [System.Drawing.Color]::FromArgb(22, 29, 37)
    $topColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $sectionColor = [System.Drawing.Color]::FromArgb(39, 59, 76)
    $rowColor = [System.Drawing.Color]::FromArgb(27, 40, 56)
    $alternateRowColor = [System.Drawing.Color]::FromArgb(31, 44, 58)
    $hoverColor = [System.Drawing.Color]::FromArgb(42, 71, 94)
    $accent = [System.Drawing.Color]::FromArgb(102, 192, 244)
    $textColor = [System.Drawing.Color]::FromArgb(199, 213, 224)
    $muted = [System.Drawing.Color]::FromArgb(143, 152, 160)
    $lineColor = [System.Drawing.Color]::FromArgb(42, 48, 56)

    $form = New-Object System.Windows.Forms.Form
    # Keep this pixel-defined layout fixed. Apply the borderless style before
    # setting client/minimum/maximum sizes so the removed frame is not counted.
    $form.AutoScaleMode = 'None'
    $form.FormBorderStyle = 'None'
    $form.Text = 'Steam 输入法切换器'
    $form.ClientSize = [System.Drawing.Size]::new(300, 650)
    $form.MinimumSize = $form.Size
    $form.MaximumSize = $form.Size
    $form.StartPosition = 'Manual'
    $form.BackColor = $background
    $form.ForeColor = $textColor
    $form.Font = [System.Drawing.Font]::new('Segoe UI', 9, [System.Drawing.FontStyle]::Regular)
    $cornerDiameter = 16
    $windowPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    [void]$windowPath.AddArc(0, 0, $cornerDiameter, $cornerDiameter, 180, 90)
    [void]$windowPath.AddArc(($form.ClientSize.Width - $cornerDiameter), 0, $cornerDiameter, $cornerDiameter, 270, 90)
    [void]$windowPath.AddArc(($form.ClientSize.Width - $cornerDiameter), ($form.ClientSize.Height - $cornerDiameter), $cornerDiameter, $cornerDiameter, 0, 90)
    [void]$windowPath.AddArc(0, ($form.ClientSize.Height - $cornerDiameter), $cornerDiameter, $cornerDiameter, 90, 90)
    $windowPath.CloseFigure()
    $form.Region = [System.Drawing.Region]::new($windowPath)
    $windowPath.Dispose()

    $topBar = New-Object System.Windows.Forms.Panel
    $topBar.Location = [System.Drawing.Point]::new(0, 0)
    $topBar.Size = [System.Drawing.Size]::new(300, 34)
    $topBar.BackColor = $topColor
    $windowTitle = New-Object System.Windows.Forms.Label
    $windowTitle.Text = 'Steam 输入法切换器'
    $windowTitle.Location = [System.Drawing.Point]::new(13, 7)
    $windowTitle.Size = [System.Drawing.Size]::new(205, 20)
    $windowTitle.ForeColor = $muted
    $windowTitle.Font = [System.Drawing.Font]::new('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $windowTitle.TextAlign = 'MiddleLeft'
    $minimize = New-Object System.Windows.Forms.Button
    $minimize.Text = '—'
    $minimize.Location = [System.Drawing.Point]::new(226, 0)
    $minimize.Size = [System.Drawing.Size]::new(36, 34)
    $minimize.FlatStyle = 'Flat'
    $minimize.FlatAppearance.BorderSize = 0
    $minimize.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(48, 59, 70)
    $minimize.BackColor = $topColor
    $minimize.ForeColor = $muted
    $minimize.Font = [System.Drawing.Font]::new('Segoe UI Symbol', 11, [System.Drawing.FontStyle]::Regular)
    $close = New-Object System.Windows.Forms.Button
    $close.Text = '×'
    $close.Location = [System.Drawing.Point]::new(262, 0)
    $close.Size = [System.Drawing.Size]::new(36, 34)
    $close.FlatStyle = 'Flat'
    $close.FlatAppearance.BorderSize = 0
    $close.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(176, 54, 54)
    $close.BackColor = $topColor
    $close.ForeColor = $muted
    $close.Font = [System.Drawing.Font]::new('Segoe UI', 13, [System.Drawing.FontStyle]::Regular)
    $topBar.Controls.AddRange(@($windowTitle, $minimize, $close))

    $sectionBar = New-Object System.Windows.Forms.Panel
    $sectionBar.Location = [System.Drawing.Point]::new(0, 34)
    $sectionBar.Size = [System.Drawing.Size]::new(300, 44)
    $sectionBar.BackColor = $sectionColor
    $sectionTitle = New-Object System.Windows.Forms.Label
    $sectionTitle.Text = '游戏规则'
    $sectionTitle.Location = [System.Drawing.Point]::new(15, 9)
    $sectionTitle.Size = [System.Drawing.Size]::new(200, 25)
    $sectionTitle.ForeColor = [System.Drawing.Color]::White
    $sectionTitle.Font = [System.Drawing.Font]::new('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $sectionTitle.TextAlign = 'MiddleLeft'
    $sectionBar.Controls.Add($sectionTitle)

    $searchLabel = New-Object System.Windows.Forms.Label
    $searchLabel.Text = '搜索游戏或 AppID'
    $searchLabel.Location = [System.Drawing.Point]::new(4, 86)
    $searchLabel.Size = [System.Drawing.Size]::new(292, 18)
    $searchLabel.ForeColor = $muted
    $search = New-Object System.Windows.Forms.TextBox
    $search.Location = [System.Drawing.Point]::new(0, 108)
    $search.Size = [System.Drawing.Size]::new(300, 30)
    $search.BackColor = [System.Drawing.Color]::FromArgb(14, 20, 27)
    $search.ForeColor = $textColor
    $search.BorderStyle = 'FixedSingle'
    $search.Font = [System.Drawing.Font]::new('Segoe UI', 10, [System.Drawing.FontStyle]::Regular)

    $startProfileLabel = New-Object System.Windows.Forms.Label
    $startProfileLabel.Name = 'StartProfileLabel'
    $startProfileLabel.Text = '游戏启动时'
    $startProfileLabel.Location = [System.Drawing.Point]::new(8, 150)
    $startProfileLabel.Size = [System.Drawing.Size]::new(108, 26)
    $startProfileLabel.ForeColor = $muted
    $startProfileLabel.TextAlign = 'MiddleLeft'
    $startProfileLabel.Font = [System.Drawing.Font]::new('Segoe UI', 8.5, [System.Drawing.FontStyle]::Regular)
    $startProfileCombo = New-Object System.Windows.Forms.ComboBox
    $startProfileCombo.Name = 'StartProfileCombo'
    $startProfileCombo.Location = [System.Drawing.Point]::new(120, 150)
    $startProfileCombo.Size = [System.Drawing.Size]::new(176, 25)
    $startProfileCombo.DropDownStyle = 'DropDownList'
    $startProfileCombo.FlatStyle = 'Flat'
    $startProfileCombo.BackColor = [System.Drawing.Color]::FromArgb(14, 20, 27)
    $startProfileCombo.ForeColor = $textColor
    $startProfileCombo.Font = [System.Drawing.Font]::new('Segoe UI', 8.5, [System.Drawing.FontStyle]::Regular)
    [void]$startProfileCombo.Items.Add('微软输入法')
    [void]$startProfileCombo.Items.Add('豆包输入法')
    $startProfileCombo.SelectedIndex = if ($script:StartProfile -eq 'Doubao') { 1 } else { 0 }

    $exitProfileLabel = New-Object System.Windows.Forms.Label
    $exitProfileLabel.Name = 'ExitProfileLabel'
    $exitProfileLabel.Text = '全部游戏退出后'
    $exitProfileLabel.Location = [System.Drawing.Point]::new(8, 181)
    $exitProfileLabel.Size = [System.Drawing.Size]::new(108, 26)
    $exitProfileLabel.ForeColor = $muted
    $exitProfileLabel.TextAlign = 'MiddleLeft'
    $exitProfileLabel.Font = [System.Drawing.Font]::new('Segoe UI', 8.5, [System.Drawing.FontStyle]::Regular)
    $exitProfileCombo = New-Object System.Windows.Forms.ComboBox
    $exitProfileCombo.Name = 'ExitProfileCombo'
    $exitProfileCombo.Location = [System.Drawing.Point]::new(120, 181)
    $exitProfileCombo.Size = [System.Drawing.Size]::new(176, 25)
    $exitProfileCombo.DropDownStyle = 'DropDownList'
    $exitProfileCombo.FlatStyle = 'Flat'
    $exitProfileCombo.BackColor = [System.Drawing.Color]::FromArgb(14, 20, 27)
    $exitProfileCombo.ForeColor = $textColor
    $exitProfileCombo.Font = [System.Drawing.Font]::new('Segoe UI', 8.5, [System.Drawing.FontStyle]::Regular)
    [void]$exitProfileCombo.Items.Add('微软输入法')
    [void]$exitProfileCombo.Items.Add('豆包输入法')
    $exitProfileCombo.SelectedIndex = if ($script:ExitProfile -eq 'Microsoft') { 0 } else { 1 }

    $list = New-Object System.Windows.Forms.FlowLayoutPanel
    $list.Location = [System.Drawing.Point]::new(0, 212)
    $list.Size = [System.Drawing.Size]::new(300, 324)
    $list.FlowDirection = 'TopDown'
    $list.WrapContents = $false
    $list.AutoScroll = $true
    $list.Padding = [System.Windows.Forms.Padding]::Empty
    $list.BackColor = $background

    # Create the label before wiring checkbox events so GetNewClosure() captures
    # the actual WinForms control instead of an unresolved $summary variable.
    $summary = New-Object System.Windows.Forms.Label
    $summary.Location = [System.Drawing.Point]::new(4, 582)
    $summary.Size = [System.Drawing.Size]::new(292, 18)
    $summary.ForeColor = $accent

    $ruleRows = New-Object 'System.Collections.Generic.List[object]'
    $rowResizeHandler = ({
        $availableWidth = [Math]::Max(220, [int]$list.ClientSize.Width)
        foreach ($item in $ruleRows) {
            $item.Panel.Width = $availableWidth
            $item.GameName.Width = [Math]::Max(150, $availableWidth - $item.GameName.Left - 8)
            $item.AppIdText.Width = [Math]::Max(140, $availableWidth - $item.AppIdText.Left - 8)
            $item.Separator.Width = [Math]::Max(180, $availableWidth - 16)
        }
    }).GetNewClosure()
    $list.Add_ClientSizeChanged($rowResizeHandler)
    $rowIndex = 0
    foreach ($game in $script:Games) {
        $enabled = if ($script:Rules.ContainsKey($game.AppId)) { [bool]$script:Rules[$game.AppId] } else { Get-DefaultEnabled $game.AppId }
        $baseRowColor = if (($rowIndex % 2) -eq 0) { $rowColor } else { $alternateRowColor }
        $rowPanel = New-Object System.Windows.Forms.Panel
        $rowPanel.Size = [System.Drawing.Size]::new(278, 57)
        $rowPanel.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 2)
        $rowPanel.BackColor = $baseRowColor
        $check = New-Object System.Windows.Forms.CheckBox
        $check.Location = [System.Drawing.Point]::new(8, 18)
        $check.Size = [System.Drawing.Size]::new(20, 20)
        $check.Text = ''
        $check.Checked = $enabled
        $check.FlatStyle = 'Flat'
        $check.FlatAppearance.BorderColor = $muted
        $check.FlatAppearance.CheckedBackColor = $accent
        $check.FlatAppearance.MouseOverBackColor = $hoverColor
        $check.BackColor = $baseRowColor
        $check.Cursor = 'Hand'
        $gameName = New-Object System.Windows.Forms.Label
        $gameName.Text = $game.Name
        $gameName.Location = [System.Drawing.Point]::new(38, 7)
        $gameName.Size = [System.Drawing.Size]::new(216, 22)
        $gameName.ForeColor = $textColor
        $gameName.Font = [System.Drawing.Font]::new('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
        $gameName.TextAlign = 'MiddleLeft'
        $gameName.AutoEllipsis = $true
        $gameName.BackColor = [System.Drawing.Color]::Transparent
        $appIdText = New-Object System.Windows.Forms.Label
        $appIdText.Text = 'AppID  ' + [string]$game.AppId
        $appIdText.Location = [System.Drawing.Point]::new(39, 30)
        $appIdText.Size = [System.Drawing.Size]::new(212, 17)
        $appIdText.ForeColor = $muted
        $appIdText.Font = [System.Drawing.Font]::new('Segoe UI', 8, [System.Drawing.FontStyle]::Regular)
        $appIdText.TextAlign = 'MiddleLeft'
        $appIdText.BackColor = [System.Drawing.Color]::Transparent
        $separator = New-Object System.Windows.Forms.Panel
        $separator.Location = [System.Drawing.Point]::new(8, 56)
        $separator.Size = [System.Drawing.Size]::new(246, 1)
        $separator.BackColor = $lineColor
        $rowPanel.Controls.AddRange(@($check, $gameName, $appIdText, $separator))
        $entry = [pscustomobject]@{ AppId = [string]$game.AppId; Name = [string]$game.Name; Enabled = $enabled; Matches = $true; Panel = $rowPanel; CheckBox = $check; GameName = $gameName; AppIdText = $appIdText; Separator = $separator; BaseColor = $baseRowColor }
        $check.Add_CheckedChanged(({ $entry.Enabled = $check.Checked; $enabledCount = @($ruleRows | Where-Object { $_.Enabled }).Count; $summary.Text = '已启用 {0} / {1} 款' -f $enabledCount, $ruleRows.Count }).GetNewClosure())
        $toggleRow = ({ param($sender, $eventArgs) if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $check.Checked = -not $check.Checked } }).GetNewClosure()
        $rowPanel.Add_MouseClick($toggleRow)
        $gameName.Add_Click(({ $check.Checked = -not $check.Checked }).GetNewClosure())
        $appIdText.Add_Click(({ $check.Checked = -not $check.Checked }).GetNewClosure())
        $rowPanel.Add_MouseEnter(({ $rowPanel.BackColor = $hoverColor; $check.BackColor = $hoverColor }).GetNewClosure())
        $rowPanel.Add_MouseLeave(({ $rowPanel.BackColor = $entry.BaseColor; $check.BackColor = $entry.BaseColor }).GetNewClosure())
        [void]$ruleRows.Add($entry)
        [void]$list.Controls.Add($rowPanel)
        $rowIndex++
    }
    & $rowResizeHandler

    $footerLine = New-Object System.Windows.Forms.Panel
    $footerLine.Location = [System.Drawing.Point]::new(0, 546)
    $footerLine.Size = [System.Drawing.Size]::new(300, 1)
    $footerLine.BackColor = $lineColor
    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = '新安装的游戏默认启用；Wallpaper Engine 默认关闭。'
    $hint.Location = [System.Drawing.Point]::new(4, 555)
    $hint.Size = [System.Drawing.Size]::new(292, 20)
    $hint.ForeColor = $muted
    $hint.Font = [System.Drawing.Font]::new('Segoe UI', 8, [System.Drawing.FontStyle]::Regular)
    $enabledCount = @($ruleRows | Where-Object { $_.Enabled }).Count
    $summary.Text = '已启用 {0} / {1} 款' -f $enabledCount, $ruleRows.Count
    $save = New-Object System.Windows.Forms.Button
    $save.Text = '保存'
    $save.Location = [System.Drawing.Point]::new(0, 608)
    $save.Size = [System.Drawing.Size]::new(148, 34)
    $save.FlatStyle = 'Flat'
    $save.FlatAppearance.BorderSize = 0
    $save.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(53, 173, 255)
    $save.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(18, 126, 195)
    $save.BackColor = [System.Drawing.Color]::FromArgb(26, 159, 255)
    $save.ForeColor = [System.Drawing.Color]::White
    $save.Font = [System.Drawing.Font]::new('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Location = [System.Drawing.Point]::new(152, 608)
    $cancel.Size = [System.Drawing.Size]::new(148, 34)
    $cancel.FlatStyle = 'Flat'
    $cancel.FlatAppearance.BorderSize = 0
    $cancel.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(65, 86, 107)
    $cancel.BackColor = [System.Drawing.Color]::FromArgb(50, 62, 76)
    $cancel.ForeColor = $textColor

    $search.Add_TextChanged(({ Set-GameRuleFilter $ruleRows $search.Text }).GetNewClosure())
    $save.Add_Click(({
        $startProfileName = if ($startProfileCombo.SelectedIndex -eq 1) { 'Doubao' } else { 'Microsoft' }
        $exitProfileName = if ($exitProfileCombo.SelectedIndex -eq 0) { 'Microsoft' } else { 'Doubao' }
        Save-GameRulesFromGrid $ruleRows $startProfileName $exitProfileName
        $form.Close()
    }).GetNewClosure())
    $cancel.Add_Click(({ $form.Close() }).GetNewClosure())
    $minimize.Add_Click(({ $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized }).GetNewClosure())
    $close.Add_Click(({ $form.Close() }).GetNewClosure())
    $dragHandler = ({ param($sender, $eventArgs) if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) { [SteamImeWindowDrag]::Begin($form.Handle) } }).GetNewClosure()
    $topBar.Add_MouseDown($dragHandler)
    $windowTitle.Add_MouseDown($dragHandler)
    $sectionBar.Add_MouseDown($dragHandler)
    $sectionTitle.Add_MouseDown($dragHandler)
    $form.Add_Paint(({ param($sender, $eventArgs)
        $diameter = 16
        $width = $form.ClientSize.Width
        $height = $form.ClientSize.Height
        $borderPath = New-Object System.Drawing.Drawing2D.GraphicsPath
        [void]$borderPath.AddArc([single]0.5, [single]0.5, $diameter, $diameter, 180, 90)
        [void]$borderPath.AddArc(($width - $diameter - 0.5), [single]0.5, $diameter, $diameter, 270, 90)
        [void]$borderPath.AddArc(($width - $diameter - 0.5), ($height - $diameter - 0.5), $diameter, $diameter, 0, 90)
        [void]$borderPath.AddArc([single]0.5, ($height - $diameter - 0.5), $diameter, $diameter, 90, 90)
        $borderPath.CloseFigure()
        $pen = [System.Drawing.Pen]::new($lineColor)
        $eventArgs.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $pen.Alignment = [System.Drawing.Drawing2D.PenAlignment]::Inset
        $eventArgs.Graphics.DrawPath($pen, $borderPath)
        $pen.Dispose()
        $borderPath.Dispose()
    }).GetNewClosure())
    $form.Controls.AddRange(@($topBar, $sectionBar, $searchLabel, $search, $startProfileLabel, $startProfileCombo, $exitProfileLabel, $exitProfileCombo, $list, $footerLine, $hint, $summary, $save, $cancel))
    $form.AcceptButton = $save
    $form.CancelButton = $cancel
    $form.Add_FormClosed({ $script:RuleWindow = $null })
    $form.Tag = $ruleRows
    $script:RuleWindow = $form
    $form.Location = [System.Drawing.Point]::new(870, 271)
    [void]$form.ShowDialog()
}




function Update-Transitions {
    $running = @(Get-EnabledRunningAppIds)
    if ($script:LogWarning -or $script:ValidationWarning) { Update-TrayStatus; return }
    $nowActive = ($running.Count -gt 0)
    if ($null -eq $script:LastActiveState) {
        # Preserve the chosen game-start profile when the listener starts after a game.
        if ($nowActive) {
            Write-WatcherLog ("Target game already active at watcher startup; switching to {0}." -f $script:StartProfile)
            [void](Set-InputProfile $script:StartProfile)
        }
        $script:LastActiveState = $nowActive
        return
    }
    if ($nowActive -eq $script:LastActiveState) { return }
    if ($nowActive) {
        Write-WatcherLog ("Enabled Steam game(s) active: {0}; switching to {1}." -f ($running -join ','), $script:StartProfile)
        [void](Set-InputProfile $script:StartProfile)
    } else {
        Write-WatcherLog ("All enabled Steam games exited; switching to {0}." -f $script:ExitProfile)
        [void](Set-InputProfile $script:ExitProfile)
    }
    $script:LastActiveState = $nowActive
}

Load-Rules
Refresh-GameCatalog
Read-SteamGameLog
$script:LastActiveState = $null

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$script:ShowIconEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\SteamImeSwitcherShowIcon')
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:StatusItem = New-Object System.Windows.Forms.ToolStripMenuItem -ArgumentList '状态：初始化'; $script:StatusItem.Enabled=$false; [void]$menu.Items.Add($script:StatusItem)
$manage = New-Object System.Windows.Forms.ToolStripMenuItem -ArgumentList '游戏规则…'; $manage.Add_Click({ Show-GameRulesWindow }); [void]$menu.Items.Add($manage)
[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$hideIconItem = New-Object System.Windows.Forms.ToolStripMenuItem -ArgumentList '隐藏图标'
$hideIconItem.Add_Click({ if ($script:Notify) { $script:Notify.Visible=$false; Write-WatcherLog 'Tray icon hidden by menu; watcher continues running.' } })
[void]$menu.Items.Add($hideIconItem)
[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem -ArgumentList '退出监听器'; $exitItem.Add_Click({ $script:Timer.Stop(); $script:Notify.Visible=$false; [System.Windows.Forms.Application]::ExitThread() }); [void]$menu.Items.Add($exitItem)
$script:Notify = New-Object System.Windows.Forms.NotifyIcon
$script:CustomTrayIcon = $null
$iconPath = Join-Path $PSScriptRoot 'steam-ime-switcher.ico'
try {
    if (Test-Path -LiteralPath $iconPath) {
        $script:CustomTrayIcon = [System.Drawing.Icon]::new($iconPath)
        $script:Notify.Icon = $script:CustomTrayIcon
        Write-WatcherLog 'Custom Steam-style tray icon loaded.'
    } else {
        $script:Notify.Icon = [System.Drawing.SystemIcons]::Application
        Write-WatcherLog 'Custom tray icon file not found; using application icon.'
    }
} catch {
    $script:Notify.Icon = [System.Drawing.SystemIcons]::Application
    Write-WatcherLog ("Custom tray icon failed to load: {0}" -f $_.Exception.Message)
}
$script:Notify.Text = 'Steam 输入法切换器：启动中'; $script:Notify.ContextMenuStrip=$menu; $script:Notify.Visible=$false
$script:Timer = New-Object System.Windows.Forms.Timer; $script:Timer.Interval=1000
$script:Timer.Add_Tick({
    try {
        if ($script:ShowIconEvent -and $script:ShowIconEvent.WaitOne(0)) {
            if (-not $script:Notify.Visible) { $script:Notify.Visible=$true }
            Write-WatcherLog 'Tray icon restore request received from launcher.'
        }
        Read-SteamGameLog
        if (((Get-Date) - $script:LastCatalogCheck).TotalSeconds -ge 30) { Refresh-GameCatalog }
        Update-Transitions
        Update-TrayStatus
    } catch {
        $script:LogWarning='监测出现错误'; Write-WatcherLog ("Monitor tick failed: {0}" -f $_.Exception.Message); Update-TrayStatus
    }
})
$script:Timer.Start()
Write-WatcherLog 'Tray watcher initialized.'
try { [System.Windows.Forms.Application]::Run() }
finally {
    $script:Timer.Stop(); $script:Notify.Visible=$false; $script:Notify.Dispose(); if ($script:CustomTrayIcon) { $script:CustomTrayIcon.Dispose(); $script:CustomTrayIcon=$null }; $menu.Dispose()
    if ($script:ShowIconEvent) { $script:ShowIconEvent.Dispose(); $script:ShowIconEvent=$null }
    try { $script:InstanceMutex.ReleaseMutex(); $script:InstanceMutex.Dispose() } catch {}
    Write-WatcherLog 'Game watcher stopped.'
}

