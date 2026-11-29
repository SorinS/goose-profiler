/* gsprof: the sampler goose-pprof links into a program it profiles.
 *
 * It does nothing unless GSPROF_OUT names a file. Then a constructor starts
 * a sampler thread that wakes GSPROF_HZ times a second (997 by default),
 * looks at every other thread's CPU time, and takes a stack of each thread
 * that ran since the last look, weighted by the CPU time it used:
 *   macOS and Linux  send the thread SIGPROF (pthread_kill, tgkill), and
 *            the handler walks the thread's own frame pointers. Suspending
 *            the thread from outside (thread_suspend) cost macOS programs
 *            40% at 997 Hz, against a few percent for the signal;
 *   Windows  SuspendThread, GetThreadContext and the x64 unwind data
 *            (RtlVirtualUnwind), from the sampler thread itself.
 * A process-wide ITIMER_PROF would be simpler, but macOS delivers it at
 * about 150 Hz and Linux at its scheduler tick, and its samples could not
 * be weighted by what each thread used.
 *
 * Stacks go into a ring of fixed-size slots, which the sampler thread
 * drains to the file every 50 ms. goose-pprof compiles the program with
 * frame pointers kept and with _Exit and _exit renamed to gsprof_exit and
 * gsprof__exit, so that the runtime's exits (which skip atexit handlers)
 * write the last samples first, and nanosleep to gsprof_nanosleep, which
 * sleeps on after a signal. This file is compiled without the renames.
 *
 * The file (little-endian):
 *   header  "GSPROF1\0", u32 version, u32 hz, u64 slide, u64 image base,
 *           u64 start ns, str platform, str executable
 *   then records, each a u32 tag:
 *     1 sample   u32 depth, u64 thread, u64 weight ns, u64 lr,
 *                u64 pc[depth]  (leaf first)
 *     2 symbol   u64 pc, str "module\tsymbol"  (PCs outside the program;
 *                on Windows every PC, the program's with the module "")
 *     3 end      u64 end ns, u64 samples, u64 dropped
 *     4 module   u64 base, u64 size, str path  (Windows: each module a
 *                sample's PCs are in, for gsprof_symbolize)
 *   where str is a u32 length and the bytes.
 * slide is what was added to the program's link-time addresses (ASLR); on
 * Linux it is 0 and goose-pprof works it out from the base and the ELF.
 * lr is the arm64 link register, or on x86-64 the word at the stack
 * pointer: where a function that has not made its frame (yet) returns to.
 * goose-pprof decides whether it is a frame.
 */

#if defined(_WIN32)

/* Windows x64. The sampler thread does everything: every 10 ms it lists
 * the process's threads (NtGetNextThread); each tick it reads their cycle
 * counts (QueryThreadCycleTime: GetThreadTimes moves in 15.6 ms steps) and
 * takes a stack of each thread that used CPU time, with SuspendThread,
 * GetThreadContext and the x64 unwind data (RtlVirtualUnwind), so no frame
 * pointers are needed; and every 50 ms it writes the samples and a record
 * of each module their addresses are in. Weights are counted in cycles and
 * written in ns, by the TSC's rate measured against QueryPerformanceCounter.
 * The addresses are named after the run: goose-pprof starts the program
 * again with GSPROF_SYMBOLIZE, and DbgHelp reads the PDB (goose-pprof links
 * with /DEBUG) and the libraries' exports then, not at the program's cost.
 *
 * While a thread is suspended the sampler only reads registers and stack
 * and writes to its own memory: nothing that takes the heap's lock. The
 * one lock it may wait on is the table of unwind data that
 * RtlLookupFunctionEntry reads, which a thread loading a DLL holds; no
 * goose program loads one while it runs but through an extern block's
 * first call. A thread suspended at the moment another calls ExitProcess
 * stays suspended, and the process with it: the runtime's exits (_Exit,
 * _exit) stop the sampler first, but its fault handlers' ExitProcess(1)
 * does not. Weights of threads that used less than 90% of a tick stay
 * pending until a tick they use (the stack of a thread that ran and then
 * blocked shows its wait), or until they come to ten ticks. lr is 0.
 * GSPROF_DEBUG prints the sampler's own costs at the end. */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
#include <dbghelp.h>
#include <intrin.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

#define GSPROF_DEPTH 128
#define GSPROF_SLOTS 4096
#define GSPROF_THREADS 1024

typedef struct {
    uint32_t depth;
    uint64_t thread;
    uint64_t weight;    /* cycles until written */
    uint64_t pc[GSPROF_DEPTH];
} gsprof_slot;

typedef struct {
    DWORD id;
    HANDLE h;
    uint64_t cycles;    /* at the last look */
    uint64_t pending;   /* cycles not yet in a sample */
    uint64_t listed;    /* the listing that last saw it */
    uint64_t first, sum, taken;   /* GSPROF_DEBUG */
} gsprof_thread;

static gsprof_slot *gsprof_ring;
static int gsprof_nslots;
static uint64_t gsprof_dropped, gsprof_samples;
static volatile LONG gsprof_on;
static HANDLE gsprof_file = INVALID_HANDLE_VALUE;
static HANDLE gsprof_worker;
static CRITICAL_SECTION gsprof_lock;
static int gsprof_hz;
static uint64_t gsprof_base;
static gsprof_thread gsprof_threads[GSPROF_THREADS];
static int gsprof_nthreads;
static uint64_t gsprof_listing;
static LARGE_INTEGER gsprof_qpf;
static uint64_t gsprof_tsc0, gsprof_qpc0;

static uint64_t gsprof_qpc(void) {
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (uint64_t)c.QuadPart;
}

static uint64_t gsprof_now(void) {
    uint64_t c = gsprof_qpc(), f = (uint64_t)gsprof_qpf.QuadPart;
    return c / f * 1000000000u + c % f * 1000000000u / f;
}

/* Nanoseconds a cycle, from the TSC's run against QPC since the start. */
static double gsprof_ns_per_cycle(void) {
    uint64_t tsc = __rdtsc(), qpc = gsprof_qpc();
    if (tsc <= gsprof_tsc0 || qpc <= gsprof_qpc0) return 0;
    return (double)(qpc - gsprof_qpc0) * 1e9 / (double)gsprof_qpf.QuadPart / (double)(tsc - gsprof_tsc0);
}

