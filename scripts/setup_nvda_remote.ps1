[CmdletBinding()]
param(
    [ValidateSet("desktop", "nvda_source")]
    [string]$Platform = "desktop",

    [string]$RelayHost = "nvdaremote.com",

    [Parameter(Mandatory = $true)]
    [string]$SessionKey,

    [string]$SetupCmd = "",

    [string]$CompanionSetupCmd = "",

    [string]$CustomHookB64 = "",

    [string]$StartCmd = ""
)

$ErrorActionPreference = "Stop"

function Save-DesktopScreenshot {
    param(
        [string]$OutputPath = (Join-Path $env:TEMP "hitl-final.png")
    )
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $bitmap.Save($OutputPath, [System.Drawing.Imaging.ImageFormat]::Png)
        $graphics.Dispose()
        $bitmap.Dispose()
        Write-Host "Saved desktop screenshot to $OutputPath"
    } catch {
        Write-Warning "Failed to capture desktop screenshot: $_"
    }
}

function Invoke-CheckedStep {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command
    )
    Write-Host "Running: $Command"
    cmd.exe /c $Command
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("Command failed with exit code ${LASTEXITCODE}: $Command")
        throw "Command failed with exit code ${LASTEXITCODE}: $Command"
    }
}

function Invoke-CompanionSetup {
    param(
        [string]$Command
    )
    if ([string]::IsNullOrWhiteSpace($Command)) {
        return
    }
    Write-Host "Running companion setup command in PowerShell..."
    $global:LASTEXITCODE = 0
    Invoke-Expression $Command
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("Companion setup command failed with exit code ${LASTEXITCODE}: $Command")
        throw "Companion setup command failed with exit code ${LASTEXITCODE}: $Command"
    }
}

function Invoke-CustomHook {
    param(
        [string]$EncodedHook,
        [Parameter(Mandatory = $true)]
        [string]$TargetDir
    )
    if ([string]::IsNullOrWhiteSpace($EncodedHook)) {
        return
    }
    $hookPath = Join-Path $TargetDir ".hitl-hook.ps1"
    Write-Host "Decoding custom hook script to $hookPath..."
    $hookBytes = [System.Convert]::FromBase64String($EncodedHook)
    $hookText = [System.Text.Encoding]::UTF8.GetString($hookBytes)
    Set-Content -Path $hookPath -Value $hookText -Encoding UTF8

    Write-Host "Executing custom hook $hookPath..."
    powershell.exe -ExecutionPolicy Bypass -File $hookPath
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("Custom hook failed with exit code ${LASTEXITCODE}: $hookPath")
        throw "Custom hook failed with exit code ${LASTEXITCODE}: $hookPath"
    }
}

function Start-TargetForeground {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command
    )
    if ($Command -match '^https?://') {
        Write-Host "Launching URL maximized in Microsoft Edge (skipping first-run): $Command"
        try {
            New-Item -Path "HKLM:\SOFTWARE\Policies\Microsoft\Edge" -Force | Out-Null
            Set-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Edge" -Name "HideFirstRunExperience" -Value 1 -Type DWord -Force
        } catch {}
        return (Start-Process -FilePath "msedge.exe" -ArgumentList "--start-maximized", "--no-first-run", "--no-default-browser-check", $Command -PassThru)
    }

    Write-Host "Starting target command maximized: $Command"
    $portsBefore = (Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalPort -Unique)
    $proc = Start-Process -FilePath "cmd.exe" -ArgumentList "/c", $Command -WindowStyle Maximized -PassThru

    $detectedPort = $null
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 2
        $portsNow = (Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalPort -Unique)
        $newPorts = $portsNow | Where-Object { $_ -notin $portsBefore -and $_ -ge 1024 }
        if ($newPorts) {
            $detectedPort = ($newPorts | Select-Object -First 1)
            break
        }
        if ($proc.HasExited) {
            break
        }
    }

    if ($detectedPort) {
        $localUrl = "http://localhost:$detectedPort"
        Write-Host "Detected local port $detectedPort; opening $localUrl maximized in Microsoft Edge..."
        Start-Process -FilePath "msedge.exe" -ArgumentList "--start-maximized", $localUrl
    }
    return $proc
}

