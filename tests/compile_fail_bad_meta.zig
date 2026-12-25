const mcp = @import("mcp");

const BadMetaParams = struct {
    addr: u32,

    pub const mcp_meta = .{
        .description = "Intentional typo in mcp_meta.fields to prove comptime @hasField check",
        .fields = .{
            .addr_typo = .{
                .description = "This field does not exist on BadMetaParams",
            },
        },
    };
};

test "misspelled mcp_meta field must fail compilation" {
    _ = comptime mcp.schema.generateRootSchema(BadMetaParams);
}
