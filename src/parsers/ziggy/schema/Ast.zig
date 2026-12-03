const Ast = @This();

const std = @import("std");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Tokenizer = @import("Tokenizer.zig");
const Token = Tokenizer.Token;
const Loc = Token.Loc;
const log = std.log.scoped(.ast);

has_syntax_errors: bool,
nodes: []const Node,
errors: []const Error,
scopes: Scopes = .empty,

pub fn init(gpa: Allocator, src: [:0]const u8) !Ast {
    var p: Parser = .{ .gpa = gpa, .src = src };
    return p.parse();
}

pub fn deinit(ast: Ast, gpa: Allocator) void {
    gpa.free(ast.nodes);
    gpa.free(ast.errors);
    for (ast.scopes.values()) |*v| {
        v.fields.deinit(gpa);
        v.types.deinit(gpa);
    }
    @constCast(&ast.scopes).deinit(gpa);
}

pub const ContainerInfo = struct {
    name: Loc,
    kind: Kind,

    pub const Kind = enum { @"struct", @"union" };
};
pub const Scopes = std.AutoArrayHashMapUnmanaged(u32, struct {
    fields: std.StringArrayHashMapUnmanaged(struct {
        loc: Loc,
        idx: u32,
    }),
    types: std.StringArrayHashMapUnmanaged(u32),
});

pub const Error = struct {
    main_location: Loc,
    tag: union(enum) {
        unexpected_token,
        missing_root_expr,
        missing_token: []const u8,
        missing_terminal_type,
        field_after_decl,
        unbound_docs,
        duplicate_field_name: Loc, // the original
        duplicate_type_definition: u32, // node idx of the original
        /// same as duplicate_type_definition but when the collision
        /// happens with a name from an outer scope.
        type_name_collision: u32, // node idx of the original
        undeclared_identifier,
        infinite_loop_container: ContainerInfo.Kind,
        infinite_loop_field,
        empty_union,
        unreachable_type, // TODO

        pub fn format(t: @This(), w: *Writer) !void {
            switch (t) {
                .unexpected_token => {
                    try w.print("unexpected token", .{});
                },
                .missing_root_expr => {
                    try w.print("missing root type expression", .{});
                },
                .missing_token => |msg| {
                    try w.print("missing {s}", .{msg});
                },
                .missing_terminal_type => {
                    try w.print(
                        "type expressions must terminate in a struct/union name or a type keyword",
                        .{},
                    );
                },
                .field_after_decl => {
                    try w.print("fields must be above nested struct/union declarations", .{});
                },
                .unbound_docs => {
                    try w.print("doc comments can only be placed above type declarations or struct/union fields", .{});
                },
                .duplicate_field_name => {
                    try w.print("duplicate field name", .{});
                },
                .duplicate_type_definition => {
                    try w.print("duplicate type definition", .{});
                },
                .type_name_collision => {
                    try w.print("type name collides with one in an outer scope", .{});
                },
                .undeclared_identifier => {
                    try w.print("undeclared identifier", .{});
                },
                .infinite_loop_container => |kind| switch (kind) {
                    .@"struct" => try w.print("this struct is part of an infinite loop", .{}),
                    .@"union" => try w.print("all fields of this union lead to a type part of an infinite loop", .{}),
                },
                .infinite_loop_field => {
                    try w.print("this field leads to a type part of an infinite loop", .{});
                },
                .empty_union => {
                    try w.print("unions must have at least one field", .{});
                },
                .unreachable_type => {
                    try w.print("unreferenced nested type", .{});
                },
            }
        }
    },
};

pub const Node = struct {
    tag: Tag,
    loc: Loc = undefined,
    // 0 = not present
    // To disambiguate doc comments that start at index zero, when the
    // field is set, it points at the second slash in `///` so you must
    // subtract 1 before retokenizing.
    docs_offset: u32 = 0,

    parent_idx: u32,
    next_idx: u32 = 0,

    /// MUST NOT be called on a node copied outside of 'nodes'.
    fn childIdx(n: *const Node, nodes: []const Node) ?u32 {
        assert(@intFromPtr(n) > @intFromPtr(nodes.ptr));
        const node_idx = n - nodes.ptr;
        assert(node_idx < nodes.len);
        if (node_idx == nodes.len - 1) return null;
        const maybe_child_idx: u32 = @intCast(node_idx + 1);
        const maybe_child = nodes[maybe_child_idx];
        return if (maybe_child.parent_idx == node_idx)
            maybe_child_idx
        else
            null;
    }

    pub const Tag = enum {
        root,
        root_expr,
        type_expr,
        @"struct",
        struct_field,
        @"union",
        union_field,
    };
};

