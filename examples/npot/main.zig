//! pbgl NPOT (non-power-of-two) texture validation test.
//!
//! Draws a power-of-two reference texture next to several NPOT textures that use the exact same
//! pattern, then reads the rendered framebuffer back and checks individual pixels against what GL
//! semantics require. The checks therefore need no screenshot: the results are printed to the
//! debug console (xemu prints it to its own stdout).
//!
//! Screen layout (640x480), all four quads show the same pattern:
//!   top left     : 128x64 POT reference      (this is what the other quads must look like)
//!   top right    : 100x50 NPOT, uv 0..1      (must be the whole image, not a crop)
//!   bottom left  : 100x50 NPOT, uv 0..2      (REPEAT, so a 2x2 tiling)
//!   bottom right : 100x50 NPOT, uv -0.5..1.5 (CLAMP_TO_EDGE, so the border texels smear)
//!   right edge   : 128x50 NPOT drawn with glDrawArrays (informational, this is what raylib uses)
//!
//! The pattern is a red band on the left, a blue band on the right, a green band on top and a
//! yellow band on the bottom, with white in the middle, so a crop, a flip, a zoom or a missing
//! texture coordinate scale all produce clearly wrong probe results.

const std = @import("std");
const nxdk_hal = @import("nxdk_hal");
const pbkit = @import("pbkit");
const nxdk_pbgl_zig = @import("nxdk_pbgl_zig");

const gl = nxdk_pbgl_zig.gl;
const glext = nxdk_pbgl_zig.glext;

/// The C library exports these unconditionally, but the Zig binding hides the extension prototypes
/// behind the GL_GLEXT_PROTOTYPES gate (off by default), so bind them locally.
extern fn glGenerateMipmap(target: gl.GLenum) void;
extern fn glMultiTexCoord4f(
    target: gl.GLenum,
    s: gl.GLfloat,
    t: gl.GLfloat,
    r: gl.GLfloat,
    q: gl.GLfloat,
) void;

const fb_width: u32 = 640;
const fb_height: u32 = 480;

const pot_width: u32 = 128;
const pot_height: u32 = 64;
const npot_width: u32 = 100;
const npot_height: u32 = 50;
const mixed_width: u32 = 128; // one power of two dimension, one not
const mixed_height: u32 = 50;

const max_image_bytes: usize = pot_width * pot_height * 4;

var pot_image: [max_image_bytes]u8 = undefined;
var npot_image: [max_image_bytes]u8 = undefined;
var mixed_image: [max_image_bytes]u8 = undefined;
var expected_image: [max_image_bytes]u8 = undefined;
var expected_rgb: [max_image_bytes]u8 = undefined;
var readback_image: [max_image_bytes]u8 = undefined;

// a small solid rectangle that gets patched into a texture with glTexSubImage2D
const sub_x: u32 = 30;
const sub_y: u32 = 10;
const sub_w: u32 = 20;
const sub_h: u32 = 10;
const sub_color = [4]u8{ 255, 0, 255, 255 };
var sub_image: [sub_w * sub_h * 4]u8 = undefined;

/// Client arrays for the glDrawArrays quads. pbGL hands the pointer straight to the
/// NV2A without copying or flushing it, and the CPU writes its own (cached) memory
/// through the write-back cache, which the GPU cannot snoop. So, like pbGL and
/// pbkit themselves, the arrays must live in GPU-visible memory: pbgl_alloc() hands
/// out write-combined, i.e. GPU-visible, memory (it is what pbGL uses internally).
///
/// Every glDrawArrays draw also needs its *own* buffer: pbGL does not copy the array,
/// and the GPU consumes the command stream asynchronously, so overwriting a buffer
/// while an earlier draw that reads it is still pending makes that draw use the new
/// data instead of what it was drawn with.
const ClientArray = struct {
    verts: [*][2]f32,
    uvs: [*][2]f32,
};

var client_arrays: [2]ClientArray = undefined;

fn allocClientArrays() void {
    const bytes: c_uint = @sizeOf([6][2]f32);
    for (&client_arrays) |*arr| {
        const v = nxdk_pbgl_zig.alloc(bytes) orelse @panic("cannot allocate GPU-visible vertex array");
        const u = nxdk_pbgl_zig.alloc(bytes) orelse @panic("cannot allocate GPU-visible texcoord array");
        arr.* = .{
            .verts = @ptrCast(@alignCast(v)),
            .uvs = @ptrCast(@alignCast(u)),
        };
    }
}

var pot_tex: gl.GLuint = 0;
var npot_tex: gl.GLuint = 0;
var mixed_tex: gl.GLuint = 0;
/// Uploaded as GL_RGB (three bytes per pixel), so it takes tex_store()'s conversion path.
var rgb_tex: gl.GLuint = 0;
var rgb_image: [pot_width * pot_height * 3]u8 = undefined;
/// The RGB image expanded to RGBA with an opaque alpha byte, for GL_RGBA readback checks.
var rgb_expected_rgba: [pot_width * pot_height * 4]u8 = undefined;

var failed_checks: u32 = 0;
var total_checks: u32 = 0;

// ---------------------------------------------------------------------------------------------
// test pattern

