//! agents_cmd.zig — Multi-agent management commands.
//!
//! Provides `agents add`, `agents list`, and `agents remove` subcommands
//! for managing per-agent workspaces with independent identity, memory,
//! and optional Telegram bot binding.

const std = @import("std");
const builtin = @import("builtin");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const config_types = @import("config_types.zig");
const NamedAgentConfig = config_types.NamedAgentConfig;
const TelegramConfig = config_types.TelegramConfig;
const agent_routing = @import("agent_routing.zig");
const onboard = @import("onboard.zig");
const platform = @import("platform.zig");

const log = std.log.scoped(.agents_cmd);

// ═══════════════════════════════════════════════════════════════════════════
// Public API
// ═══════════════════════════════════════════════════════════════════════════

/// Run the `agents` subcommand. Dispatches to add/list/remove based on args.
pub fn run(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    var stdout_buf: [4096]u8 = undefined;
    var bw = std.fs.File.stdout().writer(&stdout_buf);
    const out = &bw.interface;

    if (args.len == 0) {
        try printUsage(out);
        return;
    }

    const subcmd = args[0];
    const sub_args = args[1..];

    if (std.mem.eql(u8, subcmd, "add")) {
        try runAdd(allocator, out, sub_args);
    } else if (std.mem.eql(u8, subcmd, "list")) {
        try runList(allocator, out);
    } else if (std.mem.eql(u8, subcmd, "remove")) {
        try runRemove(allocator, out, sub_args);
    } else if (std.mem.eql(u8, subcmd, "help") or std.mem.eql(u8, subcmd, "--help")) {
        try printUsage(out);
    } else {
        try out.print("Unknown agents subcommand: {s}\n\n", .{subcmd});
        try printUsage(out);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Subcommands
// ═══════════════════════════════════════════════════════════════════════════

/// Interactive wizard to add a new named agent with per-agent workspace.
fn runAdd(allocator: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !void {
    _ = args;

    onboard.resetStdinLineReader();

    var cfg = Config.load(allocator) catch {
        try out.writeAll("No config found. Run `nullclaw onboard` first.\n");
        try out.flush();
        return;
    };
    defer cfg.deinit();

    try out.writeAll("\n  ── Add a new agent ──\n\n");
    try out.flush();

    var input_buf: [512]u8 = undefined;

    // ── Step 1: Agent name ──
    try out.writeAll("  Step 1/6: Agent name (lowercase, no spaces): ");
    var name_buf: [256]u8 = undefined;
    const agent_name = onboard.prompt(out, &name_buf, "", "") orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    if (agent_name.len == 0) {
        try out.writeAll("  Error: Agent name cannot be empty.\n");
        try out.flush();
        return;
    }
    // Validate: lowercase alphanumeric + hyphens/underscores only
    for (agent_name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') {
            try out.print("  Error: Invalid character '{c}' in agent name. Use lowercase letters, numbers, hyphens, underscores.\n", .{c});
            try out.flush();
            return;
        }
    }
    // Check for duplicates
    for (cfg.agents) |existing| {
        if (std.mem.eql(u8, existing.name, agent_name)) {
            try out.print("  Error: Agent '{s}' already exists.\n", .{agent_name});
            try out.flush();
            return;
        }
    }
    try out.print("  -> {s}\n\n", .{agent_name});

    // ── Step 2: Provider selection ──
    try out.writeAll("  Step 2/6: Select a provider\n");
    for (onboard.known_providers, 0..) |p, i| {
        try out.print("    [{d}] {s}\n", .{ i + 1, p.label });
    }
    try out.writeAll("  Choice [1]: ");
    const provider_idx = onboard.promptChoice(out, &input_buf, onboard.known_providers.len, 0) orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    const provider = if (provider_idx < onboard.known_providers.len)
        onboard.known_providers[provider_idx]
    else
        onboard.known_providers[0];
    try out.print("  -> {s}\n\n", .{provider.label});

    // ── Step 3: API key ──
    try out.print("  Step 3/6: API key [${s} or raw key, Enter to skip]: ", .{provider.env_var});
    var api_key_buf: [512]u8 = undefined;
    const api_key_input = onboard.prompt(out, &api_key_buf, "", "") orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    const api_key: ?[]const u8 = if (api_key_input.len > 0) api_key_input else null;
    if (api_key != null) {
        try out.writeAll("  -> API key set\n\n");
    } else {
        try out.print("  -> Will use ${s} from environment\n\n", .{provider.env_var});
    }

    // ── Step 4: Model ──
    try out.print("  Step 4/6: Model [{s}]: ", .{provider.default_model});
    var model_buf: [256]u8 = undefined;
    const model_input = onboard.prompt(out, &model_buf, "", provider.default_model) orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    try out.print("  -> {s}\n\n", .{model_input});

    // ── Step 5: Identity (name + vibe) ──
    try out.writeAll("  Step 5/6: Agent identity\n");
    try out.print("  Display name [{s}]: ", .{agent_name});
    var display_name_buf: [256]u8 = undefined;
    const display_name = onboard.prompt(out, &display_name_buf, "", agent_name) orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    try out.writeAll("  Vibe (e.g. sharp, warm, chaotic, calm) [warm and clear]: ");
    var vibe_buf: [256]u8 = undefined;
    const agent_vibe = onboard.prompt(out, &vibe_buf, "", "warm and clear") orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    try out.print("  -> {s} ({s})\n\n", .{ display_name, agent_vibe });

    // ── Step 6: Telegram bot (optional) ──
    try out.writeAll("  Step 6/6: Set up a Telegram bot for this agent? [y/N]: ");
    const tg_input = onboard.prompt(out, &input_buf, "", "n") orelse {
        try out.writeAll("\n  Aborted.\n");
        try out.flush();
        return;
    };
    var tg_configured = false;
    var tg_token_owned: ?[]const u8 = null;
    var tg_allow_from: ?[]const []const u8 = null;
    defer {
        if (tg_token_owned) |t| allocator.free(t);
        if (tg_allow_from) |af| {
            for (af) |entry| allocator.free(entry);
            allocator.free(af);
        }
    }

    if (tg_input.len > 0 and (tg_input[0] == 'y' or tg_input[0] == 'Y')) {
        var token_buf: [512]u8 = undefined;
        try out.writeAll("  Telegram bot token [$TELEGRAM_BOT_TOKEN or raw token]: ");
        const tg_token = onboard.prompt(out, &token_buf, "", "") orelse {
            try out.writeAll("\n  Aborted.\n");
            try out.flush();
            return;
        };
        if (tg_token.len > 0) {
            try out.writeAll("  Telegram allow_from (username/user_id, comma-separated) [*]: ");
            const allow_input = onboard.prompt(out, &input_buf, "", "") orelse {
                try out.writeAll("\n  Aborted.\n");
                try out.flush();
                return;
            };
            tg_token_owned = try allocator.dupe(u8, tg_token);
            tg_allow_from = try onboard.parseTelegramAllowFrom(allocator, allow_input);
            tg_configured = true;
            try out.writeAll("  -> Telegram bot configured\n\n");
        } else {
            try out.writeAll("  -> Telegram skipped (no token)\n\n");
        }
    } else {
        try out.writeAll("  -> Telegram skipped\n\n");
    }

    // ── Apply ──
    // 1. Build per-agent workspace path
    const home = try platform.getHomeDir(allocator);
    defer allocator.free(home);
    const workspace_dir = try std.fs.path.join(allocator, &.{ home, ".nullclaw", "agents", agent_name });
    defer allocator.free(workspace_dir);

    // 2. Build shared memory path
    const shared_memory_path = try std.fs.path.join(allocator, &.{ home, ".nullclaw", "shared" });
    defer allocator.free(shared_memory_path);

    // Ensure directories exist
    const agents_parent = try std.fs.path.join(allocator, &.{ home, ".nullclaw", "agents" });
    defer allocator.free(agents_parent);
    std.fs.makeDirAbsolute(agents_parent) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    std.fs.makeDirAbsolute(workspace_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    std.fs.makeDirAbsolute(shared_memory_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // 3. Scaffold workspace files
    try onboard.scaffoldWorkspace(allocator, workspace_dir, &onboard.ProjectContext{}, null);

    // 4. Write personalized IDENTITY.md
    const identity_content = try onboard.identityTemplateWithValues(allocator, display_name, agent_vibe);
    defer allocator.free(identity_content);
    {
        const identity_path = try std.fs.path.join(allocator, &.{ workspace_dir, "IDENTITY.md" });
        defer allocator.free(identity_path);
        const file = try std.fs.createFileAbsolute(identity_path, .{});
        defer file.close();
        try file.writeAll(identity_content);
    }

    // 5. Create new NamedAgentConfig and append to agents list
    const new_agent = NamedAgentConfig{
        .name = try cfg.allocator.dupe(u8, agent_name),
        .provider = try cfg.allocator.dupe(u8, provider.key),
        .model = try cfg.allocator.dupe(u8, model_input),
        .api_key = if (api_key) |k| try cfg.allocator.dupe(u8, k) else null,
        .workspace_dir = try cfg.allocator.dupe(u8, workspace_dir),
    };

    // Append to agents slice
    var agents_list = std.ArrayListUnmanaged(NamedAgentConfig).empty;
    try agents_list.ensureTotalCapacity(cfg.allocator, cfg.agents.len + 1);
    for (cfg.agents) |a| {
        try agents_list.append(cfg.allocator, a);
    }
    try agents_list.append(cfg.allocator, new_agent);
    cfg.agents = try agents_list.toOwnedSlice(cfg.allocator);

    // 6. Add Telegram account + binding if configured
    if (tg_configured) {
        // Add Telegram account with agent-specific account_id
        const tg_account = TelegramConfig{
            .account_id = try cfg.allocator.dupe(u8, agent_name),
            .bot_token = try cfg.allocator.dupe(u8, tg_token_owned.?),
            .allow_from = blk: {
                const af = try cfg.allocator.alloc([]const u8, tg_allow_from.?.len);
                for (tg_allow_from.?, 0..) |entry, i| {
                    af[i] = try cfg.allocator.dupe(u8, entry);
                }
                break :blk af;
            },
        };

        // Append to existing Telegram accounts
        var tg_list = std.ArrayListUnmanaged(TelegramConfig).empty;
        try tg_list.ensureTotalCapacity(cfg.allocator, cfg.channels.telegram.len + 1);
        for (cfg.channels.telegram) |t| {
            try tg_list.append(cfg.allocator, t);
        }
        try tg_list.append(cfg.allocator, tg_account);
        cfg.channels.telegram = try tg_list.toOwnedSlice(cfg.allocator);

        // Add binding: route this telegram account_id to this agent
        const binding = agent_routing.AgentBinding{
            .agent_id = try cfg.allocator.dupe(u8, agent_name),
            .match = .{
                .channel = try cfg.allocator.dupe(u8, "telegram"),
                .account_id = try cfg.allocator.dupe(u8, agent_name),
            },
        };

        var bindings_list = std.ArrayListUnmanaged(agent_routing.AgentBinding).empty;
        try bindings_list.ensureTotalCapacity(cfg.allocator, cfg.agent_bindings.len + 1);
        for (cfg.agent_bindings) |b| {
            try bindings_list.append(cfg.allocator, b);
        }
        try bindings_list.append(cfg.allocator, binding);
        cfg.agent_bindings = try bindings_list.toOwnedSlice(cfg.allocator);
    }

    // 7. Set shared_memory_path if not already set
    if (cfg.memory.shared_memory_path == null) {
        cfg.memory.shared_memory_path = try cfg.allocator.dupe(u8, shared_memory_path);
    }

    // 8. Save config
    try cfg.save();

    // ── Summary ──
    try out.writeAll("  ── Agent created ──\n\n");
    try out.print("  [OK] Name:       {s}\n", .{agent_name});
    try out.print("  [OK] Provider:   {s}\n", .{provider.key});
    try out.print("  [OK] Model:      {s}\n", .{model_input});
    try out.print("  [OK] Workspace:  {s}\n", .{workspace_dir});
    try out.print("  [OK] Identity:   {s} ({s})\n", .{ display_name, agent_vibe });
    if (tg_configured) {
        try out.print("  [OK] Telegram:   bound (account_id={s})\n", .{agent_name});
    }
    try out.writeAll("\n  Next steps:\n");
    try out.print("    1. Start this agent:  nullclaw agent -n {s} -m \"Hello!\"\n", .{agent_name});
    try out.print("    2. Edit identity:     {s}/IDENTITY.md\n", .{workspace_dir});
    try out.print("    3. Edit personality:  {s}/SOUL.md\n", .{workspace_dir});
    try out.writeAll("\n");
    try out.flush();
}

/// List all configured named agents.
fn runList(allocator: std.mem.Allocator, out: *std.Io.Writer) !void {
    var cfg = Config.load(allocator) catch {
        try out.writeAll("No config found. Run `nullclaw onboard` first.\n");
        try out.flush();
        return;
    };
    defer cfg.deinit();

    if (cfg.agents.len == 0) {
        try out.writeAll("No agents configured. Use `nullclaw agents add` to create one.\n");
        try out.flush();
        return;
    }

    try out.writeAll("\nConfigured agents:\n\n");
    for (cfg.agents, 0..) |a, i| {
        try out.print("  {d}. {s}\n", .{ i + 1, a.name });
        try out.print("     provider: {s}  model: {s}\n", .{ a.provider, a.model });
        if (a.workspace_dir) |wd| {
            try out.print("     workspace: {s}\n", .{wd});
        }
        // Check if there's a binding for this agent
        for (cfg.agent_bindings) |b| {
            if (std.mem.eql(u8, b.agent_id, a.name)) {
                if (b.match.channel) |ch| {
                    if (b.match.account_id) |aid| {
                        try out.print("     binding: {s} (account: {s})\n", .{ ch, aid });
                    } else {
                        try out.print("     binding: {s}\n", .{ch});
                    }
                }
            }
        }
        try out.writeAll("\n");
    }
    try out.flush();
}

/// Remove a named agent by name.
fn runRemove(allocator: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !void {
    if (args.len == 0) {
        try out.writeAll("Usage: nullclaw agents remove <agent-name>\n");
        try out.flush();
        return;
    }
    const target_name = args[0];

    var cfg = Config.load(allocator) catch {
        try out.writeAll("No config found. Run `nullclaw onboard` first.\n");
        try out.flush();
        return;
    };
    defer cfg.deinit();

    // Find and remove agent from list
    var found = false;
    var new_agents = std.ArrayListUnmanaged(NamedAgentConfig).empty;
    try new_agents.ensureTotalCapacity(cfg.allocator, cfg.agents.len);
    for (cfg.agents) |a| {
        if (std.mem.eql(u8, a.name, target_name)) {
            found = true;
            continue; // skip this one
        }
        try new_agents.append(cfg.allocator, a);
    }

    if (!found) {
        try out.print("Agent '{s}' not found.\n", .{target_name});
        try out.flush();
        return;
    }
    cfg.agents = try new_agents.toOwnedSlice(cfg.allocator);

    // Remove associated bindings
    var new_bindings = std.ArrayListUnmanaged(agent_routing.AgentBinding).empty;
    try new_bindings.ensureTotalCapacity(cfg.allocator, cfg.agent_bindings.len);
    for (cfg.agent_bindings) |b| {
        if (std.mem.eql(u8, b.agent_id, target_name)) continue;
        try new_bindings.append(cfg.allocator, b);
    }
    cfg.agent_bindings = try new_bindings.toOwnedSlice(cfg.allocator);

    // Remove associated Telegram account (if account_id == agent name)
    var new_tg = std.ArrayListUnmanaged(TelegramConfig).empty;
    try new_tg.ensureTotalCapacity(cfg.allocator, cfg.channels.telegram.len);
    for (cfg.channels.telegram) |t| {
        if (std.mem.eql(u8, t.account_id, target_name)) continue;
        try new_tg.append(cfg.allocator, t);
    }
    cfg.channels.telegram = try new_tg.toOwnedSlice(cfg.allocator);

    try cfg.save();

    try out.print("Agent '{s}' removed.\n", .{target_name});
    try out.writeAll("Note: The workspace directory was NOT deleted. Remove it manually if desired.\n");
    try out.flush();
}

// ═══════════════════════════════════════════════════════════════════════════
// Helpers
// ═══════════════════════════════════════════════════════════════════════════

fn printUsage(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\Usage: nullclaw agents <subcommand>
        \\
        \\Subcommands:
        \\  add       Add a new agent with per-agent workspace
        \\  list      List all configured agents
        \\  remove    Remove an agent (keeps workspace files)
        \\  help      Show this help
        \\
    );
    try out.flush();
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "printUsage does not crash" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try printUsage(&aw.writer);
}

test "runList with no config does not crash" {
    // This will fail to load config (test env), which is handled gracefully
    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    // runList should handle the "no config" case without error
    runList(allocator, &aw.writer) catch {
        // Expected in test environment — no real config file
    };
}
