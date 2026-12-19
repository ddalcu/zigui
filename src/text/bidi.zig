//! A small, honest subset of the Unicode Bidirectional Algorithm (UAX#9):
//! paragraph direction and directional runs, enough to lay Hebrew and Arabic
//! out beside Latin without reversing or overlapping it.
//!
//! What is implemented:
//!   * P2/P3 — a paragraph's direction is that of its first strong character
//!     (L, R or AL), skipping isolate spans; a paragraph with no strong
//!     character has no direction of its own.
//!   * X1-X5 (simplified) — split a paragraph into maximal directional runs
//!     over a three-way classification: strong L, strong R/AL, and
//!     numbers-european as an LTR run. Neutrals and whitespace attach to the
//!     run they follow (or to the paragraph direction at the start).
//!   * L1/L2 (simplified) — the base direction orders the runs visually; a
//!     caller reverses an RTL paragraph's run order (see `shape.layoutParagraph`)
//!     and each RTL run is placed right-to-left internally.
//!
//! What is deliberately not implemented: explicit embeddings/overrides
//! (LRE/RLE/LRO/RLO/PDF), the neutral-resolution rules W/H/N/I, Arabic
//! letter joining/contextual shaping, and mirroring of paired punctuation
//! glyphs. `ttf`/`shape` also shape one glyph per codepoint, so combining marks
//! are not attached. Text outside the letter ranges listed in `classOf` is
//! treated as neutral (which only affects a paragraph whose first letters are
//! in one of the listed scripts).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Paragraph / run direction. `ltr` also covers LTR scripts this module does
/// not classify explicitly (CJK, Devanagari, …): they simply never override a
/// paragraph's LTR default.
pub const Direction = enum {
    ltr,
    rtl,

    pub fn flipped(self: Direction) Direction {
        return switch (self) {
            .ltr => .rtl,
            .rtl => .ltr,
        };
    }
};

/// The three classes this subset distinguishes. `number` is split from `l`
/// only so runs regroup at a numeral: both are laid out left-to-right, but a
/// number beside an RTL run must start a run of its own.
pub const Class = enum { l, r, number, neutral };

/// P2: find the first strong character, skipping characters between an isolate
/// initiator (LRI/RLI/FSI) and its matching PDI. Returns null when the
/// paragraph has no strong character (P3's "default" is the caller's).
pub fn firstStrong(text: []const u8) ?Direction {
    var it = Codepoints{ .text = text };
    var isolate_depth: usize = 0;
    while (it.next()) |cp| {
        switch (cp) {
            0x2066, 0x2067, 0x2068 => { // LRI, RLI, FSI
                isolate_depth += 1;
                continue;
            },
            0x2069 => { // PDI
                if (isolate_depth > 0) isolate_depth -= 1;
                continue;
            },
            else => {},
        }
        if (isolate_depth > 0) continue;
        switch (classOf(cp)) {
            .l => return .ltr,
            .r => return .rtl,
            .number, .neutral => {},
        }
    }
    return null;
}

/// P3: the paragraph direction, falling back to `default` (LTR for a UI that
/// has not been told otherwise) when no strong character decides it.
pub fn resolve(text: []const u8, default: Direction) Direction {
    return firstStrong(text) orelse default;
}

/// The strong-character subset of the bidi class table. Letters in scripts
/// this module does not list are treated as neutral (they don't argue for RTL,
/// and every RTL script used in practice is listed).
pub fn classOf(cp: u21) Class {
    if (cp == 0x200E) return .l; // LRM
    if (cp == 0x200F or cp == 0x061C) return .r; // RLM, ALM
    // Numerals keep their logical (left-to-right) order inside a run.
    if ((cp >= '0' and cp <= '9') or (cp >= 0x0660 and cp <= 0x0669) or (cp >= 0x06F0 and cp <= 0x06F9)) return .number;
    // Arabic block punctuation and number signs are neutral, not letters.
    if ((cp >= 0x0600 and cp <= 0x060F) or (cp >= 0x061B and cp <= 0x061F)) return .neutral;
    return switch (cp) {
        'A'...'Z', 'a'...'z' => .l,
        0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x02AF => .l, // Latin letters
        0x0370...0x03FF, 0x0400...0x052F, 0x0531...0x058F, 0x10A0...0x10FF => .l, // Greek, Cyrillic, Armenian
        0x0590...0x05FF => .r, // Hebrew
        0x0600...0x06FF => .r, // Arabic
        0x0700...0x074F => .r, // Syriac
        0x0750...0x077F => .r, // Arabic Supplement
        0x0780...0x07BF => .r, // Thaana
        0x07C0...0x07FF => .r, // NKo
        0x0800...0x083F => .r, // Samaritan
        0x0840...0x085F => .r, // Mandaic
        0x08A0...0x08FF => .r, // Arabic Extended-A
        0xFB1D...0xFDFF => .r, // Hebrew/Arabic presentation forms
        0xFE70...0xFEFF => .r, // Arabic presentation forms-B
        0x10800...0x10FFF => .r, // Ancient RTL scripts (Phoenician, Aramaic, …)
        0x1E800...0x1E95F => .r, // Mende Kikakui, Adlam
        else => .neutral,
    };
}

