// remap.zig — RetroArch-style control remapping for vgame
//
// Provides a ControlRemapper that lets the user re-bind gamepad buttons,
// triggers, sticks, and keyboard keys to game actions. The UI is a simple
// state machine with three modes:
//
//   list    — shows all actions with current bindings; navigate with
//             up/down, press Enter/A to remap, T to test, S to save,
//             L to load, Escape to exit
//   waiting — "Press any button/stick/key for <action>..." — captures
//             the next input and binds it
//   testing — live display of all actions; active ones are highlighted
//
// Bindings are saved to a simple text file:
//   action_name:gamepad:button:left_face_left
//   action_name:gamepad:trigger:right_trigger:0.100000
//   action_name:keyboard:key:space
//
// Usage in a game:
//   var mut = try vgame.MutableBindings.init(allocator, action_count);
//   defer mut.deinit();
//   mut.copyFrom(default_bindings);
//   const live = mut.toInputBindings();
//   var input = vgame.InputManager.init(allocator, &live, action_count, 0);
//
//   var remap = vgame.ControlRemapper.init(
//       &mut, &input, action_names, "controls.cfg");
//   while (remap.update(delta)) {
//       var ctx = app.beginRender(); defer ctx.end();
//       remap.draw(ctx.screen.size);
//   }
//   // After exiting, live bindings are updated — input sees new mappings

const std = @import("std");
const rl = @import("raylib");
const Vector2 = rl.Vector2;
const InputManager = @import("input.zig").InputManager;
const InputBindings = @import("input.zig").InputBindings;
const KeyBinding = @import("input.zig").KeyBinding;
const GamepadBinding = @import("input.zig").GamepadBinding;
const DetectedInput = @import("input.zig").DetectedInput;

// ── MutableBindings ───────────────────────────────────────────────

/// Mutable copy of InputBindings. The game creates one of these, then
/// creates an InputBindings from it via toInputBindings(). The
/// ControlRemapper modifies this struct in place; because InputBindings
/// points at the same underlying arrays, the InputManager immediately
/// sees the updated bindings.
pub const MutableBindings = struct {
    gamepad: []?GamepadBinding,
    keyboard: []?KeyBinding,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, action_count: usize) !MutableBindings {
        return .{
            .gamepad = try allocator.alloc(?GamepadBinding, action_count),
            .keyboard = try allocator.alloc(?KeyBinding, action_count),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MutableBindings) void {
        self.allocator.free(self.gamepad);
        self.allocator.free(self.keyboard);
    }

    /// Create an InputBindings (const slices) pointing at the same memory.
    /// The InputManager reads through these slices; modifying this
    /// MutableBindings updates what the InputManager sees.
    pub fn toInputBindings(self: *const MutableBindings) InputBindings {
        return .{
            .gamepad = self.gamepad,
            .keyboard = self.keyboard,
        };
    }

    /// Copy values from a const InputBindings (e.g. the game's defaults).
    pub fn copyFrom(self: *MutableBindings, src: InputBindings) void {
        const gp_len = @min(src.gamepad.len, self.gamepad.len);
        for (0..gp_len) |i| self.gamepad[i] = src.gamepad[i];
        const kb_len = @min(src.keyboard.len, self.keyboard.len);
        for (0..kb_len) |i| self.keyboard[i] = src.keyboard[i];
    }
};

// ── Standalone load (for startup, no InputManager needed) ─────────

