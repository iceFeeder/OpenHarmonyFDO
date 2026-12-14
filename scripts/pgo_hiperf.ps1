<#
.SYNOPSIS
  Resumable hiperf -> AutoFDO pipeline for libunity.so and libil2cpp.so.

.DESCRIPTION
  Stages:
    Record, Dump, Extract, Pull, ConvertText, UnityAfdo, Il2CppAfdo

  A successful stage is persisted in pgo_run_state.json. If a later stage fails,
  fix the script/symbols and use -Resume; no new capture is needed.

  Examples:
    # New capture and full pipeline
    pgo_hiperf.ps1 -SymbolsSo unity.dbg.so -Il2CppSymbolsSo il2cpp.dbg.so

    # Resume the first incomplete stage using WorkDir/pgo_run_state.json
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Resume

    # Force text conversion and all later stages
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -FromStage ConvertText

    # Show saved progress without executing anything
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Status

    # Controlled sampling with an arbitrary duration
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Action Prepare
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Action Start
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Action Stop
    pgo_hiperf.ps1 -WorkDir D:\projects\pgo -Resume

  Pause/ResumeSampling are also available. Prepare starts a new run; the other
  actions load WorkDir/pgo_run_state.json. Stop finalizes perf.data and marks
  Record complete, then -Resume continues without another capture.

  The default sample frequency is 1000 Hz and call stacks are disabled. Add
  -EnableCallStack to collect dwarf when needed; this choice is saved in state.

  Non-root devices require a debuggable/profileable game package. hiperf can
  return exit code 0 after rejecting -p, so remote output files are validated.
