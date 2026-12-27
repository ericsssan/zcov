//! Functions that share a name with no number, though each binary compiles its
//! own.

pub fn Wrap(comptime T: type) type {
    // Captures `T`, so there is one `get` for each type.
    const Helper = struct {
        fn get(x: T) T {
            return x;
        }
    };
    // Captures nothing, so there is one `one` for all types.
    const Plain = struct {
        fn one(x: u32) u32 {
            return x;
        }
    };
    return struct {
        pub fn run(x: T) T {
            return Helper.get(x);
        }
        pub fn plain(x: u32) u32 {
            return Plain.one(x);
        }
    };
}

/// Each binary uses one pass of the loop.
pub fn pass(x: u32) u32 {
    inline for (0..2) |i| {
        const S = struct {
            fn add(v: u32) u32 {
                return v +% @as(u32, i);
            }
        };
        if (i == @intFromBool(@hasDecl(@import("root"), "second"))) return S.add(x);
    }
    return x;
}