static void gsprof_put(const void *p, size_t n) {
    const char *c = (const char *)p;
    while (n > 0) {
        DWORD w = 0;
        if (!WriteFile(gsprof_file, c, (DWORD)(n > (1u << 30) ? (1u << 30) : n), &w, NULL) || w == 0) return;
        c += w;
        n -= w;
    }
}
static void gsprof_u32(uint32_t v) { gsprof_put(&v, 4); }
static void gsprof_u64(uint64_t v) { gsprof_put(&v, 8); }
static void gsprof_str(const char *s) {
    uint32_t n = s ? (uint32_t)strlen(s) : 0;
    gsprof_u32(n);
    gsprof_put(s, n);
}

/* The modules the samples' addresses are in, each recorded once (tag 4):
 * goose-pprof names the addresses after the run (gsprof_symbolize), so
 * that DbgHelp's reading of the PDB is not the program's cost. */
#define GSPROF_MODULES 256
static uint64_t gsprof_mod_lo[GSPROF_MODULES], gsprof_mod_hi[GSPROF_MODULES];
static int gsprof_nmods;
static size_t gsprof_mod_name[GSPROF_MODULES];   /* gsprof_symbolize: its record's path */

static void gsprof_module(uint64_t pc) {
    for (int i = 0; i < gsprof_nmods; i++)
        if (pc >= gsprof_mod_lo[i] && pc < gsprof_mod_hi[i]) return;
    HMODULE mod = NULL;
    if (gsprof_nmods == GSPROF_MODULES ||
        !GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                            (LPCSTR)(uintptr_t)pc, &mod))
        return;
    const IMAGE_DOS_HEADER *dos = (const IMAGE_DOS_HEADER *)mod;
    const IMAGE_NT_HEADERS64 *nt = (const IMAGE_NT_HEADERS64 *)((const char *)mod + dos->e_lfanew);
    uint64_t lo = (uint64_t)(uintptr_t)mod, size = nt->OptionalHeader.SizeOfImage;
    char path[MAX_PATH * 2];
    DWORD n = GetModuleFileNameA(mod, path, sizeof path);
    path[n < sizeof path ? n : 0] = 0;
    gsprof_mod_lo[gsprof_nmods] = lo;
    gsprof_mod_hi[gsprof_nmods++] = lo + size;
    gsprof_u32(4);
    gsprof_u64(lo);
    gsprof_u64(size);
    gsprof_str(path);
}

/* Writes the samples taken since the last drain. Under gsprof_lock. */
static void gsprof_drain(void) {
    if (gsprof_file == INVALID_HANDLE_VALUE) { gsprof_nslots = 0; return; }
    double scale = gsprof_ns_per_cycle();
    for (int i = 0; i < gsprof_nslots; i++) {
        gsprof_slot *s = &gsprof_ring[i];
        for (uint32_t j = 0; j < s->depth; j++) gsprof_module(s->pc[j]);
        gsprof_u32(1);
        gsprof_u32(s->depth);
        gsprof_u64(s->thread);
        gsprof_u64((uint64_t)((double)s->weight * scale + 0.5));
        gsprof_u64(0);
        gsprof_put(s->pc, 8u * s->depth);
        gsprof_samples++;
    }
    gsprof_nslots = 0;
}

/* DbgHelp, loaded only to name: the program links nothing more. */
typedef DWORD(WINAPI *gsprof_SymSetOptions)(DWORD);
typedef BOOL(WINAPI *gsprof_SymInitialize)(HANDLE, PCSTR, BOOL);
typedef DWORD64(WINAPI *gsprof_SymLoadModuleEx)(HANDLE, HANDLE, PCSTR, PCSTR, DWORD64, DWORD, PMODLOAD_DATA, DWORD);
typedef BOOL(WINAPI *gsprof_SymFromAddr)(HANDLE, DWORD64, PDWORD64, PSYMBOL_INFO);

