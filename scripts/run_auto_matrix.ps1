[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir,
    [string]$HtmlPath = "",
    [string]$OutDir = (Join-Path $env:TEMP "auto-matrix-artifacts")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# Win32 SendInput / keybd_event helpers (no mocks, real keyboard events)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class HitlKeys {
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    public const uint KEYEVENTF_KEYUP = 0x0002;
    public const byte VK_TAB = 0x09;
    public const byte VK_RETURN = 0x0D;
    public const byte VK_ESCAPE = 0x1B;
    public const byte VK_SPACE = 0x20;
    public const byte VK_CONTROL = 0x11;
    public const byte VK_MENU = 0x12;     // Alt
    public const byte VK_SHIFT = 0x10;
    public const byte VK_LWIN = 0x5B;
    public const byte VK_F1 = 0x70;
    public const byte VK_F4 = 0x73;
    public const byte VK_F7 = 0x76;
    public const byte VK_CAPITAL = 0x14;  // CapsLock (NVDA modifier in laptop layout)
    public const byte VK_G = 0x47;
    public const byte VK_N = 0x4E;
    public const byte VK_R = 0x52;

    public static void Tap(byte vk) {
        keybd_event(vk, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(40);
        keybd_event(vk, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
    }

    public static void Chord(byte[] mods, byte vk) {
        foreach (var m in mods) {
            keybd_event(m, 0, 0, UIntPtr.Zero);
            System.Threading.Thread.Sleep(30);
        }
        keybd_event(vk, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(40);
        keybd_event(vk, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
        for (int i = mods.Length - 1; i >= 0; i--) {
            System.Threading.Thread.Sleep(30);
            keybd_event(mods[i], 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
        }
    }
}
"@

function Get-FileTextSafe([string]$Path) {
    if (-not (Test-Path $Path)) { return "" }
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd()
        $sr.Close(); $fs.Close()
        return $text
    } catch { return "" }
}

$speechPath = Join-Path $env:TEMP "speech-viewer.txt"
$braillePath = Join-Path $env:TEMP "braille-viewer.txt"
$nvdaLogPath = Join-Path $env:TEMP "nvda.log"

# Strict speech-completion wait: NEVER press next key until NVDA speech stops completely
function Wait-ForSpeechComplete {
    param(
        [int]$SpeechOffsetBefore,
        [int]$StartTimeoutMs = 4500,
        [int]$QuietMs = 1300,
        [int]$MaxWaitMs = 9000
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastLen = $SpeechOffsetBefore
    $lastChangeAt = -1
    $started = $false

    while ($sw.ElapsedMilliseconds -lt $MaxWaitMs) {
        Start-Sleep -Milliseconds 100
        $curLen = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
        if ($curLen -gt $lastLen) {
            $started = $true
            $lastLen = $curLen
            $lastChangeAt = $sw.ElapsedMilliseconds
        } elseif ($started -and ($sw.ElapsedMilliseconds - $lastChangeAt) -ge $QuietMs) {
            # Verify speech completed and add a 400ms settle gap
            Start-Sleep -Milliseconds 400
            break
        } elseif (-not $started -and $sw.ElapsedMilliseconds -ge $StartTimeoutMs) {
            break
        }
    }
    return [int]$sw.ElapsedMilliseconds
}

function Invoke-KeyStep {
    param(
        [string]$App,
        [string]$Label,
        [scriptblock]$Action,
        [int]$StartTimeoutMs = 4500,
        [int]$QuietMs = 1300
    )
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    $bBefore = if (Test-Path $braillePath) { (Get-Item $braillePath).Length } else { 0 }
    & $Action
    $elapsed = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs $StartTimeoutMs -QuietMs $QuietMs

    $sText = Get-FileTextSafe $speechPath
    $bText = Get-FileTextSafe $braillePath
    $sNew = if ($sText.Length -gt $sBefore) { $sText.Substring($sBefore).Trim() } else { "" }
    $bNew = if ($bText.Length -gt $bBefore) { $bText.Substring($bBefore).Trim() } else { "" }

    $sLines = @($sNew -split "`r?`n" | Where-Object { $_ -ne "" })
    $bLines = @($bNew -split "`r?`n" | Where-Object { $_ -ne "" })
    Write-Host ("[{0}] {1} ({2}ms, speech={3}, braille={4}): {5}" -f $App, $Label, $elapsed, $sLines.Count, $bLines.Count, ($sLines -join " // ").Substring(0, [Math]::Min(140, ($sLines -join " // ").Length)))
    return [PSCustomObject]@{
        app = $App
        label = $Label
        elapsed_ms = $elapsed
        speech = $sLines
        braille = $bLines
    }
}

# 1. Configure NVDA (DEBUG logging, laptop + CapsLock, Speech/Braille Viewers, scratchpad plugin)
$nvdaConfigDir = Join-Path $env:APPDATA "nvda"
$pluginDir = Join-Path $nvdaConfigDir "scratchpad\globalPlugins"
New-Item -ItemType Directory -Force -Path $pluginDir | Out-Null

$nvdaIni = @"
[general]
	loggingLevel = DEBUG
	showWelcomeDialogAtStartup = False

[keyboard]
	keyboardLayout = laptop
	NVDAModifierKeys = 7

[speechViewer]
	showSpeechViewerAtStartup = True
	autoPositionWindow = True

[brailleViewer]
	showBrailleViewerAtStartup = True

[development]
	enableScratchpadDir = True
"@
Set-Content -Path (Join-Path $nvdaConfigDir "nvda.ini") -Value $nvdaIni -Encoding UTF8

$pluginPy = @'
import datetime, os, tempfile
import globalPluginHandler, speechViewer
from logHandler import log

BRAILLE_UNICODE_PATTERNS_START = 0x2800
SPEECH_LOG_PATH = os.path.join(tempfile.gettempdir(), "speech-viewer.txt")
BRAILLE_LOG_PATH = os.path.join(tempfile.gettempdir(), "braille-viewer.txt")

def _ts():
    return datetime.datetime.now().strftime("%H:%M:%S.%f")[:-3]

def _append(path, line):
    try:
        with open(path, "a", encoding="utf-8") as f:
            f.write(line + "\n")
            f.flush()
    except Exception:
        log.warning(f"auto-matrix write error {path}", exc_info=True)

class GlobalPlugin(globalPluginHandler.GlobalPlugin):
    def __init__(self):
        super().__init__()
        self._last_b = None
        self._last_r = None
        self._orig = speechViewer.appendSpeechSequence
        orig = self._orig
        def _wrap(seq):
            try:
                text = speechViewer.SPEECH_ITEM_SEPARATOR.join(s for s in seq if isinstance(s, str))
                if text:
                    _append(SPEECH_LOG_PATH, f"[{_ts()}] {text}")
            except Exception:
                pass
            return orig(seq)
        speechViewer.appendSpeechSequence = _wrap
        import braille.extensions
        braille.extensions.pre_writeCells.register(self._on_cells)

    def _on_cells(self, cells, rawText, currentCellCount):
        u = "".join(chr(BRAILLE_UNICODE_PATTERNS_START + c) for c in cells)
        if u == self._last_b and rawText == self._last_r:
            return
        self._last_b = u
        self._last_r = rawText
        _append(BRAILLE_LOG_PATH, f"[{_ts()}] {rawText} | {u}")

    def terminate(self):
        try: speechViewer.appendSpeechSequence = self._orig
        except Exception: pass
        try:
            import braille.extensions
            braille.extensions.pre_writeCells.unregister(self._on_cells)
        except Exception: pass
        super().terminate()
'@
Set-Content -Path (Join-Path $pluginDir "auto_matrix_capture.py") -Value $pluginPy -Encoding UTF8

foreach ($f in @($speechPath, $braillePath, $nvdaLogPath)) {
    if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# 2. Serve test_readonly_matrix.html locally
$serveDir = Join-Path $env:TEMP "auto_matrix_web"
New-Item -ItemType Directory -Force -Path $serveDir | Out-Null
Copy-Item -Path $HtmlPath -Destination (Join-Path $serveDir "test_readonly_matrix.html") -Force
$pyExe = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $pyExe) { $pyExe = Join-Path $TargetDir ".venv\Scripts\python.exe" }
$serverProc = Start-Process -FilePath $pyExe -ArgumentList "-m http.server 8765 --bind 127.0.0.1 --directory `"$serveDir`"" -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 2
$testUrl = "http://127.0.0.1:8765/test_readonly_matrix.html"

# 3. Start NVDA from source
$env:VIRTUAL_ENV = Join-Path $TargetDir ".venv"
$sourceNvdaExe = Join-Path $TargetDir "source\nvda.exe"
$sourceNvdaPyw = Join-Path $TargetDir "source\nvda.pyw"
$venvPythonw = Join-Path $TargetDir ".venv\Scripts\pythonw.exe"
if (Test-Path $sourceNvdaExe) {
    $nvdaProc = Start-Process -FilePath $sourceNvdaExe -ArgumentList "--config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory (Split-Path $sourceNvdaExe) -PassThru
} else {
    $nvdaProc = Start-Process -FilePath $venvPythonw -ArgumentList "`"$sourceNvdaPyw`" --config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory $TargetDir -PassThru
}
Start-Sleep -Seconds 7

$results = New-Object System.Collections.Generic.List[object]

function Test-Browser {
    param(
        [string]$Name,
        [string]$ExePath,
        [string[]]$BrowserArgs
    )
    if (-not (Test-Path $ExePath)) {
        Write-Warning "$Name not found at $ExePath; skipping."
        return
    }
    Write-Host "=== TESTING BROWSER: $Name ==="
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    $proc = Start-Process -FilePath $ExePath -ArgumentList $BrowserArgs -PassThru
    $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000

    # Tab through all controls in Sections 1-7 (each waits strictly for speech completion)
    $dateReadonlyChecked = $false
    for ($i = 1; $i -le 155; $i++) {
        $r = Invoke-KeyStep -App $Name -Label "Tab #$i" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3500 -QuietMs 1100
        $results.Add($r)
        $joined = ($r.speech -join " ")
        # Run NVDA+F1 on Date readonly inner spin button once
        if (-not $dateReadonlyChecked -and $joined -match "Month Date readonly") {
            $dateReadonlyChecked = $true
            $devR = Invoke-KeyStep -App $Name -Label "NVDA+F1 on Date readonly" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_CAPITAL), [HitlKeys]::VK_F1) } -StartTimeoutMs 4000 -QuietMs 1500
            $results.Add($devR)
            $null = Invoke-KeyStep -App $Name -Label "Close Log Viewer" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_MENU), [HitlKeys]::VK_F4) } -StartTimeoutMs 2500 -QuietMs 1000
        }
        # Activate Sec 7 dynamic toggle when reached
        if ($joined -match "Toggle read-only state") {
            $t1 = Invoke-KeyStep -App $Name -Label "Sec 7 Toggle ON" -Action { [HitlKeys]::Tap([HitlKeys]::VK_RETURN) } -StartTimeoutMs 3500 -QuietMs 1200
            $results.Add($t1)
            for ($j = 1; $j -le 5; $j++) {
                $dj = Invoke-KeyStep -App $Name -Label "Sec 7 Dynamic RO #$j" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3000 -QuietMs 1100
                $results.Add($dj)
            }
            break
        }
    }

    # Elements List (NVDA+F7)
    $el = Invoke-KeyStep -App $Name -Label "Elements List (NVDA+F7)" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_CAPITAL), [HitlKeys]::VK_F7) } -StartTimeoutMs 4000 -QuietMs 1400
    $results.Add($el)
    $null = Invoke-KeyStep -App $Name -Label "Close Elements List" -Action { [HitlKeys]::Tap([HitlKeys]::VK_ESCAPE) } -StartTimeoutMs 2000 -QuietMs 800

    # Close browser cleanly
    if ($proc -and -not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($ExePath)) -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
}

