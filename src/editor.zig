const std = @import("std");
const posix = std.posix;
const terminal = @import("terminal.zig");
const Term = terminal.Term;
const completion = @import("completion.zig");
const history_expansion = @import("history_expansion.zig");
const render = @import("render.zig");

pub fn ArrayList(comptime T: type) type {
    return std.array_list.AlignedManaged(T, null);
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_size: usize) ?[]u8 {
    var path_z: [4096:0]u8 = undefined;
    const pz = completion.toCStr(&path_z, path) orelse return null;
    const fd = posix.system.open(pz.ptr, posix.system.O{ .ACCMODE = .RDONLY }, 0);
    if (posix.errno(fd) != .SUCCESS) return null;
    defer _ = posix.system.close(@intCast(fd));

    var list = ArrayList(u8).init(allocator);
    defer list.deinit();

    var chunk: [4096]u8 = undefined;
    while (list.items.len < max_size) {
        const to_read = @min(chunk.len, max_size - list.items.len);
        const rc = posix.system.read(@intCast(fd), &chunk, to_read);
        if (posix.errno(rc) != .SUCCESS or rc == 0) break;
        list.appendSlice(chunk[0..@intCast(rc)]) catch break;
    }
    return list.toOwnedSlice() catch null;
}

pub fn writeFile(path: []const u8, content: []const u8) !void {
    var path_z: [4096:0]u8 = undefined;
    const pz = completion.toCStr(&path_z, path) orelse return error.PathTooLong;
    const fd = posix.system.open(pz.ptr, posix.system.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (posix.errno(fd) != .SUCCESS) return error.OpenFailed;
    defer _ = posix.system.close(@intCast(fd));

    var total: usize = 0;
    while (total < content.len) {
        const rc = posix.system.write(@intCast(fd), content.ptr + total, content.len - total);
        if (posix.errno(rc) != .SUCCESS or rc == 0) return error.WriteFailed;
        total += @intCast(rc);
    }
}

pub fn deleteFile(path: []const u8) void {
    var path_z: [4096:0]u8 = undefined;
    if (completion.toCStr(&path_z, path)) |pz| _ = posix.system.unlink(pz.ptr);
}

pub const CompletionCache = struct {
    allocator: std.mem.Allocator,
    prefix: ?[]u8 = null,
    candidates: ArrayList([]const u8),
    empty_token: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) CompletionCache {
        return .{
            .allocator = allocator,
            .prefix = null,
            .candidates = ArrayList([]const u8).init(allocator),
            .empty_token = null,
        };
    }

    pub fn deinit(self: *CompletionCache) void {
        self.clear();
        self.candidates.deinit();
    }

    pub fn clear(self: *CompletionCache) void {
        if (self.prefix) |p| {
            self.allocator.free(p);
            self.prefix = null;
        }
        if (self.empty_token) |t| {
            self.allocator.free(t);
            self.empty_token = null;
        }
        for (self.candidates.items) |c| self.allocator.free(c);
        self.candidates.clearRetainingCapacity();
    }
};