static uint32_t gsprof_le32(const unsigned char *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t gsprof_le64(const unsigned char *p) { uint64_t v; memcpy(&v, p, 8); return v; }

/* GSPROF_SYMBOLIZE: the program started again by goose-pprof, before its
 * main, to name the addresses of a run's file and add a symbol record
 * (tag 2, "module\tsymbol", the module "" for the program) for each. The
 * modules are loaded from their files at the addresses they had in the
 * run, under a DbgHelp handle that is not a process, so that nothing is
 * read from this process's own memory. A return address (not a leaf) is
 * named one byte back, inside its call; the record keeps the address as
 * sampled. Returns the exit code. */
static int gsprof_symbolize(const char *path) {
    HANDLE f = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) return 2;
    LARGE_INTEGER size;
    if (!GetFileSizeEx(f, &size) || size.QuadPart < 48) { CloseHandle(f); return 2; }
    size_t n = (size_t)size.QuadPart;
    unsigned char *raw = (unsigned char *)malloc(n);
    DWORD got = 0;
    size_t have = 0;
    while (raw && have < n && ReadFile(f, raw + have, (DWORD)(n - have > (1u << 30) ? (1u << 30) : n - have), &got, NULL) &&
           got > 0)
        have += got;
    if (!raw || have != n || memcmp(raw, "GSPROF1", 8) != 0) { CloseHandle(f); return 2; }
    uint64_t image = gsprof_le64(raw + 24);
    size_t o = 40;
    o += 4 + gsprof_le32(raw + o);
    o += 4 + gsprof_le32(raw + o);
    size_t records = o;

    HMODULE dh = LoadLibraryA("dbghelp.dll");
    gsprof_SymSetOptions set = dh ? (gsprof_SymSetOptions)(void *)GetProcAddress(dh, "SymSetOptions") : NULL;
    gsprof_SymInitialize init = dh ? (gsprof_SymInitialize)(void *)GetProcAddress(dh, "SymInitialize") : NULL;
    gsprof_SymLoadModuleEx load = dh ? (gsprof_SymLoadModuleEx)(void *)GetProcAddress(dh, "SymLoadModuleEx") : NULL;
    gsprof_SymFromAddr from = dh ? (gsprof_SymFromAddr)(void *)GetProcAddress(dh, "SymFromAddr") : NULL;
    HANDLE sh = (HANDLE)(uintptr_t)0x9500f;
    int named = 0;
    if (set && init && load && from) {
        set(SYMOPT_UNDNAME | SYMOPT_DEFERRED_LOADS | SYMOPT_FAIL_CRITICAL_ERRORS | SYMOPT_NO_PROMPTS);
        /* The executable's directory alone: _NT_SYMBOL_PATH could name a
         * symbol server. */
        char dir[MAX_PATH];
        DWORD k = GetModuleFileNameA(NULL, dir, MAX_PATH);
        while (k > 0 && dir[k - 1] != '\\' && dir[k - 1] != '/') k--;
        dir[k] = 0;
        named = init(sh, dir, FALSE);
    }

    /* The modules, loaded as they were; how many addresses there are. */
    size_t pcs = 0;
    for (o = records; o + 4 <= n;) {
        uint32_t tag = gsprof_le32(raw + o);
        if (tag == 1 && o + 32 <= n) {
            pcs += gsprof_le32(raw + o + 4);
            o += 32 + 8 * (size_t)gsprof_le32(raw + o + 4);
        } else if (tag == 2 && o + 16 <= n) {
            o += 16 + gsprof_le32(raw + o + 12);
        } else if (tag == 3) {
            o += 28;
        } else if (tag == 4 && o + 24 <= n) {
            uint32_t len = gsprof_le32(raw + o + 20);
            if (o + 24 + len > n) break;
            if (gsprof_nmods < GSPROF_MODULES) {
                gsprof_mod_name[gsprof_nmods] = o + 20;
                gsprof_mod_lo[gsprof_nmods] = gsprof_le64(raw + o + 4);
                gsprof_mod_hi[gsprof_nmods++] = gsprof_le64(raw + o + 4) + gsprof_le64(raw + o + 12);
            }
            if (named) {
                char mp[MAX_PATH * 2];
                size_t m = len < sizeof mp - 1 ? len : sizeof mp - 1;
                memcpy(mp, raw + o + 24, m);
                mp[m] = 0;
                load(sh, NULL, mp, NULL, gsprof_le64(raw + o + 4), (DWORD)gsprof_le64(raw + o + 12), NULL, 0);
            }
            o += 24 + len;
        } else {
            break;
        }
    }
    size_t cap = 64;
    while (cap < 2 * pcs + 16) cap *= 2;
    uint64_t *seen = (uint64_t *)calloc(cap, sizeof(uint64_t));
    if (!seen) { CloseHandle(f); return 2; }

    SetFilePointer(f, 0, NULL, FILE_END);
    gsprof_file = f;
    for (o = records; o + 4 <= n;) {
        uint32_t tag = gsprof_le32(raw + o);
        if (tag != 1) {
            if (tag == 2) o += 16 + gsprof_le32(raw + o + 12);
            else if (tag == 3) o += 28;
            else if (tag == 4) o += 24 + gsprof_le32(raw + o + 20);
            else break;
            continue;
        }
        uint32_t depth = gsprof_le32(raw + o + 4);
        if (o + 32 + 8 * (size_t)depth > n) break;
        for (uint32_t j = 0; j < depth; j++) {
            uint64_t pc = gsprof_le64(raw + o + 32 + 8 * (size_t)j);
            size_t h = (size_t)((pc * 0x9e3779b97f4a7c15ull) >> 20) & (cap - 1);
            while (seen[h] != 0 && seen[h] != pc) h = (h + 1) & (cap - 1);
            if (seen[h] == pc) continue;
            seen[h] = pc;
            uint64_t at = j == 0 ? pc : pc - 1;
            char buf[512];
            size_t m = 0;
            int mi = 0;
            while (mi < gsprof_nmods && !(at >= gsprof_mod_lo[mi] && at < gsprof_mod_hi[mi])) mi++;
            if (mi == gsprof_nmods) {
                buf[m++] = '?';
            } else if (gsprof_mod_lo[mi] != image) {
                /* The module's file name, from its record. */
                uint32_t len = gsprof_le32(raw + gsprof_mod_name[mi]);
                const char *s = (const char *)raw + gsprof_mod_name[mi] + 4, *b = s + len;
                while (b > s && b[-1] != '\\' && b[-1] != '/') b--;
                m = (size_t)(s + len - b);
                if (m > 200) m = 200;
                memcpy(buf, b, m);
            }
            buf[m++] = '\t';
            const char *sym = "?";
            union { SYMBOL_INFO info; char space[sizeof(SYMBOL_INFO) + 256]; } u;
            if (named) {
                memset(&u.info, 0, sizeof u.info);
                u.info.SizeOfStruct = sizeof(SYMBOL_INFO);
                u.info.MaxNameLen = 255;
                DWORD64 off = 0;
                if (from(sh, at, &off, &u.info)) sym = u.info.Name;
            }
            size_t k = strlen(sym);
            if (k > sizeof buf - m - 1) k = sizeof buf - m - 1;
            memcpy(buf + m, sym, k);
            buf[m + k] = 0;
            gsprof_u32(2);
            gsprof_u64(pc);
            gsprof_str(buf);
        }
        o += 32 + 8 * (size_t)depth;
    }
    CloseHandle(f);
    gsprof_file = INVALID_HANDLE_VALUE;
    return named ? 0 : 3;
}

/* The unwind from a suspended thread's registers, leaf first. A frame
 * without unwind data is a leaf that has not moved the stack pointer: its
 * return address is the word at the stack's top. */
static void gsprof_unwind(CONTEXT *ctx, uint64_t *pc, uint32_t *depth) {
    uint32_t d = 0;
    uint64_t lo = ctx->Rsp, hi = lo + (8u << 20);
    while (d < GSPROF_DEPTH && ctx->Rip != 0) {
        pc[d++] = ctx->Rip;
        *depth = d;
        DWORD64 image = 0;
        PRUNTIME_FUNCTION f = RtlLookupFunctionEntry(ctx->Rip, &image, NULL);
        if (f) {
            PVOID data = NULL;
            DWORD64 frame = 0;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, ctx->Rip, f, ctx, &data, &frame, NULL);
        } else {
            if (ctx->Rsp < lo || ctx->Rsp + 8 > hi || (ctx->Rsp & 7)) break;
            ctx->Rip = *(const DWORD64 *)(uintptr_t)ctx->Rsp;
            ctx->Rsp += 8;
        }
        if (ctx->Rsp < lo || ctx->Rsp >= hi) break;
    }
}

/* The frames read before a fault, if the unwind data led astray. */
static uint64_t gsprof_faults;
/* For GSPROF_DEBUG: suspends and contexts that failed, ticks, cycles seen. */
static uint64_t gsprof_stat[4];
static double gsprof_timing[6];   /* ns: tick work, waits, listing; listings; draining; samples' suspension */
static int gsprof_debug;
static uint32_t gsprof_unwind_guarded(CONTEXT *ctx, uint64_t *pc) {
    uint32_t d = 0;
#if defined(_MSC_VER)
    __try {
        gsprof_unwind(ctx, pc, &d);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gsprof_faults++;
    }
#else
    gsprof_unwind(ctx, pc, &d);
#endif
    return d;
}

