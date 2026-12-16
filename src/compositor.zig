//! Damage-aware flattening of pane-local retained screens into one session
//! screen. IPC stays ignorant of layout structure and keeps its row protocol.

const std = @import("std");
const config = @import("config.zig");
const model = @import("model.zig");
const terminal = @import("terminal.zig");

/// nf-oct-terminal. Kept as a codepoint so frame drawing remains allocation-free.
const pane_title_icon: u32 = 0xf489;
pub const pane_zoom_icon: u32 = 0xf0eff; // nf-md-fullscreen

pub const Compositor = struct {
    screen: terminal.Screen,
    pane_frames: config.PaneFrames,
    layout_dirty: bool = true,

    pub fn init(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        pane_frames: config.PaneFrames,
    ) !Compositor {
        return .{
            .screen = try terminal.Screen.initCompositor(allocator, cols, rows),
            .pane_frames = pane_frames,
        };
    }

    pub fn deinit(self: *Compositor) void {
        self.screen.deinit();
        self.* = undefined;
    }

    pub fn resize(self: *Compositor, cols: usize, rows: usize) !void {
        try self.screen.resize(cols, rows);
        self.layout_dirty = true;
    }

    pub fn invalidateLayout(self: *Compositor) void {
        self.layout_dirty = true;
    }

    pub fn styleEpoch(self: *const Compositor) u64 {
        return self.screen.styleGeneration();
    }

    pub fn compose(self: *Compositor, session: *model.Session, layout: *const model.Layout) void {
        const zoomed_pane = session.zoomedPane();
        const frame = if (zoomed_pane) |pane_id|
            self.zoomFrame(pane_id, self.screen.cols, self.screen.rows)
        else
            self.layoutFrame(layout, self.screen.cols, self.screen.rows);
        const popup_frame: model.LayoutFrame = if (zoomed_pane != null)
            .{}
        else
            self.popupFrame(
                session.activePopups(),
                session.activePopupGeometries(),
                session.activePopup(),
                self.screen.cols,
                self.screen.rows,
            );
        const focused_pane = session.focusedPane() orelse layout.focused();
        var base_frame_dirty = self.layout_dirty;
        if (self.pane_frames == .full and !base_frame_dirty) {
            for (frame.placementSlice()) |placement| {
                const pane = session.pane(placement.pane_id) orelse continue;
                if (pane.frameMetadataDirty()) {
                    base_frame_dirty = true;
                    break;
                }
            }
        }
        var popup_frame_dirty = @as([model.max_popups_per_tab]bool, @splat(false));
        for (popup_frame.placementSlice(), 0..) |placement, index| {
            const pane = session.pane(placement.pane_id) orelse continue;
            popup_frame_dirty[index] = self.layout_dirty or pane.frameMetadataDirty();
        }
        if (self.layout_dirty) {
            self.screen.resetComposition();
            for (session.panes.items) |*pane| pane.invalidateComposition();
        }

        for (frame.placementSlice()) |placement| {
            const content = if (zoomed_pane != null)
                self.zoomContentRect(placement.rect)
            else
                self.paneContentRect(placement.rect);
            self.composePlacement(
                session,
                placement,
                content,
                &popup_frame,
                0,
                &popup_frame_dirty,
            );
        }

        if (base_frame_dirty) {
            if (zoomed_pane != null)
                self.drawFrames(&frame, session, focused_pane)
            else switch (self.pane_frames) {
                .full => self.drawFrames(&frame, session, focused_pane),
                .dividers => self.drawDividers(&frame),
            }
            // Base borders are drawn after tiled content and may cross a
            // popup. Rebuild each bounded overlay before presenting the row.
            self.invalidatePopups(session, &popup_frame, 0, &popup_frame_dirty);
        }

        for (popup_frame.placementSlice(), 0..) |placement, index| {
            self.composePlacement(
                session,
                placement,
                self.popupContentRect(placement.rect),
                &popup_frame,
                index + 1,
                &popup_frame_dirty,
            );
            if (popup_frame_dirty[index]) {
                self.drawFrame(placement, session, focused_pane);
                // A lower popup's frame can cross all parts of a higher one.
                self.invalidatePopups(
                    session,
                    &popup_frame,
                    index + 1,
                    &popup_frame_dirty,
                );
            }
        }

        self.screen.setCursorVisible(false);
        if (focused_pane) |focused_id| {
            const popup_placement = popup_frame.placement(focused_id);
            const tiled_placement = frame.placement(focused_id);
            if (popup_placement orelse tiled_placement) |placement| {
                const content = if (zoomed_pane != null)
                    self.zoomContentRect(placement.rect)
                else if (popup_placement != null)
                    self.popupContentRect(placement.rect)
                else
                    self.paneContentRect(placement.rect);
                if (content.width != 0 and content.height != 0) {
                    if (session.pane(focused_id)) |pane| {
                        if (pane.screen.viewOffset() == 0) {
                            self.screen.setCursor(
                                content.y + @min(pane.screen.cursor_row, content.height - 1),
                                content.x + @min(pane.screen.cursor_col, content.width - 1),
                            );
                            self.screen.setCursorVisible(pane.screen.cursor_visible);
                        }
                    }
                }
            }
        }
        self.layout_dirty = false;
    }

    pub fn paneContentRect(self: *const Compositor, rect: model.Rect) model.Rect {
        if (self.pane_frames != .full or rect.width < 3 or rect.height < 3) return rect;
        return .{
            .x = rect.x + 1,
            .y = rect.y + 1,
            .width = rect.width - 2,
            .height = rect.height - 2,
        };
    }

    pub fn popupContentRect(_: *const Compositor, rect: model.Rect) model.Rect {
        if (rect.width < 3 or rect.height < 3) return rect;
        return .{
            .x = rect.x + 1,
            .y = rect.y + 1,
            .width = rect.width - 2,
            .height = rect.height - 2,
        };
    }

    pub fn zoomContentRect(self: *const Compositor, rect: model.Rect) model.Rect {
        return self.popupContentRect(rect);
    }

    pub fn layoutFrame(
        self: *const Compositor,
        layout: *const model.Layout,
        cols: usize,
        rows: usize,
    ) model.LayoutFrame {
        return layout.frameWithGap(
            cols,
            rows,
            self.layoutGap(),
        );
    }

    pub fn zoomFrame(
        _: *const Compositor,
        pane_id: model.PaneId,
        cols: usize,
        rows: usize,
    ) model.LayoutFrame {
        var result: model.LayoutFrame = .{};
        if (cols == 0 or rows == 0) return result;
        result.placements[0] = .{
            .pane_id = pane_id,
            .rect = .{ .x = 0, .y = 0, .width = cols, .height = rows },
        };
        result.placement_count = 1;
        return result;
    }

    pub fn layoutGap(self: *const Compositor) usize {
        return if (self.pane_frames == .full) 0 else 1;
    }

    pub fn popupFrame(
        _: *const Compositor,
        popup_ids: []const model.PaneId,
        popup_geometries: []const model.PopupGeometry,
        focused_popup: ?model.PaneId,
        cols: usize,
        rows: usize,
    ) model.LayoutFrame {
        var result: model.LayoutFrame = .{};
        if (popup_ids.len == 0 or cols == 0 or rows == 0) return result;
        std.debug.assert(popup_ids.len <= model.max_popups_per_tab);
        std.debug.assert(popup_geometries.len == popup_ids.len);

        // Geometry follows stable creation slots. Draw non-focused popups in
        // creation order, then raise the focused popup without moving it.
        for (0..2) |pass| {
            for (popup_ids, 0..) |pane_id, slot| {
                const focused = focused_popup == pane_id;
                if ((pass == 0 and focused) or (pass == 1 and !focused)) continue;
                result.placements[result.placement_count] = .{
                    .pane_id = pane_id,
                    .rect = popupRect(popup_geometries[slot], slot, cols, rows),
                };
                result.placement_count += 1;
            }
        }
        return result;
    }

    fn popupRect(
        geometry: model.PopupGeometry,
        slot: usize,
        cols: usize,
        rows: usize,
    ) model.Rect {
        if (!geometry.customized) {
            // Start compact and centered. Floating panes are inexpensive to
            // enlarge with a border drag, while a smaller default leaves the
            // tiled workspace legible underneath.
            const width = if (cols >= 30) @max(@as(usize, 20), cols / 2) else cols;
            const height = if (rows >= 12) @max(@as(usize, 8), rows / 2) else rows;
            const remaining_x = cols - width;
            const remaining_y = rows - height;
            return .{
                .x = @min(remaining_x / 2 + 2 * slot, remaining_x),
                .y = @min(remaining_y / 2 + slot, remaining_y),
                .width = width,
                .height = height,
            };
        }

        const minimum_width = @min(@as(usize, 3), cols);
        const minimum_height = @min(@as(usize, 3), rows);
        const width = std.math.clamp(@as(usize, geometry.width), minimum_width, cols);
        const height = std.math.clamp(@as(usize, geometry.height), minimum_height, rows);
        return .{
            .x = @min(@as(usize, geometry.x), cols - width),
            .y = @min(@as(usize, geometry.y), rows - height),
            .width = width,
            .height = height,
        };
    }

    pub fn minimumSplitSpan(self: *const Compositor) usize {
        return if (self.pane_frames == .full) 6 else 3;
    }

    pub fn minimumPaneSpan(self: *const Compositor) usize {
        return if (self.pane_frames == .full) 3 else 1;
    }

    fn composePlacement(
        self: *Compositor,
        session: *model.Session,
        placement: model.Placement,
        content: model.Rect,
        popup_frame: *const model.LayoutFrame,
        damage_start: usize,
        popup_frame_dirty: *[model.max_popups_per_tab]bool,
    ) void {
        if (content.width == 0 or content.height == 0) return;
        const pane = session.pane(placement.pane_id) orelse return;
        const rows = @min(content.height, pane.screen.rows);
        for (0..rows) |row_index| {
            const generation = pane.screen.viewRowGeneration(row_index);
            if (pane.composed_rows[row_index] == generation) continue;
            self.screen.copyRowSegment(
                content.y + row_index,
                content.x,
                &pane.screen,
                row_index,
                true,
                content.width,
            );
            self.highlightSearchMatches(
                pane,
                row_index,
                content.y + row_index,
                content.x,
                content.width,
            );
            self.highlightSelection(
                pane,
                row_index,
                content.y + row_index,
                content.x,
                content.width,
            );
            pane.composed_rows[row_index] = generation;
            self.damagePopupRow(
                session,
                popup_frame,
                damage_start,
                content.y + row_index,
                content.x,
                content.width,
                popup_frame_dirty,
            );
        }
    }

    fn highlightSearchMatches(
        self: *Compositor,
        pane: *const model.Pane,
        source_row: usize,
        destination_row: usize,
        destination_col: usize,
        max_length: usize,
    ) void {
        const query = pane.searchSlice();
        if (query.len == 0) return;
        const source = pane.screen.viewRow(source_row);
        const timeline_row = pane.screen.viewTimelineRow(source_row);
        const current_match = pane.currentSearchMatch();
        const amount = @min(max_length, @min(source.len, self.screen.cols - destination_col));
        if (query.len > amount) return;

        var start: usize = 0;
        while (start + query.len <= amount) : (start += 1) {
            var query_index: usize = 0;
            while (query_index < query.len and
                source[start + query_index].codepoint == query[query_index]) : (query_index += 1)
            {}
            if (query_index != query.len) continue;
            const match_flag = if (current_match) |current|
                if (current.timeline_row == timeline_row and current.column == start)
                    terminal.Cell.Flag.ui_search_current_match
                else
                    terminal.Cell.Flag.ui_search_match
            else
                terminal.Cell.Flag.ui_search_match;
            for (0..query.len) |offset| {
                var cell = source[start + offset];
                cell.flags |= match_flag;
                self.screen.setComposedCell(
                    destination_row,
                    destination_col + start + offset,
                    cell,
                    pane.screen.style(cell.style_id),
                );
            }
        }
    }

    fn highlightSelection(
        self: *Compositor,
        pane: *const model.Pane,
        source_row: usize,
        destination_row: usize,
        destination_col: usize,
        max_length: usize,
    ) void {
        const source = pane.screen.viewRow(source_row);
        const amount = @min(max_length, @min(source.len, self.screen.cols - destination_col));
        for (source[0..amount], 0..) |source_cell, column| {
            if (!pane.selectionContains(source_row, column)) continue;
            var cell = source_cell;
            cell.flags |= terminal.Cell.Flag.ui_selection;
            self.screen.setComposedCell(
                destination_row,
                destination_col + column,
                cell,
                pane.screen.style(cell.style_id),
            );
        }
    }

    fn damagePopupRow(
        self: *const Compositor,
        session: *model.Session,
        popup_frame: *const model.LayoutFrame,
        start: usize,
        row: usize,
        column: usize,
        width: usize,
        popup_frame_dirty: *[model.max_popups_per_tab]bool,
    ) void {
        const end = column + width;
        for (popup_frame.placementSlice()[start..], start..) |placement, index| {
            const rect = placement.rect;
            if (row < rect.y or row >= rect.y + rect.height or
                end <= rect.x or column >= rect.x + rect.width) continue;
            if (rect.width >= 3 and rect.height >= 3) {
                const right = rect.x + rect.width - 1;
                const bottom = rect.y + rect.height - 1;
                const crosses_side = (column <= rect.x and end > rect.x) or
                    (column <= right and end > right);
                if (row == rect.y or row == bottom or crosses_side)
                    popup_frame_dirty[index] = true;
            }
            const content = self.popupContentRect(rect);
            if (row < content.y or row >= content.y + content.height or
                end <= content.x or column >= content.x + content.width) continue;
            const pane = session.pane(placement.pane_id) orelse continue;
            pane.composed_rows[row - content.y] = 0;
        }
    }

    fn invalidatePopups(
        _: *const Compositor,
        session: *model.Session,
        popup_frame: *const model.LayoutFrame,
        start: usize,
        popup_frame_dirty: *[model.max_popups_per_tab]bool,
    ) void {
        for (popup_frame.placementSlice()[start..], start..) |placement, index| {
            if (session.pane(placement.pane_id)) |pane| pane.invalidateComposition();
            popup_frame_dirty[index] = true;
        }
    }

    fn drawFrames(
        self: *Compositor,
        frame: *const model.LayoutFrame,
        session: *model.Session,
        focused_pane: ?model.PaneId,
    ) void {
        for (frame.placementSlice()) |placement|
            self.drawFrame(placement, session, focused_pane);
    }

    fn drawFrame(
        self: *Compositor,
        placement: model.Placement,
        session: *model.Session,
        focused_pane: ?model.PaneId,
    ) void {
        const rect = placement.rect;
        const pane = session.pane(placement.pane_id);
        if (rect.width < 3 or rect.height < 3) {
            if (pane) |value| value.markFrameMetadataComposed();
            return;
        }
        const zoomed = session.zoomedPane() == placement.pane_id;
        const flags = (if (focused_pane == placement.pane_id)
            terminal.Cell.Flag.ui_active_border
        else
            terminal.Cell.Flag.ui_inactive_border) |
            (if (zoomed) terminal.Cell.Flag.ui_pane_zoom else 0);
        const right = rect.x + rect.width - 1;
        const bottom = rect.y + rect.height - 1;

        for (rect.x + 1..right) |column| {
            self.setFrameCell(rect.y, column, 0x2500, flags);
            self.setFrameCell(bottom, column, 0x2500, flags);
        }
        for (rect.y + 1..bottom) |row| {
            self.setFrameCell(row, rect.x, 0x2502, flags);
            self.setFrameCell(row, right, 0x2502, flags);
        }
        self.setFrameCell(rect.y, rect.x, 0x256d, flags);
        self.setFrameCell(rect.y, right, 0x256e, flags);
        self.setFrameCell(bottom, rect.x, 0x2570, flags);
        self.setFrameCell(bottom, right, 0x256f, flags);

        if (pane) |value| {
            self.drawFrameMetadata(
                rect.y,
                rect.x + 1,
                right,
                value,
                flags,
                zoomed,
            );
            value.markFrameMetadataComposed();
        }
    }

    fn drawFrameMetadata(
        self: *Compositor,
        row: usize,
        interior_start: usize,
        interior_end: usize,
        pane: *model.Pane,
        flags: u8,
        zoomed: bool,
    ) void {
        const interior_width = interior_end - interior_start;
        var title_end = interior_end;

        var scroll_buffer: [48]u8 = undefined;
        const total = pane.screen.scrollbackLen();
        const current = @min(pane.screen.viewOffset(), total);
        const scroll_text = std.fmt.bufPrint(
            &scroll_buffer,
            " {d}/{d} ",
            .{ current, total },
        ) catch unreachable;
        if (scroll_text.len <= interior_width) {
            const scroll_start = interior_end - scroll_text.len;
            for (scroll_text, 0..) |byte, column_offset|
                self.setFrameCell(
                    row,
                    scroll_start + column_offset,
                    byte,
                    flags | terminal.Cell.Flag.ui_pane_scrollback,
                );
            // Preserve one horizontal rule cell between the two labels.
            title_end = if (scroll_start > interior_start)
                scroll_start - 1
            else
                interior_start;
        }

        const title = pane.terminalTitle();
        const minimum_title_width: usize = if (zoomed) 3 else 4;
        if ((!zoomed and title.len == 0) or
            title_end - interior_start < minimum_title_width) return;
        const title_flags = flags | terminal.Cell.Flag.ui_pane_title;
        var column = interior_start;
        self.setFrameCell(row, column, ' ', title_flags);
        column += 1;
        self.setFrameCell(
            row,
            column,
            if (zoomed) pane_zoom_icon else pane_title_icon,
            title_flags | terminal.Cell.Flag.ui_pane_scrollback,
        );
        column += 1;
        self.setFrameCell(row, column, ' ', title_flags);
        column += 1;

        var iterator = std.unicode.Utf8View.initUnchecked(title).iterator();
        while (column < title_end) {
            const codepoint = iterator.nextCodepoint() orelse break;
            self.setFrameCell(row, column, codepoint, title_flags);
            column += 1;
        }
        if (column < title_end) self.setFrameCell(row, column, ' ', title_flags);
    }

    fn setFrameCell(
        self: *Compositor,
        row: usize,
        column: usize,
        codepoint: u32,
        flags: u8,
    ) void {
        self.screen.setComposedCell(
            row,
            column,
            .{ .codepoint = codepoint, .flags = flags },
            .default,
        );
    }

    fn drawDividers(self: *Compositor, frame: *const model.LayoutFrame) void {
        for (frame.dividerSlice()) |divider| {
            const codepoint: u32 = if (divider.focused_side) |side|
                switch (divider.axis) {
                    .vertical => if (side == .first) 0x2595 else 0x258f,
                    .horizontal => if (side == .first) 0x2581 else 0x2594,
                }
            else if (divider.axis == .vertical)
                0x2502
            else
                0x2500;
            const flags = if (divider.active)
                terminal.Cell.Flag.ui_active_divider
            else
                terminal.Cell.Flag.ui_inactive_divider;
            for (0..divider.rect.height) |row_offset| {
                for (0..divider.rect.width) |col_offset| {
                    self.screen.setComposedCell(
                        divider.rect.y + row_offset,
                        divider.rect.x + col_offset,
                        .{ .codepoint = codepoint, .flags = flags },
                        .default,
                    );
                }
            }
        }
    }
};

