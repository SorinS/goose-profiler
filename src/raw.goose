// The sampler's raw file (sampler/gsprof.c has its layout) made into a
// profile: every address named from the program's symbol table, or from
// the sampler's own records for addresses in libraries. On Windows every
// address has a record (the program's own with the module ""), made from
// the PDB after the run.

import std;
import dictionary;
import .bytes;
import .names;
import .profile;
import .symbols;

// What an address resolved to.
root struct Resolved {
    fid: i64[>..] = [],      // the function's id in the profile
    key: i64[>..] = [],      // its C symbol: an index in the program's
                             // symbols, or 1e12 + a library record's, or -1
    entry: bool[>..] = [],   // starts the program or a thread (names.goose)
    by_pc: dictionary<u64, i64> = dictionary<u64, i64> {}
}

// Library symbols the sampler named: "module\tsymbol" by address.
root struct Libs {
    text: u8[>..] = [],
    off: i64[>..] = [],      // offset, length: 2 per record
    by_pc: dictionary<u64, i64> = dictionary<u64, i64> {},
    by_text: dictionary<u64, i64> = dictionary<u64, i64> {}   // a key for each symbol
}

fn lib_text(l: Libs&, i: i64) -> const u8[:] { l.text[l.off[2 * i]..l.off[2 * i] + l.off[2 * i + 1]] }

fn hex_addr(a: u64) -> u8[>..] {
    var s: u8[>..] = [];
    s.append("0x");
    format_uint(s, a, 16);
    return s;
}

// The resolution of address a (a return address already stepped back into
// its call), cached.
fn resolve(p: Profile&, r: Resolved&, l: Libs&, syms: Symbols&, slide: u64, a: u64) -> i64 {
    var cached: i64 = -1;
    let e = r.by_pc.get(a);
    if e { cached = e; }
    if cached >= 0 { return cached; }
    var name: u8[>..] = [];
    var key: i64 = -1;
    var entry = false;
    var fid: i64 = -1;
    var li: i64 = -1;
    let le = l.by_pc.get(a + 1);   // the sampler named the address as sampled
    if le { li = le; }
    if li < 0 {
        let le0 = l.by_pc.get(a);
        if le0 { li = le0; }
    }
    if li >= 0 {
        let t = lib_text(l, li);
        let tab = find(t, "\t");
        let module = if tab < 0 { t[..0] } else { t[..tab] };
        let sym = if tab < 0 { t } else { t[tab + 1..] };
        // One key for each symbol, not each address: a function calling
        // itself stays two frames (see from_raw).
        let h = fnv(14695981039346656037, t);
        var k: i64 = -1;
        let ke = l.by_text.get(h);
        if ke { k = ke; }
        if k < 0 {
            k = l.by_text.count;
            l.by_text.insert(h, k);
        }
        key = 1000000000000 + k;
        entry = is_entry(sym) || sym == "?";
        if tab == 0 && sym != "?" {
            goose_name(name, sym);
            fid = intern(p, name, sym, "");
        } else {
            fid = intern(p, sym, sym, module);
        }
    } else {
        let i = lookup(syms, a - slide);
        if i >= 0 {
            let c = sym_name(syms, i);
            goose_name(name, c);
            key = i;
            entry = is_entry(c);
            fid = intern(p, name, c, "");
        } else {
            let h = hex_addr(a);
            fid = intern(p, h, h, "?");
        }
    }
    let slot = r.fid.len;
    r.fid.push(fid);
    r.key.push(key);
    r.entry.push(entry);
    r.by_pc.insert(a, slot);
    return slot;
}

