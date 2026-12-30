//! Complete public API calls from outside the library's test composition.
const std = @import("std");
const wingman = @import("wingman");
const adler32 = wingman.adler32;
const Crc32IsoHdlc = wingman.crc.Crc32IsoHdlc;
const crc = wingman.crc;
const Xxh32 = wingman.xxhash.Xxh32;
const Xxh64 = wingman.xxhash.Xxh64;
const xxhash = wingman.xxhash;
const blake3 = wingman.blake3;
const lz4 = wingman.lz4;
const deflate = wingman.deflate;
const zlib = wingman.zlib;
const gzip = wingman.gzip;
const riff = wingman.riff;
const wav = wingman.wav;
const lpcm = wingman.lpcm;
const g711 = wingman.g711;
const adpcm = wingman.adpcm;
const png = wingman.png;
const jpeg = wingman.jpeg;
const radiance = wingman.radiance;
const exif = wingman.exif;
const icc = wingman.icc;
const ktx2 = wingman.ktx2;
const dds = wingman.dds;
const KhronosDataFormatDescriptor = wingman.KhronosDataFormatDescriptor;
const bc = wingman.bc;
const etc = wingman.etc;
const dfont = wingman.dfont;
const sfnt = wingman.sfnt;
const bvh = wingman.bvh;
const acclaim = wingman.acclaim;
const RigidTransform = wingman.RigidTransform;
const ImageRegion = wingman.ImageRegion;

test "DDS package produces a 1D array and locates its second element's tail from the header" {
    const output = try dds.TextureOutput.init(
        .{
            .width = 2,
            .dimension = .one,
            .array_count = 2,
            .mip_count = 2,
            .format = .rgba8,
            .transfer = .srgb,
            .alpha_mode = .straight,
        },
        .{},
    );
    const allocator = std.testing.allocator;
    const storage = try allocator.alloc(u8, output.layout.file_size);
    defer allocator.free(storage);
    const payload = try output.payload(storage);
    // Fill each element's base mip and tail in file order.
    for (0..payload.len / 4) |texel| {
        const ramp: u8 = @intCast(texel * 8);
        payload[texel * 4 ..][0..4].* = .{ 13 + ramp, 120 + ramp, 162 + ramp, 176 };
    }
    const file = try output.finish(storage);
    const header_size = try dds.Layout.headerSize(file[0..128]);
    const layout = try dds.Layout.inspect(file[0..header_size], file.len, .{});
    const selection: dds.Layout.SliceSelection = .{ .layer = 1, .mip = 1 };
    const span = layout.slice(selection) orelse return error.MissingSlice;
    try std.testing.expectEqual(168, span.offset);
    try std.testing.expectEqual(4, span.byte_count);
    try std.testing.expectEqual(.srgb, layout.texture.transfer);
    try std.testing.expectEqual(.straight, layout.texture.alpha_mode);
    const table = dds.MipTable.init(layout);
    try std.testing.expectEqual(layout, table.layout());
    try std.testing.expectEqual(span, table.slice(selection).?);
    const second_chain = table.chain(1, null) orelse return error.MissingChain;
    try std.testing.expectEqual(span, second_chain.mip(1).?);
    try std.testing.expectEqual(span, second_chain.slice(1, 0).?);
    const container = try dds.Container.open(file, .{});
    const plane = container.slice(selection) orelse return error.MissingSlice;
    try std.testing.expectEqual(span, plane.span);
    try std.testing.expectEqualSlices(u8, &.{ 53, 160, 202, 176 }, plane.data);
    const borrowed = try dds.Container.openSlice(
        file,
        selection,
        .{},
    ) orelse return error.MissingSlice;
    try std.testing.expectEqual(plane.span, borrowed.span);
    try std.testing.expectEqual(plane.data.ptr, borrowed.data.ptr);
    try std.testing.expectEqual(null, try dds.Container.openSlice(file, .{ .layer = 2 }, .{}));
}

test "JPEG package selects metadata, a thumbnail and rows from an abbreviated picture" {
    const tiff = [_]u8{
        'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0,
    };
    const exif_segment = [_]u8{ 0xff, 0xe1, 0, 34 } ++ "Exif\x00\x00".* ++ tiff;
    var profile_bytes: [132]u8 = @splat(0);
    profile_bytes[3] = 132;
    profile_bytes[8] = 4;
    profile_bytes[12..24].* = "mntrRGB XYZ ".*;
    profile_bytes[36..40].* = "acsp".*;
    const icc_header = [_]u8{ 0xff, 0xe2, 0, 82 } ++ "ICC_PROFILE\x00".*;
    const app2 = icc_header ++
        [_]u8{ 2, 2 } ++
        profile_bytes[66..132].* ++
        icc_header ++
        [_]u8{ 1, 2 } ++
        profile_bytes[0..66].*;
    // The abbreviated picture carries one grayscale scan and refers to external coding tables.
    const jfif = [_]u8{ 0xff, 0xe0, 0, 19 } ++
        "JFIF\x00".* ++
        [_]u8{ 1, 2, 0, 0, 1, 0, 1, 1, 1, 25, 50, 75 };
    const picture_body = [_]u8{
        0xff, 0xc0, 0, 11, 8, 0, 2, 0, 3, 1, 1, 0x11, 0, 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0, 0x3f,
        0xff, 0xd9,
    };
    const picture = [_]u8{ 0xff, 0xd8 } ++ jfif ++ exif_segment ++ app2 ++ picture_body;
    const source = try jpeg.Source.open(&picture, .{});
    try std.testing.expectEqual(3, source.header.width);
    try std.testing.expectEqual(.baseline, source.header.first_process);
    const attributes = (try source.exif(.{})) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.right_top, (try attributes.orientation()).?);

    const chunks = (try source.icc(profile_bytes.len)) orelse return error.TestUnexpectedResult;
    var storage: [profile_bytes.len]u8 = undefined;
    const assembled = try chunks.assembleInto(&storage);
    const profile = try icc.Profile.open(assembled, .{ .tags = 0 });
    try std.testing.expectEqualStrings("RGB ", &profile.color_space);
    try std.testing.expectEqualSlices(u8, &profile_bytes, profile.source);

    const allocator = std.testing.allocator;
    var thumbnails = source.thumbnails(.{});
    const thumbnail = (try thumbnails.next()).?;
    var thumbnail_pixels: [1][4]u8 = undefined;
    const preview = try jpeg.decode.thumbnailInto(
        u8,
        allocator,
        thumbnail,
        &thumbnail_pixels,
        0,
        .{},
    );
    try std.testing.expectEqual(1, preview.stride);
    try std.testing.expectEqual([4]u8{ 25, 50, 75, 255 }, preview.row(0).?[0]);

    // The tables-only stream assigns code zero to a zero DC difference and an AC end-of-block.
    const quantization = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++ @as([64]u8, @splat(1));
    const one_symbol = [_]u8{1} ++ @as([16]u8, @splat(0));
    const huffman = [_]u8{ 0xff, 0xc4, 0, 38, 0 } ++ one_symbol ++ [_]u8{0x10} ++ one_symbol;
    const table_bytes = quantization ++ huffman ++ [_]u8{ 0xff, 0xd9 };
    var tables = try jpeg.decode.Tables.open(&table_bytes, .{});
    const options: jpeg.decode.RgbaOptions = .{
        .decode = .{ .tables = &tables },
        .region = .{ .x = 1, .y = 1, .width = 2, .height = 1 },
    };
    var decoded = try jpeg.decode.rgbaAlloc(u16, allocator, source, options);
    defer decoded.deinit(allocator);
    const gray: [4]u16 = .{ 32896, 32896, 32896, 65535 };
    try std.testing.expectEqualSlices([4]u16, &.{ gray, gray }, decoded.pixels);
    var caller_pixels: [3][4]u16 = @splat(.{ 0, 0, 0, 0 });
    const crop = try jpeg.decode.rgbaInto(u16, allocator, source, &caller_pixels, 3, options);
    try std.testing.expectEqual(3, crop.stride);
    try std.testing.expectEqualSlices([4]u16, decoded.pixels, crop.row(0).?);
    try std.testing.expectEqual(2, crop.pixels.len);
    try std.testing.expectEqual([4]u16{ 0, 0, 0, 0 }, caller_pixels[2]);

    var rows = try jpeg.decode.RowReader.initAlloc(allocator, source, .rgba16, options);
    defer rows.deinit(allocator);
    const row = rows.next().?;
    try std.testing.expectEqual(1, row.x);
    try std.testing.expectEqual(1, row.y);
    try std.testing.expectEqualSlices([4]u16, decoded.pixels, row.pixels.rgba16);
    try std.testing.expect(rows.next() == null);

    var stream: jpeg.decode.StreamDecoder = .{};
    defer stream.deinit(allocator);
    try stream.reset(allocator, .{ .format = .rgba16, .rgba = options });
    var saw_row = false;
    for (picture) |byte| {
        var fragment = [1]u8{byte};
        const progress = try stream.step(allocator, .{ .bytes = &fragment });
        @memset(&fragment, 0xa5);
        try std.testing.expectEqual(1, progress.consumed);
        switch (progress.event) {
            .need_input => {},
            .row => |borrowed| {
                try std.testing.expect(!saw_row);
                try std.testing.expectEqual(1, borrowed.y);
                try std.testing.expectEqualSlices([4]u16, decoded.pixels, borrowed.pixels.rgba16);
                saw_row = true;
            },
            .complete, .canceled => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(saw_row);
    const finished = try stream.step(allocator, .{ .final = true });
    try std.testing.expectEqual(.complete, finished.event);
}

test "JPEG package retains sixteen-bit hierarchical predictive samples" {
    const layout = [_]u8{ 0xff, 0xde, 0, 11, 16, 0, 1, 0, 1, 1, 1, 0x11, 0 };
    const huffman = [_]u8{ 0xff, 0xc4, 0, 20, 0, 1 } ++ @as([16]u8, @splat(0));
    const initial = [_]u8{
        0xff, 0xc3, 0, 11, 16, 0, 1, 0, 1, 1, 1, 0x11, 0, 0xff, 0xda, 0, 8, 1, 1, 0, 1, 0, 0, 0x7f,
    };
    // Zero correction preserves the initial sample, which is the sixteen-bit midpoint.
    const correction = [_]u8{
        0xff, 0xc7, 0, 11, 16, 0, 1, 0, 1, 1, 1, 0x11, 0, 0xff, 0xda, 0, 8, 1, 1, 0, 0, 0, 0, 0x7f,
    };
    const bytes = [_]u8{ 0xff, 0xd8 } ++
        layout ++
        huffman ++
        initial ++
        correction ++
        [_]u8{ 0xff, 0xd9 };
    const source = try jpeg.Source.open(&bytes, .{});
    try std.testing.expect(source.header.hierarchical);
    try std.testing.expectEqual(2, source.header.frame_count);
    const allocator = std.testing.allocator;
    var native = try jpeg.decode.nativeAlloc(u16, allocator, source, .{});
    defer native.deinit(allocator);
    try std.testing.expectEqual(16, native.precision);
    try std.testing.expectEqualSlices(u16, &.{32768}, native.plane(0).?.samples);
    var rows = try jpeg.decode.RowReader.initAlloc(allocator, source, .rgba16, .{});
    defer rows.deinit(allocator);
    try std.testing.expectEqual(
        [4]u16{ 32768, 32768, 32768, 65535 },
        rows.next().?.pixels.rgba16[0],
    );
}

test "JPEG package prepares a predictive picture and writes caller storage" {
    const samples = [_]u16{ 0, 65535, 32768, 32899, 15, 1024 };
    const components = [_]jpeg.ImageInput.Component{
        .{ .id = 1, .samples = .{ .words = &samples } },
    };
    const input: jpeg.ImageInput = .{
        .width = 3,
        .height = 2,
        .precision = 16,
        .color = .grayscale,
        .components = &components,
    };
    const allocator = std.testing.allocator;
    const coding = [_]jpeg.encode.Entropy{
        .{ .huffman = .optimized },
        .{ .arithmetic = .{ .dc = .{ .{ .upper = 3 }, .{}, .{}, .{} } } },
    };
    for (coding) |entropy| {
        var prepared = try jpeg.encode.Prepared.initAlloc(
            allocator,
            input,
            .{
                .coding = .{ .predictive = .{ .predictor = 7 } },
                .entropy = entropy,
                .restart_interval = 3,
            },
        );
        defer prepared.deinit(allocator);
        const destination = try allocator.alloc(u8, prepared.encodedSize() + 1);
        defer allocator.free(destination);
        destination[prepared.encodedSize()] = 0xa5;
        const wire = try prepared.writeInto(destination);
        try std.testing.expectEqual(prepared.encodedSize(), wire.len);
        try std.testing.expectEqual(0xa5, destination[wire.len]);

        const source = try jpeg.Source.open(wire, .{});
        var image = try jpeg.decode.nativeAlloc(u16, allocator, source, .{});
        defer image.deinit(allocator);
        try std.testing.expectEqual(16, image.precision);
        try std.testing.expectEqualSlices(u16, &samples, image.plane(0).?.samples);
    }
}

test "Radiance package crops an independently framed XYZE picture and repacks its words" {
    const header =
        "#?RADIANCE\r\nFORMAT=32-bit_rle_xyze\r\nVIEW= -vtv\r\nEXPOSURE=2\r\n\r\n-X 3 +Y 2\r\n";
    // Columns are right to left. Within each column the bottom pixel comes first.
    const words = [_]u8{
        133, 64, 32, 129, 130, 64, 32, 129, 132, 64, 32, 129, 129, 64, 32, 129, 128, 64, 32, 129,
        128, 64, 32, 129,
    };
    const source = try radiance.Source.open(header ++ words, .{});
    try std.testing.expectEqual(.xyze, source.header.format);
    try std.testing.expectEqual(2, source.header.metadata.exposure);
    const region: ImageRegion = .{ .x = 1, .y = 0, .width = 2, .height = 2 };
    const sizes = try radiance.decode.requirements(source, region, 3);
    try std.testing.expectEqual(5, sizes.destination_pixels);
    try std.testing.expectEqual(2, sizes.scanline_pixels);

    const guard: [3]f32 = @splat(-1);
    var pixels: [6][3]f32 = @splat(guard);
    var scanline: [2][4]u8 = undefined;
    const view = try radiance.decode.regionInto(
        source,
        region,
        &pixels,
        &scanline,
        .{ .stride = 3, .interpretation = .{ .corrections = .original } },
    );
    try std.testing.expectEqual(.xyz, view.color.basis);
    try std.testing.expectEqual(.photometric, view.color.units);
    try std.testing.expectEqualSlices(
        [3]f32,
        &.{
            .{ 129.5 / 256.0, 64.5 / 256.0, 32.5 / 256.0 },
            .{ 130.5 / 256.0, 64.5 / 256.0, 32.5 / 256.0 },
        },
        view.row(0).?,
    );
    try std.testing.expectEqualSlices(
        [3]f32,
        &.{
            .{ 132.5 / 256.0, 64.5 / 256.0, 32.5 / 256.0 },
            .{ 133.5 / 256.0, 64.5 / 256.0, 32.5 / 256.0 },
        },
        view.row(1).?,
    );
    try std.testing.expectEqual(guard, pixels[2]);
    try std.testing.expectEqual(guard, pixels[5]);

    const allocator = std.testing.allocator;
    const repacked = try radiance.encode.repackAlloc(
        allocator,
        source,
        .{ .packets = .legacy_rle },
    );
    defer allocator.free(repacked);
    const expected_words = words[0..20].* ++ [_]u8{ 1, 1, 1, 1 };
    try std.testing.expectEqualSlices(u8, header ++ expected_words, repacked);
    const reopened = try radiance.Source.open(repacked, .{});
    var walk = try reopened.scanlines(&scanline);
    var offset: usize = 0;
    while (try walk.next()) |line| {
        try std.testing.expectEqualSlices(
            u8,
            words[offset..][0..8],
            std.mem.sliceAsBytes(line.pixels),
        );
        offset += 8;
    }
    try std.testing.expectEqual(words.len, offset);
}

test "Radiance package composes a scanline writer and disposable fragments" {
    const layout: radiance.ScanLayout = .{ .width = 2, .height = 1 };
    const options: radiance.encode.Options = .{ .packets = .flat };
    var wire: [96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&wire);
    var encode_scratch: [8]u8 = undefined;
    var encoder = try radiance.encode.StreamEncoder.init(
        &writer,
        layout,
        .xyz,
        &encode_scratch,
        options,
    );
    try encoder.writeStoredScanline(&.{ .{ 128, 64, 32, 129 }, .{ 0, 0, 0, 0 } });
    try encoder.finish();
    const header = "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 2\n";
    try std.testing.expectEqualSlices(
        u8,
        header ++ [_]u8{ 128, 64, 32, 129, 0, 0, 0, 0 },
        writer.buffered(),
    );

    var header_scratch: [32]u8 = undefined;
    var decoder: radiance.decode.StreamDecoder = undefined;
    try decoder.reset(&header_scratch, .{});
    var scanline: [2][4]u8 = undefined;
    var pixels: [2][3]f32 = undefined;
    const input = writer.buffered();
    var position: usize = 0;
    var offered_end: usize = 5;
    var saw_row = false;
    while (true) {
        const progress = try decoder.step(.{
            .bytes = input[position..offered_end],
            .final = offered_end == input.len,
        });
        position += progress.consumed;
        switch (progress.event) {
            .need_input => {
                try std.testing.expect(offered_end < input.len);
                offered_end = @min(offered_end + 5, input.len);
            },
            .need_storage => |sizes| {
                try std.testing.expectEqual(layout, decoder.header().?.layout);
                try std.testing.expectEqual(2, sizes.scanline_pixels);
                try std.testing.expectEqual(2, sizes.row_storage_pixels);
                try decoder.setStorage(.{ .scanline = &scanline, .pixels = &pixels });
            },
            .row => |row| {
                try std.testing.expect(!saw_row and row.provisional);
                try std.testing.expectEqual(0, row.y);
                try std.testing.expectEqualSlices(
                    [3]f32,
                    &.{ .{ 128.5 / 128.0, 64.5 / 128.0, 32.5 / 128.0 }, .{ 0, 0, 0 } },
                    row.pixels,
                );
                saw_row = true;
            },
            .complete => break,
            .canceled => return error.UnexpectedCancellation,
        }
    }
    try std.testing.expect(saw_row);
    try std.testing.expectEqual(input.len, position);
}

test "PNG package decodes independently framed pixels and writes a PNG" {
    // Python zlib 1.3.2 compressed these RGBA8 rows; chunk lengths and CRCs were framed separately.
    const fixture = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0xf4, 0x22, 0x7f,
        0x8a, 0x00, 0x00, 0x00, 0x11, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xd0,
        0xc0, 0x90, 0x72, 0xe2, 0x3f, 0x00, 0x0e, 0x3c,
        0x03, 0xab, 0x18, 0x49, 0xf9, 0xe5, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42,
        0x60, 0x82,
    };
    const expected = [_]u8{ 255, 0, 0, 128, 0, 100, 200, 255 };
    const allocator = std.testing.allocator;
    const source = try png.Source.open(&fixture, .{});
    try std.testing.expectEqual(2, source.width);
    try std.testing.expectEqual(1, source.height);
    const rectangle: ImageRegion = .{ .x = 0, .y = 0, .width = 2, .height = 1 };
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        source.regionRequirements(u8, rectangle, .{ .limits = .{ .maximum_records = 0 } }),
    );
    var decoded = try png.decode.rgbaAlloc(u8, allocator, &fixture, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &expected, decoded.texels);
    try std.testing.expectEqual(8, decoded.encoded_bit_depth);
    try std.testing.expectEqual(6, decoded.encoded_color_type);

    const compression: png.encode.Compression = .{ .level = 6 };
    const encoded = try png.encode.alloc(
        allocator,
        try png.ImageInput.rgba8(&expected, 2, 1),
        .{ .compression = compression },
    );
    defer allocator.free(encoded);
    var recovered = try png.decode.rgbaAlloc(u8, allocator, encoded, .{});
    defer recovered.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &expected, recovered.texels);
    encoded[encoded.len - 1] ^= 1;
    try std.testing.expectError(error.InvalidPng, png.Source.open(encoded, .{}));
}