test "compositor translates styles and only revisits damaged pane rows" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(5, 4);
    const second = try session.createPane(4, 4);
    var layout = model.Layout.init(first);
    try layout.split(first, second, .vertical);

    session.pane(first).?.feed("\x1b[31mA");
    session.pane(second).?.feed("B");
    var compositor = try Compositor.init(std.testing.allocator, 10, 4, .dividers);
    defer compositor.deinit();
    compositor.compose(&session, &layout);

    try std.testing.expectEqual(@as(u32, 'A'), compositor.screen.row(0)[0].codepoint);
    try std.testing.expect(compositor.screen.row(0)[0].style_id != 0);
    try std.testing.expectEqual(@as(u32, 0x258f), compositor.screen.row(0)[5].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_active_divider,
        compositor.screen.row(0)[5].flags,
    );
    try std.testing.expectEqual(@as(u32, 'B'), compositor.screen.row(0)[6].codepoint);

    const unchanged_generation = compositor.screen.rowGeneration(0);
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(unchanged_generation, compositor.screen.rowGeneration(0));
    session.pane(second).?.feed("C");
    compositor.compose(&session, &layout);
    try std.testing.expect(compositor.screen.rowGeneration(0) != unchanged_generation);
}

test "compositor style epochs change only when the registry is rebuilt" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(4, 2);
    var layout = model.Layout.init(pane_id);
    var compositor = try Compositor.init(std.testing.allocator, 4, 2, .dividers);
    defer compositor.deinit();

    const initial = compositor.styleEpoch();
    compositor.compose(&session, &layout);
    const composed = compositor.styleEpoch();
    try std.testing.expect(composed != initial);
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(composed, compositor.styleEpoch());
    compositor.invalidateLayout();
    compositor.compose(&session, &layout);
    try std.testing.expect(compositor.styleEpoch() != composed);

    const before_reclamation = compositor.styleEpoch();
    var raw: usize = 0;
    while (compositor.screen.styleCount() < @import("terminal/screen.zig").max_styles) : (raw += 1) {
        _ = compositor.screen.internStyle(.{ .foreground = .rgb(
            @truncate(raw >> 8),
            @truncate(raw),
            1,
        ) });
    }
    _ = compositor.screen.internStyle(.{ .foreground = .rgb(255, 255, 2) });
    try std.testing.expect(compositor.styleEpoch() != before_reclamation);
}

