# goose-pprof

A sampling CPU profiler for [Goose](https://github.com/aardappel/goose)
programs, after Go's pprof. It shows where each thread of a program spends
its CPU time, by Goose function, with no change to the program and no
change to goose.

```
$ cd tests/programs && goose-pprof record ratio.goose
65443402756931580
ratio.goose
macos, 997 Hz: 846 samples, 860.09ms CPU in 864.72ms wall
Showing nodes accounting for 860.09ms, 100.00% of 860.09ms total
      flat   flat%    sum%        cum    cum%
  640.61ms  74.48%  74.48%   640.61ms  74.48%  spin_a
  219.48ms  25.51% 100.00%   219.48ms  25.51%  spin_b
       0us   0.00% 100.00%   860.09ms 100.00%  main
profile: ratio.gsprof  (goose-pprof top|peek|tree|folded|speedscope ratio.gsprof)
```

## Using it

```bash
goose-pprof record [flags] prog.goose [--] [args...]   # build, run, profile
goose-pprof top [-n 20] [-cum] [-threads] ratio.gsprof  # functions by flat (or cum) time
goose-pprof peek 'spin_.*' ratio.gsprof                # callers and callees
goose-pprof tree [-min 1] ratio.gsprof                 # the call tree, nodes under 1% hidden
goose-pprof diff before.gsprof after.gsprof            # what changed, by function
goose-pprof folded ratio.gsprof > ratio.folded         # flamegraph.pl, inferno, speedscope
goose-pprof speedscope ratio.gsprof > ratio.json       # open in https://www.speedscope.app
```

Every report takes `-focus re` (only stacks through a matching function)
and `-ignore re` (none through one). `record` takes:

| Flag | |
|---|---|
| `-o file` | the profile (default `<prog>.gsprof` here) |
| `-hz n` | samples a second per thread, default 997 |
| `-goose path` | the goose to build with, over `$GOOSE` and `PATH` (an IDE's external tool may have neither) |
| `-no-inline` | build the C without inlining: functions the C compiler would have folded into their callers appear on their own, at the cost of timings that differ from the real program's |
| `-work dir` | build in `dir` and keep it (the program, its samples) |
| `-q`, `-v` | no report; the build's own output |

The program's output and exit status are its own; the report goes to
stderr. `goose-pprof` finds goose by `-goose`, else as `$GOOSE`, else on `PATH`, and builds
with the C compiler goose uses (`goose toolchain`; `GOOSE_CC` chooses it):
clang or gcc on macOS and Linux, MSVC or clang on Windows. That goose can be
v2026.3 or later: every profiling check passes with v2026.3 and v2026.4
(older releases were not tried).

### In an IDE

goose-pprof runs as an external tool. In IntelliJ (Settings, Tools,
External Tools), with a `.goose` file open:

| Field | Value |
|---|---|
| Program | `/path/to/goose-pprof` |
| Arguments | `record -goose /path/to/goose $FileName$` |
| Working directory | `$FileDir$` |

The report shows in the Run window and the profile is written beside the
source; a second tool with `tree $FileNameWithoutExtension$.gsprof` (or
`top -cum`) gives the other views. `-goose` is there because a tool
started by an IDE may have neither `$GOOSE` nor goose on its `PATH`.
The Goose plugin's `profiler` branch (goose-idea 0.4.0) adds Profile beside
Run and Debug, with the report's functions linked to their definitions.

In VS Code or VSCodium, tasks in the project's `.vscode/tasks.json` (run
them with **Tasks: Run Task**, on the `.goose` file in the editor):

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "goose-pprof: profile this file",
      "type": "process",
      "command": "/path/to/goose-pprof",
      "args": ["record", "-goose", "/path/to/goose", "${file}"],
      "options": { "cwd": "${fileDirname}" },
      "problemMatcher": [],
      "presentation": { "reveal": "always", "panel": "dedicated", "clear": true }
    },
    {
      "label": "goose-pprof: call tree",
      "type": "process",
      "command": "/path/to/goose-pprof",
      "args": ["tree", "${fileBasenameNoExtension}.gsprof"],
      "options": { "cwd": "${fileDirname}" },
      "problemMatcher": [],
      "presentation": { "reveal": "always", "panel": "dedicated", "clear": true }
    },
    {
      "label": "goose-pprof: flame graph for speedscope",
      "type": "shell",
      "command": "/path/to/goose-pprof speedscope ${fileBasenameNoExtension}.gsprof > ${fileBasenameNoExtension}.speedscope.json",
      "options": { "cwd": "${fileDirname}" },
      "problemMatcher": []
    }
  ]
}
```

The third writes speedscope's JSON beside the profile; drop it onto
<https://www.speedscope.app> for a flame graph.

## What it shows

Names are Goose's: `hex::encode_long`, `geo::walk#4` (one of several
instances of a generic or an overload, by goose's own number),
`hex::encode_long [avx2]` (a `simd fn`'s AVX2 version), a thread by the
function it runs, `runtime::gs_*` for goose's runtime, and libraries'
functions with their library. Time is CPU time: each sample is weighted by
the CPU time its thread used since the last one, so a thread that waits
costs nothing and `flat` adds up to the process's CPU time.

What it does not show:

* **Inlined functions.** A function goose or the C compiler inlined has no
  frame of its own; its time is its caller's. `-no-inline` stops the C
  compiler's inlining; goose's own inliner (small and single-use
  functions, function-value blocks) still applies. MSVC inlines more
  than clang: it turns a recursion such as `f(n - 1) + 1` into a loop,
  which is why the tests record their 3:1 program with `-no-inline` on
  Windows.
* **Lines.** Profiles are by function: goose's release builds have no line
  information for their Goose source.
* **The JIT.** `record` always builds natively; `goose run` cannot link the
  sampler.

On macOS and Linux the sampler signals only threads that are running, and
makes goose's `sleep_ms` sleep on after a signal. A thread that blocks in
another call (goose-sys's `sys::poll`, a socket read without `SA_RESTART`
semantics) in the moment between that check and the signal can still see
`EINTR` there. On Windows nothing is interrupted: the sampler suspends a
thread for the 15 to 25 µs it takes to read its stack.

## How it works

`record` runs `goose build --standalone -O2` with goose-pprof itself as the
C compiler (`GOOSE_CC`). For goose's one compile-and-link command it adds
the sampler, `sampler/gsprof.c`, and builds the program with frame pointers
and without shrink-wrapping, so that every function has its frame on the
chain from its first instruction on; it also renames the runtime's `_Exit`
and `_exit`, so that the last samples are written before the program ends
(goose's exits skip `atexit`), and its `nanosleep`, so that a sleep is not
cut short by the sampler's signal. `--standalone` puts goose's runtime in
the program's C, so the runtime is built the same way.

The sampler starts from a constructor when `GSPROF_OUT` is set. A thread of
its own wakes 997 times a second, reads every other thread's CPU clock and
sends `SIGPROF` to each thread that used CPU time and is running now; the
handler walks the thread's frame pointers into a ring, which the sampler
thread writes to the file every 50 ms. goose-pprof then names every address
from the executable's own symbol table (Mach-O or ELF, read in Goose) and
from the sampler's records for libraries, and turns C names into Goose ones
(`src/names.goose`).

On Windows the sampler thread suspends each thread that used CPU time,
reads its registers and walks its stack by the x64 unwind data, so the
program needs no frame pointers; it is built with a PDB instead
(`/Z7`, `/DEBUG`; `-g` for clang). After the run goose-pprof starts the
program once more with `GSPROF_SYMBOLIZE`, and before its `main` it names
the run's addresses with DbgHelp, so that reading the PDB is not counted
in the profile or the program's time. [docs/design.md](docs/design.md) has
the details.

## Building and testing

```bash
scripts/build.sh [goose]     # build/bin/goose-pprof; goose-sys is fetched on the first build
python3 tests/run.py         # GOOSE=... selects the compiler
```

goose-pprof itself builds with goose v2026.5 or later.

On Windows, `goose build -o build\bin\goose-pprof.exe src\main.goose`, then
`python tests\run.py`.

`scripts/make_snapshot.sh [goose]` (on Windows `scripts\make_snapshot.ps1
[-Goose goose.exe]`) builds `dist/goose-pprof-<version>-<platform>/`
(`bin/goose-pprof`, this README, `LICENSE`, `docs/design.md`, `VERSION`) and its
archive, after the tests have passed through the snapshot's own tool.

`tests/run.py` builds the unit tests (the name rules, the symbol reader
against `nm`) and records the programs in `tests/programs/`, each with
known costs: two functions in a 3:1 ratio (within 5 points), two worker
threads in a 3:1 ratio, `exit(3)` and an abort after a sleep, a generic
with two instances, and a goose-crypto program whose package C is built
through the wrapper. It also checks every report and export against the profile
and the sampler's overhead (at most 8% CPU at 997 Hz).

## Platforms

* **macOS arm64** (Apple clang 21): 26 of 26. Overhead at 997 Hz is within
  the machine's run-to-run variation (0 to 2%).
* **Linux x86-64** (Ubuntu 20.04, clang 17): 26 of 26. Overhead 3.8% at
  997 Hz, 0.6% at 100 Hz.
* **Windows x64** (Windows Server 2022 on a 2-vCPU EC2 machine; MSVC
  19.44): 25 of 25 (the symbol reader's test against `nm` is not for
  Windows). Overhead 4 to 6% at 997 Hz.

## Status

0.6.0 (2026-12-27): macOS arm64, Linux x86-64 and Windows x64, on
goose-sys 1.0.0 in place of gslib and goose-crypto, released with
goose-debugger and goose-dap 0.6.0. 0.5.0 (2026-12-26) moved to gslib 1.0.0
and goose-crypto 1.0.0. 0.4.0 (2026-11-29) was 0.1.1 renumbered: goose-pprof, goose-debugger
and goose-dap share a version. 0.1.1 added `record -goose` and says why a run too short to
sample has no samples. The plan and what could come next are in
docs/design.md.
