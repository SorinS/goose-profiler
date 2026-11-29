// The text reports, after pprof's: top (flat and cumulative time by
// function), peek (a function's callers and callees), tree (the call tree
// from the roots) and diff (top's columns between two profiles).

import std;
import dictionary;
import regex;
import .profile;

// Appends ns as pprof writes a duration: 512us, 12.30ms, 1.25s.
fn dur(out: u8[>..]&, ns: i64) {
    var v = ns;
    if v < 0 { out.push('-'); v = -v; }
    if v >= 1000000000 { fixed(out, v / 10000000, 2); out.push('s'); return; }
    if v >= 1000000 { fixed(out, v / 10000, 2); out.append("ms"); return; }
    format(out, v / 1000, "us");
}

// Appends v / 10^places with that many decimals.
fn fixed(out: u8[>..]&, v: i64, places: i64) {
    var div: i64 = 1;
    for i in places { div *= 10; }
    format(out, v / div, ".");
    format_uint(out, (v % div) as u64, 10, places, '0');
}

fn pct(out: u8[>..]&, part: i64, total: i64) {
    if total <= 0 { out.append("0.00%"); return; }
    let neg = part < 0;
    let v = (if neg { -part } else { part }) * 10000 / total;
    if neg { out.push('-'); }
    fixed(out, v, 2);
    out.push('%');
}

// Appends s right-aligned in width columns.
fn right(out: u8[>..]&, s: const u8[:], width: i64) {
    for i in width - s.len { out.push(' '); }
    out.append(s);
}

fn cell_dur(out: u8[>..]&, ns: i64, width: i64) {
    var s: u8[>..] = [];
    dur(s, ns);
    right(out, s, width);
}

fn cell_pct(out: u8[>..]&, part: i64, total: i64, width: i64) {
    var s: u8[>..] = [];
    pct(s, part, total);
    right(out, s, width);
}

// Which stacks a report counts: those with a function matching focus (all
// when it is empty) and none matching ignore.
fn select(p: Profile&, focus: const u8[:], ignore: const u8[:], keep: bool[>..]&, err: u8[>..]&) -> bool {
    let nf = fn_count(p);
    var fmatch: bool[>..] = [];
    var imatch: bool[>..] = [];
    fmatch.resize(nf, focus.len == 0);
    imatch.resize(nf, false);
    if focus.len > 0 {
        var e: u8[>..] = [];
        var re = regex::compile(focus, e);
        if e.len > 0 { err.append(str("-focus: ", e)); return false; }
        for f in nf { fmatch[f] = regex::matches(re, fn_name(p, f)); }
    }
    if ignore.len > 0 {
        var e: u8[>..] = [];
        var re = regex::compile(ignore, e);
        if e.len > 0 { err.append(str("-ignore: ", e)); return false; }
        for f in nf { imatch[f] = regex::matches(re, fn_name(p, f)); }
    }
    keep.clear();
    for s in p.st_off.len {
        var any = focus.len == 0;
        var bad = false;
        for id in stack(p, s) {
            if fmatch[id] { any = true; }
            if imatch[id] { bad = true; }
        }
        keep.push(any && !bad);
    }
    return true;
}

// Flat and cumulative time of each function over the kept stacks of thread
// t (every thread when t < 0). A function counts once per stack in cum.
fn sums(p: Profile&, keep: const bool[:], t: i64, flat: i64[>..]&, cum: i64[>..]&) -> i64 {
    let nf = fn_count(p);
    flat.clear();
    cum.clear();
    flat.resize(nf, 0);
    cum.resize(nf, 0);
    var stamp: i64[>..] = [];
    stamp.resize(nf, -1);
    var total: i64 = 0;
    for s in p.st_off.len {
        if !keep[s] || (t >= 0 && p.st_thread[s] != t) { continue; }
        let ns = p.st_ns[s];
        let ids = stack(p, s);
        total += ns;
        if ids.len > 0 { flat[ids[0]] += ns; }
        for id in ids {
            if stamp[id] == s { continue; }
            stamp[id] = s;
            cum[id] += ns;
        }
    }
    return total;
}

