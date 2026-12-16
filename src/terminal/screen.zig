const std = @import("std");
const Cell = @import("cell.zig").Cell;
const terminal_style = @import("style.zig");
const Color = terminal_style.Color;
const Style = terminal_style.Style;
const display_width = @import("width.zig");

/// Preallocated once per screen so escape-sequence parsing never allocates.
/// At twelve bytes per entry this costs 6 KiB per pane.
pub const max_styles: usize = 512;

/// Scrollback is bounded by both rows and bytes. At the common 80-column
/// width this retains 10,000 rows; very wide panes stay below an 8-MiB cell
/// budget instead of multiplying memory use without limit.
pub const max_scrollback_rows: usize = 10_000;
pub const max_scrollback_bytes: usize = 8 * 1024 * 1024;

pub const SearchMatch = struct {
    timeline_row: usize,
    column: usize,
};

pub const SelectionPoint = struct {
    timeline_row: usize,
    column: usize,
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    cells: []Cell,
    row_generations: []u64,
    styles: []Style,
    style_count: u16 = 1,
    active_style_id: u16 = 0,
    style_generation: u64 = 1,
    cols: usize,
    rows: usize,
    history_rows: usize,
    history_len: usize = 0,
    view_offset: usize = 0,
    scrollback_enabled: bool,
    scrollback_max_rows: usize,
    scrollback_max_bytes: usize,
    row_origin: usize = 0,
    cursor_col: usize = 0,
    cursor_row: usize = 0,
    scroll_top: usize = 0,
    scroll_bottom: usize,
    cursor_visible: bool = true,
    auto_wrap: bool = true,
    wrap_pending: bool = false,
    epoch: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, cols: usize, rows: usize) !Screen {
        return initWithScrollback(
            allocator,
            cols,
            rows,
            max_scrollback_rows,
            max_scrollback_bytes,
        );
    }

    pub fn initWithScrollback(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        history_limit: usize,
        byte_limit: usize,
    ) !Screen {
        return initWithHistoryLimits(
            allocator,
            cols,
            rows,
            scrollbackCapacity(cols, history_limit, byte_limit),
            true,
            history_limit,
            byte_limit,
        );
    }

    /// Composed session screens are transient output surfaces and do not need
    /// their own history ring; pane-local screens own all scrollback.
    pub fn initCompositor(allocator: std.mem.Allocator, cols: usize, rows: usize) !Screen {
        return initWithHistoryRows(allocator, cols, rows, 0, false);
    }

    /// Alternate screens are display-sized and intentionally have no saved
    /// lines, matching xterm and screen-256color semantics.
    pub fn initAlternate(allocator: std.mem.Allocator, cols: usize, rows: usize) !Screen {
        return initWithHistoryRows(allocator, cols, rows, 0, false);
    }

    fn initWithHistoryRows(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        history_rows: usize,
        scrollback_enabled: bool,
    ) !Screen {
        return initWithHistoryLimits(
            allocator,
            cols,
            rows,
            history_rows,
            scrollback_enabled,
            history_rows,
            std.math.maxInt(usize),
        );
    }

    fn initWithHistoryLimits(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        history_rows: usize,
        scrollback_enabled: bool,
        scrollback_max_rows: usize,
        scrollback_max_bytes: usize,
    ) !Screen {
        if (cols == 0 or rows == 0) return error.InvalidDimensions;
        const total_rows = std.math.add(usize, rows, history_rows) catch
            return error.DimensionOverflow;
        const count = std.math.mul(usize, cols, total_rows) catch
            return error.DimensionOverflow;

        const cells = try allocator.alloc(Cell, count);
        errdefer allocator.free(cells);
        const row_generations = try allocator.alloc(u64, total_rows);
        errdefer allocator.free(row_generations);
        const styles = try allocator.alloc(Style, max_styles);

        @memset(cells, Cell.blank);
        @memset(row_generations, 1);
        styles[0] = .default;
        return .{
            .allocator = allocator,
            .cells = cells,
            .row_generations = row_generations,
            .styles = styles,
            .cols = cols,
            .rows = rows,
            .history_rows = history_rows,
            .scrollback_enabled = scrollback_enabled,
            .scrollback_max_rows = scrollback_max_rows,
            .scrollback_max_bytes = scrollback_max_bytes,
            .scroll_bottom = rows,
        };
    }

    fn scrollbackCapacity(cols: usize, row_limit: usize, byte_limit: usize) usize {
        const row_bytes = std.math.mul(usize, cols, @sizeOf(Cell)) catch return 0;
        if (row_bytes == 0) return 0;
        return @min(row_limit, byte_limit / row_bytes);
    }

    pub fn deinit(self: *Screen) void {
        self.allocator.free(self.styles);
        self.allocator.free(self.row_generations);
        self.allocator.free(self.cells);
        self.* = undefined;
    }

    /// Resize is a cold-path operation. The visible top-left portion is
    /// retained, the new grid is marked dirty, and the steady-state row ring
    /// remains allocation-free.
    pub fn resize(self: *Screen, new_cols: usize, new_rows: usize) !void {
        if (new_cols == 0 or new_rows == 0) return error.InvalidDimensions;
        if (new_cols == self.cols and new_rows == self.rows) return;

        const new_history_rows = if (self.scrollback_enabled)
            scrollbackCapacity(
                new_cols,
                self.scrollback_max_rows,
                self.scrollback_max_bytes,
            )
        else
            0;
        const total_rows = std.math.add(usize, new_rows, new_history_rows) catch
            return error.DimensionOverflow;
        const count = std.math.mul(usize, new_cols, total_rows) catch
            return error.DimensionOverflow;
        const new_cells = try self.allocator.alloc(Cell, count);
        errdefer self.allocator.free(new_cells);
        const new_generations = try self.allocator.alloc(u64, total_rows);
        errdefer self.allocator.free(new_generations);

        @memset(new_cells, self.styledBlank());
        const copied_history = @min(self.history_len, new_history_rows);
        const copied_rows = @min(self.rows, new_rows);
        const copied_cols = @min(self.cols, new_cols);
        for (0..copied_history) |row_index| {
            const source_index = self.history_len - copied_history + row_index;
            const source = self.historyRow(source_index);
            const start = row_index * new_cols;
            @memcpy(new_cells[start..][0..copied_cols], source[0..copied_cols]);
        }
        for (0..copied_rows) |row_index| {
            const source = self.row(row_index);
            const start = (copied_history + row_index) * new_cols;
            @memcpy(new_cells[start..][0..copied_cols], source[0..copied_cols]);
        }
        for (0..total_rows) |row_index| {
            const start = row_index * new_cols;
            normalizeCells(new_cells[start..][0..new_cols]);
        }

        var next_epoch = self.epoch +% 1;
        if (next_epoch == 0) next_epoch = 1;
        @memset(new_generations, next_epoch);

        self.allocator.free(self.row_generations);
        self.allocator.free(self.cells);
        self.cells = new_cells;
        self.row_generations = new_generations;
        self.cols = new_cols;
        self.rows = new_rows;
        self.history_rows = new_history_rows;
        self.history_len = copied_history;
        self.view_offset = @min(self.view_offset, copied_history);
        self.row_origin = copied_history;
        self.cursor_col = @min(self.cursor_col, new_cols - 1);
        self.cursor_row = @min(self.cursor_row, new_rows - 1);
        self.scroll_top = 0;
        self.scroll_bottom = new_rows;
        self.wrap_pending = false;
        self.epoch = next_epoch;
    }

    fn totalRows(self: *const Screen) usize {
        return self.rows + self.history_rows;
    }

    fn physicalRow(self: *const Screen, logical_row: usize) usize {
        return (self.row_origin + logical_row) % self.totalRows();
    }

    fn physicalViewRow(self: *const Screen, logical_row: usize) usize {
        if (logical_row >= self.view_offset)
            return (self.row_origin + logical_row - self.view_offset) % self.totalRows();
        const backwards = self.view_offset - logical_row;
        return (self.row_origin + self.totalRows() - backwards) % self.totalRows();
    }

    fn historyRow(self: *const Screen, history_index: usize) []const Cell {
        std.debug.assert(history_index < self.history_len);
        const backwards = self.history_len - history_index;
        const physical = (self.row_origin + self.totalRows() - backwards) % self.totalRows();
        const start = physical * self.cols;
        return self.cells[start..][0..self.cols];
    }

    pub fn row(self: *const Screen, logical_row: usize) []const Cell {
        const physical = self.physicalRow(logical_row);
        const start = physical * self.cols;
        return self.cells[start..][0..self.cols];
    }

    fn mutableRow(self: *Screen, logical_row: usize) []Cell {
        const physical = self.physicalRow(logical_row);
        const start = physical * self.cols;
        return self.cells[start..][0..self.cols];
    }

    pub fn rowGeneration(self: *const Screen, logical_row: usize) u64 {
        return self.row_generations[self.physicalRow(logical_row)];
    }

    /// Row and generation currently selected by the pane scrollback viewport.
    /// Parsing always uses `row`; only composition uses these accessors.
    pub fn viewRow(self: *const Screen, logical_row: usize) []const Cell {
        const physical = self.physicalViewRow(logical_row);
        const start = physical * self.cols;
        return self.cells[start..][0..self.cols];
    }

    pub fn viewRowGeneration(self: *const Screen, logical_row: usize) u64 {
        return self.row_generations[self.physicalViewRow(logical_row)];
    }

    pub fn scrollbackLen(self: *const Screen) usize {
        return self.history_len;
    }

    pub fn viewOffset(self: *const Screen) usize {
        return self.view_offset;
    }

    pub fn scrollViewUp(self: *Screen, amount: usize) bool {
        const next = @min(self.history_len, self.view_offset +| amount);
        if (next == self.view_offset) return false;
        self.view_offset = next;
        return true;
    }

    pub fn scrollViewDown(self: *Screen, amount: usize) bool {
        const next = self.view_offset -| amount;
        if (next == self.view_offset) return false;
        self.view_offset = next;
        return true;
    }

    fn timelineRow(self: *const Screen, timeline_index: usize) []const Cell {
        std.debug.assert(timeline_index < self.history_len + self.rows);
        return if (timeline_index < self.history_len)
            self.historyRow(timeline_index)
        else
            self.row(timeline_index - self.history_len);
    }

    fn rowMatchesTextAt(row_cells: []const Cell, query: []const u8, start: usize) bool {
        if (query.len == 0 or start + query.len > row_cells.len) return false;
        for (query, 0..) |byte, query_index| {
            if (row_cells[start + query_index].codepoint != byte) return false;
        }
        return true;
    }

    /// Search the complete retained timeline, excluding `before` itself. A
    /// null boundary starts immediately after the newest live row.
    pub fn findTextBackward(
        self: *const Screen,
        query: []const u8,
        before: ?SearchMatch,
    ) ?SearchMatch {
        const total = self.history_len + self.rows;
        if (query.len == 0 or query.len > self.cols or total == 0) return null;
        var timeline_index = if (before) |value|
            @min(value.timeline_row, total - 1)
        else
            total - 1;
        var column_limit = if (before) |value|
            if (value.timeline_row < total) @min(value.column, self.cols) else self.cols
        else
            self.cols;

        while (true) {
            const row_cells = self.timelineRow(timeline_index);
            var end = @min(column_limit, row_cells.len - query.len + 1);
            while (end != 0) {
                end -= 1;
                if (rowMatchesTextAt(row_cells, query, end)) return .{
                    .timeline_row = timeline_index,
                    .column = end,
                };
            }
            if (timeline_index == 0) break;
            timeline_index -= 1;
            column_limit = self.cols;
        }
        return null;
    }

    /// Search the complete retained timeline, excluding `after` itself. A
    /// null boundary starts at the oldest retained row.
    pub fn findTextForward(
        self: *const Screen,
        query: []const u8,
        after: ?SearchMatch,
    ) ?SearchMatch {
        const total = self.history_len + self.rows;
        if (query.len == 0 or query.len > self.cols or total == 0) return null;
        var timeline_index = if (after) |value|
            @min(value.timeline_row, total)
        else
            0;
        var start_column = if (after) |value|
            if (value.timeline_row < total) @min(value.column +| 1, self.cols) else 0
        else
            0;

        while (timeline_index < total) : (timeline_index += 1) {
            const row_cells = self.timelineRow(timeline_index);
            var column = start_column;
            while (column + query.len <= row_cells.len) : (column += 1) {
                if (rowMatchesTextAt(row_cells, query, column)) return .{
                    .timeline_row = timeline_index,
                    .column = column,
                };
            }
            start_column = 0;
        }
        return null;
    }

    pub fn viewTimelineRow(self: *const Screen, logical_row: usize) usize {
        std.debug.assert(logical_row < self.rows);
        return self.history_len - self.view_offset + logical_row;
    }

    /// Serialize an inclusive retained-timeline selection as bounded UTF-8.
    /// Terminal padding is omitted from the right edge of each copied line.
    pub fn writeTimelineSelection(
        self: *const Screen,
        destination: []u8,
        first: SelectionPoint,
        last: SelectionPoint,
    ) usize {
        if (destination.len == 0) return 0;
        const total_rows = self.history_len + self.rows;
        if (first.timeline_row >= total_rows or last.timeline_row >= total_rows)
            return 0;
        const start, const end = if (selectionPointBefore(first, last))
            .{ first, last }
        else
            .{ last, first };
        var written: usize = 0;
        var timeline_row = start.timeline_row;
        while (timeline_row <= end.timeline_row) : (timeline_row += 1) {
            const cells = self.timelineRow(timeline_row);
            const start_col = if (timeline_row == start.timeline_row)
                @min(start.column, cells.len - 1)
            else
                0;
            var end_col = if (timeline_row == end.timeline_row)
                @min(end.column +| 1, cells.len)
            else
                cells.len;
            while (end_col > start_col and cells[end_col - 1].codepoint == ' ')
                end_col -= 1;

            for (cells[start_col..end_col]) |cell| {
                if (cell.width == 0) continue;
                const codepoint: u21 = if (cell.codepoint <= 0x10ffff and
                    !(cell.codepoint >= 0xd800 and cell.codepoint <= 0xdfff))
                    @intCast(cell.codepoint)
                else
                    std.unicode.replacement_character;
                var encoded: [4]u8 = undefined;
                const encoded_len = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
                if (written + encoded_len > destination.len) return written;
                @memcpy(destination[written..][0..encoded_len], encoded[0..encoded_len]);
                written += encoded_len;
            }
            if (timeline_row != end.timeline_row) {
                if (written == destination.len) return written;
                destination[written] = '\n';
                written += 1;
            }
        }
        return written;
    }

    fn selectionPointBefore(a: SelectionPoint, b: SelectionPoint) bool {
        return a.timeline_row < b.timeline_row or
            (a.timeline_row == b.timeline_row and a.column <= b.column);
    }

    /// Center a retained timeline row when possible. The viewport can move
    /// only through history, so matches in the newest half-screen naturally
    /// remain in the live viewport.
    pub fn revealTimelineRow(self: *Screen, timeline_index: usize) bool {
        const total = self.history_len + self.rows;
        if (timeline_index >= total) return false;
        const centered_top = timeline_index - @min(timeline_index, self.rows / 2);
        const desired_top = @min(centered_top, self.history_len);
        const desired_offset = self.history_len - desired_top;
        if (desired_offset == self.view_offset) return false;
        self.view_offset = desired_offset;
        return true;
    }

    pub fn returnToLive(self: *Screen) bool {
        if (self.view_offset == 0) return false;
        self.view_offset = 0;
        return true;
    }

    fn nextEpoch(self: *Screen) u64 {
        self.epoch +%= 1;
        if (self.epoch == 0) self.epoch = 1;
        return self.epoch;
    }

    fn markRow(self: *Screen, logical_row: usize) void {
        const epoch = self.nextEpoch();
        self.row_generations[self.physicalRow(logical_row)] = epoch;
    }

    fn markAll(self: *Screen) void {
        const epoch = self.nextEpoch();
        @memset(self.row_generations, epoch);
    }

    fn markView(self: *Screen) void {
        const epoch = self.nextEpoch();
        for (0..self.rows) |row_index| {
            self.row_generations[self.physicalViewRow(row_index)] = epoch;
        }
    }

    fn styledBlank(self: *const Screen) Cell {
        return .{ .style_id = self.active_style_id };
    }

    fn normalizeCells(cells: []Cell) void {
        var column: usize = 0;
        while (column < cells.len) {
            if (cells[column].width == 2) {
                if (column + 1 < cells.len and cells[column + 1].width == 0) {
                    column += 2;
                    continue;
                }
                cells[column].codepoint = 0xfffd;
                cells[column].width = 1;
            } else if (cells[column].width == 0) {
                cells[column].codepoint = ' ';
                cells[column].width = 1;
                cells[column].flags = 0;
            } else {
                cells[column].width = 1;
            }
            column += 1;
        }
    }

    fn clearWideGlyph(cells: []Cell, column: usize, blank: Cell) void {
        if (cells[column].width == 2) {
            cells[column] = blank;
            if (column + 1 < cells.len and cells[column + 1].width == 0)
                cells[column + 1] = blank;
        } else if (cells[column].width == 0) {
            cells[column] = blank;
            if (column != 0 and cells[column - 1].width == 2)
                cells[column - 1] = blank;
        }
    }

    pub fn styleCount(self: *const Screen) u16 {
        return self.style_count;
    }

    pub fn style(self: *const Screen, id: u16) Style {
        if (id >= self.style_count) return .default;
        return self.styles[id];
    }

    /// Changes whenever existing style IDs are rebuilt. Consumers that cache
    /// IDs must replay the table before decoding later cells.
    pub fn styleGeneration(self: *const Screen) u64 {
        return self.style_generation;
    }

    /// Returns a stable style ID. The registry is deliberately bounded: if an
    /// application produces pathological style churn, unused IDs are reclaimed
    /// and a fully retained table degrades to the nearest compatible RGB style.
    pub fn setStyle(self: *Screen, value: Style) void {
        self.active_style_id = self.internStyle(value);
    }

    pub fn internStyle(self: *Screen, value: Style) u16 {
        var index: u16 = 0;
        while (index < self.style_count) : (index += 1) {
            if (Style.eql(self.styles[index], value)) {
                return index;
            }
        }

        if (self.style_count >= self.styles.len) {
            self.reclaimUnusedStyles();
            if (self.style_count >= self.styles.len)
                return self.nearestCompatibleStyle(value);
        }
        self.styles[self.style_count] = value;
        const id = self.style_count;
        self.style_count += 1;
        return id;
    }

    pub fn resetStyle(self: *Screen) void {
        self.active_style_id = 0;
    }

    /// Compositor-only full reset. This is called on layout changes, never in
    /// the terminal parsing hot path, and safely reclaims translated style IDs.
    pub fn resetComposition(self: *Screen) void {
        self.style_count = 1;
        self.styles[0] = .default;
        self.active_style_id = 0;
        self.bumpStyleGeneration();
        @memset(self.cells, Cell.blank);
        self.markAll();
        self.setCursor(0, 0);
        self.cursor_visible = true;
        self.auto_wrap = true;
    }

    /// Style IDs stay stable until the fixed registry is exhausted. At that
    /// point, reclaim entries no longer referenced by the retained timeline
    /// and remap every cell in place. This is an exceptional cold path; normal
    /// parsing remains allocation-free and does not scan the grid.
    fn reclaimUnusedStyles(self: *Screen) void {
        var referenced = @as([max_styles]bool, @splat(false));
        referenced[0] = true;
        for (0..self.history_len) |row_index| {
            for (self.historyRow(row_index)) |cell| {
                if (cell.style_id < self.style_count)
                    referenced[cell.style_id] = true;
            }
        }
        for (0..self.rows) |row_index| {
            for (self.row(row_index)) |cell| {
                if (cell.style_id < self.style_count)
                    referenced[cell.style_id] = true;
            }
        }
        if (self.active_style_id < self.style_count)
            referenced[self.active_style_id] = true;

        var remap = @as([max_styles]u16, @splat(0));
        var next: u16 = 1;
        var old: u16 = 1;
        while (old < self.style_count) : (old += 1) {
            if (!referenced[old]) continue;
            self.styles[next] = self.styles[old];
            remap[old] = next;
            next += 1;
        }
        if (next == self.style_count) return;

        for (self.cells) |*cell| {
            cell.style_id = if (cell.style_id < self.style_count)
                remap[cell.style_id]
            else
                0;
        }
        self.active_style_id = remap[self.active_style_id];
        self.style_count = next;
        self.bumpStyleGeneration();
    }

    /// A retained transcript can legitimately reference every bounded entry.
    /// Preserve attributes and color kinds in that case, choosing the closest
    /// available RGB style instead of visibly collapsing to terminal-default
    /// white.
    fn nearestCompatibleStyle(self: *const Screen, value: Style) u16 {
        var best_id: u16 = 0;
        var best_distance: ?u64 = null;
        var index: u16 = 0;
        while (index < self.style_count) : (index += 1) {
            const candidate = self.styles[index];
            if (candidate.attributes != value.attributes or
                candidate.underline_style != value.underline_style)
                continue;
            const foreground_distance = colorDistance(candidate.foreground, value.foreground) orelse
                continue;
            const background_distance = colorDistance(candidate.background, value.background) orelse
                continue;
            const distance = foreground_distance + background_distance;
            if (best_distance == null or distance < best_distance.?) {
                best_id = index;
                best_distance = distance;
            }
        }
        if (best_distance != null) return best_id;

        // A saturated table can contain no entry with the same combination
        // of attributes and foreground/background color kinds. Returning the
        // initialized ID zero in that case turns an otherwise valid truecolor
        // cell into the host terminal's default foreground (commonly white).
        // Keep that last-resort degradation bounded and visible by choosing
        // the nearest non-default style instead. Exact attribute and color-
        // kind matches above retain priority and remain the normal fallback.
        return self.nearestStyle(value);
    }

    fn nearestStyle(self: *const Screen, value: Style) u16 {
        if (self.style_count <= 1) return 0;

        const max_rgb_distance: u64 = 3 * 255 * 255;
        const color_kind_penalty: u64 = max_rgb_distance + 1;
        const attribute_penalty: u64 = color_kind_penalty * 3;
        var best_id: u16 = 1;
        var best_distance: ?u64 = null;
        var index: u16 = 1;
        while (index < self.style_count) : (index += 1) {
            const candidate = self.styles[index];
            const attribute_difference: u64 = @intCast(@popCount(
                candidate.attributes ^ value.attributes,
            ));
            const underline_difference: u64 = @intFromBool(
                candidate.underline_style != value.underline_style,
            );
            const distance = relaxedColorDistance(
                candidate.foreground,
                value.foreground,
                color_kind_penalty,
            ) + relaxedColorDistance(
                candidate.background,
                value.background,
                color_kind_penalty,
            ) + (attribute_difference + underline_difference) * attribute_penalty;
            if (best_distance == null or distance < best_distance.?) {
                best_id = index;
                best_distance = distance;
            }
        }
        return best_id;
    }

    fn colorDistance(a: Color, b: Color) ?u64 {
        if (Color.eql(a, b)) return 0;
        if (a.kind() != .rgb or b.kind() != .rgb) return null;
        const a_rgb = a.rgbValue();
        const b_rgb = b.rgbValue();
        return channelDistance(@truncate(a_rgb >> 16), @truncate(b_rgb >> 16)) +
            channelDistance(@truncate(a_rgb >> 8), @truncate(b_rgb >> 8)) +
            channelDistance(@truncate(a_rgb), @truncate(b_rgb));
    }

    fn relaxedColorDistance(a: Color, b: Color, kind_penalty: u64) u64 {
        return colorDistance(a, b) orelse kind_penalty;
    }

    fn channelDistance(a: u8, b: u8) u64 {
        const delta: u16 = if (a >= b) a - b else b - a;
        return @as(u64, delta) * delta;
    }

    fn bumpStyleGeneration(self: *Screen) void {
        self.style_generation +%= 1;
        if (self.style_generation == 0) self.style_generation = 1;
    }

    pub fn clearRowSegment(
        self: *Screen,
        row_index: usize,
        column: usize,
        length: usize,
    ) void {
        if (row_index >= self.rows or column >= self.cols or length == 0) return;
        const amount = @min(length, self.cols - column);
        const destination = self.mutableRow(row_index)[column..][0..amount];
        var changed = false;
        for (destination) |cell| {
            if (!Cell.eql(cell, Cell.blank)) {
                changed = true;
                break;
            }
        }
        if (!changed) return;
        @memset(destination, Cell.blank);
        normalizeCells(self.mutableRow(row_index));
        self.markRow(row_index);
    }

    /// Copies one pane row into a composed screen while translating pane-local
    /// style IDs into the compositor's bounded registry. One destination row
    /// generation is advanced at most once.
    pub fn copyRowSegment(
        self: *Screen,
        destination_row: usize,
        destination_col: usize,
        source: *const Screen,
        source_row: usize,
        use_view: bool,
        max_length: usize,
    ) void {
        if (destination_row >= self.rows or destination_col >= self.cols or
            source_row >= source.rows or max_length == 0) return;
        const source_cells = if (use_view)
            source.viewRow(source_row)
        else
            source.row(source_row);
        const amount = @min(max_length, @min(source_cells.len, self.cols - destination_col));
        const destination = self.mutableRow(destination_row)[destination_col..][0..amount];
        var changed = false;
        for (source_cells[0..amount], destination) |source_cell, *destination_cell| {
            var translated = source_cell;
            translated.style_id = self.internStyle(source.style(source_cell.style_id));
            if (!Cell.eql(destination_cell.*, translated)) {
                destination_cell.* = translated;
                changed = true;
            }
        }
        if (changed) self.markRow(destination_row);
    }

    pub fn setComposedCell(
        self: *Screen,
        row_index: usize,
        column: usize,
        value: Cell,
        cell_style: Style,
    ) void {
        if (row_index >= self.rows or column >= self.cols) return;
        var translated = value;
        translated.style_id = self.internStyle(cell_style);
        const destination = &self.mutableRow(row_index)[column];
        if (Cell.eql(destination.*, translated)) return;
        if (destination.codepoint != translated.codepoint or
            destination.width != translated.width)
            clearWideGlyph(self.mutableRow(row_index), column, self.styledBlank());
        destination.* = translated;
        self.markRow(row_index);
    }

    pub fn clear(self: *Screen) void {
        for (0..self.rows) |row_index| {
            @memset(self.mutableRow(row_index), self.styledBlank());
            self.markRow(row_index);
        }
        self.wrap_pending = false;
    }

    pub fn setCursor(self: *Screen, row_index: usize, col_index: usize) void {
        self.cursor_row = @min(row_index, self.rows - 1);
        self.cursor_col = @min(col_index, self.cols - 1);
        self.wrap_pending = false;
    }

    pub fn setScrollRegion(self: *Screen, top: usize, bottom: usize) void {
        if (top >= bottom or bottom > self.rows) return;
        self.scroll_top = top;
        self.scroll_bottom = bottom;
        self.setCursor(0, 0);
    }

    pub fn resetScrollRegion(self: *Screen) void {
        self.scroll_top = 0;
        self.scroll_bottom = self.rows;
    }

    pub fn setCursorVisible(self: *Screen, visible: bool) void {
        self.cursor_visible = visible;
    }

    pub fn setAutoWrap(self: *Screen, enabled: bool) void {
        self.auto_wrap = enabled;
        self.wrap_pending = false;
    }

    pub fn moveUp(self: *Screen, amount: usize) void {
        self.cursor_row -|= amount;
        self.wrap_pending = false;
    }

    pub fn moveDown(self: *Screen, amount: usize) void {
        self.cursor_row = @min(self.rows - 1, self.cursor_row +| amount);
        self.wrap_pending = false;
    }

    pub fn moveLeft(self: *Screen, amount: usize) void {
        self.cursor_col -|= amount;
        self.wrap_pending = false;
    }

    pub fn moveRight(self: *Screen, amount: usize) void {
        self.cursor_col = @min(self.cols - 1, self.cursor_col +| amount);
        self.wrap_pending = false;
    }

    pub fn carriageReturn(self: *Screen) void {
        self.cursor_col = 0;
        self.wrap_pending = false;
    }

    pub fn backspace(self: *Screen) void {
        self.wrap_pending = false;
        self.cursor_col -|= 1;
    }

    pub fn tab(self: *Screen) void {
        const next = ((self.cursor_col / 8) + 1) * 8;
        self.cursor_col = @min(self.cols - 1, next);
        self.wrap_pending = false;
    }

    pub fn lineFeed(self: *Screen) void {
        self.wrap_pending = false;
        if (self.cursor_row == self.scroll_bottom - 1) {
            self.scrollRegionUp(self.scroll_top, self.scroll_bottom, 1, true);
        } else if (self.cursor_row + 1 < self.rows) {
            self.cursor_row += 1;
        }
    }

    fn scrollFullScreenUp(self: *Screen) void {
        const viewport_was_live = self.view_offset == 0;
        const viewport_loses_oldest = self.history_len == self.history_rows and
            self.view_offset == self.history_len;
        self.row_origin = (self.row_origin + 1) % self.totalRows();
        self.history_len = @min(self.history_rows, self.history_len +| 1);
        if (self.view_offset != 0)
            self.view_offset = @min(self.history_len, self.view_offset +| 1);
        @memset(self.mutableRow(self.rows - 1), self.styledBlank());
        self.markRow(self.rows - 1);
        if (viewport_was_live or viewport_loses_oldest) self.markView();
    }

    fn scrollTopAnchoredRegionUpOne(self: *Screen, bottom: usize) void {
        self.scrollFullScreenUp();
        if (bottom == self.rows) return;

        var destination_row = self.rows;
        while (destination_row > bottom) {
            destination_row -= 1;
            @memcpy(self.mutableRow(destination_row), self.row(destination_row - 1));
            self.markRow(destination_row);
        }
        @memset(self.mutableRow(bottom - 1), self.styledBlank());
        self.markRow(bottom - 1);
    }

    pub fn reverseIndex(self: *Screen) void {
        self.wrap_pending = false;
        if (self.cursor_row == self.scroll_top) {
            self.scrollRegionDown(self.scroll_top, self.scroll_bottom, 1);
        } else if (self.cursor_row != 0) {
            self.cursor_row -= 1;
        }
    }

    pub fn scrollUp(self: *Screen, amount: usize) void {
        self.scrollRegionUp(self.scroll_top, self.scroll_bottom, amount, true);
    }

    pub fn scrollDown(self: *Screen, amount: usize) void {
        self.scrollRegionDown(self.scroll_top, self.scroll_bottom, amount);
    }

    pub fn insertLines(self: *Screen, amount: usize) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row >= self.scroll_bottom) return;
        self.scrollRegionDown(self.cursor_row, self.scroll_bottom, amount);
    }

    pub fn deleteLines(self: *Screen, amount: usize) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row >= self.scroll_bottom) return;
        self.scrollRegionUp(self.cursor_row, self.scroll_bottom, amount, false);
    }

    fn scrollRegionUp(
        self: *Screen,
        top: usize,
        bottom: usize,
        requested: usize,
        retain_full_screen: bool,
    ) void {
        const amount = @min(requested, bottom - top);
        if (amount == 0) return;
        self.wrap_pending = false;
        if (retain_full_screen and top == 0) {
            for (0..amount) |_| self.scrollTopAnchoredRegionUpOne(bottom);
            return;
        }

        const retained = bottom - top - amount;
        for (0..retained) |offset| {
            const destination_row = top + offset;
            const source_row = destination_row + amount;
            @memcpy(self.mutableRow(destination_row), self.row(source_row));
            self.markRow(destination_row);
        }
        for (bottom - amount..bottom) |row_index| {
            @memset(self.mutableRow(row_index), self.styledBlank());
            self.markRow(row_index);
        }
    }

    fn scrollRegionDown(
        self: *Screen,
        top: usize,
        bottom: usize,
        requested: usize,
    ) void {
        const amount = @min(requested, bottom - top);
        if (amount == 0) return;
        self.wrap_pending = false;
        var destination_row = bottom;
        while (destination_row > top + amount) {
            destination_row -= 1;
            @memcpy(
                self.mutableRow(destination_row),
                self.row(destination_row - amount),
            );
            self.markRow(destination_row);
        }
        for (top..top + amount) |row_index| {
            @memset(self.mutableRow(row_index), self.styledBlank());
            self.markRow(row_index);
        }
    }

    pub fn putCodepoint(self: *Screen, raw_codepoint: u32) void {
        if (self.wrap_pending) {
            self.cursor_col = 0;
            self.lineFeed();
        }

        const valid = raw_codepoint <= 0x10ffff and
            !(raw_codepoint >= 0xd800 and raw_codepoint <= 0xdfff);
        var codepoint: u32 = if (valid) raw_codepoint else 0xfffd;
        var width = display_width.codepointWidth(codepoint);
        if (width == 0) return;
        if (width == 2 and self.cols < 2) {
            codepoint = 0xfffd;
            width = 1;
        } else if (width == 2 and self.cursor_col + 1 >= self.cols) {
            if (self.auto_wrap) {
                self.cursor_col = 0;
                self.lineFeed();
            } else {
                codepoint = 0xfffd;
                width = 1;
            }
        }

        const line = self.mutableRow(self.cursor_row);
        const blank = self.styledBlank();
        clearWideGlyph(line, self.cursor_col, blank);
        if (width == 2) clearWideGlyph(line, self.cursor_col + 1, blank);
        const replacement: Cell = .{
            .codepoint = codepoint,
            .style_id = self.active_style_id,
            .width = width,
        };
        line[self.cursor_col] = replacement;
        if (width == 2) {
            line[self.cursor_col + 1] = .{
                .style_id = self.active_style_id,
                .width = 0,
            };
        }
        self.markRow(self.cursor_row);

        if (self.cursor_col + width == self.cols and self.auto_wrap) {
            self.cursor_col = self.cols - 1;
            self.wrap_pending = true;
        } else if (self.cursor_col + width < self.cols) {
            self.cursor_col += width;
        } else {
            self.cursor_col = self.cols - 1;
        }
    }

    pub fn insertCharacters(self: *Screen, requested: usize) void {
        const amount = @min(requested, self.cols - self.cursor_col);
        if (amount == 0) return;
        self.wrap_pending = false;
        const line = self.mutableRow(self.cursor_row);
        const retained = self.cols - self.cursor_col - amount;
        std.mem.copyBackwards(
            Cell,
            line[self.cursor_col + amount ..][0..retained],
            line[self.cursor_col..][0..retained],
        );
        @memset(line[self.cursor_col..][0..amount], self.styledBlank());
        normalizeCells(line);
        self.markRow(self.cursor_row);
    }

    pub fn deleteCharacters(self: *Screen, requested: usize) void {
        const amount = @min(requested, self.cols - self.cursor_col);
        if (amount == 0) return;
        self.wrap_pending = false;
        const line = self.mutableRow(self.cursor_row);
        const retained = self.cols - self.cursor_col - amount;
        std.mem.copyForwards(
            Cell,
            line[self.cursor_col..][0..retained],
            line[self.cursor_col + amount ..][0..retained],
        );
        @memset(line[self.cols - amount ..], self.styledBlank());
        normalizeCells(line);
        self.markRow(self.cursor_row);
    }

    pub fn eraseCharacters(self: *Screen, requested: usize) void {
        const amount = @min(requested, self.cols - self.cursor_col);
        if (amount == 0) return;
        self.wrap_pending = false;
        @memset(
            self.mutableRow(self.cursor_row)[self.cursor_col..][0..amount],
            self.styledBlank(),
        );
        normalizeCells(self.mutableRow(self.cursor_row));
        self.markRow(self.cursor_row);
    }

    pub fn eraseLine(self: *Screen, mode: u16) void {
        const line = self.mutableRow(self.cursor_row);
        const blank = self.styledBlank();
        switch (mode) {
            0 => @memset(line[self.cursor_col..], blank),
            1 => @memset(line[0 .. self.cursor_col + 1], blank),
            2 => @memset(line, blank),
            else => return,
        }
        normalizeCells(line);
        self.markRow(self.cursor_row);
    }

    pub fn eraseDisplay(self: *Screen, mode: u16) void {
        switch (mode) {
            0 => {
                self.eraseLine(0);
                var row_index = self.cursor_row + 1;
                while (row_index < self.rows) : (row_index += 1) {
                    @memset(self.mutableRow(row_index), self.styledBlank());
                    self.markRow(row_index);
                }
            },
            1 => {
                var row_index: usize = 0;
                while (row_index < self.cursor_row) : (row_index += 1) {
                    @memset(self.mutableRow(row_index), self.styledBlank());
                    self.markRow(row_index);
                }
                self.eraseLine(1);
            },
            2 => self.clear(),
            3 => {
                self.history_len = 0;
                self.view_offset = 0;
                self.markAll();
            },
            else => {},
        }
    }
};

