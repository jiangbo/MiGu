# MiGu

[中文说明](README.zh-CN.md)

MiGu is a tiny ECS for Zig.

> [!WARNING]
> Under development. API stability is not guaranteed.

Requires Zig 0.17.1. Run tests with `zig build test` or
`zig build test -Doptimize=safe`.

It is designed for small single-threaded games and tools. Entity ids are
`u16`, so the maximum entity count is limited.

## Install

Fetch MiGu in your project:

```sh
zig fetch --save=migu git+https://github.com/jiangbo/MiGu.git
```

Then import the module in `build.zig`:

```zig
const migu = b.dependency("migu", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("ecs", migu.module("ecs"));
```

Then import it in code:

```zig
const ecs = @import("ecs");
```

## Basic Example

```zig
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 0, y: f32 = 0 };

fn move(world: *ecs.World, delta: f32) void {
    var query = world.query(.{ Position, Velocity });
    while (query.next()) |row| {
        const velocity = row.get(Velocity);
        const position = row.getPtr(Position);

        position.x += velocity.x * delta;
        position.y += velocity.y * delta;
    }
}

pub fn main(init: std.process.Init) void {
    var world = ecs.World.init(init.gpa);
    defer world.deinit();

    const entity = world.spawn(.{
        Position{ .x = 10, .y = 20 },
        Velocity{ .x = 5, .y = -2 },
    });

    move(&world, 2);

    const position = world.get(entity, Position);
    std.debug.print("position: ({d}, {d})\n", .{ position.x, position.y });
}
```

## Component

```zig
const Position = struct { x: f32, y: f32 };
const Player = struct {};
```

`spawn` creates an entity, adds the supplied components, and returns its ID.

```zig
const entity = world.spawn(.{ Position{ .x = 1, .y = 2 }, Player{} });
```

Use `add` or `addMany` to add components to an existing entity.

```zig
world.add(entity, Position{ .x = 1, .y = 2 });
world.add(entity, Player{});
world.addMany(entity, .{ Position{ .x = 1, .y = 2 }, Player{} });
```

Pass `T` to read a required component and `?T` if it can be absent.
When you pass a type as the target, the required form also needs a current
entity. The optional form returns `null` if the target or component is missing.

```zig
const position = world.get(entity, Position);
const position_ptr = world.getPtr(entity, Position);
const velocity = world.get(entity, ?Velocity);
const velocity_ptr = world.getPtr(entity, ?Velocity);
```

Like `HashMap.getPtr`, MiGu uses shallow const: `*const World` can still return
mutable pointers or slices to components, resources, and events.
`Query` follows the same rule.

`take` removes a component and returns its value, or `null` if it was absent.

```zig
if (world.take(entity, Position)) |last| {
    std.debug.print("({d}, {d})\n", .{ last.x, last.y });
}
```

Use `remove` or `removeMany` when you do not need the removed values.

```zig
world.remove(entity, Player);
world.removeMany(entity, .{ Position, Player });
```

## Component ID

IDs are assigned automatically. To use a fixed ID, declare `cid` in the type:

```zig
const Position = struct {
    pub const cid: ecs.TypeId = 1001;

    x: f32,
    y: f32,
};
```

Use a unique `cid` for each type and keep it when renaming or moving the type.

## Query

Use `query` for entities that have all required components.

```zig
var query = world.query(.{ Position, Velocity });
while (query.next()) |row| {
    const position = row.getPtr(Position);
    const velocity = row.get(Velocity);
    _ = .{ position, velocity };
}
```

Use `?T` to read optional components. A query needs at least one required component.

```zig
var query = world.query(.{ Position, ?Velocity });
while (query.next()) |row| {
    if (row.get(?Velocity)) |velocity| {
        row.getPtr(Position).x += velocity.x;
    }
}
```

Use `queryNot` to exclude components.

```zig
var query = world.queryNot(.{ Position, Sprite }, .{Hidden});
```

Use `queryBy` when iteration order must follow a specific component store.

```zig
world.sort(Render, {}, lessThanRender);

var query = world.queryBy(Render, .{ Position, Sprite }, .{Hidden});
```

Use `reverse` for destructive passes. Only destroy or remove from the current entity.

```zig
var query = world.query(.{ Dead }).reverse();
while (query.next()) |row| {
    world.destroyEntity(row.entity);
}
```

Use `row.add(world, value)` for the current entity or
`query.add(world, entity, value)` for any entity. During iteration, both
allow adding components outside the query and overwriting existing components.

```zig
fn markIdle(world: *ecs.World) void {
    var query = world.query(.{ Position, Velocity });
    while (query.next()) |row| {
        if (row.get(Velocity).x == 0) {
            row.add(world, Idle{});
        }
    }
}
```

To add a component used by the query, queue an event and apply it after the loop.

```zig
fn markIdleAfterQuery(world: *ecs.World) void {
    const AddIdle = struct { entity: ecs.Entity };

    var query = world.queryNot(.{ Position, Velocity }, .{Idle});
    while (query.next()) |row| {
        if (row.get(Velocity).x != 0) continue;
        world.addEvent(AddIdle{ .entity = row.entity });
    }
    for (world.getEvent(AddIdle)) |event| world.add(event.entity, Idle{});
    world.clearEvent(AddIdle);
}
```

## Current

Each type can have one current entity. Use `world.setCurrent(entity, Player)`
to switch players and `world.current(Player)` to look up the current player.
Passing `Player` to `get`, `getPtr`, `has` or `take` selects that entity.

