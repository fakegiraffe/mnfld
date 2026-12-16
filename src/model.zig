//! Session ownership. PTY descriptors and layout nodes will attach to Pane
//! without changing the single-owner lifetime model established here.

const std = @import("std");
const terminal = @import("terminal.zig");
const terminal_screen = @import("terminal/screen.zig");

pub const PaneId = u32;
/// Each tab may own this many tiled panes and popups combined.
pub const max_panes: usize = 16;
/// Fixed storage ceiling; runtime configuration defaults to a smaller limit.
pub const max_tabs: usize = 32;
/// The session can fill every tab without sharing one undersized PTY pool.
pub const max_session_panes: usize = max_tabs * max_panes;
/// Fixed storage ceiling. Runtime configuration may choose any smaller limit.
pub const max_popups_per_tab: usize = max_panes - 1;
pub const max_tab_name_bytes: usize = 32;
pub const max_search_query_bytes: usize = 128;
pub const default_tab_name = "shell";
const max_layout_nodes = max_panes * 2 - 1;

pub const Axis = enum(u8) { vertical, horizontal };
pub const Direction = enum(u8) { left, down, up, right };
pub const ResizeAmount = enum(u8) { increase, decrease };
pub const BoundaryHandle = struct { node: u8, axis: Axis };
pub const BoundaryHit = struct { handle: BoundaryHandle, boundary: usize };

pub const Rect = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
};

/// Optional user-adjusted floating geometry. Unset entries continue to use
/// the compositor's responsive staggered default without storing viewport
/// state in the model.
pub const PopupGeometry = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
    customized: bool = false,

    pub fn setRect(self: *PopupGeometry, rect: Rect) void {
        self.x = @intCast(rect.x);
        self.y = @intCast(rect.y);
        self.width = @intCast(rect.width);
        self.height = @intCast(rect.height);
        self.customized = true;
    }
};

pub const Placement = struct { pane_id: PaneId, rect: Rect };
pub const DividerSide = enum(u8) { first, second };
pub const Divider = struct {
    rect: Rect,
    axis: Axis,
    active: bool,
    focused_side: ?DividerSide,
};

pub const LayoutFrame = struct {
    placements: [max_panes]Placement = undefined,
    placement_count: u8 = 0,
    dividers: [max_panes - 1]Divider = undefined,
    divider_count: u8 = 0,

    pub fn placementSlice(self: *const LayoutFrame) []const Placement {
        return self.placements[0..self.placement_count];
    }

    pub fn dividerSlice(self: *const LayoutFrame) []const Divider {
        return self.dividers[0..self.divider_count];
    }

    pub fn placement(self: *const LayoutFrame, pane_id: PaneId) ?Placement {
        for (self.placementSlice()) |candidate| {
            if (candidate.pane_id == pane_id) return candidate;
        }
        return null;
    }
};

