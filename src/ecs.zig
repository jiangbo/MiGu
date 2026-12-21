const std = @import("std");
const root = @import("root");

const Allocator = std.mem.Allocator;

pub const Oom = Allocator.Error;
pub const EntityError = Oom || error{MaxEntity};
pub const EventError = Oom || error{MaxEvent};
pub const Entity = u16;
pub const Version = u16;
pub const TypeId = u64;
pub const Handle = struct { entity: u16, version: Version };
pub const Kind = enum(u8) { component, event, resource };
pub const invalid = std.math.maxInt(u16);
fn hasEntity(slice: []const u16, entity: u16) bool {
    return entity < slice.len and slice[entity] != invalid;
}

const Entities = struct {
    versions: std.ArrayList(Version) = .empty,
    deleted: std.ArrayList(u16) = .empty,

    fn deinit(self: *Entities, gpa: Allocator) void {
        self.versions.deinit(gpa);
        self.deleted.deinit(gpa);
    }

    fn create(self: *Entities, gpa: Allocator) EntityError!u16 {
        if (self.deleted.pop()) |entity| {
            self.versions.items[entity] +%= 1;
            return entity;
        }

        if (self.versions.items.len == invalid) return error.MaxEntity;
        const len = self.versions.items.len + 1;
        if (len > self.versions.capacity) {
            const cap = @min(std.ArrayList(Version).growCapacity(len), invalid);
            try self.deleted.ensureTotalCapacityPrecise(gpa, cap);
            try self.versions.ensureTotalCapacityPrecise(gpa, cap);
        }

        self.versions.appendAssumeCapacity(0);
        return @intCast(self.versions.items.len - 1);
    }

    fn destroy(self: *Entities, entity: u16) void {
        self.versions.items[entity] +%= 1;
        self.deleted.appendAssumeCapacity(entity);
    }

    pub fn isAlive(self: *const Entities, id: Handle) bool {
        return id.entity < self.versions.items.len and
            id.version % 2 == 0 and
            self.versions.items[id.entity] == id.version;
    }

    pub fn to(self: *const Entities, entity: Entity) Handle {
        std.debug.assert(entity < self.versions.items.len);
        const version = self.versions.items[entity];
        std.debug.assert(version % 2 == 0);
        return .{ .entity = entity, .version = version };
    }

    pub fn get(self: *const Entities, handle: ?Handle) ?u16 {
        const id = handle orelse return null;
        return if (self.isAlive(id)) id.entity else null;
    }

    pub fn count(self: *const Entities) usize {
        return self.versions.items.len - self.deleted.items.len;
    }

    pub fn iterator(self: *const Entities) Iterator {
        return .{ .versions = self.versions.items };
    }

    pub const Iterator = struct {
        versions: []const Version,
        index: usize = 0,
        pub fn next(self: *Iterator) ?Entity {
            while (self.index < self.versions.len) {
                defer self.index += 1;
                const alive = self.versions[self.index] % 2 == 0;
                if (alive) return @intCast(self.index);
            }
            return null;
        }
    };
};

