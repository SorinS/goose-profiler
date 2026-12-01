// goose-pprof: a sampling CPU profiler for Goose programs, after Go's
// pprof.
//
//   goose-pprof record [flags] prog.goose [--] [args...]
//   goose-pprof top [-n N] [-cum] [-threads] [-focus re] [-ignore re] f.gsprof
//   goose-pprof peek re f.gsprof
//   goose-pprof tree [-min pct] f.gsprof
//   goose-pprof folded [-threads] f.gsprof
//   goose-pprof speedscope f.gsprof
//   goose-pprof diff base.gsprof new.gsprof
//
// record builds the program with a small C sampler in it (sampler/gsprof.c,
// embedded here), runs it, and writes a profile: where each thread spent
// its CPU time, by Goose function. Names come from the C symbols goose
// generates (names.goose); docs/design.md has the whole design.

import std;
import os;
import gslib from "SorinS/gslib@v0.9.8";
import crypto from "SorinS/goose-crypto@v0.9.8";  // gslib needs it
import gslib.sys;
import gslib.sys.process;
import .cc;
import .exports;
import .profile;
import .record;
import .report;

let VERSION = "0.4.0";

let USAGE = """
    goose-pprof: a sampling CPU profiler for Goose programs

      goose-pprof record [flags] prog.goose [--] [args...]
          builds prog.goose with the sampler, runs it, writes prog.gsprof and
          prints its top functions
            -o file      the profile's file (default <prog>.gsprof)
            -hz n        samples a second per thread (default 997)
            -goose path  the goose to build with (default $GOOSE, else on PATH)
            -no-inline   compile the C without inlining: more functions seen,
                         different timings
            -work dir    build in dir and keep it (default: a temporary one)
            -q           no report
            -v           show the build's output
      goose-pprof top [-n 20] [-cum] [-threads] [-focus re] [-ignore re] f.gsprof
      goose-pprof peek [-focus re] [-ignore re] re f.gsprof
      goose-pprof tree [-min 1] [-focus re] [-ignore re] f.gsprof
      goose-pprof folded [-threads] [-focus re] [-ignore re] f.gsprof
      goose-pprof speedscope [-focus re] [-ignore re] f.gsprof
      goose-pprof diff [-n 20] base.gsprof new.gsprof
      goose-pprof version
    """;

fn usage() -> i64 {
    write_stderr(USAGE);
    return 2;
}

fn load_profile(p: Profile&, path: const u8[:]) -> bool {
    var text: u8[>..] = [];
    if !read_file(path, text) {
        write_stderr(str("goose-pprof: cannot read ", path, "\n"));
        return false;
    }
    var err: u8[>..] = [];
    if !read(p, text, err) {
        write_stderr(str("goose-pprof: ", path, ": ", err, "\n"));
        return false;
    }
    return true;
}

fn int_arg(s: const u8[:], v: i64&) -> bool {
    let n, ok = parse_int(s);
    if ok { v = n; }
    return ok;
}

// A percentage as basis points: "1" is 100, "0.5" is 50.
fn pct_arg(s: const u8[:], v: i64&) -> bool {
    let dot = find(s, ".");
    var whole: i64 = 0;
    var frac: i64 = 0;
    if dot < 0 {
        if !int_arg(s, whole) { return false; }
        v = whole * 100;
        return true;
    }
    if !int_arg(s[..dot], whole) { return false; }
    let f = s[dot + 1..];
    if f.len > 0 && !int_arg(f[..min(2, f.len)], frac) { return false; }
    if f.len == 1 { frac *= 10; }
    v = whole * 100 + frac;
    return true;
}