test "PNG chunk API preserves unknown metadata and decoded pixels" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{ 11, 23, 47, 255 };
    const encoded = try png.encode.alloc(allocator, try png.ImageInput.rgba8(&pixels, 1, 1), .{});
    defer allocator.free(encoded);
    const source = try png.Source.open(encoded, .{});
    const custom: png.Chunk = .{ .name = "vpAg".*, .data = "private metadata" };
    const output = try allocator.alloc(u8, encoded.len + try custom.byteCount());
    defer allocator.free(output);
    @memcpy(output[0..8], encoded[0..8]);
    var offset: usize = 8;
    var chunks = source.chunks();
    while (try chunks.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.name, "IEND")) {
            offset += (try custom.writeInto(output[offset..])).len;
        }
        offset += (try chunk.writeInto(output[offset..])).len;
    }
    try std.testing.expectEqual(output.len, offset);
    const rewritten = try png.Source.open(output, .{});
    var records = rewritten.chunks();
    var found = false;
    while (try records.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.name, &custom.name)) {
            try std.testing.expect(chunk.isAncillary());
            try std.testing.expect(chunk.isPrivate());
            try std.testing.expect(chunk.isSafeToCopy());
            try std.testing.expectEqualStrings(custom.data, chunk.data);
            found = true;
        }
    }
    try std.testing.expect(found);
    var decoded = try png.decode.rgbaAlloc(u8, allocator, output, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.texels);
}

test "PNG retained allocation owns output after borrowed storage retires" {
    const allocator = std.testing.allocator;
    var pixels: [65 * 9 * 4]u8 = undefined;
    for (&pixels, 0..) |*byte, i| byte.* = @truncate(i *% 29 +% i / 61);
    const expected = pixels;
    var retention: [4098]u8 = @splat(0xa5);
    const encoded = try png.encode.allocWithRetention(
        allocator,
        allocator,
        try png.ImageInput.rgba8(&pixels, 65, 9),
        .{
            .filter = .{ .fixed = .up },
            .compression = .{ .strategy = .four_byte_runs },
            .data_chunk_bytes = 17,
        },
        retention[1 .. retention.len - 1],
    );
    defer allocator.free(encoded);
    try std.testing.expectEqual(@as(u8, 0xa5), retention[0]);
    try std.testing.expectEqual(@as(u8, 0xa5), retention[retention.len - 1]);
    @memset(&pixels, 0);
    @memset(&retention, 0);
    var recovered = try png.decode.rgbaAlloc(u8, allocator, encoded, .{});
    defer recovered.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &expected, recovered.texels);
}

test "APNG public frames inspect and compose into a borrowed canvas" {
    const allocator = std.testing.allocator;
    const base = [_]u8{ 7, 11, 13, 255, 17, 19, 23, 255 };
    const overlay = [_]u8{ 29, 31, 37, 255 };
    const frames = [_]png.AnimationInput.Frame{
        .{
            .width = 2,
            .height = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &base } },
            .delay = .{ .numerator = 1, .denominator = 0 },
        },
        .{
            .width = 1,
            .height = 1,
            .x = 1,
            .samples = .{ .packed_bytes = .{ .bytes = &overlay } },
            .delay = .{ .numerator = 3, .denominator = 20 },
            .dispose = .background,
            .blend = .over,
        },
    };
    const encoded = try png.encode.animation.alloc(
        allocator,
        .{
            .width = 2,
            .height = 1,
            .color_type = .rgba,
            .bit_depth = 8,
            .frames = &frames,
            .play_count = 1,
        },
        .{},
    );
    defer allocator.free(encoded);
    const source = try png.AnimationSource.open(encoded, .{});
    try std.testing.expectEqual(2, source.frame_count);
    try std.testing.expectEqual(1, source.play_count);
    try std.testing.expect(source.default_is_frame);
    var iterator = source.frames();
    const first_control = (iterator.next()).?.control;
    const second_control = (iterator.next()).?.control;
    try std.testing.expectEqual(100, first_control.delay.effectiveDenominator());
    try std.testing.expectEqual(1, second_control.x);
    try std.testing.expectEqual(png.FrameControl.Disposal.background, second_control.dispose);
    try std.testing.expectEqual(png.FrameControl.Blend.over, second_control.blend);
    try std.testing.expectEqual(null, iterator.next());

    var animation = try png.decode.animation.alloc(u8, allocator, encoded, .{});
    defer animation.deinit(allocator);
    var player = try png.Animation(u8).Player.initAlloc(allocator, &animation, .{});
    defer player.deinit(allocator);
    const first = player.next().?;
    const copy = first.pixels[0..8].*;
    const canvas = first.pixels.ptr;
    try std.testing.expectEqual(base, copy);
    try std.testing.expectEqual(100, first.delay.effectiveDenominator());
    const second = player.next().?;
    try std.testing.expectEqual(canvas, second.pixels.ptr);
    try std.testing.expectEqual(base, copy);
    try std.testing.expectEqualSlices(u8, &.{ 7, 11, 13, 255, 29, 31, 37, 255 }, second.pixels);
    try std.testing.expectEqual(3, second.delay.numerator);
    try std.testing.expectEqual(20, second.delay.denominator);
    try std.testing.expectEqual(null, player.next());
}

