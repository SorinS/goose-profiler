// Profiles for other tools: folded stacks (Brendan Gregg's flamegraph.pl,
// inferno, speedscope's import) and speedscope's own JSON format.

import std;
import .profile;

// One line per stack, root first: `main;fib;fib 1234`, the number the
// stack's CPU time in microseconds (at least 1). With threads, each stack
// starts with its thread's name in brackets.
fn folded(p: Profile&, out: u8[>..]&, threads: bool, keep: const bool[:]) {
    for s in p.st_off.len {
        if !keep[s] { continue; }
        let ids = stack(p, s);
        if threads { format(out, "[", thread_name(p, p.st_thread[s]), "]"); }
        var k = ids.len - 1;
        while k >= 0 {
            if k < ids.len - 1 || threads { out.push(';'); }
            out.append(fn_name(p, ids[k]));
            k -= 1;
        }
        format(out, " ", max(1, p.st_ns[s] / 1000), "\n");
    }
}

fn json_string(out: u8[>..]&, s: const u8[:]) {
    out.push('"');
    for c in s {
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c < 0x20 { out.append("\\u00"); format_uint(out, c, 16, 2, '0'); }
        else { out.push(c); }
    }
    out.push('"');
}

// speedscope's file format (https://www.speedscope.app/file-format-schema.json):
// the functions as shared frames, and one "sampled" profile per thread
// whose samples are stacks (root first) weighted by nanoseconds.
fn speedscope(p: Profile&, out: u8[>..]&, keep: const bool[:]) {
    out.append("{\"$schema\":\"https://www.speedscope.app/file-format-schema.json\",\"exporter\":\"goose-pprof\",\"name\":");
    json_string(out, p.program);
    out.append(",\"activeProfileIndex\":0,\"shared\":{\"frames\":[");
    for f in fn_count(p) {
        if f > 0 { out.push(','); }
        out.append("{\"name\":");
        json_string(out, fn_name(p, f));
        if fn_mod(p, f).len > 0 {
            out.append(",\"file\":");
            json_string(out, fn_mod(p, f));
        }
        out.push('}');
    }
    out.append("]},\"profiles\":[");
    var first = true;
    for t in thread_count(p) {
        var total: i64 = 0;
        for s in p.st_off.len { if keep[s] && p.st_thread[s] == t { total += p.st_ns[s]; } }
        if total == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("{\"type\":\"sampled\",\"name\":");
        json_string(out, str("thread ", t, " (", thread_name(p, t), ")"));
        format(out, ",\"unit\":\"nanoseconds\",\"startValue\":0,\"endValue\":", total, ",\"samples\":[");
        var n = 0;
        for s in p.st_off.len {
            if !keep[s] || p.st_thread[s] != t { continue; }
            if n > 0 { out.push(','); }
            n++;
            out.push('[');
            let ids = stack(p, s);
            var k = ids.len - 1;
            while k >= 0 {
                format(out, ids[k]);
                if k > 0 { out.push(','); }
                k -= 1;
            }
            out.push(']');
        }
        out.append("],\"weights\":[");
        n = 0;
        for s in p.st_off.len {
            if !keep[s] || p.st_thread[s] != t { continue; }
            if n > 0 { out.push(','); }
            n++;
            format(out, p.st_ns[s]);
        }
        out.append("]}");
    }
    out.append("]}\n");
}