test "style registry reclaims unused truecolor churn" {
    var screen = try Screen.initCompositor(std.testing.allocator, 2, 1);
    defer screen.deinit();

    const initial_generation = screen.styleGeneration();
    for (0..max_styles - 1) |raw| {
        const style_value: Style = .{ .foreground = .rgb(
            @truncate(raw >> 8),
            @truncate(raw),
            0,
        ) };
        try std.testing.expect(screen.internStyle(style_value) != 0);
    }
    try std.testing.expectEqual(@as(u16, max_styles), screen.styleCount());

    const target: Style = .{ .foreground = .rgb(255, 255, 255) };
    const target_id = screen.internStyle(target);
    try std.testing.expectEqual(@as(u16, 1), target_id);
    try std.testing.expectEqual(@as(u16, 2), screen.styleCount());
    try std.testing.expect(Style.eql(target, screen.style(target_id)));
    try std.testing.expect(screen.styleGeneration() != initial_generation);
}

test "style reclamation remaps retained cells without changing appearance" {
    var screen = try Screen.initCompositor(std.testing.allocator, 1, 1);
    defer screen.deinit();

    for (0..200) |raw| {
        _ = screen.internStyle(.{ .foreground = .rgb(0, @truncate(raw), 0) });
    }
    const retained: Style = .{ .foreground = .rgb(200, 0, 1) };
    screen.setStyle(retained);
    screen.putCodepoint('X');
    var raw: usize = 0;
    while (screen.styleCount() < max_styles) : (raw += 1) {
        _ = screen.internStyle(.{ .foreground = .rgb(
            @truncate(raw >> 8),
            @truncate(raw),
            2,
        ) });
    }

    const target: Style = .{ .foreground = .rgb(9, 9, 9) };
    const target_id = screen.internStyle(target);
    try std.testing.expectEqual(@as(u16, 2), target_id);
    try std.testing.expectEqual(@as(u16, 1), screen.row(0)[0].style_id);
    try std.testing.expect(Style.eql(retained, screen.style(screen.row(0)[0].style_id)));
    try std.testing.expect(Style.eql(target, screen.style(target_id)));
}

