//! Print the public paths a caller can follow from the package import. Keep aliases separate so a
//! change to either spelling is visible in a diff.
const std = @import("std");
const wingman = @import("wingman");
const Writer = std.Io.Writer;

pub fn main(init: std.process.Init) !void {
    var buffer: [16384]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &output.interface;
    try out.writeAll("path\tkind\tdetail\n");
    try visit(out, wingman, "wingman");
    try out.flush();
}

fn visit(out: *Writer, comptime T: type, comptime path: []const u8) Writer.Error!void {
    @setEvalBranchQuota(1000000);
    switch (@typeInfo(T)) {
        .@"struct", .@"union" => inline for (comptime std.meta.fieldNames(T)) |name| {
            const kind = if (@typeInfo(T) == .@"union") "variant" else "field";
            try row(out, path ++ "." ++ name, kind, @typeName(@FieldType(T, name)));
        },
        .@"enum" => inline for (comptime std.meta.fieldNames(T)) |name| {
            const value = std.fmt.comptimePrint("{d}", .{@backingInt(@field(T, name))});
            try row(out, path ++ "." ++ name, "tag", value);
        },
        .error_set => {
            inline for (comptime std.meta.fieldNames(T)) |name| {
                try row(out, path ++ "." ++ name, "error", "error." ++ name);
            }
            return;
        },
        else => return,
    }
    inline for (comptime std.meta.declarations(T)) |name| {
        const item = @field(T, name);
        const child = path ++ "." ++ name;
        if (@TypeOf(item) == type) {
            try row(out, child, @tagName(@typeInfo(item)), @typeName(item));
            try visit(out, item, child);
        } else if (@typeInfo(@TypeOf(item)) == .@"fn") {
            const info = @typeInfo(@TypeOf(item)).@"fn";
            try row(out, child, if (info.is_generic) "generic" else "fn", @typeName(@TypeOf(item)));
            if (info.return_type == type) try visitFactory(out, item, child);
        } else {
            try row(out, child, "constant", @typeName(@TypeOf(item)));
        }
    }
}

// A factory's methods become visible only after choosing concrete arguments.
fn visitFactory(
    out: *Writer,
    comptime factory: anytype,
    comptime path: []const u8,
) Writer.Error!void {
    const Factory = @TypeOf(factory);
    if (Factory == @TypeOf(wingman.blake3.compression.MessageWorkspace)) {
        inline for (.{ 4, 8, 16 }) |lanes| {
            const suffix = std.fmt.comptimePrint("({d})", .{lanes});
            try instance(out, factory(lanes), path ++ suffix);
        }
    } else if (Factory == fn (comptime type) type) {
        const samples = if (factory == wingman.bc.EncodedImage.DecodedImage) .{
            u8, f32,
        } else .{ u8, u16 };
        inline for (samples) |Sample| {
            try instance(out, factory(Sample), path ++ "(" ++ @typeName(Sample) ++ ")");
        }
    } else @compileError("Choose representative arguments for " ++ path);
}

fn instance(out: *Writer, comptime T: type, comptime path: []const u8) Writer.Error!void {
    try row(out, path, "instance", @typeName(T));
    try visit(out, T, path);
}

fn row(
    out: *Writer,
    comptime path: []const u8,
    comptime kind: []const u8,
    comptime detail: []const u8,
) Writer.Error!void {
    try out.writeAll(path ++ "\t" ++ kind ++ "\t" ++ detail ++ "\n");
}