const Store = struct {
    kind: Kind,
    sparse: std.ArrayList(u16) = .empty,
    dense: [*]u16 = @ptrFromInt(@alignOf(u16)),
    values: [*]u8 = @ptrFromInt(1),
    len: u16 = 0,
    denseCap: u32 = 0,
    valueCap: u32 = 0,
    current: u16 = invalid,
    alignment: std.mem.Alignment = .@"1",
    valueSize: u16 = 0,

    fn init(T: type, kind: Kind) Store {
        if (T == type) @compileError("use T{} instead of T");
        return .{
            .kind = kind,
            .values = @ptrFromInt(@alignOf(T)),
            .alignment = .of(T),
            .valueSize = @sizeOf(T),
        };
    }

    fn deinit(self: *Store, gpa: Allocator) void {
        self.sparse.deinit(gpa);
        if (self.denseCap != 0) gpa.free(self.dense[0..self.denseCap]);
        if (self.valueCap == 0) return;

        const size = @as(usize, self.valueCap) * self.valueSize;
        gpa.rawFree(self.values[0..size], self.alignment, @returnAddress());
    }

    fn items(self: *const Store, T: type) [*]T {
        return @ptrCast(@alignCast(self.values));
    }

    fn add(self: *Store, gpa: Allocator, entity: u16, v: anytype) Oom!void {
        const T = @TypeOf(v);
        if (hasEntity(self.sparse.items, entity)) {
            self.items(T)[self.sparse.items[entity]] = v;
            return;
        }

        self.sparse.pointer_stability.assertUnlocked();
        if (entity >= self.sparse.items.len) try self.growSparse(gpa, entity + 1);
        if (self.len >= self.denseCap) try self.growDense(gpa);
        try self.ensureValueCapacity(gpa, T);

        self.dense[self.len] = entity;
        self.items(T)[self.len] = v;
        self.sparse.items[entity] = self.len;
        self.len += 1;
    }

    fn appendValue(self: *Store, gpa: Allocator, v: anytype) Oom!void {
        const T = @TypeOf(v);
        self.sparse.pointer_stability.assertUnlocked();
        try self.ensureValueCapacity(gpa, T);
        self.items(T)[self.len] = v;
        self.len += 1;
    }

    fn growSparse(self: *Store, gpa: Allocator, count: usize) Oom!void {
        const len = self.sparse.items.len;
        if (count > self.sparse.capacity) {
            const cap = @min(std.ArrayList(u16).growCapacity(count), invalid);
            try self.sparse.ensureTotalCapacityPrecise(gpa, cap);
        }
        self.sparse.appendNTimesAssumeCapacity(invalid, count - len);
    }

    fn ensureValueCapacity(self: *Store, gpa: Allocator, T: type) Oom!void {
        if (@sizeOf(T) == 0 or self.len < self.valueCap) return;
        const grow = std.ArrayList(T).growCapacity(self.valueCap + 1);
        const cap = if (self.kind == .resource) 1 else @min(grow, invalid);
        const values = try gpa.realloc(self.items(T)[0..self.valueCap], cap);
        self.values = @ptrCast(values.ptr);
        self.valueCap = @intCast(values.len);
    }

    fn growDense(self: *Store, gpa: Allocator) Oom!void {
        const old = self.dense[0..self.denseCap];
        const grow = std.ArrayList(u16).growCapacity(self.denseCap + 1);
        const dense = try gpa.realloc(old, @min(grow, invalid));
        self.dense = dense.ptr;
        self.denseCap = @intCast(dense.len);
    }

    fn remove(self: *Store, entity: u16, comptime size: ?usize) void {
        const sparse = self.sparse.items;
        if (!hasEntity(sparse, entity)) return;
        self.sparse.pointer_stability.assertUnlocked();

        const index = sparse[entity];
        sparse[entity] = invalid;

        self.len -= 1;
        if (self.len == index) return;

        const moved = self.dense[self.len];
        sparse[moved] = index;
        self.dense[index] = moved;

        const sz: usize = size orelse self.valueSize;
        if (sz == 0) return;
        const src = self.values[sz * self.len ..];
        @memcpy(self.values[sz * index ..][0..sz], src[0..sz]);
    }

    fn sort(self: *Store, T: type, c: anytype, less: fn (@TypeOf(c), T, T) bool) void {
        self.sparse.pointer_stability.assertUnlocked();
        if (self.len <= 1 or self.valueSize == 0) return;

        const values = self.items(T)[0..self.len];
        for (1..values.len) |i| if (less(c, values[i], values[i - 1]))
            self.insert(T, c, less, i);
    }

    noinline fn insert(s: *Store, T: type, c: anytype, less: anytype, i: usize) void {
        const sparse, const dense = .{ s.sparse.items, s.dense[0..s.len] };
        const values = s.items(T)[0..s.len];
        const value, const entity = .{ values[i], dense[i] };
        var j = i - 1;
        while (j > 0 and less(c, value, values[j - 1])) j -= 1;
        var k = i;
        while (k > j) : (k -= 1) {
            values[k], dense[k] = .{ values[k - 1], dense[k - 1] };
            sparse[dense[k]] = @intCast(k);
        }
        values[j], dense[j] = .{ value, entity };
        sparse[entity] = @intCast(j);
    }

    fn clear(self: *Store) void {
        self.sparse.clearRetainingCapacity();
        self.len = 0;
    }
};

