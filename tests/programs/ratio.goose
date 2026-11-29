// Two functions doing 3:1 work: spin_a should get about three quarters of
// the CPU time, spin_b a quarter. Their loops are the same; they recurse
// to a depth known only at run time, so that neither goose nor the C
// compiler inlines them into main, and each call's arguments differ, so
// that no call is hoisted out of main's loop.
import std;
import os;

recursive fn spin_a(n: i64, depth: i64) -> u64 {
    if depth > 0 { return spin_a(n, depth - 1) + 1; }
    var h: u64 = 1469598103934665603;
    for i in n { h = (h ^ (i as u64)) * 1099511628211; }
    return h;
}

recursive fn spin_b(n: i64, depth: i64) -> u64 {
    if depth > 0 { return spin_b(n, depth - 1) + 3; }
    var h: u64 = 7;
    for i in n { h = (h ^ (i as u64)) * 1099511628211; }
    return h;
}

fn main() {
    let d = arg_count();
    var t: u64 = 0;
    for r in 30 {
        t += spin_a(15000000 + r, d);
        t += spin_b(5000000 + r, d);
    }
    print(t);
}
