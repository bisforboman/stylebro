#!/usr/bin/env pwsh
# Mutation testing for StyleBro's guards: each mutation breaks one guard, and the listed tests must then fail. Fails when a
# mutation survives (no test covers that guard) or no longer applies (the code changed: update its Find text).
# One file per entry, scripts/mutation/entries/<Area>/<file>-<hash>.psd1 (write it with New-Mutation.ps1, which picks the
# folder and a name no other pull request picks by accident). <Area> is the source folder: src/StyleBro.Analyzers/<Area>/
# and src/StyleBro.CodeFixes/<Area>/ -> <Area>, src/StyleBro.Migrate -> Migrate, anything else -> Common.
# Each file holds one entry: @{ File = '<path>'; Find = '<text>'; Replace = '<text>'; Tests = '<test filter>' }. Find must
# occur exactly once in File; Replace takes its place, and at least one test matching Tests (a test class, optionally
# .Method) must then fail. A mutation that survives is a guard no test covers. Add one for every new guard. An optional
# comment above the entry says what the guard is for. Entries are independent: their order doesn't matter.
#
#   ./scripts/mutation/Invoke-Mutations.ps1 [-Root <checkout>] [-Shard <i> -Shards <n>] [-OnlyFiles <paths>] [-TimeoutMinutes <n>]
# Each entry prints a line with its result and time as it finishes, and the slowest are listed at the end. One that takes longer
# than -TimeoutMinutes is stopped and fails the run as TIMED OUT, with the processes it had running: a stalled 'dotnet test'
# otherwise used up the whole job without a word (docs/decisions/2026-12-26-a-time-limit-per-mutation.md).
# -OnlyFiles (pull requests: the changed files; an array or a comma-separated list) runs only the entries whose File is
# listed or whose test class is a listed tests/ file; an empty list runs none. Guards can also break through other files (shared helpers): the full run on main
# catches those.
# -Shard/-Shards run only the entries whose index modulo n is i (0-based; CI runs the shards in parallel jobs). The stale
# check (Find must occur exactly once) is text only and always covers EVERY entry, so each shard fails on any stale one.
# The checkout must have no uncommitted changes to the mutated files: each mutation is undone with 'git checkout'.
# Locally, run it in a separate worktree (git worktree add ../stylebro-mut HEAD) so builds don't touch your working copy.
param([string]$Root = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent), [int]$Shard = 0, [int]$Shards = 1,
    [AllowEmptyCollection()][string[]]$OnlyFiles, [ValidateRange(1, 600)][int]$TimeoutMinutes = 15)