/* One stack of thread t, weighing w cycles. */
static void gsprof_sample(gsprof_thread *t, uint64_t w) {
    if (gsprof_nslots >= GSPROF_SLOTS) { gsprof_dropped++; return; }
    gsprof_slot *s = &gsprof_ring[gsprof_nslots];
    uint64_t s0 = gsprof_now();
    if (SuspendThread(t->h) == (DWORD)-1) { gsprof_stat[0]++; return; }
    CONTEXT ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.ContextFlags = CONTEXT_CONTROL | CONTEXT_INTEGER;
    /* GetThreadContext waits until the thread has stopped. */
    int got = GetThreadContext(t->h, &ctx);
    uint32_t d = got ? gsprof_unwind_guarded(&ctx, s->pc) : 0;
    ResumeThread(t->h);
    gsprof_timing[5] += (double)(gsprof_now() - s0);
    if (!got) gsprof_stat[1]++;
    if (d == 0) return;
    s->depth = d;
    s->thread = t->id;
    s->weight = w;
    gsprof_nslots++;
    t->taken++;
}

/* Marks thread id as in the process now, adding it (with handle h, or one
 * opened for it) if it is new. Takes h, closing it if it is not kept. */
#define GSPROF_ACCESS (THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_LIMITED_INFORMATION)
static void gsprof_seen_thread(DWORD id, HANDLE h) {
    int i = 0;
    while (i < gsprof_nthreads && gsprof_threads[i].id != id) i++;
    if (i == gsprof_nthreads) {
        if (i == GSPROF_THREADS) { if (h) CloseHandle(h); return; }
        if (!h) h = OpenThread(GSPROF_ACCESS, FALSE, id);
        if (!h) return;
        gsprof_threads[i].id = id;
        gsprof_threads[i].h = h;
        gsprof_threads[i].pending = 0;
        /* From 0: what it used before it was listed is in its first
         * sample, so that the samples add up to the process's time. */
        gsprof_threads[i].cycles = 0;
        ULONG64 c = 0;
        QueryThreadCycleTime(h, &c);
        gsprof_threads[i].first = c;
        gsprof_threads[i].sum = 0;
        gsprof_threads[i].taken = 0;
        gsprof_nthreads++;
    } else if (h) {
        CloseHandle(h);
    }
    gsprof_threads[i].listed = gsprof_listing;
}

/* ntdll's NtGetNextThread walks this process's threads alone; Toolhelp
 * snapshots every thread of the machine, which on a busy one took 10 ms. */
typedef LONG(NTAPI *gsprof_NtGetNextThread)(HANDLE, HANDLE, ACCESS_MASK, ULONG, ULONG, PHANDLE);
static gsprof_NtGetNextThread gsprof_next_thread;

/* The other threads of the process: new ones opened, gone ones closed. */
static void gsprof_list(void) {
    gsprof_listing++;
    DWORD self = GetCurrentThreadId();
    if (gsprof_next_thread) {
        HANDLE h = NULL, next = NULL;
        while (gsprof_next_thread(GetCurrentProcess(), h, GSPROF_ACCESS, 0, 0, &next) >= 0) {
            if (h) CloseHandle(h);
            h = next;
            DWORD id = GetThreadId(h);
            int known = 0;
            for (int i = 0; i < gsprof_nthreads && !known; i++)
                if (gsprof_threads[i].id == id) { gsprof_threads[i].listed = gsprof_listing; known = 1; }
            if (id != self && !known) {
                /* The walk closes its handles as it goes: keep a copy. */
                HANDLE mine = NULL;
                DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &mine, 0, FALSE,
                                DUPLICATE_SAME_ACCESS);
                if (mine) gsprof_seen_thread(id, mine);
            }
        }
        if (h) CloseHandle(h);
    } else {
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if (snap == INVALID_HANDLE_VALUE) return;
        DWORD pid = GetCurrentProcessId();
        THREADENTRY32 te;
        te.dwSize = sizeof te;
        for (BOOL ok = Thread32First(snap, &te); ok; ok = Thread32Next(snap, &te))
            if (te.th32OwnerProcessID == pid && te.th32ThreadID != self) gsprof_seen_thread(te.th32ThreadID, NULL);
        CloseHandle(snap);
    }
    for (int i = 0; i < gsprof_nthreads;) {
        if (gsprof_threads[i].listed == gsprof_listing) { i++; continue; }
        if (gsprof_debug)
            fprintf(stderr, "gsprof: thread %lu gone: first %llu, sum %llu, last %llu, %llu samples\n",
                    (unsigned long)gsprof_threads[i].id, (unsigned long long)gsprof_threads[i].first,
                    (unsigned long long)gsprof_threads[i].sum, (unsigned long long)gsprof_threads[i].cycles,
                    (unsigned long long)gsprof_threads[i].taken);
        CloseHandle(gsprof_threads[i].h);
        gsprof_threads[i] = gsprof_threads[--gsprof_nthreads];
    }
}

/* One look at every other thread. */
static void gsprof_tick(uint64_t period) {
    gsprof_stat[2]++;
    for (int i = 0; i < gsprof_nthreads; i++) {
        gsprof_thread *t = &gsprof_threads[i];
        ULONG64 c = 0;
        if (!QueryThreadCycleTime(t->h, &c) || c <= t->cycles) continue;
        uint64_t used = c - t->cycles;
        gsprof_stat[3] += used;
        t->cycles = c;
        t->pending += used;
        t->sum += used;
        if (used * 10 >= period * 9 || t->pending >= period * 10) {
            uint64_t w = t->pending;
            t->pending = 0;
            gsprof_sample(t, w);
        }
    }
}

static DWORD WINAPI gsprof_sampler(LPVOID arg) {
    (void)arg;
    HANDLE timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (!timer) timer = CreateWaitableTimerW(NULL, FALSE, NULL);
    uint64_t period = 1000000000u / (uint64_t)gsprof_hz;
    uint64_t next = gsprof_now() + period, last_list = 0, last_drain = gsprof_now();
    uint64_t last_tsc = __rdtsc();
    while (gsprof_on) {
        uint64_t now = gsprof_now();
        if (next > now) {
            LARGE_INTEGER due;
            due.QuadPart = -(LONGLONG)((next - now + 99) / 100);
            if (timer && SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE)) WaitForSingleObject(timer, INFINITE);
            else Sleep((DWORD)((next - now) / 1000000u));
        }
        uint64_t woke = gsprof_now();
        gsprof_timing[1] += (double)(woke - now);
        next += period;
        if (next < gsprof_now()) next = gsprof_now() + period;
        EnterCriticalSection(&gsprof_lock);
        if (gsprof_on) {
            if (gsprof_now() - last_list > 10000000u) {
                uint64_t l0 = gsprof_now();
                gsprof_list();
                last_list = gsprof_now();
                gsprof_timing[2] += (double)(last_list - l0);
                gsprof_timing[3] += 1;
            }
            uint64_t tsc = __rdtsc();
            gsprof_tick(tsc - last_tsc);
            last_tsc = tsc;
            if (gsprof_now() - last_drain > 50000000u) {
                uint64_t d0 = gsprof_now();
                gsprof_drain();
                last_drain = gsprof_now();
                gsprof_timing[4] += (double)(last_drain - d0);
            }
        }
        LeaveCriticalSection(&gsprof_lock);
        gsprof_timing[0] += (double)(gsprof_now() - woke);
    }
    if (timer) CloseHandle(timer);
    return 0;
}