test "full retained style registry uses the nearest compatible RGB color" {
    var screen = try Screen.initCompositor(std.testing.allocator, max_styles - 1, 1);
    defer screen.deinit();

    for (0..max_styles - 1) |raw| {
        screen.setStyle(.{ .foreground = .rgb(
            @truncate(raw >> 8),
            @truncate(raw),
            0,
        ) });
        screen.putCodepoint('X');
    }
    try std.testing.expectEqual(@as(u16, max_styles), screen.styleCount());

    const nearest = screen.internStyle(.{ .foreground = .rgb(1, 254, 1) });
    try std.testing.expectEqual(@as(u16, max_styles - 1), nearest);
    try std.testing.expectEqual(
        @as(u24, 0x01fe00),
        screen.style(nearest).foreground.rgbValue(),
    );
}

test "full style registry never collapses an unmatched RGB gradient to defaults" {
    var screen = try Screen.initCompositor(std.testing.allocator, max_styles - 1, 1);
    defer screen.deinit();

    // Retain a full table whose background kind is incompatible with the new
    // gradient style. The strict nearest-compatible search has no candidate,
    // but the visible foreground ramp still provides a useful approximation.
    for (0..max_styles - 1) |raw| {
        screen.setStyle(.{
            .foreground = .rgb(
                @truncate(raw >> 8),
                @truncate(raw),
                0,
            ),
            .background = .indexed(0),
        });
        screen.putCodepoint('X');
    }
    try std.testing.expectEqual(@as(u16, max_styles), screen.styleCount());

    const target: Style = .{ .foreground = .rgb(1, 254, 1) };
    const nearest = screen.internStyle(target);
    try std.testing.expect(nearest != 0);
    try std.testing.expectEqual(Color.Kind.rgb, screen.style(nearest).foreground.kind());
    try std.testing.expectEqual(
        @as(u24, 0x01fe00),
        screen.style(nearest).foreground.rgbValue(),
    );
}

