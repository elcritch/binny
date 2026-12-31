# Binny

Binny turns an ordinary Nim library into a native dynamic library plus strongly
typed Nim bindings, straight from compiler metadata. There are no `exportc`
pragmas, C shims or hand-written wrappers. Public `proc name*` declarations are
the API, and consumers keep using real Nim types, down to subclassing the
library's classes.

```nim
# In the library: ordinary Nim, compiled once into libwidgets.dylib.
type
  Widget* = ref object of RootObj
    name*: string
    clicks: int
  Button* = ref object of Widget
    title*: string

proc click*(widget: Widget) = inc widget.clicks
proc clickCount*(widget: Widget): int = widget.clicks
proc isButton*(widget: Widget): bool = widget of Button
```

```nim
# In an application: imports the generated bindings, not the library source.
import generated/widgets_abi

# `Widget` is configured as a stand-in, so its classes can be subclassed.
type Toggle = ref object of Button
  on: bool

let toggle = Toggle(name: "power", title: "Power")
click(toggle)                        # runs in the library
doAssert clickCount(toggle) == 1
doAssert isButton(toggle)            # the library sees a Button
```

Binny also includes ELF, DWARF and SFrame tooling; see
[Other binary tooling](#other-binary-tooling).

> The native-library workflow is experimental. Producer and consumer must be
> built with the same Nim compiler and ABI settings; the generated bindings
> check this when the library loads.

## Highlights

- **No export pragmas.** Nim's `*` marker is the source of truth. Binny reads
  the compiler's semantic BIF, roots the selected routines, promotes only their
  symbols and links a filtered library with its own initializer, such as
  `libproducer_NimMain_pro47ngcy1`. The original Nim implementations run; no
  forwarding code is generated for ordinary procedures.
- **Real Nim types in the bindings.** Objects, refs, inheritance, case objects,
  enums, sets, arrays, sequences, tuples, ranges, distinct types and custom
  ownership hooks are reconstructed with layout checks, and standard containers
  such as `Table` and `Option` are imported from the standard library.
- **Subclass library classes.** Mark a `ref object` base as a stand-in and
  consumers can write `ref object of View`. The library stores, returns and
  calls back into consumer subclasses, and `of`, checked downcasts, destructors
  and exported fields work across the boundary. The producer module needs no
  edits: Binny generates a replacement declaration with the producer's runtime
  type identity, and picks up public subclasses automatically.
- **Opaque handles.** Keep implementation records private while consumers pass
  them around, upcast them and test them with `of`. Subclasses of an opaque
  type are inferred too.
- **Bindings shaped like your modules.** Generate one binding module per public
  facade, so `import mylib/controls` reads the same against source or the
  library.
- **Templates, iterators and declarations.** Project exported templates, inline
  iterators and registered Nim declarations. Their bodies expand in the
  consumer while the work runs in the library.
- **Defaults and exceptions carry over.** Default arguments and field defaults
  are reproduced in the bindings, and `CatchableError`s raised in the library
  re-raise in the consumer with their types intact.
- **Checked at load time.** The bindings compare the Nim and ARC configuration,
  type sizes and alignment, runtime type identity, and the field layout of
  subclassable types with the loaded library before any object crosses the
  boundary.

## Requirements

- [Nim 2.4.4](https://github.com/nim-lang/Nim/releases/tag/v2.4.4) or later
  with `--genBif` support and the companion `nifler` and `nifmake` tools.
  Binny's modules refuse to compile with an older Nim. If your
  distribution omits the NIF tools, build `nifler/nifler.nim` and
  `nifmake/nifmake.nim` from its bundled `dist/nimony/src` directory and place
  the binaries next to the compiler.
- The Nim installation's `compiler/` sources. Binny imports the compiler's type
  definitions to read serialized types as Nim `PType` nodes.
- 64-bit Mach-O on macOS, little-endian ELF64 on Linux and FreeBSD, or 64-bit
  PE/COFF on Windows with MinGW.
- `-d:useMalloc` and a matching memory manager on both sides. Plain exports work
  with ARC, atomic ARC or ORC; opaque and subclassable types and the exception
  bridge need ARC or atomic ARC.

## Quick start

With Nim 2.4.4 available as `nim`:

```sh
cd examples/nim_native_dynlib
nim e2e
./consumer
```

`e2e` builds an ordinary Nim producer, derives its public API from BIF, links a
filtered dynamic library, generates `generated/producer_abi.nim`, then compiles
and runs the consumer. The producer is plain Nim:

```nim
proc message*(): string =
  "hello from the dynlib"

proc sumNumbers*(numbers: openArray[int]): int =
  for number in numbers:
    result += number
```

The consumer imports the generated module and calls it with ordinary syntax:

```nim
import generated/producer_abi

echo message()
doAssert sumNumbers([3, 5, 8]) == 16
```

The example also subclasses producer widgets, shows which fields a subclass
can use directly, and checks that move-only types reject copies. See
[its README](examples/nim_native_dynlib/README.md) for the artifact layout and
symbol inspection.

## Add Binny to a project

Add Binny as an Atlas dependency and resolve it:

```nim
requires "https://github.com/elcritch/binny"
```

```sh
atlas install
```

Describe the producer in `config.nims` and add a task:

```nim
import binny/native_dynlib/build

var nativeBuild = initNativeDynlibBuildConfig(
  "src/plugin.nim",
  "libplugin",
  buildRoot = "build/native",
  bindingsPath = "generated/plugin_abi.nim",
  exportConfigPath = "binny.native.json",
)
nativeBuild.nimArgs = @["--mm:arc", "-d:useMalloc"]

task nativeDynlib, "Build the native library and its Nim bindings":
  nativeBuild.buildNativeDynlibAndBindings()
```

`nim nativeDynlib` compiles the producer, roots and promotes the selected
symbols, links and verifies the library, then writes the bindings. A bare
`libraryName` gets `.dylib`, `.so` or `.dll`. `stageNativeDynlib("bin")` copies
the library and writes matching bindings into a distribution directory. Set
`libraryNameStrdefine = true` to let consumers override the library path with
`-d:nativeLibrary=/path/to/library`.

The builder records the producer's import roots from `nim dump`, so the
configuration can name dependency sources with `$pkg/` paths whether they come
from Atlas, Nimble, a checkout or `--path`. Binny uses `nim c` by default.

### Incremental builds

With `backend = "ic"`, the builder compiles the producer with `nim ic` and then
compiles the same generated root module as the C backend. This root supports
opaque types, iterators, inline and raising routines. Both passes share
`nim ic`'s semantic cache. Unchanged modules, including the standard library,
are neither checked nor compiled again. On Linux and FreeBSD, the builder passes
`-fPIC` to both passes and takes the objects from the archive `nim ic` writes.

`nim ic` derives the names of generated C files from the working directory.
Start each build of the same build root from the same directory. A build
started from another directory recompiles every C file, and the builder reads
only the files IC lists for the current program. Returning to the first
directory afterwards fails to promote the library: IC keeps an object of the
generated root that uses the other directory's names. Remove the build root to
recover.

Calling `prepareNativeRoutines` directly with an incremental cache keeps the
previous behavior: it roots routines in place and rejects opaque types,
subclassable types and iterators. Pass `incrementalCRoot = true` to generate
the root module instead.

### One-pass C builds

With the default C backend, Binny compiles the producer once. The generated
root module imports the producer and then calls a macro. By then `--genBif`
has written the producer's semantic files, so the macro runs Binny's tool to
choose the exports and splices the resulting root into the same pass. Nim
recompiles only the C files whose code changed.

### Reusing a prepared incremental root

For repeated `nim ic` builds, set `nativeBuild.reusePreparedRoot = true`
before calling the builder. The first successful build saves the generated
root module and its import list in `<buildRoot>/ic/binny_prepared.json`. C
builds ignore the option.

On a matching build, Binny compiles that root first and checks it against a
root regenerated from the new compiler metadata. If they agree, Binny skips
the producer pass. Binny still links the library, verifies its exports and
generates any requested bindings. A changed import list, changed root or
failed trial compile triggers the usual two-pass build. A change to the
compiler arguments or export configuration also starts a fresh build.

The root names each export by its declaration's line, so an edit that moves an
exported declaration falls back to the two-pass build. `nim ic` empties a
cache that it has not initialized yet, so the first build into an empty
`producer` directory always runs both passes. The snapshot contains Nim source
with absolute paths. Only reuse it in a trusted build directory at the same
checkout path. Delete the snapshot to force a fresh preparation.

## Calling a Nim 2 library from Nimony

Import `binny/nimony_bindings` in the Nim 2 producer and select the procedures
and functions to expose. The generator writes a Nimony module and adds the
matching C exports to the shared library.

```nim
import binny/nimony_bindings

proc square(x: int32): int32 =
  x * x

generateNimonyBindings("generated/squares.nim", "./libsquares.so", "squares", square)
```

On Linux or FreeBSD, with the module above saved as `producer.nim`:

```sh
mkdir -p generated
nim c --app:lib --mm:arc --nimMainPrefix:squares_ --out:libsquares.so producer.nim
```

Compile the consumer with `nimony c --path:generated consumer.nim` and import
`squares` in the consumer. The embedded library path is passed to Nimony's
dynamic loader. With this relative path, launch the consumer from the build
directory. Keep the generated module and library from the same build.

The generator accepts integers, floats, booleans, numeric distinct types, and
named objects and refs. Nimony owns move-only handles for objects and refs.
The producer owns their allocation, fields, and destruction. A `var` object
parameter mutates the object behind its handle. Producer exceptions become
`ref BinnyError` in Nimony, with the producer's error message. Use a uniquely
named Nim 2 adapter procedure when selecting an overload or exposing an API
with strings, sequences, callbacks, or other unsupported signatures.

The FigDraw render-tree example was tested with Nim 2.4.2 and Nimony 0.6.4.
It builds FigDraw and the generated exports into a shared library, then runs a
Nimony consumer that creates a root and a child and checks the tree.

```sh
(cd /path/to/figdraw && atlas install)
examples/figdraw_nimony/run.sh /path/to/figdraw
```

Set `NIM` and `NIMONY` to select compiler executables. The example writes its
library, bindings, and executable under the FigDraw checkout's `.nimcache/`.

## The export configuration

Everything below lives in the JSON file passed as `exportConfigPath`.

| Key | Purpose |
| --- | --- |
| `includeProcs`, `excludeProcs` | Select public procedures. |
| `excludeReturnTypes` | Skip named return types in broad procedure selections. |
| `requireMatches` | Fail on selectors that match nothing (on by default). |
| `typeImports` | Reuse types from modules consumers compile, or make bases subclassable. |
| `opaqueTypes` | Keep records private behind handles. |
| `bindingModules`, `clientSources` | Shape the bindings like your public modules. |
| `includeTemplates`, `includeIterators` | Project exported templates and inline iterators. |
| `defaultImports` | Let defaults name constants and functions consumers can import. |
| `excludeDeclarations` | Leave out registered declarations. |

### Choose what to export

Every public procedure becomes an export unless `includeProcs` narrows the set.

Borrowed procedures backed by Nim's implicit system routines become local
`{.borrow.}` declarations in the bindings when their signature types are public
and concrete. This includes distinct-type operators such as `==`, `$`, and `+`,
using either generated types or `typeImports`; they need no dylib symbol.
Borrowing that needs private or opaque types, or a target outside the implicit
system scope, is skipped by name wildcards and rejected for explicit selections.

`excludeProcs` removes entries:

```json
{
  "includeProcs": [{"source": "$pkg/plugin/api/*.nim", "name": "*"}],
  "excludeProcs": [{"source": "producer*.nim", "name": "ignored*"}]
}
```

`source` and `name` accept `*` globs. Unprefixed paths are relative to the
producer's source root, and `$pkg/` paths resolve against compiler import roots.
Write quoted Nim names without backticks, such as `foo=` or `[]`. `paramTypes`
selects one overload and `typeArgs` selects a generic instance; spell named
types as `source.nim:Type`. Generic routines are exported through the instances
the producer realizes. Instances with a `typedesc` parameter stay in the
library, because that parameter exists only at compile time.
Name globs without `typeArgs` or `paramTypes` skip generic instances whose type
arguments cannot be named publicly; explicit selections still report an error.

`excludeReturnTypes` skips routines returning a named type, including every
instance of a generic type. This is useful for DSL-generated routines whose
client declarations are already projected through `bindingModules`. For example,
Sigils consumes `{.signal.}` during expansion, so filter its generated call type:

```json
{
  "excludeReturnTypes": [
    {"source": "$pkg/sigils/agents.nim", "name": "SigilLocalCall"}
  ]
}
```

Each entry requires an exact, unqualified type `name`; optional `source` uses the
same path rules and globs as procedure selectors. Aliases are followed, but type
arguments and record fields are not searched. This applies to name globs without
`typeArgs`/`paramTypes`, and to the default selection of all procedures. An explicit
selection of a matching routine reports an `excludeReturnTypes` error; remove the
type exclusion to attempt a native export. Unused return-type filters are allowed.

### Share types with consumers

`typeImports` makes the bindings import a type from a module consumers compile,
instead of redeclaring it. Binny checks that the layouts match.

```json
{
  "typeImports": [
    {"name": "Rect", "source": "$pkg/bumpy.nim"},
    {"name": "Color", "module": "chroma", "source": "$pkg/chroma/colortypes.nim"}
  ]
}
```

`module` is the consumer's import path. Leave it out when it follows from a
`$pkg/` or plain relative `source`. Set `"export": false` to keep an import
private to the bindings.

For a whole value module, use `"name": "*"` with both `source` and `module`:

```json
{
  "typeImports": [
    {"name": "*", "source": "core/types.nim", "module": "mylib/core/types"}
  ],
  "defaultImports": [
    {"name": "*", "source": "themes/stylevalues.nim", "module": "mylib/themes/stylevalues"}
  ]
}
```

The glob reuses public types declared in that source and allows public routines
and constants from it in defaults, as needed by the bindings. Source selectors
also accept `$pkg/` paths and globs. Type imports re-export each needed type by
default; `"export": false` keeps them private. Default imports do not re-export
the module. Use exact type names for `standIn` and `subclassable` selections.

### Subclass library classes

Select a `ref object` base as a stand-in:

```json
{
  "typeImports": [
    {"name": "View", "source": "$pkg/mylib/views.nim", "standIn": true}
  ]
}
```

Binny writes a replacement for `views.nim` beside the bindings, and consumers
compile it instead of the producer module. Nim's `of` checks compare a token
built from the type and module names, the Nim package and the declaring file
path, not from the fields. The replacement keeps the module name and package
and reports the producer's path, so producer and consumer agree on every type's
identity in both directions:

```nim
type Panel = ref object of View
  title: string

let root = newView()
root.addSubview(Panel(title: "Inspector"))   # the library keeps the subclass
doAssert root.subviews[0] of Panel           # and returns it with its type
let button: View = newButton("OK")
doAssert Button(button).title == "OK"        # checked downcast to a library class
```

Fields follow what a native consumer could do:

| Field in the producer | In the consumer |
| --- | --- |
| Exported, with a type the bindings can spell | A real field at the producer's offset: read, assign, construct |
| Private | Opaque padding; use the producer's procedures |
| Exported, but its type exists only inside the library | Opaque padding |

Types the bindings can spell include built-ins, `typeImports`, other stand-ins
and containers of these. Enums such fields use are shared automatically.
Defaults made of literals, enum members, sets, conversions and `defaultImports`
carry over to objects the consumer constructs. A default the replacement cannot
reproduce stops generation instead of being silently skipped.

Public descendants of a stand-in that the producer uses become stand-ins too,
including those that inherit through an alias, so `ref object of Button` and
`Button(view)` work without further configuration. The library destroys the
inherited part of every object it shares, and consumer subclasses add their
own fields after it. When the library loads, each replacement compares its
payload size, alignment and mirrored field offsets with the library, so a
library rebuilt with a different layout stops the consumer instead of
corrupting it.

Stand-ins need the C backend, ARC, and bindings written inside the producer's
Nim package (the directory tree of its `.nimble` file). Projects that already
compile a shared declaration module on both sides can use
`"subclassable": true` instead. Dispatch through Nim `method`s across the
boundary also needs `--experimental:vtables` on both sides. Libraries that
dispatch through per-object implementation tables, such as sigils agents, need
nothing extra. The [native class hierarchies guide](docs/native-subclasses.md)
covers the details.

### Hide implementation types

`opaqueTypes` keeps records private while consumers hold and pass them:

```json
{
  "opaqueTypes": [
    {"name": "Renderer", "source": "renderer.nim"},
    {"name": "Animation", "source": "animations.nim"}
  ]
}
```

Selected types keep their public names and hide their fields. For a hierarchy,
select the base: public, non-generic descendants the producer uses become
opaque too. They convert implicitly to their opaque ancestors and support `of`
and `toOpaque(value, Derived)` checked downcasts. The final release of a handle
runs the producer's destructor, derived fields included. Opaque values (plain
objects) delegate copies and destruction to the producer and keep their scalar
and managed-field calling conventions.

A generic type cannot be selected itself. Declare a named specialization, such
as `FloatAnimation* = ValueAnimation[float32]`, and select that name. Opaque
storage is specific to the producer's platform and build, so generate bindings
for each target.

### Shape bindings like your modules

`bindingModules` generates one binding module per public facade:

```json
{
  "bindingModules": {
    "plugin/bindings/app": ["app.nim"],
    "plugin/bindings/core": ["core.nim"]
  },
  "clientSources": {"plugin/bindings/app": ["appclient.nim"]}
}
```

Each module mirrors the public interface of its sources, including re-exports.
Modules imported together share one library initialization and the same type
and overload declarations. `clientSources` includes portable Nim source in a
facade, in order, next to its generated bindings. Distribute the generated tree
with the library.

### Templates, iterators and Nim declarations

Select exported templates and inline iterators by source and name. Their
bodies expand in the consumer, and the procedures they call run in the library:

```json
{
  "includeTemplates": [{"source": "timing.nim", "name": "withTiming"}],
  "includeIterators": [{"source": "rows.nim", "name": "visibleRows"}]
}
```

For declarations consumers must compile as Nim source, such as macro
invocations, use `nativeNim` blocks or register a declaration with its producer
symbol. Binny projects a registered declaration through every facade that
exports that symbol:

```nim
import binny/native_dynlib/declarations

nativeNim("plugin/bindings/app"):
  shared:
    template activeWindowTitle*(): string = getTitle(activeWindow())

let messageContract* = "message"
registerPublicNativeNim(messageContract, Message):
  template heading*(message: Message): string = message.title
```

`excludeDeclarations` leaves out a registered declaration by `name`, optional
`source` and optional `bindingModule`. Use `writeNativeBindings` when selected
declarations have private prerequisites.

### Default arguments

Generated procedures and iterators keep portable defaults such as numbers,
strings, `nil`, empty arrays and sequences, empty object constructors, enum
members, sets and conversions. A default can call a selected library procedure,
and Binny binds the exact overload and checks bridged exceptions when needed.
Calls with the callee's own defaults keep the compiler-filled arguments when
every argument can be rendered; otherwise the enclosing default is omitted.
When a default names a constant or function from a module consumers can
compile, allow it with `defaultImports`:

```json
{
  "defaultImports": [
    {"name": "initDuration", "source": "$pkg/times.nim", "module": "std/times"}
  ]
}
```

Consumers pass an argument explicitly when Binny cannot reconstruct its default.

### Exceptions

Selected procedures that can raise bridge their `CatchableError` across the
separate runtimes. Generated producer code catches the exception, and the
binding re-raises it in the consumer with its type and message. Build both sides
with goto exceptions, ARC and the C allocator:

```nim
nativeBuild.nimArgs = @["--exceptions:goto", "--mm:arc", "-d:useMalloc"]
```

Non-raising procedures stay direct imports. Raising iterators need the normal C
backend. ORC, callback exceptions, `Defect` and panics are not bridged. Define
`features.binny.forbidExceptions` to reject every selected procedure whose
resolved exception effects are not empty, and state `{.raises: [].}` on
procedures known not to raise.

## Compatibility

The generated bindings refuse to run against an incompatible library:

- Both sides must use the same Nim version, `-d:useMalloc`, and matching memory
  manager, threads, ARC debugging and vtable settings. The bindings check this
  at compile time and again when the library loads.
- Type sizes and alignment, opaque and shared payload sizes, the runtime type
  identity of subclassable types, and stand-in field layouts are compared with
  the loaded library at startup.
- Subclassable types reject `nim ic` and `nim cpp` consumers.

This is a Nim ABI between compatible builds, not a stable C ABI. Rebuild the
library and regenerate its bindings together after changing the producer, the
compiler or its dependencies, and generate bindings for each target platform.

## Other binary tooling

Binny also contains lower-level binary inspection and stack-walking modules:

- ELF metadata and symbol parsing (`binny/elfparser`).
- DWARF parsing, call-frame information, line tables and symbolization
  (`binny/dwarf`, a work in progress).
- SFrame types, encoding, decoding and stack walking, with AMD64 and AArch64
  coverage (`binny/sframe`), plus a DWARF-to-SFrame converter. Runnable
  stack-walking demos live in [examples/stack_frames](examples/stack_frames).
- Nim symbol demangling (`binny/demangler`).

## Build and test

```sh
atlas install --feature:test
nim c binny.nim
atlas-run tests                  # every tests/t*.nim, in parallel
atlas-run tests native_dynlib    # only matching tests
```

`nim test` runs tests one at a time. CI uses Nim 2.4.4 to build the
aggregate module, test binding generation and run the native dynamic-library
example on Linux, macOS and Windows.
