<#
.SYNOPSIS
  Merge AutoFDO sample profiles from many independent pgo_hiperf cases.

.DESCRIPTION
  Recursively finds pgo_run_state.json files under InputRoot. For each DSO,
  includes only cases whose state marks the corresponding Afdo stage complete.
  Profiles are validated with llvm-profdata, deduplicated by content hash and
  merged separately. Writes merged profiles, merge_manifest.json and
  merge_report.txt to OutputDir.

  Existing outputs are never overwritten unless -Force is specified.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InputRoot,
    [Parameter(Mandatory = $true)]
    [string]$OutputDir,
    [string]$LlvmProfdata = "D:\HarmonySDK\sdk\default\10\native\llvm\bin\llvm-profdata.exe",
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Get-ProfileInfo([string]$Path) {
    $ErrorActionPreference = "Continue"
    $output = (& $LlvmProfdata show --sample $Path 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "llvm-profdata could not read $Path. $output"
    }
    $matches = [regex]::Matches(
        $output, '(?m)^Function: .+: (\d+), \d+, \d+ sampled lines')
    if ($matches.Count -eq 0) {
        throw "profile has no sampled functions: $Path"
    }
    $samples = 0L
    foreach ($match in $matches) {
        $samples += [long]$match.Groups[1].Value
    }
    return [pscustomobject]@{
        Functions = $matches.Count
        HeadSamples = $samples
    }
}

function Resolve-CaseProfile([string]$StateDirectory, [string]$OutPrefix, [string]$Dso) {
    $candidate = "$OutPrefix.$Dso.afdo"
    if (Test-Path $candidate -PathType Leaf) {
        return (Get-Item $candidate).FullName
    }
    # After moving a case to another machine/directory, OutPrefix may be stale.
    $local = @(Get-ChildItem $StateDirectory -File -Filter "*.$Dso.afdo")
    if ($local.Count -eq 1) {
        return $local[0].FullName
    }
    return $null
}

$InputRoot = [System.IO.Path]::GetFullPath($InputRoot)
$OutputDir = [System.IO.Path]::GetFullPath($OutputDir)
if (-not (Test-Path $InputRoot -PathType Container)) {
    throw "InputRoot does not exist: $InputRoot"
}
if (-not (Test-Path $LlvmProfdata -PathType Leaf)) {
    throw "llvm-profdata not found: $LlvmProfdata"
}

$outputPrefix = $OutputDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
$stateFiles = @(Get-ChildItem $InputRoot -Recurse -File -Filter "pgo_run_state.json" |
    Where-Object {
        -not $_.FullName.StartsWith($outputPrefix, [System.StringComparison]::OrdinalIgnoreCase)
    } | Sort-Object FullName)
if ($stateFiles.Count -eq 0) {
    throw "no pgo_run_state.json files found under $InputRoot"
}

New-Item -ItemType Directory -Force $OutputDir | Out-Null
$report = [System.Collections.Generic.List[string]]::new()
$manifestEntries = [System.Collections.Generic.List[object]]::new()
$mergedOutputs = [System.Collections.Generic.List[object]]::new()

function Add-Report([string]$Text) {
    $script:report.Add($Text)
    Write-Host $Text
}

Add-Report "InputRoot: $InputRoot"
Add-Report "State files: $($stateFiles.Count)"