test "gzip verifies a member and rejects a damaged trailer" {
    const allocator = std.testing.allocator;
    const encoder = try gzip.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const decoder = try gzip.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    const source = "a gzip consumer; a gzip consumer";
    const storage = try allocator.alloc(u8, try gzip.encode.bound(source.len, .{}));
    defer allocator.free(storage);
    const encoded = try gzip.encode.into(source, storage, encoder, .{});
    var output: [source.len]u8 = undefined;
    const result = try gzip.decode.into(
        encoded,
        &output,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(encoded.len, result.consumed);
    try std.testing.expectEqual(@as(usize, 1), result.members);
    try std.testing.expectEqualStrings(source, &output);
    encoded[encoded.len - 8] ^= 1;
    try std.testing.expectError(
        error.InvalidStream,
        gzip.decode.into(encoded, &output, .{ .workspace = decoder }, .{}),
    );
}

test "zlib verifies a framed stream and rejects a damaged checksum" {
    const allocator = std.testing.allocator;
    const encoder = try zlib.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const decoder = try zlib.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    const source = "a zlib consumer; a zlib consumer";
    const storage = try allocator.alloc(u8, try zlib.encode.bound(source.len, .{}));
    defer allocator.free(storage);
    const encoded = try zlib.encode.into(source, storage, encoder, .{});
    try zlib.decode.validateDictionaryFreeHeader(encoded[0..2]);
    var output: [source.len]u8 = undefined;
    const result = try zlib.decode.into(
        encoded,
        &output,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(encoded.len, result.consumed);
    try std.testing.expectEqualStrings(source, &output);
    encoded[encoded.len - 1] ^= 1;
    try std.testing.expectError(
        error.InvalidStream,
        zlib.decode.into(encoded, &output, .{ .workspace = decoder }, .{}),
    );
}

test "raw DEFLATE round trip uses caller workspaces and checks extent" {
    const allocator = std.testing.allocator;
    const encoder = try deflate.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const decoder = try deflate.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    const source = "independent consumer; independent consumer";
    const storage = try allocator.alloc(u8, try deflate.encode.bound(source.len));
    defer allocator.free(storage);
    const encoded = try deflate.encode.into(source, storage, encoder, .{});
    var output: [source.len]u8 = undefined;
    const result = try deflate.decode.into(
        encoded,
        &output,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(source.len, result.produced);
    try std.testing.expectEqual(encoded.len, result.consumed);
    try std.testing.expectEqualStrings(source, &output);
}

test "bounded run encoding and producer staging use the package facades" {
    const allocator = std.testing.allocator;
    var source: [96]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = "abcd"[i % 4];
    var wire: [zlib.encode.four_byte_runs.short.output_capacity]u8 = undefined;
    var restored: [source.len]u8 = undefined;
    const decoder = try deflate.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);

    const raw = try deflate.encode.four_byte_runs.short.into(&source, &wire);
    const raw_result = try deflate.decode.into(
        raw,
        &restored,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(raw.len, raw_result.consumed);
    try std.testing.expectEqualSlices(u8, &source, &restored);

    const framed = try zlib.encode.four_byte_runs.short.into(&source, &wire);
    const framed_result = try zlib.decode.into(
        framed,
        &restored,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(framed.len, framed_result.consumed);
    try std.testing.expectEqualSlices(u8, &source, &restored);

    // Independently framed final stored block containing A, with Adler-32 0x00420042.
    const stored_a = [_]u8{
        0x78, 0x01, 0x01, 0x01, 0x00, 0xfe, 0xff, 0x41,
        0x00, 0x42, 0x00, 0x42,
    };
    var stored: [zlib.encode.short_stored.output_capacity]u8 = undefined;
    try std.testing.expectEqualSlices(
        u8,
        &stored_a,
        try zlib.encode.short_stored.into("A", &stored),
    );

    const workspace = try zlib.encode.four_byte_runs.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    defer workspace.clear();
    var encoder: zlib.encode.four_byte_runs.StreamEncoder = undefined;
    try encoder.reset(workspace, .{});
    // Drain the header, then fill and immediately commit the borrowed input prefix.
    var written = (try encoder.step(&.{}, &wire, .process)).produced;
    const input = encoder.inputBuffer() orelse return error.MissingInputBuffer;
    @memcpy(input[0..source.len], &source);
    const committed = try encoder.commitInput(source.len, wire[written..]);
    try std.testing.expectEqual(source.len, committed.consumed);
    written += committed.produced;
    var complete = false;
    for (0..4) |_| {
        const progress = try encoder.step(&.{}, wire[written..], .finish);
        written += progress.produced;
        if (progress.status == .complete) {
            complete = true;
            break;
        }
    }
    try std.testing.expect(complete);
    const staged = try zlib.decode.into(
        wire[0..written],
        &restored,
        .{ .workspace = decoder },
        .{ .output_size = .exact, .trailing_data = .reject },
    );
    try std.testing.expectEqual(written, staged.consumed);
    try std.testing.expectEqualSlices(u8, &source, &restored);
}

test "raw DEFLATE levels and exact output errors are available to consumers" {
    const allocator = std.testing.allocator;
    const encoder = try deflate.encode.Workspace.create(allocator);
    defer encoder.destroy(allocator);
    const decoder = try deflate.decode.Workspace.create(allocator);
    defer decoder.destroy(allocator);
    const source = "a small repeated record; a small repeated record";
    var encoded_storage: [256]u8 = undefined;
    var output: [source.len + 2]u8 = @splat(0xa5);

    for ([_]u8{ 0, 1, 3, 6, 9 }) |level| {
        const encoded = try deflate.encode.into(
            source,
            &encoded_storage,
            encoder,
            .{ .compression = .{ .level = level } },
        );
        if (level == 0) {
            // The two block-type bits identify an uncompressed stored block.
            try std.testing.expectEqual(@as(u8, 0), (encoded[0] >> 1) & 0b11);
        }
        @memset(&output, 0xa5);
        const decoded = try deflate.decode.into(
            encoded,
            output[1 .. source.len + 1],
            .{ .workspace = decoder },
            .{ .output_size = .exact, .trailing_data = .reject },
        );
        try std.testing.expectEqual(source.len, decoded.produced);
        try std.testing.expectEqualSlices(u8, source, output[1 .. source.len + 1]);
        try std.testing.expectEqual(@as(u8, 0xa5), output[0]);
        try std.testing.expectEqual(@as(u8, 0xa5), output[source.len + 1]);

        // A raw end before the requested exact extent has its own error; no output is published.
        try std.testing.expectError(
            error.OutputSizeMismatch,
            deflate.decode.into(
                encoded,
                &output,
                .{ .workspace = decoder },
                .{ .output_size = .exact },
            ),
        );
    }

    @memset(&encoded_storage, 0xa5);
    try std.testing.expectError(
        error.InvalidOptions,
        deflate.encode.into(
            source,
            &encoded_storage,
            encoder,
            .{ .compression = .{ .level = 10 } },
        ),
    );
    try std.testing.expect(std.mem.allEqual(u8, &encoded_storage, 0xa5));
}

test "BC1 package selects the alpha interpretation for the same encoded bytes" {
    const encoded = [8]u8{ 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    const format: bc.Format = .bc1_rgb;
    try std.testing.expectEqual(encoded.len, format.encodedBlockByteCount());
    try std.testing.expectEqual(.rgba8, format.decodedTexelLayout());
    var texels: [16][4]u8 = undefined;
    const output = std.mem.asBytes(&texels);
    try bc.decodeBlock(format, &encoded, output);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 255 }, texels[15]);
    try bc.decodeBlock(.bc1_rgba, &encoded, output);
    try std.testing.expect(std.mem.allEqual(u8, output, 0));
    const short: bc.DecodeError = error.TruncatedBlock;
    try std.testing.expectError(short, bc.decodeBlock(format, encoded[0..7], output));
}

test "BC6H and BC7 expose native HDR RGB and transparent RGBA8" {
    const hdr = [16]u8{ 0x4f, 0, 0xff, 1, 0, 0, 0x7e, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const format: bc.Format = .bc6h_sfloat;
    try std.testing.expectEqual(.rgb_f32, format.decodedTexelLayout());
    var rgb: [48]f32 = undefined;
    try bc.decodeBlockF32(format, &hdr, &rgb);
    try std.testing.expectEqual([3]f32{ 0x1p-24, -0x1p-24, 0 }, rgb[0..3].*);

    const color = [16]u8{ 0xc0, 0xff, 0x9f, 0x42, 0x39, 0x9d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var rgba: [64]u8 = undefined;
    try bc.decodeBlock(.bc7, &color, &rgba);
    try std.testing.expectEqual([4]u8{ 254, 40, 78, 0 }, rgba[0..4].*);
}

test "KTX2 package exposes a BC1 mip without supercompression for raster decoding" {
    // Vulkan BC1 RGBA UNORM uses the Khronos BC1A model and alpha-present channel.
    const vk_bc1_rgba_unorm = 133;
    const descriptor: KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 128,
        .color_primaries = 1,
        .transfer_function = 1,
        .block_extent = .{ 4, 4, 1, 1 },
        .bytes_plane = .{ 8, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &.{
            .{
                .bit_offset = 0,
                .bit_length = 64,
                .channel_type = 1,
                .lower = 0,
                .upper = 0xffffffff,
            },
        },
    };
    const base = [_]u8{
        0, 0xf8, 0, 0, 0, 0, 0, 0,
    } ++ [_]u8{ 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    var descriptor_storage: [44]u8 = undefined;
    const texture: ktx2.TextureInput = .{
        .header = .{ .vk_format = vk_bc1_rgba_unorm, .width = 5, .height = 3 },
        .descriptor = try descriptor.encodeInto(&descriptor_storage),
        .levels = &.{.{ .data = &base, .uncompressed_size = base.len }},
    };
    var file_storage: [168]u8 = undefined;
    const file = try texture.encodeInto(&file_storage, .{});
    const container = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(.none, container.header.supercompression);
    try std.testing.expectEqual(vk_bc1_rgba_unorm, container.header.vk_format);
    const level = container.level(0) orelse return error.MissingMip;
    const mip: bc.EncodedImage = .{
        .width = container.header.width,
        .height = container.header.height,
        .format = .bc1_rgba,
        .data = level.data,
    };
    const allocator = std.testing.allocator;
    var decoded = try mip.decodeAlloc(u8, allocator, null, .{});
    defer decoded.deinit(allocator);
    const red = [4]u8{ 255, 0, 0, 255 };
    const row = [5][4]u8{ red, red, red, red, .{ 0, 0, 0, 0 } };
    const expected = [3][5][4]u8{ row, row, row };
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), decoded.samples);
}

test "BC5 signed encoding preserves native components through the public package" {
    const pixels: [15][2]u8 = @splat(.{ 0x80, 37 });
    const source: bc.TexelImage = .{
        .width = 5,
        .height = 3,
        .samples = .{ .rg8_snorm = std.mem.asBytes(&pixels) },
    };
    const format: bc.Format = .bc5_snorm;
    const work = try source.encodeWorkUnits(format, .refined);
    try std.testing.expectEqual(2 * bc.blockEncodeWorkUnits(format, .refined), work);
    const options: bc.TexelImage.EncodeOptions = .{
        .fitting = .{ .effort = .refined, .maximum_work_units = work },
    };
    try std.testing.expectEqual(32, try source.encodedByteCount(format, 0));
    const allocator = std.testing.allocator;
    const wire = try source.encodeAlloc(format, allocator, null, options);
    defer allocator.free(wire);
    try std.testing.expectEqual(32, wire.len);
    const encoded: bc.EncodedImage = .{
        .width = source.width,
        .height = source.height,
        .format = format,
        .data = wire,
    };
    var decoded: [15][2]u8 = undefined;
    try encoded.decodeInto(u8, std.mem.asBytes(&decoded), 0, null, .{});
    try std.testing.expectEqual(@as([15][2]u8, @splat(.{ 0x81, 37 })), decoded);
}

test "BC6H raster pitches count float samples for texels and bytes for blocks" {
    // Three RGB texels and one unused sample per row. The last row starts a second block.
    const row = [_]f32{ 1, 1, 1, 1, 1, 1, 1, 1, 1, std.math.nan(f32) };
    const samples = row ++ row ++ row ++ row ++ @as([9]f32, @splat(2));
    const image: bc.TexelImage = .{
        .width = 3,
        .height = 5,
        .samples = .{ .rgb_f32 = &samples },
        .row_pitch = row.len,
    };
    const format: bc.Format = .bc6h_ufloat;
    const block_pitch = 20;
    const work = try image.encodeWorkUnits(format, .balanced);
    try std.testing.expectEqual(2 * bc.blockEncodeWorkUnits(format, .balanced), work);
    try std.testing.expectEqual(36, try image.encodedByteCount(format, block_pitch));

    var storage: [40]u8 = @splat(0xa5);
    var options: bc.TexelImage.EncodeOptions = .{ .fitting = .{ .maximum_work_units = work - 1 } };
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        image.encodeInto(format, &storage, block_pitch, null, options),
    );
    try std.testing.expect(std.mem.allEqual(u8, &storage, 0xa5));

    options.fitting.maximum_work_units = work;
    const encoded: bc.EncodedImage = .{
        .width = image.width,
        .height = image.height,
        .format = format,
        .block_row_pitch = block_pitch,
        .data = try image.encodeInto(format, &storage, block_pitch, null, options),
    };
    try std.testing.expectEqual(36, encoded.data.len);
    try std.testing.expectEqual(encoded.data.len, try encoded.encodedByteCount());
    try std.testing.expect(std.mem.allEqual(u8, storage[16..20], 0));
    try std.testing.expect(std.mem.allEqual(u8, storage[36..], 0xa5));

    try std.testing.expectEqual(samples.len, try encoded.decodedSampleCount(row.len));
    var decoded: [50]f32 = @splat(-1);
    try encoded.decodeInto(f32, &decoded, row.len, null, .{});
    for (0..image.height) |y| {
        const start = y * row.len;
        try std.testing.expectEqualSlices(f32, samples[start..][0..9], decoded[start..][0..9]);
        try std.testing.expectEqual(-1, decoded[start + 9]);
    }
}

test "BC6H and BC7 encode through the public package" {
    const negative_rgb: [48]f32 = @splat(-1);
    var rejected: [16]u8 = @splat(0xa5);
    const unsigned_encoding: bc.EncodeF32Error!void = bc.encodeBlockF32(
        .bc6h_ufloat,
        &negative_rgb,
        &rejected,
        .{},
    );
    try std.testing.expectError(error.InvalidSample, unsigned_encoding);
    try std.testing.expectEqual(@as([16]u8, @splat(0xa5)), rejected);

    const hdr: [5 * 3 * 3]f32 = @splat(-65504);
    const source: bc.TexelImage = .{ .width = 5, .height = 3, .samples = .{ .rgb_f32 = &hdr } };
    var payload: [32]u8 = undefined;
    const encoded: bc.EncodedImage = .{
        .width = source.width,
        .height = source.height,
        .format = .bc6h_sfloat,
        .data = try source.encodeInto(.bc6h_sfloat, &payload, 0, null, .{}),
    };
    var rgb: [hdr.len]f32 = undefined;
    try std.testing.expectEqual(payload.len, try source.encodedByteCount(.bc6h_sfloat, 0));
    try std.testing.expectEqual(rgb.len, try encoded.decodedSampleCount(0));
    try encoded.decodeInto(f32, &rgb, 0, null, .{});
    try std.testing.expectEqual(hdr, rgb);

    const texels: [16][4]u8 = @splat(.{ 254, 40, 78, 0 });
    const bytes = std.mem.asBytes(&texels);
    try bc.encodeBlock(.bc7, bytes, &payload, .{});
    var rgba: [64]u8 = undefined;
    try bc.decodeBlock(.bc7, &payload, &rgba);
    try std.testing.expectEqualSlices(u8, bytes, &rgba);
}

test "ETC and EAC compose split tiles and report refused work" {
    var pixels: [16][4]u8 = undefined;
    for (&pixels, 0..) |*pixel, index| {
        const color: u8 = if (index % 4 < 2) 0 else 255;
        pixel.* = .{ color, color, color, 103 };
    }
    const samples: [16]u8 = @splat(103);
    var block: [8]u8 = undefined;
    try etc.encodeBlock(&pixels, &block, .{ .effort = .balanced });
    var decoded: [64]u8 = undefined;
    try etc.decodeBlock(&block, &decoded);
    for (0..16) |index|
        try std.testing.expectEqual(255, decoded[index * 4 + 3]);
    try etc.encodeAlphaBlock(&samples, &block, .{});
    try std.testing.expect(block[1] >> 4 != 0);
    var alpha: [16]u8 = undefined;
    try etc.decodeAlphaBlock(&block, &alpha);
    try std.testing.expectEqualSlices(u8, &samples, &alpha);
    for (alpha, 0..) |value, index| decoded[index * 4 + 3] = value;
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&pixels), &decoded);
    const red_samples: [16]u8 = @splat(103);
    try etc.encodeR11Block(&red_samples, &block, .{});
    var red: [16]u16 = undefined;
    try etc.decodeR11Block(&block, &red);
    try std.testing.expect(std.mem.allEqual(u16, &red, 827));
    try std.testing.expectError(
        error.WorkBudgetExceeded,
        etc.encodeBlock(&pixels, &block, .{ .maximum_work_units = 0 }),
    );
}

test "KTX2 writes and borrows an explicitly supplied level" {
    const samples = [_]KhronosDataFormatDescriptor.Sample{
        .{ .bit_offset = 0, .bit_length = 8, .channel_type = 0, .lower = 0, .upper = 255 },
    };
    const descriptor = KhronosDataFormatDescriptor.BasicInput{
        .color_model = 1,
        .bytes_plane = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &samples,
    };
    var descriptor_storage: [44]u8 = undefined;
    const descriptor_bytes = try descriptor.encodeInto(&descriptor_storage);
    const parsed_descriptor = try KhronosDataFormatDescriptor.open(descriptor_bytes);
    try std.testing.expectEqual(8, parsed_descriptor.sample(0).?.bit_length);
    var descriptor_blocks = parsed_descriptor.blocks();
    try std.testing.expectEqual(0, descriptor_blocks.next().?.vendor_id);
    try std.testing.expectEqual(null, descriptor_blocks.next());
    const pixels = [_]u8{ 23, 42 };
    const levels = [_]ktx2.Level{.{ .data = &pixels, .uncompressed_size = pixels.len }};
    const entries = [_]ktx2.Metadata.Entry{
        .{ .key = "a", .value = &.{ 0, 255, 0 } },
        .{ .key = "é", .value = &.{} },
    };
    const texture: ktx2.TextureInput = .{
        .header = .{ .vk_format = 9, .width = 2, .height = 1 },
        .descriptor = descriptor_bytes,
        .levels = &levels,
        .metadata = &entries,
    };
    var output: [256]u8 = @splat(0xa5);
    const file = try texture.encodeInto(&output, .{});
    const container = try ktx2.Container.open(file, .{});
    try std.testing.expectEqual(file.len, try texture.encodedSize(.{}));
    const metadata = try ktx2.Metadata.open(container.metadata.data, .{});
    try std.testing.expectEqual(2, metadata.entry_count);
    var iterator = metadata.iterator();
    try std.testing.expectEqualSlices(u8, entries[0].value, iterator.next().?.value);
    try std.testing.expectEqualStrings("é", iterator.next().?.key);
    try std.testing.expectEqual(null, iterator.next());
    const allocated = try texture.encodeAlloc(std.testing.allocator, .{});
    defer std.testing.allocator.free(allocated);
    try std.testing.expectEqualSlices(u8, file, allocated);
    const level = container.level(0).?;
    try std.testing.expectEqualSlices(u8, &pixels, level.data);
    try std.testing.expectEqual(2, level.uncompressed_size);
    try std.testing.expectEqual(@as(u8, 0xa5), output[file.len]);
    try std.testing.expectEqual(null, container.level(1));
    try std.testing.expectError(error.DestinationTooSmall, texture.encodeInto(output[0..1], .{}));
}

test "KTX2 BasisLZ exposes encoded images and shared compressed codebooks" {
    const samples = [_]KhronosDataFormatDescriptor.Sample{
        .{ .bit_offset = 0, .bit_length = 64, .channel_type = 0, .lower = 0, .upper = 0xffffffff },
    };
    const descriptor: KhronosDataFormatDescriptor.BasicInput = .{
        .color_model = 163,
        .block_extent = .{ 4, 4, 1, 1 },
        .bytes_plane = .{ 8, 0, 0, 0, 0, 0, 0, 0 },
        .samples = &samples,
    };
    var descriptor_bytes: [44]u8 = undefined;
    // One image record and three opaque one-byte compressed tables. Admission checks their framing
    // and ranges; these deliberately minimal bytes are not a codec conformance input.
    const global_bytes = [_]u8{
        0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xe1, 0x51, 0x7a,
    };
    const levels = [_]ktx2.Level{.{ .data = &.{0x77}, .uncompressed_size = 0 }};
    const input: ktx2.TextureInput = .{
        .header = .{ .vk_format = 0, .width = 4, .height = 4, .supercompression = .basis_lz },
        .descriptor = try descriptor.encodeInto(&descriptor_bytes),
        .levels = &levels,
        .supercompression_data = &global_bytes,
    };
    var output: [256]u8 = undefined;
    const file = try input.encodeInto(&output, .{});
    const container = try ktx2.Container.open(file, .{});
    const basis = container.basisLz().?;
    const copied = basis;
    const image = copied.image(0, 0, 0, 0).?;
    try std.testing.expectEqualSlices(u8, &.{0x77}, image.color);
    try std.testing.expectEqual(0, image.alpha.len);
    try std.testing.expectEqual(0, image.flags);
    try std.testing.expectEqual(null, copied.image(1, 0, 0, 0));
    const tables = copied.codebooks();
    try std.testing.expectEqual(1, tables.endpoint_count);
    try std.testing.expectEqual(1, tables.selector_count);
    try std.testing.expectEqualSlices(u8, &.{0xe1}, tables.endpoints);
    try std.testing.expectEqualSlices(u8, &.{0x51}, tables.selectors);
    try std.testing.expectEqualSlices(u8, &.{0x7a}, tables.tables);
}

test "DFONT selected bytes remain resource-relative for the SFNT reader" {
    var bytes: [102]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 16, .big);
    std.mem.writeInt(u32, bytes[4..8], 52, .big);
    std.mem.writeInt(u32, bytes[8..12], 36, .big);
    std.mem.writeInt(u32, bytes[12..16], 50, .big);
    std.mem.writeInt(u32, bytes[16..20], 32, .big);
    std.mem.writeInt(u32, bytes[20..24], 0x00010000, .big);
    std.mem.writeInt(u16, bytes[24..26], 1, .big);
    @memcpy(bytes[32..36], "DATA");
    std.mem.writeInt(u32, bytes[36..40], 0x01020304, .big);
    std.mem.writeInt(u32, bytes[40..44], 28, .big);
    std.mem.writeInt(u32, bytes[44..48], 4, .big);
    @memcpy(bytes[48..52], &[_]u8{ 1, 2, 3, 4 });
    std.mem.writeInt(u16, bytes[76..78], 28, .big);
    std.mem.writeInt(u16, bytes[78..80], 50, .big);
    @memcpy(bytes[82..86], "sfnt");
    std.mem.writeInt(u16, bytes[88..90], 10, .big);
    std.mem.writeInt(u16, bytes[92..94], 0xffff, .big);
    try std.testing.expect(dfont.Container.hasHeader(&bytes));
    const container = try dfont.Container.open(&bytes);
    try std.testing.expectEqual(1, container.faceCount());
    const font = try container.faceBytes(0);
    try std.testing.expectEqual(@intFromPtr(&bytes) + 20, @intFromPtr(font.ptr));
    const directory = try sfnt.Directory.open(font);
    const table = (try directory.find("DATA".*)).?;
    try std.testing.expectEqual(28, table.offset);
    try std.testing.expectEqual(@intFromPtr(&bytes) + 48, @intFromPtr(table.data.ptr));
    // The same offset from the outer file also fits, but selects unrelated bytes.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, bytes[table.offset..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, table.data);
    try std.testing.expect(table.checksumMatches());
    try std.testing.expectError(error.InvalidFace, container.faceBytes(1));
    bytes[94] = 1; // A compressed reference remains countable but cannot be selected.
    const compressed = try dfont.Container.open(&bytes);
    try std.testing.expectEqual(1, compressed.faceCount());
    try std.testing.expectError(error.UnsupportedFormat, compressed.faceBytes(0));
}

