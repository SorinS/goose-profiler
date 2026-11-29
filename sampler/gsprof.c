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
 *   Windows  (phase 2) SuspendThread, GetThreadContext, RtlVirtualUnwind.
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
 *     2 symbol   u64 pc, str "module\tsymbol"  (PCs outside the program)
 *     3 end      u64 end ns, u64 samples, u64 dropped
 *   where str is a u32 length and the bytes.
 * slide is what was added to the program's link-time addresses (ASLR); on
 * Linux it is 0 and goose-pprof works it out from the base and the ELF.
 * lr is the arm64 link register, or on x86-64 the word at the stack
 * pointer: where a function that has not made its frame (yet) returns to.
 * goose-pprof decides whether it is a frame.
 */

#if defined(_WIN32)
/* Windows: phase 2. */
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
