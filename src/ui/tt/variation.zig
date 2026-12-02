//! OpenType 可变字体的字重坐标、区域权重与水平字宽增量。
const std = @import("std");

const max_axes = 32;

fn u16be(data: []const u8, at: usize) ?u16 {
    if (at > data.len or data.len - at < 2) return null;
    return std.mem.readInt(u16, data[at..][0..2], .big);
}

fn u32be(data: []const u8, at: usize) ?u32 {
    if (at > data.len or data.len - at < 4) return null;
    return std.mem.readInt(u32, data[at..][0..4], .big);
}

fn fixed(data: []const u8, at: usize) ?f32 {
    const bits = u32be(data, at) orelse return null;
    return @as(f32, @floatFromInt(@as(i32, @bitCast(bits)))) / 65536;
}

fn f2dot14(data: []const u8, at: usize) ?f32 {
    const bits = u16be(data, at) orelse return null;
    return @as(f32, @floatFromInt(@as(i16, @bitCast(bits)))) / 16384;
}

/// 只改变 wght 轴；其他轴保持默认值，坐标按 fvar 顺序排列。
pub const Coords = struct {
    values: [max_axes]f32 = @splat(0),
    count: u8 = 0,

    pub fn slice(c: *const Coords) []const f32 {
        return c.values[0..c.count];
    }
};

/// 将 CSS 字重映射到 fvar 轴，再应用 avar 的非线性映射。
pub fn weight(fvar: []const u8, avar: []const u8, requested: u16) ?Coords {
    if (u16be(fvar, 0) != 1) return null;
    const offset = u16be(fvar, 4) orelse return null;
    const count = u16be(fvar, 8) orelse return null;
    const size = u16be(fvar, 10) orelse return null;
    if (count == 0 or count > max_axes or size < 20) return null;
    if (offset > fvar.len or @as(usize, count) * size > fvar.len - offset) return null;
    var coords: Coords = .{ .count = @intCast(count) };
    var found = false;
    for (0..count) |i| {
        const at = @as(usize, offset) + i * size;
        if (!std.mem.eql(u8, fvar[at..][0..4], "wght")) continue;
        const min = fixed(fvar, at + 4) orelse return null;
        const default = fixed(fvar, at + 8) orelse return null;
        const max = fixed(fvar, at + 12) orelse return null;
        if (min > default or default > max) return null;
        const v = std.math.clamp(@as(f32, @floatFromInt(requested)), min, max);
        coords.values[i] = if (v == default) 0 else if (v < default) (v - default) / (default - min) else (v - default) / (max - default);
        found = true;
    }
    if (!found) return null;
    if (!mapAvar(&coords, avar)) {
        std.log.warn("nanoui: invalid or unsupported avar table; cannot apply variable font weight", .{});
        return null;
    }
    return coords;
}

fn mapAvar(coords: *Coords, data: []const u8) bool {
    if (data.len == 0) return true;
    if (u16be(data, 0) != 1 or u16be(data, 6) != coords.count) return false;
    var mapped = coords.*;
    var at: usize = 8;
    for (0..coords.count) |i| {
        const count = u16be(data, at) orelse return false;
        at += 2;
        if (count < 3 or count > (data.len - at) / 4) return false;
        const v = coords.values[i];
        var found = false;
        for (1..count) |j| {
            const a = at + (j - 1) * 4;
            const b = at + j * 4;
            const from0 = f2dot14(data, a).?;
            const to0 = f2dot14(data, a + 2).?;
            const from1 = f2dot14(data, b).?;
            const to1 = f2dot14(data, b + 2).?;
            if (from1 <= from0) return false;
            if (v >= from0 and v <= from1) {
                mapped.values[i] = to0 + (to1 - to0) * (v - from0) / (from1 - from0);
                found = true;
            }
        }
        if (!found) return false;
        at += @as(usize, count) * 4;
    }
    coords.* = mapped;
    return true;
}

/// ItemVariationData：CFF2 轮廓和 HVAR 字宽都使用同一种区域索引。
fn itemData(store: []const u8, index: usize) ?[]const u8 {
    if (u16be(store, 0) != 1) return null;
    const count = u16be(store, 6) orelse return null;
    if (index >= count or count > (store.len - 8) / 4) return null;
    const offset = u32be(store, 8 + 4 * index) orelse return null;
    if (offset < 8 + 4 * @as(usize, count) or offset > store.len) return null;
    return store[offset..];
}

