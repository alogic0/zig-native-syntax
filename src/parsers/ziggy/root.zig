pub const Tokenizer = @import("Tokenizer.zig");
pub const schema = struct {
    pub const Tokenizer = @import("schema/Tokenizer.zig");
    pub const Ast = @import("schema/Ast.zig");
};

test {
    _ = Tokenizer;
    _ = schema.Tokenizer;
    _ = schema.Ast;
}
