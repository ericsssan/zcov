const gen = @import("gen");
const written = @import("written.zig");

test "generated and written" {
    _ = gen.two();
    _ = written.four();
}
