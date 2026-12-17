//! Decode a dictionary-based zlib stream from small input and output fragments.
const std = @import("std");
const wingman = @import("wingman");
const zlib = wingman.zlib;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const dictionary = "station=west; temperature=; humidity=;\n";
    const message = "station=west; temperature=23; humidity=51;\n";
    const next_record = "NEXT";
    const options: zlib.encode.Options = .{ .dictionary = dictionary };

    const encoder = try zlib.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const capacity = try zlib.encode.bound(message.len, options);
    const wire = try allocator.alloc(u8, capacity + next_record.len);
    defer allocator.free(wire);

    const encoded = try zlib.encode.into(message, wire[0..capacity], encoder, options);
    @memcpy(wire[encoded.len..][0..next_record.len], next_record);
    const input = wire[0 .. encoded.len + next_record.len];

    const workspace = try zlib.decode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    var restored: [message.len]u8 = undefined;
    const result = try restoreInFragments(input, dictionary, workspace, &restored);

    // The restored bytes are ready to use after the decoder verifies the trailer.
    if (!std.mem.eql(
        u8,
        restored[0..result.produced],
        message,
    ) or !std.mem.eql(u8, input[result.consumed..], next_record)) {
        return error.RoundTripMismatch;
    }

    var buffer: [256]u8 = undefined;
    var output: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try output.interface.print(
        "Verified {d} restored bytes. Next record is {s}.\n",
        .{ result.produced, input[result.consumed..] },
    );
    try output.interface.flush();
}

fn restoreInFragments(
    input: []const u8,
    dictionary: []const u8,
    workspace: *zlib.decode.Workspace,
    restored: []u8,
) !zlib.decode.Result {
    var history: [32 * 1024]u8 = undefined;
    var decoder: zlib.decode.StreamDecoder = undefined;
    try decoder.reset(.{ .workspace = workspace, .history = &history }, .{});

    const input_fragment_bytes = 3;
    var available: usize = @min(input.len, input_fragment_bytes);
    var consumed: usize = 0;
    var produced: usize = 0;
    var output_fragment: [5]u8 = undefined;
    while (true) {
        const progress = try decoder.step(
            .{ .bytes = input[consumed..available], .final = available == input.len },
            &output_fragment,
        );
        consumed += progress.consumed;
        if (progress.produced > restored.len - produced) return error.OutputTooSmall;
        @memcpy(restored[produced..][0..progress.produced], output_fragment[0..progress.produced]);
        produced += progress.produced;

        switch (progress.status) {
            // Make another fragment available, keeping any unconsumed bytes in the next slice.
            .need_input => available += @min(input_fragment_bytes, input.len - available),
            // The next step can refill output_fragment because we copied its used prefix.
            .need_output => {},
            .need_dictionary => {
                if (decoder.dictionaryId() != wingman.adler32.hash(
                    dictionary,
                )) return error.UnknownDictionary;
                try decoder.setDictionary(dictionary);
            },
            .complete => return .{ .consumed = consumed, .produced = produced },
        }
    }
}
