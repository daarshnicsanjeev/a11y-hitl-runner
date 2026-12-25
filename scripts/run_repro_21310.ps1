[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TargetDir,
    [string]$OutDir = (Join-Path $env:TEMP "repro-21310-artifacts")
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$nvdaLogPath = Join-Path $OutDir "nvda.log"
$reportPath = Join-Path $OutDir "repro-21310-report.json"
$summaryPath = Join-Path $OutDir "repro-21310-summary.txt"
$doneFlag = Join-Path $env:TEMP "repro-21310-done.flag"
Remove-Item -Force -ErrorAction SilentlyContinue $doneFlag, $reportPath, $summaryPath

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
	translationTable = en-us-comp8.ctb
	inputTable = en-us-comp8.ctb
	tetherTo = focus
	focusContextPresentation = changedContext

[brailleViewer]
	showBrailleViewerAtStartup = True

[speechViewer]
	showSpeechViewerAtStartup = False

[development]
	enableScratchpadDir = True
"@
Set-Content -Path (Join-Path $nvdaConfigDir "nvda.ini") -Value $nvdaIni -Encoding UTF8

# Scratchpad global plugin that configures exact display dimensions & textWrap,
# then drives real BrailleBuffer panning on the focused Windows EDIT control
# and records authentic Braille Viewer raw text, braille cells, and offsets.
$pluginPy = @'
import json
import os
import tempfile
import threading
import time
import wx

import api
import braille
import braille.constants
import braille.display
import braille.extensions
import brailleViewer
import config
import globalPluginHandler
import keyboardHandler
from config.featureFlag import FeatureFlag
from config.featureFlagEnums import BrailleTextWrapFlag
from logHandler import log

BRAILLE_UNICODE_PATTERNS_START = 0x2800
TARGET_TEXT = "international-accessibility-conference-registration-instructions-for-guests-v12.pdf"
OUT_DIR = os.environ.get("REPRO_21310_OUT_DIR", tempfile.gettempdir())
REPORT_PATH = os.path.join(OUT_DIR, "repro-21310-report.json")
SUMMARY_PATH = os.path.join(OUT_DIR, "repro-21310-summary.txt")
DONE_FLAG = os.path.join(tempfile.gettempdir(), "repro-21310-done.flag")

_currentDims = braille.display.DisplayDimensions(numRows=1, numCols=40)


def _dimFilter(dims):
    return _currentDims


def _cellsToUnicode(cells):
    return "".join(chr(BRAILLE_UNICODE_PATTERNS_START + c) for c in cells)


def _setTextWrap(mode):
    behaviorOfDefault = (
        BrailleTextWrapFlag.AT_WORD_BOUNDARIES
        if mode != BrailleTextWrapFlag.AT_WORD_BOUNDARIES
        else BrailleTextWrapFlag.MARK_WORD_CUTS
    )
    config.conf["braille"]["textWrap"] = FeatureFlag(mode, behaviorOfDefault)


def _snapshot(label):
    buf = braille.handler.buffer
    offsets = [
        {"start": r.start, "end": r.end, "showContinuationMark": r.showContinuationMark}
        for r in buf._windowRowBufferOffsets
    ]
    wcells = list(buf.windowBrailleCells)
    viewerCells = ""
    viewerRaw = ""
    if brailleViewer.isBrailleViewerActive():
        try:
            gui = brailleViewer._brailleGui
            if gui is not None:
                viewerCells = gui._brailleTextCtrl.GetValue()
                viewerRaw = gui._rawTextCtrl.GetValue()
        except Exception:
            log.warning("Could not read Braille Viewer controls", exc_info=True)
    # Decode raw text for buffer offsets directly
    rawSlice = buf.bufferPositionsToRawText(buf.windowStartPos, buf.windowEndPos)
    return {
        "step": label,
        "windowStartPos": buf.windowStartPos,
        "windowEndPos": buf.windowEndPos,
        "offsets": offsets,
        "bufferRawSlice": rawSlice,
        "windowRawText": buf.windowRawText,
        "viewerRawText": viewerRaw,
        "viewerBrailleText": viewerCells,
        "windowBrailleCells": wcells,
        "windowBrailleUnicode": _cellsToUnicode(wcells),
        "lastTwoCells": wcells[-2:] if len(wcells) >= 2 else wcells,
        "continuationShape": braille.constants.CONTINUATION_SHAPE,
    }


class GlobalPlugin(globalPluginHandler.GlobalPlugin):
    def __init__(self):
        super().__init__()
        self._started = False
        braille.extensions.filter_displayDimensions.register(_dimFilter)
        t = threading.Thread(target=self._waitAndRun, daemon=True)
        t.start()

    def terminate(self):
        try:
            braille.extensions.filter_displayDimensions.unregister(_dimFilter)
        except Exception:
            pass
        super().terminate()

    def _waitAndRun(self):
        # Wait up to 30s for the multiline EDIT control containing TARGET_TEXT to get focus
        deadline = time.time() + 30.0
        while time.time() < deadline:
            focus = api.getFocusObject()
            if focus is not None and "EDIT" in (focus.windowClassName or "").upper():
                bufText = braille.handler.buffer.rawText or ""
                if TARGET_TEXT in bufText:
                    break
                try:
                    val = focus.value or ""
                except Exception:
                    val = ""
                if TARGET_TEXT in val:
                    break
            time.sleep(0.25)
        else:
            self._writeError("Timed out waiting for focused EDIT control with TARGET_TEXT")
            return

        time.sleep(1.0)
        wx.CallAfter(self._runScenarios)

    def _writeError(self, msg):
        log.error(f"REPRO_21310: {msg}")
        with open(SUMMARY_PATH, "w", encoding="utf-8") as f:
            f.write(f"ERROR: {msg}\n")
        with open(DONE_FLAG, "w", encoding="utf-8") as f:
            f.write("done\n")

    def _runOneScenario(self, name, numRows, numCols, wrapMode):
        global _currentDims
        _currentDims = braille.display.DisplayDimensions(numRows=numRows, numCols=numCols)
        _setTextWrap(wrapMode)
        config.conf["braille"]["tetherTo"] = "focus"
        # Trigger fresh focus update on the EDIT control
        focus = api.getFocusObject()
        braille.handler.handleGainFocus(focus)
        braille.handler.update()
        wx.Yield()

        # Place window at start of the multiline EDIT region (mirrors real Ctrl+Home with focusToHardLeft)
        buf = braille.handler.buffer
        editStart = buf.regionPosToBufferPos(buf.regions[-1], 0)
        buf.windowStartPos = editStart
        braille.handler.update()
        wx.Yield()

        steps = []
        steps.append(_snapshot("initial_ctrl_home"))

        buf.scrollForward()
        braille.handler.update()
        wx.Yield()
        steps.append(_snapshot("forward_1"))

        buf.scrollForward()
        braille.handler.update()
        wx.Yield()
        steps.append(_snapshot("forward_2"))

        buf.scrollBack()
        braille.handler.update()
        wx.Yield()
        steps.append(_snapshot("back_1"))

        buf.scrollBack()
        braille.handler.update()
        wx.Yield()
        steps.append(_snapshot("back_2"))

        f1 = steps[1]
        b1 = steps[3]
        skipped = (
            f1["offsets"][0]["start"] != b1["offsets"][0]["start"]
            or f1["offsets"][0]["end"] != b1["offsets"][0]["end"]
        )
        return {
            "name": name,
            "numRows": numRows,
            "numCols": numCols,
            "wrapMode": wrapMode.name,
            "steps": steps,
            "forward1_vs_back1_mismatch": skipped,
        }

    def _runScenarios(self):
        try:
            scenarios = [
                ("40col_AT_WORD_BOUNDARIES", 1, 40, BrailleTextWrapFlag.AT_WORD_BOUNDARIES),
                ("40col_MARK_WORD_CUTS", 1, 40, BrailleTextWrapFlag.MARK_WORD_CUTS),
                ("20col_AT_WORD_BOUNDARIES", 1, 20, BrailleTextWrapFlag.AT_WORD_BOUNDARIES),
                ("40col_NONE", 1, 40, BrailleTextWrapFlag.NONE),
            ]
            results = []
            for name, r, c, w in scenarios:
                results.append(self._runOneScenario(name, r, c, w))

            with open(REPORT_PATH, "w", encoding="utf-8") as f:
                json.dump({"targetText": TARGET_TEXT, "targetLen": len(TARGET_TEXT), "scenarios": results}, f, indent=2, ensure_ascii=False)

            lines = [f"TARGET ({len(TARGET_TEXT)} chars): {TARGET_TEXT}", ""]
            for sc in results:
                status = "BUG_REPRODUCED" if sc["forward1_vs_back1_mismatch"] else "NO_MISMATCH"
                lines.append(f"=== {sc['name']} [{status}] ===")
                for st in sc["steps"]:
                    o = st["offsets"][0]
                    lines.append(
                        f"  {st['step']:18s} start={o['start']:2d} end={o['end']:2d} "
                        f"cont={str(o['showContinuationMark']):5s} "
                        f"slice={st['bufferRawSlice']!r} "
                        f"last2={st['lastTwoCells']} "
                        f"viewerRaw={st['viewerRawText']!r}"
                    )
                lines.append("")
            summary = "\n".join(lines) + "\n"
            with open(SUMMARY_PATH, "w", encoding="utf-8") as f:
                f.write(summary)
            log.info("REPRO_21310 COMPLETE:\n" + summary)
        except Exception:
            log.exception("REPRO_21310 failed")
            with open(SUMMARY_PATH, "w", encoding="utf-8") as f:
                f.write("ERROR: exception occurred, check nvda.log\n")
        finally:
            with open(DONE_FLAG, "w", encoding="utf-8") as f:
                f.write("done\n")
'@
Set-Content -Path (Join-Path $pluginDir "repro_21310_capture.py") -Value $pluginPy -Encoding UTF8

# Standalone Win32 multiline EDIT control host (no Notepad first-run banners)
$editHostPs1 = Join-Path $env:TEMP "repro_21310_edit.ps1"
$editHostCode = @'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$form = New-Object System.Windows.Forms.Form
$form.Text = "Repro 21310 EDIT"
$form.Size = New-Object System.Drawing.Size(900, 300)
$form.StartPosition = "CenterScreen"
$tb = New-Object System.Windows.Forms.TextBox
$tb.Multiline = $true
$tb.WordWrap = $false
$tb.Dock = "Fill"
$tb.Font = New-Object System.Drawing.Font("Consolas", 12)
$tb.Text = "international-accessibility-conference-registration-instructions-for-guests-v12.pdf"
$form.Controls.Add($tb)
$form.Add_Shown({
    $form.Activate()
    $tb.Focus()
    $tb.SelectionStart = 0
    $tb.SelectionLength = 0
})
[System.Windows.Forms.Application]::Run($form)
'@
Set-Content -Path $editHostPs1 -Value $editHostCode -Encoding UTF8

$env:REPRO_21310_OUT_DIR = $OutDir
$editProc = Start-Process -FilePath "pwsh" -ArgumentList "-NoProfile", "-STA", "-File", $editHostPs1 -PassThru
Start-Sleep -Seconds 2

$env:VIRTUAL_ENV = Join-Path $TargetDir ".venv"
$sourceNvdaExe = Join-Path $TargetDir "source\nvda.exe"
$sourceNvdaPyw = Join-Path $TargetDir "source\nvda.pyw"
$venvPythonw = Join-Path $TargetDir ".venv\Scripts\pythonw.exe"
if (Test-Path $sourceNvdaExe) {
    $nvdaProc = Start-Process -FilePath $sourceNvdaExe -ArgumentList "--config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory (Split-Path $sourceNvdaExe) -PassThru
} else {
    $nvdaProc = Start-Process -FilePath $venvPythonw -ArgumentList "`"$sourceNvdaPyw`" --config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory $TargetDir -PassThru
}

$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
    if (Test-Path $doneFlag) { break }
    Start-Sleep -Milliseconds 500
}

Get-Process -Name "nvda", "nvda_slave", "pythonw" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Get-Process -Id $editProc.Id -ErrorAction SilentlyContinue | Stop-Process -Force

if (Test-Path $summaryPath) {
    Get-Content $summaryPath -Raw | Write-Host
} else {
    Write-Host "ERROR: Summary file not created!"
    if (Test-Path $nvdaLogPath) {
        Get-Content $nvdaLogPath -Tail 80 | Write-Host
    }
    exit 1
}