pub const Editor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    term: *const Term,
    prompt_prefix: []const u8,
    prompt_last_line: []const u8,
    prompt_vis_w: usize = 0,
    first_render: bool = true,
    rendered_cursor_row: usize = 0,
    rendered_total_rows: usize = 0,
    buffer: ArrayList(u8),
    cursor_pos: usize = 0,
    history: ArrayList([]const u8),
    history_freq: std.StringHashMap(u32),
    cmd_status: std.StringHashMap(u8),
    hist_index: ?usize = null,
    saved_input: ArrayList(u8),
    ghost_suggestion: ?[]const u8 = null,
    ghost_buf: ArrayList(u8),
    invalid_command: bool = false,
    suppress_cmd: []const u8 = "",
    extra_names: []const u8 = "",
    command_cache: completion.CommandCache,
    completion_cache: CompletionCache,

    in_completion: bool = false,
    candidates: ArrayList([]const u8),
    selected_candidate: usize = 0,
    comp_start_byte: usize = 0,
    max_candidate_width: usize = 0,
    rendered_menu_rows: usize = 0,
    in_paste: bool = false,
    in_isearch: bool = false,
    isearch_query: ArrayList(u8),
    isearch_match_index: ?usize = null,
    render_buf: ArrayList(u8),
    yank_index: usize = 0,
    yank_len: usize = 0,
    last_was_yank: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, term: *const Term, prompt: []const u8) Editor {
        var prefix: []const u8 = "";
        var last: []const u8 = prompt;
        if (std.mem.lastIndexOfScalar(u8, prompt, '\n')) |idx| {
            prefix = prompt[0 .. idx + 1];
            last = prompt[idx + 1 ..];
        }
        var ed = Editor{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .term = term,
            .prompt_prefix = prefix,
            .prompt_last_line = last,
            .prompt_vis_w = render.getVisibleWidth(last),
            .buffer = ArrayList(u8).init(allocator),
            .history = ArrayList([]const u8).init(allocator),
            .history_freq = std.StringHashMap(u32).init(allocator),
            .cmd_status = std.StringHashMap(u8).init(allocator),
            .saved_input = ArrayList(u8).init(allocator),
            .candidates = ArrayList([]const u8).init(allocator),
            .isearch_query = ArrayList(u8).init(allocator),
            .render_buf = ArrayList(u8).init(allocator),
            .command_cache = completion.CommandCache.init(allocator),
            .completion_cache = CompletionCache.init(allocator),
            .ghost_buf = ArrayList(u8).init(allocator),
            .invalid_command = false,
        };
        ed.buffer.ensureTotalCapacity(256) catch {};
        ed.history.ensureTotalCapacity(2048) catch {};
        ed.render_buf.ensureTotalCapacity(4096) catch {};
        ed.ghost_buf.ensureTotalCapacity(256) catch {};
        ed.candidates.ensureTotalCapacity(128) catch {};
        ed.command_cache.load(environ);
        return ed;
    }

    pub fn deinit(self: *Editor) void {
        self.buffer.deinit();
        for (self.history.items) |item| self.allocator.free(item);
        self.history.deinit();
        self.history_freq.deinit();
        var it = self.cmd_status.iterator();
        while (it.next()) |e| self.allocator.free(e.key_ptr.*);
        self.cmd_status.deinit();
        self.saved_input.deinit();
        self.clearCandidates();
        self.candidates.deinit();
        self.isearch_query.deinit();
        self.render_buf.deinit();
        self.command_cache.deinit();
        self.completion_cache.deinit();
        self.ghost_buf.deinit();
    }

    fn hexDecode(allocator: std.mem.Allocator, hex: []const u8) ?[]u8 {
        if (hex.len % 2 != 0) return null;
        const out = allocator.alloc(u8, hex.len / 2) catch return null;
        var i: usize = 0;
        while (i < out.len) : (i += 1) {
            const hi = std.fmt.charToDigit(hex[i * 2], 16) catch {
                allocator.free(out);
                return null;
            };
            const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch {
                allocator.free(out);
                return null;
            };
            out[i] = @as(u8, hi) * 16 + @as(u8, lo);
        }
        return out;
    }

    pub fn loadStatusFromFile(self: *Editor, path: []const u8) void {
        const content = readFileAlloc(self.allocator, path, 2 * 1024 * 1024) orelse return;
        defer self.allocator.free(content);
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const l = std.mem.trimEnd(u8, line, "\r");
            if (l.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            const status = std.fmt.parseInt(u8, l[0..tab], 10) catch continue;
            const cmd = hexDecode(self.allocator, l[tab + 1 ..]) orelse continue;
            if (self.cmd_status.getPtr(cmd)) |p| {
                p.* = status;
                self.allocator.free(cmd);
            } else {
                self.cmd_status.put(cmd, status) catch self.allocator.free(cmd);
            }
        }
    }

    pub fn isCommandFailed(self: *const Editor, cmd: []const u8) bool {
        if (self.suppress_cmd.len > 0 and std.mem.eql(u8, cmd, self.suppress_cmd)) return true;
        if (self.cmd_status.get(cmd)) |s| return s != 0;
        return false;
    }

    pub fn loadHistoryFromFile(self: *Editor, path: []const u8) void {
        const content = readFileAlloc(self.allocator, path, 2 * 1024 * 1024) orelse return;
        defer self.allocator.free(content);

        var pos: usize = content.len;
        var count: usize = 0;

        while (pos > 0 and count < 2000) {
            var line_end = pos;
            while (line_end > 0 and (content[line_end - 1] == '\n' or content[line_end - 1] == '\r')) : (line_end -= 1) {}
            if (line_end == 0) break;

            var line_start = line_end;
            while (line_start > 0 and content[line_start - 1] != '\n' and content[line_start - 1] != '\r') : (line_start -= 1) {}
            pos = line_start;

            var trimmed = std.mem.trim(u8, content[line_start..line_end], " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            if (trimmed[0] >= '0' and trimmed[0] <= '9') {
                var idx: usize = 0;
                while (idx < trimmed.len and (trimmed[idx] >= '0' and trimmed[idx] <= '9')) : (idx += 1) {}
                if (idx < trimmed.len and (trimmed[idx] == ' ' or trimmed[idx] == '\t')) {
                    while (idx < trimmed.len and (trimmed[idx] == ' ' or trimmed[idx] == '\t')) : (idx += 1) {}
                    trimmed = trimmed[idx..];
                }
            }
            if (trimmed.len == 0) continue;

            if (self.history_freq.getPtr(trimmed)) |freq| {
                freq.* +|= 1;
            } else {
                const dup = self.allocator.dupe(u8, trimmed) catch continue;
                self.history_freq.put(dup, 1) catch {
                    self.allocator.free(dup);
                    continue;
                };
                self.history.append(dup) catch {
                    _ = self.history_freq.remove(dup);
                    self.allocator.free(dup);
                    continue;
                };
                count += 1;
            }
        }
    }

    fn extractCheckablePathArg(cmd: []const u8) ?[]const u8 {
        if (std.mem.indexOfAny(u8, cmd, "|&;><\n$*?[`'\"") != null) return null;
        var it = std.mem.tokenizeAny(u8, cmd, " \t");
        const first = it.next() orelse return null;
        if (std.mem.eql(u8, first, "touch") or std.mem.eql(u8, first, "mkdir")) return null;
        const check_first_arg = completion.isCheckableFileCommand(first);
        while (it.next()) |tok| {
            if (tok[0] == '-') continue;
            if (std.mem.indexOfAny(u8, tok, ":=") != null) {
                if (check_first_arg) return null;
                continue;
            }
            if (check_first_arg) return tok;
            if (tok[0] == '/' or std.mem.startsWith(u8, tok, "~/") or
                std.mem.startsWith(u8, tok, "./") or std.mem.startsWith(u8, tok, "../"))
            {
                return tok;
            }
            return null;
        }
        return null;
    }

    fn findBestHistorySuggestion(self: *const Editor, input: []const u8) ?[]const u8 {
        var best: ?[]const u8 = null;
        var best_score: usize = 0;
        var best_idx: usize = std.math.maxInt(usize);
        var checks_left: usize = 8; // cap stat/access calls per keystroke

        for (self.history.items, 0..) |h, i| {
            if (h.len <= input.len or !std.mem.startsWith(u8, h, input)) continue;
            if (self.isCommandFailed(h)) continue;

            const freq = self.history_freq.get(h) orelse 1;
            const succeeded = if (self.cmd_status.get(h)) |s| s == 0 else false;
            const score = completion.historyRankScore(self.history.items.len, i, freq, succeeded);
            if (!(score > best_score or (score == best_score and i < best_idx))) continue;

            if (extractCheckablePathArg(h)) |path_tok| {
                if (checks_left == 0) continue;
                checks_left -= 1;
                if (!completion.pathExists(self.environ, path_tok)) continue;
            }

            best = h;
            best_score = score;
            best_idx = i;
        }
        return best;
    }

    pub fn updateGhost(self: *Editor) void {
        self.ghost_suggestion = null;
        self.ghost_buf.clearRetainingCapacity();
        if (self.in_completion or self.in_paste or self.in_isearch) return;
        if (self.buffer.items.len == 0) return;
        if (self.buffer.items[0] == ' ') return;

        const input = self.buffer.items;

        // If cursor sits inside the buffer (mid-line), compute the token at the
        // cursor instead of requiring cursor at end-of-line.
        const comp_start = completion.findCompletionStart(input, self.cursor_pos);
        const token_at_cursor = input[comp_start..self.cursor_pos];

        // Cursor-aware ghost only triggers at end-of-line or when the cursor
        // ends a non-empty token (word-by-word acceptance).
        if (self.cursor_pos != self.buffer.items.len and token_at_cursor.len == 0) return;

        if (self.history.items.len > 0 and (input[0] == '^' or std.mem.indexOfScalar(u8, input, '!') != null)) {
            const exp_res = history_expansion.expandHistory(self.allocator, input, self.history.items, "") catch null;
            if (exp_res) |res| {
                defer self.allocator.free(res.expanded);
                if (res.did_expand and res.err_msg == null and !std.mem.eql(u8, res.expanded, input)) {
                    if (res.expanded.len > input.len and std.mem.startsWith(u8, res.expanded, input)) {
                        self.ghost_buf.appendSlice(res.expanded[input.len..]) catch return;
                        self.ghost_suggestion = self.ghost_buf.items;
                        return;
                    }
                }
            }
        }

        self.invalid_command = false;

        const pos_info = completion.getCommandPositionInfo(input);

        // 1) Command history (full-line prefix): prefer recent, frequent, successful, non-stale commands.
        if (self.findBestHistorySuggestion(input)) |full_cmd| {
            self.ghost_suggestion = full_cmd[input.len..];
            return;
        }

        const in_command_pos = pos_info.is_command_position and pos_info.prefix.len > 0;
        if (in_command_pos) {
            if (std.mem.indexOfScalar(u8, pos_info.prefix, '/') != null or std.mem.startsWith(u8, pos_info.prefix, "~")) {
                var path_buf: [512]u8 = undefined;
                if (completion.findPathMatch(self.environ, pos_info.prefix, &path_buf)) |sugg| {
                    self.ghost_buf.appendSlice(sugg) catch return;
                    self.ghost_suggestion = self.ghost_buf.items;
                    return;
                }
            } else {
                // 2) Executables/shell commands.
                if (completion.findHistoryCommandName(self.history.items, pos_info.prefix, &self.cmd_status, &self.history_freq)) |full_cmd| {
                    if (full_cmd.len > pos_info.prefix.len) {
                        self.ghost_buf.appendSlice(full_cmd[pos_info.prefix.len..]) catch return;
                        self.ghost_suggestion = self.ghost_buf.items;
                        return;
                    }
                }
                if (self.command_cache.findMatch(pos_info.prefix)) |full_cmd| {
                    if (full_cmd.len > pos_info.prefix.len) {
                        self.ghost_buf.appendSlice(full_cmd[pos_info.prefix.len..]) catch return;
                        self.ghost_suggestion = self.ghost_buf.items;
                        return;
                    }
                }
                // 3) Directories/filesystem paths.
                var path_buf: [512]u8 = undefined;
                if (completion.findPathMatchStrictDir(self.environ, pos_info.prefix, &path_buf)) |sugg| {
                    self.ghost_buf.appendSlice(sugg) catch return;
                    self.ghost_suggestion = self.ghost_buf.items;
                    return;
                }
            }
        }

        var arg_buf: [512]u8 = undefined;
        if (completion.findArgumentPathMatch(self.environ, input, &arg_buf)) |sugg| {
            self.ghost_buf.appendSlice(sugg) catch return;
            self.ghost_suggestion = self.ghost_buf.items;
            return;
        }

        const start = completion.findCompletionStart(input, self.cursor_pos);
        const token = input[start..self.cursor_pos];
        if (token.len > 0 and token[0] == '$') {
            const var_prefix = token[1..];
            const COMMON_ENV_VARS = [_][]const u8{
                "HOME", "PATH", "USER", "SHELL", "TERM", "PWD", "EDITOR", "VISUAL", "LANG", "LC_ALL", "TMPDIR", "HOSTNAME", "LOGNAME", "SHLVL", "HISTFILE",
            };
            for (COMMON_ENV_VARS) |var_name| {
                if (std.mem.startsWith(u8, var_name, var_prefix) and var_name.len > var_prefix.len) {
                    if (completion.getEnv(self.environ, var_name) != null) {
                        self.ghost_buf.appendSlice(var_name[var_prefix.len..]) catch return;
                        self.ghost_suggestion = self.ghost_buf.items;
                        return;
                    }
                }
            }
        }

        // Skip expensive queries while more keystrokes are pending
        if (self.term.hasPendingInput()) return;

        const comp_prefix = input[0..start];

        // Reuse cache when the prefix matches; slashes change dir context
        if (std.mem.indexOfScalar(u8, token, '/') == null) {
            if (self.completion_cache.prefix) |cached_prefix| {
                if (std.mem.eql(u8, cached_prefix, comp_prefix)) {
                    if (self.completion_cache.empty_token) |et| {
                        if (std.mem.startsWith(u8, token, et)) return;
                    }
                    for (self.completion_cache.candidates.items) |cand| {
                        const clean_cand = std.mem.trimEnd(u8, cand, " ");
                        if (std.mem.startsWith(u8, clean_cand, token) and clean_cand.len > token.len) {
                            self.ghost_buf.appendSlice(clean_cand[token.len..]) catch return;
                            self.ghost_suggestion = self.ghost_buf.items;
                            return;
                        }
                    }
                }
            }
        }

        // Cache miss: native-only query (no subprocess); Tab still uses full bash completions
        self.completion_cache.clear();
        self.completion_cache.prefix = self.allocator.dupe(u8, comp_prefix) catch null;

        completion.collectCompletionsNativeOnly(
             self.allocator,
             self.environ,
             &self.command_cache,
             &self.completion_cache.candidates,
             input,
             self.cursor_pos,
         );

        if (self.completion_cache.candidates.items.len == 0) {
            self.completion_cache.empty_token = self.allocator.dupe(u8, token) catch null;
            return;
        }

        for (self.completion_cache.candidates.items) |cand| {
            const clean_cand = std.mem.trimEnd(u8, cand, " ");
            if (std.mem.startsWith(u8, clean_cand, token) and clean_cand.len > token.len) {
                self.ghost_buf.appendSlice(clean_cand[token.len..]) catch return;
                self.ghost_suggestion = self.ghost_buf.items;
                return;
            }
        }
    }

    pub fn clearCandidates(self: *Editor) void {
        for (self.candidates.items) |c| self.allocator.free(c);
        self.candidates.clearRetainingCapacity();
        self.max_candidate_width = 0;
    }

    pub fn collectCompletions(self: *Editor) void {
        self.clearCandidates();
        self.completion_cache.clear();
        self.comp_start_byte = completion.findCompletionStart(self.buffer.items, self.cursor_pos);

        completion.collectHistoryCandidates(self.allocator, self.environ, &self.candidates, self.history.items, self.buffer.items, self.cursor_pos, &self.cmd_status);

        completion.collectCompletionsWithEnv(
            self.allocator,
            self.io,
            self.environ,
            &self.command_cache,
            &self.candidates,
            self.buffer.items,
            self.cursor_pos,
        );

        self.max_candidate_width = render.getMaxCandidateWidth(self.candidates.items);
    }

    pub fn insertChar(self: *Editor, cp: u21) !void {
        var utf8_buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &utf8_buf) catch return;
        try self.buffer.insertSlice(self.cursor_pos, utf8_buf[0..len]);
        self.cursor_pos += len;
    }

    pub fn insertSlice(self: *Editor, bytes: []const u8) !void {
        try self.buffer.insertSlice(self.cursor_pos, bytes);
        self.cursor_pos += bytes.len;
    }

    fn utf8StepBack(self: *const Editor, from: usize) usize {
        if (from == 0) return 0;
        var step: usize = 1;
        while (from >= step and (self.buffer.items[from - step] & 0xC0) == 0x80) step += 1;
        return step;
    }

    fn utf8StepForward(self: *const Editor, from: usize) usize {
        if (from >= self.buffer.items.len) return 0;
        var step: usize = 1;
        while (from + step < self.buffer.items.len and (self.buffer.items[from + step] & 0xC0) == 0x80) step += 1;
        return step;
    }

    pub fn deleteRange(self: *Editor, start: usize, len: usize) void {
        if (len == 0 or start >= self.buffer.items.len) return;
        const actual_len = @min(len, self.buffer.items.len - start);
        const tail_start = start + actual_len;
        const tail_len = self.buffer.items.len - tail_start;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buffer.items[start .. start + tail_len], self.buffer.items[tail_start .. tail_start + tail_len]);
        }
        self.buffer.shrinkRetainingCapacity(self.buffer.items.len - actual_len);
    }

    pub fn deleteBackward(self: *Editor) void {
        const step = self.utf8StepBack(self.cursor_pos);
        if (step == 0) return;
        const start = self.cursor_pos - step;
        self.deleteRange(start, step);
        self.cursor_pos = start;
    }

    pub fn deleteForward(self: *Editor) void {
        const step = self.utf8StepForward(self.cursor_pos);
        if (step == 0) return;
        self.deleteRange(self.cursor_pos, step);
    }

    pub fn killWordBackward(self: *Editor) void {
        if (self.cursor_pos == 0) return;
        var p = self.cursor_pos;
        while (p > 0 and (self.buffer.items[p - 1] == ' ' or self.buffer.items[p - 1] == '\t')) : (p -= 1) {}
        while (p > 0 and self.buffer.items[p - 1] != ' ' and self.buffer.items[p - 1] != '\t') : (p -= 1) {}
        const count = self.cursor_pos - p;
        self.deleteRange(p, count);
        self.cursor_pos = p;
    }

    pub fn killLineToEnd(self: *Editor) void {
        self.buffer.shrinkRetainingCapacity(self.cursor_pos);
    }

    pub fn killLineToStart(self: *Editor) void {
        if (self.cursor_pos == 0) return;
        self.deleteRange(0, self.cursor_pos);
        self.cursor_pos = 0;
    }

    pub fn killWordForward(self: *Editor) void {
        if (self.cursor_pos >= self.buffer.items.len) return;
        var p = self.cursor_pos;
        while (p < self.buffer.items.len and (self.buffer.items[p] == ' ' or self.buffer.items[p] == '\t')) : (p += 1) {}
        while (p < self.buffer.items.len and self.buffer.items[p] != ' ' and self.buffer.items[p] != '\t') : (p += 1) {}
        self.deleteRange(self.cursor_pos, p - self.cursor_pos);
    }

    pub fn clearLine(self: *Editor) void {
        self.buffer.clearRetainingCapacity();
        self.cursor_pos = 0;
    }

    pub fn moveCursorLeft(self: *Editor) void {
        self.cursor_pos -= self.utf8StepBack(self.cursor_pos);
    }

    pub fn yankLastArg(self: *Editor) void {
        if (self.history.items.len == 0) return;
        const target_idx = (if (self.last_was_yank) self.yank_index else 0) % self.history.items.len;

        if (history_expansion.getLastArg(self.allocator, self.history.items[target_idx]) catch null) |arg| {
            defer self.allocator.free(arg);
            if (self.last_was_yank and self.yank_len > 0) {
                const start = self.cursor_pos - self.yank_len;
                self.deleteRange(start, self.yank_len);
                self.cursor_pos = start;
            }
            self.insertSlice(arg) catch return;
            self.yank_len = arg.len;
            self.yank_index = target_idx + 1;
            self.last_was_yank = true;
        }
    }

    pub fn expandHistoryLine(self: *Editor) bool {
        if (self.history.items.len == 0) return false;
        const res = history_expansion.expandHistory(self.allocator, self.buffer.items, self.history.items, "") catch return false;
        defer self.allocator.free(res.expanded);

        if (res.did_expand and res.err_msg == null and !std.mem.eql(u8, res.expanded, self.buffer.items)) {
            self.buffer.clearRetainingCapacity();
            self.buffer.appendSlice(res.expanded) catch return false;
            self.cursor_pos = self.buffer.items.len;
            return true;
        }
        return false;
    }

    pub fn acceptGhost(self: *Editor) void {
        if (self.expandHistoryLine()) {
            self.ghost_suggestion = null;
            return;
        }
        if (self.ghost_suggestion) |sugg| {
            self.buffer.appendSlice(sugg) catch return;
            self.cursor_pos = self.buffer.items.len;
            self.ghost_suggestion = null;
        }
    }

    pub fn moveCursorRight(self: *Editor) void {
        if (self.cursor_pos < self.buffer.items.len) {
            self.cursor_pos += self.utf8StepForward(self.cursor_pos);
        } else {
            self.acceptGhost();
        }
    }

    pub fn moveCursorEnd(self: *Editor) void {
        if (self.cursor_pos < self.buffer.items.len) {
            self.cursor_pos = self.buffer.items.len;
        } else {
            self.acceptGhost();
        }
    }

    pub fn moveWordForward(self: *Editor) void {
        if (self.cursor_pos < self.buffer.items.len) {
            var p = self.cursor_pos;
            while (p < self.buffer.items.len and (self.buffer.items[p] == ' ' or self.buffer.items[p] == '\t')) : (p += 1) {}
            while (p < self.buffer.items.len and self.buffer.items[p] != ' ' and self.buffer.items[p] != '\t') : (p += 1) {}
            self.cursor_pos = p;
        } else if (self.ghost_suggestion) |sugg| {
            var end: usize = 0;
            while (end < sugg.len and (sugg[end] == ' ' or sugg[end] == '\t')) : (end += 1) {}
            while (end < sugg.len and sugg[end] != ' ' and sugg[end] != '\t') : (end += 1) {}
            while (end < sugg.len and (sugg[end] == ' ' or sugg[end] == '\t')) : (end += 1) {}
            if (end == 0) end = sugg.len;
            self.buffer.appendSlice(sugg[0..end]) catch return;
            self.cursor_pos = self.buffer.items.len;
        }
    }

    pub fn moveWordBackward(self: *Editor) void {
        if (self.cursor_pos == 0) return;
        var p = self.cursor_pos;
        while (p > 0 and (self.buffer.items[p - 1] == ' ' or self.buffer.items[p - 1] == '\t')) : (p -= 1) {}
        while (p > 0 and self.buffer.items[p - 1] != ' ' and self.buffer.items[p - 1] != '\t') : (p -= 1) {}
        self.cursor_pos = p;
    }

    pub fn transposeChars(self: *Editor) void {
        if (self.buffer.items.len < 2 or self.cursor_pos == 0) return;
        const idx = if (self.cursor_pos < self.buffer.items.len) self.cursor_pos else self.buffer.items.len - 1;
        const tmp = self.buffer.items[idx - 1];
        self.buffer.items[idx - 1] = self.buffer.items[idx];
        self.buffer.items[idx] = tmp;
        if (self.cursor_pos < self.buffer.items.len) self.cursor_pos += 1;
    }

    pub fn resetRenderState(self: *Editor) void {
        self.first_render = true;
        self.rendered_cursor_row = 0;
        self.rendered_total_rows = 0;
        self.rendered_menu_rows = 0;
    }

    pub fn clearScreen(self: *Editor) !void {
        terminal.writeAll(self.term.tty_fd, "\x1b[2J\x1b[H");
        self.resetRenderState();
    }

    pub fn cleanMenu(self: *Editor) void {
        if (self.rendered_menu_rows > 0) {
            var clear_buf = ArrayList(u8).init(self.allocator);
            defer clear_buf.deinit();
            const down = if (self.rendered_total_rows > self.rendered_cursor_row + 1)
                (self.rendered_total_rows - 1) - self.rendered_cursor_row
            else
                0;
            if (down > 0) render.appendFmt(&clear_buf, "\x1b[{d}B", .{down}) catch {};
            render.writeClearMenu(&clear_buf, self.rendered_menu_rows) catch {};
            if (down > 0) render.appendFmt(&clear_buf, "\x1b[{d}A", .{down}) catch {};
            terminal.writeAll(self.term.tty_fd, clear_buf.items);
            self.rendered_menu_rows = 0;
        }
    }

    pub fn editAndExecute(self: *Editor) !bool {
        const editor_cmd = self.environ.getPosix("VISUAL") orelse
            self.environ.getPosix("EDITOR") orelse
            "nano";

        var tmp_buf: [128]u8 = undefined;
        var tmp_path: []const u8 = "";
        var attempts: usize = 0;
        var created_fd: posix.fd_t = -1;
        while (attempts < 16) : (attempts += 1) {
            var rand_buf: [8]u8 = undefined;
            self.io.random(&rand_buf);
            const r = std.mem.readInt(u64, &rand_buf, .little);
            tmp_path = std.fmt.bufPrint(&tmp_buf, "/tmp/ghost_edit_{d}_{x}.sh", .{ posix.system.getpid(), r }) catch return error.PathTooLong;
            var path_z: [4096:0]u8 = undefined;
            const pz = completion.toCStr(&path_z, tmp_path) orelse continue;
            const fd = posix.system.open(pz.ptr, posix.system.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
            if (posix.errno(fd) == .SUCCESS) {
                created_fd = @intCast(fd);
                break;
            }
        }
        if (created_fd < 0) return error.OpenFailed;

        var tmp_content = ArrayList(u8).init(self.allocator);
        defer tmp_content.deinit();
        try tmp_content.appendSlice(self.buffer.items);
        try tmp_content.append('\n');

        {
            var total: usize = 0;
            while (total < tmp_content.items.len) {
                const rc = posix.system.write(created_fd, tmp_content.items.ptr + total, tmp_content.items.len - total);
                if (posix.errno(rc) != .SUCCESS or rc == 0) {
                    _ = posix.system.close(created_fd);
                    deleteFile(tmp_path);
                    return error.WriteFailed;
                }
                total += @intCast(rc);
            }
            _ = posix.system.close(created_fd);
        }
        defer deleteFile(tmp_path);

        var term_ptr = @constCast(self.term);
        self.cleanMenu();
        term_ptr.suspendRaw();

        var child_opt = std.process.spawn(self.io, .{
            .argv = &[_][]const u8{ editor_cmd, tmp_path },
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch null;

        if (child_opt) |*child| {
            _ = child.wait(self.io) catch {};
        } else {
            var fallback = std.process.spawn(self.io, .{
                .argv = &[_][]const u8{ "vi", tmp_path },
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
            }) catch null;
            if (fallback) |*fb| _ = fb.wait(self.io) catch {};
        }

        try term_ptr.resumeRaw();

        const content = readFileAlloc(self.allocator, tmp_path, 1024 * 1024) orelse return false;
        defer self.allocator.free(content);

        const trimmed = std.mem.trimEnd(u8, content, " \t\r\n");
        self.buffer.clearRetainingCapacity();
        try self.buffer.appendSlice(trimmed);
        self.cursor_pos = self.buffer.items.len;

        if (trimmed.len > 0) return true;
        self.resetRenderState();
        return false;
    }

    fn sanitizeCtrlRCommand(allocator: std.mem.Allocator, cmd: []const u8) ![]u8 {
        var res = ArrayList(u8).init(allocator);
        errdefer res.deinit();

        var i: usize = 0;
        while (i < cmd.len) {
            if (std.mem.startsWith(u8, cmd[i..], "--tty=/dev/tty")) {
                i += "--tty=/dev/tty".len;
            } else if (std.mem.startsWith(u8, cmd[i..], "--tty /dev/tty")) {
                i += "--tty /dev/tty".len;
            } else if (std.mem.startsWith(u8, cmd[i..], "--tty") and (i + 5 == cmd.len or cmd[i + 5] == ' ' or cmd[i + 5] == '\t')) {
                i += 5;
            } else {
                try res.append(cmd[i]);
                i += 1;
            }
        }
        return res.toOwnedSlice();
    }

    pub fn historySearchInteractive(self: *Editor) !bool {
        if (self.history.items.len == 0) return false;

        if (self.environ.getPosix("GHOST_CTRL_R_COMMAND")) |cmd| {
            if (cmd.len > 0) {
                var term_ptr = @constCast(self.term);
                self.cleanMenu();
                term_ptr.suspendRaw();

                var selected_opt: ?[]const u8 = null;

                const clean_cmd = sanitizeCtrlRCommand(self.allocator, cmd) catch cmd;
                defer if (clean_cmd.ptr != cmd.ptr) self.allocator.free(clean_cmd);

                var child_res = std.process.spawn(self.io, .{
                    .argv = &[_][]const u8{
                        "bash",
                        "--norc",
                        "-c",
                        clean_cmd,
                        "_",
                        self.buffer.items,
                    },
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .inherit,
                }) catch null;

                if (child_res) |*child| {
                    if (child.stdin) |stdin_file| {
                        for (self.history.items) |h| {
                            terminal.writeAll(stdin_file.handle, h);
                            terminal.writeAll(stdin_file.handle, "\n");
                        }
                        _ = posix.system.close(stdin_file.handle);
                        child.stdin = null;
                    }

                    var out_list = ArrayList(u8).init(self.allocator);
                    defer out_list.deinit();

                    if (child.stdout) |stdout_file| {
                        var buf: [1024]u8 = undefined;
                        while (true) {
                            const rc = posix.system.read(stdout_file.handle, &buf, buf.len);
                            if (posix.errno(rc) != .SUCCESS or rc == 0) break;
                            out_list.appendSlice(buf[0..@intCast(rc)]) catch break;
                        }
                        _ = posix.system.close(stdout_file.handle);
                        child.stdout = null;
                    }

                    const term_res = child.wait(self.io) catch null;
                    if (term_res) |res| {
                        if (res == .exited and res.exited == 0 and out_list.items.len > 0) {
                            selected_opt = self.allocator.dupe(u8, std.mem.trimEnd(u8, out_list.items, "\r\n")) catch null;
                        }
                    }
                }

                try term_ptr.resumeRaw();

                if (selected_opt) |sel| {
                    defer self.allocator.free(sel);
                    self.buffer.clearRetainingCapacity();
                    try self.buffer.appendSlice(sel);
                    self.cursor_pos = self.buffer.items.len;
                    self.hist_index = null;
                }

                self.resetRenderState();
                return true;
            }
        }

        self.startIsearch();
        return false;
    }

    pub fn startIsearch(self: *Editor) void {
        self.cleanMenu();
        self.in_completion = false;
        self.in_isearch = true;
        self.isearch_query.clearRetainingCapacity();
        self.saved_input.clearRetainingCapacity();
        self.saved_input.appendSlice(self.buffer.items) catch {};
        self.isearch_match_index = null;
        self.updateIsearchMatch(true);
    }

    pub fn cancelIsearch(self: *Editor) void {
        self.in_isearch = false;
        self.buffer.clearRetainingCapacity();
        self.buffer.appendSlice(self.saved_input.items) catch {};
        self.cursor_pos = self.buffer.items.len;
        self.isearch_query.clearRetainingCapacity();
        self.isearch_match_index = null;
    }

    pub fn acceptIsearch(self: *Editor) void {
        self.in_isearch = false;
        self.isearch_query.clearRetainingCapacity();
        self.isearch_match_index = null;
    }

    pub fn updateIsearchMatch(self: *Editor, forward_or_first: bool) void {
        _ = forward_or_first;
        if (self.history.items.len == 0) return;
        const q = self.isearch_query.items;
        if (q.len == 0) {
            self.isearch_match_index = null;
            self.buffer.clearRetainingCapacity();
            self.buffer.appendSlice(self.saved_input.items) catch {};
            self.cursor_pos = self.buffer.items.len;
            return;
        }

        const start_idx = if (self.isearch_match_index) |cur| cur else 0;
        var i = start_idx;
        while (i < self.history.items.len) : (i += 1) {
            if (std.mem.indexOf(u8, self.history.items[i], q)) |_| {
                self.isearch_match_index = i;
                self.buffer.clearRetainingCapacity();
                self.buffer.appendSlice(self.history.items[i]) catch {};
                self.cursor_pos = self.buffer.items.len;
                return;
            }
        }

        if (start_idx > 0) {
            i = 0;
            while (i < start_idx) : (i += 1) {
                if (std.mem.indexOf(u8, self.history.items[i], q)) |_| {
                    self.isearch_match_index = i;
                    self.buffer.clearRetainingCapacity();
                    self.buffer.appendSlice(self.history.items[i]) catch {};
                    self.cursor_pos = self.buffer.items.len;
                    return;
                }
            }
        }
    }

    pub fn isearchNextMatch(self: *Editor) void {
        if (self.history.items.len == 0) return;
        const q = self.isearch_query.items;
        if (q.len == 0) return;

        const start_idx = if (self.isearch_match_index) |cur| cur + 1 else 0;
        var i = start_idx;
        while (i < self.history.items.len) : (i += 1) {
            if (std.mem.indexOf(u8, self.history.items[i], q)) |_| {
                self.isearch_match_index = i;
                self.buffer.clearRetainingCapacity();
                self.buffer.appendSlice(self.history.items[i]) catch {};
                self.cursor_pos = self.buffer.items.len;
                return;
            }
        }

        i = 0;
        while (i < start_idx and i < self.history.items.len) : (i += 1) {
            if (std.mem.indexOf(u8, self.history.items[i], q)) |_| {
                self.isearch_match_index = i;
                self.buffer.clearRetainingCapacity();
                self.buffer.appendSlice(self.history.items[i]) catch {};
                self.cursor_pos = self.buffer.items.len;
                return;
            }
        }
    }

    pub fn isearchInsertChar(self: *Editor, cp: u21) !void {
        var utf8_buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &utf8_buf) catch return;
        try self.isearch_query.appendSlice(utf8_buf[0..len]);
        self.updateIsearchMatch(true);
    }

    pub fn isearchDeleteBackward(self: *Editor) void {
        if (self.isearch_query.items.len == 0) return;
        var step: usize = 1;
        const from = self.isearch_query.items.len;
        while (from >= step and (self.isearch_query.items[from - step] & 0xC0) == 0x80) step += 1;
        self.isearch_query.shrinkRetainingCapacity(from - step);
        self.isearch_match_index = null;
        self.updateIsearchMatch(true);
    }

    pub fn historyUp(self: *Editor) void {
        if (self.history.items.len == 0) return;
        if (self.hist_index == null) {
            self.saved_input.clearRetainingCapacity();
            self.saved_input.appendSlice(self.buffer.items) catch return;
        }
        const prefix = self.saved_input.items;
        var i = if (self.hist_index) |idx| idx + 1 else 0;
        while (i < self.history.items.len) : (i += 1) {
            if (std.mem.startsWith(u8, self.history.items[i], prefix)) {
                self.hist_index = i;
                self.buffer.clearRetainingCapacity();
                self.buffer.appendSlice(self.history.items[i]) catch return;
                self.cursor_pos = self.buffer.items.len;
                return;
            }
        }
        // No older history entry starts with the typed prefix: stay put.
    }

    pub fn historyDown(self: *Editor) void {
        if (self.hist_index == null) return;
        const prefix = self.saved_input.items;
        if (self.hist_index.? == 0) {
            self.hist_index = null;
            self.buffer.clearRetainingCapacity();
            self.buffer.appendSlice(self.saved_input.items) catch return;
            self.cursor_pos = self.buffer.items.len;
            return;
        }
        var i = self.hist_index.? - 1;
        while (true) {
            if (std.mem.startsWith(u8, self.history.items[i], prefix)) {
                self.hist_index = i;
                self.buffer.clearRetainingCapacity();
                self.buffer.appendSlice(self.history.items[i]) catch return;
                self.cursor_pos = self.buffer.items.len;
                return;
            }
            if (i == 0) break;
            i -= 1;
        }
        // No newer match: restore the input that was typed before the search started.
        self.hist_index = null;
        self.buffer.clearRetainingCapacity();
        self.buffer.appendSlice(self.saved_input.items) catch return;
        self.cursor_pos = self.buffer.items.len;
    }

    pub fn applySelectedCompletion(self: *Editor, add_space_if_file: bool) void {
        if (self.candidates.items.len == 0) return;
        const cand = self.candidates.items[self.selected_candidate];
        self.deleteRange(self.comp_start_byte, self.cursor_pos - self.comp_start_byte);
        self.cursor_pos = self.comp_start_byte;
        self.insertSlice(cand) catch return;
        if (add_space_if_file and cand.len > 0 and cand[cand.len - 1] != '/' and cand[cand.len - 1] != ' ' and cand[cand.len - 1] != '=') {
            self.insertSlice(" ") catch return;
        }
        self.completion_cache.clear();
    }
};

test "Editor updateGhost history match" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    const h1 = try allocator.dupe(u8, "git checkout -b feature-test");
    try editor.history.append(h1);

    try editor.buffer.appendSlice("git che");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("ckout -b feature-test", editor.ghost_suggestion.?);

    editor.acceptGhost();
    try std.testing.expectEqualStrings("git checkout -b feature-test", editor.buffer.items);
    try std.testing.expectEqual(editor.buffer.items.len, editor.cursor_pos);
    try std.testing.expect(editor.ghost_suggestion == null);
}

