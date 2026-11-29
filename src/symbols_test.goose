// Prints an executable's function symbols as `nm -n` does (address, name),
// for tests/run.py to compare with nm.
import std;
import os;
import .symbols;

fn main() {
    var path: u8[>..] = [];
    arg(1, path);
    var s = Symbols {};
    if !load(s, path) { print(s.error); exit(1); }
    var line: u8[>..] = [];
    for i in s.addr.len {
        line.clear();
        format_uint(line, s.addr[i], 16, 16, '0');
        line.push(' ');
        line.append(sym_name(s, i));
        print(line);
    }
}