const red = [4]u8{ 255, 0, 0, 255 };
const green = [4]u8{ 0, 255, 0, 255 };
const blue = [4]u8{ 0, 0, 255, 255 };
const yellow = [4]u8{ 255, 255, 0, 255 };
const white = [4]u8{ 255, 255, 255, 255 };

fn patternColor(u: f32, v: f32) [4]u8 {
    if (u < 0.15) return red;
    if (u > 0.85) return blue;
    if (v < 0.15) return green;
    if (v > 0.85) return yellow;
    return white;
}

fn generateImage(dst: []u8, w: u32, h: u32) void {
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w));
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h));
            const c = patternColor(u, v);
            const i: usize = (@as(usize, y) * w + x) * 4;
            dst[i + 0] = c[0];
            dst[i + 1] = c[1];
            dst[i + 2] = c[2];
            dst[i + 3] = c[3];
        }
    }
}

/// The same pattern as generateImage(), but with three bytes per pixel (GL_RGB).
fn generateImageRgb(dst: []u8, w: u32, h: u32) void {
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w));
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h));
            const c = patternColor(u, v);
            const i: usize = (@as(usize, y) * w + x) * 3;
            dst[i + 0] = c[0];
            dst[i + 1] = c[1];
            dst[i + 2] = c[2];
        }
    }
}

/// GL wrap semantics, in texel coordinates.
const Wrap = enum { repeat, clamp_to_edge };

fn texelIndex(coord: f32, size: u32, wrap: Wrap) u32 {
    const s: f32 = @floatFromInt(size);
    const t: f32 = switch (wrap) {
        .repeat => coord - @floor(coord / s) * s,
        .clamp_to_edge => @min(@max(coord, 0.0), s - 1.0),
    };
    const i: i64 = @intFromFloat(@floor(t));
    return @intCast(@min(@max(i, 0), @as(i64, @intCast(size)) - 1));
}

// ---------------------------------------------------------------------------------------------
// quads

const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

const TexId = enum { pot, npot, mixed, rgb };

const Quad = struct {
    name: [:0]const u8,
    tex: TexId,
    rect: Rect,
    uv0: [2]f32,
    uv1: [2]f32,
    wrap: Wrap,
    /// index into client_arrays, or null to draw with immediate mode
    arrays: ?u1 = null,
    informational: bool = false,
    probes: []const [2]i32,
};

const quads = [_]Quad{
    .{
        .name = "A POT reference 128x64 uv 0..1",
        .tex = .pot,
        .rect = .{ .x = 20, .y = 20, .w = 256, .h = 128 },
        .uv0 = .{ 0.0, 0.0 },
        .uv1 = .{ 1.0, 1.0 },
        .wrap = .repeat,
        .arrays = 0,
        .probes = &.{
            .{ 30, 30 },  .{ 30, 140 }, .{ 266, 30 }, .{ 266, 140 },
            .{ 148, 30 }, .{ 148, 140 }, .{ 148, 84 },
        },
    },
    .{
        .name = "B NPOT 100x50 uv 0..1",
        .tex = .npot,
        .rect = .{ .x = 300, .y = 20, .w = 250, .h = 125 },
        .uv0 = .{ 0.0, 0.0 },
        .uv1 = .{ 1.0, 1.0 },
        .wrap = .repeat,
        .probes = &.{
            .{ 310, 30 }, .{ 310, 140 }, .{ 540, 30 }, .{ 540, 140 },
            .{ 425, 30 }, .{ 425, 140 }, .{ 425, 83 },
        },
    },
    .{
        .name = "C NPOT 100x50 uv 0..2 REPEAT",
        .tex = .npot,
        .rect = .{ .x = 20, .y = 200, .w = 200, .h = 200 },
        .uv0 = .{ 0.0, 0.0 },
        .uv1 = .{ 2.0, 2.0 },
        .wrap = .repeat,
        .probes = &.{
            .{ 30, 210 },  .{ 130, 210 }, .{ 210, 210 },
            .{ 30, 300 },  .{ 130, 300 }, .{ 210, 300 },
            .{ 30, 390 },  .{ 130, 390 }, .{ 210, 390 },
        },
    },
    .{
        .name = "D NPOT 100x50 uv -0.5..1.5 CLAMP",
        .tex = .npot,
        .rect = .{ .x = 300, .y = 200, .w = 200, .h = 200 },
        .uv0 = .{ -0.5, -0.5 },
        .uv1 = .{ 1.5, 1.5 },
        .wrap = .clamp_to_edge,
        .probes = &.{
            .{ 310, 210 }, .{ 400, 300 }, .{ 490, 390 },
            .{ 310, 390 }, .{ 490, 210 },
        },
    },
    .{
        .name = "E NPOT mixed 128x50 glDrawArrays (info)",
        .tex = .mixed,
        .rect = .{ .x = 540, .y = 220, .w = 80, .h = 50 },
        .uv0 = .{ 0.0, 0.0 },
        .uv1 = .{ 1.0, 1.0 },
        .wrap = .repeat,
        .arrays = 1,
        .informational = true,
        .probes = &.{
            .{ 545, 225 }, .{ 615, 245 },
        },
    },
};

