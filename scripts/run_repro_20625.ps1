[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir,
    [Parameter(Mandatory = $true)]
    [string]$OdtUrl,
    [string]$OutDir = (Join-Path $env:TEMP "repro-20625-artifacts")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class R20625Keys {
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    public const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    public const uint KEYEVENTF_KEYUP = 0x0002;
    public const byte VK_CONTROL = 0x11;
    public const byte VK_ESCAPE = 0x1B;
    public const byte VK_PRIOR = 0x21;  // PageUp
    public const byte VK_NEXT = 0x22;   // PageDown
    public const byte VK_END = 0x23;
    public const byte VK_HOME = 0x24;
    public const byte VK_RIGHT = 0x27;

    public static void Tap(byte vk) {
        uint ext = (vk >= 0x21 && vk <= 0x2E) ? KEYEVENTF_EXTENDEDKEY : 0u;
        keybd_event(vk, 0, ext, UIntPtr.Zero);
        System.Threading.Thread.Sleep(40);
        keybd_event(vk, 0, ext | KEYEVENTF_KEYUP, UIntPtr.Zero);
    }

    public static void Chord(byte[] mods, byte vk) {
        uint ext = (vk >= 0x21 && vk <= 0x2E) ? KEYEVENTF_EXTENDEDKEY : 0u;
        foreach (var m in mods) {
            keybd_event(m, 0, 0, UIntPtr.Zero);
            System.Threading.Thread.Sleep(30);
        }
        keybd_event(vk, 0, ext, UIntPtr.Zero);
        System.Threading.Thread.Sleep(40);
        keybd_event(vk, 0, ext | KEYEVENTF_KEYUP, UIntPtr.Zero);
        for (int i = mods.Length - 1; i >= 0; i--) {
            System.Threading.Thread.Sleep(30);
            keybd_event(mods[i], 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
        }
    }
}
"@

$speechPath = Join-Path $env:TEMP "speech-viewer.txt"
$braillePath = Join-Path $env:TEMP "braille-viewer.txt"
$nvdaLogPath = Join-Path $OutDir "nvda.log"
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

[braille]
	translationTable = zh-tw.ctb
	inputTable = zh-tw.ctb
	focusContextPresentation = changedContext

[documentFormatting]
	reportTables = False
	reportTableHeaders = 0
	reportPage = True

[brailleViewer]
	showBrailleViewerAtStartup = True

[speechViewer]
	showSpeechViewerAtStartup = True
	autoPositionWindow = True

[development]
	enableScratchpadDir = True
"@
Set-Content -Path (Join-Path $nvdaConfigDir "nvda.ini") -Value $nvdaIni -Encoding UTF8

# Hook speech.speech.speak directly (never skipped by hover/focus) + braille pre_writeCells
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
Set-Content -Path (Join-Path $pluginDir "repro_capture.py") -Value $pluginPy -Encoding UTF8

foreach ($f in @($speechPath, $braillePath, $nvdaLogPath)) {
    if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

function Wait-ForSpeechComplete {
    param(
        [int]$SpeechOffsetBefore,
        [int]$StartTimeoutMs = 5000,
        [int]$QuietMs = 1500,
        [int]$MaxWaitMs = 12000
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

function Step([string]$Label, [scriptblock]$Action) {
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    Add-Content -Path $speechPath -Value ">>> $Label" -Encoding UTF8
    Add-Content -Path $braillePath -Value ">>> $Label" -Encoding UTF8
    & $Action
    $ms = Wait-ForSpeechComplete -SpeechOffsetBefore ($sBefore + ">>> $Label`r`n".Length)
    Write-Host "[$Label] (${ms}ms)"
}

# Download verbatim ODT attached to #20625
$odtPath = Join-Path $env:TEMP "writer-braille-stale-cjk.odt"
Invoke-WebRequest -Uri $OdtUrl -OutFile $odtPath -UseBasicParsing
Write-Host "Downloaded $odtPath ($((Get-Item $odtPath).Length) bytes)"

# Start NVDA from source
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

try {
    $loExe = "C:\Program Files\LibreOffice\program\swriter.exe"
    if (-not (Test-Path $loExe)) {
        throw "LibreOffice Writer not found at $loExe"
    }
    $sBefore = if (Test-Path $speechPath) { (Get-Item $speechPath).Length } else { 0 }
    Start-Process -FilePath $loExe -ArgumentList "--norestore", "`"$odtPath`"" | Out-Null
    $null = Wait-ForSpeechComplete -SpeechOffsetBefore $sBefore -StartTimeoutMs 15000 -QuietMs 2500 -MaxWaitMs 25000

    # Wait up to 25s for LibreOffice to finish opening and show either Welcome dialog or document
    for ($w = 0; $w -lt 25; $w++) {
        $sText = if (Test-Path $speechPath) { [IO.File]::ReadAllText($speechPath) } else { "" }
        if ($sText -match "Welcome to LibreOffice") {
            Step "Dismiss Welcome dialog (Escape)" { [R20625Keys]::Tap([R20625Keys]::VK_ESCAPE) }
            Start-Sleep -Seconds 2
            break
        }
        if ($sText -match "LibreOffice Document") {
            break
        }
        Start-Sleep -Seconds 1
    }
    # If Welcome dialog is still open, press Escape once more
    $sText = if (Test-Path $speechPath) { [IO.File]::ReadAllText($speechPath) } else { "" }
    if ($sText -match "Welcome to LibreOffice" -and $sText -notmatch "LibreOffice Document") {
        Step "Dismiss Welcome dialog retry (Escape)" { [R20625Keys]::Tap([R20625Keys]::VK_ESCAPE) }
        Start-Sleep -Seconds 2
    }

    # Exact #20625 steps with reporter config + PageUp/PageDown scrolling & repeated cycles
    Step "Cycle 1: Ctrl+Home (start of doc)" { [R20625Keys]::Chord(@([R20625Keys]::VK_CONTROL), [R20625Keys]::VK_HOME) }
    Step "Cycle 1: Ctrl+End (last line)" { [R20625Keys]::Chord(@([R20625Keys]::VK_CONTROL), [R20625Keys]::VK_END) }
    Step "Cycle 1: Home (beginning of line)" { [R20625Keys]::Tap([R20625Keys]::VK_HOME) }
    for ($i = 1; $i -le 4; $i++) {
        Step "Cycle 1: RightArrow #$i" { [R20625Keys]::Tap([R20625Keys]::VK_RIGHT) }
    }
    for ($p = 1; $p -le 3; $p++) {
        Step "Scroll PageUp #$p" { [R20625Keys]::Tap([R20625Keys]::VK_PRIOR) }
    }
    for ($p = 1; $p -le 3; $p++) {
        Step "Scroll PageDown #$p" { [R20625Keys]::Tap([R20625Keys]::VK_NEXT) }
    }
    Step "Cycle 2: Ctrl+End (last line)" { [R20625Keys]::Chord(@([R20625Keys]::VK_CONTROL), [R20625Keys]::VK_END) }
    Step "Cycle 2: Home (beginning of line)" { [R20625Keys]::Tap([R20625Keys]::VK_HOME) }
    for ($i = 1; $i -le 3; $i++) {
        Step "Cycle 2: RightArrow #$i" { [R20625Keys]::Tap([R20625Keys]::VK_RIGHT) }
    }
    Step "Cycle 3: Ctrl+Home" { [R20625Keys]::Chord(@([R20625Keys]::VK_CONTROL), [R20625Keys]::VK_HOME) }
    Step "Cycle 3: Ctrl+End" { [R20625Keys]::Chord(@([R20625Keys]::VK_CONTROL), [R20625Keys]::VK_END) }
    Step "Cycle 3: Home" { [R20625Keys]::Tap([R20625Keys]::VK_HOME) }
    Step "Cycle 3: RightArrow #1" { [R20625Keys]::Tap([R20625Keys]::VK_RIGHT) }
}
finally {
    foreach ($src in @($speechPath, $braillePath)) {
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination (Join-Path $OutDir (Split-Path -Leaf $src)) -Force
        }
    }
    Get-Process -Name "soffice*", "swriter", "nvda", "nvda_slave", "pythonw" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}
