[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir,
    [Parameter(Mandatory = $true)]
    [string]$HtmlPath,
    [Parameter(Mandatory = $true)]
    [string]$PdfPath,
    [string]$OutDir = (Join-Path $env:TEMP "pdf-browse-braille-artifacts")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class PbbKeys {
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    public const uint KEYEVENTF_KEYUP = 0x0002;
    public const byte VK_TAB = 0x09;
    public const byte VK_DOWN = 0x28;
    public const byte VK_ESCAPE = 0x1B;
    public const byte VK_RETURN = 0x0D;
    public const byte VK_CONTROL = 0x11;
    public const byte VK_HOME = 0x24;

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
$nvdaConfigDir = Join-Path $env:APPDATA "nvda"
$pluginDir = Join-Path $nvdaConfigDir "scratchpad\globalPlugins"
New-Item -ItemType Directory -Force -Path $pluginDir | Out-Null

# Capture plugin hooks speech.speech.speak directly (never skipped by hover/focus) AND braille pre_writeCells
$pluginPy = @'
import datetime, os, tempfile
import globalPluginHandler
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
        import speech.speech as sp
        self._sp = sp
        self._orig_speak = sp.speak
        orig = self._orig_speak
        def _wrap_speak(speechSequence, *args, **kwargs):
            try:
                text = "  ".join(s for s in speechSequence if isinstance(s, str) and s.strip())
                if text:
                    _append(SPEECH_LOG_PATH, f"[{_ts()}] {text}")
            except Exception:
                pass
            return orig(speechSequence, *args, **kwargs)
        sp.speak = _wrap_speak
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
        try: self._sp.speak = self._orig_speak
        except Exception: pass
        try:
            import braille.extensions
            braille.extensions.pre_writeCells.unregister(self._on_cells)
        except Exception: pass
        super().terminate()
'@
Set-Content -Path (Join-Path $pluginDir "pbb_capture.py") -Value $pluginPy -Encoding UTF8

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

function Step([string]$Label, [scriptblock]$Action, [int]$QuietMs = 1200) {
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    & $Action
    $ms = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -QuietMs $QuietMs
    Write-Host "[$Label] (${ms}ms)"
}

function Start-NvdaWithBrailleTable([string]$BrailleTable, [string]$Tag) {
    Get-Process -Name "nvda", "nvda_slave", "pythonw" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    $nvdaIni = @"
[general]
	loggingLevel = DEBUG
	showWelcomeDialogAtStartup = False

[keyboard]
	keyboardLayout = laptop
	NVDAModifierKeys = 7

[braille]
	translationTable = $BrailleTable

[speechViewer]
	showSpeechViewerAtStartup = True
	autoPositionWindow = True

[brailleViewer]
	showBrailleViewerAtStartup = True

[development]
	enableScratchpadDir = True
"@
    Set-Content -Path (Join-Path $nvdaConfigDir "nvda.ini") -Value $nvdaIni -Encoding UTF8
    $logFile = Join-Path $OutDir "nvda_$Tag.log"
    $env:VIRTUAL_ENV = Join-Path $TargetDir ".venv"
    $sourceNvdaExe = Join-Path $TargetDir "source\nvda.exe"
    $sourceNvdaPyw = Join-Path $TargetDir "source\nvda.pyw"
    $venvPythonw = Join-Path $TargetDir ".venv\Scripts\pythonw.exe"
    if (Test-Path $sourceNvdaExe) {
        $p = Start-Process -FilePath $sourceNvdaExe -ArgumentList "--config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$logFile`"" -WorkingDirectory (Split-Path $sourceNvdaExe) -PassThru
    } else {
        $p = Start-Process -FilePath $venvPythonw -ArgumentList "`"$sourceNvdaPyw`" --config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$logFile`"" -WorkingDirectory $TargetDir -PassThru
    }
    Start-Sleep -Seconds 7
    return $p
}

function Append-SectionMarker([string]$Title) {
    $line = "=== $Title ==="
    Add-Content -Path $speechPath -Value $line -Encoding UTF8
    Add-Content -Path $braillePath -Value $line -Encoding UTF8
    Write-Host $line
}

foreach ($f in @($speechPath, $braillePath, $nvdaLogPath)) {
    if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# Serve HTML with ?focus helper
$serveDir = Join-Path $env:TEMP "pbb_web"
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
  }, 450);
});
</script>
</body>
'@
$htmlText = $htmlText -replace '</body>', $inject
[IO.File]::WriteAllText((Join-Path $serveDir "test_readonly_matrix.html"), $htmlText, [Text.Encoding]::UTF8)
Copy-Item -Path $PdfPath -Destination (Join-Path $serveDir "readonly_form_test.pdf") -Force