test "full style registry keeps compatible attributes ahead of relaxed fallback" {
    var screen = try Screen.initCompositor(std.testing.allocator, max_styles - 1, 1);
    defer screen.deinit();

    const compatible: Style = .{
        .foreground = .rgb(200, 0, 0),
        .attributes = terminal_style.Attribute.bold,
    };
    screen.setStyle(compatible);
    screen.putCodepoint('X');
    for (1..max_styles - 1) |raw| {
        screen.setStyle(.{
            .foreground = .rgb(
                @truncate(raw >> 8),
                @truncate(raw),
                0,
            ),
        });
        screen.putCodepoint('X');
    }
    try std.testing.expectEqual(@as(u16, max_styles), screen.styleCount());

    // A non-bold entry is much closer in RGB space, but the original strict
    // fallback must continue preserving the requested attribute set.
    const target: Style = .{
        .foreground = .rgb(1, 253, 1),
        .attributes = terminal_style.Attribute.bold,
    };
    const nearest = screen.internStyle(target);
    try std.testing.expectEqual(@as(u16, 1), nearest);
    try std.testing.expect(Style.eql(compatible, screen.style(nearest)));
}

test "scrolling rotates rows instead of copying the grid" {
    var screen = try Screen.init(std.testing.allocator, 3, 2);
    defer screen.deinit();

    screen.putCodepoint('a');
    screen.carriageReturn();
    screen.lineFeed();
    screen.putCodepoint('b');
    screen.lineFeed();

    try std.testing.expectEqual(@as(u32, 'b'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, ' '), screen.row(1)[0].codepoint);
}