#>
[CmdletBinding()]
param(
    [string]$Package = "com.xxx.yyy.zzz",
    [int]$Duration = 60,
    [int]$SampleFrequency = 1000,
    [switch]$EnableCallStack,
    [string]$SymbolsSo = "D:\projects\bin\cases\1211\symbol\libunity.dbg.so",
    [string]$Il2CppSymbolsSo = "D:\projects\bin\cases\1211\symbol\libil2cpp.so",
    [string]$AutofdoDir = "/mnt/d/projects/autofdo/build",
    [string]$WslDistribution = "Ubuntu",
    [string]$WorkDir = "D:\projects\bin\cases\1211",
    [string]$OutPrefix = "",
    [string]$PythonPath = "",
    [string]$LlvmReadelf = "D:\HarmonySDK\sdk\default\10\native\llvm\bin\llvm-readelf.exe",
    [string]$StateFile = "",
    [switch]$Resume,
    [switch]$Status,
    [ValidateSet("Prepare", "Start", "Pause", "ResumeSampling", "Stop")]
    [string]$Action = "",
    [ValidateSet("Record", "Dump", "Extract", "Pull", "ConvertText", "UnityAfdo", "Il2CppAfdo")]
    [string]$FromStage = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$script:Stages = @("Record", "Dump", "Extract", "Pull", "ConvertText", "UnityAfdo", "Il2CppAfdo")

function Get-HdcText([string]$Command) {
    $ErrorActionPreference = "Continue"
    return (& hdc shell $Command 2>&1 | Out-String).Trim()
}

function Get-RemoteFileSize([string]$Path) {
    $text = Get-HdcText "if [ -s $Path ]; then wc -c < $Path; else echo 0; fi"
    $bytes = 0L
    if (-not [long]::TryParse($text, [ref]$bytes)) { return 0L }
    return $bytes
}

function ToWsl([string]$WindowsPath) {
    $path = $WindowsPath -replace '\\', '/'
    if ($path -match '^([A-Za-z]):(.*)$') {
        $drive = $Matches[1].ToLower()
        $remainder = $Matches[2]
        return "/mnt/$drive$remainder"
    }
    return $path
}

function Save-RunState($Context, [string]$Path) {
    $json = $Context | ConvertTo-Json -Depth 8
    $temporary = "$Path.tmp"
    [System.IO.File]::WriteAllText(
        $temporary, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force $temporary $Path
}

function Test-StageComplete($Context, [string]$Stage) {
    if (@($Context.CompletedStages) -notcontains $Stage) { return $false }
    switch ($Stage) {
        "Pull" {
            return (Test-Path (Join-Path $Context.WorkDir "ips.txt") -PathType Leaf) -and
                   (Test-Path (Join-Path $Context.WorkDir "execseg.txt") -PathType Leaf)
        }
        "ConvertText" {
            return (Test-Path "$($Context.OutPrefix).libunity.txt" -PathType Leaf) -and
                   (Test-Path "$($Context.OutPrefix).libil2cpp.txt" -PathType Leaf)
        }
        "UnityAfdo" {
            return Test-Path "$($Context.OutPrefix).libunity.afdo" -PathType Leaf
        }
        "Il2CppAfdo" {
            return Test-Path "$($Context.OutPrefix).libil2cpp.afdo" -PathType Leaf
        }
        default { return $true }
    }
}

function Complete-Stage($Context, [string]$Stage, [string]$Path) {
    if (@($Context.CompletedStages) -notcontains $Stage) {
        $Context.CompletedStages = @($Context.CompletedStages) + $Stage
    }
    $Context.UpdatedAt = (Get-Date).ToString("o")
    Save-RunState $Context $Path
}

function Assert-SymbolFile($Context, [string]$Name, [string]$Path) {
    $ErrorActionPreference = "Continue"
    if (-not (Test-Path $Context.LlvmReadelf -PathType Leaf)) {
        throw "llvm-readelf was not found; use -LlvmReadelf: $($Context.LlvmReadelf)"
    }
    $sections = (& $Context.LlvmReadelf -S $Path 2>&1 | Out-String)
    if ($sections -notmatch '\.debug_info' -or $sections -notmatch '\.debug_line') {
        throw "$Name symbols must contain DWARF .debug_info and .debug_line. A .symtab-only file creates an empty afdo. Use an unstripped same-build output with -gline-tables-only: $Path"
    }
    $notes = (& $Context.LlvmReadelf -n $Path 2>&1 | Out-String)
    $buildId = [regex]::Match($notes, 'Build ID:\s*([0-9a-fA-F]+)').Groups[1].Value
    if ($buildId) {
        Write-Host "$Name symbols build-id: $buildId"
    } else {
        Write-Warning "$Name symbols have no readable build-id; verify they match the on-device DSO."
    }
}

function Convert-OneProfile {
    param($Context, [string]$Name, [string]$TextPath,
          [string]$SymbolPath, [string]$OutputPath, [bool]$Required)
    $ErrorActionPreference = "Continue"
    if (-not (Test-Path $TextPath -PathType Leaf)) {
        throw "$Name text profile was not generated: $TextPath"
    }
    $header = Get-Content $TextPath -TotalCount 2
    $uniqueAddresses = 0
    if ($header.Count -lt 2 -or
        -not [int]::TryParse($header[1], [ref]$uniqueAddresses)) {
        throw "invalid AutoFDO text header: $TextPath"
    }
    if ($uniqueAddresses -eq 0) {
        if ($Required) { throw "$Name has no samples in this capture" }
        Write-Warning "$Name has no samples; skipping its afdo."
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($SymbolPath)) {
        if ($Required) { throw "$Name symbols are required" }
        Write-Warning "$Name has $uniqueAddresses unique addresses, but no symbols were supplied. Use -Il2CppSymbolsSo with -Resume, or -FromStage ConvertText."
        return $false
    }

    $runScript = ToWsl (Join-Path $PSScriptRoot "run_text2afdo.sh")
    $tool = "$($Context.AutofdoDir)/create_llvm_prof"
    $output = (& wsl -d $Context.WslDistribution -e bash `
        $runScript (ToWsl $SymbolPath) (ToWsl $TextPath) (ToWsl $OutputPath) $tool `
        2>&1 | Out-String).Trim()
    $exitCode = $LASTEXITCODE
    if ($output) { Write-Host $output }
    if ($exitCode -ne 0) {
        throw "create_llvm_prof failed for $Name (exit $exitCode)"
    }
    if (-not (Test-Path $OutputPath -PathType Leaf) -or
        (Get-Item $OutputPath).Length -eq 0) {
        throw "$Name afdo was not created: $OutputPath"
    }
    return $true
}

function Resolve-TargetPid($Context) {
    $targetPid = Get-HdcText "pidof $($Context.Package)"
    if ($targetPid -notmatch '^\d+$') {
        throw "could not identify one game PID for $($Context.Package); start the game first. pidof output: $targetPid"
    }
    return $targetPid
}

function Get-CallStackArguments($Context) {
    if ($Context.EnableCallStack) { return " -s dwarf" }
    return ""
}

function Invoke-RecordStage($Context, [string]$StatePath) {
    Write-Host "[Record] locate game and capture $($Context.Duration)s ..." -ForegroundColor Cyan
    $targetPid = Resolve-TargetPid $Context
    $Context.TargetPid = $targetPid
    $Context.SamplingState = "Recording"
    $Context.StartedAt = (Get-Date).ToString("o")
    Save-RunState $Context $StatePath

    $device = $Context.DeviceRunDir
    $null = Get-HdcText "mkdir -p $device"
    if ($LASTEXITCODE -ne 0) { throw "cannot create device directory: $device" }
    # A retry must not mistake a stale file for a successful new capture.
    $null = Get-HdcText "rm -f $device/perf.data"
    $callStackArguments = Get-CallStackArguments $Context
    $recordOutput = Get-HdcText "hiperf record -e hw-cpu-cycles:u -p $targetPid --no-inherit$callStackArguments -f $($Context.SampleFrequency) -d $($Context.Duration) -o $device/perf.data"
    $recordExit = $LASTEXITCODE
    if ($recordOutput) { Write-Host $recordOutput }
    $size = Get-RemoteFileSize "$device/perf.data"
    if ($recordExit -ne 0 -or $size -le 0) {
        if ($recordOutput -match 'debug or profileable application') {
            throw "hiperf rejected the package. Install a debuggable/profileable test package; keep the same Release native libraries."
        }
        throw "hiperf record failed or produced no data (exit $recordExit, size $size). Output: $recordOutput"
    }
    $Context.SamplingState = "Completed"
    $Context.StoppedAt = (Get-Date).ToString("o")
    Save-RunState $Context $StatePath
}

function Invoke-HiperfControl([string]$Command, [string]$ExpectedOutput) {
    $output = Get-HdcText "hiperf record --control $Command"
    $exitCode = $LASTEXITCODE
    if ($output) { Write-Host $output }
    if ($exitCode -ne 0 -or $output -notmatch $ExpectedOutput) {
        throw "hiperf control '$Command' failed (exit $exitCode). Output: $output"
    }
}

function Invoke-PrepareSampling($Context, [string]$StatePath) {
    Write-Host "[Prepare] initialize controlled sampling; duration is decided by Start/Stop ..." -ForegroundColor Cyan
    $Context.TargetPid = Resolve-TargetPid $Context
    $Context.SamplingState = "Preparing"
    $Context.StartedAt = ""
    $Context.StoppedAt = ""
    $Context.CompletedStages = @($Context.CompletedStages | Where-Object { $_ -ne "Record" })

    $device = $Context.DeviceRunDir
    $null = Get-HdcText "mkdir -p $device"
    if ($LASTEXITCODE -ne 0) { throw "cannot create device directory: $device" }
    $null = Get-HdcText "rm -f $device/perf.data"

    $callStackArguments = Get-CallStackArguments $Context
    $output = Get-HdcText "hiperf record --control prepare -e hw-cpu-cycles:u -p $($Context.TargetPid) --no-inherit$callStackArguments -f $($Context.SampleFrequency) -o $device/perf.data"
    $exitCode = $LASTEXITCODE
    if ($output) { Write-Host $output }
    if ($exitCode -ne 0 -or $output -notmatch 'create control hiperf sampling success') {
        if ($output -match 'debug or profileable application') {
            throw "hiperf rejected the package. Install a debuggable/profileable test package."
        }
        throw "hiperf control prepare failed (exit $exitCode). Output: $output"
    }
    $Context.SamplingState = "Prepared"
    Save-RunState $Context $StatePath
    Write-Host "Prepared. Use -Action Start when the case enters its measurement window."
}

function Invoke-StartSampling($Context, [string]$StatePath) {
    if ($Context.SamplingState -ne "Prepared") {
        throw "Start requires Prepared state; current state is $($Context.SamplingState)"
    }
    Invoke-HiperfControl "start" "start sampling success"
    $Context.SamplingState = "Recording"
    $Context.StartedAt = (Get-Date).ToString("o")
    $Context.StoppedAt = ""
    Save-RunState $Context $StatePath
    Write-Host "Sampling started. Use -Action Stop when the case finishes."
}

function Invoke-PauseSampling($Context, [string]$StatePath) {
    if ($Context.SamplingState -ne "Recording") {
        throw "Pause requires Recording state; current state is $($Context.SamplingState)"
    }
    Invoke-HiperfControl "pause" "pause sampling success"
    $Context.SamplingState = "Paused"
    Save-RunState $Context $StatePath
}

function Invoke-ResumeSampling($Context, [string]$StatePath) {
    if ($Context.SamplingState -ne "Paused") {
        throw "ResumeSampling requires Paused state; current state is $($Context.SamplingState)"
    }
    Invoke-HiperfControl "resume" "resume sampling success"
    $Context.SamplingState = "Recording"
    Save-RunState $Context $StatePath
}

function Invoke-StopSampling($Context, [string]$StatePath) {
    if (@("Prepared", "Recording", "Paused") -notcontains $Context.SamplingState) {
        throw "Stop requires Prepared/Recording/Paused state; current state is $($Context.SamplingState)"
    }
    Invoke-HiperfControl "stop" "stop sampling success"
    $Context.SamplingState = "Stopped"
    $Context.StoppedAt = (Get-Date).ToString("o")

    $perf = "$($Context.DeviceRunDir)/perf.data"
    $size = Get-RemoteFileSize $perf
    if ($size -le 0) { throw "controlled record stopped but perf.data is empty: $perf" }
    $head = Get-HdcText "hiperf dump --head -i $perf"
    if ($LASTEXITCODE -ne 0 -or $head -notmatch 'magic:\s*PERFILE2') {
        throw "controlled record stopped, but perf.data failed header validation. Output: $head"
    }

    if ($Context.StartedAt) {
        Complete-Stage $Context "Record" $StatePath
        Write-Host "Sampling stopped and Record completed. perf.data=$size bytes."
        Write-Host "Use -Resume to continue with Dump and later stages."
    } else {
        Save-RunState $Context $StatePath
        Write-Warning "Stopped before Start; Record remains pending because no sampling window was started."
    }
}

function Invoke-DumpStage($Context) {
    Write-Host "[Dump] hiperf dump -d; no device symbols required ..." -ForegroundColor Cyan
    $device = $Context.DeviceRunDir
    $null = Get-HdcText "rm -f $device/dump.txt"
    $output = Get-HdcText "hiperf dump -d -i $device/perf.data -o $device/dump.txt"
    $exitCode = $LASTEXITCODE
    if ($output) { Write-Host $output }
    $size = Get-RemoteFileSize "$device/dump.txt"
    if ($exitCode -ne 0 -or $size -le 0) {
        throw "hiperf dump failed or produced no data (exit $exitCode, size $size). Output: $output"
    }
}

function Invoke-ExtractStage($Context) {
    Write-Host "[Extract] sample IPs and both DSOs' executable mappings ..." -ForegroundColor Cyan
    $device = $Context.DeviceRunDir
    $null = Get-HdcText "rm -f $device/ips.txt $device/execseg.txt"
    $null = Get-HdcText "grep '^  ip ' $device/dump.txt > $device/ips.txt"
    $null = Get-HdcText "grep -B4 -E 'filename .*/lib(unity|il2cpp)\.so' $device/dump.txt | grep -A4 'record mmap2' > $device/execseg.txt"
    if ((Get-RemoteFileSize "$device/ips.txt") -le 0) {
        throw "no sample IP records were extracted"
    }
    if ((Get-RemoteFileSize "$device/execseg.txt") -le 0) {
        throw "no libunity.so/libil2cpp.so mmap2 records were extracted"
    }
}

function Invoke-PullStage($Context) {
    Write-Host "[Pull] pull compact conversion inputs ..." -ForegroundColor Cyan
    $device = $Context.DeviceRunDir
    & hdc file recv "$device/ips.txt" (Join-Path $Context.WorkDir "ips.txt") | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to pull ips.txt" }
    & hdc file recv "$device/execseg.txt" (Join-Path $Context.WorkDir "execseg.txt") | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to pull execseg.txt" }
}

function Invoke-ConvertTextStage($Context) {
    Write-Host "[ConvertText] split DSOs and apply split-symbol-safe address conversion ..." -ForegroundColor Cyan
    $converter = Join-Path $PSScriptRoot "make_afdo_text.py"
    $arguments = @(
        $converter,
        (Join-Path $Context.WorkDir "ips.txt"),
        (Join-Path $Context.WorkDir "execseg.txt"),
        $Context.OutPrefix,
        "--pid", $Context.TargetPid,
        "--libunity-symbols", $Context.SymbolsSo
    )
    if ($Context.Il2CppSymbolsSo) {
        $arguments += @("--libil2cpp-symbols", $Context.Il2CppSymbolsSo)
    }
    & $Context.PythonPath @arguments
    if ($LASTEXITCODE -ne 0) { throw "make_afdo_text.py failed (exit $LASTEXITCODE)" }
}

function Invoke-UnityAfdoStage($Context) {
    Write-Host "[UnityAfdo] create libunity.afdo ..." -ForegroundColor Cyan
    $done = Convert-OneProfile $Context "libunity" `
        "$($Context.OutPrefix).libunity.txt" $Context.SymbolsSo `
        "$($Context.OutPrefix).libunity.afdo" $true
    if (-not $done) { throw "libunity conversion did not complete" }
}

function Invoke-Il2CppAfdoStage($Context) {
    Write-Host "[Il2CppAfdo] create libil2cpp.afdo ..." -ForegroundColor Cyan
    if ([string]::IsNullOrWhiteSpace($Context.Il2CppSymbolsSo)) {
        Write-Warning "libil2cpp symbols are not configured; provide -Il2CppSymbolsSo and use -Resume."
        return $false
    }
    return Convert-OneProfile $Context "libil2cpp" `
        "$($Context.OutPrefix).libil2cpp.txt" $Context.Il2CppSymbolsSo `
        "$($Context.OutPrefix).libil2cpp.afdo" $false
}

function Show-RunStatus($Context, [string]$StatePath) {
    Write-Host "State: $StatePath"
    Write-Host "WorkDir: $($Context.WorkDir)"
    Write-Host "OutPrefix: $($Context.OutPrefix)"
    Write-Host "DeviceRunDir: $($Context.DeviceRunDir)"
    Write-Host "TargetPid: $($Context.TargetPid)"
    Write-Host "SamplingState: $($Context.SamplingState)"
    $callStackMode = if ($Context.EnableCallStack) { "dwarf" } else { "none" }
    Write-Host "CallStack: $callStackMode"
    if ($Context.StartedAt) { Write-Host "StartedAt: $($Context.StartedAt)" }
    if ($Context.StoppedAt) { Write-Host "StoppedAt: $($Context.StoppedAt)" }
    foreach ($stage in $script:Stages) {
        $status = if (Test-StageComplete $Context $stage) { "done" } else { "pending" }
        Write-Host ("  {0,-12} {1}" -f $stage, $status)
    }
}

if ($Action -and ($Resume -or $FromStage -or $Status)) {
    throw "-Action cannot be combined with -Resume/-FromStage/-Status"
}
if ($Resume -and $FromStage) {
    throw "-Resume and -FromStage cannot be used together"
}
if ($Duration -le 0 -or $SampleFrequency -le 0) {
    throw "Duration and SampleFrequency must be positive"
}

$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
if (-not $StateFile) { $StateFile = Join-Path $WorkDir "pgo_run_state.json" }
$StateFile = [System.IO.Path]::GetFullPath($StateFile)
$useSavedState = $Resume -or $Status -or $FromStage -or ($Action -and $Action -ne "Prepare")
$contextProperties = @(
    "Package", "Duration", "SampleFrequency", "EnableCallStack", "SymbolsSo", "Il2CppSymbolsSo",
    "AutofdoDir", "WslDistribution", "WorkDir", "OutPrefix", "PythonPath", "LlvmReadelf"
)

if ($useSavedState) {
    if (-not (Test-Path $StateFile -PathType Leaf)) {
        throw "run state not found: $StateFile. Start a new run without -Resume/-FromStage, or pass -StateFile."
    }
    $ctx = Get-Content $StateFile -Raw | ConvertFrom-Json
    $originalSymbolsSo = $ctx.SymbolsSo
    $originalIl2CppSymbolsSo = $ctx.Il2CppSymbolsSo
    $originalOutPrefix = $ctx.OutPrefix
    foreach ($name in $contextProperties) {
        if ($PSBoundParameters.ContainsKey($name)) {
            $value = $PSBoundParameters[$name]
            if ($ctx.PSObject.Properties.Name -contains $name) {
                $ctx.$name = $value
            } else {
                $ctx | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
            }
        }
    }
} else {
    $runId = "$(Get-Date -Format 'yyyyMMdd_HHmmss_fff')_$PID"
    $ctx = [pscustomobject][ordered]@{
        Version = 3
        CreatedAt = (Get-Date).ToString("o")
        UpdatedAt = (Get-Date).ToString("o")
        Package = $Package
        Duration = $Duration
        SampleFrequency = $SampleFrequency
        EnableCallStack = [bool]$EnableCallStack
        SymbolsSo = $SymbolsSo
        Il2CppSymbolsSo = $Il2CppSymbolsSo
        AutofdoDir = $AutofdoDir
        WslDistribution = $WslDistribution
        WorkDir = $WorkDir
        OutPrefix = $OutPrefix
        PythonPath = $PythonPath
        LlvmReadelf = $LlvmReadelf
        DeviceRunDir = "/data/local/tmp/pgo/run_$runId"
        TargetPid = ""
        SamplingState = "NotStarted"
        StartedAt = ""
        StoppedAt = ""
        CompletedStages = @()
    }
}

# Backward-compatible defaults for state files created before control mode.
foreach ($name in @("StartedAt", "StoppedAt")) {
    if ($ctx.PSObject.Properties.Name -notcontains $name) {
        $ctx | Add-Member -NotePropertyName $name -NotePropertyValue "" -Force
    }
}
if ($ctx.PSObject.Properties.Name -notcontains "SamplingState") {
    $samplingState = if (@($ctx.CompletedStages) -contains "Record") { "Completed" } else { "NotStarted" }
    $ctx | Add-Member -NotePropertyName "SamplingState" -NotePropertyValue $samplingState -Force
}

if ($ctx.PSObject.Properties.Name -notcontains "EnableCallStack") {
    # State files created before this option always used -s dwarf.
    $ctx | Add-Member -NotePropertyName "EnableCallStack" -NotePropertyValue $true -Force
}

# Changing a symbol file or output prefix invalidates only the dependent stages.
# In particular, adding il2cpp symbols after an earlier skip must regenerate its text.
if ($Resume) {
    $invalidated = @()
    if ($originalSymbolsSo -ne $ctx.SymbolsSo) {
        $invalidated += @("ConvertText", "UnityAfdo")
    }
    if ($originalIl2CppSymbolsSo -ne $ctx.Il2CppSymbolsSo) {
        $invalidated += @("ConvertText", "Il2CppAfdo")
    }
    if ($originalOutPrefix -ne $ctx.OutPrefix) {
        $invalidated += @("ConvertText", "UnityAfdo", "Il2CppAfdo")
    }
    if ($invalidated.Count -gt 0) {
        $ctx.CompletedStages = @($ctx.CompletedStages | Where-Object {
            $invalidated -notcontains $_
        })
        Write-Host "Input settings changed; invalidated: $($invalidated | Select-Object -Unique)"
    }
}

$ctx.WorkDir = [System.IO.Path]::GetFullPath($ctx.WorkDir)
New-Item -ItemType Directory -Force $ctx.WorkDir | Out-Null
if (-not $ctx.OutPrefix) { $ctx.OutPrefix = Join-Path $ctx.WorkDir "swordm3d" }
$ctx.OutPrefix = [System.IO.Path]::GetFullPath($ctx.OutPrefix)
if ($ctx.SymbolsSo) { $ctx.SymbolsSo = [System.IO.Path]::GetFullPath($ctx.SymbolsSo) }
if ($ctx.Il2CppSymbolsSo) {
    $ctx.Il2CppSymbolsSo = [System.IO.Path]::GetFullPath($ctx.Il2CppSymbolsSo)
}
if ($ctx.PythonPath) { $ctx.PythonPath = [System.IO.Path]::GetFullPath($ctx.PythonPath) }
if ($ctx.LlvmReadelf) { $ctx.LlvmReadelf = [System.IO.Path]::GetFullPath($ctx.LlvmReadelf) }

if ($Status) {
    Show-RunStatus $ctx $StateFile
    return
}

if ($Action) {
    switch ($Action) {
        "Prepare" { Invoke-PrepareSampling $ctx $StateFile }
        "Start" { Invoke-StartSampling $ctx $StateFile }
        "Pause" { Invoke-PauseSampling $ctx $StateFile }
        "ResumeSampling" { Invoke-ResumeSampling $ctx $StateFile }
        "Stop" { Invoke-StopSampling $ctx $StateFile }
    }
    return
}

if ($FromStage -eq "Record") {
    # Explicitly recapturing invalidates every downstream artifact.
    $ctx.CompletedStages = @()
    $ctx.DeviceRunDir = "/data/local/tmp/pgo/run_$(Get-Date -Format 'yyyyMMdd_HHmmss_fff')_$PID"
    $ctx.SamplingState = "NotStarted"
    $ctx.StartedAt = ""
    $ctx.StoppedAt = ""
}

$stagesToRun = @()
foreach ($stage in $script:Stages) {
    if ($FromStage) {
        if ([array]::IndexOf($script:Stages, $stage) -ge
            [array]::IndexOf($script:Stages, $FromStage)) {
            $stagesToRun += $stage
        }
    } elseif ($Resume) {
        if (-not (Test-StageComplete $ctx $stage)) { $stagesToRun += $stage }
    } else {
        $stagesToRun += $stage
    }
}

if ($stagesToRun.Count -eq 0) {
    Write-Host "All stages are complete; nothing to do." -ForegroundColor Green
    Show-RunStatus $ctx $StateFile
    return
}

# Stage-specific prerequisites: Dump/Extract/Pull can run without symbols/Python/WSL.
$needsText = $stagesToRun -contains "ConvertText"
$needsUnityAfdo = $stagesToRun -contains "UnityAfdo"
$needsIl2CppAfdo = $stagesToRun -contains "Il2CppAfdo"
$needsSymbols = $needsText -or $needsUnityAfdo -or $needsIl2CppAfdo

if ($needsText) {
    $converter = Join-Path $PSScriptRoot "make_afdo_text.py"
    if (-not (Test-Path $converter -PathType Leaf)) {
        throw "make_afdo_text.py must be beside pgo_hiperf.ps1"
    }
    if (-not $ctx.PythonPath) {
        $knownPython = "C:\Users\SEASUN\AppData\Local\Programs\Python\Python314\python.exe"
        if (Test-Path $knownPython -PathType Leaf) {
            $ctx.PythonPath = $knownPython
        } else {
            $command = Get-Command python -ErrorAction SilentlyContinue
            if ($command) { $ctx.PythonPath = $command.Source } else { throw "Python was not found; use -PythonPath" }
        }
    }
    if (-not (Test-Path $ctx.PythonPath -PathType Leaf)) {
        throw "Python was not found: $($ctx.PythonPath)"
    }
}
if ($needsUnityAfdo -or $needsIl2CppAfdo) {
    $runScript = Join-Path $PSScriptRoot "run_text2afdo.sh"
    if (-not (Test-Path $runScript -PathType Leaf)) {
        throw "run_text2afdo.sh must be beside pgo_hiperf.ps1"
    }
}
if ($needsSymbols) {
    if (-not $ctx.SymbolsSo -or -not (Test-Path $ctx.SymbolsSo -PathType Leaf)) {
        throw "libunity symbols not found: $($ctx.SymbolsSo)"
    }
    Assert-SymbolFile $ctx "libunity" $ctx.SymbolsSo
    if ($ctx.Il2CppSymbolsSo) {
        if (-not (Test-Path $ctx.Il2CppSymbolsSo -PathType Leaf)) {
            throw "libil2cpp symbols not found: $($ctx.Il2CppSymbolsSo)"
        }
        Assert-SymbolFile $ctx "libil2cpp" $ctx.Il2CppSymbolsSo
    } elseif ($needsIl2CppAfdo) {
        Write-Warning "No il2cpp symbols; its text will be extracted when requested, but afdo remains pending."
    }
}

Save-RunState $ctx $StateFile
Write-Host "Stages to run: $($stagesToRun -join ', ')" -ForegroundColor Cyan
Write-Host "State file: $StateFile"

foreach ($stage in $stagesToRun) {
    switch ($stage) {
        "Record" {
            Invoke-RecordStage $ctx $StateFile
            Complete-Stage $ctx $stage $StateFile
        }
        "Dump" {
            Invoke-DumpStage $ctx
            Complete-Stage $ctx $stage $StateFile
        }
        "Extract" {
            Invoke-ExtractStage $ctx
            Complete-Stage $ctx $stage $StateFile
        }
        "Pull" {
            Invoke-PullStage $ctx
            Complete-Stage $ctx $stage $StateFile
        }
        "ConvertText" {
            Invoke-ConvertTextStage $ctx
            Complete-Stage $ctx $stage $StateFile
        }
        "UnityAfdo" {
            Invoke-UnityAfdoStage $ctx
            Complete-Stage $ctx $stage $StateFile
        }
        "Il2CppAfdo" {
            $done = Invoke-Il2CppAfdoStage $ctx
            if ($done) { Complete-Stage $ctx $stage $StateFile }
        }
    }
}

Write-Host "`nRUN FINISHED" -ForegroundColor Green
if (Test-Path "$($ctx.OutPrefix).libunity.afdo" -PathType Leaf) {
    Write-Host "libunity compile:  -fprofile-sample-use=$($ctx.OutPrefix).libunity.afdo"
}
if (Test-Path "$($ctx.OutPrefix).libil2cpp.afdo" -PathType Leaf) {
    Write-Host "libil2cpp compile: -fprofile-sample-use=$($ctx.OutPrefix).libil2cpp.afdo"
} else {
    Write-Host "libil2cpp.afdo remains pending; provide DWARF symbols and use -Resume." -ForegroundColor Yellow
}
Write-Host "State: $StateFile"
Write-Host "Device capture: $($ctx.DeviceRunDir)"
