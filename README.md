# Binny

Binny provides tools for interacting with binaries including generating Nim native dynamic libraries. Additionally it supports ELF parsing tools and SFrame support.

Build native Nim dynamic libraries and strongly typed Nim bindings from compiler metadata—without C export shims or export pragmas.

Binny turns ordinary public Nim routines (`proc name*`) into a filtered native dynamic-library API. It reads semantic BIF to identify the public surface, matches those declarations to their exact backend symbols, and reconstructs the Nim types and ownership hooks needed by consumers.

The native-library workflow is experimental. The no-pragma archive promotion
supports 64-bit Mach-O on macOS, little-endian ELF64 on Linux and FreeBSD, and
64-bit PE/COFF on Windows with MinGW.

Use [Nim 2.4.2](https://github.com/nim-lang/Nim/releases/tag/v2.4.2) with
`--genBif` support and the companion `nifler` and `nifmake` tools.

Binny imports the compiler type definitions from the Nim installation used
to build it. This lets the BIF reader materialize serialized definitions as
Nim `PType` nodes and use the compiler's `sonsImpl` rules for arrays,
containers, and generic instances. The installation must include the
`compiler/` sources. If your distribution omits the NIF tools, build
`nifler/nifler.nim` and `nifmake/nifmake.nim` from its bundled
`dist/nimony/src` directory and place the binaries alongside the compiler.

## Why try it?

- Keep Nim's `*` marker as the source of truth for the public API.
- Export native Nim routines without `exportc` or producer
  wrappers.
- Preserve objects, refs, inheritance, case objects, containers, and custom
  ownership hooks in generated bindings.
- Export only the BIF-selected procedures and required runtime entry points.
- Exclude public procedures with exact or `*`-glob source/name selectors.
- Reuse compatible third-party ABI types in generated bindings with layout checks.
- Give each library its own initializer name, such as
  `libproducer_NimMain_pro47ngcy1`.
- Use the original Nim implementations instead of generating forwarding code.

## Try the native dynlib example

With Nim 2.4.2 available as `nim`:

```sh
cd examples/nim_native_dynlib
nim e2e
./consumer
```

The `e2e` task builds an ordinary Nim producer as a static library, derives its
public API from BIF, promotes only the selected symbols, links a dynamic library,
generates `generated/producer_abi.nim`, and compiles the consumer. The resulting
`./consumer` remains runnable afterward.

Public producer declarations remain ordinary Nim code:

```nim
proc message*(): string =
  "hello from the dynlib"

proc sumNumbers*(numbers: openArray[int]): int =
  for number in numbers:
    result += number
```

Both procedures are included in the generated API because they are public;
private implementation routines remain hidden. Consumer code imports the
generated Nim module and calls the producer with ordinary Nim syntax:

```nim
import generated/producer_abi

echo message()
```

See [the native dynlib example](examples/nim_native_dynlib/README.md) for the
artifact layout, symbol inspection command, supported types, and complete build
sequence.

## Add Binny to a project

Add Binny as an Atlas dependency:

```nim
requires "https://github.com/elcritch/binny"
```

Then resolve it:

```sh
atlas install
```

Import Binny's NimScript builder from `config.nims`, describe the producer, and
add a task:

```nim
import binny/native_dynlib/build

var nativeBuild = initNativeDynlibBuildConfig(
  "src/plugin.nim",
  "libplugin",
  buildRoot = "build/native",
  bindingsPath = "generated/plugin_abi.nim",
  exportConfigPath = "binny.native.json",
)
nativeBuild.nimArgs = @["--mm:orc", "-d:useMalloc"]

task nativeDynlib, "Build the native library and its Nim bindings":
  nativeBuild.buildNativeDynlibAndBindings()
```

Run it with `nim nativeDynlib`. Binny uses the normal `nim c` pipeline by
default, performs both compiler passes, builds and promotes the archive, links
and verifies the filtered dynamic library, then generates the consumer module.
Set `backend = "ic"` in the constructor to use `nim ic` instead.

The builder also runs `nim dump --dump.format:json` with the producer arguments
and records its `lib_paths`. Export selectors can therefore name dependency
sources with `$pkg/` paths relative to their Nim import roots, regardless of
whether those roots come from Atlas, Nimble, a local checkout, or explicit
`--path` options.

When `libraryName` has no extension, Binny appends `.dylib` on macOS, `.so`
on Linux and FreeBSD, or `.dll` on Windows. Call
`nativeBuild.stageNativeDynlib("bin")` to copy the
library and generate a matching binding module in a distribution directory.

### Generate bindings for individual modules

A producer can request additional import paths in its export configuration.

```json
{
  "bindingModules": {
    "plugin/bindings/app": ["app.nim"],
    "plugin/bindings/core": ["core.nim"]
  }
}
```

The keys name output modules relative to the generated binding. The source paths
are relative to the producer's source root. Import each source module in the
producer. Binny reads its public interface, including re-exports, and projects
the selected ABI types and routines onto that path. Importing both headers uses
one library initialization and the same type and overload declarations. Each
module re-exports the shared `nativeLibrary` loader setting.
Staging the library also generates these modules. Distribute the generated
directory tree alongside the library.

### Select exported templates and inline iterators

Use `includeTemplates` to make an ordinary exported Nim template available in
the generated binding. Select it by its declaring source and name. Each facade
that publicly exports the template re-exports the same generated declaration.
Use `includeIterators` with the same selector format for inline iterators.

```json
{
  "includeTemplates": [
    {"source": "timing.nim", "name": "withTiming"}
  ]
}
```

The body expands in the consumer. Select any producer procedures it calls through
the usual native export configuration. This lets the template handle a caller's
code block while the work inside a selected procedure runs in the library.

### Include client source files

Use `clientSources` for shared Nim source that needs to compile in a facade
alongside its generated bindings. The files are included in order and can use
types and routines available to the generated facade.

```json
{
  "bindingModules": {"plugin/bindings/app": ["app.nim"]},
  "clientSources": {"plugin/bindings/app": ["appclient.nim"]}
}
```

Paths are relative to the producer source root. Keep the listed source files
with the generated bindings when distributing them.

### Include Nim declarations in generated bindings

Use `nativeNim` for templates or macro invocations that consumers must compile
as Nim source. The `shared` block stays in the producer module and appears in
both the named `bindingModules` output and the aggregate binding. The optional
`client` block supplies imports or aliases for the generated module.

```nim
import binny/native_dynlib/declarations

nativeNim("plugin/bindings/app"):
  shared:
    template activeWindowTitle*(): string = getTitle(activeWindow())
```

Generated declarations can refer to the types and routines bound for the named
module. The producer must also have any names used in the `shared` block in
scope. Calls from a generated template use the same dynamic library as ordinary
bound routines.

A DSL can use `registerNativeNim(symbol, body)` when it expands a declaration
to associate client code with that symbol. A facade already listed as a source
in `bindingModules` can select those declarations directly. Binny resolves
the destination from the facade and emits the selected symbols in order.

```nim
import binny/native_dynlib/declarations
import ./contracts

nativeNim:
  project:
    contracts.WidgetEvents
```

### Project public declarations automatically

Register the source for a native contract with its typed producer symbol.
Binny projects the declaration through every configured facade that publicly
exports that exact symbol. Without `bindingModules`, it uses the producer's
own public interface. A declaration shared by several facades keeps one Nim
symbol in the generated bindings.

```nim
let messageContract* = "message"

registerPublicNativeNim(messageContract, Message):
  template heading*(message: Message): string = message.title
```

List signature types and any prerequisite registrations after the symbol.
Binny retains signature types even when no selected native procedure uses
them. It imports prerequisite declarations into the dependent contract's
module and re-exports them only through facades that expose them. The client
body may import independent modules available to consumers.

`excludeDeclarations` entries select a declaration by `name` and optional
`source`, with the same path and glob rules as `excludeProcs`. An optional
`bindingModule` limits the exclusion to one configured output module.

```json
{
  "excludeDeclarations": [
    {"name": "messageContract", "source": "messages.nim", "bindingModule": "plugin/bindings/app"}
  ]
}
```

Use `writeNativeBindings` to emit the generated module tree when the selected
contracts have private prerequisites.

### Carry over default arguments

Generated procedures and iterators preserve portable defaults such as numbers,
strings, `nil`, empty arrays, and enum members and sets. Defaults can call a
selected non-raising native procedure. Binny binds that call to the exact
producer overload, including across generated modules.

Use `defaultImports` when a default refers to a public constant or function in
a module your consumer can compile. `source` selects the original declaration
using the same source paths as `includeProcs`. `module` is the import path
available to the consumer. The binding imports only modules needed by its
generated defaults.

```json
{
  "defaultImports": [
    {"name": "initDuration", "source": "$pkg/times.nim", "module": "std/times"}
  ]
}
```

Consumers pass arguments explicitly when Binny cannot reconstruct the default.

### Propagate exceptions

When a selected procedure has inferred or explicit exception effects, Binny can
bridge its `CatchableError` across separate producer and consumer runtimes. Build
both sides with matching goto exceptions, ARC or atomic ARC, and the C allocator:

```nim
nativeBuild.nimArgs = @["--exceptions:goto", "--mm:arc", "-d:useMalloc"]
```

Binny catches raising exports in generated producer code and stores the
exception in thread-local storage. The generated binding retrieves it through
a library-specific endpoint and re-raises it in the consumer runtime,
preserving typed handlers and messages. The binding enforces the same compiler
settings on the consumer. Non-raising procedures remain direct imports.

The bridge works with Binny's normal C and incremental C backends. Raising
iterators are supported by the normal C backend; the incremental backend does
not currently export iterators. ORC, callback exceptions, `Defect`, and panics
are not supported. Producer and consumer must use the same Nim compiler and ABI
configuration.

Projects that prohibit exceptions in their dynamic-library API can enable:

```text
-d:features.binny.forbidExceptions
```

Binny then rejects selected procedures with non-empty or unknown resolved
exception effects and lists them in the build error. Procedures that are known
not to raise can state the contract explicitly with `{.raises: [].}`.

For consumer-defined subclasses of native reference objects, see the
[shared native class hierarchies guide](docs/native-subclasses.md).

### Hide implementation types

An export configuration can keep graphics/backend records opaque without
recompiling their implementation in the consumer:

```json
{
  "opaqueTypes": [
    {"name": "Renderer", "source": "renderer.nim"},
    {"name": "PresentationTarget", "source": "backend.nim"}
  ]
}
```

Selected types keep their public names and hide their fields. For a producer
hierarchy such as `Button = ref object of Widget`, listing `Widget` under
`opaqueTypes` is enough: its public, non-generic descendants become opaque
too. Consumers can then pass a button to an ordinary procedure taking a
widget. Assigning the button to a widget variable keeps the same instance
alive, including its derived fields. Its final release runs the producer's
destructor. Intermediate classes can stay private. A private descendant that
appears in a public signature must be made public or selected explicitly.

A generic type cannot be selected itself. Declare a named specialization, such
as `FloatAnimation* = ValueAnimation[float32]`, and select that name. Generic
routines whose instances take a `typedesc` parameter are not exported, because
that parameter exists only at compile time; export an ordinary routine that
instantiates them instead.

For opaque values, generated hooks delegate copies and destruction to the
producer. Private storage preserves scalar and managed-field calling conventions,
and producer size and alignment checks run when the consumer module initializes.

Opaque exports currently require the normal C backend, matching ARC/atomicARC
producer and consumer builds, and `-d:useMalloc`. Opaque values require plain
objects with ordinary fields and compiler-generated ownership hooks. Opaque refs
to final records are handles managed by the producer. The record can contain
variant fields and custom ownership hooks, and the client can retain and release
the handle without accessing the record. Inherited refs use producer runtime
type information for destruction.
Selectors must resolve to exactly one public type, cannot overlap `typeImports`,
and may use source globs to disambiguate dependencies. Generate bindings for
each producer platform/backend: private storage is not a cross-platform binary ABI.

A generated `varargs[T]` parameter accepts individual values or an array. For
a producer parameter with a custom converter, clients pass values of the
resolved element type `T`.

## Other binary tooling

Binny also contains lower-level binary inspection and stack-walking work:

- ELF metadata and symbol parsing.
- DWARF parsing, call-frame information, line tables, and symbolization. This
  area is still a work in progress.
- SFrame types, encoding, decoding, and stack walking, with AMD64 and AArch64
  test coverage.
- Nim symbol demangling and tools for converting DWARF unwind data to SFrame.

These modules remain available under `binny/elfparser`, `binny/dwarf`,
`binny/sframe`, and `binny/demangler`.

## Build and test

Build the aggregate module and run the general test task with:

```sh
atlas install --feature:test
nim c binny.nim
nim test
```

The CI uses Nim 2.4.2 to build the aggregate module, test native binding
generation, and run the native dynamic-library end-to-end workflow on
Linux, macOS, and Windows.