/* Stops sampling, writes what is left and the end record. Safe to call
 * more than once: only the first does anything. */
static void gsprof_finish(void) {
    if (InterlockedCompareExchange(&gsprof_on, 0, 1) != 1) return;
    /* The sampler thread ends its tick and stops; DbgHelp is not for two
     * threads at once. */
    if (gsprof_worker && GetCurrentThreadId() != GetThreadId(gsprof_worker))
        WaitForSingleObject(gsprof_worker, 2000);
    EnterCriticalSection(&gsprof_lock);
    gsprof_drain();
    if (gsprof_file != INVALID_HANDLE_VALUE) {
        gsprof_u32(3);
        gsprof_u64(gsprof_now());
        gsprof_u64(gsprof_samples);
        gsprof_u64(gsprof_dropped);
        CloseHandle(gsprof_file);
        gsprof_file = INVALID_HANDLE_VALUE;
    }
    LeaveCriticalSection(&gsprof_lock);
    if (gsprof_debug) {
        double secs = (double)(gsprof_qpc() - gsprof_qpc0) / (double)gsprof_qpf.QuadPart;
        fprintf(stderr, "gsprof: %.0f ticks/s, %llu samples, %llu dropped, %llu suspend and %llu context failures, "
                        "%llu faults, %.1f ms of cycles seen, %.3f ns/cycle\n",
                (double)gsprof_stat[2] / secs, (unsigned long long)gsprof_samples,
                (unsigned long long)gsprof_dropped, (unsigned long long)gsprof_stat[0],
                (unsigned long long)gsprof_stat[1], (unsigned long long)gsprof_faults,
                (double)gsprof_stat[3] * gsprof_ns_per_cycle() / 1e6, gsprof_ns_per_cycle());
        for (int i = 0; i < gsprof_nthreads; i++) {
            ULONG64 c = 0;
            FILETIME a, b, k, u;
            QueryThreadCycleTime(gsprof_threads[i].h, &c);
            uint64_t ns = 0;
            if (GetThreadTimes(gsprof_threads[i].h, &a, &b, &k, &u))
                ns = ((((uint64_t)k.dwHighDateTime << 32) | k.dwLowDateTime) +
                      (((uint64_t)u.dwHighDateTime << 32) | u.dwLowDateTime)) * 100;
            fprintf(stderr, "gsprof: thread %lu: %llu cycles now, first %llu, sum %llu, last %llu, %llu samples, "
                            "%.1f ms by GetThreadTimes\n",
                    (unsigned long)gsprof_threads[i].id, (unsigned long long)c,
                    (unsigned long long)gsprof_threads[i].first, (unsigned long long)gsprof_threads[i].sum,
                    (unsigned long long)gsprof_threads[i].cycles, (unsigned long long)gsprof_threads[i].taken,
                    (double)ns / 1e6);
        }
        fprintf(stderr, "gsprof: draining %.1f ms in all, %.1f us a sample suspended\n", gsprof_timing[4] / 1e6,
                gsprof_samples ? gsprof_timing[5] / 1e3 / (double)gsprof_samples : 0);
        fprintf(stderr, "gsprof: tick work %.1f us, waits %.1f us on average, listing %.1f us\n",
                gsprof_stat[2] ? gsprof_timing[0] / 1e3 / (double)gsprof_stat[2] : 0,
                gsprof_stat[2] ? gsprof_timing[1] / 1e3 / (double)gsprof_stat[2] : 0,
                gsprof_timing[3] ? gsprof_timing[2] / 1e3 / (double)gsprof_timing[3] : 0);
    }
}

void gsprof_exit(int code) { gsprof_finish(); _Exit(code); }
void gsprof__exit(int code) { gsprof_finish(); _exit(code); }

static void gsprof_atexit(void) { gsprof_finish(); }

static void gsprof_start(void) {
    char out[MAX_PATH * 2], hzs[32];
    DWORD n = GetEnvironmentVariableA("GSPROF_SYMBOLIZE", out, sizeof out);
    if (n > 0 && n < sizeof out) {
        fflush(NULL);
        _Exit(gsprof_symbolize(out));
    }
    n = GetEnvironmentVariableA("GSPROF_OUT", out, sizeof out);
    if (n == 0 || n >= sizeof out) return;
    n = GetEnvironmentVariableA("GSPROF_HZ", hzs, sizeof hzs);
    gsprof_hz = n > 0 && n < sizeof hzs ? atoi(hzs) : 997;
    if (gsprof_hz < 1) gsprof_hz = 1;
    if (gsprof_hz > 10000) gsprof_hz = 10000;
    QueryPerformanceFrequency(&gsprof_qpf);
    gsprof_tsc0 = __rdtsc();
    gsprof_qpc0 = gsprof_qpc();
    gsprof_ring = (gsprof_slot *)VirtualAlloc(NULL, sizeof(gsprof_slot) * GSPROF_SLOTS, MEM_RESERVE | MEM_COMMIT,
                                              PAGE_READWRITE);
    if (!gsprof_ring) return;
    gsprof_file = CreateFileA(out, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (gsprof_file == INVALID_HANDLE_VALUE) return;
    InitializeCriticalSection(&gsprof_lock);
    char dbg[8];
    gsprof_debug = GetEnvironmentVariableA("GSPROF_DEBUG", dbg, sizeof dbg) > 0;
    gsprof_next_thread = (gsprof_NtGetNextThread)(void *)GetProcAddress(GetModuleHandleA("ntdll.dll"),
                                                                        "NtGetNextThread");
    gsprof_base = (uint64_t)(uintptr_t)GetModuleHandleA(NULL);
    char exe[MAX_PATH * 2];
    DWORD m = GetModuleFileNameA(NULL, exe, sizeof exe);
    exe[m < sizeof exe ? m : 0] = 0;
    gsprof_put("GSPROF1", 8);
    gsprof_u32(1);
    gsprof_u32((uint32_t)gsprof_hz);
    gsprof_u64(0);
    gsprof_u64(gsprof_base);
    gsprof_u64(gsprof_now());
    gsprof_str("windows");
    gsprof_str(exe);
    gsprof_on = 1;
    atexit(gsprof_atexit);
    /* Above the program's threads, set before it first runs: a program
     * that keeps every CPU busy would otherwise starve it (Windows Server's
     * time slices are 180 ms long), and its ticks would come late. Each
     * tick is short. */
    gsprof_worker = CreateThread(NULL, 0, gsprof_sampler, NULL, CREATE_SUSPENDED, NULL);
    if (gsprof_worker) {
        SetThreadPriority(gsprof_worker, THREAD_PRIORITY_TIME_CRITICAL);
        ResumeThread(gsprof_worker);
    }
}

/* The constructor: a pointer in the C runtime's table of initializers,
 * kept by the linker however it is referenced. */
#if defined(_MSC_VER)
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) void (*gsprof_ctor)(void) = gsprof_start;
#pragma comment(linker, "/include:gsprof_ctor")
#else
__attribute__((constructor, used)) static void gsprof_ctor(void) { gsprof_start(); }
#endif