test "wide codepoints use two cells and wrap before the right edge" {
    display_width.initLocale();
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 4, 2, 0, false);
    defer screen.deinit();

    for ("abc") |value| screen.putCodepoint(value);
    screen.putCodepoint(0x754c);

    try std.testing.expectEqual(@as(u32, ' '), screen.row(0)[3].codepoint);
    try std.testing.expectEqual(@as(u32, 0x754c), screen.row(1)[0].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.row(1)[0].width);
    try std.testing.expectEqual(@as(u8, 0), screen.row(1)[1].width);
    try std.testing.expectEqual(@as(usize, 2), screen.cursor_col);

    screen.setCursor(1, 1);
    screen.putCodepoint('x');
    try std.testing.expectEqual(@as(u32, ' '), screen.row(1)[0].codepoint);
    try std.testing.expectEqual(@as(u8, 1), screen.row(1)[0].width);
    try std.testing.expectEqual(@as(u32, 'x'), screen.row(1)[1].codepoint);
}

test "combining codepoints do not advance the retained cursor" {
    display_width.initLocale();
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 4, 1, 0, false);
    defer screen.deinit();

    screen.putCodepoint('a');
    screen.putCodepoint(0x0301);
    screen.putCodepoint('b');

    try std.testing.expectEqual(@as(usize, 2), screen.cursor_col);
    try std.testing.expectEqual(@as(u32, 'a'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'b'), screen.row(0)[1].codepoint);
}