test "Editor updateGhost ignorespace leading space" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    const h1 = try allocator.dupe(u8, "git checkout -b feature-test");
    try editor.history.append(h1);

    try editor.buffer.appendSlice(" git che");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion == null);
}

test "Editor updateGhost command fallback and pipes" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.buffer.appendSlice("gi");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("t", editor.ghost_suggestion.?);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cat /etc/hosts | gr");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("ep", editor.ghost_suggestion.?);

    editor.acceptGhost();
    try std.testing.expectEqualStrings("cat /etc/hosts | grep", editor.buffer.items);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cd /tmp && mk");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("dir", editor.ghost_suggestion.?);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cat src/com");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("pletion.zig", editor.ghost_suggestion.?);
}

test "Editor expandHistoryLine and yankLastArg" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    const h1 = try allocator.dupe(u8, "git commit -m \"first commit\" file1.txt");
    const h2 = try allocator.dupe(u8, "echo hello file2.txt");
    try editor.history.append(h1);
    try editor.history.append(h2);

    try editor.buffer.appendSlice("sudo !!");
    editor.cursor_pos = editor.buffer.items.len;
    const expanded = editor.expandHistoryLine();
    try std.testing.expect(expanded);
    try std.testing.expectEqualStrings("sudo git commit -m \"first commit\" file1.txt", editor.buffer.items);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cat !$");
    editor.cursor_pos = editor.buffer.items.len;
    try std.testing.expect(editor.expandHistoryLine());
    try std.testing.expectEqualStrings("cat file1.txt", editor.buffer.items);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("ls ");
    editor.cursor_pos = editor.buffer.items.len;

    editor.yankLastArg();
    try std.testing.expectEqualStrings("ls file1.txt", editor.buffer.items);

    editor.yankLastArg();
    try std.testing.expectEqualStrings("ls file2.txt", editor.buffer.items);
}