Write-Host "Ensuring Windows Audio service (Audiosrv) is running..."
try {
    Set-Service -Name "Audiosrv" -StartupType Automatic -ErrorAction SilentlyContinue
    $audioSvc = Get-Service -Name "Audiosrv" -ErrorAction SilentlyContinue
    if ($audioSvc -and $audioSvc.Status -ne "Running") {
        Start-Service -Name "Audiosrv" -ErrorAction SilentlyContinue
    }
} catch {
    Write-Warning "Could not configure/start Audiosrv: $_"
}

$nvdaConfigDir = Join-Path $env:APPDATA "nvda"
New-Item -ItemType Directory -Force -Path $nvdaConfigDir | Out-Null
$nvdaIniPath = Join-Path $nvdaConfigDir "nvda.ini"

$nvdaIniContent = @"
[general]
	loggingLevel = DEBUG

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

[remote]
	enabled = True
	[[controlServer]]
		autoconnect = True
		selfHosted = False
		connectionMode = 0
		host = $RelayHost
		key = $SessionKey
"@

Write-Host "Writing NVDA Remote configuration to $nvdaIniPath..."
Set-Content -Path $nvdaIniPath -Value $nvdaIniContent -Encoding UTF8

# Install a lightweight global plugin in NVDA's scratchpad to persist live Speech Viewer and Braille Viewer history
$globalPluginsDir = Join-Path $nvdaConfigDir "scratchpad\globalPlugins"
New-Item -ItemType Directory -Force -Path $globalPluginsDir | Out-Null
$viewerPluginPath = Join-Path $globalPluginsDir "hitl_viewer_capture.py"
$viewerPluginContent = @'
import datetime
import os
import tempfile

import globalPluginHandler
import speechViewer
from logHandler import log

BRAILLE_UNICODE_PATTERNS_START = 0x2800
SPEECH_LOG_PATH = os.path.join(tempfile.gettempdir(), "speech-viewer.txt")
BRAILLE_LOG_PATH = os.path.join(tempfile.gettempdir(), "braille-viewer.txt")


def _timestamp():
	return datetime.datetime.now().strftime("%H:%M:%S.%f")[:-3]


def _append_line(path, line):
	try:
		with open(path, "a", encoding="utf-8") as f:
			f.write(line + "\n")
			f.flush()
	except Exception:
		log.warning(f"HITL viewer capture failed writing {path}", exc_info=True)


class GlobalPlugin(globalPluginHandler.GlobalPlugin):
	def __init__(self):
		super().__init__()
		self._last_braille = None
		self._last_raw_text = None
		self._orig_append_speech = None
		self._braille_registered = False

		try:
			self._orig_append_speech = speechViewer.appendSpeechSequence
			orig = self._orig_append_speech

			def _wrapped_append_speech(sequence):
				try:
					text = speechViewer.SPEECH_ITEM_SEPARATOR.join(
						s for s in sequence if isinstance(s, str)
					)
					if text:
						_append_line(SPEECH_LOG_PATH, f"[{_timestamp()}] {text}")
				except Exception:
					log.warning("HITL speech viewer capture error", exc_info=True)
				return orig(sequence)

			speechViewer.appendSpeechSequence = _wrapped_append_speech
		except Exception:
			log.warning("HITL could not hook speechViewer.appendSpeechSequence", exc_info=True)

		try:
			import braille.extensions

			braille.extensions.pre_writeCells.register(self._on_pre_write_cells)
			self._braille_registered = True
		except Exception:
			log.warning("HITL could not register braille pre_writeCells", exc_info=True)

	def _on_pre_write_cells(self, cells, rawText, currentCellCount):
		try:
			unicode_cells = "".join(chr(BRAILLE_UNICODE_PATTERNS_START + c) for c in cells)
			if unicode_cells == self._last_braille and rawText == self._last_raw_text:
				return
			self._last_braille = unicode_cells
			self._last_raw_text = rawText
			_append_line(BRAILLE_LOG_PATH, f"[{_timestamp()}] {rawText} | {unicode_cells}")
		except Exception:
			log.warning("HITL braille viewer capture error", exc_info=True)

	def terminate(self):
		if self._orig_append_speech is not None:
			try:
				speechViewer.appendSpeechSequence = self._orig_append_speech
			except Exception:
				pass
			self._orig_append_speech = None
		if self._braille_registered:
			try:
				import braille.extensions

				braille.extensions.pre_writeCells.unregister(self._on_pre_write_cells)
			except Exception:
				pass
			self._braille_registered = False
		super().terminate()
