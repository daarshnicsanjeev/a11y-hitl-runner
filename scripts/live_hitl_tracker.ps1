[CmdletBinding()]
param(
    [string]$RulesPath = (Join-Path $env:TEMP "hitl-eval-rules.json"),
    [string]$SpeechPath = (Join-Path $env:TEMP "speech-viewer.txt"),
    [string]$BraillePath = (Join-Path $env:TEMP "braille-viewer.txt"),
    [string]$ReportPath = (Join-Path $env:TEMP "hitl-eval-report.txt"),
    [string]$StatusJsonPath = "",
    [int]$PollMs = 1500
)

if (-not (Test-Path $RulesPath)) {
    Write-Host "No HITL eval rules found at $RulesPath; live tracker exiting."
    exit 0
}

$rawRules = Get-Content -Path $RulesPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($rawRules -is [System.Array]) {
    $rules = $rawRules
} elseif ($rawRules.rules) {
    $rules = $rawRules.rules
    if (-not $StatusJsonPath -and $rawRules.status_path) {
        $StatusJsonPath = [Environment]::ExpandEnvironmentVariables($rawRules.status_path)
    }
} else {
    $rules = @($rawRules)
}
if (-not $rules -or $rules.Count -eq 0) {
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Helper to prevent the status window from stealing keyboard focus
if (-not ("HitlNoActivateForm" -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System.Windows.Forms;
public class HitlNoActivateForm : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
            return cp;
        }
    }
}
"@
}

function Read-LinesSafe {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return @() }
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        $content = $sr.ReadToEnd()
        $sr.Close()
        $fs.Close()
        if ([string]::IsNullOrEmpty($content)) { return @() }
        return ($content -split "`r?`n" | Where-Object { $_ -ne "" })
    } catch {
        return @()
    }
}

function Invoke-LiveEval {
    $speechLines = Read-LinesSafe -Path $SpeechPath
    $brailleLines = Read-LinesSafe -Path $BraillePath

    $passList = New-Object System.Collections.Generic.List[object]
    $failList = New-Object System.Collections.Generic.List[object]
    $pendingList = New-Object System.Collections.Generic.List[object]

    foreach ($rule in $rules) {
        $src = if ($rule.source) { $rule.source.ToLower() } else { "speech" }
        $lines = switch ($src) {
            "braille" { $brailleLines }
            "both"    { $speechLines + $brailleLines }
            default   { $speechLines }
        }

        $matched = @()
        if ($lines.Count -gt 0 -and $rule.pattern) {
            $rx = [regex]::new($rule.pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            $matched = @($lines | Where-Object { $rx.IsMatch($_) })
        }

        $expect = if ($rule.expect) { $rule.expect.ToLower() } else { "contains" }
        $status = "PENDING"
        $sample = ""

        switch ($expect) {
            "none_match" {
                if ($lines.Count -eq 0) {
                    $status = "PENDING"
                } elseif ($matched.Count -eq 0) {
                    $status = "PASS"
                } else {
                    $status = "FAIL"
                    $sample = $matched[0]
                }
            }
            "contains" {
                if ($matched.Count -gt 0) {
                    $status = "PASS"
                    $sample = $matched[0]
                } else {
                    $status = "PENDING"
                }
            }
            "has_text" {
                if ($matched.Count -eq 0) {
                    $status = "PENDING"
                } else {
                    $targetRx = [regex]::new($rule.expect_pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                    $good = @($matched | Where-Object { $targetRx.IsMatch($_) })
                    if ($good.Count -gt 0) {
                        $status = "PASS"
                        $sample = $good[0]
                    } else {
                        $status = "FAIL"
                        $sample = $matched[0]
                    }
                }
            }
            "no_text" {
                if ($matched.Count -eq 0) {
                    $status = "PENDING"
                } else {
                    $badRx = [regex]::new($rule.expect_pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                    $bad = @($matched | Where-Object { $badRx.IsMatch($_) })
                    if ($bad.Count -gt 0) {
                        $status = "FAIL"
                        $sample = $bad[0]
                    } else {
                        $status = "PASS"
                        $sample = $matched[0]
                    }
                }
            }
            default {
                $status = if ($matched.Count -gt 0) { "PASS" } else { "PENDING" }
                if ($matched.Count -gt 0) { $sample = $matched[0] }
            }
        }

        if ($sample.Length -gt 120) { $sample = $sample.Substring(0, 120) + "..." }
        $entry = [PSCustomObject]@{
            Category    = $rule.category
            Name        = $rule.name
            Status      = $status
            Sample      = $sample
            Hits        = $matched.Count
            Selector    = if ($rule.selector) { $rule.selector } else { "" }
            ActionHint  = if ($rule.action_hint) { $rule.action_hint } else { "" }
        }
        switch ($status) {
            "PASS"    { $passList.Add($entry) }
            "FAIL"    { $failList.Add($entry) }
            default   { $pendingList.Add($entry) }
        }
    }

    $total = $rules.Count
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("LIVE HITL TRACKER  |  $($passList.Count) PASS  |  $($failList.Count) FAIL  |  $($pendingList.Count) PENDING  |  $total TOTAL")
    [void]$sb.AppendLine("Speech lines: $($speechLines.Count)  |  Braille lines: $($brailleLines.Count)  |  Updated: $(Get-Date -Format 'HH:mm:ss')")
    [void]$sb.AppendLine("=" * 72)

    if ($pendingList.Count -gt 0) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("PENDING — STILL TO TEST ($($pendingList.Count)):")
        foreach ($p in $pendingList) {
            [void]$sb.AppendLine("  [ ] $($p.Category) | $($p.Name)")
        }
    } else {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("ALL ITEMS TESTED — READY TO DISCONNECT!")
    }

    if ($failList.Count -gt 0) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("FAILURES ($($failList.Count)):")
        foreach ($f in $failList) {
            [void]$sb.AppendLine("  [FAIL] $($f.Category) | $($f.Name)")
            if ($f.Sample) {
                [void]$sb.AppendLine("         $($f.Sample)")
            }
        }
    }

    if ($passList.Count -gt 0) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("PASSED ($($passList.Count)):")
        foreach ($p in $passList) {
            [void]$sb.AppendLine("  [PASS] $($p.Category) | $($p.Name)")
        }
    }

    $reportText = $sb.ToString()
    try {
        Set-Content -Path $ReportPath -Value $reportText -Encoding UTF8
    } catch {}

    if ($StatusJsonPath) {
        try {
            $statusParent = Split-Path -Parent $StatusJsonPath
            if ($statusParent -and -not (Test-Path $statusParent)) {
                New-Item -ItemType Directory -Force -Path $statusParent | Out-Null
            }
            $allItems = @($pendingList) + @($failList) + @($passList)
            $payload = [ordered]@{
                updated = (Get-Date -Format 'HH:mm:ss')
                speech_lines = $speechLines.Count
                braille_lines = $brailleLines.Count
                pass_count = $passList.Count
                fail_count = $failList.Count
                pending_count = $pendingList.Count
                total = $total
                items = $allItems
            }
            $json = $payload | ConvertTo-Json -Depth 5
            $tmpJson = "$StatusJsonPath.tmp"
            [System.IO.File]::WriteAllText($tmpJson, $json, [System.Text.Encoding]::UTF8)
            Move-Item -Path $tmpJson -Destination $StatusJsonPath -Force
        } catch {}
    }

    return @{
        Summary = "$($passList.Count) PASS | $($failList.Count) FAIL | $($pendingList.Count) PENDING / $total"
        Text    = $reportText
    }
}