fn textureDims(tex: TexId) [2]u32 {
    return switch (tex) {
        .pot => .{ pot_width, pot_height },
        .npot => .{ npot_width, npot_height },
        .mixed => .{ mixed_width, mixed_height },
        .rgb => .{ pot_width, pot_height },
    };
}

fn textureId(tex: TexId) gl.GLuint {
    return switch (tex) {
        .pot => pot_tex,
        .npot => npot_tex,
        .mixed => mixed_tex,
        .rgb => rgb_tex,
    };
}

/// The color GL semantics require at a framebuffer pixel, computed in texel space.
fn expectedPixel(q: Quad, px: i32, py: i32) [4]u8 {
    const dims = textureDims(q.tex);
    const fx = (@as(f32, @floatFromInt(px)) + 0.5 - @as(f32, @floatFromInt(q.rect.x))) /
        @as(f32, @floatFromInt(q.rect.w));
    const fy = (@as(f32, @floatFromInt(py)) + 0.5 - @as(f32, @floatFromInt(q.rect.y))) /
        @as(f32, @floatFromInt(q.rect.h));
    // v increases downwards on screen (and in the generated image), see drawQuad
    const u = q.uv0[0] + fx * (q.uv1[0] - q.uv0[0]);
    const v = q.uv0[1] + fy * (q.uv1[1] - q.uv0[1]);

    // normalized GL coordinates turn into texel coordinates in the texture matrix
    const ix = texelIndex(u * @as(f32, @floatFromInt(dims[0])), dims[0], q.wrap);
    const iy = texelIndex(v * @as(f32, @floatFromInt(dims[1])), dims[1], q.wrap);
    return patternColor(
        (@as(f32, @floatFromInt(ix)) + 0.5) / @as(f32, @floatFromInt(dims[0])),
        (@as(f32, @floatFromInt(iy)) + 0.5) / @as(f32, @floatFromInt(dims[1])),
    );
}

// ---------------------------------------------------------------------------------------------
// drawing

fn wrapGl(wrap: Wrap) gl.GLint {
    return switch (wrap) {
        .repeat => gl.GL_REPEAT,
        .clamp_to_edge => glext.gl_12.GL_CLAMP_TO_EDGE,
    };
}

fn drawQuadImmediate(rect: Rect, uv0: [2]f32, uv1: [2]f32) void {
    const x0: f32 = @floatFromInt(rect.x);
    const x1: f32 = @floatFromInt(rect.x + rect.w);
    // GL y grows upwards while framebuffer rows grow downwards, so the quad's top edge
    // (the smallest framebuffer row) has the *largest* GL y.
    const y_top: f32 = @floatFromInt(fb_height - @as(u32, @intCast(rect.y)));
    const y_bottom: f32 = @floatFromInt(fb_height - @as(u32, @intCast(rect.y + rect.h)));

    // v increases downwards on screen, so the top of the quad uses v0 (the first image row)
    gl.glBegin(gl.GL_QUADS);
    gl.glTexCoord2f(uv0[0], uv0[1]);
    gl.glVertex2f(x0, y_top);
    gl.glTexCoord2f(uv1[0], uv0[1]);
    gl.glVertex2f(x1, y_top);
    gl.glTexCoord2f(uv1[0], uv1[1]);
    gl.glVertex2f(x1, y_bottom);
    gl.glTexCoord2f(uv0[0], uv1[1]);
    gl.glVertex2f(x0, y_bottom);
    gl.glEnd();
}

fn drawQuadArrays(rect: Rect, uv0: [2]f32, uv1: [2]f32, buf: ClientArray) void {
    const x0: f32 = @floatFromInt(rect.x);
    const x1: f32 = @floatFromInt(rect.x + rect.w);
    // GL y grows upwards while framebuffer rows grow downwards, so the quad's top edge
    // (the smallest framebuffer row) has the *largest* GL y.
    const y_top: f32 = @floatFromInt(fb_height - @as(u32, @intCast(rect.y)));
    const y_bottom: f32 = @floatFromInt(fb_height - @as(u32, @intCast(rect.y + rect.h)));

    const verts: *[6][2]f32 = @ptrCast(buf.verts);
    verts.* = .{
        .{ x0, y_top }, .{ x1, y_top }, .{ x0, y_bottom },
        .{ x1, y_top }, .{ x1, y_bottom }, .{ x0, y_bottom },
    };
    const uvs: *[6][2]f32 = @ptrCast(buf.uvs);
    uvs.* = .{
        .{ uv0[0], uv0[1] }, .{ uv1[0], uv0[1] }, .{ uv0[0], uv1[1] },
        .{ uv1[0], uv0[1] }, .{ uv1[0], uv1[1] }, .{ uv0[0], uv1[1] },
    };

    // the arrays live in write-combined memory, so the stores must be flushed to RAM
    // before the GPU (which cannot snoop the CPU cache) reads them
    asm volatile ("sfence");

    gl.glEnableClientState(gl.GL_VERTEX_ARRAY);
    gl.glEnableClientState(gl.GL_TEXTURE_COORD_ARRAY);
    gl.glVertexPointer(2, gl.GL_FLOAT, 0, @ptrCast(buf.verts));
    gl.glTexCoordPointer(2, gl.GL_FLOAT, 0, @ptrCast(buf.uvs));
    gl.glDrawArrays(gl.GL_TRIANGLES, 0, 6);
    gl.glDisableClientState(gl.GL_VERTEX_ARRAY);
    gl.glDisableClientState(gl.GL_TEXTURE_COORD_ARRAY);
}