pub const Layout = struct {
    nodes: [max_layout_nodes]Node = @as([max_layout_nodes]Node, @splat(.{})),
    root: ?NodeId = null,
    focused_pane: ?PaneId = null,
    pane_count: u8 = 0,

    const NodeId = u8;
    const ratio_scale: usize = 10_000;
    const default_first_ratio: u16 = ratio_scale / 2;
    const ChildSide = enum { first, second };
    const ParentRelation = struct {
        parent: NodeId,
        sibling: NodeId,
        side: ChildSide,
    };
    const SplitSizes = struct {
        gap: usize,
        usable: usize,
        first: usize,
        second: usize,
    };
    const Node = struct {
        active: bool = false,
        value: Value = .{ .leaf = 0 },
    };
    const Value = union(enum) {
        leaf: PaneId,
        split: struct {
            axis: Axis,
            first: NodeId,
            second: NodeId,
            first_ratio: u16 = default_first_ratio,
        },
    };

    pub fn init(initial_pane: PaneId) Layout {
        var result: Layout = .{};
        result.nodes[0] = .{ .active = true, .value = .{ .leaf = initial_pane } };
        result.root = 0;
        result.focused_pane = initial_pane;
        result.pane_count = 1;
        return result;
    }

    pub fn focused(self: *const Layout) ?PaneId {
        return self.focused_pane;
    }

    pub fn focusPane(self: *Layout, pane_id: PaneId) bool {
        if (self.findLeaf(pane_id) == null) return false;
        const changed = self.focused_pane != pane_id;
        self.focused_pane = pane_id;
        return changed;
    }

    pub fn split(self: *Layout, pane_id: PaneId, new_pane: PaneId, axis: Axis) !void {
        if (self.pane_count >= max_panes) return error.TooManyPanes;
        if (self.findLeaf(new_pane) != null) return error.DuplicatePane;
        const target = self.findLeaf(pane_id) orelse return error.PaneNotFound;
        const first = self.allocateNode() orelse return error.LayoutFull;
        errdefer self.nodes[first].active = false;
        const second = self.allocateNode() orelse return error.LayoutFull;
        self.nodes[first].value = .{ .leaf = pane_id };
        self.nodes[second].value = .{ .leaf = new_pane };
        self.nodes[target].value = .{ .split = .{
            .axis = axis,
            .first = first,
            .second = second,
        } };
        self.focused_pane = new_pane;
        self.pane_count += 1;
    }

    /// Resize the focused pane toward one of its borders. Each key press moves
    /// a boundary by five percent of the full screen dimension, matching
    /// Zellij's predictable resize cadence while retaining pane ratios when
    /// the outer terminal is resized.
    pub fn resizeDirection(
        self: *Layout,
        width: usize,
        height: usize,
        gap_width: usize,
        minimum_pane_span: usize,
        amount: ResizeAmount,
        direction: Direction,
    ) bool {
        const focused_pane = self.focused_pane orelse return false;
        var child = self.findLeaf(focused_pane) orelse return false;
        const axis: Axis = switch (direction) {
            .left, .right => .vertical,
            .up, .down => .horizontal,
        };
        const boundary_side: ChildSide = switch (direction) {
            .left, .up => .second,
            .right, .down => .first,
        };
        const screen_span = if (axis == .vertical) width else height;
        const step = @max(@as(usize, 1), screen_span / 20);

        while (self.findParent(child)) |relation| {
            const split_value = switch (self.nodes[relation.parent].value) {
                .leaf => unreachable,
                .split => |value| value,
            };
            if (split_value.axis == axis and relation.side == boundary_side) {
                const grow_focused = amount == .increase;
                const increase_first = if (relation.side == .first)
                    grow_focused
                else
                    !grow_focused;
                if (self.adjustSplit(
                    relation.parent,
                    width,
                    height,
                    gap_width,
                    minimum_pane_span,
                    increase_first,
                    step,
                )) return true;
            }
            child = relation.parent;
        }
        return false;
    }

    /// Directionless increase/decrease follows the nearest resizable split in
    /// the focused pane's ancestry. This makes Alt-+/Alt-- useful without
    /// storing any extra navigation state or allocating a geometry graph.
    pub fn resizeFocused(
        self: *Layout,
        width: usize,
        height: usize,
        gap_width: usize,
        minimum_pane_span: usize,
        amount: ResizeAmount,
    ) bool {
        const focused_pane = self.focused_pane orelse return false;
        var child = self.findLeaf(focused_pane) orelse return false;
        while (self.findParent(child)) |relation| {
            const split_value = switch (self.nodes[relation.parent].value) {
                .leaf => unreachable,
                .split => |value| value,
            };
            const screen_span = if (split_value.axis == .vertical) width else height;
            const step = @max(@as(usize, 1), screen_span / 20);
            const grow_focused = amount == .increase;
            const increase_first = if (relation.side == .first)
                grow_focused
            else
                !grow_focused;
            if (self.adjustSplit(
                relation.parent,
                width,
                height,
                gap_width,
                minimum_pane_span,
                increase_first,
                step,
            )) return true;
            child = relation.parent;
        }
        return false;
    }

    /// Hit-test only internal split boundaries. For full pane frames the two
    /// adjacent border cells both select the same boundary; divider layouts
    /// select their explicit gap cell.
    pub fn hitBoundary(
        self: *const Layout,
        width: usize,
        height: usize,
        gap_width: usize,
        x: usize,
        y: usize,
    ) ?BoundaryHit {
        const root = self.root orelse return null;
        return self.hitBoundaryNode(
            root,
            .{ .x = 0, .y = 0, .width = width, .height = height },
            gap_width,
            x,
            y,
        );
    }

    /// Move a previously hit boundary to an exact screen coordinate. The
    /// handle is validated on every motion event, so a stale drag cannot
    /// mutate a recycled or differently shaped node.
    pub fn moveBoundary(
        self: *Layout,
        handle: BoundaryHandle,
        width: usize,
        height: usize,
        gap_width: usize,
        minimum_pane_span: usize,
        boundary: usize,
    ) bool {
        if (handle.node >= self.nodes.len or !self.nodes[handle.node].active) return false;
        const split_value = switch (self.nodes[handle.node].value) {
            .leaf => return false,
            .split => |value| value,
        };
        if (split_value.axis != handle.axis) return false;
        const root = self.root orelse return false;
        const rect = self.nodeRect(
            root,
            handle.node,
            .{ .x = 0, .y = 0, .width = width, .height = height },
            gap_width,
        ) orelse return false;
        const origin = if (handle.axis == .vertical) rect.x else rect.y;
        const desired = boundary -| origin;
        return self.setSplitFirstSize(
            handle.node,
            gap_width,
            minimum_pane_span,
            if (handle.axis == .vertical) rect.width else rect.height,
            desired,
        );
    }

    pub fn close(self: *Layout, pane_id: PaneId) !void {
        if (self.pane_count <= 1) return error.LastPane;
        const leaf = self.findLeaf(pane_id) orelse return error.PaneNotFound;
        const relation = self.findParent(leaf) orelse return error.InvalidLayout;
        const replacement = self.nodes[relation.sibling].value;
        self.nodes[relation.parent].value = replacement;
        self.nodes[leaf].active = false;
        self.nodes[relation.sibling].active = false;
        self.pane_count -= 1;
        if (self.focused_pane == pane_id)
            self.focused_pane = self.firstLeaf(relation.parent);
    }

    pub fn canSplit(
        self: *const Layout,
        frame_value: *const LayoutFrame,
        axis: Axis,
        minimum_span: usize,
    ) bool {
        const focused_pane = self.focused_pane orelse return false;
        const placement_value = frame_value.placement(focused_pane) orelse return false;
        return switch (axis) {
            .vertical => placement_value.rect.width >= minimum_span,
            .horizontal => placement_value.rect.height >= minimum_span,
        };
    }

    pub fn frame(self: *const Layout, width: usize, height: usize) LayoutFrame {
        return self.frameWithGap(width, height, 1);
    }

    pub fn frameWithGap(
        self: *const Layout,
        width: usize,
        height: usize,
        gap_width: usize,
    ) LayoutFrame {
        var result: LayoutFrame = .{};
        if (self.root) |root| self.placeNode(
            root,
            .{ .x = 0, .y = 0, .width = width, .height = height },
            &result,
            gap_width,
        );
        return result;
    }

    pub fn focusNext(self: *Layout, frame_value: *const LayoutFrame) void {
        if (frame_value.placement_count == 0) return;
        const current = self.focused_pane orelse {
            self.focused_pane = frame_value.placements[0].pane_id;
            return;
        };
        for (frame_value.placementSlice(), 0..) |placement_value, index| {
            if (placement_value.pane_id != current) continue;
            self.focused_pane = frame_value.placements[
                (index + 1) % frame_value.placement_count
            ].pane_id;
            return;
        }
        self.focused_pane = frame_value.placements[0].pane_id;
    }

    pub fn focusDirection(
        self: *Layout,
        frame_value: *const LayoutFrame,
        direction: Direction,
    ) bool {
        const pane_id = self.paneInDirection(frame_value, direction) orelse return false;
        self.focused_pane = pane_id;
        return true;
    }

    /// Exchange the focused pane with the nearest pane in one direction while
    /// leaving the split tree, its ratios, and logical focus unchanged.
    pub fn swapFocused(
        self: *Layout,
        frame_value: *const LayoutFrame,
        direction: Direction,
    ) bool {
        const current_id = self.focused_pane orelse return false;
        const other_id = self.paneInDirection(frame_value, direction) orelse return false;
        const current_leaf = self.findLeaf(current_id) orelse return false;
        const other_leaf = self.findLeaf(other_id) orelse return false;
        const current_value = self.nodes[current_leaf].value;
        self.nodes[current_leaf].value = self.nodes[other_leaf].value;
        self.nodes[other_leaf].value = current_value;
        return true;
    }

    fn paneInDirection(
        self: *const Layout,
        frame_value: *const LayoutFrame,
        direction: Direction,
    ) ?PaneId {
        const current_id = self.focused_pane orelse return null;
        const current = frame_value.placement(current_id) orelse return null;
        if (current.rect.width == 0 or current.rect.height == 0) return null;
        var best: ?PaneId = null;
        var best_score: usize = std.math.maxInt(usize);
        for (frame_value.placementSlice()) |candidate| {
            if (candidate.pane_id == current_id or
                candidate.rect.width == 0 or candidate.rect.height == 0) continue;
            const current_right = current.rect.x + current.rect.width;
            const current_bottom = current.rect.y + current.rect.height;
            const candidate_right = candidate.rect.x + candidate.rect.width;
            const candidate_bottom = candidate.rect.y + candidate.rect.height;
            const primary_gap: usize = switch (direction) {
                .left => if (candidate_right <= current.rect.x)
                    current.rect.x - candidate_right
                else
                    continue,
                .right => if (candidate.rect.x >= current_right)
                    candidate.rect.x - current_right
                else
                    continue,
                .up => if (candidate_bottom <= current.rect.y)
                    current.rect.y - candidate_bottom
                else
                    continue,
                .down => if (candidate.rect.y >= current_bottom)
                    candidate.rect.y - current_bottom
                else
                    continue,
            };
            const perpendicular_gap = switch (direction) {
                .left, .right => intervalGap(
                    current.rect.y,
                    current_bottom,
                    candidate.rect.y,
                    candidate_bottom,
                ),
                .up, .down => intervalGap(
                    current.rect.x,
                    current_right,
                    candidate.rect.x,
                    candidate_right,
                ),
            };
            const current_center = switch (direction) {
                .left, .right => current.rect.y * 2 + current.rect.height,
                .up, .down => current.rect.x * 2 + current.rect.width,
            };
            const candidate_center = switch (direction) {
                .left, .right => candidate.rect.y * 2 + candidate.rect.height,
                .up, .down => candidate.rect.x * 2 + candidate.rect.width,
            };
            const score = primary_gap * 1_048_576 +
                perpendicular_gap * 4096 +
                distance(candidate_center, current_center);
            if (score < best_score) {
                best_score = score;
                best = candidate.pane_id;
            }
        }
        return best;
    }

    fn distance(a: usize, b: usize) usize {
        return if (a > b) a - b else b - a;
    }

    fn intervalGap(a_start: usize, a_end: usize, b_start: usize, b_end: usize) usize {
        if (a_end <= b_start) return b_start - a_end;
        if (b_end <= a_start) return a_start - b_end;
        return 0;
    }

    fn allocateNode(self: *Layout) ?NodeId {
        for (&self.nodes, 0..) |*node, index| {
            if (node.active) continue;
            node.* = .{ .active = true };
            return @intCast(index);
        }
        return null;
    }

    fn findLeaf(self: *const Layout, pane_id: PaneId) ?NodeId {
        for (self.nodes, 0..) |node, index| {
            if (!node.active) continue;
            switch (node.value) {
                .leaf => |candidate| if (candidate == pane_id) return @intCast(index),
                .split => {},
            }
        }
        return null;
    }

    fn findParent(self: *const Layout, child: NodeId) ?ParentRelation {
        for (self.nodes, 0..) |node, index| {
            if (!node.active) continue;
            switch (node.value) {
                .leaf => {},
                .split => |split_value| {
                    if (split_value.first == child)
                        return .{
                            .parent = @intCast(index),
                            .sibling = split_value.second,
                            .side = .first,
                        };
                    if (split_value.second == child)
                        return .{
                            .parent = @intCast(index),
                            .sibling = split_value.first,
                            .side = .second,
                        };
                },
            }
        }
        return null;
    }

    fn adjustSplit(
        self: *Layout,
        node_id: NodeId,
        width: usize,
        height: usize,
        gap_width: usize,
        minimum_pane_span: usize,
        increase_first: bool,
        step: usize,
    ) bool {
        const root = self.root orelse return false;
        const rect = self.nodeRect(
            root,
            node_id,
            .{ .x = 0, .y = 0, .width = width, .height = height },
            gap_width,
        ) orelse return false;
        const split_value = switch (self.nodes[node_id].value) {
            .leaf => return false,
            .split => |value| value,
        };
        const total = if (split_value.axis == .vertical) rect.width else rect.height;
        const sizes = splitSizes(total, gap_width, split_value.first_ratio);
        const first_minimum = self.minimumSpan(
            split_value.first,
            split_value.axis,
            gap_width,
            minimum_pane_span,
        );
        const second_minimum = self.minimumSpan(
            split_value.second,
            split_value.axis,
            gap_width,
            minimum_pane_span,
        );
        if (sizes.usable < first_minimum + second_minimum) return false;
        const upper = sizes.usable - second_minimum;
        const current = std.math.clamp(sizes.first, first_minimum, upper);
        const desired = if (increase_first)
            @min(upper, current +| step)
        else
            current - @min(step, current - first_minimum);
        return self.setSplitFirstSize(
            node_id,
            gap_width,
            minimum_pane_span,
            total,
            desired,
        );
    }

    fn setSplitFirstSize(
        self: *Layout,
        node_id: NodeId,
        gap_width: usize,
        minimum_pane_span: usize,
        total: usize,
        requested: usize,
    ) bool {
        const split_value = switch (self.nodes[node_id].value) {
            .leaf => return false,
            .split => |value| value,
        };
        const sizes = splitSizes(total, gap_width, split_value.first_ratio);
        const first_minimum = self.minimumSpan(
            split_value.first,
            split_value.axis,
            gap_width,
            minimum_pane_span,
        );
        const second_minimum = self.minimumSpan(
            split_value.second,
            split_value.axis,
            gap_width,
            minimum_pane_span,
        );
        if (sizes.usable < first_minimum + second_minimum) return false;
        const upper = sizes.usable - second_minimum;
        const desired = std.math.clamp(requested, first_minimum, upper);
        if (desired == sizes.first) return false;

        const ratio = @min(
            ratio_scale,
            (desired * ratio_scale + sizes.usable / 2) / sizes.usable,
        );
        var updated = split_value;
        updated.first_ratio = @intCast(ratio);
        self.nodes[node_id].value = .{ .split = updated };
        return true;
    }

    fn hitBoundaryNode(
        self: *const Layout,
        node_id: NodeId,
        rect: Rect,
        gap_width: usize,
        x: usize,
        y: usize,
    ) ?BoundaryHit {
        if (x < rect.x or y < rect.y or x >= rect.x + rect.width or
            y >= rect.y + rect.height) return null;
        const split_value = switch (self.nodes[node_id].value) {
            .leaf => return null,
            .split => |value| value,
        };
        var first_rect = rect;
        var second_rect = rect;
        const sizes = splitRects(
            split_value,
            rect,
            gap_width,
            &first_rect,
            &second_rect,
        );

        // Prefer the most local boundary when split lines intersect.
        if (self.hitBoundaryNode(
            split_value.first,
            first_rect,
            gap_width,
            x,
            y,
        )) |hit| return hit;
        if (self.hitBoundaryNode(
            split_value.second,
            second_rect,
            gap_width,
            x,
            y,
        )) |hit| return hit;

        const boundary = if (split_value.axis == .vertical)
            rect.x + sizes.first
        else
            rect.y + sizes.first;
        const coordinate = if (split_value.axis == .vertical) x else y;
        const on_boundary = if (sizes.gap != 0)
            coordinate >= boundary and coordinate < boundary + sizes.gap
        else
            coordinate == boundary or (boundary != 0 and coordinate == boundary - 1);
        if (!on_boundary) return null;
        return .{
            .handle = .{ .node = node_id, .axis = split_value.axis },
            .boundary = boundary,
        };
    }

    fn minimumSpan(
        self: *const Layout,
        node_id: NodeId,
        axis: Axis,
        gap_width: usize,
        minimum_pane_span: usize,
    ) usize {
        return switch (self.nodes[node_id].value) {
            .leaf => minimum_pane_span,
            .split => |split_value| {
                const first = self.minimumSpan(
                    split_value.first,
                    axis,
                    gap_width,
                    minimum_pane_span,
                );
                const second = self.minimumSpan(
                    split_value.second,
                    axis,
                    gap_width,
                    minimum_pane_span,
                );
                return if (split_value.axis == axis)
                    first + gap_width + second
                else
                    @max(first, second);
            },
        };
    }

    fn nodeRect(
        self: *const Layout,
        current: NodeId,
        target: NodeId,
        rect: Rect,
        gap_width: usize,
    ) ?Rect {
        if (current == target) return rect;
        return switch (self.nodes[current].value) {
            .leaf => null,
            .split => |split_value| {
                var first_rect = rect;
                var second_rect = rect;
                _ = splitRects(split_value, rect, gap_width, &first_rect, &second_rect);
                return self.nodeRect(
                    split_value.first,
                    target,
                    first_rect,
                    gap_width,
                ) orelse self.nodeRect(
                    split_value.second,
                    target,
                    second_rect,
                    gap_width,
                );
            },
        };
    }

    fn firstLeaf(self: *const Layout, node_id: NodeId) PaneId {
        return switch (self.nodes[node_id].value) {
            .leaf => |pane_id| pane_id,
            .split => |split_value| self.firstLeaf(split_value.first),
        };
    }

    fn containsFocused(self: *const Layout, node_id: NodeId) bool {
        const focused_pane = self.focused_pane orelse return false;
        return switch (self.nodes[node_id].value) {
            .leaf => |pane_id| pane_id == focused_pane,
            .split => |split_value| self.containsFocused(split_value.first) or
                self.containsFocused(split_value.second),
        };
    }

    fn placeNode(
        self: *const Layout,
        node_id: NodeId,
        rect: Rect,
        frame_value: *LayoutFrame,
        gap_width: usize,
    ) void {
        switch (self.nodes[node_id].value) {
            .leaf => |pane_id| {
                std.debug.assert(frame_value.placement_count < max_panes);
                frame_value.placements[frame_value.placement_count] = .{
                    .pane_id = pane_id,
                    .rect = rect,
                };
                frame_value.placement_count += 1;
            },
            .split => |split_value| {
                var first_rect = rect;
                var second_rect = rect;
                const sizes = splitRects(
                    split_value,
                    rect,
                    gap_width,
                    &first_rect,
                    &second_rect,
                );
                if (sizes.gap != 0) {
                    std.debug.assert(frame_value.divider_count < max_panes - 1);
                    const focused_side: ?DividerSide = if (self.containsFocused(split_value.first))
                        .first
                    else if (self.containsFocused(split_value.second))
                        .second
                    else
                        null;
                    frame_value.dividers[frame_value.divider_count] = .{
                        .rect = if (split_value.axis == .vertical)
                            .{ .x = rect.x + sizes.first, .y = rect.y, .width = 1, .height = rect.height }
                        else
                            .{ .x = rect.x, .y = rect.y + sizes.first, .width = rect.width, .height = 1 },
                        .axis = split_value.axis,
                        .active = focused_side != null,
                        .focused_side = focused_side,
                    };
                    frame_value.divider_count += 1;
                }
                self.placeNode(split_value.first, first_rect, frame_value, gap_width);
                self.placeNode(split_value.second, second_rect, frame_value, gap_width);
            },
        }
    }

    fn splitRects(
        split_value: anytype,
        rect: Rect,
        gap_width: usize,
        first_rect: *Rect,
        second_rect: *Rect,
    ) SplitSizes {
        const total = if (split_value.axis == .vertical) rect.width else rect.height;
        const sizes = splitSizes(total, gap_width, split_value.first_ratio);
        if (split_value.axis == .vertical) {
            first_rect.width = sizes.first;
            second_rect.x += sizes.first + sizes.gap;
            second_rect.width = sizes.second;
        } else {
            first_rect.height = sizes.first;
            second_rect.y += sizes.first + sizes.gap;
            second_rect.height = sizes.second;
        }
        return sizes;
    }

    fn splitSizes(total: usize, gap_width: usize, first_ratio: u16) SplitSizes {
        const gap = if (gap_width <= total and total - gap_width >= 2)
            gap_width
        else
            0;
        const usable = total - gap;
        const first = @min(
            usable,
            (usable * @as(usize, first_ratio) + ratio_scale / 2) / ratio_scale,
        );
        return .{
            .gap = gap,
            .usable = usable,
            .first = first,
            .second = usable - first,
        };
    }
};

