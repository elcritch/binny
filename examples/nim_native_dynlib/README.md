# Native Nim dylib without export pragmas

This experiment turns ordinary public Nim procedures into a native-ABI dynamic
library. The producer uses only normal `proc name*` declarations—there is no
`exportc`, `exportabi`, C wrapper, or generated producer shim.

Why this is useful:

- Nim's `*` remains the source of truth for the public API.
- Semantic BIF supplies public/private visibility.
- The incremental backend supplies the exact generated C symbol name.
- The original Nim bodies are retained and linked directly.
- The same BIF reconstructs strongly typed Nim consumer bindings.
- The final dylib exports the selected procedures, required ownership hooks,
  and a library-specific initializer such as
  `libproducer_NimMain_pro47ngcy1`.

## Try it

Use Nim 2.4.2 with `nifler` and `nifmake` installed alongside the compiler:

```sh
nim e2e
./consumer
```

That builds the library, generates `generated/producer_abi.nim`, compiles and
runs the existing consumer, and verifies that the generated move-only type
cannot be copied. The consumer remains available as `./consumer` afterward.
The example's `config.nims` uses `binny/native_dynlib/build`; projects only need
to provide their producer path, library name, compiler flags, and optional
export filter. The builder uses `nim c` by default. Set `backend = "ic"` to use
the incremental backend.

To time repeat builds of the library and bindings from this directory, run
`hyperfine --warmup 3 --runs 10 'nim bindings'`. Use `nim generateBindings` to
measure binding generation against an existing producer build.

## Exclude public procedures

`native_dynlib.json` removes selected public procedures before they become
backend liveness roots:

```json
{
  "excludeProcs": [
    {"source": "producer*.nim", "name": "ignored*"},
    {"source": "support.nim", "name": "debugDump"}
  ],
  "requireMatches": true
}
```

Both `source` and `name` accept `*` as a zero-or-more-character wildcard.
Unprefixed source paths are relative to the configured source root. Prefix a
path with `$pkg/` to resolve it against any compiler import root. The builder
discovers those roots from `nim dump --dump.format:json` using the same compiler
and producer arguments, so dependency selectors do not depend on an Atlas
`deps/` layout or a Nimble package-cache layout. For example,
`$pkg/siwin/platforms/any/window.nim` resolves wherever the import root
containing `siwin` lives. Write quoted Nim names without backticks, such as
`foo=`, `for`, or `[]`. A selector applies to every matching overload.

With `requireMatches` enabled—the default—a misspelled or stale selector stops
the build. Exclusions apply to ordinary public procedures; required ownership
hooks and the library initializer remain present. The example passes this same
file to the builder, which applies it to both archive rooting and binding
generation.

## Reuse imported ABI types

When a public procedure uses a type already provided by a dependency, add a
`typeImports` entry to the same JSON file:

```json
{
  "typeImports": [
    {"name": "Rect", "module": "bumpy"}
  ]
}
```

The generated binding imports the module and uses its `Rect` declaration
instead of reconstructing another one. Nested module paths such as `foo/bar`
are supported. The binding also emits compile-time `sizeof`, `alignof`, and
exported-field offset assertions against the producer's BIF layout, so an
incompatible local type fails when the consumer is compiled.
Imported types retain their identity inside standard-library generics, such as
`Option[Vec2]`, including compiler-generated aliases of the imported type.
The generated binding also re-exports each imported type, allowing a facade
module to expose those third-party types without importing and exporting each
dependency again. Re-exporting defaults to enabled for each entry. To keep one
imported type private, set its `export` field to `false`:

```json
{
  "typeImports": [
    {"name": "Rect", "module": "bumpy", "export": false}
  ]
}
```

Concrete generic routines are selected through their public declaration's
source/name, just like ordinary routines. Binny follows the compiler's
`instantiatedFrom` and generic `offer` records; it exports every concrete
specialization in the active producer import graph, not generic declarations
or instances left by inactive builds. The producer must instantiate the desired
specializations. C builds generate callable forwarding thunks automatically,
including for generic inline routines.

Use optional `typeArgs` to select an exact specialization. Builtin arguments use
their Nim spelling; named arguments use `source.nim:Type`, relative to either
the configured producer source root or, with `$pkg/`, a compiler import root.
Arguments do not accept globs. For example, with FigDraw's
`src/figdraw/bindings` as the source root:

```json
{
  "includeProcs": [
    {"source": "../figrender.nim", "name": "backendKind",
     "typeArgs": ["../windowing/siwinshim.nim:SiwinRenderBackend"]},
    {"source": "../figrender.nim", "name": "setText*",
     "typeArgs": ["../windowing/siwinshim.nim:SiwinRenderBackend"]}
  ],
  "typeImports": [
    {"name": "CAMetalLayer", "module": "metalx/cametal",
     "source": "$pkg/metalx/cametal.nim"},
    {"name": "Lock", "module": "std/locks"},
    {"name": "Cond", "module": "std/locks"},
    {"name": "NSView", "module": "darwin/app_kit/nsview",
     "source": "$pkg/darwin/app_kit/nsview.nim"}
  ]
}
```

Use optional `paramTypes` in `includeProcs` or `excludeProcs` to match the
routine's full, ordered list of resolved Nim parameter types. Include
parameters with defaults and modifiers such as `var` or `sink`. An empty
array selects a zero-parameter routine. Omit the field to allow any
parameter list. Types use the same spelling as `typeArgs`, including the
declaring source for named types. For example, this selects
`render(target: Image; label: string)`:

```json
{
  "includeProcs": [
    {"source": "rendering.nim", "name": "render",
     "paramTypes": ["types.nim:Image", "string"]}
  ]
}
```

In Nim, import `std/options` and pass
`paramTypes = some(@["types.nim:Image", "string"])` to `includeProc` or
`excludeProc`. Use `typeArgs` and `paramTypes` together to select an overload of
a concrete generic specialization.

The optional `typeImports.source` identifies the producer declaration's module,
independently of the consumer's `module` import path. It uses the same relative
path/glob rules as routine selection. Omitting it retains strict name ambiguity
checks. Same-named imported types are qualified in signatures and layout checks;
dependency aliases follow exact BIF targets, while `distinct` types stay distinct.
Selected specializations that erase to indistinguishable parameter signatures
are rejected with a request to select `typeArgs`, rather than choosing one.

The non-graphical macOS integration probe uses actual FigDraw renderer types and
all seven backend/text-flag routines without opening a window or creating a GPU
context. It writes only into Binny's `.nimcache/figdraw-renderer-probe`:

```sh
/path/to/Nim/bin/nim c -r --path:. tools/probe_figdraw_renderer.nim /path/to/figdraw
```

The workflow uses and builds these files:

```text
generated/producer_abi.nim         reconstructed native Nim bindings
generated/producer_abi_standins/   replacement for widgets.nim (C backend)
native_dynlib.json                 public-procedure exclusion config
native_dynlib_widgets.json         the same, plus the Widget stand-in
nimcache/c/libproducer.private.a   original hidden/private symbols
nimcache/c/libproducer.a           selected symbols promoted
nimcache/c/libproducer.exports     BIF-derived linker export control
nimcache/c/libproducer.so          filtered library on Linux and FreeBSD
nimcache/c/libproducer.dylib       filtered library on macOS
consumer                           ordinary Nim consumer executable
```

Inspect the result on Linux or FreeBSD with:

```sh
nm -D --defined-only nimcache/c/libproducer.so
```

Or on macOS with:

```sh
nm -gU nimcache/c/libproducer.dylib
```

The list contains the public procedures from `producer.nim`, `support.nim`
and `widgets.nim`, three custom ownership hooks required by public types,
layout and destructor probes for the subclassable widget classes, and one
library-specific `NimMain` alias. Private procedures, the original
`NimMain` name, generated default hooks, runtime helpers, and all other archive
symbols remain hidden.

## Subclass producer classes

`widgets.nim` declares `Widget` and its descendant `Button` together with their
implementation, as an ordinary module. One configuration line in
`native_dynlib_widgets.json` lets consumers subclass them:

```json
{"name": "Widget", "source": "widgets.nim", "standIn": true}
```

Binny writes `generated/producer_abi_standins/0/widgets.nim`, a replacement for
`widgets.nim` that consumers compile instead. `Button` needs no entry: public
descendants of a stand-in follow it. The consumer then declares its own class:

```nim
type Toggle = ref object of Button
  on: bool

let toggle = Toggle(name: "power", title: "Power")
click(toggle)              # the producer treats it as a Button
adopt(toggle)              # the producer can keep it...
doAssert adoptedWidget(0) of Toggle   # ...and return it with its type
```

`consumer.nim` also checks that producer objects keep their runtime type and
that downcasts are checked. Each field of a stand-in falls into one of three
cases:

| Field | In the producer | In the consumer |
| --- | --- | --- |
| `name*: string`, `title*: string` | exported, built-in type | a real field: read, assign, construct |
| `clicks: int` | private | padding; call `clickCount` |
| `extent*: Extent` | exported, but `Extent` is declared in `widgets.nim` | padding; call `widgetExtent` |

`Extent` is reconstructed in the generated bindings, which import the
stand-in, so the stand-in cannot refer to it. Declaring `Extent` in another
module and selecting it in `typeImports` would make the field real.
Subclassable types need the C backend and ARC. `config.nims` therefore builds
the widgets, `native_dynlib_widgets.json` and `consumer_widgets.nim` only for
the default C backend, under `--mm:arc`. With `BINNY_NATIVE_BACKEND=ic` the
rest of the example builds under ORC as before. See the
[shared native class hierarchies guide](../../docs/native-subclasses.md) for
the remaining requirements.

## How the build works

Binny builds `tools/native_dynlib` in release mode. Keep the build directory
between runs so Nim can reuse the helper when the compiler, arguments and
dependencies are unchanged. Both backends still rebuild the producer and
verify the library's exports.

1. The default C backend runs one `nim c --genBif:on --noLinking` pass on a
   generated root module. The root imports the producer, so the producer's
   semantic `.s.bif` files exist before the root's macro runs steps 2 to 4
   and splices the result into the same pass. The incremental backend first
   runs `nim ic --genBif:on` on the producer.
2. `tools/native_dynlib` reads each application BIF, applies
   `native_dynlib.json`, and selects the remaining exported routines plus custom
   ownership hooks required by public types.
3. Incremental builds match semantic symbols to `.c.nif` definitions. Regular
   C builds use only function definitions in translation units listed by the
   compiler's active JSON link manifest, with source-aware module ownership.
   Declarations and stale artifacts cannot supply export names.
4. Binny generates the root code. It imports the original producer even for
   dependency-only exports, and emits out-of-line thunks for selected inline
   routines and factories for iterators. `--noLinking` skips Nim's
   intermediate archive. With `nim ic`, Binny writes the root to a file and
   compiles it in a second pass, or updates the backend roots directly.
5. Binny collects the objects into `libproducer.private.a`. On Linux and
   FreeBSD, the C backend compiles with `-fPIC` and the incremental backend
   recompiles its generated C as position-independent code.
6. The tool extracts that archive and promotes only matched public definitions:
   it clears Mach-O `N_PEXT` on macOS or changes ELF visibility from hidden to
   default on Linux and FreeBSD.
7. The host linker aliases `NimMain` to a name made from the library name and
   root BIF identity, force-loads the promoted archive, and applies
   `libproducer.exports` as a Darwin export list or GNU version script. Only
   the unique alias is public.
8. The binding generator reads procedure signatures and concrete type layouts
   from BIF, then uses the same active backend artifacts for exact import names.
9. The consumer compiles against the generated Nim module and loads the dynamic
   library directly.

This keeps both policy decisions outside the compiler: BIF decides which Nim
declarations are public, and the platform export list decides which native
symbols the dylib exposes.

## Current boundaries

- Archive promotion supports 64-bit Mach-O on macOS and little-endian ELF64 on
  Linux and FreeBSD.
- The producer and caller must agree on Nim compiler, memory manager, allocator,
  target, and native type layouts. Generated wrappers require `-d:useMalloc` and
  `--mm:arc`, `--mm:atomicArc`, or `--mm:orc` at compile time, even without layout
  checks. These guards do not prove that the producer used matching settings.
- Raising procedures use a separate-runtime bridge only when producer and
  consumer both use `--exceptions:goto`, ARC/atomic ARC, and `-d:useMalloc`.
  Non-raising procedures remain direct imports. Both regular and incremental C
  backends support the bridge. Raising iterators are supported by the regular C
  backend; the incremental backend does not export iterators. The bridge handles
  `CatchableError`, not `Defect` or panics, and callback exceptions remain
  unsupported. Define `features.binny.forbidExceptions` to reject every selected
  procedure with non-empty or unknown resolved exception effects.