```zig
const Player = struct {};
const Position = struct { x: f32 = 0, y: f32 = 0 };
const Camera = struct { x: f32 = 0, y: f32 = 0 };

fn followPlayer(world: *ecs.World, camera: *Camera) void {
    const position = world.get(Player, ?Position) orelse return;

    camera.x = position.x;
    camera.y = position.y;
}

fn createPlayer(world: *ecs.World) void {
    const player = world.createCurrentEntity(Player);
    world.add(player, Position{ .x = 10, .y = 20 });
}
```

The entity does not need a `Player` component. Removing components preserves
the selection. Destroying the entity clears it. Use `world.clearCurrent(Player)`
to clear the selection or `world.takeCurrent(Player)` to also return the entity.

## Handle

Use `Entity` directly by default. Use `Handle` only when an entity may be
destroyed and its id may be reused later.

```zig
const enemy = world.createEntity();
const handle = world.entities.to(enemy);

world.destroyEntity(enemy);

if (world.entities.get(handle)) |alive| {
    world.add(alive, Target{});
}
```

## Resource

A resource is one value owned by a `World`, with no entity. Resources and
components of the same type are stored separately. Adding a resource again
replaces its value.

`getResource(T)` requires the resource to exist and returns `*T`.
Use `getResource(?T)` for a `?*T` that is `null` if the resource is absent.

```zig
const Clock = struct { hour: u8 = 6 };
const Inventory = struct { gold: u32 = 0 };

var world = ecs.World.init(allocator);
defer world.deinit();

world.addResource(Clock{});
world.addResource(Inventory{});

const clock = world.getResource(Clock);
clock.hour += 1;
world.removeResource(Inventory);
std.debug.assert(world.getResource(?Inventory) == null);
```

When resetting a world, `resetKeepResources` keeps all resources.
Components, events, and entities are cleared.

```zig
world.resetKeepResources();
```

## Event

Events are typed queues. They are not cleared automatically.

```zig
const SoundPlay = struct { id: u8 };

world.addEvent(SoundPlay{ .id = 1 });

for (world.getEvent(SoundPlay)) |event| {
    playSound(event.id);
}

world.clearEvent(SoundPlay);
```

Use `takeEvent(T)` when at most one event of that type can be pending.
It returns `null` for an empty queue and consumes the sole event otherwise.
Multiple pending events trigger an assertion in safety-checked builds.

```zig
const OpenShop = struct { id: u8 };
if (world.takeEvent(OpenShop)) |request| {
    openShop(request.id);
}
```

## String

```zig
const Name = ecs.StringId(.name);
const Title = ecs.StringId(.title);

world.add(entity, world.stringId(Name, "Lin"));
world.add(entity, world.stringId(Title, "Farmer"));

var query = world.query(.{ Name, Title });
while (query.next()) |row| {
    const name = row.get(Name).string(&world);
    const title = row.get(Title).string(&world);
    std.debug.print("{s} ({s})\n", .{ name, title });
}
```

Each tag defines a distinct component type. Each world stores identical text only once.

Input must contain no zero bytes. Inserting new text can invalidate slices
returned by `id.string(&world)`. Keep the ID for later use in its world or snapshot.
Destroying an entity leaves strings intact. `resetKeepResources` preserves
the table. `clearStrings()` and `reset()` clear the table, invalidating all
previous string IDs and slices in this world.

## World Snapshot

`ecs.save` writes a world snapshot, including queued events.
`ecs.load` restores it into a new `World`.

```zig
var output: std.Io.Writer.Allocating = .init(allocator);
defer output.deinit();
try ecs.save(&world, &output.writer);

var reader = std.Io.Reader.fixed(output.writer.buffered());
var restored = try ecs.load(allocator, &reader);
defer restored.deinit();
```

Only load trusted snapshots produced by the same build. Pointers and slices
store only reference information and must be restored separately.

## ID Conflict

Debug builds detect store ID conflicts at compile time.

To find the types behind a conflicting store ID, set `migu_options`
in your root file and compile again in Debug mode:

```zig
pub const migu_options: ecs.Options = .{ .debug_id = 7 };
```

Matching IDs print their type names and store kinds through `@compileLog`.
This stops compilation; remove the option after checking the output.

## Pointer stability

Lock the component, event, or resource store while using its pointers or slices.

```zig
{
    const locked = world.lockPointers(Position, .component);
    // Check locked if the store may be absent. Otherwise, unlock directly.
    defer if (locked) world.unlockPointers(Position, .component);

    const position = world.getPtr(entity, Position);
    position.x += 1;
}
```

## Notes

- `Entity` is `u16`, supporting up to 65535 entities.
- A `Handle` version wraps after 32768 reuses of the same entity ID.
- Discard old handles after resetting the world, as version data is cleared.
- Each event type holds up to 65535 events.
- Stored components, events, and resources must have non-optional types.
- When both `xxx` and `tryXxx` are available, `xxx` panics on failure.
  Use `tryXxx` to handle errors.
- Component pointers may be invalidated by storage growth, removal, or sorting.
- Sorting uses insertion sort, suited to mostly sorted data processed each frame.
- A type alias is not a new component type.

```zig
const Name = struct {};
const PlayerName = Name;

// Name and PlayerName are the same component type.
```

## Name

The name comes from MiGu (迷榖) in the
[Classic of Mountains and Seas · Southern Mountains](https://zh.wikisource.org/zh-hans/山海經/南山經):

> 有木焉，其状如榖而黑理，其华四照，其名曰迷榖，佩之不迷。

## Acknowledgements

MiGu is heavily inspired by [EnTT](https://github.com/skypjack/entt) and
[zig-ecs](https://github.com/prime31/zig-ecs). Thanks to both projects.

## License

MIT
