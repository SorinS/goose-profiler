// The function symbols of an executable, from its own symbol table: Mach-O
// 64 (LC_SYMTAB) or ELF64 (.symtab). goose's functions are all `static`,
// and `goose build` does not strip, so every function C kept has one. The
// table is sorted by address; `lookup` finds the function holding a
// link-time address.

import std;
import .bytes;

root struct Symbols {
    addr: u64[>..] = [],      // link-time address, ascending
    size: u64[>..] = [],      // 0 where the format has no sizes (Mach-O)
    name_off: i64[>..] = [],  // the name in pool
    name_len: i64[>..] = [],
    pool: u8[>..] = [],
    pie: bool = false,        // ELF: link-time addresses start at 0
    load_vaddr: u64 = 0,      // ELF: the lowest PT_LOAD address
    x86: bool = false,        // x86-64 code (else arm64)
    error: u8[>..] = []
}

fn sym_name(s: Symbols&, i: i64) -> const u8[:] { s.pool[s.name_off[i]..s.name_off[i] + s.name_len[i]] }

// Reads path's symbols into s; false, with s.error set, if it can't.
fn load(s: Symbols&, path: const u8[:]) -> bool {
    var b: u8[>..] = [];
    if !read_file(path, b) {
        s.error.append(str("cannot read ", path));
        return false;
    }
    var addr: u64[>..] = [];
    var size: u64[>..] = [];
    var off: i64[>..] = [];
    var len: i64[>..] = [];
    var pool: u8[>..] = [];
    if b.len >= 4 && le32(b, 0) == 0xfeedfacf {
        s.x86 = le32(b, 4) == 0x01000007;   // CPU_TYPE_X86_64
        if !macho(s, b, addr, size, off, len, pool) { return false; }
    } else if b.len >= 64 && b[0] == 0x7f && b[1] == 'E' && b[2] == 'L' && b[3] == 'F' && b[4] == 2 {
        if !elf(s, b, addr, size, off, len, pool) { return false; }
    } else {
        s.error.append(str(path, ": not a 64-bit Mach-O or ELF executable"));
        return false;
    }
    // Sorted by address; of symbols at one address, the first kept.
    var idx: i64[>..] = [];
    for i in addr.len { idx.push(i); }
    stable_sort(idx) { x, y => addr[x] < addr[y] };
    s.pool.append(pool);
    for k in idx.len {
        let i = idx[k];
        if s.addr.len > 0 && s.addr[s.addr.len - 1] == addr[i] { continue; }
        s.addr.push(addr[i]);
        s.size.push(size[i]);
        s.name_off.push(off[i]);
        s.name_len.push(len[i]);
    }
    if s.addr.len == 0 {
        s.error.append(str(path, ": no function symbols (stripped?)"));
        return false;
    }
    return true;
}

fn macho(s: Symbols&, b: const u8[:], addr: u64[>..]&, size: u64[>..]&, off: i64[>..]&, len: i64[>..]&,
         pool: u8[>..]&) -> bool {
    let ncmds = le32(b, 16);
    // The sections holding code, by their number (1 up, across segments).
    var code: bool[>..] = [];
    code.push(false);
    var p: i64 = 32;
    for c in ncmds {
        let cmd = le32(b, p);
        let cmdsize = le32(b, p + 4);
        if cmdsize < 8 { break; }
        if cmd == 0x19 {   // LC_SEGMENT_64: 80-byte sections after 72 bytes
            for k in le32(b, p + 64) {
                // S_ATTR_PURE_INSTRUCTIONS or S_ATTR_SOME_INSTRUCTIONS
                code.push((le32(b, p + 72 + k * 80 + 64) & 0x80000400) != 0);
            }
        }
        p += cmdsize;
    }
    p = 32;
    for c in ncmds {
        let cmd = le32(b, p);
        let cmdsize = le32(b, p + 4);
        if cmdsize < 8 { break; }
        if cmd == 2 {   // LC_SYMTAB
            let symoff = le32(b, p + 8);
            let nsyms = le32(b, p + 12);
            let stroff = le32(b, p + 16);
            for i in nsyms {
                let e = symoff + i * 16;
                let ntype = b[e + 4];
                // N_SECT, and not a debugging (stab) entry.
                if (ntype & 0xe0) != 0 || (ntype & 0x0e) != 0x0e { continue; }
                let sect: i64 = b[e + 5];
                if sect >= code.len || !code[sect] { continue; }
                var nm = cstr_at(b, stroff + le32(b, e));
                if nm.len > 0 && nm[0] == '_' { nm = nm[1..]; }
                if nm.len == 0 { continue; }
                addr.push(le64(b, e + 8));
                size.push(0);
                off.push(pool.len);
                len.push(nm.len);
                pool.append(nm);
            }
            return true;
        }
        p += cmdsize;
    }
    s.error.append("Mach-O: no LC_SYMTAB");
    return false;
}

fn elf(s: Symbols&, b: const u8[:], addr: u64[>..]&, size: u64[>..]&, off: i64[>..]&, len: i64[>..]&,
       pool: u8[>..]&) -> bool {
    s.pie = le16(b, 16) == 3;   // ET_DYN
    s.x86 = le16(b, 18) == 62;  // EM_X86_64
    let phoff = le64(b, 0x20) as! i64;
    let phentsize = le16(b, 0x36);
    let phnum = le16(b, 0x38);
    var low: u64 = 0xffffffffffffffff;
    for i in phnum {
        let ph = phoff + i * phentsize;
        if le32(b, ph) == 1 && le64(b, ph + 16) < low { low = le64(b, ph + 16); }   // PT_LOAD
    }
    s.load_vaddr = if low == 0xffffffffffffffff { 0 } else { low & ~(0xfff as u64) };
    let shoff = le64(b, 0x28) as! i64;
    let shentsize = le16(b, 0x3a);
    let shnum = le16(b, 0x3c);
    for i in shnum {
        let sh = shoff + i * shentsize;
        if le32(b, sh + 4) != 2 { continue; }   // SHT_SYMTAB
        let symoff = le64(b, sh + 24) as! i64;
        let symsize = le64(b, sh + 32) as! i64;
        let link = le32(b, sh + 40);
        let entsize = le64(b, sh + 56) as! i64;
        let strsh = shoff + link * shentsize;
        let stroff = le64(b, strsh + 24) as! i64;
        if entsize < 24 { break; }
        for k in symsize / entsize {
            let e = symoff + k * entsize;
            if (b[e + 4] & 0xf) != 2 { continue; }   // STT_FUNC
            let v = le64(b, e + 8);
            if v == 0 { continue; }
            let nm = cstr_at(b, stroff + le32(b, e));
            if nm.len == 0 { continue; }
            addr.push(v);
            size.push(le64(b, e + 16));
            off.push(pool.len);
            len.push(nm.len);
            pool.append(nm);
        }
        return true;
    }
    s.error.append("ELF: no .symtab (stripped?)");
    return false;
}

// The symbol holding link-time address a, or -1.
fn lookup(s: Symbols&, a: u64) -> i64 {
    var lo: i64 = 0;
    var hi = s.addr.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if s.addr[mid] <= a { lo = mid + 1; } else { hi = mid; }
    }
    let i = lo - 1;
    if i < 0 { return -1; }
    if s.size[i] > 0 && a >= s.addr[i] + s.size[i] { return -1; }
    return i;
}