test "Editor sanitizeCtrlRCommand" {
    const allocator = std.testing.allocator;

    const c1 = try Editor.sanitizeCtrlRCommand(allocator, "fzf --height=40% --reverse --scheme=history --tiebreak=index --tty=/dev/tty");
    defer allocator.free(c1);
    try std.testing.expectEqualStrings("fzf --height=40% --reverse --scheme=history --tiebreak=index ", c1);

    const c2 = try Editor.sanitizeCtrlRCommand(allocator, "fzf --reverse --tty=/dev/tty");
    defer allocator.free(c2);
    try std.testing.expectEqualStrings("fzf --reverse ", c2);

    const c3 = try Editor.sanitizeCtrlRCommand(allocator, "fzf --tty /dev/tty --reverse");
    defer allocator.free(c3);
    try std.testing.expectEqualStrings("fzf  --reverse", c3);

    const c4 = try Editor.sanitizeCtrlRCommand(allocator, "fzf --reverse");
    defer allocator.free(c4);
    try std.testing.expectEqualStrings("fzf --reverse", c4);
}

test "Editor updateGhost completion fallback" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.buffer.appendSlice("git ad");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expect(std.mem.startsWith(u8, editor.ghost_suggestion.?, "d"));

    editor.acceptGhost();
    try std.testing.expect(std.mem.startsWith(u8, editor.buffer.items, "git add"));
}