fn drawScene() void {
    gl.glClear(gl.GL_COLOR_BUFFER_BIT);

    for (quads) |q| {
        gl.glBindTexture(gl.GL_TEXTURE_2D, textureId(q.tex));
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, wrapGl(q.wrap));
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, wrapGl(q.wrap));

        if (q.arrays) |ai| {
            drawQuadArrays(q.rect, q.uv0, q.uv1, client_arrays[ai]);
        } else {
            drawQuadImmediate(q.rect, q.uv0, q.uv1);
        }
    }
}

// ---------------------------------------------------------------------------------------------
// framebuffer checks

fn readPixel(fb: [*]const u8, pitch: u32, x: u32, y: u32) [4]u8 {
    const off: usize = @as(usize, y) * pitch + @as(usize, x) * 4;
    // the framebuffer is A8R8G8B8, so little endian memory is B,G,R,A
    return .{ fb[off + 2], fb[off + 1], fb[off], 255 };
}

fn verifyQuad(fb: [*]const u8, pitch: u32, q: Quad) u32 {
    var ok: u32 = 0;
    for (q.probes) |p| {
        total_checks += 1;
        const got = readPixel(fb, pitch, @intCast(p[0]), @intCast(p[1]));
        const want = expectedPixel(q, p[0], p[1]);
        if (got[0] == want[0] and got[1] == want[1] and got[2] == want[2]) {
            ok += 1;
        } else {
            failed_checks += 1;
            nxdk_hal.debug.debugPrint(
                "    %s: (%d,%d) expected (%d,%d,%d) got (%d,%d,%d)\n",
                q.name.ptr,
                p[0],
                p[1],
                @as(c_int, want[0]),
                @as(c_int, want[1]),
                @as(c_int, want[2]),
                @as(c_int, got[0]),
                @as(c_int, got[1]),
                @as(c_int, got[2]),
            );
        }
    }
    return ok;
}

fn verifyScene(fb: [*]const u8, pitch: u32) void {
    for (quads) |q| {
        const ok = verifyQuad(fb, pitch, q);
        const label: [*c]const u8 = if (q.informational) "  [info]" else "  ";
        nxdk_hal.debug.debugPrint("%s %s: %d/%d probes ok\n", label, q.name.ptr, ok, @as(c_int, @intCast(q.probes.len)));
    }
}

/// Draws a frame, swaps buffers (which also forces the GPU to go idle) and then checks the pixels
/// of the buffer that was just drawn into.
fn runPass(min_filter: gl.GLint, mag_filter: gl.GLint, npot_min_filter: ?gl.GLint, label: [*c]const u8) void {
    setFilters(min_filter, mag_filter, npot_min_filter);
    nxdk_hal.debug.debugPrint("%s\n", label);

    drawScene();

    // pbgl draws into the current back buffer; the swap below waits for the GPU and then shows it,
    // so the contents are still readable afterwards (the next frame uses another buffer)
    const fb = pbkit.pbkit.pb_back_buffer();
    const pitch = pbkit.pbkit.pb_back_buffer_pitch();
    nxdk_pbgl_zig.swap_buffers();

    verifyScene(@ptrCast(fb), pitch);
}

fn setFilters(min_filter: gl.GLint, mag_filter: gl.GLint, npot_min_filter: ?gl.GLint) void {
    gl.glBindTexture(gl.GL_TEXTURE_2D, pot_tex);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, min_filter);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, mag_filter);

    for ([_]gl.GLuint{ npot_tex, mixed_tex }) |tex| {
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        gl.glTexParameteri(
            gl.GL_TEXTURE_2D,
            gl.GL_TEXTURE_MIN_FILTER,
            npot_min_filter orelse min_filter,
        );
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, mag_filter);
    }
}

// ---------------------------------------------------------------------------------------------
// texture level checks (no rendering involved)

fn uploadTexture(tex: gl.GLuint, data: []const u8, w: u32, h: u32) void {
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glTexImage2D(
        gl.GL_TEXTURE_2D,
        0,
        gl.GL_RGBA,
        @intCast(w),
        @intCast(h),
        0,
        gl.GL_RGBA,
        gl.GL_UNSIGNED_BYTE,
        data.ptr,
    );
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_REPEAT);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_REPEAT);
}

/// Reads a texture level back with glGetTexImage (as GL_RGBA) and compares it against the
/// expected pattern.
fn checkReadback(name: [*c]const u8, tex: gl.GLuint, w: u32, h: u32, expected: []const u8) void {
    checkReadbackFmt(name, tex, w, h, gl.GL_RGBA, expected);
}

