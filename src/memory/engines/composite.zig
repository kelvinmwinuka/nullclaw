//! Composite Memory — per-agent private + shared pool memory backend.
//!
//! Wraps two `Memory` vtable instances (private and shared) into a single
//! Memory interface:
//!   - `store()` writes to private only
//!   - `recall()` queries both, merges and deduplicates by key
//!   - `list()` queries both, merges and deduplicates by key
//!   - `get()` checks private first, falls back to shared
//!   - `forget()` targets private only
//!   - `count()` returns private count
//!   - `healthCheck()` returns true only if both backends are healthy
//!   - `publish()` copies a memory from private to shared pool
//!
//! This backend is used when a named agent has its own workspace (private
//! memory.db) plus a shared memory pool at `~/.nullclaw/shared/memory.db`.

const std = @import("std");
const root = @import("../root.zig");
const Memory = root.Memory;
const MemoryCategory = root.MemoryCategory;
const MemoryEntry = root.MemoryEntry;

pub const CompositeMemory = struct {
    allocator: std.mem.Allocator,
    private: Memory,
    shared: Memory,
    owns_private: bool,
    owns_shared: bool,
    owns_self: bool = false,

    const Self = @This();

    /// Create a composite memory wrapping private + shared backends.
    /// If `owns_private` is true, `private` will be deinited on cleanup.
    /// If `owns_shared` is true, `shared` will be deinited on cleanup.
    pub fn init(allocator: std.mem.Allocator, private: Memory, shared: Memory, owns_private: bool, owns_shared: bool) Self {
        return .{
            .allocator = allocator,
            .private = private,
            .shared = shared,
            .owns_private = owns_private,
            .owns_shared = owns_shared,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.owns_shared) {
            self.shared.deinit();
        }
        if (self.owns_private) {
            self.private.deinit();
        }
        if (self.owns_self) {
            self.allocator.destroy(self);
        }
    }

    /// Publish a memory entry from private to shared pool.
    /// Reads from private, then stores into shared.
    pub fn publish(self: *Self, allocator: std.mem.Allocator, key: []const u8) !bool {
        const entry = try self.private.get(allocator, key) orelse return false;
        defer entry.deinit(allocator);
        try self.shared.store(key, entry.content, entry.category, entry.session_id);
        return true;
    }

    // ── VTable implementation ─────────────────────────────────────────

    fn implName(_: *anyopaque) []const u8 {
        return "composite";
    }

    fn implStore(ptr: *anyopaque, key: []const u8, content: []const u8, category: MemoryCategory, session_id: ?[]const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.private.store(key, content, category, session_id);
    }

    fn implRecall(ptr: *anyopaque, allocator: std.mem.Allocator, query: []const u8, limit: usize, session_id: ?[]const u8) anyerror![]MemoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Query both backends
        const private_results = try self.private.recall(allocator, query, limit, session_id);
        const shared_results = self.shared.recall(allocator, query, limit, session_id) catch |err| {
            // If shared fails, return private results only
            std.log.scoped(.composite_memory).warn("shared recall failed: {}", .{err});
            return private_results;
        };

        // Merge + deduplicate by key (private wins on collision)
        return mergeEntries(allocator, private_results, shared_results, limit);
    }

    fn implGet(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?MemoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Private first — if found, return it
        if (try self.private.get(allocator, key)) |entry| {
            return entry;
        }

        // Fall back to shared
        return self.shared.get(allocator, key);
    }

    fn implList(ptr: *anyopaque, allocator: std.mem.Allocator, category: ?MemoryCategory, session_id: ?[]const u8) anyerror![]MemoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const private_results = try self.private.list(allocator, category, session_id);
        const shared_results = self.shared.list(allocator, category, session_id) catch |err| {
            std.log.scoped(.composite_memory).warn("shared list failed: {}", .{err});
            return private_results;
        };

        // Merge + deduplicate (no limit for list — pass maxInt)
        return mergeEntries(allocator, private_results, shared_results, std.math.maxInt(usize));
    }

    fn implForget(ptr: *anyopaque, key: []const u8) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.private.forget(key);
    }

    fn implCount(ptr: *anyopaque) anyerror!usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.private.count();
    }

    fn implHealthCheck(ptr: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.private.healthCheck() and self.shared.healthCheck();
    }

    fn implDeinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Memory.VTable{
        .name = &implName,
        .store = &implStore,
        .recall = &implRecall,
        .get = &implGet,
        .list = &implList,
        .forget = &implForget,
        .count = &implCount,
        .healthCheck = &implHealthCheck,
        .deinit = &implDeinit,
    };

    pub fn memory(self: *Self) Memory {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }
};