pub const Options = struct { debug_id: ?TypeId = null };
const hasDecl = @hasDecl(root, "migu_options");
pub const options: Options = if (hasDecl) root.migu_options else .{};

pub fn StringId(comptime tag: anytype) type {
    return enum(u64) {
        _,
        const stringTag = tag;

        pub fn string(self: @This(), world: *const World) [:0]const u8 {
            const offset: u32 = @truncate(@backingInt(self));
            const len: u32 = @intCast(@backingInt(self) >> 32);
            return world.stringBytes.items[offset..][0..len :0];
        }
    };
}

const StringContext = std.hash_map.StringIndexContext;
const percentage = std.hash_map.default_max_load_percentage;
const StringIndex = std.HashMapUnmanaged(u32, void, StringContext, percentage);

const saveVersion: u32 = 1;

pub fn save(world: *const World, writer: *std.Io.Writer) !void {
    try writer.writeInt(u32, saveVersion, .little);
    const bytes = world.stringBytes.items;
    try writer.writeInt(u32, @intCast(bytes.len), .little);
    try writer.writeAll(bytes);

    const entities = &world.entities;
    try writer.writeInt(u16, @intCast(entities.versions.items.len), .little);
    try writer.writeAll(std.mem.sliceAsBytes(entities.versions.items));
    try writer.writeInt(u16, @intCast(entities.deleted.items.len), .little);
    try writer.writeAll(std.mem.sliceAsBytes(entities.deleted.items));

    try writer.writeInt(u32, world.map.count(), .little);
    var iterator = world.map.iterator();
    while (iterator.next()) |entry| {
        const store = entry.value_ptr;
        try writer.writeInt(TypeId, entry.key_ptr.*, .little);
        try writer.writeInt(u8, @backingInt(store.kind), .little);
        try writer.writeInt(u16, store.len, .little);
        try writer.writeInt(u16, store.current, .little);
        try writer.writeInt(u16, store.valueSize, .little);
        try writer.writeInt(u8, @backingInt(store.alignment), .little);
        const count = if (store.kind == .component) store.len else 0;
        try writer.writeAll(std.mem.sliceAsBytes(store.dense[0..count]));
        const size = @as(u32, store.len) * store.valueSize;
        try writer.writeAll(store.values[0..size]);
    }
}

pub fn load(gpa: Allocator, reader: *std.Io.Reader) !World {
    const version = try reader.takeInt(u32, .little);
    if (version != saveVersion) return error.UnsupportedVersion;

    var world = World.init(gpa);
    errdefer world.deinit();

    const byteCount = try reader.takeInt(u32, .little);
    const bytes = try world.stringBytes.addManyAsSlice(gpa, byteCount);
    try reader.readSliceAll(bytes);
    const context = StringContext{ .bytes = &world.stringBytes };
    var offset: u32 = 0;
    for (bytes, 0..) |byte, i| {
        if (byte != 0) continue;
        try world.stringIndex.putNoClobberContext(gpa, offset, {}, context);
        offset = @intCast(i + 1);
    }
    if (offset != byteCount) return error.InvalidData;

    const entities = &world.entities;
    const entityCount = try reader.takeInt(u16, .little);
    entities.versions = try .initCapacity(gpa, entityCount);
    const versions = entities.versions.addManyAsSliceAssumeCapacity(entityCount);
    try reader.readSliceAll(std.mem.sliceAsBytes(versions));

    const deletedCount = try reader.takeInt(u16, .little);
    entities.deleted = try .initCapacity(gpa, entityCount);
    const deleted = entities.deleted.addManyAsSliceAssumeCapacity(deletedCount);
    try reader.readSliceAll(std.mem.sliceAsBytes(deleted));

    const storeCount = try reader.takeInt(u32, .little);
    try world.map.ensureTotalCapacity(gpa, storeCount);
    for (0..storeCount) |_| {
        const id = try reader.takeInt(TypeId, .little);
        const kind = try reader.takeEnum(Kind, .little);
        const store = world.map.getOrPutAssumeCapacity(id).value_ptr;
        store.* = .{ .kind = kind };
        store.len = try reader.takeInt(u16, .little);
        store.current = try reader.takeInt(u16, .little);
        store.valueSize = try reader.takeInt(u16, .little);
        const alignment = try reader.takeInt(u8, .little);
        store.alignment = @fromBackingInt(@intCast(alignment));
        store.values = @ptrFromInt(store.alignment.toByteUnits());

        if (kind == .component and store.len != 0) {
            const dense = try gpa.alloc(u16, store.len);
            store.dense, store.denseCap = .{ dense.ptr, store.len };
            try reader.readSliceAll(std.mem.sliceAsBytes(dense));
            const count = @as(usize, std.mem.max(u16, dense)) + 1;
            try store.growSparse(gpa, count);
            for (dense, 0..) |e, i| store.sparse.items[e] = @intCast(i);
        }

        const size = @as(u32, store.len) * store.valueSize;
        if (size == 0) continue;
        store.values = gpa.rawAlloc(size, store.alignment, //
            @returnAddress()) orelse return error.OutOfMemory;
        store.valueCap = store.len;
        try reader.readSliceAll(store.values[0..size]);
    }
    return world;
}