pub const Tab = struct {
    layout: Layout = .{},
    popups: [max_popups_per_tab]PaneId = @as([max_popups_per_tab]PaneId, @splat(0)),
    popup_geometries: [max_popups_per_tab]PopupGeometry =
        @as([max_popups_per_tab]PopupGeometry, @splat(.{})),
    popup_count: u8 = 0,
    popup_focus: u8 = 0,
    popups_visible: bool = false,
    /// A view-only projection over this tab. The split tree and popup
    /// geometry remain unchanged while the selected pane occupies the whole
    /// workspace, so clearing this field restores the exact prior layout.
    zoomed_pane: ?PaneId = null,
    activity: bool = false,
    name_bytes: [max_tab_name_bytes]u8 = @as([max_tab_name_bytes]u8, @splat(0)),
    name_len: u8 = 0,

    pub fn name(self: *const Tab) []const u8 {
        if (self.name_len == 0) return default_tab_name;
        return self.name_bytes[0..self.name_len];
    }

    pub fn setName(self: *Tab, value: []const u8) void {
        std.debug.assert(value.len > 0 and value.len <= self.name_bytes.len);
        @memset(&self.name_bytes, 0);
        @memcpy(self.name_bytes[0..value.len], value);
        self.name_len = @intCast(value.len);
    }

    pub fn popupSlice(self: *const Tab) []const PaneId {
        return self.popups[0..self.popup_count];
    }

    pub fn popupGeometrySlice(self: *const Tab) []const PopupGeometry {
        return self.popup_geometries[0..self.popup_count];
    }

    pub fn activePopup(self: *const Tab) ?PaneId {
        if (!self.popups_visible or self.popup_count == 0) return null;
        return self.popups[self.popup_focus];
    }

    pub fn visiblePopupSlice(self: *const Tab) []const PaneId {
        if (!self.popups_visible) return &.{};
        return self.popupSlice();
    }

    pub fn visiblePopupGeometrySlice(self: *const Tab) []const PopupGeometry {
        if (!self.popups_visible) return &.{};
        return self.popupGeometrySlice();
    }

    pub fn addPopup(self: *Tab, pane_id: PaneId) !void {
        if (self.popup_count >= self.popups.len) return error.TooManyPopups;
        for (self.popupSlice()) |candidate| {
            if (candidate == pane_id) return error.DuplicatePane;
        }
        self.popups[self.popup_count] = pane_id;
        self.popup_geometries[self.popup_count] = .{};
        self.popup_count += 1;
        self.popup_focus = self.popup_count - 1;
        self.popups_visible = true;
    }

    pub fn removePopup(self: *Tab, pane_id: PaneId) bool {
        for (self.popupSlice(), 0..) |candidate, index| {
            if (candidate != pane_id) continue;
            const removed_focused = index == self.popup_focus;
            var source = index;
            while (source + 1 < self.popup_count) : (source += 1) {
                self.popups[source] = self.popups[source + 1];
                self.popup_geometries[source] = self.popup_geometries[source + 1];
            }
            self.popup_count -= 1;
            self.popups[self.popup_count] = 0;
            self.popup_geometries[self.popup_count] = .{};
            if (self.popup_count == 0) {
                self.popup_focus = 0;
                self.popups_visible = false;
            } else if (removed_focused) {
                self.popup_focus = self.popup_count - 1;
            } else if (index < self.popup_focus) {
                self.popup_focus -= 1;
            }
            if (self.zoomed_pane == pane_id) self.zoomed_pane = null;
            return true;
        }
        return false;
    }

    pub fn focusPopup(self: *Tab, pane_id: PaneId) bool {
        if (!self.popups_visible) return false;
        for (self.popupSlice(), 0..) |candidate, index| {
            if (candidate != pane_id) continue;
            const changed = self.popup_focus != index;
            self.popup_focus = @intCast(index);
            return changed;
        }
        return false;
    }

    pub fn setPopupRect(self: *Tab, pane_id: PaneId, rect: Rect) bool {
        for (self.popupSlice(), 0..) |candidate, index| {
            if (candidate != pane_id) continue;
            const geometry = self.popup_geometries[index];
            if (geometry.customized and geometry.x == rect.x and geometry.y == rect.y and
                geometry.width == rect.width and geometry.height == rect.height) return false;
            self.popup_geometries[index].setRect(rect);
            return true;
        }
        return false;
    }

    pub fn pagePopup(self: *Tab, direction: Direction) bool {
        if (!self.popups_visible or self.popup_count <= 1) return false;
        switch (direction) {
            .up => self.popup_focus = if (self.popup_focus == 0)
                self.popup_count - 1
            else
                self.popup_focus - 1,
            .down => self.popup_focus = if (self.popup_focus + 1 >= self.popup_count)
                0
            else
                self.popup_focus + 1,
            .left, .right => return false,
        }
        return true;
    }

    pub fn togglePopupLayer(self: *Tab) bool {
        if (self.popup_count == 0) return false;
        self.popups_visible = !self.popups_visible;
        return true;
    }

    pub fn containsPane(self: *const Tab, pane_id: PaneId) bool {
        if (self.layout.findLeaf(pane_id) != null) return true;
        for (self.popupSlice()) |candidate| {
            if (candidate == pane_id) return true;
        }
        return false;
    }
};

