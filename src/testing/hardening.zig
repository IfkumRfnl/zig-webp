//! Step 11a — limits & malicious-input contract matrix.
//!
//! End-to-end proof that every public entry point honors a caller-supplied
//! `ResourceLimits`. Most tests build a valid input in-process via the public
//! encoders (no corpus-file dependency), then tighten exactly one limit knob and
//! assert the exact rejection error. Targeted malformed RIFF inputs cover
//! bitstream-reachable overflow paths that the encoders cannot produce.
//! Building uses default limits; only the decode/parse/encode call under test
//! gets the tight limit.
//!
//! This module is test-only and registered from `root.zig`. It deliberately
//! captures the public hardening contract: a failing test here is a library bug.
//!
//! ── Adversarial-input coverage audit (PLAN.MD step 11) ───────────────────
//! | Adversarial input        | Enforced at                      | Existing test                         | Covered here |
//! |--------------------------|----------------------------------|---------------------------------------|--------------|
//! | Huge canvas (pixels > output_pixels_max) | limits.validateCanvas (CanvasTooLarge) | this module | matrix (CanvasTooLarge) |
//! | Dimension overflow (w*h > u32 max) | VP8X parseExtendedHeader -> limits.pixelCount (DimensionsOverflow) | this module | matrix (DimensionsOverflow) |
//! | Over-count chunks (chunk_count_max) | demux validateChunkCount, demux.zig:99 | demux "enforces configured chunk count limits" (:1151) | matrix (TooManyChunks) |
//! | Oversized/truncated chunk payload | demux readChunkLocation (TruncatedChunkHeader :216, TruncatedChunkPayload :202/:223) | none today — container-level malformation, gap for demux unit tests / 11c fuzz | not in matrix |
//! | Invalid LZ77 distances   | vp8l/image_data.zig:202          | vp8l/image_data.zig:725               | unit (referenced) |
//! | Invalid Huffman trees    | vp8l/huffman buildTable          | vp8l/huffman.zig:542                  | unit (referenced) |
//! | Recursive/duplicate VP8L transforms | vp8l/transform.zig:70, :278 | vp8l/transform.zig:278, inverse_transform.zig:411 | unit (referenced) |
//! | Animation frame counts   | demux:371,:463; encoders         | demux "enforces frame count"          | matrix (FrameCountTooLarge) |
//! | Input too large          | demux.parse:81                   | (this module)                         | matrix (InputTooLarge) |
//!
//! ── Bounded-loop audit (confirmed by reading at planning commit) ─────────
//! Each parsing/decoding loop is bounded by a parsed-and-validated quantity.
//! Re-confirmed during Step 5 of plans/006 at commit `e824d0c`; an unbounded
//! loop is a STOP condition.
//! | Loop                          | Site                    | Bound |
//! |-------------------------------|-------------------------|-------|
//! | demux top-level chunk walk    | demux.zig:97            | file_end + validateChunkCount |
//! | demux animation frame parse   | demux.zig (frame loop)  | file_end + validateFrameCount |
//! | VP8L image-data decode        | vp8l/image_data.zig     | pixel_count |
//! | VP8 macroblock reconstruction | vp8/decoder.zig         | mb_w * mb_h |
//! | alpha plane fill              | alpha.zig               | pixel_count |
//! | YUV->RGB upsample             | color.zig               | width * height |

const std = @import("std");
const assert = std.debug.assert;

const alpha = @import("../alpha.zig");
const animation = @import("../animation.zig");
const animation_decode = @import("../animation_decode.zig");
const animation_encode = @import("../animation_encode.zig");
const animation_optimize = @import("../animation_optimize.zig");
const container = @import("../container.zig");
const decode = @import("../decode.zig");
const demux = @import("../demux.zig");
const encode = @import("../encode.zig");
const features = @import("../features.zig");
const image = @import("../image.zig");
const limits = @import("../limits.zig");
const vp8_decoder = @import("../vp8/decoder.zig");
const vp8_frame_header = @import("../vp8/frame_header.zig");

const testing = std.testing;

/// Canvas used by the still builders: 8x8 = 64 px.
const still_w: u32 = 8;
const still_h: u32 = 8;
const still_px: u64 = still_w * still_h; // 64

fn fillGradient(pixels: []u8, w: u32, h: u32) void {
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const base = (y * w + x) * 4;
            pixels[base + 0] = @intCast((x * 32) & 0xff);
            pixels[base + 1] = @intCast((y * 32) & 0xff);
            pixels[base + 2] = @intCast(((x + y) * 16) & 0xff);
            pixels[base + 3] = 255;
        }
    }
}

