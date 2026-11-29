// Little-endian integers read from bytes, 0 past the end.

import std;

fn le16(b: const u8[:], o: i64) -> i64 {
    if o < 0 || o + 2 > b.len { return 0; }
    return b[o] | ((b[o + 1] as i64) << 8);
}

fn le32(b: const u8[:], o: i64) -> i64 {
    if o < 0 || o + 4 > b.len { return 0; }
    return b[o] | ((b[o + 1] as i64) << 8) | ((b[o + 2] as i64) << 16) | ((b[o + 3] as i64) << 24);
}

fn le64(b: const u8[:], o: i64) -> u64 {
    if o < 0 || o + 8 > b.len { return 0; }
    var v: u64 = 0;
    var i = 7;
    while i >= 0 {
        v = (v << 8) | b[o + i];
        i -= 1;
    }
    return v;
}

// The NUL-ended string at o, without the NUL.
fn cstr_at(b: const u8[:], o: i64) -> const u8[:] {
    if o < 0 || o >= b.len { return ""; }
    var e = o;
    while e < b.len && b[e] != 0 { e++; }
    return b[o..e];
}