test "Editor completion cache hit and env var ghost suggestion" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.buffer.appendSlice("echo $HO");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("ME", editor.ghost_suggestion.?);

    editor.buffer.clearRetainingCapacity();
    editor.completion_cache.clear();

    try editor.buffer.appendSlice("git ad");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expect(editor.completion_cache.prefix != null);
    try std.testing.expectEqualStrings("git ", editor.completion_cache.prefix.?);
    try std.testing.expect(editor.completion_cache.candidates.items.len > 0);

    const old_cands_ptr = editor.completion_cache.candidates.items.ptr;
    try editor.buffer.appendSlice("d");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();

    try std.testing.expectEqual(old_cands_ptr, editor.completion_cache.candidates.items.ptr);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cat src/com");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("pletion.zig", editor.ghost_suggestion.?);
}

test "Editor consecutive tab completion on directory" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.buffer.appendSlice("cat sr");
    editor.cursor_pos = editor.buffer.items.len;
    editor.collectCompletions();
    try std.testing.expectEqual(@as(usize, 1), editor.candidates.items.len);
    try std.testing.expectEqualStrings("src/", editor.candidates.items[0]);
    editor.applySelectedCompletion(true);
    try std.testing.expectEqualStrings("cat src/", editor.buffer.items);

    // Second tab must expand files inside src/
    editor.collectCompletions();
    try std.testing.expect(editor.candidates.items.len > 1);
    var found_completion = false;
    for (editor.candidates.items) |cand| {
        if (std.mem.indexOf(u8, cand, "completion.zig") != null) found_completion = true;
    }
    try std.testing.expect(found_completion);
}