pub const Pane = struct {
    id: PaneId,
    screen: terminal.Screen,
    inactive_screen: terminal.Screen,
    alternate_active: bool = false,
    parser: terminal.Parser = .{},
    synchronized_output_deadline: ?u64 = null,
    graphics: terminal.graphics.Store,
    composed_rows: []u64,
    composed_title_revision: u64 = std.math.maxInt(u64),
    composed_scrollback_len: usize = std.math.maxInt(usize),
    composed_view_offset: usize = std.math.maxInt(usize),
    search_query: [max_search_query_bytes]u8 = undefined,
    search_len: u8 = 0,
    search_match: ?terminal_screen.SearchMatch = null,
    selection_anchor: ?terminal_screen.SelectionPoint = null,
    selection_focus: ?terminal_screen.SelectionPoint = null,
    selection_active: bool = false,

    pub fn deinit(self: *Pane) void {
        self.graphics.deinit();
        self.screen.allocator.free(self.composed_rows);
        self.inactive_screen.deinit();
        self.screen.deinit();
        self.* = undefined;
    }

    pub fn feed(self: *Pane, bytes: []const u8) void {
        if (bytes.len != 0) _ = self.clearSelection();
        for (bytes) |byte| {
            self.parser.feedOne(&self.screen, byte);
            if (!self.parser.synchronized_output) self.synchronized_output_deadline = null;
            while (self.parser.takeAction()) |action| self.applyParserAction(action);
            if (self.parser.takeKittyCommand()) |command|
                self.graphics.accept(command, self.screen.cursor_row, self.screen.cursor_col);
        }
    }

    pub fn resize(self: *Pane, cols: usize, rows: usize) !void {
        self.graphics.resized();
        _ = self.clearSelection();
        if (self.composed_rows.len == rows) {
            try self.screen.resize(cols, rows);
            try self.inactive_screen.resize(cols, rows);
            @memset(self.composed_rows, 0);
            return;
        }
        const replacement = try self.screen.allocator.alloc(u64, rows);
        errdefer self.screen.allocator.free(replacement);
        @memset(replacement, 0);
        try self.screen.resize(cols, rows);
        try self.inactive_screen.resize(cols, rows);
        self.screen.allocator.free(self.composed_rows);
        self.composed_rows = replacement;
    }

    pub fn invalidateComposition(self: *Pane) void {
        @memset(self.composed_rows, 0);
    }

    pub fn scrollUp(self: *Pane, amount: usize) bool {
        if (!self.screen.scrollViewUp(amount)) return false;
        self.invalidateComposition();
        return true;
    }

    pub fn scrollDown(self: *Pane, amount: usize) bool {
        if (!self.screen.scrollViewDown(amount)) return false;
        self.invalidateComposition();
        return true;
    }

    pub fn searchSlice(self: *const Pane) []const u8 {
        return self.search_query[0..self.search_len];
    }

    pub fn searchScrollback(self: *Pane, query: []const u8) bool {
        std.debug.assert(query.len != 0 and query.len <= self.search_query.len);
        @memcpy(self.search_query[0..query.len], query);
        self.search_len = @intCast(query.len);
        self.search_match = self.screen.findTextBackward(query, null);
        self.invalidateComposition();
        const match = self.search_match orelse return false;
        _ = self.screen.revealTimelineRow(match.timeline_row);
        return true;
    }

    pub fn searchPrevious(self: *Pane) bool {
        if (self.search_len == 0) return false;
        var candidate = self.screen.findTextBackward(self.searchSlice(), self.search_match);
        if (candidate == null and self.search_match != null)
            candidate = self.screen.findTextBackward(self.searchSlice(), null);
        const match = candidate orelse return false;
        if (self.search_match) |current| {
            if (std.meta.eql(current, match)) return false;
        }
        self.search_match = match;
        _ = self.screen.revealTimelineRow(match.timeline_row);
        self.invalidateComposition();
        return true;
    }

    pub fn searchNext(self: *Pane) bool {
        if (self.search_len == 0) return false;
        var candidate = self.screen.findTextForward(self.searchSlice(), self.search_match);
        if (candidate == null and self.search_match != null)
            candidate = self.screen.findTextForward(self.searchSlice(), null);
        const match = candidate orelse return false;
        if (self.search_match) |current| {
            if (std.meta.eql(current, match)) return false;
        }
        self.search_match = match;
        _ = self.screen.revealTimelineRow(match.timeline_row);
        self.invalidateComposition();
        return true;
    }

    pub fn clearSearch(self: *Pane) bool {
        if (self.search_len == 0) return false;
        self.search_len = 0;
        self.search_match = null;
        self.invalidateComposition();
        return true;
    }

    pub fn currentSearchMatch(self: *const Pane) ?terminal_screen.SearchMatch {
        return self.search_match;
    }

    pub fn beginSelection(self: *Pane, view_row: usize, column: usize) void {
        const point = self.selectionPoint(view_row, column);
        if (self.selection_active) self.invalidateSelectionRows(
            self.selection_anchor.?,
            self.selection_focus.?,
        );
        self.selection_anchor = point;
        self.selection_focus = point;
        self.selection_active = false;
    }

    pub fn updateSelection(self: *Pane, view_row: usize, column: usize) bool {
        const anchor = self.selection_anchor orelse return false;
        const point = self.selectionPoint(view_row, column);
        const active = !std.meta.eql(anchor, point);
        if (self.selection_active == active and self.selection_focus != null and
            std.meta.eql(self.selection_focus.?, point)) return false;
        const previous = self.selection_focus orelse anchor;
        self.selection_focus = point;
        self.selection_active = active;
        self.invalidateSelectionRows(previous, point);
        return true;
    }

    pub fn clearSelection(self: *Pane) bool {
        if (self.selection_anchor == null and self.selection_focus == null and
            !self.selection_active) return false;
        const anchor = self.selection_anchor;
        const focus = self.selection_focus;
        self.selection_active = false;
        self.selection_anchor = null;
        self.selection_focus = null;
        if (anchor != null and focus != null)
            self.invalidateSelectionRows(anchor.?, focus.?);
        return true;
    }

    pub fn selectionContains(self: *const Pane, view_row: usize, column: usize) bool {
        if (!self.selection_active) return false;
        const anchor = self.selection_anchor orelse return false;
        const focus = self.selection_focus orelse return false;
        const point = self.selectionPoint(view_row, column);
        const start, const end = if (selectionPointBefore(anchor, focus))
            .{ anchor, focus }
        else
            .{ focus, anchor };
        return selectionPointBefore(start, point) and selectionPointBefore(point, end);
    }

    pub fn writeSelection(self: *const Pane, destination: []u8) usize {
        if (!self.selection_active) return 0;
        const anchor = self.selection_anchor orelse return 0;
        const focus = self.selection_focus orelse return 0;
        return self.screen.writeTimelineSelection(destination, anchor, focus);
    }

    fn selectionPoint(
        self: *const Pane,
        view_row: usize,
        column: usize,
    ) terminal_screen.SelectionPoint {
        const row = @min(view_row, self.screen.rows - 1);
        return .{
            .timeline_row = self.screen.viewTimelineRow(row),
            .column = @min(column, self.screen.cols - 1),
        };
    }

    fn selectionPointBefore(
        a: terminal_screen.SelectionPoint,
        b: terminal_screen.SelectionPoint,
    ) bool {
        return a.timeline_row < b.timeline_row or
            (a.timeline_row == b.timeline_row and a.column <= b.column);
    }

    fn invalidateSelectionRows(
        self: *Pane,
        first: terminal_screen.SelectionPoint,
        last: terminal_screen.SelectionPoint,
    ) void {
        const start_row = @min(first.timeline_row, last.timeline_row);
        const end_row = @max(first.timeline_row, last.timeline_row);
        for (0..self.screen.rows) |view_row| {
            const timeline_row = self.screen.viewTimelineRow(view_row);
            if (timeline_row >= start_row and timeline_row <= end_row)
                self.composed_rows[view_row] = 0;
        }
    }

    pub fn returnToLive(self: *Pane) bool {
        const search_changed = self.clearSearch();
        const view_changed = self.screen.returnToLive();
        if (view_changed) self.invalidateComposition();
        return search_changed or view_changed;
    }

    pub fn modeFlags(self: *const Pane) u16 {
        return self.parser.modeFlags() |
            (if (self.alternate_active) terminal.modes.alternate_screen else 0);
    }

    pub fn setKittyGraphicsSupported(self: *Pane, supported: bool) void {
        self.parser.setKittyGraphicsSupported(supported);
    }

    pub fn setCellSizePixels(self: *Pane, width: u16, height: u16) void {
        self.parser.setCellSizePixels(width, height);
    }

    pub fn pendingTerminalQuery(self: *const Pane) ?terminal.Parser.TerminalQuery {
        return self.parser.pendingTerminalQuery();
    }

    pub fn consumeTerminalQuery(
        self: *Pane,
        query: terminal.Parser.TerminalQuery,
    ) void {
        self.parser.consumeTerminalQuery(query);
    }

    pub fn terminalTitle(self: *const Pane) []const u8 {
        return self.parser.title();
    }

    pub fn terminalTitleRevision(self: *const Pane) u64 {
        return self.parser.titleRevision();
    }

    pub fn frameMetadataDirty(self: *const Pane) bool {
        return self.composed_title_revision != self.parser.titleRevision() or
            self.composed_scrollback_len != self.screen.scrollbackLen() or
            self.composed_view_offset != self.screen.viewOffset();
    }

    pub fn markFrameMetadataComposed(self: *Pane) void {
        self.composed_title_revision = self.parser.titleRevision();
        self.composed_scrollback_len = self.screen.scrollbackLen();
        self.composed_view_offset = self.screen.viewOffset();
    }

    fn applyParserAction(self: *Pane, action: terminal.Parser.Action) void {
        switch (action) {
            .use_alternate => self.useAlternate(false, false),
            .use_alternate_clear_save => self.useAlternate(true, true),
            .use_primary => self.usePrimary(false, false),
            .use_primary_clear_alternate => self.usePrimary(true, false),
            .use_primary_clear_alternate_restore => self.usePrimary(true, true),
        }
    }

    fn useAlternate(self: *Pane, clear: bool, save_cursor: bool) void {
        self.graphics.clear();
        // DECSET 1049 combines DECSC with the screen switch. Keep the save
        // operation observable even if an application repeats the mode while
        // the alternate screen is already active.
        if (save_cursor) self.parser.saveCursor(&self.screen);
        if (!self.alternate_active) {
            std.mem.swap(terminal.Screen, &self.screen, &self.inactive_screen);
            self.alternate_active = true;
            self.parser.activateScreen(&self.screen);
        }
        self.parser.setAlternateScreen(true);
        if (clear) {
            self.screen.clear();
            self.screen.setCursor(0, 0);
        }
        self.invalidateComposition();
    }

    fn usePrimary(self: *Pane, clear_alternate: bool, restore_cursor: bool) void {
        self.graphics.clear();
        // DECRST 1049 combines the normal-buffer selection with DECRC. The
        // restore half still applies if the normal screen is already active.
        if (!self.alternate_active) {
            self.parser.setAlternateScreen(false);
            if (restore_cursor) self.parser.restoreCursor(&self.screen);
            self.invalidateComposition();
            return;
        }
        if (clear_alternate) self.screen.clear();
        std.mem.swap(terminal.Screen, &self.screen, &self.inactive_screen);
        self.alternate_active = false;
        self.parser.setAlternateScreen(false);
        self.parser.activateScreen(&self.screen);
        if (restore_cursor) self.parser.restoreCursor(&self.screen);
        self.invalidateComposition();
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    tabs: [max_tabs]Tab = @as([max_tabs]Tab, @splat(.{ .layout = .{} })),
    active_tab: u8 = 0,
    tab_count: u8 = 0,
    tab_revision: u32 = 0,
    panes: std.ArrayList(Pane) = .empty,
    next_pane_id: PaneId = 1,
    scrollback_lines: usize = terminal_screen.max_scrollback_rows,
    scrollback_bytes: usize = terminal_screen.max_scrollback_bytes,
    graphics_bytes: usize = terminal.graphics.default_max_bytes_per_pane,
    kitty_graphics_supported: bool = false,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator };
    }

    pub fn initWithScrollback(
        allocator: std.mem.Allocator,
        scrollback_lines: usize,
        scrollback_bytes: usize,
    ) Session {
        std.debug.assert(scrollback_lines <= terminal_screen.max_scrollback_rows);
        std.debug.assert(scrollback_bytes <= terminal_screen.max_scrollback_bytes);
        return .{
            .allocator = allocator,
            .scrollback_lines = scrollback_lines,
            .scrollback_bytes = scrollback_bytes,
        };
    }

    pub fn activeLayout(self: *Session) *Layout {
        std.debug.assert(self.tab_count > 0);
        return &self.tabs[@intCast(self.active_tab)].layout;
    }

    pub fn activeLayoutConst(self: *const Session) *const Layout {
        std.debug.assert(self.tab_count > 0);
        return &self.tabs[@intCast(self.active_tab)].layout;
    }

    pub fn activePopups(self: *const Session) []const PaneId {
        if (self.tab_count == 0) return &.{};
        return self.tabs[self.active_tab].visiblePopupSlice();
    }

    pub fn activePopupGeometries(self: *const Session) []const PopupGeometry {
        if (self.tab_count == 0) return &.{};
        return self.tabs[self.active_tab].visiblePopupGeometrySlice();
    }

    pub fn activePopupCount(self: *const Session) usize {
        if (self.tab_count == 0) return 0;
        return self.tabs[self.active_tab].popup_count;
    }

    pub fn activeTabPaneCount(self: *const Session) usize {
        if (self.tab_count == 0) return 0;
        const tab = &self.tabs[self.active_tab];
        return @as(usize, tab.layout.pane_count) + tab.popup_count;
    }

    pub fn activePopup(self: *const Session) ?PaneId {
        if (self.tab_count == 0) return null;
        return self.tabs[self.active_tab].activePopup();
    }

    pub fn focusedPane(self: *const Session) ?PaneId {
        if (self.tab_count == 0) return null;
        return self.zoomedPane() orelse self.activePopup() orelse
            self.activeLayoutConst().focused();
    }

    pub fn zoomedPane(self: *const Session) ?PaneId {
        if (self.tab_count == 0) return null;
        return self.tabs[self.active_tab].zoomed_pane;
    }

    pub fn togglePaneZoom(self: *Session) bool {
        if (self.tab_count == 0) return false;
        const tab = &self.tabs[self.active_tab];
        if (tab.zoomed_pane != null) {
            tab.zoomed_pane = null;
            return true;
        }
        const pane_id = tab.activePopup() orelse tab.layout.focused() orelse return false;
        tab.zoomed_pane = pane_id;
        return true;
    }

    pub fn clearPaneZoom(self: *Session) bool {
        if (self.tab_count == 0) return false;
        const tab = &self.tabs[self.active_tab];
        if (tab.zoomed_pane == null) return false;
        tab.zoomed_pane = null;
        return true;
    }

    pub fn tabsLen(self: *const Session) u8 {
        return self.tab_count;
    }

    pub fn activeTabIndex(self: *const Session) u8 {
        return self.active_tab;
    }

    pub fn tabRevision(self: *const Session) u32 {
        return self.tab_revision;
    }

    pub fn tabName(self: *const Session, index: u8) []const u8 {
        std.debug.assert(index < self.tab_count);
        return self.tabs[index].name();
    }

    pub fn tabHasHiddenPopups(self: *const Session, index: u8) bool {
        std.debug.assert(index < self.tab_count);
        const tab = &self.tabs[index];
        return tab.popup_count != 0 and !tab.popups_visible;
    }

    pub fn tabHasActivity(self: *const Session, index: u8) bool {
        std.debug.assert(index < self.tab_count);
        return self.tabs[index].activity;
    }

    pub fn markPaneActivity(self: *Session, pane_id: PaneId) bool {
        var index: u8 = 0;
        while (index < self.tab_count) : (index += 1) {
            const tab = &self.tabs[index];
            if (!tab.containsPane(pane_id)) continue;
            if (index == self.active_tab or tab.activity) return false;
            tab.activity = true;
            self.tab_revision +%= 1;
            return true;
        }
        return false;
    }

    pub fn renameActiveTab(self: *Session, name: []const u8) !void {
        if (name.len == 0 or name.len > max_tab_name_bytes) return error.InvalidTabName;
        for (name) |byte| {
            if (byte < 0x20 or byte > 0x7e) return error.InvalidTabName;
        }
        self.tabs[self.active_tab].setName(name);
        self.tab_revision +%= 1;
    }

    pub fn addPopup(self: *Session, pane_id: PaneId) !void {
        try self.tabs[self.active_tab].addPopup(pane_id);
        self.tabs[self.active_tab].zoomed_pane = null;
        self.tab_revision +%= 1;
    }

    pub fn removePopup(self: *Session, pane_id: PaneId) bool {
        var tab_index: u8 = 0;
        while (tab_index < self.tab_count) : (tab_index += 1) {
            if (self.tabs[tab_index].removePopup(pane_id)) {
                self.tab_revision +%= 1;
                return true;
            }
        }
        return false;
    }

    pub fn pagePopup(self: *Session, direction: Direction) bool {
        if (self.tab_count == 0) return false;
        if (!self.tabs[self.active_tab].pagePopup(direction)) return false;
        self.tabs[self.active_tab].zoomed_pane = null;
        return true;
    }

    pub fn focusPopup(self: *Session, pane_id: PaneId) bool {
        if (self.tab_count == 0) return false;
        if (!self.tabs[self.active_tab].focusPopup(pane_id)) return false;
        self.tabs[self.active_tab].zoomed_pane = null;
        return true;
    }

    pub fn setActivePopupRect(self: *Session, pane_id: PaneId, rect: Rect) bool {
        if (self.tab_count == 0) return false;
        return self.tabs[self.active_tab].setPopupRect(pane_id, rect);
    }

    pub fn togglePopupLayer(self: *Session) bool {
        if (self.tab_count == 0) return false;
        if (!self.tabs[self.active_tab].togglePopupLayer()) return false;
        self.tabs[self.active_tab].zoomed_pane = null;
        self.tab_revision +%= 1;
        return true;
    }

    pub fn activateTab(self: *Session, index: u8) bool {
        if (index >= self.tab_count) return false;
        if (index != self.active_tab or self.tabs[index].activity)
            self.tab_revision +%= 1;
        self.tabs[index].activity = false;
        self.active_tab = index;
        return true;
    }

    pub fn nextTab(self: *Session) bool {
        if (self.tab_count <= 1) return false;
        const next = if (self.active_tab + 1 >= self.tab_count)
            0
        else
            self.active_tab + 1;
        return self.activateTab(next);
    }

    pub fn previousTab(self: *Session) bool {
        if (self.tab_count <= 1) return false;
        const previous = if (self.active_tab == 0)
            self.tab_count - 1
        else
            self.active_tab - 1;
        return self.activateTab(previous);
    }

    pub fn addTab(self: *Session, initial_pane: PaneId) !void {
        if (self.tab_count >= max_tabs) return error.TooManyTabs;
        self.tabs[self.tab_count].layout = Layout.init(initial_pane);
        self.active_tab = self.tab_count;
        self.tab_count += 1;
        self.tab_revision +%= 1;
    }

    pub fn initActiveTab(self: *Session, initial_pane: PaneId) void {
        self.tabs[0] = .{ .layout = Layout.init(initial_pane) };
        self.active_tab = 0;
        self.tab_count = 1;
        self.tab_revision +%= 1;
    }

    pub fn closeActiveTab(self: *Session) !void {
        try self.closeTabIndex(self.active_tab);
    }

    pub fn closeTabIndex(self: *Session, index: u8) !void {
        if (index >= self.tab_count) return;
        if (self.tab_count <= 1) return error.LastTab;
        const removed = index;
        var source = removed;
        while (source + 1 < self.tab_count) : (source += 1) {
            self.tabs[source] = self.tabs[source + 1];
        }
        self.tabs[self.tab_count - 1] = .{};
        self.tab_count -= 1;
        if (self.active_tab > removed) {
            self.active_tab -= 1;
        } else if (self.active_tab == removed) {
            if (self.active_tab >= self.tab_count) self.active_tab = self.tab_count - 1;
        }
        self.tabs[self.active_tab].activity = false;
        self.tab_revision +%= 1;
    }

    pub fn deinit(self: *Session) void {
        for (self.panes.items) |*item| item.deinit();
        self.panes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn createPane(self: *Session, cols: usize, rows: usize) !PaneId {
        if (self.panes.items.len >= max_session_panes) return error.TooManyPanes;
        const id = self.next_pane_id;
        var screen = try terminal.Screen.initWithScrollback(
            self.allocator,
            cols,
            rows,
            self.scrollback_lines,
            self.scrollback_bytes,
        );
        errdefer screen.deinit();
        var alternate_screen = try terminal.Screen.initAlternate(self.allocator, cols, rows);
        errdefer alternate_screen.deinit();
        const composed_rows = try self.allocator.alloc(u64, rows);
        errdefer self.allocator.free(composed_rows);
        @memset(composed_rows, 0);
        try self.panes.append(self.allocator, .{
            .id = id,
            .screen = screen,
            .inactive_screen = alternate_screen,
            .graphics = terminal.graphics.Store.init(self.allocator, self.graphics_bytes),
            .composed_rows = composed_rows,
        });
        self.panes.items[self.panes.items.len - 1].setKittyGraphicsSupported(
            self.kitty_graphics_supported,
        );
        self.next_pane_id +%= 1;
        if (self.next_pane_id == 0) self.next_pane_id = 1;
        return id;
    }

    pub fn pane(self: *Session, id: PaneId) ?*Pane {
        for (self.panes.items) |*candidate| {
            if (candidate.id == id) return candidate;
        }
        return null;
    }

    pub fn paneConst(self: *const Session, id: PaneId) ?*const Pane {
        for (self.panes.items) |*candidate| {
            if (candidate.id == id) return candidate;
        }
        return null;
    }

    pub fn collectLayoutPanes(
        self: *const Session,
        layout: *const Layout,
        out: *[max_panes]PaneId,
    ) usize {
        var count: usize = 0;
        if (layout.root) |root| self.layoutPaneIds(root, layout, &count, out);
        return count;
    }

    pub fn collectTabPanes(
        self: *const Session,
        tab_index: u8,
        out: *[max_panes]PaneId,
    ) usize {
        if (tab_index >= self.tab_count) return 0;
        var count = self.collectLayoutPanes(&self.tabs[tab_index].layout, out);
        for (self.tabs[tab_index].popupSlice()) |pane_id| {
            std.debug.assert(count < out.len);
            out[count] = pane_id;
            count += 1;
        }
        return count;
    }

    pub fn removePane(self: *Session, id: PaneId) bool {
        for (self.panes.items, 0..) |*candidate, index| {
            if (candidate.id != id) continue;
            var tab_index: u8 = 0;
            while (tab_index < self.tab_count) : (tab_index += 1) {
                if (self.tabs[tab_index].zoomed_pane == id)
                    self.tabs[tab_index].zoomed_pane = null;
            }
            candidate.deinit();
            _ = self.panes.orderedRemove(index);
            return true;
        }
        return false;
    }

    fn layoutPaneIds(
        self: *const Session,
        node_id: Layout.NodeId,
        layout: *const Layout,
        count: *usize,
        out: *[max_panes]PaneId,
    ) void {
        if (count.* >= out.len) return;
        const node = layout.nodes[node_id];
        if (!node.active) return;
        switch (node.value) {
            .leaf => |pane_id| {
                if (count.* < out.len) {
                    out[count.*] = pane_id;
                    count.* += 1;
                }
            },
            .split => |split_value| {
                self.layoutPaneIds(split_value.first, layout, count, out);
                self.layoutPaneIds(split_value.second, layout, count, out);
            },
        }
    }
};