#else

#define _GNU_SOURCE 1
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <sys/ucontext.h>
#else
#include <sys/syscall.h>
#include <ucontext.h>
#endif

#define GSPROF_DEPTH 128
#define GSPROF_SLOTS 4096
#define GSPROF_SEEN (1 << 16)
#define GSPROF_THREADS 1024

typedef struct {
    _Atomic uint32_t state;     /* 0 free, 1 being written, 2 ready */
    uint32_t depth;
    uint64_t thread;
    uint64_t weight;
    uint64_t lr;
    uint64_t pc[GSPROF_DEPTH];
} gsprof_slot;

/* What the sampler knows of a thread: its CPU time at the last look, and
 * on Linux the weight its next SIGPROF handler is to record. */
typedef struct {
    _Atomic uint64_t id;    /* written by the sampler thread, read by handlers */
    uint64_t cpu;
    _Atomic uint64_t pending;
    uint32_t seen;
} gsprof_thread;

static gsprof_slot *gsprof_ring;
static _Atomic uint64_t gsprof_next;
static _Atomic uint64_t gsprof_dropped;
static _Atomic int gsprof_on;
static uint64_t gsprof_samples;
static int gsprof_fd = -1;
static int gsprof_hz;
static pthread_mutex_t gsprof_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t gsprof_base;     /* where the program's image starts */
static uint64_t *gsprof_seen;    /* PCs already looked up, open addressing */
static gsprof_thread gsprof_threads[GSPROF_THREADS];

static uint64_t gsprof_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

/* Strips pointer authentication bits, should a return address carry them. */
static uint64_t gsprof_addr(uint64_t a) { return a & 0x0000ffffffffffffull; }

/* The entry for a thread id, made if new; NULL when the table is full. */
static gsprof_thread *gsprof_find(uint64_t id) {
    uint64_t h = (id * 0x9e3779b97f4a7c15ull) >> 54;
    for (int i = 0; i < GSPROF_THREADS; i++) {
        gsprof_thread *t = &gsprof_threads[(h + i) & (GSPROF_THREADS - 1)];
        uint64_t have = atomic_load_explicit(&t->id, memory_order_acquire);
        if (have == 0) {
            uint64_t none = 0;
            if (atomic_compare_exchange_strong(&t->id, &none, id)) return t;
            have = none;
        }
        if (have == id) return t;
    }
    return NULL;
}

/* Claims a free slot, or counts a dropped sample. */
static gsprof_slot *gsprof_claim(void) {
    uint64_t n = atomic_fetch_add_explicit(&gsprof_next, 1, memory_order_relaxed);
    gsprof_slot *s = &gsprof_ring[n % GSPROF_SLOTS];
    uint32_t free_state = 0;
    if (!atomic_compare_exchange_strong_explicit(&s->state, &free_state, 1, memory_order_acquire,
                                                 memory_order_relaxed)) {
        atomic_fetch_add_explicit(&gsprof_dropped, 1, memory_order_relaxed);
        return NULL;
    }
    return s;
}

/* Fills a slot from a thread's registers. Frame records are {previous fp,
 * return address}; a frame must be aligned, above the last one and within
 * 8 MiB of the stack pointer, or the walk ends rather than read a stray
 * address. */
static void gsprof_walk(gsprof_slot *s, uint64_t pc, uint64_t fp, uint64_t sp, uint64_t lr) {
    s->lr = gsprof_addr(lr);
    s->pc[0] = gsprof_addr(pc);
    uint32_t d = 1;
    uint64_t lo = sp, hi = sp + (8u << 20);
    while (d < GSPROF_DEPTH && fp >= lo && fp < hi && (fp & 7) == 0) {
        const uint64_t *f = (const uint64_t *)(uintptr_t)fp;
        uint64_t ret = gsprof_addr(f[1]);
        if (ret == 0) break;
        s->pc[d++] = ret;
        if (f[0] <= fp) break;
        fp = f[0];
    }
    s->depth = d;
    atomic_store_explicit(&s->state, 2, memory_order_release);
}

static void gsprof_put(const void *p, size_t n) {
    const char *c = (const char *)p;
    while (n > 0) {
        ssize_t w = write(gsprof_fd, c, n);
        if (w < 0) { if (errno == EINTR) continue; return; }
        c += w; n -= (size_t)w;
    }
}
static void gsprof_u32(uint32_t v) { gsprof_put(&v, 4); }
static void gsprof_u64(uint64_t v) { gsprof_put(&v, 8); }
static void gsprof_str(const char *s) {
    uint32_t n = s ? (uint32_t)strlen(s) : 0;
    gsprof_u32(n);
    gsprof_put(s, n);
}

/* Names a PC outside the program once, by the library that holds it. */
static void gsprof_name(uint64_t pc) {
    uint64_t h = (pc * 0x9e3779b97f4a7c15ull) >> 48;
    for (;;) {
        uint64_t *e = &gsprof_seen[h & (GSPROF_SEEN - 1)];
        if (*e == pc) return;
        if (*e == 0) { *e = pc; break; }
        h++;
    }
    Dl_info info;
    if (!dladdr((void *)(uintptr_t)pc, &info) || (uint64_t)(uintptr_t)info.dli_fbase == gsprof_base) return;
    const char *mod = info.dli_fname ? info.dli_fname : "?";
    const char *slash = strrchr(mod, '/');
    if (slash) mod = slash + 1;
    char buf[512];
    size_t m = strlen(mod);
    if (m > 200) m = 200;
    memcpy(buf, mod, m);
    buf[m++] = '\t';
    const char *sym = info.dli_sname ? info.dli_sname : "?";
    size_t k = strlen(sym);
    if (k > sizeof buf - m - 1) k = sizeof buf - m - 1;
    memcpy(buf + m, sym, k);
    buf[m + k] = 0;
    gsprof_u32(2);
    gsprof_u64(pc);
    gsprof_str(buf);
}

