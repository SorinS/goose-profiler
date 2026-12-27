#!/usr/bin/env python3
"""goose-pprof's tests: the unit tests, then each program in tests/programs
recorded and its profile checked against what the program is known to do.

    python3 tests/run.py [-k name] [-v]

GOOSE names the compiler (else goose on PATH, else ../goose.git/build/goose)
and GOOSE_PPROF the tool (else build/bin/goose-pprof, built first if
missing). Work goes to build/test/.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
WORK = os.path.join(REPO, "build", "test")
EXE = ".exe" if os.name == "nt" else ""


def find_goose():
    g = os.environ.get("GOOSE") or shutil.which("goose")
    if not g:
        g = os.path.join(os.path.dirname(REPO), "goose.git", "build", "goose")
    return os.path.abspath(g) if os.path.exists(g) else g


GOOSE = find_goose()
TOOL = os.environ.get("GOOSE_PPROF") or os.path.join(REPO, "build", "bin", "goose-pprof" + EXE)
ENV = dict(os.environ, GOOSE=GOOSE)


class Run:
    def __init__(self, verbose):
        self.verbose = verbose
        self.passed = 0
        self.failed = []

    def check(self, name, ok, detail=""):
        if ok:
            self.passed += 1
            print(f"ok   {name}")
        else:
            self.failed.append(name)
            print(f"FAIL {name}" + (f": {detail}" if detail else ""))
        return ok


def sh(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, env=ENV, **kw)


def record(name, *prog_args, extra=()):
    """Records tests/programs/<name>.goose; returns (process, profile path, work dir)."""
    out = os.path.join(WORK, name + ".gsprof")
    work = os.path.join(WORK, name + "-work")
    shutil.rmtree(work, ignore_errors=True)
    cmd = [TOOL, "record", "-q", "-o", out, "-work", work, *extra, os.path.join(HERE, "programs", name + ".goose")]
    if prog_args:
        cmd += ["--", *prog_args]
    return sh(cmd), out, work


def top(profile, *flags):
    """`top`'s rows as {name: (flat ns, cum ns)} and the total, in ns."""
    r = sh([TOOL, "top", "-n", "200", *flags, profile])
    rows, total = {}, None
    for line in r.stdout.splitlines():
        m = re.match(r"Showing nodes accounting for .* of (\S+) total", line)
        if m:
            total = ns(m.group(1))
        m = re.match(r"\s*(\S+)\s+\S+%\s+\S+%\s+(\S+)\s+\S+%\s+(.*)$", line)
        if m and m.group(1) != "flat":
            rows[m.group(3).strip()] = (ns(m.group(1)), ns(m.group(2)))
    return rows, total, r


def ns(text):
    for unit, mult in (("ms", 1e6), ("us", 1e3), ("s", 1e9)):
        if text.endswith(unit):
            return float(text[: -len(unit)]) * mult
    raise ValueError(text)


def share(rows, total, pattern):
    return sum(f for n, (f, c) in rows.items() if re.search(pattern, n)) / total if total else 0


def test_units(run):
    r = sh([GOOSE, "run", os.path.join(REPO, "src", "names_test.goose")])
    run.check("unit: names", r.returncode == 0 and "names: ok" in r.stdout, r.stdout + r.stderr)


def test_symbols(run, work):
    """The symbol reader against nm, on a program record built."""
    exe = os.path.join(work, "ratio" + EXE)
    r = sh([GOOSE, "run", os.path.join(REPO, "src", "symbols_test.goose"), "--", exe])
    mine = set(r.stdout.split("\n")) - {""}
    nm = sh(["nm", "-n", exe]).stdout
    theirs = set()
    for line in nm.splitlines():
        p = line.split()
        if len(p) == 3 and p[1] in "tT":
            name = p[2][1:] if sys.platform == "darwin" and p[2].startswith("_") else p[2]
            theirs.add(f"{int(p[0], 16):016x} {name}")
    # Several names at one address: the reader keeps one of them.
    addrs = {x.split()[0] for x in theirs}
    ok = mine <= theirs and {x.split()[0] for x in mine} == addrs
    run.check("unit: symbols against nm", r.returncode == 0 and ok,
              f"{len(mine)} vs {len(theirs)}; only mine: {sorted(mine - theirs)[:3]}; "
              f"only nm's: {sorted(addrs - {x.split()[0] for x in mine})[:3]}")


