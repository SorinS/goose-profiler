// Work, a sleep (which the sampler's signal must not cut short), then an
// exit that skips atexit: exit(3), or with an argument, an abort.
import std;
import os;

recursive fn spin(n: i64, depth: i64) -> u64 {
    if depth > 0 { return spin(n, depth - 1) + 1; }
    var h: u64 = 1469598103934665603;
    for i in n { h = (h ^ (i as u64)) * 1099511628211; }
    return h;
}

fn main() {
    print(spin(200000000, arg_count()) % 1000);
    let t0 = clock_ns();
    sleep_ms(300);
    let slept = (clock_ns() - t0) / 1000000;
    if slept >= 290 { print("slept whole"); } else { print("slept ", slept, " ms"); }
    if arg_count() > 1 { abort("asked to abort"); }
    exit(3);
}