foreach ($dso in @("libunity", "libil2cpp")) {
    $stage = if ($dso -eq "libunity") { "UnityAfdo" } else { "Il2CppAfdo" }
    $selected = [System.Collections.Generic.List[object]]::new()
    $seenHashes = [System.Collections.Generic.HashSet[string]]::new()

    Add-Report "`n=== $dso ==="
    foreach ($stateFile in $stateFiles) {
        $case = $stateFile.Directory.FullName
        try {
            $state = Get-Content $stateFile.FullName -Raw | ConvertFrom-Json
        } catch {
            Add-Report "SKIP invalid state: $($stateFile.FullName)`n  $($_.Exception.Message)"
            continue
        }
        if (@($state.CompletedStages) -notcontains $stage) {
            Add-Report "SKIP pending: $case"
            continue
        }

        $path = Resolve-CaseProfile $case $state.OutPrefix $dso
        if (-not $path) {
            Add-Report "SKIP missing output: $case"
            continue
        }

        $hash = (Get-FileHash $path -Algorithm SHA256).Hash
        if (-not $seenHashes.Add($hash)) {
            Add-Report "SKIP duplicate content: $path"
            continue
        }

        try {
            $info = Get-ProfileInfo $path
        } catch {
            Add-Report "SKIP invalid profile: $path`n  $($_.Exception.Message)"
            continue
        }

        $entry = [pscustomobject]@{
            Case = $case
            Dso = $dso
            Path = $path
            Sha256 = $hash
            Bytes = (Get-Item $path).Length
            Functions = $info.Functions
            HeadSamples = $info.HeadSamples
        }
        $selected.Add($entry)
        $manifestEntries.Add($entry)
        Add-Report "USE $path"
        Add-Report "    functions=$($info.Functions) headSamples=$($info.HeadSamples) sha256=$hash"
    }

    if ($selected.Count -eq 0) {
        Add-Report "No valid $dso profiles; no merged output created."
        continue
    }

    $output = Join-Path $OutputDir "merged.$dso.afdo"
    if ((Test-Path $output -PathType Leaf) -and -not $Force) {
        throw "$output already exists. Use a new OutputDir or -Force to replace it."
    }

    $arguments = @("merge", "--sample")
    $arguments += @($selected | ForEach-Object { $_.Path })
    $arguments += @("-o", $output)
    $mergeOutput = (& $LlvmProfdata @arguments 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "llvm-profdata merge failed for $dso. $mergeOutput"
    }

    $mergedInfo = Get-ProfileInfo $output
    $expectedSamples = ($selected | Measure-Object HeadSamples -Sum).Sum
    if ($mergedInfo.HeadSamples -ne $expectedSamples) {
        throw "$dso sample count mismatch after merge: expected $expectedSamples, got $($mergedInfo.HeadSamples)"
    }

    $mergedEntry = [pscustomobject]@{
        Dso = $dso
        Path = $output
        Sha256 = (Get-FileHash $output -Algorithm SHA256).Hash
        Bytes = (Get-Item $output).Length
        Functions = $mergedInfo.Functions
        HeadSamples = $mergedInfo.HeadSamples
        InputProfiles = $selected.Count
    }
    $mergedOutputs.Add($mergedEntry)
    Add-Report "MERGED $output"
    Add-Report "    inputProfiles=$($selected.Count) functions=$($mergedInfo.Functions) headSamples=$($mergedInfo.HeadSamples)"
}

if ($mergedOutputs.Count -eq 0) {
    throw "no profiles were merged"
}

$manifest = [pscustomobject][ordered]@{
    CreatedAt = (Get-Date).ToString("o")
    InputRoot = $InputRoot
    OutputDir = $OutputDir
    LlvmProfdata = $LlvmProfdata
    Inputs = $manifestEntries
    Outputs = $mergedOutputs
}
$manifestPath = Join-Path $OutputDir "merge_manifest.json"
$reportPath = Join-Path $OutputDir "merge_report.txt"
[System.IO.File]::WriteAllText(
    $manifestPath, ($manifest | ConvertTo-Json -Depth 8),
    (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllLines($reportPath, $report.ToArray(), (New-Object System.Text.UTF8Encoding($false)))

Write-Host "`nMERGE FINISHED" -ForegroundColor Green
Write-Host "Manifest: $manifestPath"
Write-Host "Report:   $reportPath"
foreach ($output in $mergedOutputs) {
    Write-Host "$($output.Dso): $($output.Path)"
}