fn writeChunk(out: []u8, offset: *usize, comptime tag: []const u8, payload: []const u8) void {
    comptime {
        if (tag.len != container.fourcc_size) @compileError("chunk tag must be four bytes");
    }

    @memcpy(out[offset.*..][0..container.fourcc_size], tag);
    container.writeLittleU32(out[offset.* + container.fourcc_size ..][0..4], @intCast(payload.len));
    offset.* += container.chunk_header_size;
    @memcpy(out[offset.*..][0..payload.len], payload);
    offset.* += payload.len;
    if ((payload.len & 1) != 0) {
        out[offset.*] = 0;
        offset.* += 1;
    }
}

fn buildVP8XDimensionOverflowFile() [container.riff_header_size + container.chunk_header_size + 10]u8 {
    const side: u32 = 65_536;
    var vp8x = @as([10]u8, @splat(0));
    container.writeLittleU24(vp8x[4..7], side - 1);
    container.writeLittleU24(vp8x[7..10], side - 1);

    var bytes: [container.riff_header_size + container.chunk_header_size + vp8x.len]u8 = undefined;
    @memcpy(bytes[0..4], "RIFF");
    container.writeLittleU32(bytes[4..8], @intCast(bytes.len - 8));
    @memcpy(bytes[8..12], "WEBP");
    var offset: usize = container.riff_header_size;
    writeChunk(&bytes, &offset, "VP8X", &vp8x);
    assert(offset == bytes.len);
    return bytes;
}

/// Encodes an 8x8 lossless still through the public encoder with default
/// limits. Caller frees the returned bytes.
fn buildLosslessStill(gpa: std.mem.Allocator) ![]u8 {
    var pixels: [still_w * still_h * 4]u8 = undefined;
    fillGradient(&pixels, still_w, still_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(still_w, still_h),
        .stride = still_w * 4,
        .format = .rgba,
    };
    return encode.encodeStaticLossless(gpa, buffer, .{ .format = .lossless });
}

/// Encodes an 8x8 lossy still through the public encoder with default limits.
fn buildLossyStill(gpa: std.mem.Allocator) ![]u8 {
    var pixels: [still_w * still_h * 4]u8 = undefined;
    fillGradient(&pixels, still_w, still_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(still_w, still_h),
        .stride = still_w * 4,
        .format = .rgba,
    };
    return encode.encodeStaticLossy(gpa, buffer, .{ .format = .lossy, .quality = 75 });
}

const lossy_allocation_w: u32 = 16;
const lossy_allocation_h: u32 = 16;

/// Slightly larger lossy still whose padded VP8 reconstruction buffers exceed
/// the output-only allocation budget while demux bookkeeping remains below it.
fn buildLossyAllocationStill(gpa: std.mem.Allocator) ![]u8 {
    var pixels: [lossy_allocation_w * lossy_allocation_h * 4]u8 = undefined;
    fillGradient(&pixels, lossy_allocation_w, lossy_allocation_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(lossy_allocation_w, lossy_allocation_h),
        .stride = lossy_allocation_w * 4,
        .format = .rgba,
    };
    return encode.encodeStaticLossy(gpa, buffer, .{ .format = .lossy, .quality = 75 });
}

/// Lossy still whose constant transparent alpha plane is encoded as compressed
/// ALPH, exercising VP8L alpha-decode scratch after VP8 reconstruction.
fn buildLossyAlphaAllocationStill(gpa: std.mem.Allocator) ![]u8 {
    var pixels: [lossy_allocation_w * lossy_allocation_h * 4]u8 = undefined;
    fillGradient(&pixels, lossy_allocation_w, lossy_allocation_h);
    var alpha_index: usize = 3;
    while (alpha_index < pixels.len) : (alpha_index += 4) {
        pixels[alpha_index] = 77;
    }

    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(lossy_allocation_w, lossy_allocation_h),
        .stride = lossy_allocation_w * 4,
        .format = .rgba,
    };
    return encode.encodeStaticLossy(gpa, buffer, .{ .format = .lossy, .quality = 75 });
}

