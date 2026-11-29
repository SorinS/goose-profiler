// A profile: its functions and its stacks, each stack with the CPU time
// (nanoseconds) and the number of samples behind it and the thread it ran
// on. Identical stacks of one thread are merged. Saved as text, one record
// a line (docs/design.md, "The .gsprof file"):
//
//   goose-pprof 1
//   program <path>          args <words>        platform <name>
//   hz <n>                  duration_ns <n>     samples <n>
//   dropped <n>             options <words>
//   f <id> <name>\t<c symbol>\t<module>        a function (module empty
//                                              for the program's own)
//   t <index> <name>                           a thread, by its first stack's
//                                              outermost function
//   s <ns> <count> <thread> <id> <id> ...      a stack, leaf first

import std;
import dictionary;

root struct Profile {
    program: u8[>..] = [],
    args: u8[>..] = [],
    platform: u8[>..] = [],
    options: u8[>..] = [],
    hz: i64 = 0,
    duration_ns: i64 = 0,
    samples: i64 = 0,
    dropped: i64 = 0,
    // Functions: their names in pool.
    pool: u8[>..] = [],
    fn_name: i64[>..] = [],   // offset, then length, of each: 2 per function
    fn_c: i64[>..] = [],
    fn_mod: i64[>..] = [],
    fn_index: dictionary<u64, i64> = dictionary<u64, i64> {},
    // Threads: a name each (the pool again).
    thread_name: i64[>..] = [],
    // Stacks: frames holds every stack's function ids, leaf first.
    frames: i64[>..] = [],
    st_off: i64[>..] = [],
    st_len: i64[>..] = [],
    st_ns: i64[>..] = [],
    st_count: i64[>..] = [],
    st_thread: i64[>..] = [],
    st_index: dictionary<u64, i64> = dictionary<u64, i64> {}
}

fn fn_count(p: Profile&) -> i64 { p.fn_name.len / 2 }
fn fn_name(p: Profile&, f: i64) -> const u8[:] { p.pool[p.fn_name[2 * f]..p.fn_name[2 * f] + p.fn_name[2 * f + 1]] }
fn fn_c(p: Profile&, f: i64) -> const u8[:] { p.pool[p.fn_c[2 * f]..p.fn_c[2 * f] + p.fn_c[2 * f + 1]] }
fn fn_mod(p: Profile&, f: i64) -> const u8[:] { p.pool[p.fn_mod[2 * f]..p.fn_mod[2 * f] + p.fn_mod[2 * f + 1]] }
fn thread_count(p: Profile&) -> i64 { p.thread_name.len / 2 }
fn thread_name(p: Profile&, t: i64) -> const u8[:] {
    p.pool[p.thread_name[2 * t]..p.thread_name[2 * t] + p.thread_name[2 * t + 1]]
}
fn stack(p: Profile&, s: i64) -> const i64[:] { p.frames[p.st_off[s]..p.st_off[s] + p.st_len[s]] }

fn total_ns(p: Profile&) -> i64 {
    var t: i64 = 0;
    for v in p.st_ns { t += v; }
    return t;
}

fn fnv(h: u64, s: const u8[:]) -> u64 {
    var x = h;
    for c in s { x = (x ^ c) * 1099511628211; }
    return x;
}

fn put_text(p: Profile&, where: i64[>..]&, s: const u8[:]) {
    where.push(p.pool.len);
    where.push(s.len);
    p.pool.append(s);
}

// The id of the function named name in module, added with its C symbol if
// new. A function is its Goose name and module: the C symbols of one
// Goose function (C's main and main_g, a function and its _er twin) are
// one function.
fn intern(p: Profile&, name: const u8[:], c: const u8[:], module: const u8[:]) -> i64 {
    var h = fnv(fnv(14695981039346656037, name) ^ 0x2f, module);
    for probe in 1000000 {
        var found: i64 = -1;
        let e = p.fn_index.get(h);
        if e { found = e; }
        if found < 0 {
            let id = fn_count(p);
            p.fn_index.insert(h, id);
            put_text(p, p.fn_name, name);
            put_text(p, p.fn_c, c);
            put_text(p, p.fn_mod, module);
            return id;
        }
        if fn_name(p, found) == name && fn_mod(p, found) == module { return found; }
        h += 1;
    }
    abort("intern: no free slot");
}

fn add_thread(p: Profile&, name: const u8[:]) -> i64 {
    put_text(p, p.thread_name, name);
    return thread_count(p) - 1;
}