/// Merge two entry slices, deduplicating by key (first slice wins).
/// Both input slices are freed (ownership transferred to this function).
/// Returns a new merged slice capped at `limit`.
fn mergeEntries(
    allocator: std.mem.Allocator,
    primary: []MemoryEntry,
    secondary: []MemoryEntry,
    limit: usize,
) ![]MemoryEntry {
    // Track keys from primary to deduplicate
    var seen: std.StringHashMapUnmanaged(void) = .{};
    defer seen.deinit(allocator);

    // Count how many from secondary are NOT duplicates
    for (primary) |entry| {
        seen.put(allocator, entry.key, {}) catch {};
    }

    var unique_secondary_count: usize = 0;
    for (secondary) |entry| {
        if (seen.get(entry.key) == null) {
            unique_secondary_count += 1;
        }
    }

    const total = @min(primary.len + unique_secondary_count, limit);

    if (unique_secondary_count == 0) {
        // No new entries from secondary — free it and return primary (possibly trimmed)
        root.freeEntries(allocator, secondary);
        if (primary.len <= limit) return primary;

        // Trim primary
        var trimmed = try allocator.alloc(MemoryEntry, limit);
        for (primary[0..limit], 0..) |entry, i| {
            trimmed[i] = entry;
        }
        for (primary[limit..]) |*entry| {
            entry.deinit(allocator);
        }
        allocator.free(primary);
        return trimmed;
    }

    var merged = try allocator.alloc(MemoryEntry, total);
    errdefer allocator.free(merged);

    // Copy primary entries (up to limit)
    const primary_take = @min(primary.len, limit);
    for (primary[0..primary_take], 0..) |entry, i| {
        merged[i] = entry;
    }

    // Free excess primary entries beyond limit
    for (primary[primary_take..]) |*entry| {
        entry.deinit(allocator);
    }

    // Fill remaining slots from secondary (deduplicated)
    var merged_idx: usize = primary_take;
    for (secondary) |*entry| {
        if (merged_idx >= total) {
            entry.deinit(allocator);
            continue;
        }
        if (seen.get(entry.key) != null) {
            // Duplicate — free it
            entry.deinit(allocator);
            continue;
        }
        merged[merged_idx] = entry.*;
        merged_idx += 1;
    }

    // Free the original slice containers (entries are now owned by merged)
    allocator.free(primary);
    allocator.free(secondary);

    // If we didn't fill all slots (shouldn't happen, but safety)
    if (merged_idx < total) {
        const actual = try allocator.alloc(MemoryEntry, merged_idx);
        for (merged[0..merged_idx], 0..) |entry, i| {
            actual[i] = entry;
        }
        allocator.free(merged);
        return actual;
    }

    return merged;
}

// ── Tests ──────────────────────────────────────────────────────────

const InMemoryLruMemory = @import("memory_lru.zig").InMemoryLruMemory;

test "composite memory name is composite" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    // shared will be deinited by composite
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();
    try std.testing.expectEqualStrings("composite", m.name());
}

test "composite store goes to private only" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();
    try m.store("key1", "value1", .core, null);

    // Private should have it
    try std.testing.expectEqual(@as(usize, 1), try private.memory().count());
    // Shared should NOT have it
    try std.testing.expectEqual(@as(usize, 0), try shared.memory().count());
}

test "composite get checks private first then shared" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    // Store in shared only
    try shared.memory().store("shared_key", "shared_value", .core, null);

    // Get via composite should find it
    const entry = try m.get(std.testing.allocator, "shared_key") orelse return error.TestUnexpectedResult;
    defer entry.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("shared_value", entry.content);

    // Store same key in private — private should win
    try m.store("shared_key", "private_value", .core, null);
    const entry2 = try m.get(std.testing.allocator, "shared_key") orelse return error.TestUnexpectedResult;
    defer entry2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("private_value", entry2.content);
}