fn lossyAlphaDecodeBudgetBeforeAlphaScratch(
    gpa: std.mem.Allocator,
    file: []const u8,
) !u64 {
    var parsed_webp = try demux.parse(gpa, file, .{});
    defer parsed_webp.deinit();

    const image_chunk = parsed_webp.features.image_data orelse return error.TestUnexpectedResult;
    const alpha_chunk = parsed_webp.features.alpha orelse return error.TestUnexpectedResult;
    const alpha_header = try alpha.parseHeader(alpha_chunk.payload(file));
    try testing.expectEqual(alpha.Compression.lossless, alpha_header.compression);

    var parsed_frame: vp8_frame_header.Parsed = undefined;
    try vp8_frame_header.parse(image_chunk.payload(file), &parsed_frame);
    const frame_allocation_bytes = try vp8_decoder.allocationBytesParsed(&parsed_frame, .{
        .apply_loop_filter = true,
    });

    const pixel_count = try parsed_webp.features.canvas.pixelCount();
    const output_bytes = std.math.mul(u64, pixel_count, 4) catch {
        return error.AllocationLimitExceeded;
    };
    const output_and_frame = try addBudgetBytes(output_bytes, frame_allocation_bytes);
    return addBudgetBytes(output_and_frame, pixel_count);
}

fn addBudgetBytes(a: u64, b: u64) !u64 {
    return std.math.add(u64, a, b) catch error.AllocationLimitExceeded;
}

const anim_w: u32 = 8;
const anim_h: u32 = 8;
const anim_px: u64 = anim_w * anim_h; // 64
const anim_frames: u32 = 3;

/// Three full-canvas lossless frames muxed via the public buffer encoder.
fn buildAnimationFile(gpa: std.mem.Allocator) ![]u8 {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_encode.FrameSource{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossless,
    };
    const sources = [_]animation_encode.FrameSource{ frame, frame, frame };
    return animation_encode.encodeAnimationFromBuffers(gpa, &sources, .{
        .canvas = try image.Dimensions.init(anim_w, anim_h),
    });
}

// ── Decode/parse contract matrix (Step 3) ──────────────────────────────────

test "decodeStatic honors input_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.InputTooLarge, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .input_bytes_max = 8 } },
    ));
}

test "decodeStatic honors output_pixels_max for lossless" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.CanvasTooLarge, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "decodeStatic honors allocation_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    // Cap above demux's chunk-list bookkeeping for this still (a handful of
    // 32-byte ChunkLocation entries, well under 1 KiB) but below decodeLossless's
    // cumulative reservation (argb 256 + transform 1284 = 1540 > 1024), so the
    // failure comes from the decode stage's `reserveElements`, not a duplicate of
    // the demux allocation test. If decode stopped enforcing allocation_bytes_max
    // here, decodeStatic would succeed and this assertion would fail.
    try testing.expectError(error.AllocationLimitExceeded, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = 1024 } },
    ));
}

test "decodeStatic honors output_pixels_max for lossy" {
    const file = try buildLossyStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.CanvasTooLarge, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "decodeStatic honors allocation_bytes_max for lossy" {
    const file = try buildLossyAllocationStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.AllocationLimitExceeded, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = 1280 } },
    ));
}

test "decodeStatic honors allocation_bytes_max for lossy compressed alpha" {
    const file = try buildLossyAlphaAllocationStill(testing.allocator);
    defer testing.allocator.free(file);

    const budget = try lossyAlphaDecodeBudgetBeforeAlphaScratch(testing.allocator, file);
    try testing.expectError(error.AllocationLimitExceeded, decode.decodeStatic(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = budget } },
    ));
}

/// Packed 8x8 rgba destination for the `decodeStaticInto` matrix rows.
fn stillDestBuffer(pixels: *[still_w * still_h * 4]u8) !image.Buffer {
    return .{
        .pixels = pixels,
        .dimensions = try image.Dimensions.init(still_w, still_h),
        .stride = still_w * 4,
        .format = .rgba,
    };
}

test "decodeStaticInto honors input_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    var pixels: [still_w * still_h * 4]u8 = undefined;
    try testing.expectError(error.InputTooLarge, decode.decodeStaticInto(
        testing.allocator,
        file,
        try stillDestBuffer(&pixels),
        .{ .limits = .{ .input_bytes_max = 8 } },
    ));
}