test "Editor z command consecutive tab completion" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(std.testing.io, "config/nvim");
    try tmp_dir.dir.createDirPath(std.testing.io, "config/mango");

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(std.testing.io, &tmp_buf);
    const tmp_path = tmp_buf[0..tmp_len];

    var old_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = posix.system.getcwd(&old_cwd_buf, old_cwd_buf.len);
    const old_cwd = if (posix.errno(rc) == .SUCCESS) std.mem.sliceTo(&old_cwd_buf, 0) else ".";
    defer {
        var old_z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (completion.toCStr(&old_z, old_cwd)) |pz| {
            _ = posix.system.chdir(pz.ptr);
        }
    }
    var new_z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (completion.toCStr(&new_z, tmp_path)) |pz| {
        _ = posix.system.chdir(pz.ptr);
    }

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.buffer.appendSlice("z con");
    editor.cursor_pos = editor.buffer.items.len;
    editor.collectCompletions();
    try std.testing.expectEqual(@as(usize, 1), editor.candidates.items.len);
    try std.testing.expectEqualStrings("config/", editor.candidates.items[0]);
    editor.applySelectedCompletion(true);
    try std.testing.expectEqualStrings("z config/", editor.buffer.items);

    // Second tab must find subdirectories inside config/
    editor.collectCompletions();
    try std.testing.expectEqual(@as(usize, 2), editor.candidates.items.len);
    var found_nvim = false;
    var found_mango = false;
    for (editor.candidates.items) |c| {
        if (std.mem.indexOf(u8, c, "nvim/") != null) found_nvim = true;
        if (std.mem.indexOf(u8, c, "mango/") != null) found_mango = true;
    }
    try std.testing.expect(found_nvim);
    try std.testing.expect(found_mango);
}