/// Like checkReadback, but for an arbitrary byte per channel color format (GL_RGB or GL_RGBA).
fn checkReadbackFmt(name: [*c]const u8, tex: gl.GLuint, w: u32, h: u32, format: gl.GLenum, expected: []const u8) void {
    total_checks += 1;
    const bpp: usize = if (format == gl.GL_RGB) 3 else 4;
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glGetTexImage(gl.GL_TEXTURE_2D, 0, format, gl.GL_UNSIGNED_BYTE, @ptrCast(&readback_image));

    const len: usize = @as(usize, w) * h * bpp;
    const same = std.mem.eql(u8, readback_image[0..len], expected[0..len]);
    if (!same) {
        failed_checks += 1;
        // report the first differing pixel (with its texel coordinates) to make the cause visible
        var i: usize = 0;
        while (i < len) : (i += bpp) {
            if (!std.mem.eql(u8, readback_image[i .. i + bpp], expected[i .. i + bpp])) break;
        }
        const px_usize = i / bpp % @as(usize, w);
        const py_usize = i / bpp / @as(usize, w);
        if (bpp == 4) {
            nxdk_hal.debug.debugPrint("  FAIL %s: first difference at texel (%d,%d): got %d,%d,%d,%d want %d,%d,%d,%d\n", name, @as(c_int, @intCast(px_usize)), @as(c_int, @intCast(py_usize)), readback_image[i], readback_image[i + 1], readback_image[i + 2], readback_image[i + 3], expected[i], expected[i + 1], expected[i + 2], expected[i + 3]);
        } else {
            nxdk_hal.debug.debugPrint("  FAIL %s: first difference at texel (%d,%d): got %d,%d,%d want %d,%d,%d\n", name, @as(c_int, @intCast(px_usize)), @as(c_int, @intCast(py_usize)), readback_image[i], readback_image[i + 1], readback_image[i + 2], expected[i], expected[i + 1], expected[i + 2]);
        }
        return;
    }

    nxdk_hal.debug.debugPrint("  OK   %s: %dx%d readback identical\n", name, @as(c_int, @intCast(w)), @as(c_int, @intCast(h)));
}

/// Uploads a sub-rectangle into `expected` so a sub-image upload can be checked with checkReadback.
fn patchExpectedRect(dst: []u8, stride_w: u32, x: u32, y: u32, w: u32, h: u32, color: [4]u8) void {
    var j: u32 = 0;
    while (j < h) : (j += 1) {
        var i: u32 = 0;
        while (i < w) : (i += 1) {
            const idx: usize = (@as(usize, y + j) * stride_w + (x + i)) * 4;
            dst[idx + 0] = color[0];
            dst[idx + 1] = color[1];
            dst[idx + 2] = color[2];
            dst[idx + 3] = color[3];
        }
    }
}

fn fillSubImage() void {
    var i: usize = 0;
    while (i < sub_image.len) : (i += 4) {
        sub_image[i + 0] = sub_color[0];
        sub_image[i + 1] = sub_color[1];
        sub_image[i + 2] = sub_color[2];
        sub_image[i + 3] = sub_color[3];
    }
}

/// Uploads a small solid rectangle into the middle of a texture with glTexSubImage2D.
fn uploadSubImage(tex: gl.GLuint) void {
    fillSubImage();
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glTexSubImage2D(
        gl.GL_TEXTURE_2D,
        0,
        @intCast(sub_x),
        @intCast(sub_y),
        @intCast(sub_w),
        @intCast(sub_h),
        gl.GL_RGBA,
        gl.GL_UNSIGNED_BYTE,
        @ptrCast(&sub_image),
    );
}

/// Packs the color channels of an RGBA image into the RGB layout glGetTexImage(GL_RGB) returns.
fn rgbaToRgb(dst: []u8, src: []const u8) void {
    var n: usize = 0;
    while (n * 4 + 3 < src.len) : (n += 1) {
        dst[n * 3 + 0] = src[n * 4 + 0];
        dst[n * 3 + 1] = src[n * 4 + 1];
        dst[n * 3 + 2] = src[n * 4 + 2];
    }
}

fn checkTextureRoundTrips() void {
    // NPOT: full upload
    generateImage(npot_image[0..], npot_width, npot_height);
    uploadTexture(npot_tex, npot_image[0..], npot_width, npot_height);
    checkReadback("NPOT 100x50 upload", npot_tex, npot_width, npot_height, npot_image[0..]);

    // NPOT: sub image upload (exercises the non-contiguous copy path)
    uploadSubImage(npot_tex);
    @memcpy(expected_image[0..], npot_image[0..]);
    patchExpectedRect(expected_image[0..], npot_width, sub_x, sub_y, sub_w, sub_h, sub_color);
    checkReadback("NPOT 100x50 subimage", npot_tex, npot_width, npot_height, expected_image[0..]);

    // NPOT with one power of two dimension
    generateImage(mixed_image[0..], mixed_width, mixed_height);
    uploadTexture(mixed_tex, mixed_image[0..], mixed_width, mixed_height);
    checkReadback("NPOT mixed 128x50 upload", mixed_tex, mixed_width, mixed_height, mixed_image[0..]);

    // POT: full upload and sub image upload (regression check for the unchanged swizzled paths)
    generateImage(pot_image[0..], pot_width, pot_height);
    uploadTexture(pot_tex, pot_image[0..], pot_width, pot_height);
    checkReadback("POT 128x64 upload", pot_tex, pot_width, pot_height, pot_image[0..]);

    uploadSubImage(pot_tex);
    @memcpy(expected_image[0..], pot_image[0..]);
    patchExpectedRect(expected_image[0..], pot_width, sub_x, sub_y, sub_w, sub_h, sub_color);
    checkReadback("POT 128x64 subimage", pot_tex, pot_width, pot_height, expected_image[0..]);

    // an RGBA texture read back as GL_RGB must drop the alpha byte: glGetTexImage has to convert
    // between compatible formats, not only accept the texture's own base format
    rgbaToRgb(expected_rgb[0..], expected_image[0..]);
    checkReadbackFmt("POT 128x64 subimage as RGB", pot_tex, pot_width, pot_height, gl.GL_RGB, expected_rgb[0 .. pot_width * pot_height * 3]);
}

