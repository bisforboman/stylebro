# A time limit per mutation (2026-12-26)

## Question

The nightly mutation run was cancelled at its 90-minute job limit on most nights (issues #360, #364): one shard of 16
stalled, usually 11 or 3, though the same shard with the same entries took 30 to 40 minutes on other nights.
`Invoke-Mutations.ps1` printed nothing until its end, so the logs named neither the entry nor what it waited for. More
shards had been the answer three times (2026-11-08-more-mutation-shards.md). What now?

## Choices

From issue #364:

1. **More shards**: 24 or 32 at night.
2. **A longer job limit**: 120 or 150 minutes.
3. **Shards balanced by measured cost**, each entry's time logged.
4. **A time limit per entry**: a stalled one fails with its name instead of using up the shard.

## Decision

The owner chose **a time limit and a logged time per entry** (2026-12-26): choice 4 and the logging of choice 3.

- The limit is 15 minutes (`-TimeoutMinutes`). A whole test class is slow without being stuck: an entry that runs all
  of `FixOrderTests` took 225 s on 4 cores with another run beside it.
- A stopped entry is `TIMED OUT` and fails the run. It isn't counted as caught: a stall says nothing about the guard.
  The log lists the processes then running with their CPU time, which tells a loop from a wait.
- Balancing by cost can use the logged times later.

## The cause

Found the same day by running shard 11 with a process dump. `dotnet test` sets `MSBUILDENSURESTDOUTFORTASKPROCESSES=1`,
which the `dotnet` commands a test starts inherited. MSBuild then lets its worker nodes write to the command's own output,
and a node kept for reuse holds it open after the command has ended, so `FormatCommand.Capture` read on until the node
gave up (15 minutes idle by default). It happened only when no idle node was there to take the work, hence not every night. The
tests now clear the variable (tests/StyleBro.Tests/TestSdk.cs). `bro` outside `dotnet test` isn't affected.