/* Writes every ready slot. The order of samples does not matter. */
static void gsprof_drain(void) {
    pthread_mutex_lock(&gsprof_lock);
    if (gsprof_fd >= 0) {
        for (int i = 0; i < GSPROF_SLOTS; i++) {
            gsprof_slot *s = &gsprof_ring[i];
            if (atomic_load_explicit(&s->state, memory_order_acquire) != 2) continue;
            for (uint32_t j = 0; j < s->depth; j++) gsprof_name(s->pc[j]);
            if (s->lr) gsprof_name(s->lr);
            gsprof_u32(1);
            gsprof_u32(s->depth);
            gsprof_u64(s->thread);
            gsprof_u64(s->weight);
            gsprof_u64(s->lr);
            gsprof_put(s->pc, 8u * s->depth);
            gsprof_samples++;
            atomic_store_explicit(&s->state, 0, memory_order_release);
        }
    }
    pthread_mutex_unlock(&gsprof_lock);
}

#if defined(__APPLE__)
static uint64_t gsprof_tid(void) {
    uint64_t id = 0;
    pthread_threadid_np(NULL, &id);
    return id;
}
#else
static uint64_t gsprof_tid(void) { return (uint64_t)syscall(SYS_gettid); }
#endif

/* Runs on the thread the sampler chose, on its alternate signal stack when
 * it has one, and walks that thread's own frames. */