test "Editor tab completion shows partial and exact command matches" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    editor.command_cache.commands.clearRetainingCapacity();
    editor.command_cache.loaded = true;
    const a = editor.command_cache.arena.allocator();
    try editor.command_cache.commands.append(try a.dupe(u8, "zzq"));
    try editor.command_cache.commands.append(try a.dupe(u8, "zzqbar"));
    try editor.command_cache.commands.append(try a.dupe(u8, "zzqbaz"));

    // Partial match: Tab completion must show matching commands.
    try editor.buffer.appendSlice("zz");
    editor.cursor_pos = editor.buffer.items.len;
    editor.collectCompletions();
    var n: usize = 0;
    for (editor.candidates.items) |c| {
        if (std.mem.eql(u8, c, "zzq") or std.mem.eql(u8, c, "zzqbar") or std.mem.eql(u8, c, "zzqbaz")) n += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n);

    // Exact match: Tab completion must still invoke/show matching commands.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("zzq");
    editor.cursor_pos = editor.buffer.items.len;
    editor.collectCompletions();
    n = 0;
    for (editor.candidates.items) |c| {
        if (std.mem.eql(u8, c, "zzq") or std.mem.eql(u8, c, "zzqbar") or std.mem.eql(u8, c, "zzqbaz")) n += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n);
}

test "Editor ghost suggestions stay responsive for single-char and exact input" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    editor.command_cache.commands.clearRetainingCapacity();
    editor.command_cache.loaded = true;
    const a = editor.command_cache.arena.allocator();
    try editor.command_cache.commands.append(try a.dupe(u8, "zzq"));
    try editor.command_cache.commands.append(try a.dupe(u8, "zzqbar"));

    // Single-character input gets a command suggestion.
    try editor.buffer.appendSlice("z");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);

    // Exact command still gets history suggestion; Tab completion stays independent.
    const h = try allocator.dupe(u8, "zzq --flag");
    try editor.history.append(h);
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("zzq");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings(" --flag", editor.ghost_suggestion.?);

    editor.collectCompletions();
    var n: usize = 0;
    for (editor.candidates.items) |c| {
        if (std.mem.eql(u8, c, "zzq") or std.mem.eql(u8, c, "zzqbar")) n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
}


test "Editor history up/down matches prefix of typed input" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.history.append(try allocator.dupe(u8, "git push origin main"));
    try editor.history.append(try allocator.dupe(u8, "git commit -m \"msg\""));
    try editor.history.append(try allocator.dupe(u8, "echo hello"));

    try editor.buffer.appendSlice("git");
    editor.cursor_pos = editor.buffer.items.len;

    // Up shows the most recent history entry starting with the typed prefix.
    editor.historyUp();
    try std.testing.expectEqualStrings("git push origin main", editor.buffer.items);
    try std.testing.expectEqual(editor.hist_index, 0);

    // Repeated Up walks older matching entries.
    editor.historyUp();
    try std.testing.expectEqualStrings("git commit -m \"msg\"", editor.buffer.items);
    try std.testing.expectEqual(editor.hist_index, 1);

    // No older match: Up stays put.
    editor.historyUp();
    try std.testing.expectEqualStrings("git commit -m \"msg\"", editor.buffer.items);

    // Down walks back to the newer match.
    editor.historyDown();
    try std.testing.expectEqualStrings("git push origin main", editor.buffer.items);

    // Down past the first match restores the typed input.
    editor.historyDown();
    try std.testing.expectEqualStrings("git", editor.buffer.items);
    try std.testing.expect(editor.hist_index == null);
}