try {
    # Chrome
    $chromePaths = @(
        "C:\Program Files\Google\Chrome\Application\chrome.exe",
        "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe"
    )
    $chromeExe = $chromePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($chromeExe) {
        Test-Browser -Name "Chrome" -ExePath $chromeExe -BrowserArgs @("--start-maximized", "--no-first-run", "--no-default-browser-check", "--disable-extensions", $testUrl)
    } else {
        Write-Warning "Google Chrome not found."
    }

    # Firefox (with clean profile + enterprise policy to skip Terms of Use / Welcome modal)
    $ffPaths = @(
        "C:\Program Files\Mozilla Firefox\firefox.exe",
        "C:\Program Files (x86)\Mozilla Firefox\firefox.exe"
    )
    $ffExe = $ffPaths | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($ffExe) {
        $ffDist = Join-Path (Split-Path $ffExe) "distribution"
        New-Item -ItemType Directory -Force -Path $ffDist | Out-Null
        $policyJson = '{"policies":{"DontCheckDefaultBrowser":true,"DisableTelemetry":true,"OverrideFirstRunPage":"","OverridePostUpdatePage":"","DisableProfileImport":true,"TermsOfUseAccepted":true}}'
        Set-Content -Path (Join-Path $ffDist "policies.json") -Value $policyJson -Encoding UTF8

        $ffProfile = Join-Path $env:TEMP "auto_matrix_ff_profile"
        if (Test-Path $ffProfile) { Remove-Item $ffProfile -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $ffProfile | Out-Null
        $userJs = @"
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("trailhead.firstrun.didSeeAboutWelcome", true);
user_pref("datareporting.policy.dataSubmissionPolicyBypassNotification", true);
user_pref("datareporting.policy.dataSubmissionPolicyAcceptedVersion", 2);
user_pref("datareporting.policy.firstRunURL", "");
user_pref("browser.startup.homepage_override.mstone", "ignore");
user_pref("browser.tabs.warnOnClose", false);
"@
        Set-Content -Path (Join-Path $ffProfile "user.js") -Value $userJs -Encoding UTF8
        Test-Browser -Name "Firefox" -ExePath $ffExe -BrowserArgs @("-no-remote", "-profile", $ffProfile, $testUrl)
    } else {
        Write-Warning "Mozilla Firefox not found."
    }

    # Native desktop apps
    Write-Host "=== TESTING DESKTOP APPS ==="

    # Windows Run dialog (Win+R)
    $r = Invoke-KeyStep -App "Desktop:Run" -Label "Open Run dialog" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_LWIN), [HitlKeys]::VK_R) } -StartTimeoutMs 4000 -QuietMs 1300
    $results.Add($r)
    $null = Invoke-KeyStep -App "Desktop:Run" -Label "Close Run dialog" -Action { [HitlKeys]::Tap([HitlKeys]::VK_ESCAPE) } -StartTimeoutMs 2000 -QuietMs 800

    # Notepad
    $np = Start-Process -FilePath "notepad.exe" -PassThru
    $results.Add((Invoke-KeyStep -App "Desktop:Notepad" -Label "Open Notepad" -Action { Start-Sleep -Milliseconds 1200 } -StartTimeoutMs 4000 -QuietMs 1300))
    if ($np -and -not $np.HasExited) { Stop-Process -Id $np.Id -Force -ErrorAction SilentlyContinue }
    Get-Process -Name "Notepad" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    # File Explorer
    $ex = Start-Process -FilePath "explorer.exe" -ArgumentList $env:TEMP -PassThru
    $results.Add((Invoke-KeyStep -App "Desktop:Explorer" -Label "Open Explorer" -Action { Start-Sleep -Milliseconds 1500 } -StartTimeoutMs 4000 -QuietMs 1300))
    $results.Add((Invoke-KeyStep -App "Desktop:Explorer" -Label "Tab #1" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3000 -QuietMs 1100))
    $results.Add((Invoke-KeyStep -App "Desktop:Explorer" -Label "Tab #2" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3000 -QuietMs 1100))
    $null = Invoke-KeyStep -App "Desktop:Explorer" -Label "Close Explorer" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_MENU), [HitlKeys]::VK_F4) } -StartTimeoutMs 2000 -QuietMs 800

    # NVDA Settings dialog (CapsLock+Ctrl+N -> Keyboard or just NVDA+Ctrl+K / G)
    $results.Add((Invoke-KeyStep -App "Desktop:NVDA" -Label "Open NVDA Settings (NVDA+Ctrl+G)" -Action { [HitlKeys]::Chord(@([HitlKeys]::VK_CAPITAL, [HitlKeys]::VK_CONTROL), [HitlKeys]::VK_G) } -StartTimeoutMs 4000 -QuietMs 1400))
    $results.Add((Invoke-KeyStep -App "Desktop:NVDA" -Label "Settings Tab #1" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3000 -QuietMs 1100))
    $results.Add((Invoke-KeyStep -App "Desktop:NVDA" -Label "Settings Tab #2" -Action { [HitlKeys]::Tap([HitlKeys]::VK_TAB) } -StartTimeoutMs 3000 -QuietMs 1100))
    $null = Invoke-KeyStep -App "Desktop:NVDA" -Label "Close NVDA Settings" -Action { [HitlKeys]::Tap([HitlKeys]::VK_ESCAPE) } -StartTimeoutMs 2000 -QuietMs 800

    # Write structured results JSON
    $results | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $OutDir "auto-matrix-results.json") -Encoding UTF8
}
finally {
    foreach ($src in @($nvdaLogPath, $speechPath, $braillePath)) {
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination (Join-Path $OutDir (Split-Path -Leaf $src)) -Force
        }
    }
    if ($serverProc -and -not $serverProc.HasExited) { Stop-Process -Id $serverProc.Id -Force -ErrorAction SilentlyContinue }
    if ($nvdaProc -and -not $nvdaProc.HasExited) { Stop-Process -Id $nvdaProc.Id -Force -ErrorAction SilentlyContinue }
}