fn header(p: Profile&, out: u8[>..]&, total: i64) {
    format(out, p.program);
    if p.args.len > 0 { format(out, " ", p.args); }
    out.push('\n');
    format(out, p.platform, ", ", p.hz, " Hz: ", p.samples, " samples, ");
    dur(out, total);
    out.append(" CPU in ");
    dur(out, p.duration_ns);
    out.append(" wall");
    if p.dropped > 0 { format(out, ", ", p.dropped, " dropped"); }
    if p.options.len > 0 { format(out, " (", p.options, ")"); }
    out.push('\n');
}

fn top_table(p: Profile&, out: u8[>..]&, flat: const i64[:], cum: const i64[:], total: i64, n: i64, by_cum: bool) {
    var order: i64[>..] = [];
    for f in flat.len { if flat[f] > 0 || cum[f] > 0 { order.push(f); } }
    if by_cum { stable_sort(order) { a, b => cum[a] > cum[b] || (cum[a] == cum[b] && flat[a] > flat[b]) }; }
    else { stable_sort(order) { a, b => flat[a] > flat[b] || (flat[a] == flat[b] && cum[a] > cum[b]) }; }
    let shown = min(n, order.len);
    var shown_flat: i64 = 0;
    for k in shown { shown_flat += flat[order[k]]; }
    out.append("Showing nodes accounting for ");
    dur(out, shown_flat);
    out.append(", ");
    pct(out, shown_flat, total);
    out.append(" of ");
    dur(out, total);
    out.append(" total");
    if shown < order.len { format(out, "; ", order.len - shown, " more not shown"); }
    out.push('\n');
    out.append("      flat   flat%    sum%        cum    cum%\n");
    var sum: i64 = 0;
    for k in shown {
        let f = order[k];
        sum += flat[f];
        cell_dur(out, flat[f], 10);
        cell_pct(out, flat[f], total, 8);
        cell_pct(out, sum, total, 8);
        cell_dur(out, cum[f], 11);
        cell_pct(out, cum[f], total, 8);
        out.append("  ");
        out.append(fn_name(p, f));
        if fn_mod(p, f).len > 0 { format(out, "  (", fn_mod(p, f), ")"); }
        out.push('\n');
    }
}

// pprof's top: the n functions with the most flat time (cum time with
// by_cum), over all threads or, with per_thread, a table per thread.
fn top(p: Profile&, out: u8[>..]&, n: i64, by_cum: bool, per_thread: bool, keep: const bool[:]) {
    var flat: i64[>..] = [];
    var cum: i64[>..] = [];
    let total = sums(p, keep, -1, flat, cum);
    header(p, out, total);
    if !per_thread {
        top_table(p, out, flat, cum, total, n, by_cum);
        return;
    }
    for t in thread_count(p) {
        let tt = sums(p, keep, t, flat, cum);
        if tt == 0 { continue; }
        format(out, "\nthread ", t, " (", thread_name(p, t), "): ");
        dur(out, tt);
        out.push('\n');
        top_table(p, out, flat, cum, tt, n, by_cum);
    }
}

// pprof's peek: for each function matching pattern, who called it and
// what it called, with the time spent there.
fn peek(p: Profile&, out: u8[>..]&, pattern: const u8[:], keep: const bool[:], err: u8[>..]&) -> bool {
    var e: u8[>..] = [];
    var re = regex::compile(pattern, e);
    if e.len > 0 { err.append(e); return false; }
    var flat: i64[>..] = [];
    var cum: i64[>..] = [];
    let total = sums(p, keep, -1, flat, cum);
    header(p, out, total);
    let nf = fn_count(p);
    var callers: i64[>..] = [];
    var callees: i64[>..] = [];
    var cstamp: i64[>..] = [];
    var estamp: i64[>..] = [];
    var found = false;
    for f in nf {
        if cum[f] == 0 || !regex::matches(re, fn_name(p, f)) { continue; }
        found = true;
        callers.clear(); callers.resize(nf, 0);
        callees.clear(); callees.resize(nf, 0);
        cstamp.clear(); cstamp.resize(nf, -1);
        estamp.clear(); estamp.resize(nf, -1);
        var root_ns: i64 = 0;
        for s in p.st_off.len {
            if !keep[s] { continue; }
            let ids = stack(p, s);
            let ns = p.st_ns[s];
            var at_root = false;
            for k in ids.len {
                if ids[k] != f { continue; }
                if k + 1 < ids.len {
                    let c = ids[k + 1];
                    if cstamp[c] != s { cstamp[c] = s; callers[c] += ns; }
                } else {
                    at_root = true;
                }
                if k > 0 {
                    let c = ids[k - 1];
                    if estamp[c] != s { estamp[c] = s; callees[c] += ns; }
                }
            }
            if at_root { root_ns += ns; }
        }
        out.append("\n");
        out.append(fn_name(p, f));
        out.append("   flat ");
        dur(out, flat[f]);
        out.push(' ');
        pct(out, flat[f], total);
        out.append("   cum ");
        dur(out, cum[f]);
        out.push(' ');
        pct(out, cum[f], total);
        out.append("\n  called from:\n");
        list_rel(p, out, callers, cum[f]);
        if root_ns > 0 {
            cell_dur(out, root_ns, 12);
            cell_pct(out, root_ns, cum[f], 9);
            out.append("  (the thread's start)\n");
        }
        out.append("  calls:\n");
        list_rel(p, out, callees, cum[f]);
        if flat[f] > 0 {
            cell_dur(out, flat[f], 12);
            cell_pct(out, flat[f], cum[f], 9);
            out.append("  (itself)\n");
        }
    }
    if !found { err.append(str("no function matches ", pattern)); return false; }
    return true;
}

