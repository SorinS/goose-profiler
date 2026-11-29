// goose-pprof as the C compiler of the program it profiles. `record` runs
// `goose build` with GOOSE_CC pointing at goose-pprof itself and
// GSPROF_CC naming the real compiler; goose then runs this for its
// probes (--version) and for the one command that compiles and links the
// program's C. That command gets the sampler and these flags:
//
//   -fno-omit-frame-pointer, -mno-omit-leaf-frame-pointer, and
//   -mllvm -enable-shrink-wrap=false (clang) or -fno-shrink-wrap (GCC)
//                      every function on the chain the sampler walks, with
//                      its frame made on entry (what the compiler refuses
//                      is left out)
//   -D_Exit=gsprof_exit -D_exit=gsprof__exit
//                      the runtime's exits write the last samples first
//   -Dnanosleep=gsprof_nanosleep
//                      a sleep goes on after the sampler's signal
//   -fno-inline        with record -no-inline
//
// The sampler is compiled on its own, without the renames.

import std;
import os;
import gslib.sys;
import gslib.sys.process;

fn run_cc(cc: const u8[:], words: const u8[:][:], quiet: bool) -> i64 {
    var c = process::Cmd {};
    c.path.append(cc);
    process::arg(c, cc);
    process::args(c, words);
    if quiet { c.stdout = process::NULL; c.stderr = process::NULL; }
    var e: i64 = 0;
    let code = process::run(c, e);
    if e != 0 {
        write_stderr(str("goose-pprof: cannot run ", cc, " (error ", e, ")\n"));
        return 1;
    }
    return code;
}

// Windows: the program's addresses are named from its PDB after the run,
// so the C gets debug information (/Z7, or -g for clang, which makes the
// link write the PDB) and the link /DEBUG, which on its own would also turn
// off the release link's /OPT:REF: it is given back. /OPT:ICF stays off:
// it gives functions with the same machine code one address, and so one
// name. The x64 unwind data the sampler walks is always there, so no flags
// for frames.
// MSVC's link takes its options from the LINK environment variable, past
// whatever response files goose passes.
fn cc_windows(cc: const u8[:], words: const u8[:][:], sampler: const u8[:], links: bool, no_inline: bool) -> i64 {
    var style: u8[>..] = [];
    env("GSPROF_STYLE", style);
    let msvc = style == "msvc";
    var obj: u8[>..] = [];
    obj.append(sampler[..sampler.len - 2]);
    obj.append(if msvc { ".obj" } else { ".o" });
    let fo = str("/Fo:", obj);
    if links {
        var sw: const u8[:][>..] = [];
        if msvc {
            sw.push("/nologo");
            sw.push("/O2");
            sw.push("/c");
            sw.push(sampler);
            sw.push(fo);
        } else {
            sw.push("-O2");
            sw.push("-c");
            sw.push(sampler);
            sw.push("-o");
            sw.push(obj);
        }
        if run_cc(cc, sw, false) != 0 {
            write_stderr("goose-pprof: the sampler does not compile with this C compiler\n");
            return 1;
        }
    }
    var all: const u8[:][>..] = [];
    if msvc {
        all.push("/Z7");
        all.push("/D_Exit=gsprof_exit");
        all.push("/D_exit=gsprof__exit");
        if no_inline { all.push("/Ob0"); }
    } else {
        all.push("-g");
        all.push("-D_Exit=gsprof_exit");
        all.push("-D_exit=gsprof__exit");
        if no_inline { all.push("-fno-inline"); }
    }
    var added = !links;
    for w in words {
        all.push(w);
        if !added && ends_with(w, ".c") { all.push(obj); added = true; }
    }
    if links && !msvc && find(cc, "clang") >= 0 { all.push("-Wl,/OPT:REF,/OPT:NOICF"); }
    var c = process::Cmd {};
    c.path.append(cc);
    process::arg(c, cc);
    process::args(c, all);
    if links && msvc {
        var link: u8[>..] = [];
        env("LINK", link);
        process::setenv(c, "LINK", str(link, if link.len > 0 { " " } else { "" }, "/DEBUG /OPT:REF /OPT:NOICF"));
    }
    var e: i64 = 0;
    let code = process::run(c, e);
    if e != 0 {
        write_stderr(str("goose-pprof: cannot run ", cc, " (error ", e, ")\n"));
        return 1;
    }
    return code;
}

fn cc_main() -> i64 {
    var cc: u8[>..] = [];
    var sampler: u8[>..] = [];
    var no_inline: u8[>..] = [];
    env("GSPROF_CC", cc);
    env("GSPROF_SAMPLER", sampler);
    env("GSPROF_NO_INLINE", no_inline);
    let argv = args();
    var words: const u8[:][>..] = [];
    var compiles = false;
    var links = true;
    for k in argv.len - 1 {
        words.push(argv[k + 1]);
        if ends_with(argv[k + 1], ".c") { compiles = true; }
        if argv[k + 1] == "-c" || argv[k + 1] == "/c" { links = false; }
    }
    if !compiles || sampler.len == 0 { return run_cc(cc, words, false); }
    if sys::is_windows() { return cc_windows(cc, words, sampler, links, no_inline.len > 0); }

    var obj: u8[>..] = [];
    obj.append(sampler[..sampler.len - 2]);
    obj.append(".o");
    // The first of these the compiler takes, tried on the sampler: clang's
    // and GCC's ways to turn shrink-wrapping off, so that every function
    // sets up its frame on entry rather than only on its paths that call.
    var extra: const u8[:][>..] = [];
    var found = false;
    for set in 4 {
        extra.clear();
        if set < 3 { extra.push("-mno-omit-leaf-frame-pointer"); }
        if set == 0 { extra.push("-mllvm"); extra.push("-enable-shrink-wrap=false"); }
        if set == 1 { extra.push("-fno-shrink-wrap"); }
        var sw: const u8[:][>..] = [];
        sw.push("-O2");
        sw.push("-fno-omit-frame-pointer");
        sw.append(extra);
        sw.push("-c");
        sw.push(sampler);
        sw.push("-o");
        sw.push(obj);
        if run_cc(cc, sw, set < 3) == 0 { found = true; break; }
    }
    if !found {
        write_stderr("goose-pprof: the sampler does not compile with this C compiler\n");
        return 1;
    }
    var all: const u8[:][>..] = [];
    all.push("-fno-omit-frame-pointer");
    all.append(extra);
    all.push("-D_Exit=gsprof_exit");
    all.push("-D_exit=gsprof__exit");
    all.push("-Dnanosleep=gsprof_nanosleep");
    if no_inline.len > 0 { all.push("-fno-inline"); }
    // A package's C (-c) gets the flags; the program's link gets the
    // sampler too. goose keeps these objects apart from a normal build's,
    // since its toolchain id comes from this executable's path.
    var added = !links;
    for w in words {
        all.push(w);
        if !added && ends_with(w, ".c") { all.push(obj); added = true; }
    }
    return run_cc(cc, all, false);
}