/// 指定 ItemVariationData 中某个区域对当前坐标的贡献。
pub fn scalar(store: []const u8, index: usize, region: usize, coords: []const f32) ?f32 {
    const item = itemData(store, index) orelse return null;
    const count = u16be(item, 4) orelse return null;
    if (region >= count or count > (item.len - 6) / 2) return null;
    const region_index = u16be(item, 6 + region * 2).?;
    const list_offset = u32be(store, 2) orelse return null;
    if (list_offset > store.len) return null;
    const list = store[list_offset..];
    const axes = u16be(list, 0) orelse return null;
    const regions = u16be(list, 2) orelse return null;
    if (axes != coords.len or region_index >= regions) return null;
    const stride = @as(usize, axes) * 6;
    if (stride != 0 and regions > (list.len - 4) / stride) return null;
    var result: f32 = 1;
    for (coords, 0..) |v, i| {
        const at = 4 + @as(usize, region_index) * stride + i * 6;
        const start = f2dot14(list, at).?;
        const peak = f2dot14(list, at + 2).?;
        const end = f2dot14(list, at + 4).?;
        // 无效或跨越零点的区域轴不参与计算，符合 OpenType 区域规则。
        if (start > peak or peak > end or (start < 0 and end > 0) or peak == 0) continue;
        if (v == peak) continue;
        if (v <= start or v >= end) return 0;
        result *= if (v < peak) (v - start) / (peak - start) else (end - v) / (end - peak);
    }
    return result;
}

/// HVAR 没有映射表时，字形号直接作为第 0 个数据集的内部索引。
fn deltaIndex(hvar: []const u8, glyph: u16) ?struct { outer: usize, inner: usize } {
    const offset = u32be(hvar, 8) orelse return null;
    if (offset == 0) return .{ .outer = 0, .inner = glyph };
    if (offset > hvar.len or hvar.len - offset < 4) return null;
    const map = hvar[offset..];
    const format = map[0];
    const entry = map[1];
    const count: usize = if (format == 0) u16be(map, 2) orelse return null else if (format == 1) u32be(map, 2) orelse return null else return null;
    const base: usize = if (format == 0) 4 else 6;
    const bytes: usize = ((entry >> 4) & 3) + 1;
    if (count == 0 or base > map.len or count > (map.len - base) / bytes) return null;
    const at = base + @min(@as(usize, glyph), count - 1) * bytes;
    var value: u32 = 0;
    for (map[at..][0..bytes]) |byte| value = value << 8 | byte;
    const bits: u5 = @intCast((entry & 15) + 1);
    const mask = (@as(u32, 1) << bits) - 1;
    return .{ .outer = value >> bits, .inner = value & mask };
}

/// 计算某个字形的 HVAR advanceWidth 增量，损坏或缺失时返回 null。
pub fn advanceDelta(hvar: []const u8, glyph: u16, coords: []const f32) ?f32 {
    if (u16be(hvar, 0) != 1) return null;
    const store_offset = u32be(hvar, 4) orelse return null;
    if (store_offset == 0 or store_offset > hvar.len) return null;
    const store = hvar[store_offset..];
    const index = deltaIndex(hvar, glyph) orelse return null;
    const item = itemData(store, index.outer) orelse return null;
    const items = u16be(item, 0) orelse return null;
    const word_flags = u16be(item, 2) orelse return null;
    const regions = u16be(item, 4) orelse return null;
    const words = word_flags & 0x7fff;
    if (index.inner >= items or words > regions or regions > (item.len - 6) / 2) return null;
    const long = word_flags & 0x8000 != 0;
    const row_size = @as(usize, words) * (if (long) @as(usize, 4) else 2) + @as(usize, regions - words) * (if (long) @as(usize, 2) else 1);
    const start = 6 + @as(usize, regions) * 2;
    if (row_size != 0 and items > (item.len - start) / row_size) return null;
    var pos = start + index.inner * row_size;
    var sum: f32 = 0;
    for (0..regions) |i| {
        const bytes: usize = if (i < words) (if (long) 4 else 2) else (if (long) 2 else 1);
        const delta: i32 = switch (bytes) {
            4 => @bitCast(u32be(item, pos).?),
            2 => @as(i16, @bitCast(u16be(item, pos).?)),
            1 => @as(i8, @bitCast(item[pos])),
            else => unreachable,
        };
        pos += bytes;
        sum += @as(f32, @floatFromInt(delta)) * (scalar(store, index.outer, i, coords) orelse return null);
    }
    return sum;
}