test "compositor renders pane scrollback and hides its live cursor" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(2, 2);
    const pane = session.pane(pane_id).?;
    for ("ABC") |value| {
        pane.feed(&.{value});
        pane.feed("\r\n");
    }
    var layout = model.Layout.init(pane_id);
    var compositor = try Compositor.init(std.testing.allocator, 2, 2, .dividers);
    defer compositor.deinit();
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(@as(u32, 'C'), compositor.screen.row(0)[0].codepoint);
    try std.testing.expect(compositor.screen.cursor_visible);

    try std.testing.expect(pane.scrollUp(1));
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(@as(u32, 'B'), compositor.screen.row(0)[0].codepoint);
    try std.testing.expect(!compositor.screen.cursor_visible);

    const anchored_generation = compositor.screen.rowGeneration(0);
    pane.feed("D\r\n");
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(@as(u32, 'B'), compositor.screen.row(0)[0].codepoint);
    try std.testing.expectEqual(anchored_generation, compositor.screen.rowGeneration(0));
}

test "compositor flags every visible search term and clears highlights" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(12, 2);
    const pane = session.pane(pane_id).?;
    pane.feed("find xx find");
    try std.testing.expect(pane.searchScrollback("find"));

    var layout = model.Layout.init(pane_id);
    var compositor = try Compositor.init(std.testing.allocator, 12, 2, .dividers);
    defer compositor.deinit();
    compositor.compose(&session, &layout);

    const row = compositor.screen.row(0);
    for (0..4) |column|
        try std.testing.expect(row[column].flags & terminal.Cell.Flag.ui_search_match != 0);
    try std.testing.expect(row[4].flags & terminal.Cell.Flag.ui_search_match == 0);
    for (8..12) |column|
        try std.testing.expect(
            row[column].flags & terminal.Cell.Flag.ui_search_current_match != 0,
        );

    try std.testing.expect(pane.searchPrevious());
    compositor.compose(&session, &layout);
    const previous_row = compositor.screen.row(0);
    for (0..4) |column|
        try std.testing.expect(
            previous_row[column].flags & terminal.Cell.Flag.ui_search_current_match != 0,
        );
    for (8..12) |column|
        try std.testing.expect(
            previous_row[column].flags & terminal.Cell.Flag.ui_search_match != 0,
        );

    try std.testing.expect(pane.clearSearch());
    compositor.compose(&session, &layout);
    for (compositor.screen.row(0)) |cell| {
        try std.testing.expect(cell.flags & terminal.Cell.Flag.ui_search_match == 0);
        try std.testing.expect(cell.flags & terminal.Cell.Flag.ui_search_current_match == 0);
    }
}