test "Editor history up/down with empty input walks all history" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.history.append(try allocator.dupe(u8, "git push origin main"));
    try editor.history.append(try allocator.dupe(u8, "echo hello"));

    editor.historyUp();
    try std.testing.expectEqualStrings("git push origin main", editor.buffer.items);

    editor.historyUp();
    try std.testing.expectEqualStrings("echo hello", editor.buffer.items);

    editor.historyDown();
    try std.testing.expectEqualStrings("git push origin main", editor.buffer.items);

    editor.historyDown();
    try std.testing.expectEqualStrings("", editor.buffer.items);
    try std.testing.expect(editor.hist_index == null);
}

test "Editor history prefix search with no match stays put" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();

    try editor.history.append(try allocator.dupe(u8, "git push origin main"));

    try editor.buffer.appendSlice("zzz");
    editor.cursor_pos = editor.buffer.items.len;
    editor.historyUp();
    try std.testing.expectEqualStrings("zzz", editor.buffer.items);
    try std.testing.expect(editor.hist_index == null);
    editor.historyDown();
    try std.testing.expectEqualStrings("zzz", editor.buffer.items);
}

test "Editor updateGhost command-position dir exact/partial/ambiguous" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(std.testing.io, "app");
    try tmp_dir.dir.createDirPath(std.testing.io, "app2");
    try tmp_dir.dir.createDirPath(std.testing.io, "apple");
    {
        const f = try tmp_dir.dir.createFile(std.testing.io, "apfile", .{});
        defer f.close(std.testing.io);
    }

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp_dir.dir.realPath(std.testing.io, &tmp_buf);
    const tmp_path = tmp_buf[0..tmp_len];

    var old_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = posix.system.getcwd(&old_cwd_buf, old_cwd_buf.len);
    const old_cwd = if (posix.errno(rc) == .SUCCESS) std.mem.sliceTo(&old_cwd_buf, 0) else ".";
    defer {
        var old_z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (completion.toCStr(&old_z, old_cwd)) |pz| {
            _ = posix.system.chdir(pz.ptr);
        }
    }
    var new_z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (completion.toCStr(&new_z, tmp_path)) |pz| {
        _ = posix.system.chdir(pz.ptr);
    }

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();
    editor.command_cache.commands.clearRetainingCapacity();
    editor.command_cache.loaded = true;

    // Partial dir name (ambiguous: app/app2/apple) -> directory suggestion, strict prefix.
    try editor.buffer.appendSlice("ap");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("p/", editor.ghost_suggestion.?); // shortest: app

    // Exact dir name still allows a longer strict-prefix suggestion.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("app");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);

    // Partial after shared prefix -> suggests "e/" for apple.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("appl");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("e/", editor.ghost_suggestion.?);

    // After Space: argument/path suggestions.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cd ap");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);

    // History suggestion still works for command-position prefixes.
    const h1 = try allocator.dupe(u8, "greet prod");
    try editor.history.append(h1);
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("gre");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("et prod", editor.ghost_suggestion.?);
}

test "Editor autosuggestions prefer recent frequent successful and skip stale paths" {
    const allocator = std.testing.allocator;
    const term = try Term.init();
    defer @constCast(&term).deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "real_dir");
    {
        const f = try tmp.dir.createFile(std.testing.io, "real.txt", .{});
        defer f.close(std.testing.io);
    }

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(std.testing.io, &tmp_buf);
    const tmp_path = tmp_buf[0..tmp_len];

    var hist_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const hist_path = try std.fmt.bufPrint(&hist_path_buf, "{s}/hist", .{tmp_path});
    const real_dir = try std.fmt.allocPrint(allocator, "{s}/real_dir", .{tmp_path});
    defer allocator.free(real_dir);
    const gone_dir = try std.fmt.allocPrint(allocator, "{s}/gone_dir", .{tmp_path});
    defer allocator.free(gone_dir);
    const real_file = try std.fmt.allocPrint(allocator, "{s}/real.txt", .{tmp_path});
    defer allocator.free(real_file);
    const gone_file = try std.fmt.allocPrint(allocator, "{s}/gone.txt", .{tmp_path});
    defer allocator.free(gone_file);

    const hist_content = try std.fmt.allocPrint(
        allocator,
        \\git status
        \\git status
        \\git status
        \\git status
        \\git stash
        \\git badcmd
        \\cd {s}
        \\cd {s}
        \\cat {s}
        \\cat {s}
        \\touch {s}/new_file.txt
        \\
    ,
        .{ real_dir, gone_dir, real_file, gone_file, tmp_path },
    );
    defer allocator.free(hist_content);
    try writeFile(hist_path, hist_content);

    var editor = Editor.init(allocator, std.testing.io, std.process.Environ.empty, &term, "> ");
    defer editor.deinit();
    editor.loadHistoryFromFile(hist_path);

    // Mark "git badcmd" as failed (exit 127).
    const bad_key = try allocator.dupe(u8, "git badcmd");
    try editor.cmd_status.put(bad_key, 127);

    // Frequent "git status" beats slightly more recent "git stash", skipping failed "git badcmd".
    try editor.buffer.appendSlice("git ");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("status", editor.ghost_suggestion.?);

    // Failed command is never suggested even on exact prefix.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("git bad");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion == null);

    // Stale cd/cat paths are skipped in favor of valid alternatives, without pruning history.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cd ");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings(real_dir, editor.ghost_suggestion.?);

    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("cat ");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings(real_file, editor.ghost_suggestion.?);

    var kept_gone_dir = false;
    const expected_gone_cd = try std.fmt.allocPrint(allocator, "cd {s}", .{gone_dir});
    defer allocator.free(expected_gone_cd);
    for (editor.history.items) |h| {
        if (std.mem.eql(u8, h, expected_gone_cd)) kept_gone_dir = true;
    }
    try std.testing.expect(kept_gone_dir);

    // touch creates new files, so nonexistent target is still suggested.
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("touch ");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    const expected_touch = try std.fmt.allocPrint(allocator, "{s}/new_file.txt", .{tmp_path});
    defer allocator.free(expected_touch);
    try std.testing.expectEqualStrings(expected_touch, editor.ghost_suggestion.?);

    // Right arrow at end of line accepts the ghost suggestion.
    editor.moveCursorRight();
    const full_touch = try std.fmt.allocPrint(allocator, "touch {s}/new_file.txt", .{tmp_path});
    defer allocator.free(full_touch);
    try std.testing.expectEqualStrings(full_touch, editor.buffer.items);

    // Command-name fallback skips failed history commands.
    editor.command_cache.commands.clearRetainingCapacity();
    editor.command_cache.loaded = true;
    const fail_cmd = try allocator.dupe(u8, "zzzfail arg");
    const ok_cmd = try allocator.dupe(u8, "zzzok arg");
    try editor.history.append(fail_cmd);
    try editor.history.append(ok_cmd);
    try editor.cmd_status.put(try allocator.dupe(u8, "zzzfail arg"), 127);
    const picked = completion.findHistoryCommandName(editor.history.items, "zzz", &editor.cmd_status, &editor.history_freq);
    try std.testing.expect(picked != null);
    try std.testing.expectEqualStrings("zzzok", picked.?);

    // suppress_cmd also prevents suggesting a failed command.
    editor.suppress_cmd = "git status";
    editor.buffer.clearRetainingCapacity();
    try editor.buffer.appendSlice("git ");
    editor.cursor_pos = editor.buffer.items.len;
    editor.updateGhost();
    try std.testing.expect(editor.ghost_suggestion != null);
    try std.testing.expectEqualStrings("stash", editor.ghost_suggestion.?);
}