const Parser = struct {
    gpa: Allocator,
    src: [:0]const u8,
    tokenizer: Tokenizer = .init,
    node_idx: u32 = 0,
    prev_loc: Loc = undefined,
    tok: Token = .{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } },
    has_syntax_errors: bool = false,
    docs_offset: u32 = 0,
    refs: std.ArrayList(Ref) = .empty,
    meta: std.ArrayList(NodeMeta) = .empty,

    scopes: Scopes = .empty,
    nodes: std.ArrayList(Node) = .empty,
    errors: std.ArrayList(Error) = .empty,

    const Ref = struct {
        /// 0 means that this is a ref in the root expression
        /// in all other cases it should indicate a node id of
        /// type struct or union
        container_idx: u32,
        loc: Loc,
    };

    const NodeMeta = struct {
        node_idx: if (std.debug.runtime_safety) u32 else void,
        last_child_idx: u32 = 0,
        container_idx: u32 = 0,
        scope_slot: u32 = 0,

        // used only by container structs
        state: enum {
            container_head,
            container_fields,
            container_decls,
        } = .container_head,
    };

    fn deinit(p: *Parser) void {
        p.meta.deinit(p.gpa);
        p.nodes.deinit(p.gpa);
        p.errors.deinit(p.gpa);
        p.refs.deinit(p.gpa);
        for (p.scopes.values()) |*v| {
            v.fields.deinit(p.gpa);
            v.types.deinit(p.gpa);
        }
        p.scopes.deinit(p.gpa);
    }

    fn findContainerType(p: *Parser, starting_scope: u32, type_name: []const u8) ?u32 {
        return findContainerTypeImpl(p.nodes.items, &p.scopes, starting_scope, type_name);
    }

    fn parse(p: *Parser) error{OutOfMemory}!Ast {
        defer p.deinit();

        p.consume();
        try p.addRoot();
        parse: switch (Node.Tag.root) {
            .root => {
                if (p.nodes.items.len == 1 and p.errors.items.len == 0) {
                    root: switch (p.tok.tag) {
                        .eof => {
                            try p.err(.{
                                .tag = .missing_root_expr,
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });

                            return p.finalize();
                        },
                        .doc_comment_line => {
                            p.setDocs(p.tok.loc);
                            while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                            continue :root p.tok.tag;
                        },

                        .root_sigil => {
                            assert(p.node().tag == .root);
                            try p.addChild(.root_expr);
                            p.consume();
                        },

                        .eq,
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            try p.err(.{
                                .tag = .{ .missing_token = "$" },
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });
                            try p.addChild(.root_expr);
                            // intentional fallthrough
                        },
                        .struct_kw, .union_kw => {
                            try p.err(.{
                                .tag = .missing_root_expr,
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });

                            const t: Node.Tag = if (p.tok.tag == .struct_kw) .@"struct" else .@"union";
                            try p.addChild(t);
                            continue :parse t;
                        },
                        else => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }

                    switch (p.tok.tag) {
                        .eq => {
                            if (p.node().tag == .root) {
                                try p.addChild(.root_expr);
                            }
                            p.consume();
                        },
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            try p.err(.{
                                .tag = .{ .missing_token = "=" },
                                .main_location = .{
                                    .start = p.prev_loc.end,
                                    .end = p.tok.loc.start,
                                },
                            });
                            // intentional fallthrough
                        },
                        else => {
                            assert(p.node().tag == .root_expr);
                            p.node().loc.end = p.prev_loc.end;
                            p.up();

                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }

                    assert(p.node().tag == .root_expr);
                    switch (p.tok.tag) {
                        .opt_slice_sigil,
                        .opt_dict_sigil,
                        .opt_identifier,
                        .opt_bytes_kw,
                        .opt_bool_kw,
                        .opt_int_kw,
                        .opt_float_kw,
                        .slice_sigil,
                        .dict_sigil,
                        .identifier,
                        .any_kw,
                        .bytes_kw,
                        .bool_kw,
                        .int_kw,
                        .float_kw,
                        => {
                            // type_expr will finalize the root_expr node
                            try p.addChild(.type_expr);
                            continue :parse .type_expr;
                        },
                        else => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();

                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    }
                } else {
                    switch (p.tok.tag) {
                        .eof => return p.finalize(),
                        .struct_kw => {
                            try p.addChild(.@"struct");
                            continue :parse .@"struct";
                        },
                        .union_kw => {
                            try p.addChild(.@"union");
                            continue :parse .@"union";
                        },
                        else => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });
                            return p.finalize();
                        },
                    }
                }
            },
            .root_expr => unreachable,
            .type_expr => {
                while (true) : (p.consume()) switch (p.tok.tag) {
                    .opt_slice_sigil, .opt_dict_sigil, .slice_sigil, .dict_sigil => continue,

                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        switch (p.tok.tag) {
                            .identifier, .opt_identifier => try p.ref(),
                            else => {},
                        }
                        p.node().loc.end = p.tok.loc.end;
                        p.consume();
                        break;
                    },

                    .eof => {
                        p.node().loc.end = p.tok.loc.end;
                        try p.err(.{
                            .tag = .missing_terminal_type,
                            .main_location = p.node().loc,
                        });
                        return p.finalize();
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        try p.err(.{
                            .tag = .missing_terminal_type,
                            .main_location = p.node().loc,
                        });
                        break;
                    },
                };

                p.up();
                switch (p.node().tag) {
                    .root_expr => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up(); // root

                        discard: switch (p.tok.tag) {
                            else => {
                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                continue :discard p.tok.tag;
                            },
                            .doc_comment_line => {
                                p.setDocs(p.tok.loc);
                                while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                                continue :discard p.tok.tag;
                            },
                            .struct_kw => {
                                try p.addChild(.@"struct");
                                continue :parse .@"struct";
                            },
                            .union_kw => {
                                try p.addChild(.@"union");
                                continue :parse .@"union";
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                    .union_field, .struct_field => {
                        if (p.tok.tag == .comma) {
                            p.node().loc.end = p.tok.loc.end;
                            p.consume();
                        } else {
                            p.node().loc.end = p.prev_loc.end;
                            if (p.tok.tag == .identifier) {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            }
                        }
                        p.up(); // container element
                        continue :parse p.node().tag;
                    },
                    else => unreachable,
                }
            },
            .@"struct", .@"union" => {
                const m = p.getMeta();
                container: switch (m.state) {
                    .container_head => {
                        assert(p.tok.tag == .struct_kw or p.tok.tag == .union_kw);
                        assert(m.last_child_idx == 0);
                        p.consume();
                        switch (p.tok.tag) {
                            .identifier => p.consume(),
                            .lb => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "identifier after container keyword" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            else => {
                                p.node().loc.end = p.prev_loc.end;
                                p.up();

                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                switch (p.tok.tag) {
                                    else => unreachable,
                                    .struct_kw => {
                                        try p.addChild(.@"struct");
                                        continue :parse .@"struct";
                                    },
                                    .union_kw => {
                                        try p.addChild(.@"union");
                                        continue :parse .@"union";
                                    },
                                    .eof => {
                                        return p.finalize();
                                    },
                                }
                            },
                        }

                        switch (p.tok.tag) {
                            .lb => p.consume(),
                            else => {
                                p.node().loc.end = p.prev_loc.end;
                                p.up();

                                try p.err(.{
                                    .tag = .unexpected_token,
                                    .main_location = p.tok.loc,
                                });
                                p.discardUntilDeclaration();
                                switch (p.tok.tag) {
                                    else => unreachable,
                                    .struct_kw => {
                                        try p.addChild(.@"struct");
                                        continue :parse .@"struct";
                                    },
                                    .union_kw => {
                                        try p.addChild(.@"union");
                                        continue :parse .@"union";
                                    },
                                    .eof => {
                                        return p.finalize();
                                    },
                                }
                            },
                        }

                        if (p.tok.tag == .rb) {
                            try p.rejectDocs();
                            p.node().loc.end = p.tok.loc.end;
                            p.up();
                            p.consume();
                            discard: switch (p.tok.tag) {
                                else => {
                                    try p.err(.{
                                        .tag = .unexpected_token,
                                        .main_location = p.tok.loc,
                                    });
                                    p.discardUntilDeclaration();
                                    continue :discard p.tok.tag;
                                },
                                .rb => {
                                    try p.rejectDocs();
                                    continue :parse p.node().tag;
                                },
                                .doc_comment_line => {
                                    p.setDocs(p.tok.loc);
                                    while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                                    continue :discard p.tok.tag;
                                },
                                .struct_kw => {
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        }

                        m.state = .container_fields;
                        continue :container .container_fields;
                    },

                    .container_fields,
                    .container_decls,
                    => switch (p.tok.tag) {
                        .doc_comment_line => {
                            p.setDocs(p.tok.loc);
                            while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
                            continue :container m.state;
                        },
                        .identifier => {
                            switch (m.state) {
                                else => unreachable,
                                .container_decls => {
                                    try p.err(.{
                                        .tag = .field_after_decl,
                                        .main_location = p.tok.loc,
                                    });
                                },
                                .container_fields => {
                                    const gop = try p.scopes.getPtr(p.node_idx).?.fields.getOrPut(p.gpa, p.tok.loc.slice(p.src));
                                    if (gop.found_existing) {
                                        try p.err(.{
                                            .tag = .{ .duplicate_field_name = gop.value_ptr.loc },
                                            .main_location = p.tok.loc,
                                        });
                                    } else gop.value_ptr.* = .{
                                        .loc = p.tok.loc,
                                        .idx = @intCast(p.nodes.items.len),
                                    };
                                },
                            }

                            const t: Node.Tag = if (p.node().tag == .@"struct") .struct_field else .union_field;
                            try p.addChild(t);
                            continue :parse t;
                        },
                        .struct_kw, .union_kw => {
                            m.state = .container_decls;
                            const t: Node.Tag = if (p.tok.tag == .struct_kw) .@"struct" else .@"union";
                            try p.addChild(t);
                            continue :parse t;
                        },
                        .comma => {
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });
                            p.consume();
                            continue :container m.state;
                        },
                        .rb => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();
                            try p.rejectDocs();
                            p.consume();
                            continue :parse p.node().tag;
                        },
                        else => {
                            p.node().loc.end = p.prev_loc.end;
                            p.up();
                            try p.err(.{
                                .tag = .unexpected_token,
                                .main_location = p.tok.loc,
                            });

                            try p.rejectDocs();
                            p.discardUntilDeclaration();
                            switch (p.tok.tag) {
                                else => unreachable,
                                .struct_kw => {
                                    m.state = .container_decls;
                                    try p.addChild(.@"struct");
                                    continue :parse .@"struct";
                                },
                                .union_kw => {
                                    m.state = .container_decls;
                                    try p.addChild(.@"union");
                                    continue :parse .@"union";
                                },
                                .eof => {
                                    return p.finalize();
                                },
                            }
                        },
                    },
                }
            },

            .struct_field, .union_field => {
                assert(p.tok.tag == .identifier);
                p.consume();
                switch (p.tok.tag) {
                    .colon => p.consume(),

                    .opt_slice_sigil,
                    .opt_dict_sigil,
                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .slice_sigil,
                    .dict_sigil,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        try p.err(.{
                            .tag = .{ .missing_token = "colon after field name" },
                            .main_location = p.prev_loc,
                        });
                    },

                    .comma, .rb => {
                        if (p.node().tag == .struct_field) {
                            try p.err(.{
                                .tag = .{ .missing_token = "type expression after field name" },
                                .main_location = p.prev_loc,
                            });
                        }
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        if (p.tok.tag == .comma) p.consume();
                        continue :parse p.node().tag;
                    },

                    .struct_kw, .union_kw => {
                        switch (p.node().tag) {
                            else => unreachable,
                            .struct_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "type expression after field name" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            .union_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            },
                        }

                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        continue :parse p.node().tag;
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        try p.err(.{
                            .tag = .unexpected_token,
                            .main_location = p.tok.loc,
                        });

                        try p.rejectDocs();
                        p.discardUntilDeclaration();
                        switch (p.tok.tag) {
                            else => unreachable,
                            .struct_kw, .union_kw => {
                                continue :parse .@"union";
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                }

                switch (p.tok.tag) {
                    .opt_slice_sigil,
                    .opt_dict_sigil,
                    .opt_identifier,
                    .opt_bytes_kw,
                    .opt_bool_kw,
                    .opt_int_kw,
                    .opt_float_kw,
                    .slice_sigil,
                    .dict_sigil,
                    .bytes_kw,
                    .int_kw,
                    .float_kw,
                    .bool_kw,
                    .any_kw,
                    .identifier,
                    => {
                        try p.addChild(.type_expr);
                        continue :parse .type_expr;
                    },

                    .comma, .rb => {
                        try p.err(.{
                            .tag = .{ .missing_token = "type expression" },
                            .main_location = p.prev_loc,
                        });
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        if (p.tok.tag == .comma) p.consume();
                        continue :parse p.node().tag;
                    },

                    .struct_kw, .union_kw => {
                        switch (p.node().tag) {
                            else => unreachable,
                            .struct_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "type expression" },
                                    .main_location = p.prev_loc,
                                });
                            },
                            .union_field => {
                                try p.err(.{
                                    .tag = .{ .missing_token = "comma after field" },
                                    .main_location = p.prev_loc,
                                });
                            },
                        }

                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        continue :parse p.node().tag;
                    },

                    else => {
                        p.node().loc.end = p.prev_loc.end;
                        p.up();
                        try p.err(.{
                            .tag = .unexpected_token,
                            .main_location = p.tok.loc,
                        });

                        try p.rejectDocs();
                        p.discardUntilDeclaration();
                        switch (p.tok.tag) {
                            else => unreachable,
                            .struct_kw, .union_kw => {
                                continue :parse p.node().tag;
                            },
                            .eof => {
                                return p.finalize();
                            },
                        }
                    },
                }
            },
        }

        comptime unreachable;
    }

    fn addRoot(p: *Parser) !void {
        assert(p.meta.items.len == 0);
        assert(p.nodes.items.len == 0);
        const gop = try p.scopes.getOrPut(p.gpa, 0);
        assert(!gop.found_existing);
        gop.value_ptr.* = .{ .fields = .empty, .types = .empty };

        try p.meta.append(p.gpa, .{
            .node_idx = if (std.debug.runtime_safety) 0 else {},
            .scope_slot = @intCast(gop.index),
        });
        try p.nodes.append(p.gpa, .{
            .tag = .root,
            .parent_idx = 0,
            .loc = .{ .start = 0, .end = @intCast(p.src.len) },
        });
    }

    fn consume(p: *Parser) void {
        p.prev_loc = p.tok.loc;
        p.tok = p.tokenizer.next(p.src);
        // log.debug("new tok: [{t}] '{s}'", .{ p.tok.tag, p.tok.loc.slice(p.src) });
    }

    fn node(p: *Parser) *Node {
        return &p.nodes.items[p.node_idx];
    }

    fn addChild(p: *Parser, tag: Node.Tag) !void {
        assert(p.nodes.items.len > 0);
        assert(p.meta.items.len > 0);
        assert(p.node().next_idx == 0);

        const parent_meta = p.getMeta();
        const parent_idx = p.node_idx;
        p.node_idx = @intCast(p.nodes.items.len);
        if (parent_meta.last_child_idx != 0) {
            const prev = &p.nodes.items[parent_meta.last_child_idx];
            assert(prev.next_idx == 0);
            prev.next_idx = p.node_idx;
        }
        parent_meta.last_child_idx = p.node_idx;

        const container_idx, const scope_slot: u32 = switch (tag) {
            .@"struct", .@"union" => blk: {
                add_to_parent_scope: {
                    var t: Tokenizer = .initFrom(p.tok.loc.end);
                    const name_tok = t.next(p.src);
                    if (name_tok.tag != .identifier) break :add_to_parent_scope;
                    const name = name_tok.loc.slice(p.src);
                    const gop = try p.scopes.values()[parent_meta.scope_slot].types.getOrPut(p.gpa, name);
                    if (gop.found_existing) {
                        try p.err(.{
                            .tag = .{ .duplicate_type_definition = gop.value_ptr.* },
                            .main_location = name_tok.loc,
                        });
                    } else gop.value_ptr.* = p.node_idx;
                }

                const gop = try p.scopes.getOrPut(p.gpa, p.node_idx);
                assert(!gop.found_existing);
                gop.value_ptr.* = .{ .fields = .empty, .types = .empty };
                break :blk .{ p.node_idx, @intCast(gop.index) };
            },
            else => .{ parent_meta.container_idx, parent_meta.scope_slot },
        };

        if (p.docs_offset != 0) assert(tag != .type_expr);
        try p.nodes.append(p.gpa, .{
            .tag = tag,
            .loc = .{ .start = p.tok.loc.start, .end = undefined },
            .parent_idx = parent_idx,
            .docs_offset = p.popDocs(),
        });
        try p.meta.append(p.gpa, .{
            .node_idx = if (std.debug.runtime_safety) p.node_idx else {},
            .container_idx = container_idx,
            .scope_slot = scope_slot,
        });
    }

    fn getMeta(p: *Parser) *NodeMeta {
        assert(p.nodes.items.len > 0);
        assert(p.meta.items.len > 0);
        const m = &p.meta.items[p.meta.items.len - 1];
        if (std.debug.runtime_safety) assert(m.node_idx == p.node_idx);
        return m;
    }

    fn up(p: *Parser) void {
        assert(p.meta.items.len > 1);
        assert(p.node().next_idx == 0);
        assert(p.node().loc.end != 0);
        assert(p.meta.pop().?.node_idx == if (std.debug.runtime_safety) p.node_idx else {});
        p.node_idx = p.node().parent_idx;
    }

    fn discardUntilDeclaration(p: *Parser) void {
        while (p.tok.tag != .struct_kw and
            p.tok.tag != .union_kw and
            p.tok.tag != .eof)
        {
            if (p.tok.tag == .doc_comment_line) {
                p.setDocs(p.tok.loc);
                while (p.tok.tag == .doc_comment_line) : (p.consume()) {}
            } else {
                p.docs_offset = 0;
                p.consume();
            }
        }
    }

    fn ref(p: *Parser) !void {
        assert(p.node().tag == .type_expr);
        const loc: Loc = switch (p.tok.tag) {
            .identifier => p.tok.loc,
            .opt_identifier => .{
                .start = p.tok.loc.start + 1, // skip '?'
                .end = p.tok.loc.end,
            },
            else => unreachable,
        };
        try p.refs.append(p.gpa, .{
            .container_idx = p.getMeta().container_idx,
            .loc = loc,
        });
    }

    fn err(p: *Parser, e: Error) !void {
        switch (e.tag) {
            .unbound_docs,
            .missing_token,
            .field_after_decl,
            => {
                p.has_syntax_errors = true;
            },
            .unexpected_token => {
                p.has_syntax_errors = true;
                p.docs_offset = 0;
            },

            .missing_root_expr,
            .missing_terminal_type,
            .undeclared_identifier,
            .duplicate_field_name,
            .duplicate_type_definition,
            .type_name_collision,
            .infinite_loop_container,
            .infinite_loop_field,
            .empty_union,
            .unreachable_type,
            => {},
        }
        return p.errors.append(p.gpa, e);
    }

    fn setDocs(p: *Parser, loc: Loc) void {
        assert(p.docs_offset == 0);
        p.docs_offset = loc.start + 1;
    }

    fn popDocs(p: *Parser) u32 {
        const offset = p.docs_offset;
        p.docs_offset = 0;
        return offset;
    }

    fn rejectDocs(p: *Parser) !void {
        if (p.docs_offset == 0) return;
        try p.err(.{
            .tag = .unbound_docs,
            .main_location = .{
                .start = p.docs_offset - 1,
                .end = p.docs_offset + 2,
            },
        });
    }

    fn finalize(p: *Parser) !Ast {
        while (p.node().tag != .root) {
            if (p.node().loc.end == 0) {
                p.node().loc.end = p.tok.loc.end;
            }
            p.up();
        }
        assert(p.meta.items.len == 1);

        if (p.docs_offset != 0) try p.err(.{
            .tag = .unbound_docs,
            .main_location = .{
                .start = p.docs_offset - 1,
                .end = p.docs_offset + 2,
            },
        });

        if (!p.has_syntax_errors) try p.validateIdentifiers();

        defer p.scopes = .empty;
        return .{
            .has_syntax_errors = p.has_syntax_errors,
            .nodes = try p.nodes.toOwnedSlice(p.gpa),
            .errors = try p.errors.toOwnedSlice(p.gpa),
            .scopes = p.scopes,
        };
    }

    fn validateIdentifiers(p: *Parser) !void {
        assert(!p.has_syntax_errors);
        for (p.refs.items) |r| {
            const name = r.loc.slice(p.src);
            if (p.findContainerType(r.container_idx, name) == null) {
                try p.err(.{
                    .tag = .undeclared_identifier,
                    .main_location = r.loc,
                });
            }
        }

        for (p.scopes.keys()[1..]) |cidx| {
            const names = p.scopes.get(cidx).?.types.keys();
            var container_idx = cidx;
            while (true) {
                container_idx = p.nodes.items[container_idx].parent_idx;
                const scope = p.scopes.get(container_idx).?;
                for (names) |name| {
                    if (scope.types.get(name)) |orig| {
                        const start: u32 = @intCast(name.ptr - p.src.ptr);
                        try p.err(.{
                            .tag = .{ .type_name_collision = orig },
                            .main_location = .{
                                .start = start,
                                .end = @intCast(start + name.len),
                            },
                        });
                    }
                }
                if (container_idx == 0) break;
            }
        }

        if (p.errors.items.len > 0) return;

        var unexplored_paths: std.ArrayList(struct {
            field: FieldIterator.DirectContainerField,
            depth: u32,
            last_option: bool = true,
        }) = .empty;
        defer unexplored_paths.deinit(p.gpa);

        // key is container_idx
        var known_good_containers: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer known_good_containers.deinit(p.gpa);

        // key is a union container idx
        var loopy_unions: std.AutoHashMapUnmanaged(u32, std.ArrayList(struct {
            container_idx: u32,
            container_kind: ContainerInfo.Kind,
            container_name: Loc,
            field_name: Loc,
        })) = .empty;
        defer {
            var it = loopy_unions.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(p.gpa);
            loopy_unions.deinit(p.gpa);
        }

        // key is container_idx
        var dfs_path: std.AutoArrayHashMapUnmanaged(u32, struct {
            container_kind: ContainerInfo.Kind,
            container_name: Loc,
            outbound_field: Loc,
            last_option: bool, // always true for struct fields
        }) = .empty;
        defer dfs_path.deinit(p.gpa);

        const top_lvl_names = p.scopes.get(0).?.types;
        for (top_lvl_names.values()) |top_level_container_idx| {
            // log.debug("exploring top level type {}", .{top_level_container_idx});
            assert(unexplored_paths.items.len == 0);
            assert(dfs_path.entries.len == 0);

            if (known_good_containers.contains(top_level_container_idx)) continue;

            var fi: FieldIterator = .init(p.nodes.items, &p.scopes, p.src, top_level_container_idx);
            while (fi.nextDirectContainer()) |field| try unexplored_paths.append(p.gpa, .{
                .field = field,
                .depth = 0,
            });

            defer {
                // assert(dfs_path.entries.len == 1);
                dfs_path.shrinkRetainingCapacity(0);
            }

            explore: while (unexplored_paths.pop()) |ux| {
                dfs_path.shrinkRetainingCapacity(ux.depth);

                const source_container_idx = p.nodes.items[ux.field.node_idx].parent_idx;
                if (known_good_containers.contains(source_container_idx)) {
                    continue :explore;
                }

                const source_container = containerInfoImpl(p.nodes.items, p.src, source_container_idx);

                const gop_p = try dfs_path.getOrPut(p.gpa, source_container_idx);
                if (gop_p.found_existing) {
                    const suffix_keys = dfs_path.keys()[gop_p.index..];
                    const suffix = dfs_path.values()[gop_p.index..];
                    for (suffix_keys, suffix) |union_idx, step| {
                        // Don't report a loop if any step is a union that has not
                        // beeen exhausted yet or if it is already known to be good.
                        if (step.container_kind == .@"union" and (!step.last_option or
                            known_good_containers.contains(union_idx)))
                        {
                            log.debug("saving {} union steps for {}", .{ suffix.len, union_idx });
                            const gop_lu = try loopy_unions.getOrPut(p.gpa, union_idx);
                            if (!gop_lu.found_existing) gop_lu.value_ptr.* = .empty;
                            try gop_lu.value_ptr.ensureUnusedCapacity(p.gpa, suffix.len);
                            for (suffix_keys, suffix) |k, s| gop_lu.value_ptr.appendAssumeCapacity(.{
                                .container_idx = k,
                                .container_kind = s.container_kind,
                                .container_name = s.container_name,
                                .field_name = s.outbound_field,
                            });

                            continue :explore;
                        }
                    }

                    var loopy_containers: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
                    defer loopy_containers.deinit(p.gpa);
                    try loopy_containers.ensureUnusedCapacity(p.gpa, @intCast(suffix.len));
                    for (suffix_keys, suffix) |container_idx, step| {
                        const gop_lc = try loopy_containers.getOrPut(p.gpa, container_idx);
                        if (gop_lc.found_existing) continue;

                        try p.err(.{
                            .tag = .{ .infinite_loop_container = step.container_kind },
                            .main_location = step.container_name,
                        });

                        switch (step.container_kind) {
                            .@"struct" => {
                                try p.err(.{
                                    .tag = .infinite_loop_field,
                                    .main_location = step.outbound_field,
                                });
                            },
                            .@"union" => {
                                var kv = loopy_unions.fetchRemove(container_idx) orelse continue;
                                defer kv.value.deinit(p.gpa);
                                for (kv.value.items) |saved_step| {
                                    const gops = try loopy_containers.getOrPut(p.gpa, saved_step.container_idx);
                                    if (gops.found_existing) continue;
                                    try p.err(.{
                                        .tag = .{ .infinite_loop_container = saved_step.container_kind },
                                        .main_location = saved_step.container_name,
                                    });
                                    if (saved_step.container_kind == .@"struct") {
                                        try p.err(.{
                                            .tag = .infinite_loop_field,
                                            .main_location = saved_step.field_name,
                                        });
                                    }
                                }
                            },
                        }
                    }
                    return;
                }

                gop_p.value_ptr.* = .{
                    .container_kind = source_container.kind,
                    .container_name = source_container.name,
                    .outbound_field = ux.field.name_loc,
                    .last_option = ux.last_option,
                };

                // log.debug("field '{s}' ({}) of {t} {s} ({}) resolved to type ({})\n", .{
                //     ux.field.name_loc.slice(p.src),
                //     ux.field.node_idx,
                //     source_container.kind,
                //     source_container.name.slice(p.src),
                //     source_container_idx,
                //     ux.field.target_container_idx,
                // });

                var it = p.fieldIterator(ux.field.target_container_idx);
                switch (it.container_kind) {
                    .@"struct" => {
                        var first = true;
                        while (it.nextDirectContainer()) |field| {
                            try unexplored_paths.append(p.gpa, .{
                                .field = field,
                                .depth = @intCast(dfs_path.entries.len),
                                .last_option = first,
                            });
                            first = false;
                        }

                        if (first) {
                            for (dfs_path.keys(), dfs_path.values()) |container_idx, step| {
                                switch (step.container_kind) {
                                    .@"struct" => if (step.last_option) {
                                        try known_good_containers.put(p.gpa, container_idx, {});
                                    },
                                    .@"union" => {
                                        try known_good_containers.put(p.gpa, container_idx, {});
                                        _ = loopy_unions.remove(container_idx);
                                    },
                                }
                            }
                            continue :explore;
                        }
                    },
                    .@"union" => {
                        if (it.unionAnyTerminal()) {
                            try known_good_containers.put(p.gpa, ux.field.target_container_idx, {});
                            continue :explore;
                        }
                        var first = true;
                        while (it.nextDirectContainer()) |f| {
                            try unexplored_paths.append(p.gpa, .{
                                .field = f,
                                .depth = @intCast(dfs_path.entries.len),
                                .last_option = first,
                            });
                            first = false;
                        }

                        // no empty unions
                        if (first) return p.err(.{
                            .tag = .empty_union,
                            .main_location = ux.field.target_container_name,
                        });
                    },
                }
            }
        }

        // no loops detected, check for unreachable nested types
        // for (p.scopes.values()[1..]) |scope| {
        //     for (scope.values()) |container_idx| {
        //         if (!known_good_containers.contains(container_idx)) {
        //             try p.err(.{
        //                 .tag = .unreachable_type,
        //                 .main_location = containerInfo(p.nodes.items, p.src, container_idx).name,
        //             });
        //         }
        //     }
        // }
    }

    fn fieldIterator(p: *Parser, container_idx: u32) FieldIterator {
        return .init(p.nodes.items, &p.scopes, p.src, container_idx);
    }

    const FieldIterator = struct {
        nodes: []const Node,
        scopes: *const Scopes,
        src: [:0]const u8,
        container_kind: ContainerInfo.Kind,
        container_idx: u32,
        next_field_idx: u32,

        const DirectContainerField = struct {
            name_loc: Loc,
            node_idx: u32,
            target_container_name: Loc,
            target_container_idx: u32,
            // target_container_kind: ContainerKind,
        };

        fn init(
            nodes: []const Node,
            scopes: *const Scopes,
            src: [:0]const u8,
            container_idx: u32,
        ) FieldIterator {
            const container = &nodes[container_idx];
            const field_idx = if (container.childIdx(nodes)) |field_idx| switch (nodes[field_idx].tag) {
                .struct_field, .union_field => field_idx,
                else => 0,
            } else 0;

            return .{
                .nodes = nodes,
                .scopes = scopes,
                .src = src,
                .container_idx = container_idx,
                .next_field_idx = field_idx,
                .container_kind = switch (container.tag) {
                    .@"struct" => .@"struct",
                    .@"union" => .@"union",
                    else => unreachable,
                },
            };
        }

        fn nextDirectContainer(fi: *FieldIterator) ?DirectContainerField {
            while (fi.next_field_idx != 0) {
                const field = &fi.nodes[fi.next_field_idx];
                defer fi.next_field_idx = field.next_idx;

                switch (field.tag) {
                    else => unreachable,
                    .struct_field => assert(fi.container_kind == .@"struct"),
                    .union_field => assert(fi.container_kind == .@"union"),
                    .@"struct", .@"union" => {
                        fi.next_field_idx = 0;
                        return null;
                    },
                }

                const expr_idx = field.childIdx(fi.nodes) orelse continue;

                const expr = fi.nodes[expr_idx];
                var t: Tokenizer = .initFrom(expr.loc.start);
                const tok = t.next(fi.src);
                switch (tok.tag) {
                    else => continue,
                    .identifier => {
                        const target_idx = findContainerTypeImpl(
                            fi.nodes,
                            fi.scopes,
                            fi.container_idx,
                            tok.loc.slice(fi.src),
                        ).?;

                        const target_info = containerInfoImpl(fi.nodes, fi.src, target_idx);

                        const name_loc = blk: {
                            t.idx = field.loc.start;
                            const name_tok = t.next(fi.src);
                            assert(name_tok.tag == .identifier);
                            break :blk name_tok.loc;
                        };

                        return .{
                            .name_loc = name_loc,
                            .node_idx = fi.next_field_idx,
                            .target_container_idx = target_idx,
                            .target_container_name = target_info.name,
                            // .target_container_kind = target.kind,
                        };
                    },
                }
            } else return null;
        }

        fn unionAnyTerminal(fi: *const FieldIterator) bool {
            assert(fi.container_kind == .@"union");
            var field_idx = fi.next_field_idx;
            while (field_idx != 0) {
                const field = &fi.nodes[field_idx];
                field_idx = field.next_idx;
                switch (field.tag) {
                    else => unreachable,
                    .@"struct", .@"union" => return false,
                    .struct_field => unreachable,
                    .union_field => {
                        const expr_idx = field.childIdx(fi.nodes) orelse return true;
                        const expr = fi.nodes[expr_idx];
                        var t: Tokenizer = .initFrom(expr.loc.start);
                        switch (t.next(fi.src).tag) {
                            .identifier => continue,
                            else => return true,
                        }
                    },
                }
            } else return false;
        }
    };
};