test "SFNT shared table borrows and head checksum exceptions work outside the package" {
    var bytes: [60]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, bytes[4..6], 2, .big);
    @memcpy(bytes[12..16], "DATA");
    @memcpy(bytes[28..32], "head");
    std.mem.writeInt(u32, bytes[16..20], 0x0f121518, .big);
    std.mem.writeInt(u32, bytes[32..36], 0x06080a0c, .big);
    for ([_]usize{ 12, 28 }) |record_offset| {
        std.mem.writeInt(u32, bytes[record_offset + 8 ..][0..4], 48, .big);
        std.mem.writeInt(u32, bytes[record_offset + 12 ..][0..4], 12, .big);
    }
    @memcpy(bytes[48..60], &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 });
    const directory = try sfnt.Directory.open(&bytes);
    const ordinary = (try directory.find("DATA".*)).?;
    const head = (try directory.find("head".*)).?;
    try std.testing.expectEqual(.truetype, directory.flavor);
    try std.testing.expect(directory.tags_ordered);
    try std.testing.expectEqual(ordinary.data.ptr, head.data.ptr);
    try std.testing.expectEqual(@intFromPtr(&bytes) + 48, @intFromPtr(head.data.ptr));
    try std.testing.expect(ordinary.checksumMatches() and head.checksumMatches());
    try std.testing.expectEqual(0x0f121518, sfnt.checksum(head.data));
    try std.testing.expectEqual(0x06080a0c, head.computedChecksum());
    try std.testing.expect(directory.table(std.math.maxInt(usize)) == null);
    try std.testing.expect(try directory.find("none".*) == null);
    try std.testing.expectEqual(0xb1b0afba, sfnt.checksum_target);
    try std.testing.expectError(error.InvalidFont, sfnt.Directory.open(bytes[0..59]));
}

