//! Build the Wingman module, executable examples, tests and API reference.
const std = @import("std");

/// Register the module independently of its example and development targets.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wingman = b.addModule(
        "wingman",
        .{ .root_source_file = b.path("src/wingman.zig"), .target = target, .optimize = optimize },
    );

    const tests = b.addTest(.{ .root_module = wingman, .use_llvm = true });
    b.step(
        "test",
        "Run library tests and executable documentation examples",
    ).dependOn(&b.addRunArtifact(tests).step);

    const all_examples = b.step("examples", "Run all library examples");
    const examples = [_]struct {
        step: []const u8,
        source: []const u8,
        executable: []const u8,
        description: []const u8,
    }{
        .{
            .step = "example",
            .source = "examples/adler32.zig",
            .executable = "adler32sum",
            .description = "Compute Adler-32 from complete, streamed and combined text",
        },
        .{
            .step = "crc-example",
            .source = "examples/crc.zig",
            .executable = "crcsum",
            .description = "Compute named CRC checksums and encode IEEE gzip and PNG fields",
        },
        .{
            .step = "xxhash-example",
            .source = "examples/xxhash.zig",
            .executable = "xxhashsum",
            .description = "Compute classic and XXH3 hashes with seeds and a custom secret",
        },
        .{
            .step = "blake3-example",
            .source = "examples/blake3.zig",
            .executable = "blake3sum",
            .description = "Hash complete and streamed text and verify seekable BLAKE3 output",
        },
        .{
            .step = "lz4-example",
            .source = "examples/lz4.zig",
            .executable = "lz4-roundtrip",
            .description = "Encode and recover raw LZ4 blocks and checksummed frames",
        },
        .{
            .step = "deflate-example",
            .source = "examples/deflate.zig",
            .executable = "deflate-roundtrip",
            .description = "Encode and recover a raw DEFLATE stream",
        },
        .{
            .step = "zlib-example",
            .source = "examples/zlib.zig",
            .executable = "zlib-roundtrip",
            .description = "Encode and verify a zlib stream",
        },
        .{
            .step = "zlib-stream-example",
            .source = "examples/zlib_stream.zig",
            .executable = "zlib-stream",
            .description = "Decode fragmented zlib input with a preset dictionary",
        },
        .{
            .step = "gzip-example",
            .source = "examples/gzip.zig",
            .executable = "gzip-roundtrip",
            .description = "Encode and verify a gzip member",
        },
        .{
            .step = "png-example",
            .source = "examples/png.zig",
            .executable = "png-roundtrip",
            .description = "Write and recover a PNG image",
        },
        .{
            .step = "png-animation-example",
            .source = "examples/png_animation.zig",
            .executable = "png-animation",
            .description = "Write, decode and compose two APNG frames",
        },
        .{
            .step = "jpeg-example",
            .source = "examples/jpeg.zig",
            .executable = "jpeg-roundtrip",
            .description = "Write a predictive JPEG and verify its native sample codes",
        },
        .{
            .step = "radiance-example",
            .source = "examples/radiance.zig",
            .executable = "radiance-roundtrip",
            .description = "Write a Radiance HDR picture and verify decoded bin midpoints",
        },
        .{
            .step = "wav-example",
            .source = "examples/wav.zig",
            .executable = "wave-audio",
            .description = "Write, inspect and decode WAVE with owned and caller storage",
        },
        .{
            .step = "riff-example",
            .source = "examples/riff.zig",
            .executable = "riff-inspect",
            .description = "Write and inspect a RIFF container with nested typed chunks",
        },
        .{
            .step = "lpcm-example",
            .source = "examples/lpcm.zig",
            .executable = "lpcm-convert",
            .description = "Encode PCM16 and inspect normalized sample quantization",
        },
        .{
            .step = "g711-example",
            .source = "examples/g711.zig",
            .executable = "g711-decode",
            .description = "Expand A-law and mu-law bytes and write their PCM16 values",
        },
        .{
            .step = "adpcm-example",
            .source = "examples/adpcm.zig",
            .executable = "adpcm-decode",
            .description = "Encode and decode Microsoft and IMA blocks and validate prefixes",
        },
        .{
            .step = "acclaim-example",
            .source = "examples/acclaim.zig",
            .executable = "acclaim-motion",
            .description = "Read paired ASF/AMC motion and evaluate prepared bone poses",
        },
        .{
            .step = "bvh-example",
            .source = "examples/bvh.zig",
            .executable = "bvh-motion",
            .description = "Read owned BVH motion and evaluate local and global joint poses",
        },
        .{
            .step = "ktx2-example",
            .source = "examples/ktx2.zig",
            .executable = "ktx2-inspect",
            .description = "Inspect and write supplied KTX2 texture levels",
        },
        .{
            .step = "dds-example",
            .source = "examples/dds.zig",
            .executable = "dds-roundtrip",
            .description = "Serialize and inspect a DDS texture in memory",
        },
        .{
            .step = "bc-example",
            .source = "examples/bc.zig",
            .executable = "bc-mip",
            .description = "Write BC1 DDS mips and reconstruct a selected mip",
        },
        .{
            .step = "etc-example",
            .source = "examples/etc.zig",
            .executable = "etc-blocks",
            .description = "Encode and decode ETC1 color and EAC component blocks",
        },
        .{
            .step = "dfont-example",
            .source = "examples/dfont.zig",
            .executable = "dfont-inspect",
            .description = "Select borrowed SFNT resources from a Macintosh data-fork container",
        },
        .{
            .step = "sfnt-example",
            .source = "examples/sfnt.zig",
            .executable = "sfnt-inspect",
            .description = "Inspect borrowed font tables, collection members and checksums",
        },
        .{
            .step = "icc-example",
            .source = "examples/icc.zig",
            .executable = "icc-inspect",
            .description = "Inspect borrowed ICC profile headers and shared tag bodies",
        },
        .{
            .step = "exif-example",
            .source = "examples/exif.zig",
            .executable = "exif-inspect",
            .description = "Inspect Exif attributes and sample an uncompressed thumbnail",
        },
    };
    for (examples) |example| {
        const module = b.createModule(.{
            .root_source_file = b.path(example.source),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("wingman", wingman);
        const executable = b.addExecutable(.{
            .name = example.executable,
            .root_module = module,
            .use_llvm = true,
        });
        const run = b.addRunArtifact(executable);
        run.addPassthruArgs();
        b.step(example.step, example.description).dependOn(&run.step);
        all_examples.dependOn(&run.step);
    }

    const reference = b.addObject(.{ .name = "wingman", .root_module = wingman, .use_llvm = true });
    const install_reference = b.addInstallDirectory(.{
        .source_dir = reference.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const reference_html_module = b.createModule(.{
        .root_source_file = b.path("tools/style_api_reference.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const reference_html = b.addExecutable(.{
        .name = "wingman-style-api-reference",
        .root_module = reference_html_module,
        .use_llvm = true,
    });
    const style_reference = b.addRunArtifact(reference_html);
    style_reference.setStdIn(.{ .lazy_path = reference.getEmittedDocs().path(b, "index.html") });
    const install_reference_html = b.addInstallFileWithDir(
        style_reference.captureStdOut(.{}),
        .prefix,
        "docs/index.html",
    );
    // Install the compiler's complete reference first, then replace only its HTML layout.
    install_reference_html.step.dependOn(&install_reference.step);
    b.step("docs", "Generate the browsable API reference").dependOn(&install_reference_html.step);
}
