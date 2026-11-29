// Two workers doing 3:1 work while main waits: the profile has three
// threads, and each worker's time is its own.
import std;

recursive fn churn(n: i64, depth: i64) -> u64 {
    if depth > 0 { return churn(n, depth - 1) + 1; }
    var h: u64 = 1469598103934665603;
    for i in n { h = (h ^ (i as u64)) * 1099511628211; }
    return h;
}

thread_fn worker(n: i64) {
    print("worker ", churn(n, n % 3 + 1) % 1000);
}

fn main() {
    let a = thread_spawn(worker, 300000000);
    let b = thread_spawn(worker, 100000000);
    thread_wait(a);
    thread_wait(b);
}