// ---------------------------------------------------------------------------------------------
// GL_RGB upload check

/// GL_RGB data has three bytes per pixel, but pbgl stores textures internally with four (it uses
/// the A8B8G8R8 layouts, i.e. R,G,B,A in memory). Uploading GL_RGB therefore cannot be a plain
/// copy: tex_store() converts it. That conversion used to write the channels in the wrong order,
/// so an RGB texture rendered with red and blue swapped. GL_RGBA takes the direct copy, so only
/// this check covers the conversion path.
///
/// The uploaded image uses the same pattern as the other textures, so the expectations can be
/// computed with the very same expectedPixel() the other quads use.
const rgb_quad = Quad{
    .name = "RGB upload",
    .tex = .rgb,
    .rect = .{ .x = 40, .y = 40, .w = 256, .h = 128 },
    .uv0 = .{ 0.0, 0.0 },
    .uv1 = .{ 1.0, 1.0 },
    .wrap = .repeat,
    .probes = &.{
        .{ 150, 90 }, // white
        .{ 45, 90 }, // red band on the left
        .{ 285, 90 }, // blue band on the right
        .{ 150, 48 }, // green band on top
        .{ 150, 160 }, // yellow band on the bottom
    },
};

fn checkRgbUpload() void {
    generateImageRgb(rgb_image[0..], pot_width, pot_height);

    gl.glGenTextures(1, &rgb_tex);
    gl.glBindTexture(gl.GL_TEXTURE_2D, rgb_tex);
    gl.glTexImage2D(
        gl.GL_TEXTURE_2D,
        0,
        gl.GL_RGB,
        @intCast(pot_width),
        @intCast(pot_height),
        0,
        gl.GL_RGB,
        gl.GL_UNSIGNED_BYTE,
        @ptrCast(&rgb_image),
    );
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_REPEAT);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_REPEAT);

    gl.glClear(gl.GL_COLOR_BUFFER_BIT);
    gl.glBindTexture(gl.GL_TEXTURE_2D, rgb_tex);
    // the state regression check above ends by disabling texturing on purpose, so re-enable it
    gl.glEnable(gl.GL_TEXTURE_2D);
    gl.glColor4f(1.0, 1.0, 1.0, 1.0);
    drawQuadImmediate(rgb_quad.rect, rgb_quad.uv0, rgb_quad.uv1);

    const fb = pbkit.pbkit.pb_back_buffer();
    const pitch = pbkit.pbkit.pb_back_buffer_pitch();
    nxdk_pbgl_zig.swap_buffers();

    const ok = verifyQuad(@ptrCast(fb), pitch, rgb_quad);
    nxdk_hal.debug.debugPrint("  RGB upload: %d/%d probes ok\n", ok, @as(c_int, rgb_quad.probes.len));

    // glGetTexImage must accept a compatible format: an internal RGB texture read back as either
    // GL_RGB or GL_RGBA has to drop the unused fourth byte per texel and, for GL_RGBA, fill in the
    // alpha byte. Reading it back used to fail with GL_INVALID_OPERATION.
    var i: usize = 0;
    while (i < pot_width * pot_height) : (i += 1) {
        rgb_expected_rgba[i * 4 + 0] = rgb_image[i * 3 + 0];
        rgb_expected_rgba[i * 4 + 1] = rgb_image[i * 3 + 1];
        rgb_expected_rgba[i * 4 + 2] = rgb_image[i * 3 + 2];
        rgb_expected_rgba[i * 4 + 3] = 255;
    }
    checkReadbackFmt("RGB 128x64 texture as GL_RGBA", rgb_tex, pot_width, pot_height, gl.GL_RGBA, rgb_expected_rgba[0..]);
    checkReadbackFmt("RGB 128x64 texture as GL_RGB", rgb_tex, pot_width, pot_height, gl.GL_RGB, rgb_image[0..]);
}

// ---------------------------------------------------------------------------------------------
// state regression checks

/// Colour of the solid texture the state regressions draw. Neither this nor `state_reg_flat_color`
/// appears in the test pattern above, so a textured and an untextured quad can never be confused
/// with one another.
const state_reg_tex_color = [4]u8{ 0, 0, 255, 255 };
const state_reg_flat_color = [4]u8{ 255, 0, 0, 255 };
const state_reg_tex_size: u32 = 4; // power of two, so it takes the ordinary swizzled path

var state_reg_tex: gl.GLuint = 0;
var state_reg_tex_image: [state_reg_tex_size * state_reg_tex_size * 4]u8 = undefined;