/// Load bindings from a file without needing a ControlRemapper or
/// InputManager. Used at game startup to restore saved bindings.
pub fn loadBindings(
    bindings: *MutableBindings,
    action_names: []const []const u8,
    config_path: []const u8,
) !void {
    std.debug.print("loadBindings: reading from '{s}'\n", .{config_path});
    const file = try std.fs.cwd().openFile(config_path, .{});
    defer file.close();

    var buf: [4096]u8 = undefined;
    const len = try file.readAll(&buf);
    const content_data = buf[0..len];

    var line_iter = std.mem.splitScalar(u8, content_data, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;

        var parts: [5][]const u8 = @splat("");
        var part_count: usize = 0;
        var iter = std.mem.splitScalar(u8, line, ':');
        while (iter.next()) |part| {
            if (part_count < 5) parts[part_count] = part;
            part_count += 1;
        }
        if (part_count < 2) continue;

        const action_name = parts[0];
        const source = parts[1];

        var action_idx: ?usize = null;
        for (0..action_names.len) |i| {
            if (std.mem.eql(u8, action_names[i], action_name)) {
                action_idx = i;
                break;
            }
        }
        const idx = action_idx orelse continue;

        if (std.mem.eql(u8, source, "none")) {
            if (idx < bindings.gamepad.len) bindings.gamepad[idx] = null;
            if (idx < bindings.keyboard.len) bindings.keyboard[idx] = null;
        } else if (std.mem.eql(u8, source, "gamepad")) {
            if (part_count < 4) continue;
            const binding_type = parts[2];
            const value_str = parts[3];

            if (std.mem.eql(u8, binding_type, "button")) {
                const btn = std.meta.stringToEnum(rl.GamepadButton, value_str) orelse continue;
                if (idx < bindings.gamepad.len) {
                    bindings.gamepad[idx] = .{ .button = btn };
                }
            } else if (std.mem.eql(u8, binding_type, "trigger")) {
                const axis = std.meta.stringToEnum(rl.GamepadAxis, value_str) orelse continue;
                var threshold: f32 = 0.1;
                if (part_count >= 5) {
                    threshold = std.fmt.parseFloat(f32, parts[4]) catch 0.1;
                }
                if (idx < bindings.gamepad.len) {
                    bindings.gamepad[idx] = .{ .trigger = axis, .threshold = threshold };
                }
            }
        } else if (std.mem.eql(u8, source, "keyboard")) {
            if (part_count < 4) continue;
            const key = std.meta.stringToEnum(rl.KeyboardKey, parts[3]) orelse continue;
            if (idx < bindings.keyboard.len) {
                bindings.keyboard[idx] = .{ .key = key };
            }
        }
    }
}


// ── Remap state machine ───────────────────────────────────────────

pub const RemapState = enum {
    list, // showing list of actions + current bindings
    waiting, // waiting for input to bind to selected action
    testing, // live test mode — shows active controls
};


// ── Helper: zero-terminate a string for raylib ────────────────────
threadlocal var zterm_buf: [128]u8 = @splat(0);
fn zterm(s: []const u8) [:0]const u8 {
    const len = @min(s.len, zterm_buf.len - 1);
    @memcpy(zterm_buf[0..len], s[0..len]);
    zterm_buf[len] = 0;
    return zterm_buf[0..len :0];
}

