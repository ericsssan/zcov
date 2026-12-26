// Judged in every build, including one for AArch64 `-Dcpu=generic`, where a
// counter increment is a retry loop rather than one instruction.

/// A line that never runs must stay listed as missed.
pub fn classify(n: u32) u32 {
    var r: u32 = 0;
    if (n > 10) {
        r += 1; //@H
    } else {
        r += 2; //@X
    }
    // Not judged: with `-Dcpu=generic` this body reads as run (#70).
    if (n > 1000) {
        r += 100;
    }
    return r;
}