'@
Set-Content -Path $viewerPluginPath -Value $viewerPluginContent -Encoding UTF8
foreach ($viewerLog in @("speech-viewer.txt", "braille-viewer.txt")) {
    $viewerLogPath = Join-Path $env:TEMP $viewerLog
    if (Test-Path $viewerLogPath) { Remove-Item -Path $viewerLogPath -Force -ErrorAction SilentlyContinue }
}

$nvdaProc = $null
$appProc = $null
$trackerProc = $null
$targetDir = Join-Path (Get-Location) "target-app"
if (-not (Test-Path $targetDir)) {
    throw "Target directory not found: $targetDir"
}

try {
    Push-Location $targetDir

    if ($Platform -eq "nvda_source") {
        $nvdaBuildCmd = if (-not [string]::IsNullOrWhiteSpace($SetupCmd)) { $SetupCmd } else { "py -m scons source" }
        Write-Host "Building NVDA from source in $targetDir..."
        Invoke-CheckedStep -Command $nvdaBuildCmd

        Invoke-CompanionSetup -Command $CompanionSetupCmd
        Invoke-CustomHook -EncodedHook $CustomHookB64 -TargetDir $targetDir

        $nvdaLogPath = Join-Path $env:TEMP "nvda.log"
        if (Test-Path $nvdaLogPath) { Remove-Item -Path $nvdaLogPath -Force -ErrorAction SilentlyContinue }
        $sourceNvdaExe = Join-Path $targetDir "source\nvda.exe"
        $sourceNvdaPyw = Join-Path $targetDir "source\nvda.pyw"
        $venvPythonw = Join-Path $targetDir ".venv\Scripts\pythonw.exe"
        if (Test-Path $sourceNvdaExe) {
            Write-Host "Starting NVDA from source ($sourceNvdaExe --log-level=10 --log-file=$nvdaLogPath)..."
            $nvdaProc = Start-Process -FilePath $sourceNvdaExe -ArgumentList "--config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory (Split-Path $sourceNvdaExe) -PassThru
        } elseif ((Test-Path $sourceNvdaPyw) -and (Test-Path $venvPythonw)) {
            $env:VIRTUAL_ENV = Join-Path $targetDir ".venv"
            Write-Host "Starting NVDA from source ($venvPythonw $sourceNvdaPyw --config-path=$nvdaConfigDir --log-level=10 --log-file=$nvdaLogPath)..."
            $nvdaProc = Start-Process -FilePath $venvPythonw -ArgumentList "`"$sourceNvdaPyw`" --config-path=`"$nvdaConfigDir`" --log-level=10 --log-file=`"$nvdaLogPath`"" -WorkingDirectory $targetDir -PassThru
        } else {
            throw "Expected NVDA source executable not found at $sourceNvdaExe (or $sourceNvdaPyw with $venvPythonw)"
        }
        Start-Sleep -Seconds 5

        $normalizedStart = $StartCmd.Trim()
        if (-not [string]::IsNullOrWhiteSpace($normalizedStart) -and $normalizedStart -notin @("source\nvda.exe", "source/nvda.exe")) {
            $appProc = Start-TargetForeground -Command $normalizedStart
        }
    } else {
        $nvdaUrl = "https://download.nvaccess.org/releases/stable/nvda_2026.3.1.exe"
        $installerPath = Join-Path $env:TEMP "nvda_2026.3.1.exe"

        Write-Host "Downloading NVDA from $nvdaUrl..."
        Invoke-WebRequest -Uri $nvdaUrl -OutFile $installerPath -UseBasicParsing

        Write-Host "Installing NVDA silently..."
        $installProc = Start-Process -FilePath $installerPath -ArgumentList "--install-silent" -Wait -PassThru -NoNewWindow
        if ($installProc.ExitCode -ne 0) {
            throw "NVDA silent installation failed with exit code $($installProc.ExitCode)"
        }

        $nvdaExeCandidates = @(
            (Join-Path ${env:ProgramFiles(x86)} "NVDA\nvda.exe"),
            (Join-Path $env:ProgramFiles "NVDA\nvda.exe")
        )
        $nvdaExe = $nvdaExeCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
        if (-not $nvdaExe) {
            $nvdaExe = "nvda.exe"
        }

        Write-Host "Starting NVDA ($nvdaExe)..."
        $nvdaProc = Start-Process -FilePath $nvdaExe -PassThru
        Start-Sleep -Seconds 5

        if ((Test-Path ".env.example") -and -not (Test-Path ".env")) {
            Write-Host "Copying .env.example to .env..."
            Copy-Item -Path ".env.example" -Destination ".env" -Force
        }

        if (-not [string]::IsNullOrWhiteSpace($SetupCmd)) {
            Write-Host "Running custom setup command..."
            Invoke-CheckedStep -Command $SetupCmd
        } else {
            Write-Host "No SetupCmd provided; auto-detecting ecosystem dependencies in $targetDir..."
            $autoSetupSteps = @()

            if (Test-Path "pnpm-lock.yaml") {
                $autoSetupSteps = @("corepack enable", "pnpm install --frozen-lockfile")
            } elseif (Test-Path "yarn.lock") {
                $autoSetupSteps = @("corepack enable", "yarn install --frozen-lockfile")
            } elseif (Test-Path "package-lock.json") {
                $autoSetupSteps = @("npm ci")
            } elseif (Test-Path "package.json") {
                $autoSetupSteps = @("npm install")
            } elseif (Test-Path "requirements.txt") {
                $autoSetupSteps = @("python -m pip install --upgrade pip", "pip install -r requirements.txt")
            } elseif (Test-Path "pyproject.toml") {
                $autoSetupSteps = @("python -m pip install --upgrade pip", "pip install -e .")
            } elseif ((Get-ChildItem -Filter "*.sln" -ErrorAction SilentlyContinue) -or (Get-ChildItem -Filter "*.csproj" -ErrorAction SilentlyContinue)) {
                $autoSetupSteps = @("dotnet restore", "dotnet build")
            } else {
                Write-Host "No recognized dependency manifest found; skipping auto-install."
            }

            foreach ($step in $autoSetupSteps) {
                Invoke-CheckedStep -Command $step
            }
        }

        Invoke-CompanionSetup -Command $CompanionSetupCmd
        Invoke-CustomHook -EncodedHook $CustomHookB64 -TargetDir $targetDir

        if ([string]::IsNullOrWhiteSpace($StartCmd)) {
            throw "StartCmd is required when Platform is 'desktop'."
        }

        $appProc = Start-TargetForeground -Command $StartCmd
    }

    Pop-Location

    $evalRulesPath = Join-Path $env:TEMP "hitl-eval-rules.json"
    $trackerScriptPath = Join-Path $PSScriptRoot "live_hitl_tracker.ps1"
    if ((Test-Path $evalRulesPath) -and (Test-Path $trackerScriptPath)) {
        Write-Host "Starting live HITL test tracker ($trackerScriptPath)..."
        $trackerProc = Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$trackerScriptPath`" -RulesPath `"$evalRulesPath`"" -PassThru
    }

    Write-Host "=== READY FOR NVDA REMOTE CONNECTION ==="

    while ($true) {
        Start-Sleep -Seconds 10
    }
}
finally {
    Save-DesktopScreenshot
    foreach ($p in @($trackerProc, $appProc, $nvdaProc)) {
        if ($p -and -not $p.HasExited) {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        }
    }
}