pub const ControlRemapper = struct {
    state: RemapState = .list,
    selected: usize = 0,
    action_names: []const []const u8,
    bindings: *MutableBindings,
    input: *InputManager,
    config_path: []const u8,

    // Transient UI message (e.g. "Saved!", "Loaded!", "Unbound!")
    message: ?[]const u8 = null,
    message_timer: f32 = 0,

    // Navigation edge tracking (avoid repeat on hold)
    prev_up: bool = false,
    prev_down: bool = false,
    prev_enter: bool = false,

    // For waiting state — need to wait for all inputs to release before
    // capturing the next press (otherwise the button that opened the
    // remap dialog is immediately captured)
    wait_release: bool = true,

    // For testing state — track previous button states for edge detection
    test_prev: [18]bool = @splat(false),

    // Scroll offset for long action lists
    scroll_offset: usize = 0,
    max_visible: usize = 12,

    pub fn init(
        bindings: *MutableBindings,
        input: *InputManager,
        action_names: []const []const u8,
        config_path: []const u8,
    ) ControlRemapper {
        return .{
            .action_names = action_names,
            .bindings = bindings,
            .input = input,
            .config_path = config_path,
        };
    }

    /// Update the remapper state machine. Call once per frame.
    /// Returns true while the remapper is active, false when the user
    /// exits (Escape from list state). After exit, the bindings are
    /// already updated in the MutableBindings.
    pub fn update(self: *ControlRemapper, delta: f32) bool {
        // Decay message timer
        if (self.message_timer > 0) {
            self.message_timer -= delta;
            if (self.message_timer <= 0) self.message = null;
        }

        switch (self.state) {
            .list => return self.updateList(),
            .waiting => return self.updateWaiting(),
            .testing => return self.updateTesting(),
        }
    }

    fn updateList(self: *ControlRemapper) bool {
        const action_count = self.action_names.len;

        // Navigation (edge-triggered)
        const cur_up = rl.isKeyDown(.up) or self.input.isGamepadButtonDown(.left_face_up);
        const cur_down = rl.isKeyDown(.down) or self.input.isGamepadButtonDown(.left_face_down);

        if (cur_up and !self.prev_up) {
            if (self.selected > 0) self.selected -= 1;
            if (self.selected < self.scroll_offset) self.scroll_offset = self.selected;
        }
        if (cur_down and !self.prev_down) {
            if (self.selected < action_count - 1) self.selected += 1;
            if (self.selected >= self.scroll_offset + self.max_visible) {
                self.scroll_offset = self.selected - self.max_visible + 1;
            }
        }
        self.prev_up = cur_up;
        self.prev_down = cur_down;

        // Enter / A button — start remapping selected action
        const cur_enter = rl.isKeyPressed(.enter) or
            (self.input.isGamepadButtonDown(.right_face_down) and
             !self.prev_enter);
        if (cur_enter) {
            self.state = .waiting;
            self.wait_release = true;
            self.prev_enter = true;
            return true;
        }
        // Track enter for edge detection (gamepad button is continuous)
        self.prev_enter = self.input.isGamepadButtonDown(.right_face_down);

        // T — test mode
        if (rl.isKeyPressed(.t)) {
            self.state = .testing;
            return true;
        }

        // S — save
        if (rl.isKeyPressed(.s)) {
            self.save() catch {
                self.setMessage("Save failed! (dir not writable)", 2.0);
                return true;
            };
            self.setMessage("Saved!", 2.0);
        }

        // L — load
        if (rl.isKeyPressed(.l)) {
            self.load() catch {
                self.setMessage("No saved config", 2.0);
                return true;
            };
            self.setMessage("Loaded!", 2.0);
        }

        // U — unbind selected
        if (rl.isKeyPressed(.u)) {
            self.bindings.gamepad[self.selected] = null;
            self.bindings.keyboard[self.selected] = null;
            self.setMessage("Unbound!", 2.0);
        }

        // Escape / Start — exit remap mode (NOT the game)
        if (rl.isKeyPressed(.escape) or self.input.isGamepadButtonDown(.middle_right)) {
            std.debug.print("Remap list: ESC pressed — exiting remap mode\n", .{});
            return false;
        }

        return true;
    }

    fn updateWaiting(self: *ControlRemapper) bool {
        // Escape — cancel
        if (rl.isKeyPressed(.escape) or self.input.isGamepadButtonDown(.middle_right)) {
            std.debug.print("Remap waiting: ESC pressed — canceling\n", .{});
            self.state = .list;
            return true;
        }

        // Wait for all inputs to be released before capturing
        if (self.wait_release) {
            const gp = self.input.detectAnyGamepadInput();
            const key = InputManager.detectAnyKey();
            if (gp == null and key == null) {
                self.wait_release = false;
            }
            return true;
        }

        // Check for gamepad input
        if (self.input.detectAnyGamepadInput()) |detected| {
            switch (detected) {
                .button => |btn| {
                    self.bindings.gamepad[self.selected] = .{ .button = btn };
                },
                .trigger => |t| {
                    self.bindings.gamepad[self.selected] = .{
                        .trigger = t.axis,
                        .threshold = 0.1,
                    };
                },
                .stick => |s| {
                    // For stick axes, bind as a trigger with threshold.
                    // The sign of the value determines direction.
                    self.bindings.gamepad[self.selected] = .{
                        .trigger = s.axis,
                        .threshold = if (s.value > 0) 0.1 else -0.1,
                    };
                },
                .key => {
                    // Keys are handled separately via detectAnyKey()
                    // This case should not be reached from detectAnyGamepadInput()
                },
            }
            self.state = .list;
            self.setMessage("Bound!", 1.5);
            return true;
        }

        // Check for keyboard input
        if (InputManager.detectAnyKey()) |key| {
            if (key != .escape) {
                self.bindings.keyboard[self.selected] = .{ .key = key };
                self.state = .list;
                self.setMessage("Bound!", 1.5);
            }
            return true;
        }

        return true;
    }

    fn updateTesting(self: *ControlRemapper) bool {
        // Escape / Start — return to list
        if (rl.isKeyPressed(.escape) or self.input.isGamepadButtonDown(.middle_right)) {
            self.state = .list;
            return true;
        }

        // Track previous button states for edge detection
        for (1..18) |b| {
            const btn: rl.GamepadButton = @enumFromInt(b);
            self.test_prev[b] = self.input.isGamepadButtonDown(btn);
        }

        return true;
    }

    /// Draw the remapper UI. Call inside a render context (between
    /// app.beginRender() and ctx.end()).
    pub fn draw(self: *const ControlRemapper, field_size: Vector2) void {
        switch (self.state) {
            .list => self.drawList(field_size),
            .waiting => self.drawWaiting(field_size),
            .testing => self.drawTesting(field_size),
        }
    }

    fn drawList(self: *const ControlRemapper, field_size: Vector2) void {
        const cx = field_size.x / 2;
        const title = "CONTROL MAPPING";
        const title_size: i32 = 40;
        const tw = rl.measureText(title, title_size);
        rl.drawText(title, @as(i32, @intFromFloat(cx)) - @divTrunc(tw, 2), 30, title_size, rl.Color.green);

        // Gamepad name
        if (self.input.isGamepadConnected()) {
            const name = self.input.gamepadName();
            if (name.len > 0) {
                const nw = rl.measureText(name, 18);
                rl.drawText(name, @as(i32, @intFromFloat(cx)) - @divTrunc(nw, 2), 75, 18, rl.Color.gray);
            }
        }

        const font_size: i32 = 24;
        const line_h: i32 = 32;
        const start_y: i32 = 110;

        const visible_end = @min(self.scroll_offset + self.max_visible, self.action_names.len);

        for (self.scroll_offset..visible_end) |i| {
            const y = start_y + @as(i32, @intCast(i - self.scroll_offset)) * line_h;
            const is_selected = (i == self.selected);

            // Highlight selected row
            if (is_selected) {
                rl.drawRectangleRec(
                    .{ .x = 100, .y = @as(f32, @floatFromInt(y - 4)), .width = field_size.x - 200, .height = @as(f32, @floatFromInt(line_h)) },
                    .{ .r = 20, .g = 50, .b = 100, .a = 180 },
                );
            }

            // Action name
            const name = self.action_names[i];
            rl.drawText(zterm(name), 120, y, font_size, if (is_selected) rl.Color.yellow else rl.Color.white);

            // Current binding description
            const desc = self.bindingDescription(i);
            const desc_color: rl.Color = if (desc.len > 0) rl.Color.green else rl.Color.gray;
            rl.drawText(desc, 400, y, font_size, desc_color);
        }

        // Scroll indicator
        if (self.action_names.len > self.max_visible) {
            rl.drawText("^", @as(i32, @intFromFloat(cx)) + 300, start_y - 30, 20, rl.Color.gray);
            rl.drawText("v", @as(i32, @intFromFloat(cx)) + 300, start_y + @as(i32, @intCast(self.max_visible)) * line_h, 20, rl.Color.gray);
        }

        // Footer instructions
        const footer_y: i32 = @as(i32, @intFromFloat(field_size.y)) - 90;
        const footer_size: i32 = 18;
        const footer_lines = [_][:0]const u8{
            "Enter/A: Remap    T: Test    S: Save    L: Load    U: Unbind",
            "Escape/Start: Exit",
        };
        for (footer_lines, 0..) |line, idx| {
            const lw = rl.measureText(line, footer_size);
            rl.drawText(line, @as(i32, @intFromFloat(cx)) - @divTrunc(lw, 2), footer_y + @as(i32, @intCast(idx)) * 24, footer_size, rl.Color.gray);
        }

        // Transient message
        if (self.message) |msg| {
            const mw = rl.measureText(zterm(msg), 30);
            rl.drawText(zterm(msg), @as(i32, @intFromFloat(cx)) - @divTrunc(mw, 2), @as(i32, @intFromFloat(field_size.y)) - 120, 30, rl.Color.yellow);
        }
    }

    fn drawWaiting(self: *const ControlRemapper, field_size: Vector2) void {
        const cx = field_size.x / 2;
        const cy = field_size.y / 2;

        // Dark overlay
        rl.drawRectangleRec(
            .{ .x = 0, .y = 0, .width = field_size.x, .height = field_size.y },
            .{ .r = 0, .g = 0, .b = 0, .a = 160 },
        );

        const action_name = self.action_names[self.selected];

        // "Press any button..."
        var buf: [128]u8 = undefined;
        const prompt = std.fmt.bufPrintZ(&buf, "Press any button/stick/key for {s}", .{action_name}) catch "Press any input";
        const pw = rl.measureText(prompt, 32);
        rl.drawText(prompt, @as(i32, @intFromFloat(cx)) - @divTrunc(pw, 2), @as(i32, @intFromFloat(cy)) - 40, 32, rl.Color.green);

        const hint = "Escape to cancel";
        const hw = rl.measureText(hint, 20);
        rl.drawText(hint, @as(i32, @intFromFloat(cx)) - @divTrunc(hw, 2), @as(i32, @intFromFloat(cy)) + 20, 20, rl.Color.gray);
    }

    fn drawTesting(self: *const ControlRemapper, field_size: Vector2) void {
        const cx = field_size.x / 2;
        const title = "TEST CONTROLS";
        const title_size: i32 = 36;
        const tw = rl.measureText(title, title_size);
        rl.drawText(title, @as(i32, @intFromFloat(cx)) - @divTrunc(tw, 2), 30, title_size, rl.Color.green);

        const font_size: i32 = 22;
        const line_h: i32 = 30;
        const start_y: i32 = 90;

        for (0..self.action_names.len) |i| {
            const y = start_y + @as(i32, @intCast(i)) * line_h;
            if (y > @as(i32, @intFromFloat(field_size.y)) - 80) break;

            const name = self.action_names[i];
            rl.drawText(zterm(name), 120, y, font_size, rl.Color.white);

            // Check if action is currently active
            const active = self.input.isDown(i);
            const pressed = self.input.isPressed(i);

            if (active) {
                // Draw a filled bar to indicate active
                rl.drawRectangleRec(
                    .{ .x = 400, .y = @as(f32, @floatFromInt(y)), .width = 200, .height = @as(f32, @floatFromInt(font_size)) },
                    if (pressed) rl.Color.yellow else rl.Color.green,
                );
                rl.drawText("ACTIVE", 410, y, font_size, rl.Color.black);
            } else {
                rl.drawText("---", 410, y, font_size, rl.Color.gray);
            }
        }

        const hint = "Escape/Start to return";
        const hw = rl.measureText(hint, 20);
        rl.drawText(hint, @as(i32, @intFromFloat(cx)) - @divTrunc(hw, 2), @as(i32, @intFromFloat(field_size.y)) - 50, 20, rl.Color.gray);
    }

    // ── Helpers ──

    fn bindingDescription(self: *const ControlRemapper, idx: usize) [:0]const u8 {
        if (idx < self.bindings.gamepad.len) {
            if (self.bindings.gamepad[idx]) |gp| {
                if (gp.button) |btn| {
                    return gamepadButtonName(btn);
                }
                if (gp.trigger) |axis| {
                    return gamepadAxisName(axis, gp.threshold);
                }
            }
        }
        if (idx < self.bindings.keyboard.len) {
            if (self.bindings.keyboard[idx]) |kb| {
                return keyName(kb.key);
            }
        }
        return "unbound";
    }

    /// Static buffer for binding descriptions. One per ControlRemapper
    /// instance, reused each frame. Sufficient since draw() is called
    /// once per frame and only one description is displayed at a time
    /// per row (the buffer is overwritten for each row).

    fn setMessage(self: *ControlRemapper, msg: []const u8, duration: f32) void {
        self.message = msg;
        self.message_timer = duration;
    }

    // ── Save / Load ──

    pub fn save(self: *const ControlRemapper) !void {
        std.debug.print("Remap save: writing to '{s}'\n", .{self.config_path});
        // Create parent directory if it doesn't exist (e.g. XDG_CONFIG_HOME/app/)
        if (std.fs.path.dirname(self.config_path)) |dir_path| {
            std.fs.cwd().makePath(dir_path) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }
        const file = try std.fs.cwd().createFile(self.config_path, .{ .truncate = true });
        defer file.close();

        var buf: [256]u8 = undefined;
        try file.writeAll("# vgame control bindings v1\n");

        for (0..self.action_names.len) |i| {
            const name = self.action_names[i];

            // Gamepad binding
            if (i < self.bindings.gamepad.len) {
                if (self.bindings.gamepad[i]) |gp| {
                    if (gp.button) |btn| {
                        const line = std.fmt.bufPrint(&buf, "{s}:gamepad:button:{s}\n", .{ name, @tagName(btn) }) catch continue;
                        try file.writeAll(line);
                        continue;
                    }
                    if (gp.trigger) |axis| {
                        const line = std.fmt.bufPrint(&buf, "{s}:gamepad:trigger:{s}:{d}\n", .{ name, @tagName(axis), gp.threshold }) catch continue;
                        try file.writeAll(line);
                        continue;
                    }
                }
            }

            // Keyboard binding
            if (i < self.bindings.keyboard.len) {
                if (self.bindings.keyboard[i]) |kb| {
                    const line = std.fmt.bufPrint(&buf, "{s}:keyboard:key:{s}\n", .{ name, @tagName(kb.key) }) catch continue;
                    try file.writeAll(line);
                    continue;
                }
            }

            // Unbound
            const line = std.fmt.bufPrint(&buf, "{s}:none\n", .{name}) catch continue;
            try file.writeAll(line);
        }
    }

    pub fn load(self: *ControlRemapper) !void {
        std.debug.print("Remap load: reading from '{s}'\n", .{self.config_path});
        const file = try std.fs.cwd().openFile(self.config_path, .{});
        defer file.close();

        var buf: [4096]u8 = undefined;
        const len = try file.readAll(&buf);
        const content = buf[0..len];

        var line_iter = std.mem.splitScalar(u8, content, '\n');
        while (line_iter.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;

            // Parse: action_name:source:type:value[:threshold]
            var parts: [5][]const u8 = @splat("");
            var part_count: usize = 0;
            var iter = std.mem.splitScalar(u8, line, ':');
            while (iter.next()) |part| {
                if (part_count < 5) parts[part_count] = part;
                part_count += 1;
            }
            if (part_count < 2) continue;

            const action_name = parts[0];
            const source = parts[1];

            // Find action index
            var action_idx: ?usize = null;
            for (0..self.action_names.len) |i| {
                if (std.mem.eql(u8, self.action_names[i], action_name)) {
                    action_idx = i;
                    break;
                }
            }
            const idx = action_idx orelse continue;

            if (std.mem.eql(u8, source, "none")) {
                if (idx < self.bindings.gamepad.len) self.bindings.gamepad[idx] = null;
                if (idx < self.bindings.keyboard.len) self.bindings.keyboard[idx] = null;
            } else if (std.mem.eql(u8, source, "gamepad")) {
                if (part_count < 4) continue;
                const binding_type = parts[2];
                const value_str = parts[3];

                if (std.mem.eql(u8, binding_type, "button")) {
                    const btn = std.meta.stringToEnum(rl.GamepadButton, value_str) orelse continue;
                    if (idx < self.bindings.gamepad.len) {
                        self.bindings.gamepad[idx] = .{ .button = btn };
                    }
                } else if (std.mem.eql(u8, binding_type, "trigger")) {
                    const axis = std.meta.stringToEnum(rl.GamepadAxis, value_str) orelse continue;
                    var threshold: f32 = 0.1;
                    if (part_count >= 5) {
                        threshold = std.fmt.parseFloat(f32, parts[4]) catch 0.1;
                    }
                    if (idx < self.bindings.gamepad.len) {
                        self.bindings.gamepad[idx] = .{ .trigger = axis, .threshold = threshold };
                    }
                }
            } else if (std.mem.eql(u8, source, "keyboard")) {
                if (part_count < 4) continue;
                const key = std.meta.stringToEnum(rl.KeyboardKey, parts[3]) orelse continue;
                if (idx < self.bindings.keyboard.len) {
                    self.bindings.keyboard[idx] = .{ .key = key };
                }
            }
        }
    }
};