$pyExe = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $pyExe) { $pyExe = Join-Path $TargetDir ".venv\Scripts\python.exe" }
$serverProc = Start-Process -FilePath $pyExe -ArgumentList "-m http.server 8765 --bind 127.0.0.1 --directory `"$serveDir`"" -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 2

# Prepare Firefox policy + clean profile
$ffExe = "C:\Program Files\Mozilla Firefox\firefox.exe"
if (Test-Path $ffExe) {
    $ffDist = Join-Path (Split-Path $ffExe) "distribution"
    New-Item -ItemType Directory -Force -Path $ffDist | Out-Null
    Set-Content -Path (Join-Path $ffDist "policies.json") -Value '{"policies":{"DontCheckDefaultBrowser":true,"DisableTelemetry":true,"OverrideFirstRunPage":"","OverridePostUpdatePage":"","DisableProfileImport":true,"TermsOfUseAccepted":true}}' -Encoding UTF8
    $ffProfile = Join-Path $env:TEMP "pbb_ff_profile"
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

# Suppress Adobe Acrobat Reader first-run EULA & upsell
foreach ($regPath in @(
    "HKCU:\SOFTWARE\Adobe\Adobe Acrobat\DC\AdobeViewer",
    "HKCU:\SOFTWARE\Adobe\Acrobat Reader\DC\AdobeViewer"
)) {
    New-Item -Path $regPath -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty -Path $regPath -Name "EULA" -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
}
try {
    New-Item -Path "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown" -Force | Out-Null
    Set-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown" -Name "bAcroSuppressUpsell" -Value 1 -Type DWord -Force
    Set-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown" -Name "bShowEULA" -Value 0 -Type DWord -Force
} catch {}

try {
    # === PART 1: BROWSE MODE (DownArrow) IN ALL 3 BROWSERS + ADOBE READER ===
    $null = Start-NvdaWithBrailleTable -BrailleTable "en-ueb-g2.ctb" -Tag "ueb_g2"

    # A. Adobe Acrobat Reader (PDF form)
    $adobePaths = @(
        "C:\Program Files\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
        "C:\Program Files (x86)\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe"
    )
    $adobeExe = $adobePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($adobeExe) {
        Append-SectionMarker "ADOBE_ACROBAT_READER_PDF"
        $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
        Start-Process -FilePath $adobeExe -ArgumentList "`"$PdfPath`"" | Out-Null
        $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 12000 -QuietMs 2000 -MaxWaitMs 16000
        # Dismiss any residual modal if shown, then browse & tab through PDF fields
        for ($i = 1; $i -le 12; $i++) {
            Step "Acrobat Tab #$i" { [PbbKeys]::Tap([PbbKeys]::VK_TAB) } -QuietMs 1200
        }
        for ($i = 1; $i -le 10; $i++) {
            Step "Acrobat Down #$i" { [PbbKeys]::Tap([PbbKeys]::VK_DOWN) } -QuietMs 1100
        }
        Get-Process -Name "Acrobat", "AcroRd32" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    } else {
        Write-Warning "Adobe Acrobat Reader executable not found."
    }

    # B. Browse Mode (DownArrow) in Edge, Chrome, Firefox (from Sec 2 Number heading through Sec 5)
    $baseUrl = "http://127.0.0.1:8765/test_readonly_matrix.html"
    $browsers = @(
        @{ name = "EDGE_BROWSE";    exe = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"; args = @("--start-maximized", "--no-first-run", "--no-default-browser-check", $baseUrl) },
        @{ name = "CHROME_BROWSE";  exe = "C:\Program Files\Google\Chrome\Application\chrome.exe";       args = @("--start-maximized", "--no-first-run", "--no-default-browser-check", "--disable-extensions", $baseUrl) },
        @{ name = "FIREFOX_BROWSE"; exe = $ffExe;                                                         args = @("-no-remote", "-profile", $ffProfile, $baseUrl) }
    )
    foreach ($b in $browsers) {
        if (-not (Test-Path $b.exe)) { continue }
        Append-SectionMarker $b.name
        $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
        Start-Process -FilePath $b.exe -ArgumentList $b.args | Out-Null
        $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000
        Step "$($b.name) Ctrl+Home" { [PbbKeys]::Chord(@([PbbKeys]::VK_CONTROL), [PbbKeys]::VK_HOME) } -QuietMs 1000
        for ($i = 1; $i -le 55; $i++) {
            Step "$($b.name) Down #$i" { [PbbKeys]::Tap([PbbKeys]::VK_DOWN) } -QuietMs 900
        }
        $procName = [IO.Path]::GetFileNameWithoutExtension($b.exe)
        Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }

    # === PART 2: DIFFERENT BRAILLE GRADES (en-us-comp8, en-ueb-g1, en-ueb-g2) ===
    $edgeExe = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
    $numUrl = "http://127.0.0.1:8765/test_readonly_matrix.html?focus=" + [Uri]::EscapeDataString('[aria-label="Number readonly"]')
    $txtUrl = "http://127.0.0.1:8765/test_readonly_matrix.html?focus=" + [Uri]::EscapeDataString('[aria-label="Text readonly"]')
    foreach ($tbl in @(
        @{ id = "en-us-comp8.ctb"; tag = "comp8" },
        @{ id = "en-ueb-g1.ctb";   tag = "ueb_g1" },
        @{ id = "en-ueb-g2.ctb";   tag = "ueb_g2_check" }
    )) {
        Append-SectionMarker "BRAILLE_GRADE_$($tbl.id)"
        $null = Start-NvdaWithBrailleTable -BrailleTable $tbl.id -Tag $tbl.tag
        foreach ($u in @(@{ name = "Number readonly"; url = $numUrl }, @{ name = "Text readonly"; url = $txtUrl })) {
            $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
            Start-Process -FilePath $edgeExe -ArgumentList @("--start-maximized", "--no-first-run", "--no-default-browser-check", $u.url) | Out-Null
            $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 10000 -QuietMs 2000 -MaxWaitMs 15000
            Start-Sleep -Milliseconds 600
            Get-Process -Name "msedge" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
    }
}
finally {
    foreach ($src in @($speechPath, $braillePath)) {
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination (Join-Path $OutDir (Split-Path -Leaf $src)) -Force
        }
    }
    if ($serverProc -and -not $serverProc.HasExited) { Stop-Process -Id $serverProc.Id -Force -ErrorAction SilentlyContinue }
    Get-Process -Name "nvda", "nvda_slave", "pythonw" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}
