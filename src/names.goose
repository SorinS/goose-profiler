// Goose names for the C symbols goose generates (docs/design.md, "Names").
//
// goose names a function's C symbol `leaf_g`, or `ns_leaf_g<n>` in a
// namespace whose name has n characters, then adds
//   _<k>            when the name has several live instances (overloads,
//                   generic instances) or would collide: k is goose's own
//                   number, shown as name#k;
//   _er             the element-run twin of a function returning a
//                   variable-size array: the same Goose function;
//   _simd1, _simd2  the AVX2 and AVX-512 versions of a `simd fn` (the plain
//                   name is the version chooser): name [avx2], [avx512].
// `main_g` is main, and C's own main (which main_g is usually inlined into)
// is main as well. `gs_tmain_<f>` starts a thread running f; other `gs_`
// functions are goose's runtime. Anything else (a package's C, libc) keeps
// its C name.

import std;

fn is_digits(s: const u8[:]) -> bool {
    if s.len == 0 { return false; }
    for c in s { if c < '0' || c > '9' { return false; } }
    return true;
}

fn last_index(s: const u8[:], c: u8) -> i64 {
    var i = s.len - 1;
    while i >= 0 {
        if s[i] == c { return i; }
        i -= 1;
    }
    return -1;
}

// Appends the Goose name of a function goose generated, or returns false
// (and appends nothing) when c is not one.
fn goose_fn(out: u8[>..]&, c: const u8[:]) -> bool {
    var s = c;
    var variant: const u8[:] = "";
    if ends_with(s, "_simd1") { s = s[..s.len - 6]; variant = " [avx2]"; }
    else if ends_with(s, "_simd2") { s = s[..s.len - 6]; variant = " [avx512]"; }
    else if ends_with(s, "_er") { s = s[..s.len - 3]; }
    // Numbers after the _g part: the first is the instance's.
    var instance = c[c.len..];
    for round in 4 {
        let u = last_index(s, '_');
        if u < 0 || !is_digits(s[u + 1..]) { break; }
        instance = s[u + 1..];
        s = s[..u];
    }
    let u = last_index(s, '_');
    if u <= 0 || u + 1 >= s.len || s[u + 1] != 'g' { return false; }
    let nslen = s[u + 2..];
    if nslen.len > 0 && !is_digits(nslen) { return false; }
    let base = s[..u];
    var n: i64 = 0;
    if nslen.len > 0 {
        let v, ok = parse_int(nslen);
        if !ok { return false; }
        n = v;
    }
    if n > 0 {
        if n + 1 >= base.len || base[n] != '_' { return false; }
        out.append(base[..n]);
        out.append("::");
        out.append(base[n + 1..]);
    } else {
        out.append(base);
    }
    if instance.len > 0 { out.push('#'); out.append(instance); }
    out.append(variant);
    return true;
}

// Appends the name a report shows for a C function of the program.
fn goose_name(out: u8[>..]&, c: const u8[:]) {
    if c == "main" { out.append("main"); return; }
    if starts_with(c, "gs_tmain_") {
        let f = c[9..];
        if !goose_fn(out, f) { out.append(f); }
        return;
    }
    if starts_with(c, "gs_") || starts_with(c, "gsprof_") {
        out.append("runtime::");
        out.append(c);
        return;
    }
    if !goose_fn(out, c) { out.append(c); }
}

// Whether a frame belongs to what runs a program or a thread before its
// Goose code (dyld's start, libc's and pthread's entries, the C runtime's
// and Windows' thread starts, the runtime's thread start): a report starts
// each stack below the outermost of these.
fn is_entry(c: const u8[:]) -> bool {
    return c == "start" || c == "_start" || c == "__libc_start_main" || c == "__libc_start_call_main" ||
           c == "thread_start" || c == "_pthread_start" || c == "start_thread" || c == "clone" ||
           c == "clone3" || c == "gs_thread_main" || c == "gs_thread_run" || c == "BaseThreadInitThunk" ||
           c == "RtlUserThreadStart" || c == "mainCRTStartup" || c == "__scrt_common_main_seh" ||
           c == "__scrt_common_main" || c == "invoke_main";
}