/// A maximal directional run of one paragraph: a byte range of `text` and the
/// direction its glyphs advance in.
pub const Run = struct {
    start: usize,
    end: usize,
    dir: Direction,
};

/// X1-X5 (simplified): split `text` into maximal runs. The first run starts in
/// the paragraph's `base` direction, neutrals continue the run they follow, and
/// a strong letter or a numeral starts a new run when its direction differs.
/// Caller owns the returned slice.
pub fn runs(allocator: Allocator, text: []const u8, base: Direction) ![]Run {
    var out: std.ArrayList(Run) = .empty;
    errdefer out.deinit(allocator);

    var it = Codepoints{ .text = text };
    var current: Direction = base;
    var run_start: usize = 0;
    var have_run = false;
    while (true) {
        const at = it.i;
        const cp = it.next() orelse break;
        const dir: Direction = switch (classOf(cp)) {
            .r => .rtl,
            .l, .number => .ltr,
            .neutral => current,
        };
        if (!have_run) {
            current = dir;
            have_run = true;
            continue;
        }
        if (dir != current) {
            try out.append(allocator, .{ .start = run_start, .end = at, .dir = current });
            run_start = at;
            current = dir;
        }
    }
    if (have_run and text.len > run_start) {
        try out.append(allocator, .{ .start = run_start, .end = text.len, .dir = current });
    }
    return out.toOwnedSlice(allocator);
}

const Codepoints = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *Codepoints) ?u21 {
        if (self.i >= self.text.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(self.text[self.i]) catch {
            self.i += 1;
            return 0xFFFD;
        };
        if (self.i + len > self.text.len) {
            self.i = self.text.len;
            return 0xFFFD;
        }
        const cp = std.unicode.utf8Decode(self.text[self.i .. self.i + len]) catch 0xFFFD;
        self.i += len;
        return cp;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "bidi: firstStrong follows P2/P3 across scripts" {
    const cases = [_]struct { text: []const u8, want: ?Direction }{
        .{ .text = "", .want = null },
        .{ .text = "   ", .want = null },
        .{ .text = "123 !?", .want = null },
        .{ .text = "Hello, world", .want = .ltr },
        .{ .text = "שלום עולם", .want = .rtl },
        .{ .text = "مرحبا بالعالم", .want = .rtl },
        .{ .text = "123 שלום", .want = .rtl },
        .{ .text = "abc שלום", .want = .ltr },
        .{ .text = "\u{200F}abc", .want = .rtl }, // RLM wins before the Latin
        .{ .text = "\u{200E}שלום", .want = .ltr }, // LRM wins before Hebrew
        .{ .text = "!\"#", .want = null },
    };
    for (cases) |c| {
        try testing.expectEqual(c.want, firstStrong(c.text));
    }
}

test "bidi: firstStrong skips isolates (P2)" {
    // An RTL isolate's content must not decide the paragraph direction.
    try testing.expectEqual(Direction.rtl, firstStrong("\u{2067}abc\u{2069} שלום").?);
    try testing.expectEqual(Direction.ltr, firstStrong("\u{2067}שלום\u{2069} abc").?);
    // An isolate with no matching PDI swallows the rest of the paragraph.
    try testing.expectEqual(@as(?Direction, null), firstStrong("\u{2067}שלום abc"));
}

test "bidi: resolve falls back to the caller's default" {
    try testing.expectEqual(Direction.ltr, resolve("123", .ltr));
    try testing.expectEqual(Direction.rtl, resolve("123", .rtl));
    try testing.expectEqual(Direction.rtl, resolve("שלום", .ltr));
}

test "bidi: runs split mixed text into directional spans" {
    const parts = try runs(testing.allocator, "abc שלום 123", .ltr);
    defer testing.allocator.free(parts);
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("abc ", "abc שלום 123"[parts[0].start..parts[0].end]);
    try testing.expectEqual(Direction.ltr, parts[0].dir);
    try testing.expectEqualStrings("שלום ", "abc שלום 123"[parts[1].start..parts[1].end]);
    try testing.expectEqual(Direction.rtl, parts[1].dir);
    try testing.expectEqualStrings("123", "abc שלום 123"[parts[2].start..parts[2].end]);
    try testing.expectEqual(Direction.ltr, parts[2].dir);
}

test "bidi: runs keep numerals in their own LTR run" {
    const parts = try runs(testing.allocator, " 123 שלום", .rtl);
    defer testing.allocator.free(parts);
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqual(Direction.rtl, parts[0].dir);
    try testing.expectEqualStrings(" ", " 123 שלום"[parts[0].start..parts[0].end]);
    try testing.expectEqual(Direction.ltr, parts[1].dir);
    try testing.expectEqualStrings("123 ", " 123 שלום"[parts[1].start..parts[1].end]);
    try testing.expectEqual(Direction.rtl, parts[2].dir);
    try testing.expectEqualStrings("שלום", " 123 שלום"[parts[2].start..parts[2].end]);
}
