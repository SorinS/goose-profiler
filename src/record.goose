// goose-pprof record: builds a Goose program with the sampler in it (see
// cc.goose), runs it with its arguments, and makes a profile of the run.

import std;
import os;
import gslib.sys;
import gslib.sys.process;
import .profile;
import .raw;
import .report;

let SAMPLER = embed_file("../sampler/gsprof.c");

root struct Record {
    program: u8[>..] = [],    // the .goose file
    out: u8[>..] = [],        // the profile to write; default <stem>.gsprof
    work: u8[>..] = [],       // where the build and the samples go
    hz: i64 = 997,
    no_inline: bool = false,
    quiet: bool = false,
    keep: bool = false,       // leave the work directory
    verbose: bool = false
}

fn fail(msg: const u8[:]) -> i64 {
    write_stderr(str("goose-pprof: ", msg, "\n"));
    return 2;
}

// The value of "key": "..." after from in a JSON text: enough for the
// flat objects of `goose toolchain --json`.
fn json_field(text: const u8[:], from: i64, key: const u8[:]) -> u8[>..] {
    var v: u8[>..] = [];
    let at = find(text[from..], str("\"", key, "\": \""));
    if at < 0 { return v; }
    var i = from + at + key.len + 5;
    while i < text.len && text[i] != '"' {
        if text[i] == '\\' && i + 1 < text.len { i++; }
        v.push(text[i]);
        i++;
    }
    return v;
}

fn base_name(path: const u8[:]) -> const u8[:] {
    var i = path.len - 1;
    while i >= 0 && path[i] != '/' && path[i] != '\\' { i -= 1; }
    return path[i + 1..];
}

fn find_goose(out: u8[>..]&) -> bool {
    if env("GOOSE", out) && out.len > 0 { return true; }
    var e: i64 = 0;
    let p = process::look_path("goose", e);
    if e != 0 || p.len == 0 { return false; }
    out.append(p);
    return true;
}

// Removes the work directory's files, then it.
fn remove_work(dir: const u8[:]) {
    var names: u8[>..] = [];
    if list_dir(dir, names) {
        each_split(names, '\n') { if it.len > 0 { delete_file(str(dir, "/", it)); } };
    }
    delete_dir(dir);
}

// Returns the program's exit code, or 2 when goose-pprof itself failed.
fn record(r: Record&, pargs: u8[:][:]) -> i64 {
    var goose: u8[>..] = [];
    if !find_goose(goose) { return fail("goose is not on PATH (set GOOSE)"); }
    let me = sys::realpath(sys::exe_path());

    var tc = process::Cmd {};
    process::arg(tc, goose);
    process::args(tc, ["toolchain", "--json"]);
    var text: u8[>..] = [];
    var e: i64 = 0;
    if process::output(tc, text, e) != 0 || e != 0 { return fail("`goose toolchain --json` failed"); }
    let cc_at = find(text, "\"cc\": {");
    if cc_at < 0 { return fail("no C compiler: goose-pprof needs `goose build`"); }
    let cc = json_field(text, cc_at, "path");
    let style = json_field(text, cc_at, "style");
    if style != "cc" { return fail(str("the ", style, " compiler style is not supported yet; use clang or gcc")); }

    if r.work.len == 0 {
        if sys::mkdir_temp("", "goose-pprof-*", r.work) != 0 { return fail("cannot make a temporary directory"); }
    } else if !make_dir(r.work) {
        return fail(str("cannot make ", r.work));
    }
    let sampler = str(r.work, "/gsprof.c");
    if !write_file(sampler, SAMPLER) { return fail(str("cannot write ", sampler)); }
    var stem: u8[>..] = [];
    stem.append(base_name(r.program));
    if ends_with(stem, ".goose") { stem.resize(stem.len - 6); }
    let exe = str(r.work, "/", stem);

    // The build.
    var b = process::Cmd {};
    process::arg(b, goose);
    process::args(b, ["build", "--standalone", "-O2", "-o"]);
    process::arg(b, exe);
    process::arg(b, r.program);
    process::setenv(b, "GOOSE_CC", me);
    process::setenv(b, "GSPROF_CC", cc);
    process::setenv(b, "GSPROF_SAMPLER", sampler);
    if r.no_inline { process::setenv(b, "GSPROF_NO_INLINE", "1"); }
    if !r.verbose { b.stdout = process::NULL; }
    if process::run(b, e) != 0 || e != 0 { return fail(str("building ", r.program, " failed")); }

    // The run.
    let samples = str(r.work, "/samples.raw");
    var c = process::Cmd {};
    c.path.append(exe);
    process::arg(c, exe);
    for a in pargs { process::arg(c, a); }
    process::setenv(c, "GSPROF_OUT", samples);
    process::setenv(c, "GSPROF_HZ", str(r.hz));
    let code = process::run(c, e);
    if e != 0 { return fail(str("cannot run ", exe)); }

    var raw: u8[>..] = [];
    if !read_file(samples, raw) { return fail("the program wrote no samples"); }
    var p = Profile {};
    p.program.append(r.program);
    for a, i in pargs {
        if i > 0 { p.args.push(' '); }
        p.args.append(a);
    }
    if r.no_inline { p.options.append("no-inline"); }
    var err: u8[>..] = [];
    if !from_raw(p, raw, err) { return fail(err); }
    if r.out.len == 0 { r.out.append(stem); r.out.append(".gsprof"); }
    var saved: u8[>..] = [];
    write(p, saved);
    if !write_file(r.out, saved) { return fail(str("cannot write ", r.out)); }
    if !r.keep { remove_work(r.work); }

    if !r.quiet {
        var rep: u8[>..] = [];
        var keep: bool[>..] = [];
        keep.resize(p.st_off.len, true);
        top(p, rep, 15, false, false, keep);
        format(rep, "profile: ", r.out, "  (goose-pprof top|peek|tree|folded|speedscope ", r.out, ")\n");
        write_stderr(rep);
    }
    return if code < 0 { 128 } else { code };
}