/// A probe point well inside a rect given in framebuffer coordinates.
fn rectCenter(rect: Rect) [2]i32 {
    return .{ rect.x + @divTrunc(rect.w, 2), rect.y + @divTrunc(rect.h, 2) };
}

/// True if two 8 bit channel values differ by at most `tol`, without relying on unsigned
/// absolute value types.
fn withinTol(a: u8, b: u8, tol: u8) bool {
    const d = @as(i32, a) - @as(i32, b);
    return d >= -@as(i32, tol) and d <= @as(i32, tol);
}

fn checkPixel(
    name: [*c]const u8,
    fb: [*]const u8,
    pitch: u32,
    p: [2]i32,
    want: [4]u8,
    tol: u8,
) void {
    total_checks += 1;
    const got = readPixel(fb, pitch, @intCast(p[0]), @intCast(p[1]));
    const close = withinTol(got[0], want[0], tol) and
        withinTol(got[1], want[1], tol) and
        withinTol(got[2], want[2], tol);
    if (close) {
        nxdk_hal.debug.debugPrint("  OK   %s\n", name);
    } else {
        failed_checks += 1;
        nxdk_hal.debug.debugPrint(
            "  FAIL %s: (%d,%d) got (%d,%d,%d) want (%d,%d,%d)\n",
            name,
            p[0],
            p[1],
            @as(c_int, got[0]),
            @as(c_int, got[1]),
            @as(c_int, got[2]),
            @as(c_int, want[0]),
            @as(c_int, want[1]),
            @as(c_int, want[2]),
        );
    }
}

/// Regression checks for pbGL state bugs that silently corrupted other state.
///
/// 1. `set_client_state()` indexed `pbgl.varray[]` with `VARR_TEXCOORD`, which is one past the end
///    of that array - the next slot in the state struct is texture unit 0. So calling
///    `glEnableClientState(GL_TEXTURE_COORD_ARRAY)` while the array was *already* enabled (a no-op
///    in GL) took that branch and cleared texture unit 0's GL_TEXTURE_2D flag and set its
///    GL_TEXTURE_1D flag instead. Texturing itself kept working (either flag enables the unit),
///    but the following `glDisable(GL_TEXTURE_2D)` then cleared an already-clear flag, marked
///    nothing dirty and never reached the GPU, so texturing could not be turned off any more.
///
/// 2. `glMultiTexCoord4f()` did not validate its texture unit, so `GL_TEXTURE4` and above wrote
///    past the end of `pbgl.tex[]`. It has to report GL_INVALID_ENUM instead.
fn checkStateRegressions() void {
    // a solid texture, so the probe colours below can only come from the texture
    var i: usize = 0;
    while (i < state_reg_tex_image.len) : (i += 4) {
        @memcpy(state_reg_tex_image[i..][0..4], &state_reg_tex_color);
    }
    gl.glGenTextures(1, &state_reg_tex);
    uploadTexture(state_reg_tex, state_reg_tex_image[0..], state_reg_tex_size, state_reg_tex_size);

    const textured = Rect{ .x = 40, .y = 40, .w = 120, .h = 120 };
    const flat = Rect{ .x = 300, .y = 40, .w = 120, .h = 120 };

    gl.glClear(gl.GL_COLOR_BUFFER_BIT);

    gl.glBindTexture(gl.GL_TEXTURE_2D, state_reg_tex);
    gl.glEnable(gl.GL_TEXTURE_2D);
    gl.glColor4f(1.0, 1.0, 1.0, 1.0);

    // normalize first: glEnableClientState() only takes the buggy branch when the array is
    // already enabled, which the last array draw of the previous pass left off
    gl.glDisableClientState(gl.GL_TEXTURE_COORD_ARRAY);
    gl.glEnableClientState(gl.GL_TEXTURE_COORD_ARRAY);
    gl.glEnableClientState(gl.GL_TEXTURE_COORD_ARRAY);

    drawQuadImmediate(textured, .{ 0.0, 0.0 }, .{ 1.0, 1.0 });

    // the unit state has to be intact: disabling GL_TEXTURE_2D must actually disable texturing
    gl.glDisable(gl.GL_TEXTURE_2D);
    gl.glColor4f(1.0, 0.0, 0.0, 1.0);
    drawQuadImmediate(flat, .{ 0.0, 0.0 }, .{ 1.0, 1.0 });

    gl.glColor4f(1.0, 1.0, 1.0, 1.0);
    gl.glDisableClientState(gl.GL_TEXTURE_COORD_ARRAY);

    const fb = pbkit.pbkit.pb_back_buffer();
    const pitch = pbkit.pbkit.pb_back_buffer_pitch();
    nxdk_pbgl_zig.swap_buffers();

    checkPixel(
        "texture unit state survives repeated glEnableClientState",
        @ptrCast(fb),
        pitch,
        rectCenter(textured),
        state_reg_tex_color,
        2,
    );
    checkPixel(
        "glDisable(GL_TEXTURE_2D) still disables texturing",
        @ptrCast(fb),
        pitch,
        rectCenter(flat),
        state_reg_flat_color,
        2,
    );

    // an out of range texture unit has to be an error, not an out of bounds write into pbgl.tex[]
    glMultiTexCoord4f(glext.gl_13.GL_TEXTURE0 + 4, 0.0, 0.0, 0.0, 1.0);
    total_checks += 1;
    const err = gl.glGetError();
    if (err == gl.GL_INVALID_ENUM) {
        nxdk_hal.debug.debugPrint("  OK   glMultiTexCoord4f rejects a unit above GL_TEXTURE3\n");
    } else {
        failed_checks += 1;
        nxdk_hal.debug.debugPrint(
            "  FAIL glMultiTexCoord4f(GL_TEXTURE4) must set GL_INVALID_ENUM, got 0x%x\n",
            @as(c_int, @intCast(err)),
        );
    }
}