fn run() -> i64 {
    var cc: u8[>..] = [];
    if env("GSPROF_CC", cc) && cc.len > 0 { return cc_main(); }
    let argv = args();
    if argv.len < 2 { return usage(); }
    let cmd = argv[1];
    if cmd == "version" || cmd == "-version" || cmd == "--version" { print("goose-pprof ", VERSION); return 0; }
    if cmd == "help" || cmd == "-h" || cmd == "--help" { write_stdout(USAGE); return 0; }

    if cmd == "record" {
        var r = Record {};
        var k: i64 = 2;
        while k < argv.len && argv[k].len > 1 && argv[k][0] == '-' {
            let f = argv[k];
            if f == "--" { break; }
            if f == "-no-inline" { r.no_inline = true; }
            else if f == "-q" { r.quiet = true; }
            else if f == "-v" { r.verbose = true; }
            else if (f == "-o" || f == "-hz" || f == "-work" || f == "-goose") && k + 1 < argv.len {
                k++;
                if f == "-o" { r.out.append(argv[k]); }
                else if f == "-goose" { r.goose.append(argv[k]); }
                else if f == "-work" { r.work.append(argv[k]); r.keep = true; }
                else if !int_arg(argv[k], r.hz) || r.hz < 1 { return usage(); }
            } else {
                write_stderr(str("goose-pprof: unknown flag ", f, "\n"));
                return usage();
            }
            k++;
        }
        if k >= argv.len || argv[k] == "--" { return usage(); }
        r.program.append(argv[k]);
        k++;
        if k < argv.len && argv[k] == "--" { k++; }
        return record(r, argv[k..]);
    }

    // The reports: flags, then the pattern (peek) and the profile(s).
    var n: i64 = 20;
    var min_bp: i64 = 100;
    var by_cum = false;
    var threads = false;
    var focus: u8[>..] = [];
    var ignore: u8[>..] = [];
    var rest: const u8[:][>..] = [];
    var k: i64 = 2;
    while k < argv.len {
        let f = argv[k];
        if f == "-cum" { by_cum = true; }
        else if f == "-threads" { threads = true; }
        else if (f == "-n" || f == "-min" || f == "-focus" || f == "-ignore") && k + 1 < argv.len {
            k++;
            if f == "-n" { if !int_arg(argv[k], n) { return usage(); } }
            else if f == "-min" { if !pct_arg(argv[k], min_bp) { return usage(); } }
            else if f == "-focus" { focus.append(argv[k]); }
            else { ignore.append(argv[k]); }
        } else if f.len > 1 && f[0] == '-' {
            write_stderr(str("goose-pprof: unknown flag ", f, "\n"));
            return usage();
        } else {
            rest.push(f);
        }
        k++;
    }
    let want = if cmd == "peek" || cmd == "diff" { 2 } else { 1 };
    if rest.len != want { return usage(); }
    var p = Profile {};
    if !load_profile(p, rest[rest.len - 1]) { return 1; }
    var keep: bool[>..] = [];
    var err: u8[>..] = [];
    if !select(p, focus, ignore, keep, err) {
        write_stderr(str("goose-pprof: ", err, "\n"));
        return 2;
    }
    var out: u8[>..] = [];
    if cmd == "top" {
        top(p, out, n, by_cum, threads, keep);
    } else if cmd == "peek" {
        if !peek(p, out, rest[0], keep, err) {
            write_stderr(str("goose-pprof: ", err, "\n"));
            return 1;
        }
    } else if cmd == "tree" {
        tree(p, out, min_bp, keep);
    } else if cmd == "folded" {
        folded(p, out, threads, keep);
    } else if cmd == "speedscope" {
        speedscope(p, out, keep);
    } else if cmd == "diff" {
        var base = Profile {};
        if !load_profile(base, rest[0]) { return 1; }
        var keep_base: bool[>..] = [];
        if !select(base, focus, ignore, keep_base, err) { return 2; }
        diff(base, p, out, n, keep_base, keep);
    } else {
        write_stderr(str("goose-pprof: unknown command ", cmd, "\n"));
        return usage();
    }
    write_stdout(out);
    return 0;
}

fn main() {
    exit(run());
}