fn containerInfoImpl(nodes: []const Node, src: [:0]const u8, container_idx: u32) ContainerInfo {
    assert(container_idx != 0);
    const container = nodes[container_idx];
    const container_kind: ContainerInfo.Kind = switch (container.tag) {
        .@"struct" => .@"struct",
        .@"union" => .@"union",
        else => unreachable,
    };
    var t: Tokenizer = .initFrom(container.loc.start);
    _ = t.next(src);
    const tok = t.next(src);
    assert(tok.tag == .identifier);
    const container_name_loc = tok.loc;
    return .{
        .name = container_name_loc,
        .kind = container_kind,
    };
}
fn findContainerTypeImpl(
    nodes: []const Node,
    scopes: *const Scopes,
    starting_scope: u32,
    type_name: []const u8,
) ?u32 {
    var current_scope = starting_scope;
    while (true) {
        return scopes.get(current_scope).?.types.get( // starting_scope is not a scope?
            type_name,
        ) orelse {
            if (current_scope == 0) return null;
            current_scope = nodes[current_scope].parent_idx;
            continue;
        };
    }
}

test "basics" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
}

test "basics - nesting" {
    const case =
        \\$ = Config
        \\
        \\struct Config {
        \\    level: LogLevel,
        \\}
        \\
        \\union LogLevel {
        \\    debug,
        \\    info,
        \\    warn,
        \\    error,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer {
        std.debug.print("\n nodes: {any}\n\n", .{ast.nodes});
        for (ast.errors) |err| {
            const sel = err.main_location.getSelection(case);
            std.debug.print("{}:{} {f}\n", .{
                sel.start.line,
                sel.start.col,
                err.tag,
            });
        }
    }
    try std.testing.expectEqual(0, ast.errors.len);
}

test "duplicate field" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    custom: {:}any,
        \\    ida: bytes,
        \\    custom: {:}any,
        \\    idb: bytes,
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(2, ast.errors.len);
    try std.testing.expect(ast.errors[0].tag == .duplicate_field_name);
    try std.testing.expect(ast.errors[1].tag == .duplicate_field_name);
}