// Adds ns of CPU time and count samples to the stack ids of thread t.
fn add(p: Profile&, t: i64, ids: const i64[:], ns: i64, count: i64) {
    var h: u64 = 14695981039346656037 ^ (t as u64);
    for id in ids { h = (h ^ (id as u64)) * 1099511628211; }
    for probe in 1000000 {
        var found: i64 = -1;
        let e = p.st_index.get(h);
        if e { found = e; }
        if found < 0 {
            p.st_index.insert(h, p.st_off.len);
            p.st_off.push(p.frames.len);
            p.st_len.push(ids.len);
            p.frames.append(ids);
            p.st_ns.push(ns);
            p.st_count.push(count);
            p.st_thread.push(t);
            return;
        }
        if p.st_thread[found] == t && stack(p, found) == ids {
            p.st_ns[found] += ns;
            p.st_count[found] += count;
            return;
        }
        h += 1;
    }
}

// The profile as text.
fn write(p: Profile&, out: u8[>..]&) {
    format(out, "goose-pprof 1\n");
    format(out, "program ", p.program, "\n");
    format(out, "args ", p.args, "\n");
    format(out, "platform ", p.platform, "\n");
    format(out, "hz ", p.hz, "\n");
    format(out, "duration_ns ", p.duration_ns, "\n");
    format(out, "samples ", p.samples, "\n");
    format(out, "dropped ", p.dropped, "\n");
    format(out, "options ", p.options, "\n");
    for f in fn_count(p) { format(out, "f ", f, " ", fn_name(p, f), "\t", fn_c(p, f), "\t", fn_mod(p, f), "\n"); }
    for t in thread_count(p) { format(out, "t ", t, " ", thread_name(p, t), "\n"); }
    for s in p.st_off.len {
        format(out, "s ", p.st_ns[s], " ", p.st_count[s], " ", p.st_thread[s]);
        for id in stack(p, s) { format(out, " ", id); }
        out.push('\n');
    }
}

fn int_of(s: const u8[:]) -> i64 {
    let v, ok = parse_int(s);
    return if ok { v } else { -1 };
}

// Reads a profile written by write; false, with err set, if text is not one.
fn read(p: Profile&, text: const u8[:], err: u8[>..]&) -> bool {
    var line_no = 0;
    var ok = true;
    var ids: i64[>..] = [];
    var pos: i64 = 0;
    while ok && pos < text.len {
        var e = pos;
        while e < text.len && text[e] != '\n' { e++; }
        let line = text[pos..e];
        pos = e + 1;
        line_no++;
        if line.len == 0 { continue; }
        if line_no == 1 {
            if line != "goose-pprof 1" { err.append("not a goose-pprof profile (version 1)"); ok = false; }
            continue;
        }
        let sp = find(line, " ");
        let key = if sp < 0 { line } else { line[..sp] };
        let rest = if sp < 0 { line[line.len..] } else { line[sp + 1..] };
        if key == "program" { p.program.append(rest); }
        else if key == "args" { p.args.append(rest); }
        else if key == "platform" { p.platform.append(rest); }
        else if key == "options" { p.options.append(rest); }
        else if key == "hz" { p.hz = int_of(rest); }
        else if key == "duration_ns" { p.duration_ns = int_of(rest); }
        else if key == "samples" { p.samples = int_of(rest); }
        else if key == "dropped" { p.dropped = int_of(rest); }
        else if key == "f" {
            let sp2 = find(rest, " ");
            let fields = split(rest[sp2 + 1..], '\t');
            if sp2 < 0 || fields.len != 3 || int_of(rest[..sp2]) != fn_count(p) {
                err.append(str("line ", line_no, ": bad function"));
                ok = false;
                continue;
            }
            intern(p, fields[0], fields[1], fields[2]);
        }
        else if key == "t" {
            let sp2 = find(rest, " ");
            if sp2 < 0 || int_of(rest[..sp2]) != thread_count(p) {
                err.append(str("line ", line_no, ": bad thread"));
                ok = false;
                continue;
            }
            add_thread(p, rest[sp2 + 1..]);
        }
        else if key == "s" {
            let w = split(rest, ' ');
            ids.clear();
            var good = w.len >= 4;
            if good {
                for k in w.len - 3 {
                    let id = int_of(w[3 + k]);
                    if id < 0 || id >= fn_count(p) { good = false; }
                    ids.push(id);
                }
            }
            let t = if good { int_of(w[2]) } else { -1 };
            if !good || t < 0 || t >= thread_count(p) {
                err.append(str("line ", line_no, ": bad stack"));
                ok = false;
                continue;
            }
            add(p, t, ids, int_of(w[0]), int_of(w[1]));
        }
    }
    if ok && line_no == 0 { err.append("empty file"); ok = false; }
    return ok;
}