- Application modules are the BIF modules whose source files live beside the
  main producer source. Compiler and dependency modules are excluded.
- A selected routine must have one externally linked backend definition. Open
  generics and imported declarations are not promoted. Selected inline routines
  in regular C builds use automatically generated callable thunks; local symbols
  are never force-promoted.
- Generated bindings cover the concrete types exercised here: objects, refs,
  inheritance, case and packed objects, aliases, sequences, `Table`,
  `OrderedTable`, `CountTable`, their `Ref` variants, `HashSet`, `OrderedSet`,
  `Deque`, `Option`, `Slice`, `HSlice`, tuples, open arrays, custom ranges,
  typed pointers, `UncheckedArray`, and custom or forbidden ownership hooks.

Selected public methods export Nim's dispatcher, so a consumer call reaches
the producer's runtime-specific override rather than calling only the base
implementation. Standard-library container instances reuse their local Nim
declarations; their concrete argument types are reconstructed as needed.
`Slice[T]` uses the canonical `HSlice[T, T]` declaration, including in procedure
signatures and nested containers. Backwards bounds such as `1 .. ^2` retain
Nim's `BackwardsIndex` type. No `typeImports` configuration is needed for slices.

Sets, tables, and deques also reuse their standard-library declarations without
`typeImports` entries, including instances appearing only in routine signatures
or nested inside other containers.

Public regular and closure iterators are supported with the regular C backend.
They use the same `includeProcs`, `excludeProcs`, `paramTypes`, and concrete generic `typeArgs`
selectors as procedures. The generated client API still declares `iterator`,
so normal `for value in values(...)` loops work without importing the producer.
Closure iterators retain `{.closure.}`, direct resumable calls, and `finished()`.
Iterator types in procedure signatures are also preserved.

Regular iterators use a private factory that creates a closure state machine.
Each loop advances lazily to the next `yield`; results are not collected into a
sequence. This adds a state allocation and a function call per advance. The
adapter preserves `var` yields, open arrays, and `sink` parameters. On early
`break`, return, or a consumer exception, it resumes once in cancellation mode
to unwind the producer's loop and run its `defer`/`finally` cleanup without
consuming the remaining values. Closure iterators keep Nim's usual closure
lifetime and cleanup behavior. These bindings are runtime iterators; they cannot
be evaluated at compile time. Incremental (`nim ic`) iterator exports currently
report an error; use the regular C backend for an API containing iterators.

Range bindings preserve the resolved bounds and base type, including signed and
unsigned integers, chars, enums, and floats. Typed buffers retain their
`ptr UncheckedArray[T]` element type; pointers remain borrowed raw storage, so the
caller must provide valid storage for the duration of each call.

Generated signatures preserve `sink` parameters and `lent` returns, including
callback types. Sink arguments follow Nim's usual move-or-copy rules; lent
results borrow storage whose owner must remain alive.

Reconstructed dependency types do not require importing their original module
into the consumer. Polymorphic refs must be constructed by the producer to
retain the runtime type information used by its dispatcher.

The integration test in `tests/tnative_staticlib.nim` builds a fresh fixture,
generates bindings from BIF and C NIF, and runs a separate Nim consumer.
`tests/tnative_dynlib_methods.nim` checks dispatch, container fields, callbacks,
and dependency-free consumer bindings with both compiler backends.
`tests/tnative_dynlib_coretypes.nim` covers container reuse, range checks, typed
buffers, and sink/lent ownership behavior with both backends under ARC and ORC.
`tests/tnative_dynlib_c_exports.nim` covers clean two-pass C builds, stale
artifacts, same-named modules, overloads, inline calls, and dependency-only
producer initialization under ARC with `useMalloc`.
`tests/tnative_dynlib_iterators.nim` covers regular and closure iterators, concrete
generics, independent state, lazy execution, early-exit cleanup, ownership,
mutable yields, and dependency-free consumers under ARC and ORC.

The build helper records its exact C manifest automatically. When calling
`prepareNativeRoutines` directly with multiple build descriptions in one cache,
pass `cBuildManifest = "path/to/backend.json"` (or use the tool's
`--c-build-manifest:...` option). Binny does not select a manifest by timestamp.