test "SFNT collection selection keeps table offsets absolute outside the package" {
    var bytes: [64]u8 = @splat(0);
    @memcpy(bytes[0..4], "ttcf");
    std.mem.writeInt(u32, bytes[4..8], 0x00010000, .big);
    std.mem.writeInt(u32, bytes[8..12], 1, .big);
    std.mem.writeInt(u32, bytes[12..16], 20, .big);
    std.mem.writeInt(u32, bytes[20..24], 0x4f54544f, .big);
    std.mem.writeInt(u16, bytes[24..26], 1, .big);
    @memcpy(bytes[32..36], "CFF ");
    std.mem.writeInt(u32, bytes[40..44], 61, .big);
    std.mem.writeInt(u32, bytes[44..48], 3, .big);
    @memcpy(bytes[61..64], "abc");
    const collection = try sfnt.Collection.open(&bytes);
    const directory = try collection.face(0);
    const by_offset = try collection.faceAtOffset(20);
    const table = (try directory.find("CFF ".*)).?;
    try std.testing.expectEqual(.v1, collection.version);
    try std.testing.expectEqual(.opentype_cff, directory.flavor);
    try std.testing.expectEqual(20, directory.offset);
    try std.testing.expectEqualSlices(u8, "abc", table.data);
    try std.testing.expectEqual(by_offset.table(0).?.data.ptr, table.data.ptr);
    try std.testing.expectError(error.InvalidFace, collection.faceAtOffset(61));
    try std.testing.expectEqual(@intFromPtr(&bytes) + 61, @intFromPtr(table.data.ptr));
    try std.testing.expect(!table.checksumMatches());
    try std.testing.expectEqual(null, collection.signature);
    try std.testing.expectError(error.InvalidFace, collection.face(1));
    try std.testing.expectError(error.UnsupportedFormat, sfnt.Directory.open(&bytes));
}

test "ICC borrowed tag bodies preserve version-specific storage outside the package" {
    var bytes: [156]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], bytes.len, .big);
    bytes[8] = 4;
    @memcpy(bytes[12..24], "mntrRGB XYZ ");
    @memcpy(bytes[36..40], "acsp");
    std.mem.writeInt(u32, bytes[128..132], 1, .big);
    @memcpy(bytes[132..136], "desc");
    std.mem.writeInt(u32, bytes[136..140], 144, .big);
    std.mem.writeInt(u32, bytes[140..144], 11, .big);
    @memcpy(bytes[144..148], "text");
    @memcpy(bytes[152..155], "abc");
    const profile = try icc.Profile.open(&bytes, .{ .tags = 1 });
    const version = profile.version;
    const tag = (try profile.find("desc".*)).?;
    try std.testing.expectEqualStrings("RGB ", &profile.color_space);
    try std.testing.expectEqualStrings("XYZ ", &profile.connection_space);
    try std.testing.expectEqual(0, profile.rendering_intent);
    try std.testing.expectEqualStrings("text\x00\x00\x00\x00abc", tag.data);
    try std.testing.expectEqual(@intFromPtr(&bytes) + 144, @intFromPtr(tag.data.ptr));
    try std.testing.expect(profile.tag(std.math.maxInt(usize)) == null);
    try std.testing.expect(try profile.find("wtpt".*) == null);
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        icc.Profile.open(&bytes, .{ .tags = 0 }),
    );

    // The previous borrows have retired. Version two permits this unpadded final body.
    bytes[8] = 2;
    std.mem.writeInt(u32, bytes[0..4], 155, .big);
    const legacy = try icc.Profile.open(bytes[0..155], .{ .tags = 1 });
    try std.testing.expectEqual(4, version[0]);
    try std.testing.expectEqual(2, legacy.version[0]);
    try std.testing.expectEqual(155, legacy.source.len);
    try std.testing.expectEqual(11, legacy.tag(0).?.data.len);
    try std.testing.expectEqualStrings("abc", legacy.tag(0).?.data[8..]);
}

test "Adler-32 one-shot streaming and byte order" {
    const result = adler32.hash("Wikipedia");
    try std.testing.expectEqual(@as(u32, 0x11e60398), result);
    var state = adler32.Hasher.init();
    state.update("Wiki");
    const snapshot = state.final();
    state.update("pedia");
    try std.testing.expectEqual(result, state.final());
    try std.testing.expectEqual(snapshot, adler32.hash("Wiki"));
    var footer: [4]u8 = undefined;
    std.mem.writeInt(u32, &footer, result, .big);
    try std.testing.expectEqual([4]u8{ 0x11, 0xe6, 0x03, 0x98 }, footer);
}

test "Adler-32 retired inputs independent states and combination" {
    var input = "123456789".*;
    var state = adler32.Hasher.init();
    state.update(&input);
    @memset(&input, 0xff);
    try std.testing.expectEqual(@as(u32, 0x091e01de), state.final());
    var copy = state;
    state = adler32.Hasher.init();
    state.update("");
    try std.testing.expectEqual(@as(u32, 1), state.final());
    copy.update("0");
    try std.testing.expectEqual(std.hash.Adler32.hash("1234567890"), copy.final());

    const chunks = [_][]const u8{ "123", "456", "789" };
    const operator = adler32.CombineOperator.forLength(3);
    var combined: u32 = 1;
    for (chunks) |chunk| combined = operator.apply(combined, adler32.hash(chunk));
    try std.testing.expectEqual(@as(u32, 0x091e01de), combined);
    try std.testing.expectEqual(
        @as(u32, 0x11e60398),
        adler32.combine(adler32.hash("Wiki"), adler32.hash("pedia"), 5),
    );
}

test "IEEE CRC streaming snapshots copies and retired input" {
    try std.testing.expectEqual(@as(u32, 0xcbf43926), Crc32IsoHdlc.hash("123456789"));
    var input = "1234".*;
    var state: Crc32IsoHdlc = Crc32IsoHdlc.init();
    state.update(&input);
    const prefix = state.final();
    var copy = state;
    @memset(&input, 0xff);
    state.update("");
    state.update("56789");
    copy.update("abcd");
    try std.testing.expectEqual(Crc32IsoHdlc.hash("1234"), prefix);
    try std.testing.expectEqual(@as(u32, 0xcbf43926), state.final());
    try std.testing.expectEqual(std.hash.Crc32.hash("1234abcd"), copy.final());
    state = Crc32IsoHdlc.init();
    try std.testing.expectEqual(@as(u32, 0), state.final());
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Crc32IsoHdlc));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Crc32IsoHdlc.CombineOperator));
}

test "PNG type plus data coverage and format byte orders" {
    // A one-pixel, 8-bit RGBA IHDR payload; dimensions and format bytes are constructed here.
    const header = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0 };
    var state: Crc32IsoHdlc = Crc32IsoHdlc.init();
    state.update("IHDR");
    state.update(&header);
    try std.testing.expectEqual(@as(u32, 0x1f15c489), state.final());
    try std.testing.expectEqual(
        state.final(),
        Crc32IsoHdlc.combine(Crc32IsoHdlc.hash("IHDR"), Crc32IsoHdlc.hash(&header), header.len),
    );
    var field: [4]u8 = undefined;
    std.mem.writeInt(u32, &field, state.final(), .big);
    try std.testing.expectEqual([4]u8{ 0x1f, 0x15, 0xc4, 0x89 }, field);
    std.mem.writeInt(u32, &field, Crc32IsoHdlc.hash("123456789"), .little);
    try std.testing.expectEqual([4]u8{ 0x26, 0x39, 0xf4, 0xcb }, field);
    try std.testing.expectEqual(@as(u32, 0xae426082), Crc32IsoHdlc.hash("IEND"));
}

test "IEEE CRC reusable combination operators" {
    const operator = Crc32IsoHdlc.CombineOperator.forLength(3);
    var result: u32 = 0;
    for ([_][]const u8{ "123", "456", "789" }) |chunk| {
        result = operator.apply(result, Crc32IsoHdlc.hash(chunk));
    }
    try std.testing.expectEqual(@as(u32, 0xcbf43926), result);
    try std.testing.expectEqual(
        Crc32IsoHdlc.hash("prefix"),
        Crc32IsoHdlc.combine(Crc32IsoHdlc.hash("prefix"), 0, 0),
    );
    // This length is an algebraic advance; it does not allocate an equally large buffer.
    const wide_length = @as(u64, 1) << 63;
    const wide = Crc32IsoHdlc.CombineOperator.forLength(wide_length);
    try std.testing.expectEqual(Crc32IsoHdlc.combine(1, 2, wide_length), wide.apply(1, 2));
}

test "classic xxHash fixed facts and seeded streaming" {
    try std.testing.expectEqual(@as(u32, 0x32d153ff), Xxh32.hash("abc"));
    try std.testing.expectEqual(@as(u64, 0x44bc2cf5ad770999), Xxh64.hash("abc"));
    try std.testing.expectEqual(@as(u32, 0xaa3da8ff), Xxh32.hashSeeded(1, "abc"));
    try std.testing.expectEqual(@as(u64, 0x13c1d910702770e6), Xxh64.hashSeeded(42, "abc"));
    var state32: Xxh32 = undefined;
    var state64: Xxh64 = undefined;
    state32.reset(0xffffffff);
    state64.reset(0x8000000000000001);
    state32.update("a");
    state64.update("a");
    const prefix32 = state32.final();
    const prefix64 = state64.final();
    var copy32 = state32;
    var copy64 = state64;
    state32.update("bc");
    state64.update("bc");
    copy32.update("d");
    copy64.update("d");
    try std.testing.expectEqual(std.hash.XxHash32.hash(0xffffffff, "a"), prefix32);
    try std.testing.expectEqual(std.hash.XxHash64.hash(0x8000000000000001, "a"), prefix64);
    try std.testing.expectEqual(std.hash.XxHash32.hash(0xffffffff, "abc"), state32.final());
    try std.testing.expectEqual(std.hash.XxHash64.hash(0x8000000000000001, "abc"), state64.final());
    try std.testing.expectEqual(std.hash.XxHash32.hash(0xffffffff, "ad"), copy32.final());
    try std.testing.expectEqual(std.hash.XxHash64.hash(0x8000000000000001, "ad"), copy64.final());
}

test "classic xxHash numeric encoding and zero-seed reset" {
    var canonical32: [4]u8 = undefined;
    var canonical64: [8]u8 = undefined;
    std.mem.writeInt(u32, &canonical32, Xxh32.hash("abc"), .big);
    std.mem.writeInt(u64, &canonical64, Xxh64.hash("abc"), .big);
    try std.testing.expectEqual([4]u8{ 0x32, 0xd1, 0x53, 0xff }, canonical32);
    try std.testing.expectEqual(
        [8]u8{ 0x44, 0xbc, 0x2c, 0xf5, 0xad, 0x77, 0x09, 0x99 },
        canonical64,
    );
    var state32 = Xxh32.init(0);
    var state64 = Xxh64.init(0);
    state32.update("discard");
    state64.update("discard");
    state32 = Xxh32.init(0);
    state64 = Xxh64.init(0);
    state32.update("");
    state64.update("");
    try std.testing.expectEqual(@as(u32, 0x02cc5d05), state32.final());
    try std.testing.expectEqual(@as(u64, 0xef46db3751d8e999), state64.final());
}

