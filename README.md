# Crucible

A C compiler on top of [INGOT](https://github.com/SimaoMoreira5228/INGOT). Point it at C, get a binary, don't wait around.

## Try it

Crucible looks for INGOT one directory up, so clone it inside your INGOT checkout and build INGOT first.

```sh
zig build -Doptimize=ReleaseFast        # in INGOT
cd crucible
zig build -Doptimize=ReleaseFast
```

Put INGOT somewhere else? Pass `-Dingot-sdk=/path/to/it`.

Then use it like the compiler you already know:

```sh
zig-out/bin/crucible -O2 hello.c -o hello
```

You still need a system C toolchain around, for the headers and linking.

## What it can build

yyjson, cJSON, lz4, zstd, zlib, xxHash, Lua and QuickJS all build at `-O2` and pass their own test suites. SQLite builds too.

Plenty of GNU C works, inline assembly included. Nested functions don't, and won't.

## Compile times

Against gcc at `-O2`, on the same machine:

| Project | Crucible takes |
|---|---:|
| SQLite | 0.19x as long |
| cJSON | 0.18x |
| zstd | 0.20x |
| lz4 | 0.21x |
| Lua | 0.21x |
| miniz | 0.25x |
| xxHash | 0.26x |
| zlib | 0.26x |
| CoreMark | 0.26x |
| BLAKE3 | 0.28x to 0.32x |
| yyjson | 0.44x |

The catch: gcc's binaries are still mostly faster, by anything from barely to about half again. The [INGOT readme](https://github.com/SimaoMoreira5228/INGOT#how-fast-is-it) has those numbers, unflattering ones included.

Building the same project over and over is where it gets nicer, since Crucible can cache tokens, preprocessed headers and declarations between files. `crucible --help` lists the knobs.

## Status

Young and moving. If it compiles your code into something that behaves differently from gcc's version, please report it.