test "compositor flags a native selection without changing pane cells" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(6, 2);
    const pane = session.pane(pane_id).?;
    pane.feed("abcdef");
    pane.beginSelection(0, 1);
    try std.testing.expect(pane.updateSelection(0, 3));

    var layout = model.Layout.init(pane_id);
    var compositor = try Compositor.init(std.testing.allocator, 6, 2, .dividers);
    defer compositor.deinit();
    compositor.compose(&session, &layout);

    const row = compositor.screen.row(0);
    try std.testing.expect(row[0].flags & terminal.Cell.Flag.ui_selection == 0);
    for (1..4) |column|
        try std.testing.expect(row[column].flags & terminal.Cell.Flag.ui_selection != 0);
    try std.testing.expect(row[4].flags & terminal.Cell.Flag.ui_selection == 0);
    try std.testing.expect(
        pane.screen.row(0)[2].flags & terminal.Cell.Flag.ui_selection == 0,
    );
}

test "rounded pane frames surround content and distinguish focused pane" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(3, 3);
    const second = try session.createPane(3, 3);
    session.pane(first).?.feed("A");
    session.pane(second).?.feed("B");
    var layout = model.Layout.init(first);
    try layout.split(first, second, .vertical);

    var compositor = try Compositor.init(std.testing.allocator, 11, 5, .full);
    defer compositor.deinit();
    compositor.compose(&session, &layout);

    try std.testing.expectEqual(@as(u32, 0x256d), compositor.screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 0x256e), compositor.screen.row(0)[5].codepoint);
    try std.testing.expectEqual(@as(u32, 'A'), compositor.screen.row(1)[1].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_inactive_divider,
        compositor.screen.row(0)[0].flags,
    );
    try std.testing.expectEqual(@as(u32, 0x256d), compositor.screen.row(0)[6].codepoint);
    try std.testing.expectEqual(@as(u32, 0x2502), compositor.screen.row(1)[5].codepoint);
    try std.testing.expectEqual(@as(u32, 0x2502), compositor.screen.row(1)[6].codepoint);
    try std.testing.expectEqual(@as(u32, 0x2570), compositor.screen.row(4)[6].codepoint);
    try std.testing.expectEqual(@as(u32, 0x256f), compositor.screen.row(4)[10].codepoint);
    try std.testing.expectEqual(@as(u32, 'B'), compositor.screen.row(1)[7].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_active_divider,
        compositor.screen.row(0)[6].flags,
    );
    try std.testing.expectEqual(@as(usize, 1), compositor.screen.cursor_row);
    try std.testing.expectEqual(@as(usize, 8), compositor.screen.cursor_col);
}