test "XXH3 reset modes errors and borrowed-secret streams" {
    const secret: [137]u8 = @splat(0xa5);
    const options: xxhash.Xxh3Options = .{ .mode = .{ .secret = &secret } };
    const invalid_secret: xxhash.Xxh3Options.Error = error.InvalidSecret;
    const short_options: xxhash.Xxh3Options = .{
        .mode = .{ .secret = secret[0 .. xxhash.Xxh3Options.minimum_secret_length - 1] },
    };
    inline for (.{ xxhash.Xxh3_64, xxhash.Xxh3_128 }) |Hasher| {
        // Independent xxHash v0.8.4 values for seed zero, seed one and the secret above.
        const Digest = if (Hasher == xxhash.Xxh3_64) u64 else u128;
        const unseeded: Digest = if (Hasher == xxhash.Xxh3_64)
            0x78af5f94892f3950
        else
            0x6b05ab6733a618578af5f94892f3950;
        const seeded: Digest = if (Hasher == xxhash.Xxh3_64)
            0x6b4467b443c76228
        else
            0x7577b06fae9ee3ed6b4467b443c76228;
        const custom: Digest = if (Hasher == xxhash.Xxh3_64)
            0xfd6e986c28fac4d3
        else
            0x42d23058767a303ffd6e986c28fac4d3;
        var stream: Hasher = undefined;
        @memset(std.mem.asBytes(&stream), 0xa5);
        try stream.resetWithOptions(.{});
        stream.update("abc");
        try std.testing.expectEqual(unseeded, stream.final());
        stream.reset(1);
        stream.update("abc");
        try std.testing.expectEqual(seeded, stream.final());
        try stream.resetWithOptions(options);
        stream.update("a");
        const before = std.mem.asBytes(&stream).*;
        try std.testing.expectError(invalid_secret, stream.resetWithOptions(short_options));
        try std.testing.expectEqualSlices(u8, &before, std.mem.asBytes(&stream));
        const overlap: Hasher.ResetError = error.OverlappingStorage;
        try std.testing.expectError(
            overlap,
            stream.resetWithOptions(.{ .mode = .{ .secret = std.mem.asBytes(&stream) } }),
        );
        try std.testing.expectEqualSlices(u8, &before, std.mem.asBytes(&stream));
        stream.update("bc");
        try std.testing.expectEqual(custom, stream.final());
        try std.testing.expectEqual(custom, try Hasher.hashWithOptions(options, "abc"));
        try std.testing.expectError(invalid_secret, Hasher.hashWithOptions(short_options, "abc"));
    }
}

test "WAVE owned and caller samples retain rate and independent storage" {
    var bytes: [48]u8 = undefined;
    const encoded = try wav.encodePcm16Into(
        .{ .sample_rate = 8000, .channels = .mono, .samples = &.{ -1, 0.5 } },
        &bytes,
    );
    try std.testing.expectEqual(
        48,
        try wav.encodePcm16Requirements(.{
            .sample_rate = 8000,
            .channels = .mono,
            .samples = &.{ -1, 0.5 },
        }),
    );
    const required = try wav.decodeRequirements(encoded, &.{});
    try std.testing.expectEqual(2, required.frames);
    var samples: [3]f32 = @splat(42);
    const view = try wav.decodeInto(encoded, &samples, &.{});
    try std.testing.expectEqual(8000, view.sample_rate);
    try std.testing.expectEqual(wav.Channels.mono, view.channels);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, view.samples);
    try std.testing.expectEqual(42, samples[2]);
    var owned = try wav.decodeAlloc(std.testing.allocator, encoded);
    defer owned.deinit(std.testing.allocator);
    @memset(&bytes, 0xa5);
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, owned.view().samples);
}

test "WAVE chunk inspection and inline std.Io conversion use the public namespace" {
    var bytes: [56]u8 = undefined;
    const encoded = try wav.encodePcm16Into(
        .{ .sample_rate = 48000, .channels = .stereo, .samples = &.{ -1, 1, -0.5, 0.5, 0, 0.25 } },
        &bytes,
    );
    const container = try wav.Container.parse(encoded);
    var chunks = try container.iterator(&.{});
    const format_chunk = (try chunks.next()).?;
    try std.testing.expectEqualStrings("fmt ", format_chunk.id);
    const parsed: wav.Format.Error!wav.Format = wav.Format.parse(format_chunk.data);
    const format = try parsed;
    const geometry: wav.Format.BlockLayout = format.blockLayout();
    try std.testing.expectEqual(wav.Channels.stereo, format.channels());
    try std.testing.expectEqual(4, geometry.block_bytes);
    try std.testing.expectEqual(1, geometry.frames_per_block);
    const data = (try chunks.next()).?;
    try std.testing.expectEqual(3, try format.frameCount(data.data.len));
    try std.testing.expectEqual(null, try chunks.next());
    chunks.restart();
    try std.testing.expectEqualStrings("fmt ", (try chunks.next()).?.id);
    var samples: [6]f32 = undefined;
    var workers: [2]wav.DecodeWorker = undefined;
    const view = try wav.decodeParallelInto(
        std.Io.failing,
        encoded,
        &samples,
        &.{},
        &workers,
        .{ .minimum_bytes = 0, .minimum_job_bytes = 1 },
    );
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, 32767.0 / 32768.0, -0.5, 0.5, 0, 0.25 },
        view.samples,
    );
    for (workers) |worker|
        try std.testing.expectEqual(0, worker.source.len);
}

test "RIFF borrowed chunks and externally resolved geometry" {
    const bytes = &[_]u8{
        'R',  'I',  'F',  'F', 0x0e, 0x00, 0x00, 0x00, 'T', 'E', 'S', 'T', 'd', 'a', 't', 'a', 0x01,
        0x00, 0x00, 0x00, 'x', 0xa5, 't',  'a',  'i',  'l',
    };
    const form = try riff.parse(bytes);
    try std.testing.expectEqualStrings("TEST", &form.form_type);
    try std.testing.expectEqual(22, form.source.len);
    var chunks = form.iterator();
    const chunk = (try chunks.next()).?;
    try std.testing.expectEqualStrings("data", chunk.id);
    try std.testing.expectEqualStrings("x", chunk.data);
    try std.testing.expectEqual(0xa5, chunk.padding.?);
    try std.testing.expectEqual(null, try chunks.next());
    var resolved: riff.ChunkIterator = .{
        .source = &[_]u8{ 'd', 'a', 't', 'a', 0xff, 0xff, 0xff, 0xff, 'x', 0x00 },
    };
    try std.testing.expectError(error.InvalidRiff, resolved.nextResolved(3));
    try std.testing.expectEqual(0, resolved.offset);
    try std.testing.expectEqualStrings("x", (try resolved.nextResolved(1)).?.data);
}

test "RIFF writer literal bytes and lazy nested lists" {
    var bytes: [22]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try riff.writeHeader("DEMO".*, try riff.chunkSize(1), &writer, .{});
    try riff.writeChunk("note".*, "x", &writer, .{});
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            'R',  'I',  'F',  'F',  0x0e, 0x00, 0x00, 0x00, 'D', 'E', 'M', 'O', 'n', 'o', 't', 'e',
            0x01, 0x00, 0x00, 0x00, 'x',  0x00,
        },
        &bytes,
    );
    var outer: riff.ChunkIterator = .{
        .source = &[_]u8{
            'L', 'I', 'S', 'T', 0x05, 0x00, 0x00, 0x00, 'I', 'N', 'F', 'O', 'x', 0x00,
        },
    };
    const list = try (try outer.next()).?.list();
    try std.testing.expectEqualStrings("INFO", &list.list_type);
    var children = list.iterator();
    try std.testing.expectError(error.InvalidRiff, children.next());
}

test "PCM packed precision and finite float words from outside the module" {
    const bytes = [_]u8{ 0, 0, 128, 255, 255, 255, 0, 0, 0, 255, 255, 127 };
    var destination: [6]f32 = @splat(123);
    const result = try lpcm.decodeInto(&bytes, &destination, .{ .encoding = .signed24 });
    try std.testing.expectEqualSlices(
        f32,
        &.{ -1, -1.0 / 8388608.0, 0, 8388607.0 / 8388608.0 },
        result,
    );
    try std.testing.expectEqualSlices(f32, &.{ 123, 123 }, destination[4..]);
    try std.testing.expectEqual(3, lpcm.Format.Encoding.signed24.byteCount());
    const format: lpcm.Format = .{ .encoding = .signed24 };
    const bit_count: lpcm.Format.Error!u16 = format.validBitCount();
    const count: lpcm.Format.CountError!usize = format.sampleCount(5);
    try std.testing.expectEqual(24, try bit_count);
    try std.testing.expectError(error.InvalidData, count);
    const float_bytes = [_]u8{ 0, 0, 0, 128, 0, 0, 0, 64 };
    const floats = try lpcm.decodeInto(&float_bytes, &destination, .{ .encoding = .float32 });
    try std.testing.expectEqual(0x80000000, @as(u32, @bitCast(floats[0])));
    try std.testing.expectEqual(2, floats[1]);
}

test "PCM16 caller storage and Writer validate before output" {
    const samples = [_]f32{ -1, -0.5, 0, 0.5, 1 };
    var bytes: [12]u8 = @splat(0xa7);
    const encoded = try lpcm.encodeInto(&samples, &bytes, .{ .encoding = .signed16 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 0, 192, 0, 0, 0, 64, 255, 127 }, encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa7, 0xa7 }, bytes[10..]);
    var writer_bytes: [10]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&writer_bytes);
    try lpcm.writeAll(&samples, &writer, .{ .encoding = .signed16 });
    try std.testing.expectEqualSlices(u8, encoded, writer.buffered());
    try std.testing.expectError(
        error.InvalidSamples,
        lpcm.validate(&.{1.5}, .{ .encoding = .signed16 }),
    );
    const before = bytes;
    try std.testing.expectError(
        error.InvalidSamples,
        lpcm.encodeInto(&.{std.math.nan(f32)}, &bytes, .{ .encoding = .signed16 }),
    );
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "PCM unsigned24 conversion preserves exact sample values" {
    const pcm_format: lpcm.Format = .{ .encoding = .unsigned24, .valid_bits = 20, .endian = .big };
    const source = [_]u8{ 0, 0, 15, 0x80, 0, 15, 0xff, 0xff, 0xff };
    var values: [3]i32 = undefined;
    const result = try lpcm.int32.decodeInto(&source, &values, pcm_format);
    try std.testing.expectEqualSlices(i32, &.{ std.math.minInt(i32), 0, 0x7ffff000 }, result);
    var canonical: [9]u8 = undefined;
    const bytes = try lpcm.int32.encodeInto(result, &canonical, pcm_format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0x80, 0, 0, 0xff, 0xff, 0xf0 }, bytes);
    var wide: [3]f64 = undefined;
    _ = try lpcm.float64.decodeInto(bytes, &wide, pcm_format);
    try std.testing.expectEqual(-1, wide[0]);
    try std.testing.expectEqual(0, wide[1]);
    try std.testing.expectEqual(524287.0 / 524288.0, wide[2]);
}

test "G.711 scalar facts normalized output and PCM16 composition" {
    try std.testing.expectEqual(-8, g711.decodeAlaw(0x55));
    try std.testing.expectEqual(8, g711.decodeAlaw(0xd5));
    try std.testing.expectEqual(0, g711.decodeMulaw(0x7f));
    try std.testing.expectEqual(0, g711.decodeMulaw(0xff));
    const source = [_]u8{ 0, 128, 127, 255 };
    var output: [6]f32 = @splat(42);
    const samples = try g711.decodeInto(&source, &output, .mulaw);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -32124.0 / 32768.0, 32124.0 / 32768.0, 0, 0 },
        samples,
    );
    try std.testing.expectEqualSlices(f32, &.{ 42, 42 }, output[4..]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x84, 0x82, 0x7c, 0x7d, 0, 0, 0, 0 },
        try lpcm.encodeInto(samples, &bytes, .{ .encoding = .signed16 }),
    );
}