test "session owns pane terminal state" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();

    const id = try session.createPane(8, 2);
    const pane = session.pane(id).?;
    pane.feed("mnfld");
    try std.testing.expectEqual(@as(u32, 'm'), pane.screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'd'), pane.screen.row(0)[4].codepoint);
}

test "session applies configured scrollback limits to new panes" {
    var session = Session.initWithScrollback(
        std.testing.allocator,
        1,
        terminal_screen.max_scrollback_bytes,
    );
    defer session.deinit();
    const id = try session.createPane(2, 2);
    const pane_value = session.pane(id).?;

    for ("ABC") |value| {
        pane_value.feed(&.{value});
        pane_value.feed("\r\n");
    }
    try std.testing.expectEqual(@as(usize, 1), pane_value.screen.scrollbackLen());
    try std.testing.expect(pane_value.screen.scrollViewUp(1));
    try std.testing.expectEqual(@as(u32, 'B'), pane_value.screen.viewRow(0)[0].codepoint);
}

test "session manages multiple tabs with separate layouts" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();

    const first = try session.createPane(8, 2);
    const second = try session.createPane(8, 2);
    session.initActiveTab(first);
    try session.addTab(second);
    try std.testing.expectEqual(@as(u8, 2), session.tabsLen());
    const revision_before_rename = session.tabRevision();
    try session.renameActiveTab("editor");
    try std.testing.expectEqualStrings("editor", session.tabName(1));
    try std.testing.expect(session.tabRevision() != revision_before_rename);

    try std.testing.expect(session.activateTab(0));
    try std.testing.expectEqual(first, session.activeLayout().focused().?);
    _ = session.nextTab();
    try std.testing.expectEqual(@as(u8, 1), session.activeTabIndex());
    try std.testing.expectEqual(second, session.activeLayout().focused().?);
    _ = session.previousTab();
    try std.testing.expectEqual(@as(u8, 0), session.activeTabIndex());

    var layout_panes: [max_panes]PaneId = undefined;
    const active_count = session.collectLayoutPanes(session.activeLayout(), &layout_panes);
    try std.testing.expectEqual(@as(usize, 1), active_count);
    try std.testing.expectEqual(first, layout_panes[0]);
    try session.closeActiveTab();
    try std.testing.expectEqual(@as(u8, 1), session.tabsLen());
    try std.testing.expectError(error.LastTab, session.closeActiveTab());
}