test "zoomed tiled and popup panes occupy the workspace with zoom chrome" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(9, 3);
    const other = try session.createPane(4, 3);
    const popup = try session.createPane(9, 3);
    session.initActiveTab(tiled);
    try session.activeLayout().split(tiled, other, .vertical);
    try std.testing.expect(session.activeLayout().focusPane(tiled));
    session.pane(tiled).?.feed("T");
    session.pane(other).?.feed("O");

    var compositor = try Compositor.init(std.testing.allocator, 11, 5, .full);
    defer compositor.deinit();
    try std.testing.expect(session.togglePaneZoom());
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, 'T'), compositor.screen.row(1)[1].codepoint);
    try std.testing.expectEqual(pane_zoom_icon, compositor.screen.row(0)[2].codepoint);
    try std.testing.expect(
        compositor.screen.row(0)[0].flags & terminal.Cell.Flag.ui_pane_zoom != 0,
    );
    try std.testing.expect(
        compositor.screen.row(0)[2].flags & terminal.Cell.Flag.ui_pane_zoom != 0,
    );

    try std.testing.expect(session.clearPaneZoom());
    try session.addPopup(popup);
    session.pane(popup).?.feed("P");
    try std.testing.expect(session.togglePaneZoom());
    compositor.invalidateLayout();
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, 'P'), compositor.screen.row(1)[1].codepoint);
    try std.testing.expectEqual(pane_zoom_icon, compositor.screen.row(0)[2].codepoint);
    try std.testing.expectEqual(popup, session.focusedPane().?);

    var divider_compositor = try Compositor.init(std.testing.allocator, 11, 5, .dividers);
    defer divider_compositor.deinit();
    divider_compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(
        pane_zoom_icon,
        divider_compositor.screen.row(0)[2].codepoint,
    );
    try std.testing.expectEqual(
        @as(u32, 'P'),
        divider_compositor.screen.row(1)[1].codepoint,
    );
}