// Builds p from the raw file; false, with err set, if it can't.
fn from_raw(p: Profile&, raw: const u8[:], err: u8[>..]&) -> bool {
    if raw.len < 48 || raw[..8] != "GSPROF1\x00" {
        err.append("no samples: the program did not start the sampler");
        return false;
    }
    p.hz = le32(raw, 12);
    var slide = le64(raw, 16);
    let base = le64(raw, 24);
    let start = le64(raw, 32);
    var o: i64 = 40;
    let plen = le32(raw, o);
    p.platform.append(raw[o + 4..o + 4 + plen]);
    o += 4 + plen;
    let elen = le32(raw, o);
    let exe = raw[o + 4..o + 4 + elen];
    o += 4 + elen;
    if p.program.len == 0 { p.program.append(exe); }

    var syms = Symbols {};
    if p.platform != "windows" {
        if !load(syms, exe) { err.append(syms.error); return false; }
        if syms.pie { slide = base - syms.load_vaddr; }
    }
    // On x86-64 the sampler's "link register" is the word at the stack
    // pointer, a return address only on a function's first instruction.
    let x86 = syms.x86;

    // The library records first: the sampler writes each before the first
    // sample that needs it, but a sample may be read before its record.
    var l = Libs {};
    var q = o;
    while q + 4 <= raw.len {
        let tag = le32(raw, q);
        if tag == 1 {
            q += 32 + 8 * le32(raw, q + 4);
        } else if tag == 2 {
            let n = le32(raw, q + 12);
            l.by_pc.insert(le64(raw, q + 4), l.off.len / 2);
            l.off.push(l.text.len);
            l.off.push(n);
            l.text.append(raw[q + 16..min(q + 16 + n, raw.len)]);
            q += 16 + n;
        } else if tag == 3 {
            q += 28;
        } else if tag == 4 {
            q += 24 + le32(raw, q + 20);
        } else {
            break;
        }
    }

    var r = Resolved {};
    var threads = dictionary<u64, i64> {};
    var slots: i64[>..] = [];
    var ids: i64[>..] = [];
    var samples: i64 = 0;
    var ended = false;
    while o + 4 <= raw.len {
        let tag = le32(raw, o);
        if tag == 1 {
            let depth = le32(raw, o + 4);
            if o + 32 + 8 * depth > raw.len { break; }   // cut short
            let tid = le64(raw, o + 8);
            let ns = le64(raw, o + 16) as! i64;
            let lr = le64(raw, o + 24);
            slots.clear();
            let pc0 = le64(raw, o + 32);
            for j in depth {
                let pc = le64(raw, o + 32 + 8 * j);
                slots.push(resolve(p, r, l, syms, slide, if j == 0 { pc } else { pc - 1 }));
            }
            o += 32 + 8 * depth;
            samples++;
            // A function that has not made its frame yet returns through
            // the link register (on x86-64, the word at the stack pointer),
            // and the frame chain skips its caller: the caller is put back
            // when that address is in neither the function nor the next
            // frame. The program is built so that its functions make their
            // frames on entry, so for them that is only in their first
            // instructions (after them the link register is a scratch
            // register, and the stack's top any value); a library's leaf
            // may never make a frame.
            var early = true;
            if slots.len > 0 && r.key[slots[0]] >= 0 && r.key[slots[0]] < 1000000000000 {
                early = pc0 - slide - syms.addr[r.key[slots[0]]] <= (if x86 { 0 } else { 12 });
            }
            if lr != 0 && slots.len > 0 && early {
                let s = resolve(p, r, l, syms, slide, lr - 1);
                if r.key[s] != r.key[slots[0]] && (slots.len < 2 || r.key[s] != r.key[slots[1]]) {
                    slots.push(0);
                    var k = slots.len - 1;
                    while k > 1 { slots[k] = slots[k - 1]; k -= 1; }
                    slots[1] = s;
                }
            }
            // Below main or a thread's function: dyld, libc, pthread.
            var n = slots.len;
            while n > 1 && r.entry[slots[n - 1]] { n -= 1; }
            // One Goose function's C symbols calling each other (C's main
            // and main_g) are one frame; a function calling itself stays.
            ids.clear();
            var prev_key: i64 = -2;
            for k in n {
                let fid = r.fid[slots[k]];
                let key = r.key[slots[k]];
                if ids.len > 0 && ids[ids.len - 1] == fid && key != prev_key { prev_key = key; continue; }
                ids.push(fid);
                prev_key = key;
            }
            // The sampler's own writing, at the program's exit: its cost,
            // not the program's.
            var own = false;
            for id in ids { if starts_with(fn_name(p, id), "runtime::gsprof_") { own = true; } }
            if own { continue; }
            var t: i64 = -1;
            let te = threads.get(tid);
            if te { t = te; }
            if t < 0 {
                t = add_thread(p, "?");
                threads.insert(tid, t);
            }
            add(p, t, ids, ns, 1);
        } else if tag == 2 {
            o += 16 + le32(raw, o + 12);
        } else if tag == 3 {
            p.duration_ns = (le64(raw, o + 4) - start) as! i64;
            p.dropped = le64(raw, o + 20) as! i64;
            ended = true;
            o += 28;
        } else if tag == 4 {
            o += 24 + le32(raw, o + 20);
        } else {
            break;
        }
    }
    p.samples = samples;
    // Each thread is named by the outermost function of its heaviest stack.
    var best: i64[>..] = [];
    best.resize(thread_count(p), -1);
    for s in p.st_off.len {
        let t = p.st_thread[s];
        if p.st_len[s] > 0 && (best[t] < 0 || p.st_ns[s] > p.st_ns[best[t]]) { best[t] = s; }
    }
    for t in thread_count(p) {
        if best[t] < 0 { continue; }
        let ids = stack(p, best[t]);
        let root = ids[ids.len - 1];
        p.thread_name[2 * t] = p.fn_name[2 * root];
        p.thread_name[2 * t + 1] = p.fn_name[2 * root + 1];
    }
    if !ended { p.options.append(if p.options.len > 0 { " truncated" } else { "truncated" }); }
    return true;
}
