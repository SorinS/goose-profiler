# goose-pprof: design

## Decisions (2026-11-29)

* **The sampler is C.** Goose has no signals, callbacks or function
  pointers, so the part that interrupts a thread and reads its registers is
  a small C file, `sampler/gsprof.c`, compiled into the profiled program.
  Everything else (building, symbol tables, names, reports) is Goose.
* **A tool, not an API.** `goose-pprof record prog.goose` profiles a
  program as it is. An in-program API like Go's `runtime/pprof` could come
  later; the sampler would be the same.
* **Function level only.** goose's release builds carry no line
  information for the Goose source, and line tables would need a goose
  patch. Names come from the C symbols goose generates.
* **Own reports and exports.** `top`, `peek`, `tree` and `diff` after
  pprof's, folded stacks and speedscope JSON; not pprof's protobuf.

## Building the program

`record` runs, with `GOOSE_CC` set to goose-pprof's own executable and
`GSPROF_CC` to the compiler goose would use (`goose toolchain --json`):

```
goose build --standalone -O2 -o <work>/<stem> prog.goose
```

goose calls its C compiler for `--version` probes and for one command
that compiles and links the program's C (`-O2 prog.c -o out -lm -pthread`).
goose-pprof, run with `GSPROF_CC` set, passes the probes on and changes the
compile (`src/cc.goose`):

| Added | Why |
|---|---|
| the sampler's object, after the `.c` | the sampler |
| `-fno-omit-frame-pointer -mno-omit-leaf-frame-pointer` | every function on the frame chain |
| `-mllvm -enable-shrink-wrap=false` (clang) or `-fno-shrink-wrap` (GCC) | a function makes its frame on entry, not only on its paths that call: without it, clang ran whole loops frameless and their callers fell off the chain |
| `-D_Exit=gsprof_exit -D_exit=gsprof__exit` | goose's exits (`gs_end`: `fflush`, `_Exit`) skip `atexit`; renamed, they write the last samples first |
| `-Dnanosleep=gsprof_nanosleep` | goose's `sleep_ms` calls `nanosleep` once; a signal would end it early |
| `-fno-inline` with `-no-inline` | |

The flags are tried on the sampler first and the first set the compiler
takes is used. `--standalone` puts goose's runtime into the program's C,
so it is built with the same flags (and is not taken from goose's cache of
runtime objects, which are built without them).

On Windows goose tells MSVC from the rest by the compiler's file name, so
for MSVC `GOOSE_CC` is a copy of goose-pprof named `cl.exe` (or
`clang-cl.exe`), kept in `%TEMP%\goose-pprof-cc` so that goose's cache of
objects, which is per compiler path, lasts from one run to the next. The
x64 unwind data is always there, so no flags for frames; what is added:

| Added (MSVC; clang) | Why |
|---|---|
| `/Z7`; `-g` | debug information, for the PDB that names the addresses |
| `LINK=/DEBUG /OPT:REF /OPT:NOICF`; `-Wl,/OPT:REF,/OPT:NOICF` (clang's `-g` adds `-debug`) | the PDB. `/DEBUG` alone turns off `/OPT:REF`, which is given back; `/OPT:ICF` stays off, since it gives functions with the same machine code one address and so one name. MSVC's link reads `LINK`, which stays clear of goose's response files |
| `/D_Exit=gsprof_exit /D_exit=gsprof__exit` | as above (goose's MSVC builds use the static C runtime, so the renamed CRT declarations are plain prototypes) |
| `/Ob0`; `-fno-inline` with `-no-inline` | |

gcc (mingw) is refused on Windows: its DWARF is not what DbgHelp reads.

## The sampler

A constructor starts it when `GSPROF_OUT` names a file. It allocates a ring
of 4096 fixed-size slots (a thread id, a weight, the link register and 128
addresses each) and starts a thread that, `GSPROF_HZ` times a second (997
by default):

1. looks at every other thread's CPU time: on macOS `thread_info` on ports
   from `task_threads`, on Linux the thread's CPU clock
   (`MAKE_THREAD_CPUCLOCK`); the list of threads is taken afresh every 50 ms;
2. for each thread whose CPU time grew, adds the growth to that thread's
   pending weight and, if the thread is on a CPU now, sends it `SIGPROF`
   (`pthread_kill`, `tgkill`). A thread that ran and then blocked keeps its
   time pending, so that the signal does not interrupt a wait (a thread
   that used nearly the whole period is taken to be running without asking
   `/proc`);
3. every 50 ms writes the ready slots to the file.

The handler takes the pending weight, claims a slot and walks the frame
records (`{previous fp, return address}`) from the interrupted registers.
A frame must be aligned, above the last one and within 8 MiB of the stack
pointer, or the walk ends.

Why not a process-wide `ITIMER_PROF`: macOS delivers it at about 150 Hz and
Linux at its scheduler tick, and its samples cannot be weighted by what
each thread used. Why not suspend threads from outside (`thread_suspend`
on macOS): it cost the program 40% at 997 Hz, against a few percent for the
signal.

### Windows

Windows has no signals to send a thread, and suspending one does not
interrupt what it waits for, so the sampler thread does it all, at
`THREAD_PRIORITY_TIME_CRITICAL` (set before it first runs: Windows
Server's time slices are about 180 ms, and a program keeping every CPU
busy kept it from starting for that long):

1. every 10 ms it lists the process's threads with `NtGetNextThread`
   (a Toolhelp snapshot lists the whole machine's: 10 ms on a domain
   controller);
2. each tick (a high-resolution waitable timer) it reads every thread's
   `QueryThreadCycleTime` (`GetThreadTimes` moves in 15.6 ms steps). A
   thread is counted from 0 when it is first listed, so its first sample
   carries what it used before; the same 90% rule and pending weight as on
   Linux, and a thread pending ten ticks' worth is sampled anyway;
3. a sample is `SuspendThread`, `GetThreadContext` (which waits until the
   thread has stopped), a walk with `RtlLookupFunctionEntry` and
   `RtlVirtualUnwind` (a frame without unwind data is a leaf: its return
   address is at the stack's top) inside `__try`, then `ResumeThread`.
   Nothing in between allocates. 15 to 25 µs on the test machine with a
   CPU free, up to 400 µs when the program keeps both its vCPUs busy;
4. every 50 ms it writes the samples, with weights turned from cycles
   into ns by the TSC's rate against `QueryPerformanceCounter`, and a
   record of each module their addresses are in.

The addresses are named after the run: goose-pprof starts the program
again with `GSPROF_SYMBOLIZE=<file>`, and its constructor, before `main`,
loads each module's symbols with DbgHelp's `SymLoadModuleEx` at the base
it had in the run (under a handle that is no process, so nothing is read
from the new process's memory), names each address and appends the
records. In the run itself DbgHelp's reading of the PDB cost 45 ms.

Known hazards: a thread suspended at the moment another calls
`ExitProcess` stays suspended and the exit never ends. The runtime's
`_Exit` and `_exit` stop the sampler first, but its fault handlers'
`ExitProcess(1)` (native stack overflow, data stack overflow) do not.
And `RtlLookupFunctionEntry` takes the loader's table of unwind data,
held by a thread loading a DLL: one suspended inside `LoadLibrary` (an
extern block's first call) would hold up the sampler for good.
`GSPROF_DEBUG=1` prints the sampler's costs at the end.

### The raw file

Little-endian. A header, `"GSPROF1\0"`, u32 version, u32 hz, u64 slide,
u64 image base, u64 start ns, the platform and the executable's path (each
a u32 length and bytes), then records, each a u32 tag:

| Tag | Record |
|---|---|
| 1 | a sample: u32 depth, u64 thread, u64 weight ns, u64 link register, depth u64 addresses (leaf first) |
| 2 | a library symbol: u64 address, "module\tsymbol" (from `dladdr`, once per address outside the program; on Windows every address, the program's with the module "", added by the symbolize run) |
| 3 | the end: u64 end ns, u64 samples, u64 dropped |
| 4 | Windows, a module: u64 base, u64 size, the path |

The link register is arm64's; on x86-64 it is the word at the stack
pointer, which is the return address on a function's first instruction.

## Naming

Addresses in the program are looked up in its symbol table (`src/symbols.goose`:
Mach-O `LC_SYMTAB` entries in code sections, ELF `.symtab` `STT_FUNC`),
less the slide (macOS: dyld's; Linux, for a PIE: the base less the lowest
`PT_LOAD` address). A return address is looked up one byte back, inside
its call. The link register is put in as the caller when the leaf is a
library's (which may never make a frame), or is the program's and is in its
first instructions (before its frame), and the address is in neither the
leaf nor the next frame.

On Windows there is no symbol table to read: every address has a record
from the symbolize run, the program's own with the module "" (named by
the rules below), and the link register is 0. Frames are told apart by
their symbol, not their address, so that a function calling itself stays
two frames.

C names become Goose names by goose's naming rules (`src/names.goose`):

| C | Goose |
|---|---|
| `leaf_g` | `leaf` |
| `ns_leaf_g<n>` (n = the namespace's length) | `ns::leaf` |
| `…_g_<k>`, `…_g<n>_<k>_<j>` | `…#k`: one of several instances, goose's number |
| `…_er` | the same function (its element-run twin) |
| `…_simd1`, `…_simd2` | `… [avx2]`, `… [avx512]` |
| `main`, `main_g` | `main` (one frame when C's main calls main_g) |
| `gs_tmain_<f>` | `f`: the function a thread runs |
| `gs_…` | `runtime::gs_…` |
| anything else | itself (a package's C, a library's) |

Below `main` and a thread's function, the frames of dyld, libc, pthread
and goose's thread start are dropped. A thread is named by the outermost
function of its heaviest stack. Samples taken in the sampler's own writing
at exit are left out.

## The .gsprof file

Text, one record a line: the header (`goose-pprof 1`, `program`, `args`,
`platform`, `hz`, `duration_ns`, `samples`, `dropped`, `options`), then
`f <id> <name>\t<c symbol>\t<module>` for each function, `t <index> <name>`
for each thread, and `s <ns> <count> <thread> <id>...` for each distinct
stack (leaf first).

## Plan

0. Spike on macOS: done (2026-11-29).
1. macOS arm64 and Linux x86-64, every report, tests: done.
2. Windows x64 (MSVC and clang): done (2026-11-29).
3. Release: `scripts/make_snapshot.sh` and `.ps1`, v0.1.0: done (2026-11-29).

Later, if wanted: heap profiles (goose's runtime would need hooks), lines
(a goose patch for `#line` in optimized builds), an in-program API.