$ErrorActionPreference = 'Stop'
$env:StyleBroSelf = 'none'
. (Join-Path $PSScriptRoot 'Mutations.Common.ps1')
# Sorted by relative path (invariant culture, case-sensitive), so the entries' order, and with it each shard's share, is the same on every machine.
$dir = Join-Path $PSScriptRoot 'entries'
$files = @(Get-ChildItem $dir -Filter *.psd1 -Recurse | ForEach-Object {
    [pscustomobject]@{ Path = $_.FullName; Name = [IO.Path]::GetRelativePath($dir, $_.FullName).Replace('\', '/') }
} | Sort-Object { $_.Name } -Culture ([cultureinfo]::InvariantCulture) -CaseSensitive)
if (-not $files.Count) { throw "No mutation files in $dir." }
if (Test-Path (Join-Path $PSScriptRoot 'mutations')) {
    throw 'scripts/mutation/mutations/ holds entries in the old per-area lists: move each entry to its own file with New-Mutation.ps1.'
}
$all = @(foreach ($f in $files) {
    try { $m = Import-PowerShellDataFile $f.Path }
    catch { throw "Cannot load $($f.Name): $($_.Exception.Message)" }
    if (-not ($m.File -and $m.Find -and $null -ne $m.Replace -and $m.Tests)) { throw "$($f.Name) needs File, Find, Replace and Tests." }
    $m.Source = $f.Name; $m
})

$tests = Join-Path $Root 'tests/StyleBro.Tests'
if ($Shards -lt 1 -or $Shard -lt 0 -or $Shard -ge $Shards) { throw "Invalid shard $Shard of $Shards." }

function Get-Count($m) {
    ([regex]::Matches([IO.File]::ReadAllText((Join-Path $Root $m.File)), [regex]::Escape($m.Find))).Count
}

$stale = @(foreach ($m in $all) {
    $count = Get-Count $m
    if ($count -ne 1) { [pscustomobject]@{ Result = 'STALE'; File = $m.File; Find = $m.Find; Note = "found $count times" } }
    elseif (-not $m.Source.StartsWith(($area = Get-MutationArea $m.File) + '/')) {
        [pscustomobject]@{ Result = 'STALE'; File = $m.File; Find = $m.Find; Note = "in $($m.Source), belongs in $area/" }
    }
})
$run = $all
if ($PSBoundParameters.ContainsKey('OnlyFiles')) {
    $OnlyFiles = @($OnlyFiles | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_ })
    $classes = @($OnlyFiles | Where-Object { $_ -like 'tests/*.cs' } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
    $run = @($all | Where-Object { $_.File -in $OnlyFiles -or $_.Tests.Split('.')[0] -in $classes })
}

$mine = @(for ($i = $Shard; $i -lt $run.Count; $i += $Shards) { if ((Get-Count $run[$i]) -eq 1) { $run[$i] } })
Write-Host "SDK $(dotnet --version)"
Write-Host "Shard $Shard of ${Shards}: $($mine.Count) mutations of $($run.Count) selected, $($all.Count) in total ($($stale.Count) stale)."

if ($mine.Count) {
    dotnet build $tests -nologo -v q | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'The unmutated build fails.' }
}

# Runs 'dotnet test' with a time limit: its exit code and output, or the processes running when the limit passed. The limit
# covers the output too: a process that outlives 'dotnet test' and holds its output open would stall the read.
function Invoke-Test([string]$filter) {
    # The full path: Process.Start looks beside pwsh's own executable before PATH.
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command dotnet -CommandType Application -TotalCount 1).Source)
    $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    foreach ($a in 'test', $tests, '-nologo', '-v', 'q', '--filter', $filter) { $start.ArgumentList.Add($a) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $read = [Threading.Tasks.Task[]]@($process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync())
        $limit = [TimeSpan]::FromMinutes($TimeoutMinutes)
        if ([Threading.Tasks.Task]::WaitAll($read, $limit) -and $process.WaitForExit(60000)) {
            return [pscustomobject]@{ TimedOut = $false; ExitCode = $process.ExitCode; Output = $read[0].Result + $read[1].Result }
        }

        $running = if ($IsWindows) { Get-Process dotnet, testhost -ErrorAction Ignore | Format-Table Id, CPU, StartTime, Path | Out-String }
            else { (ps -eo pid,ppid,etime,time,stat,comm,args | Select-String '^(\s*\S+){5}\s+(dotnet|testhost|VBCSCompiler|git)' | ForEach-Object { $_.Line }) -join "`n" }
        [pscustomobject]@{ TimedOut = $true; ExitCode = -1; Output = $running }
    }
    finally {
        if (-not $process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}

$number = 0
$results = $stale + @(foreach ($m in $mine) {
    $file = Join-Path $Root $m.File
    $text = [IO.File]::ReadAllText($file)
    [IO.File]::WriteAllText($file, $text.Replace($m.Find, $m.Replace))
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $test = Invoke-Test "FullyQualifiedName~$($m.Tests)"
        $out = $test.Output
        # A filter that matches no test passes too: report it instead of calling it SURVIVED.
        $result = if ($test.TimedOut) { 'TIMED OUT' }
            elseif ($test.ExitCode -ne 0) { if ($out -match ' error CS') { 'KILLED (build)' } else { 'KILLED' } }
            elseif ($out -match 'No test matches the given testcase filter') { 'NO TESTS' } else { 'SURVIVED' }
    }
    finally {
        git -C $Root checkout -q -- $m.File
    }

    $seconds = [int]$watch.Elapsed.TotalSeconds
    $number++
    Write-Host "[$number/$($mine.Count)] $result in $seconds s: $($m.Source) ($($m.Tests))"
    if ($test.TimedOut) { Write-Host "Stopped after $TimeoutMinutes minutes. Running then (pid, parent, elapsed, CPU time, state, command):`n$out" }
    [pscustomobject]@{ Result = $result; File = $m.File; Find = $m.Find; Note = $m.Tests; Seconds = $seconds; Source = $m.Source }
})

$results | Format-Table Result, File, Find, Note -AutoSize -Wrap | Out-Host
Write-Host 'The slowest:'
$results | Where-Object { $_.Seconds -gt 0 } | Sort-Object Seconds -Descending | Select-Object -First 10 |
    ForEach-Object { Write-Host ('{0,5} s  {1} ({2})' -f $_.Seconds, $_.Source, $_.Note) }
if ($env:GITHUB_STEP_SUMMARY) {
    $title = if ($Shards -gt 1) { "### Mutation testing (shard $Shard of $Shards)" } else { '### Mutation testing' }
    $title, '', '| Result | File | Guard |', '|---|---|---|' | Add-Content $env:GITHUB_STEP_SUMMARY
    $results | ForEach-Object { "| $($_.Result) | $($_.File) | ``$($_.Find)`` |" } | Add-Content $env:GITHUB_STEP_SUMMARY
}

$bad = @($results | Where-Object { $_.Result -in 'SURVIVED', 'STALE', 'NO TESTS', 'TIMED OUT' })
if ($bad.Count) { throw "$($bad.Count) mutation(s) survived, no longer apply, ran no tests or timed out (Tests is a filter after 'FullyQualifiedName~')." }
Write-Host "All $($results.Count) mutations were caught." -ForegroundColor Green