test "top anchored partial scrolling retains history and fixed rows" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 2, 5, 4, true);
    defer screen.deinit();
    for ("ABCDE", 0..) |value, row_index| {
        screen.setCursor(row_index, 0);
        screen.putCodepoint(value);
    }

    screen.setScrollRegion(0, 3);
    screen.setCursor(2, 0);
    screen.lineFeed();

    try std.testing.expectEqual(@as(usize, 1), screen.scrollbackLen());
    for ("BC DE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
    try std.testing.expect(screen.scrollViewUp(1));
    for ("ABC D", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.viewRow(row_index)[0].codepoint);

    _ = screen.returnToLive();
    screen.scrollUp(2);
    try std.testing.expectEqual(@as(usize, 3), screen.scrollbackLen());
    for ("   DE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
    try std.testing.expect(screen.scrollViewUp(3));
    for ("ABC  ", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.viewRow(row_index)[0].codepoint);
}

test "alternate screen does not retain top anchored partial scrolling" {
    var screen = try Screen.initAlternate(std.testing.allocator, 2, 5);
    defer screen.deinit();
    for ("ABCDE", 0..) |value, row_index| {
        screen.setCursor(row_index, 0);
        screen.putCodepoint(value);
    }

    screen.setScrollRegion(0, 3);
    screen.setCursor(2, 0);
    screen.lineFeed();

    try std.testing.expectEqual(@as(usize, 0), screen.scrollbackLen());
    try std.testing.expect(!screen.scrollViewUp(1));
    for ("BC DE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
}

test "character editing shifts cells and fills with the active style" {
    var screen = try Screen.init(std.testing.allocator, 6, 1);
    defer screen.deinit();
    for ("abcdef") |byte| screen.putCodepoint(byte);

    screen.setStyle(.{ .background = .indexed(4) });
    screen.setCursor(0, 2);
    screen.insertCharacters(2);
    for ("ab  cd", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(0)[column].codepoint);
    try std.testing.expect(screen.row(0)[2].style_id != 0);
    try std.testing.expect(screen.row(0)[3].style_id != 0);

    screen.deleteCharacters(2);
    for ("abcd  ", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(0)[column].codepoint);
    try std.testing.expect(screen.row(0)[4].style_id != 0);
    try std.testing.expect(screen.row(0)[5].style_id != 0);
}

test "line editing stays inside the scrolling region" {
    var screen = try Screen.init(std.testing.allocator, 2, 5);
    defer screen.deinit();
    for ("ABCDE", 0..) |byte, row_index| {
        screen.setCursor(row_index, 0);
        screen.putCodepoint(byte);
    }

    screen.setScrollRegion(1, 4);
    screen.setCursor(2, 0);
    screen.insertLines(1);
    for ("AB CE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);

    screen.setCursor(1, 0);
    screen.deleteLines(2);
    for ("AC  E", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
}

test "index and reverse index scroll only at region margins" {
    var screen = try Screen.init(std.testing.allocator, 2, 5);
    defer screen.deinit();
    for ("ABCDE", 0..) |byte, row_index| {
        screen.setCursor(row_index, 0);
        screen.putCodepoint(byte);
    }

    screen.setScrollRegion(1, 4);
    screen.setCursor(3, 0);
    screen.lineFeed();
    for ("ACD E", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
    try std.testing.expectEqual(@as(usize, 0), screen.scrollbackLen());
    try std.testing.expectEqual(@as(usize, 3), screen.cursor_row);

    screen.setCursor(1, 0);
    screen.reverseIndex();
    for ("A CDE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
    try std.testing.expectEqual(@as(usize, 1), screen.cursor_row);
}

test "resize preserves visible cells and invalidates every row" {
    var screen = try Screen.init(std.testing.allocator, 3, 2);
    defer screen.deinit();

    screen.putCodepoint('a');
    screen.setCursor(1, 2);
    screen.putCodepoint('z');
    const old_generation = screen.rowGeneration(0);

    try screen.resize(5, 3);

    try std.testing.expectEqual(@as(u32, 'a'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'z'), screen.row(1)[2].codepoint);
    try std.testing.expectEqual(@as(u32, ' '), screen.row(2)[4].codepoint);
    try std.testing.expect(screen.rowGeneration(0) != old_generation);
    try std.testing.expectEqual(@as(usize, 2), screen.cursor_col);
    try std.testing.expectEqual(@as(usize, 1), screen.cursor_row);
}

test "timeline selections serialize UTF-8 and trim terminal padding" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 6, 2, 2, true);
    defer screen.deinit();
    for ("hello") |byte| screen.putCodepoint(byte);
    screen.carriageReturn();
    screen.lineFeed();
    for ("world") |byte| screen.putCodepoint(byte);

    var output: [32]u8 = undefined;
    const len = screen.writeTimelineSelection(
        &output,
        .{ .timeline_row = 0, .column = 1 },
        .{ .timeline_row = 1, .column = 5 },
    );
    try std.testing.expectEqualStrings("ello\nworld", output[0..len]);

    screen.setCursor(1, 0);
    screen.putCodepoint(0x20ac);
    const unicode_len = screen.writeTimelineSelection(
        &output,
        .{ .timeline_row = 1, .column = 0 },
        .{ .timeline_row = 1, .column = 0 },
    );
    try std.testing.expectEqualStrings("€", output[0..unicode_len]);
    try std.testing.expectEqual(
        @as(usize, 0),
        screen.writeTimelineSelection(
            output[0..2],
            .{ .timeline_row = 1, .column = 0 },
            .{ .timeline_row = 1, .column = 0 },
        ),
    );
}

test "scrollback retains a bounded viewport and follows new output while paused" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 2, 2, 2, true);
    defer screen.deinit();

    for ("ABCD") |value| {
        screen.putCodepoint(value);
        screen.carriageReturn();
        screen.lineFeed();
    }
    try std.testing.expectEqual(@as(usize, 2), screen.scrollbackLen());
    try std.testing.expect(screen.scrollViewUp(1));
    try std.testing.expectEqual(@as(u32, 'C'), screen.viewRow(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'D'), screen.viewRow(1)[0].codepoint);
    try std.testing.expect(screen.scrollViewUp(1));
    try std.testing.expectEqual(@as(u32, 'B'), screen.viewRow(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'C'), screen.viewRow(1)[0].codepoint);

    try std.testing.expect(screen.scrollViewDown(1));
    screen.putCodepoint('E');
    screen.carriageReturn();
    screen.lineFeed();
    try std.testing.expectEqual(@as(usize, 2), screen.viewOffset());
    try std.testing.expectEqual(@as(u32, 'C'), screen.viewRow(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'D'), screen.viewRow(1)[0].codepoint);

    try std.testing.expect(screen.returnToLive());
    try std.testing.expectEqual(@as(u32, 'E'), screen.viewRow(0)[0].codepoint);
}

test "scrollback text search walks retained and live rows" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 10, 2, 4, true);
    defer screen.deinit();

    for ("alpha") |value| screen.putCodepoint(value);
    screen.carriageReturn();
    screen.lineFeed();
    for ("beta old") |value| screen.putCodepoint(value);
    screen.carriageReturn();
    screen.lineFeed();
    for ("other") |value| screen.putCodepoint(value);
    screen.carriageReturn();
    screen.lineFeed();
    for ("beta new") |value| screen.putCodepoint(value);

    const newest = screen.findTextBackward("beta", null).?;
    const older = screen.findTextBackward("beta", newest).?;
    try std.testing.expect(older.timeline_row < newest.timeline_row);
    try std.testing.expect(std.meta.eql(newest, screen.findTextForward("beta", older).?));
    try std.testing.expectEqual(null, screen.findTextBackward("missing", null));
    try std.testing.expect(screen.revealTimelineRow(older.timeline_row));
    try std.testing.expect(screen.viewOffset() != 0);
}

test "resize retains the newest scrollback rows" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 2, 2, 3, true);
    defer screen.deinit();
    for ("ABC") |value| {
        screen.putCodepoint(value);
        screen.carriageReturn();
        screen.lineFeed();
    }
    try screen.resize(1, 3);
    try std.testing.expectEqual(@as(usize, 2), screen.scrollbackLen());
    try std.testing.expect(screen.scrollViewUp(2));
    try std.testing.expectEqual(@as(u32, 'A'), screen.viewRow(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'B'), screen.viewRow(1)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'C'), screen.viewRow(2)[0].codepoint);
}

test "clearing the live display does not erase retained history" {
    var screen = try Screen.initWithHistoryRows(std.testing.allocator, 2, 2, 2, true);
    defer screen.deinit();
    for ("AB") |value| {
        screen.putCodepoint(value);
        screen.carriageReturn();
        screen.lineFeed();
    }
    screen.clear();
    try std.testing.expect(screen.scrollViewUp(1));
    try std.testing.expectEqual(@as(u32, 'A'), screen.viewRow(0)[0].codepoint);
}