test "pane zoom is tab-local and accepts tiled or popup panes" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();

    const left = try session.createPane(8, 2);
    const right = try session.createPane(8, 2);
    const popup = try session.createPane(8, 2);
    const other_tab = try session.createPane(8, 2);
    session.initActiveTab(left);
    try session.activeLayout().split(left, right, .vertical);
    try std.testing.expect(session.activeLayout().focusPane(left));

    try std.testing.expect(session.togglePaneZoom());
    try std.testing.expectEqual(left, session.zoomedPane().?);
    try std.testing.expectEqual(left, session.focusedPane().?);
    try session.addPopup(popup);
    try std.testing.expectEqual(@as(?PaneId, null), session.zoomedPane());

    try std.testing.expect(session.togglePaneZoom());
    try std.testing.expectEqual(popup, session.zoomedPane().?);
    try std.testing.expectEqual(popup, session.focusedPane().?);

    try session.addTab(other_tab);
    try std.testing.expectEqual(@as(?PaneId, null), session.zoomedPane());
    try std.testing.expect(session.activateTab(0));
    try std.testing.expectEqual(popup, session.zoomedPane().?);
    try std.testing.expect(session.removePopup(popup));
    try std.testing.expectEqual(@as(?PaneId, null), session.zoomedPane());
}