// ---------------------------------------------------------------------------------------------

pub fn main() !void {
    _ = nxdk_hal.video.XVideoSetMode(
        @intCast(fb_width),
        @intCast(fb_height),
        32,
        nxdk_hal.video.REFRESH_DEFAULT,
    );

    const init_err = nxdk_pbgl_zig.init(1);
    if (init_err != 0) {
        nxdk_hal.debug.debugPrint("pbgl_init failed: %d\n", @as(c_int, @intCast(init_err)));
        return;
    }

    gl.glViewport(0, 0, @intCast(fb_width), @intCast(fb_height));
    gl.glMatrixMode(gl.GL_PROJECTION);
    gl.glLoadIdentity();
    gl.glOrtho(0, @floatFromInt(fb_width), 0, @floatFromInt(fb_height), -1, 1);
    gl.glMatrixMode(gl.GL_MODELVIEW);
    gl.glLoadIdentity();
    gl.glDisable(gl.GL_DEPTH_TEST);
    gl.glDisable(gl.GL_LIGHTING);
    gl.glDisable(gl.GL_BLEND);
    gl.glDisable(gl.GL_CULL_FACE);
    gl.glDisable(gl.GL_ALPHA_TEST);
    gl.glDisable(gl.GL_FOG);
    gl.glDisable(gl.GL_SCISSOR_TEST);
    gl.glEnable(gl.GL_TEXTURE_2D);
    gl.glTexEnvi(gl.GL_TEXTURE_ENV, gl.GL_TEXTURE_ENV_MODE, gl.GL_MODULATE);
    gl.glColor4f(1.0, 1.0, 1.0, 1.0);
    gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
    gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
    gl.glClearColor(0.1, 0.1, 0.1, 1.0);

    gl.glGenTextures(1, &pot_tex);
    gl.glGenTextures(1, &npot_tex);
    gl.glGenTextures(1, &mixed_tex);

    allocClientArrays();

    // Try to see if we reach here
    nxdk_hal.debug.debugPrint("=== pbgl NPOT test START ===\n");
    nxdk_hal.debug.debugPrint("textures: POT 128x64, NPOT 100x50, NPOT mixed 128x50\n");
    nxdk_hal.debug.debugPrint("level checks (glGetTexImage round trips):\n");
    checkTextureRoundTrips();

    const gl_err = gl.glGetError();
    if (gl_err != gl.GL_NO_ERROR) {
        failed_checks += 1;
        nxdk_hal.debug.debugPrint("GL error after setup: 0x%x\n", @as(c_int, @intCast(gl_err)));
    }

    nxdk_hal.debug.debugPrint("render checks:\n");
    runPass(gl.GL_NEAREST, gl.GL_NEAREST, null, "pass 1: NEAREST");
    runPass(gl.GL_LINEAR, gl.GL_LINEAR, null, "pass 2: LINEAR");

    // a mipmapping min filter on an NPOT texture has to fall back to a non-mipmapping one,
    // otherwise the sampling would use mip levels that don't exist
    gl.glBindTexture(gl.GL_TEXTURE_2D, npot_tex);
    glGenerateMipmap(gl.GL_TEXTURE_2D);
    runPass(
        gl.GL_LINEAR,
        gl.GL_LINEAR,
        gl.GL_LINEAR_MIPMAP_LINEAR,
        "pass 3: NPOT with a mipmapping min filter",
    );

    nxdk_hal.debug.debugPrint("state regression checks:\n");
    checkStateRegressions();

    nxdk_hal.debug.debugPrint("RGB upload check:\n");
    checkRgbUpload();

    if (failed_checks == 0) {
        nxdk_hal.debug.debugPrint("RESULT: PASS (%d checks)\n", @as(c_int, @intCast(total_checks)));
    } else {
        nxdk_hal.debug.debugPrint("RESULT: FAIL (%d of %d checks)\n", @as(c_int, @intCast(failed_checks)), @as(c_int, @intCast(total_checks)));
    }

    nxdk_hal.debug.debugPrint("displaying pass 1 for visual check, layout:\n");
    nxdk_hal.debug.debugPrint("  top left     = POT reference, top right    = NPOT (must match)\n");
    nxdk_hal.debug.debugPrint("  bottom left  = NPOT REPEAT 2x2, bottom right = NPOT CLAMP_TO_EDGE\n");
    nxdk_hal.debug.debugPrint("  right edge   = NPOT 128x50 via glDrawArrays\n");

    // keep the result on screen
    setFilters(gl.GL_NEAREST, gl.GL_NEAREST, null);
    while (true) {
        drawScene();
        nxdk_pbgl_zig.swap_buffers();
    }
}