// ── Name formatting helpers ───────────────────────────────────────

threadlocal var desc_buf: [64]u8 = @splat(0);

fn gamepadButtonName(btn: rl.GamepadButton) [:0]const u8 {
    const buf = &desc_buf;
    // Human-friendly names
    const human = switch (btn) {
        .left_face_up => "D-Pad Up",
        .left_face_down => "D-Pad Down",
        .left_face_left => "D-Pad Left",
        .left_face_right => "D-Pad Right",
        .right_face_up => "Y",
        .right_face_down => "A",
        .right_face_left => "X",
        .right_face_right => "B",
        .left_trigger_1 => "LB",
        .left_trigger_2 => "LT",
        .right_trigger_1 => "RB",
        .right_trigger_2 => "RT",
        .middle_left => "Back",
        .middle => "Guide",
        .middle_right => "Start",
        .left_thumb => "LS Click",
        .right_thumb => "RS Click",
        .unknown => "Unknown",
    };
    const len = @min(human.len, buf.len - 1);
    @memcpy(buf[0..len], human[0..len]);
    buf[len] = 0;
    return buf[0..len :0];
}

fn gamepadAxisName(axis: rl.GamepadAxis, threshold: f32) [:0]const u8 {
    const buf = &desc_buf;
    const base_name = switch (axis) {
        .left_x => if (threshold > 0) "LS Right" else "LS Left",
        .left_y => if (threshold > 0) "LS Down" else "LS Up",
        .right_x => if (threshold > 0) "RS Right" else "RS Left",
        .right_y => if (threshold > 0) "RS Down" else "RS Up",
        .left_trigger => "LT",
        .right_trigger => "RT",
    };
    const len = @min(base_name.len, buf.len - 1);
    @memcpy(buf[0..len], base_name[0..len]);
    buf[len] = 0;
    return buf[0..len :0];
}