test "session PTY pool is not shared at one tab's pane limit" {
    var session = Session.initWithScrollback(std.testing.allocator, 0, 0);
    defer session.deinit();

    for (0..max_panes + 1) |_| _ = try session.createPane(1, 1);
    try std.testing.expectEqual(max_panes + 1, session.panes.items.len);
    try std.testing.expectEqual(max_tabs * max_panes, max_session_panes);
}

test "background pane activity is cleared when its tab is focused" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();

    const first = try session.createPane(8, 2);
    const popup = try session.createPane(8, 2);
    const second = try session.createPane(8, 2);
    session.initActiveTab(first);
    try session.addPopup(popup);
    try session.addTab(second);

    const revision_before = session.tabRevision();
    try std.testing.expect(session.markPaneActivity(popup));
    try std.testing.expect(session.tabHasActivity(0));
    try std.testing.expect(session.tabRevision() != revision_before);
    const marked_revision = session.tabRevision();
    try std.testing.expect(!session.markPaneActivity(popup));
    try std.testing.expectEqual(marked_revision, session.tabRevision());
    try std.testing.expect(!session.markPaneActivity(second));

    try std.testing.expect(session.activateTab(0));
    try std.testing.expect(!session.tabHasActivity(0));
}

test "tab popup stack pages vertically and never focuses the tiled layer" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(8, 2);
    const first_popup = try session.createPane(8, 2);
    const second_popup = try session.createPane(8, 2);
    const third_popup = try session.createPane(8, 2);
    session.initActiveTab(tiled);

    try session.addPopup(first_popup);
    try session.addPopup(second_popup);
    try session.addPopup(third_popup);
    try std.testing.expectEqual(third_popup, session.focusedPane().?);
    try std.testing.expectEqual(@as(usize, 3), session.activePopups().len);

    try std.testing.expect(session.pagePopup(.up));
    try std.testing.expectEqual(second_popup, session.focusedPane().?);
    try std.testing.expect(session.pagePopup(.up));
    try std.testing.expectEqual(first_popup, session.focusedPane().?);
    try std.testing.expect(session.pagePopup(.down));
    try std.testing.expectEqual(second_popup, session.focusedPane().?);
    try std.testing.expect(!session.pagePopup(.left));
    try std.testing.expectEqual(second_popup, session.focusedPane().?);

    const revision_before_hide = session.tabRevision();
    try std.testing.expect(session.togglePopupLayer());
    try std.testing.expect(session.tabRevision() != revision_before_hide);
    try std.testing.expectEqual(@as(usize, 0), session.activePopups().len);
    try std.testing.expect(session.tabHasHiddenPopups(0));
    try std.testing.expectEqual(tiled, session.focusedPane().?);
    try std.testing.expect(!session.pagePopup(.up));
    try std.testing.expect(session.togglePopupLayer());
    try std.testing.expectEqual(@as(usize, 3), session.activePopups().len);
    try std.testing.expect(!session.tabHasHiddenPopups(0));
    try std.testing.expectEqual(second_popup, session.focusedPane().?);

    var pane_ids: [max_panes]PaneId = undefined;
    const count = session.collectTabPanes(0, &pane_ids);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqual(tiled, pane_ids[0]);
    try std.testing.expectEqual(first_popup, pane_ids[1]);
    try std.testing.expectEqual(second_popup, pane_ids[2]);
    try std.testing.expectEqual(third_popup, pane_ids[3]);

    try std.testing.expect(session.removePopup(second_popup));
    try std.testing.expectEqual(third_popup, session.focusedPane().?);
    try std.testing.expect(session.removePopup(first_popup));
    try std.testing.expectEqual(third_popup, session.focusedPane().?);
    try std.testing.expect(session.removePopup(third_popup));
    try std.testing.expectEqual(tiled, session.focusedPane().?);
}

test "pane 1049 alternate screen preserves primary contents cursor and history" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createPane(4, 2);
    const pane_value = session.pane(id).?;

    pane_value.feed("P\r\nQ");
    const primary_history = pane_value.screen.scrollbackLen();
    const primary_cursor_row = pane_value.screen.cursor_row;
    const primary_cursor_col = pane_value.screen.cursor_col;
    pane_value.feed("\x1b[?1049hALT\r\nX\r\nY");
    try std.testing.expect(pane_value.alternate_active);
    try std.testing.expectEqual(@as(usize, 0), pane_value.screen.scrollbackLen());
    try std.testing.expectEqual(@as(u32, 'X'), pane_value.screen.row(0)[0].codepoint);

    pane_value.feed("\x1b[?1049l");
    try std.testing.expect(!pane_value.alternate_active);
    try std.testing.expectEqual(@as(u32, 'P'), pane_value.screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'Q'), pane_value.screen.row(1)[0].codepoint);
    try std.testing.expectEqual(primary_history, pane_value.screen.scrollbackLen());
    try std.testing.expectEqual(primary_cursor_row, pane_value.screen.cursor_row);
    try std.testing.expectEqual(primary_cursor_col, pane_value.screen.cursor_col);

    pane_value.feed("Z\x1b[?1049l");
    try std.testing.expectEqual(primary_cursor_row, pane_value.screen.cursor_row);
    try std.testing.expectEqual(primary_cursor_col, pane_value.screen.cursor_col);
}

test "pane search centers matches and navigates retained rows" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createPane(10, 2);
    const pane_value = session.pane(id).?;

    pane_value.feed("alpha\r\nbeta old\r\nother\r\nbeta new");
    try std.testing.expect(pane_value.searchScrollback("beta"));
    try std.testing.expectEqual(@as(usize, 0), pane_value.screen.viewOffset());
    try std.testing.expect(pane_value.searchPrevious());
    try std.testing.expect(pane_value.screen.viewOffset() != 0);
    try std.testing.expect(pane_value.searchNext());
    try std.testing.expectEqual(@as(usize, 0), pane_value.screen.viewOffset());
    try std.testing.expect(pane_value.searchNext());
    try std.testing.expect(pane_value.screen.viewOffset() != 0);
    try std.testing.expect(pane_value.searchPrevious());
    try std.testing.expectEqual(@as(usize, 0), pane_value.screen.viewOffset());
    try std.testing.expect(!pane_value.searchScrollback("missing"));
    try std.testing.expect(pane_value.clearSearch());
    try std.testing.expectEqual(@as(usize, 0), pane_value.searchSlice().len);
}

test "pane 47 preserves alternate contents while 1047 clears them on exit" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createPane(3, 2);
    const pane_value = session.pane(id).?;

    pane_value.feed("P\x1b[?47hA\x1b[?47l");
    try std.testing.expectEqual(@as(u32, 'P'), pane_value.screen.row(0)[0].codepoint);
    pane_value.feed("\x1b[?47h");
    try std.testing.expectEqual(@as(u32, 'A'), pane_value.screen.row(0)[0].codepoint);
    pane_value.feed("\x1b[?1047l\x1b[?47h");
    try std.testing.expectEqual(@as(u32, ' '), pane_value.screen.row(0)[0].codepoint);

    try pane_value.resize(5, 3);
    try std.testing.expectEqual(@as(usize, 5), pane_value.screen.cols);
    try std.testing.expectEqual(@as(usize, 3), pane_value.screen.rows);
    pane_value.feed("\x1b[?47l");
    try std.testing.expectEqual(@as(usize, 5), pane_value.screen.cols);
    try std.testing.expectEqual(@as(usize, 3), pane_value.screen.rows);
}

