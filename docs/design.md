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

### The raw file

Little-endian. A header, `"GSPROF1\0"`, u32 version, u32 hz, u64 slide,
u64 image base, u64 start ns, the platform and the executable's path (each
a u32 length and bytes), then records, each a u32 tag:

| Tag | Record |
|---|---|
| 1 | a sample: u32 depth, u64 thread, u64 weight ns, u64 link register, depth u64 addresses (leaf first) |
| 2 | a library symbol: u64 address, "module\tsymbol" (from `dladdr`, once per address outside the program) |
| 3 | the end: u64 end ns, u64 samples, u64 dropped |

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
2. Windows x64 (MSVC and clang): a sampler thread with `SuspendThread`,
   `GetThreadContext` and `RtlVirtualUnwind` (no frame pointers needed),
   only threads whose CPU time grew; names from the PDB through DbgHelp in
   the process; goose-pprof as `cl` for MSVC.
3. Release: `scripts/make_snapshot.sh`, `dist/`, v0.1.0.

Later, if wanted: heap profiles (goose's runtime would need hooks), lines
(a goose patch for `#line` in optimized builds), an in-program API.
