// The name rules against C names goose generates.
import std;
import .names;

var failures = 0;

fn check(c: const u8[:], want: const u8[:]) {
    var got: u8[>..] = [];
    goose_name(got, c);
    if got != want {
        print("FAIL ", c, ": ", got, " (want ", want, ")");
        failures++;
    }
}

fn main() {
    check("main", "main");
    check("main_g", "main");
    check("fib_g", "fib");
    check("hex_encode_long_g3", "hex::encode_long");
    check("hex_encode_long_g3_simd1", "hex::encode_long [avx2]");
    check("hex_encode_long_g3_simd2", "hex::encode_long [avx512]");
    check("hex_encode_long_g3_17_simd1", "hex::encode_long#17 [avx2]");
    check("geo_sum_sq_g3_4", "geo::sum_sq#4");
    check("geo_sum_sq_g3_4_2", "geo::sum_sq#4");
    check("split_g_er", "split");
    check("float_text_format_g10", "float_text::format");
    check("gs_tmain_worker_g", "worker");
    check("gs_tmain_pool_run_g4", "pool::run");
    check("gs_thread_main", "runtime::gs_thread_main");
    check("memcpy", "memcpy");
    check("gslc_sha256_avx2", "gslc_sha256_avx2");
    check("my_g_thing", "my_g_thing");
    check("x_g12", "x_g12");
    if failures > 0 { exit(1); }
    print("names: ok");
}