static void gsprof_handler(int sig, siginfo_t *si, void *ucv) {
    (void)sig; (void)si;
    int saved = errno;
    gsprof_thread *t = gsprof_find(gsprof_tid());
    uint64_t weight = t ? atomic_exchange(&t->pending, 0) : 0;
    gsprof_slot *s = weight ? gsprof_claim() : NULL;
    if (s) {
        ucontext_t *uc = (ucontext_t *)ucv;
        s->thread = t->id;
        s->weight = weight;
#if defined(__APPLE__) && defined(__aarch64__)
        gsprof_walk(s, (uint64_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss),
                    (uint64_t)arm_thread_state64_get_fp(uc->uc_mcontext->__ss),
                    (uint64_t)arm_thread_state64_get_sp(uc->uc_mcontext->__ss),
                    (uint64_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
#elif defined(__APPLE__) && defined(__x86_64__)
        uint64_t sp = uc->uc_mcontext->__ss.__rsp;
        gsprof_walk(s, uc->uc_mcontext->__ss.__rip, uc->uc_mcontext->__ss.__rbp, sp, *(const uint64_t *)sp);
#elif defined(__linux__) && defined(__x86_64__)
        uint64_t sp = (uint64_t)uc->uc_mcontext.gregs[REG_RSP];
        gsprof_walk(s, (uint64_t)uc->uc_mcontext.gregs[REG_RIP], (uint64_t)uc->uc_mcontext.gregs[REG_RBP], sp,
                    *(const uint64_t *)sp);
#elif defined(__linux__) && defined(__aarch64__)
        gsprof_walk(s, uc->uc_mcontext.pc, uc->uc_mcontext.regs[29], uc->uc_mcontext.sp,
                    uc->uc_mcontext.regs[30]);
#else
#error "gsprof: no register access for this platform"
#endif
    }
    errno = saved;
}

#if defined(__APPLE__)

/* The other threads' ports and ids, taken afresh every 50 ms: listing the
 * task's threads and asking each for its id on every tick cost more than
 * the rest of the tick. */
#define GSPROF_PORTS 256
static thread_act_t gsprof_ports[GSPROF_PORTS];
static uint64_t gsprof_ids[GSPROF_PORTS];
static int gsprof_nports;
static uint64_t gsprof_listed;

static void gsprof_list(void) {
    for (int i = 0; i < gsprof_nports; i++) mach_port_deallocate(mach_task_self(), gsprof_ports[i]);
    gsprof_nports = 0;
    thread_act_array_t list;
    mach_msg_type_number_t count;
    if (task_threads(mach_task_self(), &list, &count) != KERN_SUCCESS) return;
    mach_port_t self = mach_thread_self();
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        thread_identifier_info_data_t idi;
        mach_msg_type_number_t n = THREAD_IDENTIFIER_INFO_COUNT;
        if (list[i] != self && gsprof_nports < GSPROF_PORTS &&
            thread_info(list[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&idi, &n) == KERN_SUCCESS) {
            gsprof_ports[gsprof_nports] = list[i];
            gsprof_ids[gsprof_nports++] = idi.thread_id;
        } else {
            mach_port_deallocate(mach_task_self(), list[i]);
        }
    }
    mach_port_deallocate(mach_task_self(), self);
    vm_deallocate(mach_task_self(), (vm_address_t)list, sizeof(thread_act_t) * count);
    gsprof_listed = gsprof_now();
}

/* One look at every other thread: each that used CPU time since the last
 * look is sent SIGPROF, with that time as its sample's weight. */
static void gsprof_tick(void) {
    if (gsprof_nports == 0 || gsprof_now() - gsprof_listed > 50000000u) gsprof_list();
    for (int i = 0; i < gsprof_nports; i++) {
        thread_basic_info_data_t bi;
        mach_msg_type_number_t m = THREAD_BASIC_INFO_COUNT;
        if (thread_info(gsprof_ports[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &m) != KERN_SUCCESS) continue;
        uint64_t cpu = ((uint64_t)bi.user_time.seconds + (uint64_t)bi.system_time.seconds) * 1000000000u +
                       ((uint64_t)bi.user_time.microseconds + (uint64_t)bi.system_time.microseconds) * 1000u;
        gsprof_thread *t = gsprof_find(gsprof_ids[i]);
        if (!t || cpu <= t->cpu) continue;
        atomic_fetch_add(&t->pending, cpu - t->cpu);
        t->cpu = cpu;
        /* Only a thread on a CPU now is signalled: one that ran and then
         * blocked keeps its time pending, so that the signal does not cut
         * a sleep or a wait short. */
        if (bi.run_state != TH_STATE_RUNNING) continue;
        pthread_t pt = pthread_from_mach_thread_np(gsprof_ports[i]);
        if (pt) pthread_kill(pt, SIGPROF);
    }
}

#else

/* A thread's CPU clock, by its id: the kernel's MAKE_THREAD_CPUCLOCK(tid,
 * CPUCLOCK_SCHED), as glibc's pthread_getcpuclockid builds it. */
static uint64_t gsprof_cpu(pid_t tid) {
    struct timespec ts;
    clockid_t c = (clockid_t)((~(unsigned)tid << 3) | 6);
    if (clock_gettime(c, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

/* Whether a thread is on a CPU: the state after the name in its stat. */
static int gsprof_running(pid_t tid) {
    char path[64], buf[256];
    snprintf(path, sizeof path, "/proc/self/task/%d/stat", (int)tid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = 0;
    const char *p = strrchr(buf, ')');
    return p && p[1] == ' ' && p[2] == 'R';
}

/* The other threads' ids, read from /proc every 50 ms: listing the
 * directory on every tick cost more than the rest of the tick. */
#define GSPROF_TIDS 1024
static pid_t gsprof_tids[GSPROF_TIDS];
static int gsprof_ntids;
static uint64_t gsprof_listed;

static void gsprof_list(void) {
    gsprof_ntids = 0;
    DIR *d = opendir("/proc/self/task");
    if (!d) return;
    pid_t self = (pid_t)gsprof_tid();
    struct dirent *e;
    while ((e = readdir(d)) != NULL && gsprof_ntids < GSPROF_TIDS) {
        pid_t tid = (pid_t)atoi(e->d_name);
        if (tid > 0 && tid != self) gsprof_tids[gsprof_ntids++] = tid;
    }
    closedir(d);
    gsprof_listed = gsprof_now();
}

static void gsprof_tick(void) {
    static uint64_t last;
    uint64_t now = gsprof_now();
    uint64_t period = last ? now - last : 0;
    last = now;
    if (gsprof_ntids == 0 || now - gsprof_listed > 50000000u) gsprof_list();
    pid_t pid = getpid();
    for (int i = 0; i < gsprof_ntids; i++) {
        pid_t tid = gsprof_tids[i];
        uint64_t cpu = gsprof_cpu(tid);
        gsprof_thread *t = gsprof_find((uint64_t)tid);
        if (!t || cpu <= t->cpu) continue;
        uint64_t used = cpu - t->cpu;
        /* Added to what is pending: a thread that has not taken its last
         * signal yet still gets this time. */
        atomic_fetch_add(&t->pending, used);
        t->cpu = cpu;
        /* As on macOS, only a thread on a CPU now is signalled. One that
         * used nearly the whole period has been running all along; for the
         * others, /proc says. */
        if (used * 10 >= period * 9 || gsprof_running(tid)) syscall(SYS_tgkill, pid, tid, SIGPROF);
    }
}

#endif

static void gsprof_arm(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = gsprof_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGPROF, &sa, NULL);
}

static void *gsprof_sampler(void *arg) {
    (void)arg;
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGPROF);
    pthread_sigmask(SIG_BLOCK, &set, NULL);
    uint64_t period = 1000000000u / (uint64_t)gsprof_hz;
    uint64_t next = gsprof_now() + period, last_drain = gsprof_now();
    while (atomic_load(&gsprof_on)) {
        uint64_t now = gsprof_now();
        if (next > now) {
            struct timespec ts = {(time_t)((next - now) / 1000000000u), (long)((next - now) % 1000000000u)};
            nanosleep(&ts, NULL);
        }
        next += period;
        if (next < gsprof_now()) next = gsprof_now() + period;
        gsprof_tick();
        if (gsprof_now() - last_drain > 50000000u) {
            gsprof_drain();
            last_drain = gsprof_now();
        }
    }
    return NULL;
}

/* Stops sampling, writes what is left and the end record. Safe to call
 * more than once: only the first does anything. */
static void gsprof_finish(void) {
    int on = 1;
    if (!atomic_compare_exchange_strong(&gsprof_on, &on, 0)) return;
    gsprof_drain();
    pthread_mutex_lock(&gsprof_lock);
    if (gsprof_fd >= 0) {
        gsprof_u32(3);
        gsprof_u64(gsprof_now());
        gsprof_u64(gsprof_samples);
        gsprof_u64(atomic_load(&gsprof_dropped));
        close(gsprof_fd);
        gsprof_fd = -1;
    }
    pthread_mutex_unlock(&gsprof_lock);
}

void gsprof_exit(int code) { gsprof_finish(); _Exit(code); }

/* The runtime's nanosleep, renamed to this: a SIGPROF that reaches a
 * thread just as it starts to sleep would otherwise end the sleep early,
 * since the runtime sleeps once and does not look at EINTR. */
int gsprof_nanosleep(const struct timespec *req, struct timespec *rem) {
    struct timespec left = *req, more;
    for (;;) {
        if (nanosleep(&left, &more) == 0) return 0;
        if (errno != EINTR) return -1;
        left = more;
    }
    (void)rem;
}
void gsprof__exit(int code) { gsprof_finish(); _exit(code); }

__attribute__((constructor)) static void gsprof_start(void) {
    const char *out = getenv("GSPROF_OUT");
    if (!out || !*out) return;
    const char *hzs = getenv("GSPROF_HZ");
    gsprof_hz = hzs ? atoi(hzs) : 997;
    if (gsprof_hz < 1) gsprof_hz = 1;
    if (gsprof_hz > 10000) gsprof_hz = 10000;
    gsprof_ring = (gsprof_slot *)mmap(NULL, sizeof(gsprof_slot) * GSPROF_SLOTS, PROT_READ | PROT_WRITE,
                                      MAP_PRIVATE | MAP_ANON, -1, 0);
    gsprof_seen = (uint64_t *)calloc(GSPROF_SEEN, sizeof(uint64_t));
    if (gsprof_ring == MAP_FAILED || !gsprof_seen) return;
    gsprof_fd = open(out, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (gsprof_fd < 0) return;

    uint64_t slide = 0;
    char exe[4096] = {0};
    Dl_info self;
    if (dladdr((void *)&gsprof_start, &self)) gsprof_base = (uint64_t)(uintptr_t)self.dli_fbase;
#if defined(__APPLE__)
    slide = (uint64_t)_dyld_get_image_vmaddr_slide(0);
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0) exe[0] = 0;
    const char *platform = "macos";
#else
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    exe[n > 0 ? n : 0] = 0;
    const char *platform = "linux";
#endif
    gsprof_put("GSPROF1", 8);
    gsprof_u32(1);
    gsprof_u32((uint32_t)gsprof_hz);
    gsprof_u64(slide);
    gsprof_u64(gsprof_base);
    gsprof_u64(gsprof_now());
    gsprof_str(platform);
    gsprof_str(exe);

    gsprof_arm();
    atomic_store(&gsprof_on, 1);
    atexit(gsprof_finish);
    pthread_t t;
    pthread_create(&t, NULL, gsprof_sampler, NULL);
    pthread_detach(t);
}

#endif
