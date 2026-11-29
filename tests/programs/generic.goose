// A namespaced generic with two instances, both kept as functions: the
// profile names them geo::walk#<n>, one per instance.
import std;
import os;

recursive fn geo::walk<T>(xs: T[:], depth: i64) -> T {
    if depth > 0 { return geo::walk(xs, depth - 1) + 1; }
    var s: T = 0;
    for r in 2000 { for x in xs { s += x * x; } }
    return s;
}

fn main() {
    var a: i64[>..] = [];
    var b: f64[>..] = [];
    for i in 20000 { a.push(i); b.push(i * 0.5); }
    var t: i64 = 0;
    var f: f64 = 0.0;
    let d = arg_count();
    for r in 6 {
        a[0] = r;
        b[0] = r * 1.0;
        t += geo::walk(a, d);
        f += geo::walk(b, d);
    }
    print(t, " ", f);
}