test "docs" {
    const case =
        \\/// docs above root 1
        \\/// docs above root 2
        \\/// docs above root 3
        \\$ = Message
        \\
        \\/// docs above message 1
        \\/// docs above message 2
        \\/// docs above message 3
        \\struct Message {
        \\    /// docs above first field 1
        \\    /// docs above first field 2
        \\    /// docs above first field 3
        \\    id: bytes,
        \\    time: int,
        \\    /// docs above last field 1
        \\    /// docs above last field 2
        \\    /// docs above last field 3
        \\    custom: {:}any,
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
}

test "nesting" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\
        \\    struct Foo {}
        \\    struct Bar {}
        \\    struct Baz {}
        \\
        \\    struct Qix {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(0, ast.errors.len);
}

test "field after decl" {
    const case =
        \\$ = Message
        \\
        \\struct Message {
        \\    id: bytes,
        \\    time: int,
        \\    custom: {:}any,
        \\
        \\    struct Qix {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\
        \\    whops: {:}any,
        \\
        \\    struct Qax {
        \\        qox: int,
        \\        qax: bool,
        \\        qux: any,
        \\    }
        \\}
        \\
    ;

    const ast = try Ast.init(std.testing.allocator, case);
    defer ast.deinit(std.testing.allocator);

    errdefer std.debug.print("errors: {any}\n\n nodes: {any}\n\n", .{ ast.errors, ast.nodes });
    try std.testing.expectEqual(1, ast.errors.len);
    try std.testing.expect(ast.errors[0].tag == .field_after_decl);
}