test "layout splits, navigates, closes, and recycles bounded nodes" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);
    var frame_value = layout.frame(120, 40);
    try std.testing.expectEqual(@as(u8, 2), frame_value.placement_count);
    try std.testing.expectEqual(@as(usize, 60), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 60), frame_value.dividers[0].rect.x);
    try std.testing.expectEqual(@as(PaneId, 2), layout.focused().?);

    const compact_frame = layout.frameWithGap(120, 40, 0);
    try std.testing.expectEqual(@as(u8, 0), compact_frame.divider_count);
    try std.testing.expectEqual(@as(usize, 60), compact_frame.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 60), compact_frame.placement(2).?.rect.x);
    try std.testing.expectEqual(@as(usize, 60), compact_frame.placement(2).?.rect.width);

    try layout.split(2, 3, .horizontal);
    frame_value = layout.frame(120, 40);
    try std.testing.expect(layout.focusDirection(&frame_value, .up));
    try std.testing.expectEqual(@as(PaneId, 2), layout.focused().?);
    try std.testing.expect(layout.focusDirection(&frame_value, .down));
    try std.testing.expectEqual(@as(PaneId, 3), layout.focused().?);
    try std.testing.expect(layout.focusDirection(&frame_value, .left));
    try std.testing.expectEqual(@as(PaneId, 1), layout.focused().?);
    layout.focusNext(&frame_value);
    try std.testing.expectEqual(@as(PaneId, 2), layout.focused().?);

    try layout.close(2);
    try std.testing.expectEqual(@as(PaneId, 3), layout.focused().?);
    try layout.close(3);
    try std.testing.expectEqual(@as(u8, 1), layout.pane_count);

    var next_id: PaneId = 4;
    for (0..100) |_| {
        try layout.split(1, next_id, .vertical);
        try layout.close(next_id);
        next_id += 1;
    }
    try std.testing.expectEqual(@as(u8, 1), layout.pane_count);
    try std.testing.expectError(error.LastPane, layout.close(1));
}

test "layout swaps the focused pane through nearest horizontal neighbors" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);
    try layout.split(2, 3, .vertical);
    const before = layout.frame(120, 40);
    const first_rect = before.placement(1).?.rect;
    const second_rect = before.placement(2).?.rect;
    const third_rect = before.placement(3).?.rect;
    try std.testing.expectEqual(@as(PaneId, 3), layout.focused().?);

    try std.testing.expect(layout.swapFocused(&before, .left));
    var after = layout.frame(120, 40);
    try std.testing.expectEqual(second_rect, after.placement(3).?.rect);
    try std.testing.expectEqual(third_rect, after.placement(2).?.rect);
    try std.testing.expectEqual(first_rect, after.placement(1).?.rect);
    try std.testing.expectEqual(@as(PaneId, 3), layout.focused().?);

    try std.testing.expect(layout.swapFocused(&after, .left));
    after = layout.frame(120, 40);
    try std.testing.expectEqual(first_rect, after.placement(3).?.rect);
    try std.testing.expect(!layout.swapFocused(&after, .left));
    try std.testing.expect(layout.swapFocused(&after, .right));
    after = layout.frame(120, 40);
    try std.testing.expectEqual(second_rect, after.placement(3).?.rect);
    try std.testing.expectEqual(@as(PaneId, 3), layout.focused().?);
}

test "layout resizing moves directional boundaries by five percent and preserves ratios" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);

    try std.testing.expect(layout.resizeDirection(
        120,
        40,
        0,
        3,
        .increase,
        .left,
    ));
    var frame_value = layout.frameWithGap(120, 40, 0);
    try std.testing.expectEqual(@as(usize, 54), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 66), frame_value.placement(2).?.rect.width);

    // The stored percentage, rather than a cell offset, survives an outer
    // terminal resize.
    frame_value = layout.frameWithGap(100, 40, 0);
    try std.testing.expectEqual(@as(usize, 45), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 55), frame_value.placement(2).?.rect.width);

    try std.testing.expect(layout.resizeDirection(
        120,
        40,
        0,
        3,
        .decrease,
        .left,
    ));
    frame_value = layout.frameWithGap(120, 40, 0);
    try std.testing.expectEqual(@as(usize, 60), frame_value.placement(1).?.rect.width);
    try std.testing.expect(!layout.resizeDirection(
        120,
        40,
        0,
        3,
        .increase,
        .right,
    ));
}

test "layout resizing respects framed pane minimums and nested boundaries" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);
    try layout.split(2, 3, .horizontal);

    try std.testing.expect(layout.resizeDirection(
        80,
        40,
        0,
        3,
        .increase,
        .up,
    ));
    var frame_value = layout.frameWithGap(80, 40, 0);
    try std.testing.expectEqual(@as(usize, 18), frame_value.placement(2).?.rect.height);
    try std.testing.expectEqual(@as(usize, 22), frame_value.placement(3).?.rect.height);

    var changed = true;
    while (changed) {
        changed = layout.resizeDirection(80, 40, 0, 3, .increase, .left);
    }
    frame_value = layout.frameWithGap(80, 40, 0);
    try std.testing.expectEqual(@as(usize, 3), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 77), frame_value.placement(3).?.rect.width);
}

test "directionless resize follows the focused pane's nearest split" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);
    try std.testing.expect(layout.resizeFocused(100, 30, 0, 3, .increase));
    var frame_value = layout.frameWithGap(100, 30, 0);
    try std.testing.expectEqual(@as(usize, 45), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 55), frame_value.placement(2).?.rect.width);
    try std.testing.expect(layout.resizeFocused(100, 30, 0, 3, .decrease));
    frame_value = layout.frameWithGap(100, 30, 0);
    try std.testing.expectEqual(@as(usize, 50), frame_value.placement(1).?.rect.width);
}

test "layout mouse boundaries hit both full-frame sides and move exactly" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .vertical);

    const first_side = layout.hitBoundary(120, 40, 0, 59, 12).?;
    const second_side = layout.hitBoundary(120, 40, 0, 60, 12).?;
    try std.testing.expectEqual(first_side.handle, second_side.handle);
    try std.testing.expectEqual(@as(usize, 60), first_side.boundary);
    try std.testing.expect(layout.hitBoundary(120, 40, 0, 58, 12) == null);

    try std.testing.expect(layout.moveBoundary(
        first_side.handle,
        120,
        40,
        0,
        3,
        75,
    ));
    var frame_value = layout.frameWithGap(120, 40, 0);
    try std.testing.expectEqual(@as(usize, 75), frame_value.placement(1).?.rect.width);
    try std.testing.expectEqual(@as(usize, 45), frame_value.placement(2).?.rect.width);

    try std.testing.expect(layout.moveBoundary(
        first_side.handle,
        120,
        40,
        0,
        3,
        1,
    ));
    frame_value = layout.frameWithGap(120, 40, 0);
    try std.testing.expectEqual(@as(usize, 3), frame_value.placement(1).?.rect.width);
}

test "layout mouse boundary hit-testing supports divider gaps" {
    var layout = Layout.init(1);
    try layout.split(1, 2, .horizontal);
    const hit = layout.hitBoundary(80, 41, 1, 20, 20).?;
    try std.testing.expectEqual(Axis.horizontal, hit.handle.axis);
    try std.testing.expectEqual(@as(usize, 20), hit.boundary);
    try std.testing.expect(layout.moveBoundary(hit.handle, 80, 41, 1, 1, 25));
    const frame_value = layout.frameWithGap(80, 41, 1);
    try std.testing.expectEqual(@as(usize, 25), frame_value.placement(1).?.rect.height);
    try std.testing.expectEqual(@as(usize, 26), frame_value.placement(2).?.rect.y);
}

test "pane retains bounded Tiz graphics and clears them on resize" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    session.graphics_bytes = 32 * 1024;
    const id = try session.createPane(8, 3);
    const value = session.pane(id).?;

    value.feed("\x1b_Ga=T,f=32,s=9,v=18,c=1,r=1,o=z,m=0;AAAA\x1b\\");
    try std.testing.expectEqual(@as(usize, 1), value.graphics.commandSlice().len);
    try value.resize(9, 3);
    try std.testing.expectEqual(@as(usize, 0), value.graphics.commandSlice().len);
}

test "resize retains a fragmented PNG and oversized redraws preserve the previous image" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createPane(20, 10);
    const pane_value = session.pane(id).?;
    pane_value.feed("\x1b_Ga=T,f=32,s=1,v=1,c=1,r=1,o=z;AAAA\x1b\\");
    const start = "\x1b_Ga=T,t=d,f=100,c=6,r=3,C=1,q=2,i=7,m=1;CCCC\x1b\\";
    const end = "\x1b_Gm=0;DDDD\x1b\\";
    pane_value.feed(start);
    try pane_value.resize(22, 11);
    try std.testing.expectEqual(@as(usize, 0), pane_value.graphics.commandSlice().len);
    pane_value.feed(end);
    try std.testing.expectEqual(@as(usize, 2), pane_value.graphics.commandSlice().len);
    const revision = pane_value.graphics.revision;
    pane_value.feed(start);
    pane_value.feed("\x1b_Gm=1;");
    const oversized: [terminal.graphics.max_control_string_bytes]u8 = @splat('A');
    pane_value.feed(&oversized);
    pane_value.feed("\x1b\\");
    pane_value.feed(end);
    try std.testing.expectEqual(revision, pane_value.graphics.revision);
    try std.testing.expectEqual(@as(usize, 2), pane_value.graphics.commandSlice().len);
}