test "composite recall merges and deduplicates" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    // Store entries in both
    try private.memory().store("key_a", "private alpha", .core, null);
    try shared.memory().store("key_b", "shared beta", .core, null);
    try shared.memory().store("key_a", "shared alpha", .core, null); // duplicate key

    const results = try m.recall(std.testing.allocator, "alpha", 10, null);
    defer root.freeEntries(std.testing.allocator, results);

    // Should have at most 2 unique keys (key_a from private wins, key_b from shared)
    // Actual count depends on LRU recall behavior (substring match)
    try std.testing.expect(results.len >= 1);

    // Verify no duplicate keys
    var key_set: std.StringHashMapUnmanaged(void) = .{};
    defer key_set.deinit(std.testing.allocator);
    for (results) |entry| {
        const prev = try key_set.fetchPut(std.testing.allocator, entry.key, {});
        try std.testing.expect(prev == null); // no duplicates
    }
}

test "composite list merges both backends" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    try private.memory().store("priv_1", "val1", .core, null);
    try shared.memory().store("shared_1", "val2", .daily, null);

    const listed = try m.list(std.testing.allocator, null, null);
    defer root.freeEntries(std.testing.allocator, listed);

    try std.testing.expectEqual(@as(usize, 2), listed.len);
}

test "composite forget targets private only" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    try private.memory().store("key1", "val", .core, null);
    try shared.memory().store("key2", "val", .core, null);

    // Forget key in private
    const forgot = try m.forget("key1");
    try std.testing.expect(forgot);

    // Shared entry untouched
    try std.testing.expectEqual(@as(usize, 1), try shared.memory().count());
    try std.testing.expectEqual(@as(usize, 0), try private.memory().count());
}

test "composite count returns private count" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    try private.memory().store("p1", "v", .core, null);
    try shared.memory().store("s1", "v", .core, null);
    try shared.memory().store("s2", "v", .core, null);

    // Count is private only
    try std.testing.expectEqual(@as(usize, 1), try m.count());
}

test "composite healthCheck requires both healthy" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();
    try std.testing.expect(m.healthCheck());
}

test "composite publish copies from private to shared" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    // Store in private
    try private.memory().store("publish_key", "important memory", .core, null);

    // Publish to shared
    const published = try composite.publish(std.testing.allocator, "publish_key");
    try std.testing.expect(published);

    // Shared should now have it
    const entry = try shared.memory().get(std.testing.allocator, "publish_key") orelse return error.TestUnexpectedResult;
    defer entry.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("important memory", entry.content);
}

test "composite publish returns false for missing key" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const published = try composite.publish(std.testing.allocator, "nonexistent");
    try std.testing.expect(!published);
}

test "composite owns_shared deinits shared on cleanup" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();

    const shared_ptr = try std.testing.allocator.create(InMemoryLruMemory);
    shared_ptr.* = InMemoryLruMemory.init(std.testing.allocator, 100);
    shared_ptr.owns_self = true;

    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared_ptr.memory(), false, true);
    composite.deinit(); // should deinit + destroy shared_ptr
    // No leak = test passes (testing allocator detects leaks)
}

test "composite recall respects limit" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    // Store multiple entries
    try private.memory().store("alpha_1", "alpha one", .core, null);
    try private.memory().store("alpha_2", "alpha two", .core, null);
    try shared.memory().store("alpha_3", "alpha three", .core, null);

    const results = try m.recall(std.testing.allocator, "alpha", 2, null);
    defer root.freeEntries(std.testing.allocator, results);
    try std.testing.expect(results.len <= 2);
}

test "composite list deduplicates same key across backends" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();

    // Same key in both
    try private.memory().store("dup_key", "private version", .core, null);
    try shared.memory().store("dup_key", "shared version", .core, null);

    const listed = try m.list(std.testing.allocator, null, null);
    defer root.freeEntries(std.testing.allocator, listed);

    // Should have exactly 1 entry (deduplicated)
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    // And it should be the private version
    try std.testing.expectEqualStrings("private version", listed[0].content);
}

test "composite store accepts session_id" {
    var private = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer private.deinit();
    var shared = InMemoryLruMemory.init(std.testing.allocator, 100);
    defer shared.deinit();
    var composite = CompositeMemory.init(std.testing.allocator, private.memory(), shared.memory(), false, false);
    defer composite.deinit();

    const m = composite.memory();
    try m.store("k", "v", .conversation, "session-abc");
}