test "G.711 refusal ordering preserves caller storage" {
    var shared: [4]f32 = @splat(0.25);
    const before = shared;
    const bytes = std.mem.sliceAsBytes(&shared);
    try std.testing.expectError(
        error.DestinationTooSmall,
        g711.decodeInto(bytes[0..4], shared[0..3], .alaw),
    );
    try std.testing.expectError(
        error.OverlappingStorage,
        g711.decodeInto(bytes[0..4], &shared, .alaw),
    );
    try std.testing.expectEqualSlices(f32, &before, &shared);
}

test "G.711 PCM16 encoding and direct law conversion" {
    const source = [_]i16{ -32768, -1, 0, 32767 };
    var bytes: [6]u8 = @splat(0xa7);
    const encoded = try g711.encodeI16Into(&source, &bytes, .mulaw);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x7f, 0xff, 0x80 }, encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xa7, 0xa7 }, bytes[4..]);
    var samples: [4]i16 = undefined;
    _ = try g711.decodeI16Into(encoded, &samples, .mulaw);
    try std.testing.expectEqualSlices(i16, &.{ -32124, 0, 0, 32124 }, &samples);
    var converted: [2]u8 = undefined;
    _ = try g711.transcodeInto(&.{ 0xaf, 0x2f }, &converted, .mulaw_to_alaw);
    try std.testing.expectEqualSlices(u8, &.{ 0x85, 0x05 }, &converted);
    var overlapping = [_]u8{ 0xaf, 0x2f, 0x42 };
    try std.testing.expectError(
        error.OverlappingStorage,
        g711.transcodeInto(overlapping[0..2], overlapping[1..3], .mulaw_to_alaw),
    );
    try std.testing.expectEqualSlices(u8, &.{ 0xaf, 0x2f, 0x42 }, &overlapping);
}

test "ADPCM Microsoft literal samples from caller-owned coefficients" {
    const coefficients = [_]u8{ 0, 1, 0, 0 };
    const source = [_]u8{ 0, 16, 0, 100, 0, 0x9c, 0xff, 0x12 };
    const format: adpcm.Format = .{
        .encoding = .microsoft_wave,
        .channels = 1,
        .block_bytes = 8,
        .frames_per_block = 4,
        .coefficients = &coefficients,
    };
    const admitted: adpcm.Format.Error!void = format.validate();
    try admitted;
    try std.testing.expectEqual(4, try format.frameCount(source.len));
    var output: [6]f32 = @splat(42);
    const decoded = try adpcm.decodeInto(&source, &output, format);
    try std.testing.expectEqualSlices(
        f32,
        &.{ -100.0 / 32768.0, 100.0 / 32768.0, 116.0 / 32768.0, 148.0 / 32768.0 },
        decoded,
    );
    try std.testing.expectEqualSlices(f32, &.{ 42, 42 }, output[4..]);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x9c, 0xff, 100, 0, 116, 0, 148, 0 },
        try lpcm.encodeInto(decoded, &bytes, .{ .encoding = .signed16 }),
    );
}

test "ADPCM encoder reports padded capacity and trims supplied frames" {
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 1,
        .block_bytes = 8,
        .frames_per_block = 9,
    };
    const input = [_]i16{ 1000, 1100, 1200 };
    const requirements = try adpcm.encodeRequirements(input.len, format, .pad);
    try std.testing.expectEqual(8, requirements.byte_count);
    try std.testing.expectEqual(3, requirements.frame_count);
    try std.testing.expectEqual(9, requirements.encoded_frame_count);
    try std.testing.expectError(
        error.InvalidData,
        adpcm.encodeRequirements(input.len, format, .strict),
    );
    var bytes: [8]u8 = undefined;
    const encoded = try adpcm.encodeI16Into(&input, &bytes, format, .{ .strategy = .preview });
    const counted: adpcm.Format.CountError!usize = format.frameCount(encoded.bytes.len);
    const frames = counted catch |err| switch (err) {
        error.InvalidFormat, error.InvalidData, error.SizeOverflow => return err,
    };
    try std.testing.expectEqual(9, frames);
    var samples: [3]f32 = undefined;
    const prefix = try adpcm.decodePrefixInto(encoded.bytes, &samples, encoded.frame_count, format);
    try std.testing.expectEqual(input.len, prefix.len);
}

test "ADPCM prefix still rejects omitted invalid IMA blocks" {
    const format: adpcm.Format = .{
        .encoding = .ima_wave,
        .channels = 1,
        .block_bytes = 4,
        .frames_per_block = 1,
    };
    const source = [_]u8{ 0, 128, 0, 0, 0, 0, 89, 0 };
    var output: [2]f32 = @splat(42);
    try std.testing.expectError(
        error.DestinationTooSmall,
        adpcm.decodePrefixInto(&source, &.{}, 1, format),
    );
    try std.testing.expectError(
        error.InvalidData,
        adpcm.decodePrefixInto(&source, &output, 1, format),
    );
    try std.testing.expectEqual(-1, output[0]);
    try std.testing.expectEqual(42, output[1]);
    try std.testing.expectError(
        error.InvalidData,
        adpcm.decodePrefixInto(&source, &output, 0, format),
    );
}

test "Exif metadata borrows either TIFF byte order" {
    for ([_][]const u8{
        &.{
            0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0,
            0,
        },
        &.{
            0x4d, 0x4d, 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, 0, 0, 0,
            0,
        },
    }) |bytes| {
        const entry = selected: {
            const metadata = try exif.Metadata.open(bytes, .{});
            try std.testing.expectEqual(
                exif.Metadata.Orientation.right_top,
                (try metadata.orientation()).?,
            );
            try std.testing.expectEqual(2, metadata.record_count);
            const primary = try metadata.primary();
            try std.testing.expectEqualSlices(u8, bytes[10..22], primary.entry_records);
            try std.testing.expectEqual(bytes[10..].ptr, primary.entry_records.ptr);
            try std.testing.expectEqual(null, try metadata.thumbnail());
            break :selected (try primary.find(0x0112)).?;
        };
        try std.testing.expectEqual(6, try entry.unsignedScalar());
        try std.testing.expectEqual(
            @intFromPtr(bytes.ptr) + 18,
            @intFromPtr((try entry.data()).ptr),
        );
    }
}

test "Exif admission and field interpretation have separate boundaries" {
    const short = [_]u8{ 0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0 };
    try std.testing.expectError(
        error.MetadataLimitExceeded,
        exif.Metadata.open(&short, .{ .records = 1 }),
    );
    try std.testing.expectError(error.InvalidExif, exif.Metadata.open(&short, .{}));
    const unknown_type = [_]u8{
        0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 129, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0,
    };
    const metadata = try exif.Metadata.open(&unknown_type, .{ .records = 2 });
    const primary = try metadata.primary();
    const entry = primary.entry(0).?;
    try std.testing.expectEqual(129, entry.field_type);
    try std.testing.expectError(error.UnsupportedExif, entry.data());
    try std.testing.expectEqual(
        1,
        (try metadata.directoryAt(metadata.first_directory_offset)).entry_count,
    );
}

test "Exif thumbnail sampling and its record allowance work outside the package" {
    const Raster = exif.ThumbnailRaster;
    // Authored primary RGB directory: nine entries, one strip, six sample bytes at offset 128.
    var wire: [134]u8 = @splat(0);
    wire[0..8].* = .{ 0x49, 0x49, 42, 0, 8, 0, 0, 0 };
    std.mem.writeInt(u16, wire[8..10], 9, .little);
    const fields = [_]struct {
        tag: u16,
        kind: u16 = 4,
        count: u32 = 1,
        value: u32,
    }{
        .{ .tag = 0x0100, .value = 2 },
        .{ .tag = 0x0101, .value = 1 },
        .{ .tag = 0x0102, .kind = 3, .count = 3, .value = 122 },
        .{ .tag = 0x0103, .value = 1 },
        .{ .tag = 0x0106, .value = 2 },
        .{ .tag = 0x0111, .value = 128 },
        .{ .tag = 0x0115, .value = 3 },
        .{ .tag = 0x0116, .value = 1 },
        .{ .tag = 0x0117, .value = 6 },
    };
    for (fields, 0..) |field, index| {
        const record = wire[10 + index * 12 ..][0..12];
        std.mem.writeInt(u16, record[0..2], field.tag, .little);
        std.mem.writeInt(u16, record[2..4], field.kind, .little);
        std.mem.writeInt(u32, record[4..8], field.count, .little);
        std.mem.writeInt(u32, record[8..12], field.value, .little);
    }
    wire[122..128].* = .{ 8, 0, 8, 0, 8, 0 };
    wire[128..134].* = .{ 12, 34, 56, 78, 90, 123 };
    const metadata = try exif.Metadata.open(&wire, .{ .entries = 9, .records = 10 });
    const directory = try metadata.primary();
    const options: Raster.OpenOptions = .{ .limits = .{ .records = 11 } };
    const raster = try Raster.open(directory, options);
    try std.testing.expectEqual([3]u8{ 12, 34, 56 }, raster.rgb(0, 0));
    try std.testing.expectEqual([3]u8{ 78, 90, 123 }, raster.rgb(1, 0));
    try std.testing.expectEqual(wire[0..].ptr, raster.source.ptr);
    try std.testing.expectEqual(1, raster.rows_per_strip);
    const refusal: Raster.Error = error.MetadataLimitExceeded;
    try std.testing.expectError(refusal, Raster.open(directory, .{ .limits = .{ .records = 10 } }));
}

test "BLAKE3 complete input retired bytes snapshots and selected output" {
    const state = try std.testing.allocator.create(blake3.Hasher);
    defer std.testing.allocator.destroy(state);
    defer state.clear();
    const digest = try state.hash("abc");
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(
        "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85",
        &hex,
    );
    var input = "abc".*;
    state.reset();
    try state.update(input[0..1]);
    const prefix = state.final();
    try state.update(input[1..]);
    @memset(&input, 0xff);
    try std.testing.expectEqual(digest, state.final());
    try std.testing.expect(!std.mem.eql(u8, &prefix, &digest));
    var extended: [96]u8 = undefined;
    try state.finalizeSeek(0, &extended);
    var selected: [40]u8 = undefined;
    try state.finalizeSeek(31, &selected);
    try std.testing.expectEqualSlices(u8, &digest, extended[0..32]);
    try std.testing.expectEqualSlices(u8, extended[31..71], &selected);
    try state.update("d");
    var expected: blake3.Digest = undefined;
    std.crypto.hash.Blake3.hash("abcd", &expected, .{});
    try std.testing.expectEqual(expected, state.final());
    @memset(&selected, 0xa5);
    try std.testing.expectError(
        error.SizeOverflow,
        state.finalizeSeek(std.math.maxInt(u64), &selected),
    );
    try std.testing.expect(std.mem.allEqual(u8, &selected, 0xa5));
}

test "BLAKE3 keyed and derived modes own retained state" {
    const state = try std.testing.allocator.create(blake3.Hasher);
    defer std.testing.allocator.destroy(state);
    defer state.clear();
    const key = "whats the Elvish word for friend".*;
    state.resetKeyed(key);
    try state.update("");
    const keyed_hex = std.fmt.bytesToHex(state.final(), .lower);
    try std.testing.expectEqualStrings(
        "92b2b75604ed3c761f9d6f62392c8a9227ad0ea3f09573e783f1498a4ed60d26",
        &keyed_hex,
    );
    try state.resetDerive("BLAKE3 2019-12-27 16:29:52 test vectors context");
    try state.update("");
    const derived_hex = std.fmt.bytesToHex(state.final(), .lower);
    try std.testing.expectEqualStrings(
        "2cc39783c223154fea8dfb7c1b1660f2ac2dcbd1c1de8277b0b0dd39b7e50d7d",
        &derived_hex,
    );
    state.clear();
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(state), 0));
    _ = try state.hash("abc");
}