pub const Stats = struct { alive: usize, total: usize, stores: usize };
pub const World = struct {
    allocator: Allocator,
    entities: Entities = .{},
    map: std.AutoHashMapUnmanaged(TypeId, Store) = .empty,
    stringBytes: std.ArrayList(u8) = .empty,
    stringIndex: StringIndex = .empty,

    pub fn tryStringId(self: *World, T: type, text: []const u8) Oom!T {
        comptime _ = T.stringTag;
        const gpa = self.allocator;
        const bytes, const index = .{ &self.stringBytes, &self.stringIndex };
        const adapter = std.hash_map.StringIndexAdapter{ .bytes = bytes };
        const ctx = StringContext{ .bytes = bytes };
        const entry = try index.getOrPutContextAdapted(gpa, text, adapter, ctx);
        if (!entry.found_existing) {
            errdefer index.removeByPtr(entry.key_ptr);
            const pos = bytes.items.len;
            const remaining = std.math.maxInt(u32) - pos;
            if (text.len >= remaining) return error.OutOfMemory;

            const start = @intFromPtr(bytes.items.ptr);
            const offset = @intFromPtr(text.ptr) -% start;
            const inside = offset < pos;
            try bytes.ensureUnusedCapacity(gpa, text.len + 1);
            const source = if (inside) bytes.items[offset..] else text;
            entry.key_ptr.* = @intCast(pos);
            bytes.appendSliceAssumeCapacity(source[0..text.len]);
            bytes.appendAssumeCapacity(0);
        }
        return @fromBackingInt((@as(u64, text.len) << 32) | entry.key_ptr.*);
    }

    pub fn stringId(self: *World, T: type, text: []const u8) T {
        return self.tryStringId(T, text) catch @panic("oom");
    }

    pub fn stats(self: *const World) Stats {
        return .{
            .alive = self.entities.count(),
            .total = self.entities.versions.items.len,
            .stores = self.map.count(),
        };
    }

    pub fn init(allocator: std.mem.Allocator) World {
        comptime std.debug.assert(@sizeOf(Store) <= 64);
        return .{ .allocator = allocator };
    }

    pub fn lockPointers(self: *World, T: type, comptime kind: Kind) bool {
        if (!std.debug.runtime_safety) return false;
        const map = self.store(T, kind) orelse return false;
        map.sparse.lockPointers();
        return true;
    }

    pub fn unlockPointers(self: *World, T: type, comptime kind: Kind) void {
        if (!std.debug.runtime_safety) return;
        if (self.store(T, kind)) |map| map.sparse.unlockPointers();
    }

    pub fn deinit(self: *World) void {
        self.stringIndex.deinit(self.allocator);
        self.stringBytes.deinit(self.allocator);
        self.entities.deinit(self.allocator);
        var iterator = self.map.valueIterator();
        while (iterator.next()) |map| map.deinit(self.allocator);
        self.map.deinit(self.allocator);
    }

    pub fn reset(self: *World) void {
        self.resetInternal(false);
        self.clearStrings();
    }

    pub fn clearStrings(self: *World) void {
        self.stringIndex.clearRetainingCapacity();
        self.stringBytes.clearRetainingCapacity();
    }

    pub fn resetKeepResources(self: *World) void {
        self.resetInternal(true);
    }

    fn resetInternal(self: *World, comptime keepResources: bool) void {
        var iterator = self.map.valueIterator();
        while (iterator.next()) |map| {
            if (keepResources and map.kind == .resource) continue;
            map.clear();
            map.current = invalid;
        }
        self.entities.versions.clearRetainingCapacity();
        self.entities.deleted.clearRetainingCapacity();
    }

    pub fn tryCreateEntity(self: *World) EntityError!u16 {
        return self.entities.create(self.allocator);
    }

    pub fn trySetCurrent(self: *World, entity: u16, T: type) Oom!void {
        _ = self.entities.to(entity);
        (try self.tryAssure(T, .component)).current = entity;
    }

    pub fn tryAddEvent(self: *World, value: anytype) EventError!void {
        var map = try self.tryAssure(@TypeOf(value), .event);
        if (map.len == invalid) return error.MaxEvent;
        try map.appendValue(self.allocator, value);
    }

    pub fn tryAddResource(self: *World, value: anytype) Oom!void {
        var map = try self.tryAssure(@TypeOf(value), .resource);
        if (map.len == 0) return try map.appendValue(self.allocator, value);
        map.items(@TypeOf(value))[0] = value;
    }

    pub fn tryAdd(self: *World, entity: u16, value: anytype) Oom!void {
        _ = self.entities.to(entity);
        var map = try self.tryAssure(@TypeOf(value), .component);
        try map.add(self.allocator, entity, value);
    }

    pub fn tryGetOrAdd(self: *World, entity: u16, v: anytype) Oom!*@TypeOf(v) {
        _ = self.entities.to(entity);
        const map = try self.tryAssure(@TypeOf(v), .component);
        if (!hasEntity(map.sparse.items, entity)) {
            try map.add(self.allocator, entity, v);
        }
        return &map.items(@TypeOf(v))[map.sparse.items[entity]];
    }

    fn tryAssure(self: *World, T: type, comptime k: Kind) Oom!*Store {
        const result = try self.map.getOrPut(self.allocator, typeId(T, k));
        if (!result.found_existing) result.value_ptr.* = .init(T, k);
        return result.value_ptr;
    }

    pub fn createEntity(self: *World) u16 {
        return self.tryCreateEntity() catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
            error.MaxEntity => @panic("ecs max entity"),
        };
    }

    pub fn destroyEntity(self: *World, entity: u16) void {
        _ = self.entities.to(entity);

        var iterator = self.map.valueIterator();
        while (iterator.next()) |map| {
            if (map.kind != .component) continue;
            map.remove(entity, null);
            if (map.current == entity) map.current = invalid;
        }
        self.entities.destroy(entity);
    }

    pub fn destroyEntities(self: *World, T: type) void {
        const target = self.store(T, .component) orelse return;
        if (target.len == 0) return;

        const sparse = target.sparse.items;
        const entities = target.dense[0..target.len];
        var stores = self.map.valueIterator();
        while (stores.next()) |map| {
            if (map.kind != .component) continue;
            if (hasEntity(sparse, map.current)) map.current = invalid;
            if (map == target) continue;

            if (map.len < entities.len) {
                var it = std.mem.reverseIterator(map.dense[0..map.len]);
                while (it.next()) |entity| {
                    if (hasEntity(sparse, entity)) map.remove(entity, null);
                }
            } else {
                var it = std.mem.reverseIterator(entities);
                while (it.next()) |entity| map.remove(entity, null);
            }
        }

        var it = std.mem.reverseIterator(entities);
        while (it.next()) |entity| self.entities.destroy(entity);
        target.clear();
    }

    pub fn setCurrent(self: *World, entity: u16, T: type) void {
        self.trySetCurrent(entity, T) catch @panic("oom");
    }

    pub fn createCurrentEntity(self: *World, T: type) u16 {
        const entity = self.createEntity();
        self.setCurrent(entity, T);
        return entity;
    }

    pub fn current(self: *const World, T: type) ?u16 {
        const map = self.storeConst(T, .component) orelse return null;
        return if (map.current == invalid) null else map.current;
    }

    pub fn takeCurrent(self: *World, T: type) ?u16 {
        const map = self.store(T, .component) orelse return null;
        const entity = map.current;
        map.current = invalid;
        return if (entity == invalid) null else entity;
    }

    pub fn clearCurrent(self: *World, T: type) void {
        if (self.store(T, .component)) |map| map.current = invalid;
    }

    pub fn addEvent(self: *World, value: anytype) void {
        self.tryAddEvent(value) catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
            error.MaxEvent => @panic("ecs max event"),
        };
    }

    pub fn getEvent(self: *const World, T: type) []T {
        const map = self.storeConst(T, .event) orelse return &.{};
        return map.items(T)[0..map.len];
    }

    pub fn takeEvent(self: *World, T: type) ?T {
        const map = self.store(T, .event) orelse return null;
        if (map.len == 0) return null;
        std.debug.assert(map.len == 1);

        const value = map.items(T)[0];
        map.clear();
        return value;
    }

    pub fn clearEvent(self: *World, T: type) void {
        if (self.store(T, .event)) |map| map.clear();
    }

    pub fn removeEvent(self: *World, T: type) void {
        var removed = self.map.fetchRemove(typeId(T, .event));
        if (removed) |*r| r.value.deinit(self.allocator);
    }

    pub fn addResource(self: *World, value: anytype) void {
        self.tryAddResource(value) catch @panic("oom");
    }

    pub fn getResource(self: *const World, T: type) accessType(T, true) {
        const ptr = self.findResourcePtr(accessType(T, false));
        return if (@typeInfo(T) == .optional) ptr else ptr.?;
    }

    fn findResourcePtr(self: *const World, T: type) ?*T {
        const map = self.storeConst(T, .resource) orelse return null;
        return if (map.len == 0) null else &map.items(T)[0];
    }

    pub fn removeResource(self: *World, T: type) void {
        var removed = self.map.fetchRemove(typeId(T, .resource));
        if (removed) |*r| r.value.deinit(self.allocator);
    }

    fn storeConst(self: *const World, T: type, comptime k: Kind) ?*const Store {
        return self.map.getPtr(typeId(T, k));
    }

    fn store(self: *World, T: type, comptime kind: Kind) ?*Store {
        return self.map.getPtr(typeId(T, kind));
    }

    fn resolveEntity(self: *const World, target: anytype) ?Entity {
        if (@TypeOf(target) == type) return self.current(target);
        return @as(Entity, target);
    }

    pub fn has(self: *const World, target: anytype, T: type) bool {
        const entity = self.resolveEntity(target) orelse return false;
        const map = self.storeConst(T, .component) orelse return false;
        return hasEntity(map.sparse.items, entity);
    }

    pub fn get(self: *const World, target: anytype, T: type) T {
        if (@typeInfo(T) != .optional) return self.getPtr(target, T).*;
        return if (self.getPtr(target, T)) |ptr| ptr.* else null;
    }

    pub fn take(self: *World, target: anytype, T: type) ?T {
        const entity = self.resolveEntity(target) orelse return null;
        const map = self.store(T, .component) orelse return null;
        if (!hasEntity(map.sparse.items, entity)) return null;
        const value = map.items(T)[map.sparse.items[entity]];
        map.remove(entity, @sizeOf(T));
        return value;
    }

    pub fn getPtr(self: *const World, target: anytype, T: type) accessType(T, true) {
        const ptr = self.findPtr(target, accessType(T, false));
        return if (@typeInfo(T) == .optional) ptr else ptr.?;
    }

    fn findPtr(self: *const World, target: anytype, T: type) ?*T {
        const entity = self.resolveEntity(target) orelse return null;
        const map = self.storeConst(T, .component) orelse return null;
        if (!hasEntity(map.sparse.items, entity)) return null;
        return &map.items(T)[map.sparse.items[entity]];
    }

    pub fn add(self: *World, entity: u16, value: anytype) void {
        self.tryAdd(entity, value) catch @panic("oom");
    }

    pub fn getOrAdd(self: *World, entity: u16, v: anytype) *@TypeOf(v) {
        return self.tryGetOrAdd(entity, v) catch @panic("oom");
    }

    pub fn addMany(self: *World, entity: u16, bundle: anytype) void {
        inline for (bundle) |value| self.add(entity, value);
    }

    pub fn spawn(self: *World, bundle: anytype) u16 {
        const entity = self.createEntity();
        self.addMany(entity, bundle);
        return entity;
    }

    pub fn count(self: *const World, T: type) usize {
        const map = self.storeConst(T, .component) orelse return 0;
        return map.len;
    }

    pub fn slice(self: *const World, T: type) struct { []const Entity, []T } {
        const map = self.storeConst(T, .component) orelse return .{ &.{}, &.{} };
        return .{ map.dense[0..map.len], map.items(T)[0..map.len] };
    }

    pub fn sort(s: *World, T: type, c: anytype, f: fn (@TypeOf(c), T, T) bool) void {
        if (s.store(T, .component)) |map| map.sort(T, c, f);
    }

    pub fn remove(self: *World, entity: u16, T: type) void {
        if (self.store(T, .component)) |map| map.remove(entity, @sizeOf(T));
    }

    pub fn removeMany(self: *World, entity: u16, Types: anytype) void {
        inline for (Types) |T| self.remove(entity, T);
    }

    pub fn removeAll(self: *World, entity: u16) void {
        var iterator = self.map.valueIterator();
        while (iterator.next()) |map| {
            if (map.kind != .component) continue;
            map.remove(entity, null);
        }
    }

    pub fn removeExcept(self: *World, entity: u16, Types: anytype) void {
        var iterator = self.map.iterator();
        blk: while (iterator.next()) |entry| {
            if (entry.value_ptr.kind != .component) continue;
            inline for (Types) |T| {
                if (entry.key_ptr.* == typeId(T, .component)) continue :blk;
            }
            entry.value_ptr.remove(entity, null);
        }
    }

    pub fn clear(self: *World, T: type) void {
        if (self.store(T, .component)) |map| map.clear();
    }

    pub fn query(self: *const World, All: anytype) Query(All, .{}) {
        return self.queryNot(All, .{});
    }

    pub fn queryNot(self: *const World, All: anytype, None: anytype) Query(All, None) {
        return self.buildQuery(All, None, false);
    }

    // zig fmt: off
    pub fn queryBy(self: *const World, By: type, All: anytype, None: anytype)
        Query(.{By} ++ All, None) {
    // zig fmt: on
        if (@typeInfo(By) == .optional)
            @compileError(@typeName(By) ++ " must not be optional");
        return self.buildQuery(.{By} ++ All, None, true);
    }

    // zig fmt: off
    fn buildQuery(self: *const World, All: anytype, None: anytype,
        comptime byFirst: bool) Query(All, None) {
    // zig fmt: on
        var rs: Query(All, None) = .{};
        var minCount: usize = std.math.maxInt(usize);
        inline for (All, 0.., &rs.sparse, &rs.values) |T, i, *s, *v| {
            const required = @typeInfo(T) != .optional;
            if (self.storeConst(accessType(T, false), .component)) |map| {
                if (required and map.len == 0) return .{};
                s.*, v.* = .{ map.sparse.items, map.values };
                const pick = if (byFirst) i == 0 else map.len < minCount;
                if (required and pick) {
                    minCount = map.len;
                    rs.first = i;
                    rs.dense = map.dense[0..map.len];
                }
            } else if (required) return .{};
        }
        inline for (None, &rs.none) |T, *none| {
            if (self.storeConst(T, .component)) |s| none.* = s.sparse.items;
        }
        return rs;
    }
};