test "pane frame embeds OSC title and live scrollback position" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(38, 3);
    const pane = session.pane(pane_id).?;
    pane.feed("\x1b]2;fish:~/mnfld\x07");
    pane.feed("A\r\nB\r\nC\r\nD\r\nE\r\nF");
    try std.testing.expectEqual(@as(usize, 3), pane.screen.scrollbackLen());

    var layout = model.Layout.init(pane_id);
    var compositor = try Compositor.init(std.testing.allocator, 40, 5, .full);
    defer compositor.deinit();
    compositor.compose(&session, &layout);

    const top = compositor.screen.row(0);
    try std.testing.expectEqual(@as(u32, 0x256d), top[0].codepoint);
    try std.testing.expectEqual(pane_title_icon, top[2].codepoint);
    try std.testing.expect(top[2].flags & terminal.Cell.Flag.ui_active_border != 0);
    try std.testing.expect(top[2].flags & terminal.Cell.Flag.ui_pane_title != 0);
    try std.testing.expect(top[2].flags & terminal.Cell.Flag.ui_pane_scrollback != 0);
    try std.testing.expectEqual(@as(u32, 'f'), top[4].codepoint);
    try std.testing.expect(top[4].flags & terminal.Cell.Flag.ui_pane_title != 0);
    try std.testing.expect(top[4].flags & terminal.Cell.Flag.ui_pane_scrollback == 0);
    try std.testing.expectEqual(@as(u32, '0'), top[35].codepoint);
    try std.testing.expect(top[35].flags & terminal.Cell.Flag.ui_pane_scrollback != 0);
    try std.testing.expectEqual(@as(u32, '/'), top[36].codepoint);
    try std.testing.expectEqual(@as(u32, '3'), top[37].codepoint);
    try std.testing.expectEqual(@as(u32, 0x256e), top[39].codepoint);

    const live_generation = compositor.screen.rowGeneration(0);
    try std.testing.expect(pane.scrollUp(2));
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(@as(u32, '2'), compositor.screen.row(0)[35].codepoint);
    try std.testing.expect(compositor.screen.rowGeneration(0) != live_generation);

    const scrolled_generation = compositor.screen.rowGeneration(0);
    compositor.compose(&session, &layout);
    try std.testing.expectEqual(
        scrolled_generation,
        compositor.screen.rowGeneration(0),
    );
}