def test_ratio(run):
    # MSVC turns spin_b's recursion into a loop and inlines it into main.
    r, prof, work = record("ratio", extra=("-no-inline",) if os.name == "nt" else ())
    if not run.check("ratio: record", r.returncode == 0, r.stderr):
        return work
    rows, total, _ = top(prof)
    a, b = share(rows, total, r"^spin_a$"), share(rows, total, r"^spin_b$")
    run.check("ratio: spin_a and spin_b take the time", a + b > 0.9, f"{a:.2f} + {b:.2f}")
    run.check("ratio: 3:1 within 5 points", a + b > 0 and abs(a / (a + b) - 0.75) <= 0.05,
              f"spin_a is {a / (a + b) * 100 if a + b else 0:.1f}% of the two")
    # Every report runs, and agrees with the profile.
    rt = sh([TOOL, "tree", prof])
    run.check("ratio: tree", rt.returncode == 0 and "spin_a" in rt.stdout, rt.stderr)
    rp = sh([TOOL, "peek", "spin_b", prof])
    run.check("ratio: peek", rp.returncode == 0 and "called from:" in rp.stdout and "main" in rp.stdout, rp.stderr)
    rf = sh([TOOL, "folded", prof])
    us = sum(int(line.rsplit(" ", 1)[1]) for line in rf.stdout.splitlines())
    run.check("ratio: folded adds up", rf.returncode == 0 and abs(us * 1000 - total) <= total * 0.002 + 20000,
              f"{us} us against {total / 1000:.0f}")
    rs = sh([TOOL, "speedscope", prof])
    try:
        d = json.loads(rs.stdout)
        frames = len(d["shared"]["frames"])
        weights = sum(sum(p["weights"]) for p in d["profiles"])
        good = all(p["type"] == "sampled" and len(p["samples"]) == len(p["weights"]) and
                   all(0 <= i < frames for s in p["samples"] for i in s) for p in d["profiles"])
        run.check("ratio: speedscope JSON", good and abs(weights - total) <= total * 0.002 + 20000,
                  f"{weights} against {total}")
    except (ValueError, KeyError) as e:
        run.check("ratio: speedscope JSON", False, str(e))
    rd = sh([TOOL, "diff", prof, prof])
    deltas = [line.split()[2] for line in rd.stdout.splitlines()[3:] if line.strip()]
    run.check("ratio: diff of a profile with itself", rd.returncode == 0 and deltas and
              all(d in ("+0us",) for d in deltas), rd.stdout[-300:])
    rfo = sh([TOOL, "top", "-focus", "spin_b", prof])
    rows_f, total_f, _ = top(prof, "-focus", "spin_b")
    run.check("ratio: -focus", rfo.returncode == 0 and "spin_a" not in rows_f and "spin_b" in rows_f, rfo.stdout)
    return work