fn keyName(key: rl.KeyboardKey) [:0]const u8 {
    const buf = &desc_buf;
    const human = switch (key) {
        .space => "Space",
        .enter => "Enter",
        .tab => "Tab",
        .backspace => "Backspace",
        .escape => "Escape",
        .delete => "Delete",
        .insert => "Insert",
        .up => "Up",
        .down => "Down",
        .left => "Left",
        .right => "Right",
        .page_up => "Page Up",
        .page_down => "Page Down",
        .home => "Home",
        .end => "End",
        .left_shift => "L-Shift",
        .left_control => "L-Ctrl",
        .left_alt => "L-Alt",
        .right_shift => "R-Shift",
        .right_control => "R-Ctrl",
        .right_alt => "R-Alt",
        else => blk: {
            // For letter/number keys, use the tag name capitalized
            const name = @tagName(key);
            const len = @min(name.len, buf.len - 1);
            @memcpy(buf[0..len], name[0..len]);
            // Capitalize first letter
            if (len > 0 and buf[0] >= 'a' and buf[0] <= 'z') buf[0] -= 32;
            buf[len] = 0;
            break :blk buf[0..len :0];
        },
    };
    if (human.ptr == buf.ptr) return human; // already written to buf
    const len = @min(human.len, buf.len - 1);
    @memcpy(buf[0..len], human[0..len]);
    buf[len] = 0;
    return buf[0..len :0];
}