fn list_rel(p: Profile&, out: u8[>..]&, w: const i64[:], of: i64) {
    var order: i64[>..] = [];
    for f in w.len { if w[f] > 0 { order.push(f); } }
    stable_sort(order) { a, b => w[a] > w[b] };
    for f in order {
        cell_dur(out, w[f], 12);
        cell_pct(out, w[f], of, 9);
        out.append("  ");
        out.append(fn_name(p, f));
        out.push('\n');
    }
}

// The call tree from each thread's roots: every node with its cum time,
// its share of the total, and its own (flat) time; nodes under min_bp
// basis points (hundredths of a percent) of the total are left out.
fn tree(p: Profile&, out: u8[>..]&, min_bp: i64, keep: const bool[:]) {
    var flat: i64[>..] = [];
    var cum: i64[>..] = [];
    let total = sums(p, keep, -1, flat, cum);
    header(p, out, total);
    // Nodes: parent (-1 for a root), function, cum and own time.
    var parent: i64[>..] = [];
    var fid: i64[>..] = [];
    var ncum: i64[>..] = [];
    var nown: i64[>..] = [];
    var index = dictionary<u64, i64> {};
    for s in p.st_off.len {
        if !keep[s] { continue; }
        let ids = stack(p, s);
        let ns = p.st_ns[s];
        var at: i64 = -1;
        var k = ids.len - 1;
        while k >= 0 {
            var h: u64 = ((at + 1) as u64) * 0x9e3779b97f4a7c15 ^ (ids[k] as u64);
            var node: i64 = -1;
            for probe in 1000000 {
                var found: i64 = -1;
                let e = index.get(h);
                if e { found = e; }
                if found < 0 {
                    node = parent.len;
                    index.insert(h, node);
                    parent.push(at);
                    fid.push(ids[k]);
                    ncum.push(0);
                    nown.push(0);
                    break;
                }
                if parent[found] == at && fid[found] == ids[k] { node = found; break; }
                h += 1;
            }
            ncum[node] += ns;
            if k == 0 { nown[node] += ns; }
            at = node;
            k -= 1;
        }
    }
    // Children of each node, heaviest first.
    let nn = parent.len;
    var count: i64[>..] = [];
    count.resize(nn + 1, 0);
    for i in nn { count[parent[i] + 1] += 1; }
    var start: i64[>..] = [];
    start.resize(nn + 2, 0);
    for i in nn + 1 { start[i + 1] = start[i] + count[i]; }
    var fill: i64[>..] = [];
    fill.append(start[..nn + 1]);
    var kids: i64[>..] = [];
    kids.resize(nn, 0);
    for i in nn {
        kids[fill[parent[i] + 1]] = i;
        fill[parent[i] + 1] += 1;
    }
    for g in nn + 1 {
        let part = kids[start[g]..start[g + 1]];
        stable_sort(part) { a, b => ncum[a] > ncum[b] };
    }
    out.append("        cum    cum%       flat  function\n");
    // Depth-first: a stack of nodes, with their depths.
    var todo: i64[>..] = [];
    var depth: i64[>..] = [];
    var k = start[1] - 1;
    while k >= start[0] { todo.push(kids[k]); depth.push(0); k -= 1; }
    var hidden: i64 = 0;
    while todo.len > 0 {
        let node = todo[todo.len - 1];
        let d = depth[depth.len - 1];
        todo.resize(todo.len - 1);
        depth.resize(depth.len - 1);
        if ncum[node] * 10000 < total * min_bp { hidden++; continue; }
        cell_dur(out, ncum[node], 11);
        cell_pct(out, ncum[node], total, 8);
        cell_dur(out, nown[node], 11);
        out.append("  ");
        for i in d { out.append(if i < 40 { "  " } else { "" }); }
        if d > 40 { format(out, "(", d, " deep) "); }
        out.append(fn_name(p, fid[node]));
        out.push('\n');
        var c = start[node + 2] - 1;
        while c >= start[node + 1] { todo.push(kids[c]); depth.push(d + 1); c -= 1; }
    }
    if hidden > 0 {
        format(out, "(", hidden, " nodes under ");
        fixed(out, min_bp, 2);
        out.append("% not shown)\n");
    }
}