$form = New-Object HitlNoActivateForm
$form.Text = "HITL Live Test Tracker"
$form.TopMost = $true
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::SizableToolWindow
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$workArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Width = 520
$form.Height = 360
$form.Left = $workArea.Right - $form.Width - 12
$form.Top = $workArea.Bottom - $form.Height - 12

$header = New-Object System.Windows.Forms.Label
$header.Dock = [System.Windows.Forms.DockStyle]::Top
$header.Height = 28
$header.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$header.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$header.ForeColor = [System.Drawing.Color]::White
$header.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$header.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
$header.Text = "Waiting for NVDA output..."

$box = New-Object System.Windows.Forms.TextBox
$box.Multiline = $true
$box.ReadOnly = $true
$box.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$box.Dock = [System.Windows.Forms.DockStyle]::Fill
$box.Font = New-Object System.Drawing.Font("Consolas", 9)
$box.WordWrap = $false

$form.Controls.Add($box)
$form.Controls.Add($header)

$script:lastKey = ""
$updateUi = {
    $sLen = if (Test-Path $SpeechPath) { (Get-Item $SpeechPath).Length } else { -1 }
    $bLen = if (Test-Path $BraillePath) { (Get-Item $BraillePath).Length } else { -1 }
    $key = "$sLen|$bLen"
    if ($key -eq $script:lastKey) { return }
    $script:lastKey = $key
    $res = Invoke-LiveEval
    $header.Text = $res.Summary
    $box.Text = $res.Text
    $box.SelectionStart = 0
    $box.SelectionLength = 0
}

& $updateUi

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $PollMs
$timer.Add_Tick($updateUi)
$timer.Start()

$form.Add_FormClosed({ $timer.Stop(); $timer.Dispose() })
[System.Windows.Forms.Application]::Run($form)