test "popup terminals cascade and preserve topmost overlay during underlay damage" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(58, 18);
    const first_popup = try session.createPane(38, 11);
    const second_popup = try session.createPane(38, 11);
    session.initActiveTab(tiled);
    try session.addPopup(first_popup);
    try session.addPopup(second_popup);

    const first = session.pane(first_popup).?;
    first.screen.setCursor(1, 2);
    first.feed("1");
    session.pane(second_popup).?.feed("2");

    var compositor = try Compositor.init(std.testing.allocator, 60, 20, .full);
    defer compositor.deinit();
    const popups = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        60,
        20,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 15, .y = 5, .width = 30, .height = 10 },
        popups.placements[0].rect,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 17, .y = 6, .width = 30, .height = 10 },
        popups.placements[1].rect,
    );

    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, '2'), compositor.screen.row(7)[18].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_inactive_border,
        compositor.screen.row(0)[0].flags,
    );
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_inactive_border,
        compositor.screen.row(5)[15].flags,
    );
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_active_border,
        compositor.screen.row(6)[17].flags,
    );

    const tiled_pane = session.pane(tiled).?;
    tiled_pane.screen.setCursor(6, 17);
    tiled_pane.feed("T");
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, '2'), compositor.screen.row(7)[18].codepoint);

    first.screen.setCursor(1, 2);
    first.feed("X");
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, '2'), compositor.screen.row(7)[18].codepoint);

    try std.testing.expect(session.pagePopup(.up));
    compositor.invalidateLayout();
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(first_popup, session.focusedPane().?);
    const paged = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        60,
        20,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 15, .y = 5, .width = 30, .height = 10 },
        paged.placement(first_popup).?.rect,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 17, .y = 6, .width = 30, .height = 10 },
        paged.placement(second_popup).?.rect,
    );
    try std.testing.expectEqual(@as(u32, 'X'), compositor.screen.row(7)[18].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_active_border,
        compositor.screen.row(5)[15].flags,
    );
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_inactive_border,
        compositor.screen.row(0)[0].flags,
    );

    try std.testing.expect(session.togglePopupLayer());
    compositor.invalidateLayout();
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(tiled, session.focusedPane().?);
    try std.testing.expectEqual(@as(u32, 'T'), compositor.screen.row(7)[18].codepoint);
    try std.testing.expectEqual(
        terminal.Cell.Flag.ui_active_border,
        compositor.screen.row(0)[0].flags,
    );

    try std.testing.expect(session.togglePopupLayer());
    compositor.invalidateLayout();
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(first_popup, session.focusedPane().?);
    try std.testing.expectEqual(@as(u32, 'X'), compositor.screen.row(7)[18].codepoint);
}