// pprof's -diff_base: each function's flat and cum time in base and in
// p, by name, the largest changes in flat time first.
fn diff(base: Profile&, p: Profile&, out: u8[>..]&, n: i64, keep_base: const bool[:], keep: const bool[:]) {
    var bflat: i64[>..] = [];
    var bcum: i64[>..] = [];
    var flat: i64[>..] = [];
    var cum: i64[>..] = [];
    let btotal = sums(base, keep_base, -1, bflat, bcum);
    let total = sums(p, keep, -1, flat, cum);
    // The functions of both, by name: p's ids, then base's missing from p.
    var names = dictionary<u64, i64> {};
    var df: i64[>..] = [];     // per row: flat in base, flat in p, cum in base, cum in p
    var row_p: i64[>..] = [];  // the row's function in p, or -1
    var row_b: i64[>..] = [];  // in base, or -1
    for f in fn_count(p) {
        if flat[f] == 0 && cum[f] == 0 { continue; }
        names.insert(fnv(fnv(14695981039346656037, fn_name(p, f)), fn_mod(p, f)), row_p.len);
        row_p.push(f);
        row_b.push(-1);
    }
    for f in fn_count(base) {
        if bflat[f] == 0 && bcum[f] == 0 { continue; }
        var row: i64 = -1;
        let e = names.get(fnv(fnv(14695981039346656037, fn_name(base, f)), fn_mod(base, f)));
        if e { row = e; }
        if row >= 0 && fn_name(p, row_p[row]) == fn_name(base, f) {
            row_b[row] = f;
        } else {
            row_p.push(-1);
            row_b.push(f);
        }
    }
    let rows = row_p.len;
    for r in rows {
        df.push(if row_b[r] >= 0 { bflat[row_b[r]] } else { 0 });
        df.push(if row_p[r] >= 0 { flat[row_p[r]] } else { 0 });
        df.push(if row_b[r] >= 0 { bcum[row_b[r]] } else { 0 });
        df.push(if row_p[r] >= 0 { cum[row_p[r]] } else { 0 });
    }
    var order: i64[>..] = [];
    for r in rows { order.push(r); }
    stable_sort(order) { a, b => abs(df[4 * a + 1] - df[4 * a]) > abs(df[4 * b + 1] - df[4 * b]) };
    format(out, "base: ", base.program, ", ");
    dur(out, btotal);
    out.append(" CPU\nnew:  ");
    format(out, p.program, ", ");
    dur(out, total);
    out.append(" CPU (");
    pct(out, total - btotal, btotal);
    out.append(")\n");
    out.append("  flat base   flat new      delta   delta%   cum base    cum new  function\n");
    for k in min(n, rows) {
        let r = order[k];
        let b = df[4 * r];
        let a = df[4 * r + 1];
        cell_dur(out, b, 11);
        cell_dur(out, a, 11);
        var d: u8[>..] = [];
        if a >= b { d.push('+'); }
        dur(d, a - b);
        right(out, d, 11);
        var dp: u8[>..] = [];
        if a >= b { dp.push('+'); }
        pct(dp, a - b, btotal);
        right(out, dp, 9);
        cell_dur(out, df[4 * r + 2], 11);
        cell_dur(out, df[4 * r + 3], 11);
        out.append("  ");
        out.append(if row_p[r] >= 0 { fn_name(p, row_p[r]) } else { fn_name(base, row_b[r]) });
        out.push('\n');
    }
}
