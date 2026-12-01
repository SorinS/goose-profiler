// A program using a package with C of its own (goose-crypto's bignum shim,
// which used to be gslib's), which the sampler's compiler wrapper must build
// too: SHA-256 and HMAC over 64 MiB.
import std;
import crypto from "SorinS/goose-crypto@v0.9.8";
import crypto.bignum;
import crypto.bignum.sha256;
import crypto.bignum.hmac;

fn main() {
    var buf: u8[>..] = [];
    for i in 1 << 20 { buf.push((i * 31) as! u8); }
    var d = bignum::sha256(buf);
    for r in 64 { d = bignum::sha256(buf); }
    var key: u8[32] = [7; 32];
    var m = bignum::hmac_sha256(key, buf);
    for r in 16 { m = bignum::hmac_sha256(key, buf); }
    print(d[0], " ", m[0]);
}