def test_overhead(run, work):
    """CPU time with the sampler at 997 Hz against without, the best of
    five runs each, taken in turn: the machine's own variation is a few
    percent, so the bound is 8%."""
    exe = os.path.join(work, "ratio" + EXE)
    if not os.path.exists(exe):
        return

    def cpu(env):
        if os.name == "nt":
            import ctypes
            from ctypes import wintypes
            # Cycles: GetProcessTimes moves in 15.6 ms steps, 2% of the run.
            p = subprocess.Popen([exe], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
            p.wait()
            c = ctypes.c_uint64()
            ctypes.windll.kernel32.QueryProcessCycleTime(wintypes.HANDLE(int(p._handle)), ctypes.byref(c))
            return c.value / 2.5e9   # shown as seconds at 2.5 GHz; only the ratio is checked
        import resource
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        subprocess.run([exe], capture_output=True, env=env)
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        return after.ru_utime - before.ru_utime + after.ru_stime - before.ru_stime

    plain_env = dict(os.environ)
    prof_env = dict(os.environ, GSPROF_OUT=os.path.join(WORK, "overhead.raw"), GSPROF_HZ="997")
    plain, prof = [], []
    for _ in range(5):
        plain.append(cpu(plain_env))
        prof.append(cpu(prof_env))
    p, q = min(plain), min(prof)
    run.check(f"overhead at 997 Hz: {q / p - 1:+.1%} CPU", q <= p * 1.08, f"{p:.3f}s plain, {q:.3f}s profiled")


def test_threads(run):
    r, prof, _ = record("threads")
    if not run.check("threads: record", r.returncode == 0, r.stderr):
        return
    out = sh([TOOL, "top", "-threads", prof]).stdout
    workers = [float(m.group(1)) for m in
               (re.match(r"thread \d+ \(worker\): (\S+?)(ms|s|us)$", l) for l in out.splitlines()) if m]
    times = []
    for line in out.splitlines():
        m = re.match(r"thread \d+ \(worker\): (\S+)$", line)
        if m:
            times.append(ns(m.group(1)))
    times.sort()
    run.check("threads: two workers", len(times) == 2, out[:400])
    if len(times) == 2:
        run.check("threads: 3:1 between the workers within 7 points",
                  abs(times[1] / (times[0] + times[1]) - 0.75) <= 0.07, f"{times}")


def test_exits(run):
    r, prof, _ = record("exits")
    run.check("exits: exit(3) passed on", r.returncode == 3, f"exit {r.returncode}: {r.stderr}")
    run.check("exits: the sleep is not cut short", "slept whole" in r.stdout, r.stdout)
    rows, total, _ = top(prof)
    # MSVC inlines spin into main.
    run.check("exits: samples written before exit(3)", share(rows, total, r"^(spin|main)$") > 0.8, f"{rows}")
    r, prof, _ = record("exits", "abort")
    run.check("exits: an abort's status passed on", r.returncode not in (0, 2, 3), f"exit {r.returncode}")
    rows, total, _ = top(prof)
    run.check("exits: samples written before an abort", share(rows, total, r"^(spin|main)$") > 0.8, f"{rows}")


def test_generic(run):
    r, prof, _ = record("generic")
    if not run.check("generic: record", r.returncode == 0, r.stderr):
        return
    rows, total, _ = top(prof)
    inst = {n: f for n, (f, c) in rows.items() if re.match(r"^geo::walk#\d+$", n)}
    run.check("generic: geo::walk's two instances apart", len(inst) == 2 and
              all(f / total > 0.15 for f in inst.values()), f"{rows}")


def test_goose_flag(run):
    """An IDE's external tool may have neither $GOOSE nor goose on PATH:
    -goose names it."""
    env = {k: v for k, v in ENV.items() if k != "GOOSE"}
    env["PATH"] = os.pathsep.join(d for d in os.environ.get("PATH", "").split(os.pathsep)
                                  if not os.path.exists(os.path.join(d, "goose" + EXE)))
    out = os.path.join(WORK, "flag.gsprof")
    prog = os.path.join(HERE, "programs", "generic.goose")
    r = subprocess.run([TOOL, "record", "-q", "-o", out, prog], capture_output=True, text=True, env=env)
    run.check("-goose: without it and $GOOSE, record says so", r.returncode != 0 and "-goose" in r.stderr,
              r.stderr)
    r = subprocess.run([TOOL, "record", "-q", "-goose", GOOSE, "-o", out, prog], capture_output=True, text=True,
                       env=env)
    run.check("-goose: record builds with the goose it names", r.returncode == 0 and os.path.exists(out),
              r.stderr[-400:])


def test_package_c(run):
    # -no-inline: with inlining, goose-crypto 1.0's one-shot sha256 is part
    # of main, and its C kernel's samples go to that caller, so the time
    # would be main's. Without it, they land in the hashing functions.
    r, prof, _ = record("crypto_hash", extra=("-no-inline",))
    if not run.check("package C: record (built through the wrapper)", r.returncode == 0, r.stderr[-800:]):
        return
    rows, total, _ = top(prof)
    run.check("package C: the time is in SHA-256", share(rows, total, r"sha256|sha2") > 0.6, f"{list(rows)[:8]}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-k", default="", help="run the tests whose name contains this")
    ap.add_argument("-v", action="store_true")
    args = ap.parse_args()
    os.makedirs(WORK, exist_ok=True)
    if not os.environ.get("GOOSE_PPROF") and not os.path.exists(TOOL):
        b = subprocess.run([os.path.join(REPO, "scripts", "build.sh"), GOOSE], capture_output=True, text=True)
        if b.returncode != 0:
            print(b.stdout + b.stderr)
            return 1
    run = Run(args.v)
    t0 = time.time()
    tests = [("units", test_units), ("ratio", None), ("threads", test_threads), ("exits", test_exits),
             ("generic", test_generic), ("goose", test_goose_flag), ("package-c", test_package_c)]
    for name, fn in tests:
        if args.k and args.k not in name:
            continue
        if name == "ratio":
            work = test_ratio(run)
            if os.name != "nt":
                test_symbols(run, work)   # Windows' names come from the PDB
            test_overhead(run, work)
        else:
            fn(run)
    print(f"{run.passed} passed, {len(run.failed)} failed ({time.time() - t0:.0f}s)")
    return 1 if run.failed else 0


if __name__ == "__main__":
    sys.exit(main())