fn accessType(T: type, comptime pointer: bool) type {
    return switch (@typeInfo(T)) {
        .optional => |o| if (pointer) ?*o.child else o.child,
        else => if (pointer) *T else T,
    };
}

fn Pointers(Components: anytype) type {
    var types: [Components.len]type = undefined;
    for (Components, 0..) |T, i| types[i] = accessType(T, true);
    return @Tuple(&types);
}

pub fn Query(All: anytype, None: anytype) type {
    const oneRequired = blk: {
        var required: usize = 0;
        for (All) |T| required += @intFromBool(@typeInfo(T) != .optional);
        if (required == 0) @compileError("query needs one required component");
        break :blk required == 1;
    };
    for (None) |T| if (@typeInfo(T) == .optional)
        @compileError(@typeName(T) ++ " must not be optional");

    return struct {
        dense: []const Entity = &.{},
        sparse: [All.len][]const u16 = @splat(&.{}),
        values: [All.len][*]u8 = undefined,
        none: [None.len][]const u16 = @splat(&.{}),
        first: usize = 0,
        index: u16 = 0,
        reversed: bool = false,

        pub fn reverse(self: @This()) @This() {
            var query = self;
            query.index = @intCast(query.dense.len -| 1);
            query.reversed = true;
            return query;
        }

        pub fn next(self: *@This()) ?Row {
            blk: while (self.index < self.dense.len) {
                const index = self.index;
                const entity = self.dense[index];
                std.debug.assert(self.sparse[self.first][entity] == index);
                if (self.reversed) self.index -%= 1 else self.index += 1;
                for (self.none) |sparse| {
                    if (hasEntity(sparse, entity)) continue :blk;
                }
                var row: Row = .{ .entity = entity, .ptrs = undefined };
                inline for (All, 0..) |T, i| {
                    const sparse = self.sparse[i];
                    const required = @typeInfo(T) != .optional;
                    const direct = required and (oneRequired or i == self.first);
                    if (direct or hasEntity(sparse, entity)) {
                        const items: [*]accessType(T, false) =
                            @ptrCast(@alignCast(self.values[i]));
                        row.ptrs[i] = &items[if (direct) index else sparse[entity]];
                    } else if (!required) {
                        row.ptrs[i] = null;
                    } else continue :blk;
                }
                return row;
            } else return null;
        }

        pub fn add(_: *@This(), world: *World, e: u16, v: anytype) void {
            addChecked(world, e, v);
        }

        fn addChecked(world: *World, entity: u16, value: anytype) void {
            const T = @TypeOf(value);
            const inQuery = inline for (All ++ None) |C| {
                if (accessType(C, false) == T) break true;
            } else false;
            if (inQuery) std.debug.assert(world.has(entity, T));
            world.add(entity, value);
        }

        pub const Row = struct {
            entity: Entity,
            ptrs: Pointers(All),

            pub fn add(self: @This(), world: *World, v: anytype) void {
                addChecked(world, self.entity, v);
            }

            pub fn get(self: @This(), T: type) T {
                if (@typeInfo(T) != .optional) return self.getPtr(T).*;
                return if (self.getPtr(T)) |value| value.* else null;
            }

            pub fn gets(self: @This(), Types: anytype) @Tuple(&Types) {
                var result: @Tuple(&Types) = undefined;
                inline for (Types, 0..) |T, i| result[i] = self.get(T);
                return result;
            }

            pub fn getPtr(self: @This(), T: type) accessType(T, true) {
                const i = blk: inline for (All, 0..) |Comp, i| {
                    if (Comp == T) break :blk i;
                } else @compileError(@typeName(T) ++ " is not in query type");
                return self.ptrs[i];
            }

            pub fn getPtrs(self: @This(), Types: anytype) Pointers(Types) {
                var result: Pointers(Types) = undefined;
                inline for (Types, 0..) |T, i| result[i] = self.getPtr(T);
                return result;
            }
        };
    };
}

pub fn typeId(T: type, comptime kind: Kind) TypeId {
    const hash = std.hash.Fnv1a_64.hash;
    const base: TypeId = comptime blk: {
        switch (@typeInfo(T)) {
            .optional => @compileError("type must not be optional"),
            .@"struct", .@"union", .@"enum", .@"opaque" => {
                if (@hasDecl(T, "cid")) break :blk T.cid;
            },
            else => {},
        }
        break :blk hash(@typeName(T));
    };
    const value = comptime switch (kind) {
        .component => base,
        .event => hash(std.fmt.comptimePrint("e{d}", .{base})),
        .resource => hash(std.fmt.comptimePrint("r{d}", .{base})),
    };
    const builtin = @import("builtin");
    if (builtin.mode != .debug) return value;
    _ = struct {
        const marker: u8 = 0;
        comptime {
            const print = std.fmt.comptimePrint;
            if (options.debug_id == value) {
                @compileLog(print("MiGu {s} ID {d}: {s}", .{
                    @tagName(kind), value, @typeName(T),
                }));
            }
            @export(&marker, .{
                .name = print("migu_id_{d}", .{value}),
                .visibility = .hidden,
            });
        }
    };
    return value;
}