test "decodeStaticInto honors output_pixels_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    var pixels: [still_w * still_h * 4]u8 = undefined;
    try testing.expectError(error.CanvasTooLarge, decode.decodeStaticInto(
        testing.allocator,
        file,
        try stillDestBuffer(&pixels),
        .{ .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "decodeStaticInto honors allocation_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    // Same cap rationale as the decodeStatic row above: above demux
    // bookkeeping, below decodeLossless's cumulative scratch reservation. The
    // caller-owned dest is not charged, but the internal packed output is.
    var pixels: [still_w * still_h * 4]u8 = undefined;
    try testing.expectError(error.AllocationLimitExceeded, decode.decodeStaticInto(
        testing.allocator,
        file,
        try stillDestBuffer(&pixels),
        .{ .limits = .{ .allocation_bytes_max = 1024 } },
    ));
}

test "decodeStaticInto fails with an error on truncated input" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    var pixels: [still_w * still_h * 4]u8 = undefined;
    const dest = try stillDestBuffer(&pixels);

    // Every truncation point must produce a clean error, never a panic or a
    // partial write being reported as success.
    var keep: usize = 0;
    while (keep < file.len) : (keep += 1) {
        const result = decode.decodeStaticInto(testing.allocator, file[0..keep], dest, .{});
        try testing.expect(std.meta.isError(result));
    }
}

fn decodeStaticIntoAllocationProbe(
    gpa: std.mem.Allocator,
    encoded: []const u8,
    dest: image.Buffer,
) !void {
    try decode.decodeStaticInto(gpa, encoded, dest, .{});
}

test "decodeStaticInto survives allocation failure at every site" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    // The dest buffer is caller-provided, so only internal scratch
    // allocations are injected.
    var pixels: [still_w * still_h * 4]u8 = undefined;
    try std.testing.checkAllAllocationFailures(
        testing.allocator,
        decodeStaticIntoAllocationProbe,
        .{ file, try stillDestBuffer(&pixels) },
    );
}

test "demux.parse honors input_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.InputTooLarge, demux.parse(
        testing.allocator,
        file,
        .{ .limits = .{ .input_bytes_max = 8 } },
    ));
}

test "demux.parse honors chunk_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.TooManyChunks, demux.parse(
        testing.allocator,
        file,
        .{ .limits = .{ .chunk_count_max = 1 } },
    ));
}

test "demux.parse honors frame_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.FrameCountTooLarge, demux.parse(
        testing.allocator,
        file,
        .{ .limits = .{ .frame_count_max = 1 } },
    ));
}

test "demux.parse honors allocation_bytes_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.AllocationLimitExceeded, demux.parse(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = 16 } },
    ));
}

test "demux.parse rejects VP8X dimension overflow" {
    const file = buildVP8XDimensionOverflowFile();

    try testing.expectError(error.DimensionsOverflow, demux.parse(
        testing.allocator,
        &file,
        .{},
    ));
}

test "demux.parseFeatures honors input_bytes_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.InputTooLarge, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .input_bytes_max = 8 } },
    ));
}

test "demux.parseFeatures honors output_pixels_max" {
    const file = try buildLosslessStill(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.CanvasTooLarge, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "demux.parseFeatures honors animation_canvas_pixels_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.CanvasTooLarge, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .animation_canvas_pixels_max = anim_px - 1 } },
    ));
}

test "demux.parseFeatures honors chunk_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.TooManyChunks, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .chunk_count_max = 1 } },
    ));
}

test "demux.parseFeatures honors frame_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.FrameCountTooLarge, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .frame_count_max = 1 } },
    ));
}

test "demux.parseFeatures honors allocation_bytes_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.AllocationLimitExceeded, demux.parseFeatures(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = 16 } },
    ));
}

test "demux.parseFeatures rejects VP8X dimension overflow" {
    const file = buildVP8XDimensionOverflowFile();

    try testing.expectError(error.DimensionsOverflow, demux.parseFeatures(
        testing.allocator,
        &file,
        .{},
    ));
}

test "decodeAnimationAlloc honors input_bytes_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.InputTooLarge, animation_decode.decodeAnimationAlloc(
        testing.allocator,
        file,
        .{ .limits = .{ .input_bytes_max = 8 } },
    ));
}

test "decodeAnimationAlloc honors animation_canvas_pixels_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.CanvasTooLarge, animation_decode.decodeAnimationAlloc(
        testing.allocator,
        file,
        .{ .limits = .{ .animation_canvas_pixels_max = anim_px - 1 } },
    ));
}

test "decodeAnimationAlloc honors frame_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.FrameCountTooLarge, animation_decode.decodeAnimationAlloc(
        testing.allocator,
        file,
        .{ .limits = .{ .frame_count_max = 1 } },
    ));
}

test "decodeAnimationAlloc honors chunk_count_max" {
    const file = try buildAnimationFile(testing.allocator);
    defer testing.allocator.free(file);

    try testing.expectError(error.TooManyChunks, animation_decode.decodeAnimationAlloc(
        testing.allocator,
        file,
        .{ .limits = .{ .chunk_count_max = 1 } },
    ));
}