test "BLAKE3 public parallel API permits inline provider and retires input borrows" {
    const input = try std.testing.allocator.alloc(u8, 262144);
    defer std.testing.allocator.free(input);
    for (input, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const state = try std.testing.allocator.create(blake3.Hasher);
    defer std.testing.allocator.destroy(state);
    defer state.clear();
    const workspaces = try std.testing.allocator.alloc(blake3.ParallelWorkspace, 4);
    defer std.testing.allocator.free(workspaces);
    defer for (workspaces) |*workspace| workspace.clear();
    state.reset();
    try state.updateParallel(std.Io.failing, input, workspaces, .{});
    var expected: blake3.Digest = undefined;
    std.crypto.hash.Blake3.hash(input, &expected, .{});
    try std.testing.expectEqual(expected, state.final());
    for (workspaces) |workspace|
        try std.testing.expectEqual(0, workspace.input.len);
}

test "LZ4 literal wire fixed counts exact extent and spare capacity" {
    var encoded = [_]u8{ 0x50, 'h', 'e', 'l', 'l', 'o' };
    var output: [8]u8 = @splat(0xa5);
    const bounded = try lz4.block.decode.into(&encoded, &output, .{ .output_size = .bounded });
    try std.testing.expectEqual(6, bounded.consumed);
    try std.testing.expectEqual(5, bounded.produced);
    try std.testing.expectEqualStrings("hello", output[0..5]);
    try std.testing.expect(std.mem.allEqual(u8, output[5..], 0xa5));
    try std.testing.expectError(
        error.OutputSizeMismatch,
        lz4.block.decode.into(&encoded, &output, .{}),
    );
    const exact = try lz4.block.decode.into(&encoded, output[0..5], .{});
    @memset(&encoded, 0xff);
    try std.testing.expectEqual(5, exact.produced);
    try std.testing.expectEqualStrings("hello", output[0..5]);
}

test "LZ4 dictionary blocks greedy HC and finite work refusal" {
    const allocator = std.testing.allocator;
    const dictionary = "dictionary words dictionary words";
    const source = "dictionary words dictionary words plus a final literal tail";
    const workspace = try lz4.block.encode.Workspace.create(allocator);
    defer workspace.destroy(allocator);
    const hc = try lz4.block.encode.hc.Workspace.create(allocator);
    defer hc.destroy(allocator);
    defer hc.clear();
    const storage = try allocator.alloc(u8, try lz4.block.encode.bound(source.len));
    defer allocator.free(storage);
    var output: [source.len]u8 = undefined;
    const fast_block = try lz4.block.encode.into(
        source,
        storage,
        workspace,
        .{ .dictionary = dictionary },
    );
    const history: lz4.block.decode.History = .{
        .older = dictionary[0..10],
        .newer = dictionary[10..],
    };
    _ = try lz4.block.decode.into(fast_block, &output, .{ .history = history });
    try std.testing.expectEqualStrings(source, &output);
    const hc_block = try lz4.block.encode.hc.into(
        source,
        storage,
        hc,
        .{ .dictionary = dictionary },
    );
    _ = try lz4.block.decode.into(hc_block, &output, .{ .history = history });
    try std.testing.expectEqualStrings(source, &output);
    try std.testing.expect(hc.stats.work_units > 0);
    try std.testing.expectError(
        error.LimitExceeded,
        lz4.block.encode.hc.into(
            source,
            storage,
            hc,
            .{ .policy = .{ .limits = .{ .work_units = 0 } } },
        ),
    );
    _ = try lz4.block.encode.hc.into(source, storage, hc, .{});
}

test "LZ4 raw decoder retires one-byte fragments and requires reset after failure" {
    const wire = [_]u8{ 0x50, 'h', 'e', 'l', 'l', 'o' };
    const allocator = std.testing.allocator;
    const history = try allocator.create([65536]u8);
    defer allocator.destroy(history);
    var decoder: lz4.block.decode.StreamDecoder = undefined;
    try decoder.reset(history, .{});
    var read: usize = 0;
    var written: usize = 0;
    var restored: [5]u8 = undefined;
    while (true) {
        var input = [_]u8{if (read < wire.len) wire[read] else 0};
        const available: usize = @intFromBool(read < wire.len);
        var output: [1]u8 = undefined;
        const progress = try decoder.step(
            .{ .bytes = input[0..available], .final = read + available == wire.len },
            &output,
        );
        read += progress.consumed;
        @memcpy(restored[written..][0..progress.produced], output[0..progress.produced]);
        written += progress.produced;
        @memset(&input, 0xff);
        @memset(&output, 0xff);
        if (progress.status == .complete) break;
        try std.testing.expect(progress.consumed != 0 or progress.produced != 0);
    }
    try std.testing.expectEqual(wire.len, read);
    try std.testing.expectEqualStrings("hello", &restored);
    const complete = try decoder.step(.{ .bytes = &.{}, .final = true }, &.{});
    try std.testing.expectEqual(lz4.block.decode.StreamDecoder.Status.complete, complete.status);
    try std.testing.expectEqual(0, complete.produced);
    try decoder.reset(history, .{});
    try std.testing.expectError(
        error.Truncated,
        decoder.step(.{ .bytes = &.{}, .final = true }, &.{}),
    );
    try std.testing.expectError(
        error.NeedReset,
        decoder.step(.{ .bytes = &.{}, .final = true }, &.{}),
    );
}

test "LZ4 standard frames checksums concatenation and skippable boundaries" {
    const allocator = std.testing.allocator;
    const source = "a repeated phrase: a repeated phrase: a repeated phrase";
    const options: lz4.frame.encode.Options = .{
        .block_checksum = true,
        .content_size = source.len,
        .independent = false,
    };
    const workspace = try lz4.frame.encode.Workspace.create(allocator, .k64);
    defer workspace.destroy(allocator);
    const storage = try allocator.alloc(u8, try lz4.frame.encode.bound(source.len, options));
    defer allocator.free(storage);
    const frame = try lz4.frame.encode.into(source, storage, .{ .workspace = workspace }, options);
    try std.testing.expectEqualSlices(u8, &.{ 4, 0x22, 0x4d, 0x18 }, frame[0..4]);
    var skip_storage: [12]u8 = undefined;
    const skip = try lz4.frame.encode.skippable.into("note", &skip_storage, 15);
    const sequence = try allocator.alloc(u8, skip.len + frame.len * 2);
    defer allocator.free(sequence);
    @memcpy(sequence[0..skip.len], skip);
    @memcpy(sequence[skip.len..][0..frame.len], frame);
    @memcpy(sequence[skip.len + frame.len ..], frame);
    const first = try lz4.frame.decode.into(sequence, &.{}, .{});
    try std.testing.expectEqual(skip.len, first.consumed);
    try std.testing.expectEqual(0, first.produced);
    var output: [source.len * 2 + 7]u8 = @splat(0xa5);
    const complete = try lz4.frame.decode.into(
        sequence,
        &output,
        .{ .frames = .concatenate, .trailing_data = .reject },
    );
    try std.testing.expectEqual(sequence.len, complete.consumed);
    try std.testing.expectEqual(3, complete.frames);
    try std.testing.expectEqual(1, complete.skippable_frames);
    try std.testing.expectEqualStrings(source, output[0..source.len]);
    try std.testing.expectEqualStrings(source, output[source.len..][0..source.len]);
    try std.testing.expect(std.mem.allEqual(u8, output[complete.produced..], 0xa5));
    frame[frame.len - 1] ^= 1;
    try std.testing.expectError(error.ChecksumMismatch, lz4.frame.decode.into(frame, &output, .{}));
}

test "BVH owned frames and public rigid transforms compose outside the package" {
    var source =
        ("HIERARCHY ROOT hips { OFFSET 1 2 3 CHANNELS 4 Xposition Yposition Zposition " ++
            "Zrotation JOINT tip { OFFSET 0 2 0 CHANNELS 0 End Site { OFFSET 0 1 0 } } }\n" ++
            "MOTION Frames: 1 Frame Time: 0.125\n4 5 6 90\n").*;
    var motion = try bvh.Motion.parseAlloc(std.testing.allocator, &source, null, .{});
    defer motion.deinit(std.testing.allocator);
    @memset(&source, 0xff);
    try std.testing.expectEqualStrings("hips", motion.skeleton.joints[0].name.?);
    try std.testing.expectEqual(3, motion.skeleton.joints.len);
    try std.testing.expectEqual(4, motion.skeleton.channel_count);
    try std.testing.expectEqual(0.125, motion.frame_time);
    try std.testing.expect(motion.frame(1) == null);
    const frame = motion.frame(0).?;
    try std.testing.expectEqualSlices(f64, &.{ 4, 5, 6, 90 }, frame.jointValues(0).?);
    try std.testing.expectEqual(0, frame.jointValues(1).?.len);

    var storage: [4]RigidTransform = @splat(.identity);
    const global = try bvh.globalPoseInto(frame, &storage, .{});
    for (global, [_][3]f64{ .{ 5, 7, 9 }, .{ 3, 7, 9 }, .{ 2, 7, 9 } }) |actual, expected| {
        for (actual.translation, expected) |value, reference|
            try std.testing.expectApproxEqAbs(reference, value, 1e-14);
        try std.testing.expect(actual.isFinite());
    }
    try std.testing.expectEqualDeep(RigidTransform.identity, storage[3]);
    const point = global[0].transformPoint(.{ 1, 0, 0 });
    for (point, [_]f64{ 5, 8, 9 }) |actual, expected|
        try std.testing.expectApproxEqAbs(expected, actual, 1e-14);
    const replaced = try bvh.localPoseInto(
        frame,
        &storage,
        .{ .position_policy = .replace_offset, .length_scale = 0.01 },
    );
    for (replaced[0].translation, [_]f64{ 0.04, 0.05, 0.06 }) |actual, expected|
        try std.testing.expectApproxEqAbs(expected, actual, 1e-16);
    try std.testing.expectEqualDeep(RigidTransform.identity, storage[3]);
}

test "Acclaim paired clips reuse one skeleton and prepared public transforms" {
    var source =
        (":version 1.10\n:units\n angle deg\n:root\n order TX TY TZ RX RY RZ\n axis XYZ\n" ++
            " position 0 0 0\n orientation 0 0 0\n:bonedata\nbegin\n id 9\n name arm\n" ++
            " direction 1 0 0\n length 2\n axis 0 0 0 XYZ\n dof rz\nend\n:hierarchy\nbegin\n" ++
            " root arm\nend\n").*;
    var skeleton = try acclaim.Skeleton.parseAlloc(std.testing.allocator, &source, null, .{});
    defer skeleton.deinit(std.testing.allocator);
    @memset(&source, 0xff);
    try std.testing.expectEqual(1, skeleton.view().findBone("arm").?);
    try std.testing.expectEqual(9, skeleton.bones[1].id);
    var degrees = ":DEGREES\n3\nroot 1 2 3 0 0 0\narm 90\n".*;
    var first = try acclaim.Motion.parseAlloc(
        std.testing.allocator,
        &degrees,
        skeleton.view(),
        null,
        .{},
    );
    defer first.deinit(std.testing.allocator);
    @memset(&degrees, 0xff);
    var radians = ":RADIANS\n9\nroot 4 5 6 0 0 0\narm 1.5707963267948966\n".*;
    var second = try acclaim.Motion.parseAlloc(
        std.testing.allocator,
        &radians,
        skeleton.view(),
        null,
        .{},
    );
    defer second.deinit(std.testing.allocator);
    @memset(&radians, 0xff);
    var evaluator = try acclaim.PoseEvaluator.initAlloc(
        std.testing.allocator,
        skeleton.view(),
        .{},
    );
    defer evaluator.deinit(std.testing.allocator);
    try std.testing.expectEqual(3, first.frame(0).?.number);
    try std.testing.expectEqual(9, second.frame(0).?.number);
    try std.testing.expectEqual(acclaim.AngleUnit.degrees, first.angle_unit);
    try std.testing.expectEqual(acclaim.AngleUnit.radians, second.angle_unit);
    try std.testing.expect(first.frame(1) == null and second.frame(1) == null);

    var storage: [3]RigidTransform = @splat(.identity);
    const frames = [_]acclaim.Motion.Frame{ first.frame(0).?, second.frame(0).? };
    for (frames, [_][3]f64{ .{ 1, 4, 3 }, .{ 4, 7, 6 } }) |frame, expected| {
        const global = try evaluator.globalPoseInto(frame, &storage);
        try std.testing.expectEqual(2, global.len);
        const endpoint = global[1].transformPoint(.{ 2, 0, 0 });
        for (endpoint, expected) |actual, reference|
            try std.testing.expectApproxEqAbs(reference, actual, 1e-14);
        try std.testing.expectEqualDeep(RigidTransform.identity, storage[2]);
    }
}

test "named CRC variants survive the public module boundary" {
    try std.testing.expectEqual(@as(u32, 0xe3069283), crc.Crc32Iscsi.hash("123456789"));
    try std.testing.expectEqual(@as(u16, 0xd64e), crc.Crc16Genibus.hash("123456789"));
    try std.testing.expectEqual(@as(u64, 0x995dc9bbdf1939fa), crc.Crc64Xz.hash("123456789"));
    inline for (.{ crc.Crc32Iscsi, crc.Crc16Genibus, crc.Crc64Xz }) |Crc| {
        var state = Crc.init();
        state.update("1234");
        const prefix = state.final();
        state.update("56789");
        try std.testing.expectEqual(Crc.hash("123456789"), state.final());
        try std.testing.expectEqual(state.final(), Crc.combine(prefix, Crc.hash("56789"), 5));
    }
}
