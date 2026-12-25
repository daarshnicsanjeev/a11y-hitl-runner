[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir,
    [Parameter(Mandatory = $true)]
    [string]$HtmlPath,
    [string]$OutDir = (Join-Path $env:TEMP "sec7-ff-artifacts")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class AutoKeys {
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    public const uint KEYEVENTF_KEYUP = 0x0002;
    public const byte VK_TAB = 0x09;
    public const byte VK_RETURN = 0x0D;
    public const byte VK_MENU = 0x12;    // Alt
    public const byte VK_SHIFT = 0x10;
    public const byte VK_F1 = 0x70;
    public const byte VK_F4 = 0x73;
    public const byte VK_CAPITAL = 0x14; // CapsLock (NVDA modifier in laptop layout)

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

$speechPath = Join-Path $env:TEMP "speech-viewer.txt"
$braillePath = Join-Path $env:TEMP "braille-viewer.txt"
$nvdaLogPath = Join-Path $env:TEMP "nvda.log"

# Strict speech-completion wait: NEVER press next key until NVDA speech finishes completely
function Wait-ForSpeechComplete {
    param(
        [int]$SpeechOffsetBefore,
        [int]$StartTimeoutMs = 4500,
        [int]$QuietMs = 1300,
        [int]$MaxWaitMs = 9500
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
            Start-Sleep -Milliseconds 400
            break
        } elseif (-not $started -and $sw.ElapsedMilliseconds -ge $StartTimeoutMs) {
            break
        }
    }
    return [int]$sw.ElapsedMilliseconds
}

function Step {
    param(
        [string]$Label,
        [scriptblock]$Action,
        [int]$StartTimeoutMs = 4500,
        [int]$QuietMs = 1300
    )
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    & $Action
    $ms = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs $StartTimeoutMs -QuietMs $QuietMs
    Write-Host "[$Label] done (${ms}ms)"
}

# 1. Configure NVDA (DEBUG, laptop + CapsLock, Speech/Braille Viewers, scratchpad capture plugin)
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
        log.warning(f"capture write error {path}", exc_info=True)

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
Set-Content -Path (Join-Path $pluginDir "auto_capture.py") -Value $pluginPy -Encoding UTF8

foreach ($f in @($speechPath, $braillePath, $nvdaLogPath)) {
    if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# 2. Inject ?focus=<css-selector> helper into temp served copy only (keeps original HTML clean)
$serveDir = Join-Path $env:TEMP "sec7_ff_web"
New-Item -ItemType Directory -Force -Path $serveDir | Out-Null
$htmlText = [IO.File]::ReadAllText($HtmlPath, [Text.Encoding]::UTF8)
$inject = @'
<script>
window.addEventListener("load", () => {
  const sel = new URLSearchParams(location.search).get("focus");
  if (!sel) return;
  setTimeout(() => {
    const el = document.querySelector(sel);
    if (el) { el.scrollIntoView({ block: "center" }); el.focus(); }
  }, 400);
});
</script>
</body>
'@
$htmlText = $htmlText -replace '</body>', $inject
[IO.File]::WriteAllText((Join-Path $serveDir "test_readonly_matrix.html"), $htmlText, [Text.Encoding]::UTF8)

$pyExe = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $pyExe) { $pyExe = Join-Path $TargetDir ".venv\Scripts\python.exe" }
$serverProc = Start-Process -FilePath $pyExe -ArgumentList "-m http.server 8765 --bind 127.0.0.1 --directory `"$serveDir`"" -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 2

# 3. Prepare Firefox policy + clean profile
$ffExe = "C:\Program Files\Mozilla Firefox\firefox.exe"
if (Test-Path $ffExe) {
    $ffDist = Join-Path (Split-Path $ffExe) "distribution"
    New-Item -ItemType Directory -Force -Path $ffDist | Out-Null
    Set-Content -Path (Join-Path $ffDist "policies.json") -Value '{"policies":{"DontCheckDefaultBrowser":true,"DisableTelemetry":true,"OverrideFirstRunPage":"","OverridePostUpdatePage":"","DisableProfileImport":true,"TermsOfUseAccepted":true}}' -Encoding UTF8
    $ffProfile = Join-Path $env:TEMP "sec7_ff_profile"
    if (Test-Path $ffProfile) { Remove-Item $ffProfile -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path $ffProfile | Out-Null
    @"
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("trailhead.firstrun.didSeeAboutWelcome", true);
user_pref("datareporting.policy.dataSubmissionPolicyBypassNotification", true);
user_pref("datareporting.policy.dataSubmissionPolicyAcceptedVersion", 2);
user_pref("datareporting.policy.firstRunURL", "");
user_pref("browser.startup.homepage_override.mstone", "ignore");
user_pref("browser.tabs.warnOnClose", false);
"@ | Set-Content -Path (Join-Path $ffProfile "user.js") -Encoding UTF8
}

# 4. Start NVDA from source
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

function Close-Browser([string]$ProcName) {
    Get-Process -Name $ProcName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
}

function Run-Sec7([string]$BrowserName, [string]$Exe, [string[]]$BaseArgs) {
    $url = "http://127.0.0.1:8765/test_readonly_matrix.html?focus=%23toggleBtn"
    Write-Host "=== SEC 7 DYNAMIC TOGGLE: $BrowserName ==="
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    Start-Process -FilePath $Exe -ArgumentList ($BaseArgs + @($url)) | Out-Null
    $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000

    # Toggle ON -> read only
    Step "$BrowserName Sec7 Toggle ON" { [AutoKeys]::Tap([AutoKeys]::VK_RETURN) }
    for ($i = 1; $i -le 7; $i++) {
        Step "$BrowserName Sec7 RO Tab #$i" { [AutoKeys]::Tap([AutoKeys]::VK_TAB) } -QuietMs 1200
    }
    Close-Browser ([IO.Path]::GetFileNameWithoutExtension($Exe))

    # Re-open focused on #toggleBtn, toggle ON then OFF -> back to editable
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    Start-Process -FilePath $Exe -ArgumentList ($BaseArgs + @($url)) | Out-Null
    $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000
    Step "$BrowserName Sec7 Cycle ON" { [AutoKeys]::Tap([AutoKeys]::VK_RETURN) }
    Step "$BrowserName Sec7 Cycle OFF" { [AutoKeys]::Tap([AutoKeys]::VK_RETURN) }
    for ($i = 1; $i -le 7; $i++) {
        Step "$BrowserName Sec7 Editable Tab #$i" { [AutoKeys]::Tap([AutoKeys]::VK_TAB) } -QuietMs 1200
    }
    Close-Browser ([IO.Path]::GetFileNameWithoutExtension($Exe))
}

try {
    # A. Sec 7 in Chrome
    $chromeExe = "C:\Program Files\Google\Chrome\Application\chrome.exe"
    if (Test-Path $chromeExe) {
        Run-Sec7 -BrowserName "Chrome" -Exe $chromeExe -BaseArgs @("--start-maximized", "--no-first-run", "--no-default-browser-check", "--disable-extensions")
    }

    # B. Sec 7 in Firefox
    if (Test-Path $ffExe) {
        Run-Sec7 -BrowserName "Firefox" -Exe $ffExe -BaseArgs @("-no-remote", "-profile", $ffProfile)

        # C. NVDA+F1 developer info in Firefox on controls Gecko skipped/ignored
        $devTargets = @(
            @{ name = "Number aria-readonly";   sel = '[aria-label="Number aria-readonly"]' },
            @{ name = "Date aria-readonly";     sel = '[aria-label="Date aria-readonly"]' },
            @{ name = "Month aria-readonly";    sel = '[aria-label="Month aria-readonly"]' },
            @{ name = "Range aria-readonly";    sel = '[aria-label="Range aria-readonly"]' },
            @{ name = "Select aria-readonly";   sel = '[aria-label="Select aria-readonly"]' }
        )
        Write-Host "=== FIREFOX NVDA+F1 DEV INFO ==="
        foreach ($t in $devTargets) {
            $enc = [Uri]::EscapeDataString($t.sel)
            $url = "http://127.0.0.1:8765/test_readonly_matrix.html?focus=$enc"
            $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
            Start-Process -FilePath $ffExe -ArgumentList @("-no-remote", "-profile", $ffProfile, $url) | Out-Null
            $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000
            Step "Firefox NVDA+F1 $($t.name)" { [AutoKeys]::Chord(@([AutoKeys]::VK_CAPITAL), [AutoKeys]::VK_F1) } -QuietMs 1500
            Step "Close Log Viewer" { [AutoKeys]::Chord(@([AutoKeys]::VK_MENU), [AutoKeys]::VK_F4) } -StartTimeoutMs 2500 -QuietMs 1000
            Close-Browser "firefox"
        }
    }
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