test "decodeAnimationAlloc honors allocation_bytes_max (owned-frame budget)" {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_encode.FrameSource{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossy,
    };
    const sources = [_]animation_encode.FrameSource{ frame, frame, frame, frame, frame, frame };
    const file = try animation_encode.encodeAnimationFromBuffers(testing.allocator, &sources, .{
        .canvas = try image.Dimensions.init(anim_w, anim_h),
    });
    defer testing.allocator.free(file);

    // Cap above demux bookkeeping, the canvas buffer check, and one lossy
    // frame's charged decode budget, but below the total owned-frame bytes the
    // API reserves up front (stride*height*frame_count = 256*6 = 1536). The
    // failure is the owned-frame budget check at animation_decode.zig:317.
    try testing.expectError(error.AllocationLimitExceeded, animation_decode.decodeAnimationAlloc(
        testing.allocator,
        file,
        .{ .limits = .{ .allocation_bytes_max = 1400 } },
    ));
}

// ── Encode contract matrix (Step 4) ─────────────────────────────────────────

test "encodeStaticLossless honors output_pixels_max" {
    var pixels: [still_w * still_h * 4]u8 = undefined;
    fillGradient(&pixels, still_w, still_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(still_w, still_h),
        .stride = still_w * 4,
        .format = .rgba,
    };

    try testing.expectError(error.CanvasTooLarge, encode.encodeStaticLossless(
        testing.allocator,
        buffer,
        .{ .format = .lossless, .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "encodeStaticLossy honors output_pixels_max" {
    var pixels: [still_w * still_h * 4]u8 = undefined;
    fillGradient(&pixels, still_w, still_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(still_w, still_h),
        .stride = still_w * 4,
        .format = .rgba,
    };

    try testing.expectError(error.CanvasTooLarge, encode.encodeStaticLossy(
        testing.allocator,
        buffer,
        .{ .format = .lossy, .quality = 75, .limits = .{ .output_pixels_max = still_px - 1 } },
    ));
}

test "encodeAnimationFromBuffers honors animation_canvas_pixels_max" {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_encode.FrameSource{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossless,
    };
    const sources = [_]animation_encode.FrameSource{ frame, frame, frame };

    try testing.expectError(error.CanvasTooLarge, animation_encode.encodeAnimationFromBuffers(
        testing.allocator,
        &sources,
        .{
            .canvas = try image.Dimensions.init(anim_w, anim_h),
            .limits = .{ .animation_canvas_pixels_max = anim_px - 1 },
        },
    ));
}

test "encodeAnimationFromBuffers honors frame_count_max" {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_encode.FrameSource{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossless,
    };
    const sources = [_]animation_encode.FrameSource{ frame, frame, frame };

    try testing.expectError(error.FrameCountTooLarge, animation_encode.encodeAnimationFromBuffers(
        testing.allocator,
        &sources,
        .{
            .canvas = try image.Dimensions.init(anim_w, anim_h),
            .limits = .{ .frame_count_max = 1 },
        },
    ));
}

test "encodeAnimationMinimized honors animation_canvas_pixels_max" {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_optimize.FrameInput{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossless,
    };
    const frames = [_]animation_optimize.FrameInput{ frame, frame, frame };

    try testing.expectError(error.CanvasTooLarge, animation_optimize.encodeAnimationMinimized(
        testing.allocator,
        &frames,
        .{
            .canvas = try image.Dimensions.init(anim_w, anim_h),
            .limits = .{ .animation_canvas_pixels_max = anim_px - 1 },
        },
    ));
}

test "encodeAnimationMinimized honors frame_count_max" {
    var pixels: [anim_w * anim_h * 4]u8 = undefined;
    fillGradient(&pixels, anim_w, anim_h);
    const buffer = image.Buffer{
        .pixels = &pixels,
        .dimensions = try image.Dimensions.init(anim_w, anim_h),
        .stride = anim_w * 4,
        .format = .rgba,
    };
    const frame = animation_optimize.FrameInput{
        .buffer = buffer,
        .duration_ms = 100,
        .format = .lossless,
    };
    const frames = [_]animation_optimize.FrameInput{ frame, frame, frame };

    try testing.expectError(error.FrameCountTooLarge, animation_optimize.encodeAnimationMinimized(
        testing.allocator,
        &frames,
        .{
            .canvas = try image.Dimensions.init(anim_w, anim_h),
            .limits = .{ .frame_count_max = 1 },
        },
    ));
}