test "weight uses fvar defaults, clamps, and applies avar segments" {
    const fvar = [_]u8{
        0,   1,   0,   0,   0, 16,  0, 2, 0, 1,   0, 20, 0, 0,   0, 8,
        'w', 'g', 'h', 't', 0, 100, 0, 0, 0, 100, 0, 0,  3, 132, 0, 0,
        0,   0,   1,   0,
    };
    const avar = [_]u8{
        0,    1, 0,    0, 0,    0, 0, 1, 0,    4,
        0xc0, 0, 0xc0, 0, 0,    0, 0, 0, 0x20, 0,
        0x10, 0, 0x40, 0, 0x40, 0,
    };
    try std.testing.expectApproxEqAbs(@as(f32, 0), weight(&fvar, &avar, 100).?.values[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1875), weight(&fvar, &avar, 400).?.values[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), weight(&fvar, &avar, 1000).?.values[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.375), weight(&fvar, &.{}, 400).?.values[0], 0.0001);
    try std.testing.expectEqual(@as(?Coords, null), weight(fvar[0..20], &avar, 400));
    // 畸形或截断的 avar 不应部分修改坐标或越界。
    for (1..avar.len) |end| {
        var coords: Coords = .{ .count = 1 };
        coords.values[0] = 0.375;
        try std.testing.expect(!mapAvar(&coords, avar[0..end]));
        try std.testing.expectEqual(@as(f32, 0.375), coords.values[0]);
    }
}

test "HVAR applies signed deltas and optional glyph mapping" {
    var data: [70]u8 = @splat(0);
    std.mem.writeInt(u16, data[0..2], 1, .big);
    std.mem.writeInt(u32, data[4..8], 20, .big);
    const store = data[20..];
    std.mem.writeInt(u16, store[0..2], 1, .big);
    std.mem.writeInt(u32, store[2..6], 12, .big);
    std.mem.writeInt(u16, store[6..8], 1, .big);
    std.mem.writeInt(u32, store[8..12], 28, .big);
    std.mem.writeInt(u16, store[12..14], 1, .big);
    std.mem.writeInt(u16, store[14..16], 2, .big);
    std.mem.writeInt(i16, store[18..20], 0x4000, .big);
    std.mem.writeInt(i16, store[20..22], 0x4000, .big);
    std.mem.writeInt(i16, store[22..24], -0x4000, .big);
    std.mem.writeInt(i16, store[24..26], -0x4000, .big);
    std.mem.writeInt(u16, store[28..30], 2, .big);
    std.mem.writeInt(u16, store[30..32], 1, .big);
    std.mem.writeInt(u16, store[32..34], 2, .big);
    std.mem.writeInt(u16, store[36..38], 1, .big);
    std.mem.writeInt(i16, store[38..40], 100, .big);
    store[40] = @bitCast(@as(i8, -40));
    std.mem.writeInt(i16, store[41..43], -20, .big);
    store[43] = 60;
    try std.testing.expectApproxEqAbs(@as(f32, 50), advanceDelta(&data, 0, &.{0.5}).?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -20), advanceDelta(&data, 0, &.{-0.5}).?, 0.001);
    std.mem.writeInt(u32, data[8..12], 64, .big);
    data[67] = 2;
    data[68] = 1;
    data[69] = 0;
    try std.testing.expectApproxEqAbs(@as(f32, -10), advanceDelta(&data, 0, &.{0.5}).?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 50), advanceDelta(&data, 10, &.{0.5}).?, 0.001);
    // 截断的字体表必须被拒绝，而不能越界读取。
    for (0..data.len) |end| _ = advanceDelta(data[0..end], 0, &.{0.5});
}
