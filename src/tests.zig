//! Every test of datapad, run by `bay dev test`.
test {
    _ = @import("datapad.zig");
    _ = @import("scan/entities_test.zig");
    _ = @import("scan/scan_test.zig");
    _ = @import("block/blocks_test.zig");
    _ = @import("block/properties_test.zig");
    _ = @import("html_test.zig");
    _ = @import("github_test.zig");
    _ = @import("inline/inlines_test.zig");
    _ = @import("inline/properties_test.zig");
    _ = @import("spec_test.zig");
    _ = @import("syntaxes_test.zig");
    _ = @import("writing_test.zig");
    _ = @import("markdown_test.zig");
    _ = @import("pathological_test.zig");
    _ = @import("fuzz_test.zig");
}
