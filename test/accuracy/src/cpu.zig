// Judged in every build, including AArch64 `-Dcpu=baseline-lse`, where a
// counter increment uses a byte-exclusive retry loop.

/// A line that never runs must stay listed as missed.
pub fn classify(n: u32) u32 {
    var r: u32 = 0;
    if (n > 10) {
        r += 1; //@H
    } else {
        r += 2; //@X
    }
    // Without LSE this body can read as run, so it has no marker (#70).
    if (n > 1000) {
        r += 100;
    }
    return r;
}
