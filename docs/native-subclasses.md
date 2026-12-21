# Shared native class hierarchies

## Stand-in declarations

Mark a producer's `ref object` type as a stand-in to let consumers subclass it
without compiling, splitting or otherwise changing the module that declares it:

```json
{
  "typeImports": [
    {"name": "View", "source": "$pkg/myapi/views.nim", "standIn": true}
  ]
}
```

Binny writes a replacement module beside the bindings, for example
`myapi_abi_standins/0/views.nim`. Consumers compile the replacement and never
the producer's `views.nim`. Nim's `of` checks compare a token derived from
the type and module names, the Nim package and the declaring file path. The
replacement keeps the module file name and package, and its declarations
report the producer's path, so the producer and consumer agree on each
type's identity. Producer objects returned to the consumer keep their
original type, and the producer recognizes consumer subclasses as its own.

Nim takes a module's package from the nearest `.nimble` file, so Binny puts a
marker named after the producer package, such as `myapi.nimble`, beside each
replacement. The generated modules import the replacements by relative path.
You can therefore ship the bindings with the library and place them in any
directory, including inside the consumer's package. The replacements still
record the producer's source path, which the consumer does not need.

The replacement contains the type, not its fields' implementation:

- Exported fields remain real fields at their producer offsets when the
  bindings can spell their types: built-in types, types selected in
  `typeImports`, other stand-ins, and containers of these. Consumers read,
  assign and construct them directly. Defaults carry over when they are
  built from literals (including typed ones such as `7'u8`), `nil`, enum
  members, sets and conversions of types the bindings can spell, or
  constants and calls selected in `defaultImports`.
- Enums those fields use that are not selected in `typeImports`, such as a
  `set[TableViewOption]` field's element, move to a generated
  `binnyStandInEnums` module shared by the stand-ins and the bindings. A
  named set or sequence of them, such as `Traits = set[Trait]`, moves too.
- Private fields, and exported fields of other types, become padding. Use
  the producer's procedures to read or change them, as a native consumer
  would for private fields. Types only that storage uses, such as a private
  subclass kept in a private table, stay in the library.
- Destroying an object runs the producer's destructor for its stand-in
  part. Consumer subclasses add their own fields after it.
- A field default the replacement cannot reproduce stops generation: a
  default on a private field, on a field in a `when` or `case` section
  (including a `case` discriminator), or one that is another expression.
  Consumer-built objects would otherwise skip it. Set such values in a
  producer constructor or initializer instead.

When the library loads, the replacement compares the library's payload sizes,
alignment and mirrored field offsets and sizes with its own declarations. A
library rebuilt with a different layout stops the consumer with a message to
regenerate the bindings, before any object crosses the boundary.

Public `ref object` descendants used by the producer become stand-ins too,
including those that inherit through a type alias. This lets consumers use
`Button(view)` and `ref object of Button` without a configuration entry.
A descendant with a private intermediate base becomes an opaque reference.
The same applies when its module supplies other imported records that a
replacement would hide. Public descendants of an opaque type used by the
producer are inferred as opaque. Explicit `opaqueTypes` and `typeImports`
entries keep their configured treatment.
Enums selected from the same module move into the replacement with their
size and custom `$` strings. Other
imports from that module would compile the producer source again, so Binny
reports them; select them as stand-ins or opaque types, or move them.

A stand-in's base must be `RootObj`, another stand-in, or a subclassable
type import. The bindings must be written inside the producer's Nim package
(the directory tree of its `.nimble` file), because the package name is part
of the identity. Binny reads payload sizes and field offsets from the built
library while generating the bindings, so the library must exist then, and
the generated modules contain the absolute path of the producer's source.
Use `writeNativeBindings`; a single generated module cannot hold the
replacements. When `module` is omitted from a type import, Binny infers it
from a `$pkg/` or plain relative `.nim` source.

The ABI checks and backend limits below apply to stand-ins too.

## Named native pointer handles

For declarations such as `Layer* = ptr object of Base`, Binny preserves the
named pointer rather than reconstructing the anonymous object. If its module
is outside the producer source root, available through the recorded compiler
search paths, and not replaced by a stand-in, the bindings import `Layer` from
that module. Consumers need the same dependency and build options; they can
import the module to name the type and use its original fields and inheritance.
An explicit `typeImports` entry takes precedence.

Otherwise Binny emits `Layer* = ptr object` as an opaque pointer-sized handle.
Pass it back to producer routines or compare it with `nil`; its payload fields
and base-class conversions are unavailable. Binny does not allocate or manage
the pointed-to object. Both wildcard and explicit routine selections support
these handles without traversing the anonymous payload's layout.

## Shared declaration modules

A consumer can also define a real Nim subtype of a producer's reference type when
both compile the *same declaration module*. Put the full base object declaration
in a small module distributed to both sides; it can contain private fields. The
producer's implementation and concrete widgets remain in the library. Configure
an import for each base that clients may subclass:

```json
{
  "typeImports": [
    {"name": "View", "source": "types.nim", "module": "myapi/types", "subclassable": true}
  ],
  "opaqueTypes": [{"name": "Button", "source": "widgets.nim"}]
}
```

The producer and consumer must resolve `myapi/types` to the same declaration,
including its package and module identity, and use compatible compile-time
options and dependencies. Identical files copied into different source trees
can have different Nim runtime identities. To share the hierarchy across
independent installs, use `binnyDeclaredIn` around the declarations in the
shared module and give both builds the same absolute identity path.

```nim
import binny/native_dynlib/typeidentity

binnyDeclaredIn("/native-abi/myapi/types.nim"):
  type View* = ref object of RootObj
```

The identity path can be virtual. Keep the module and package names the same
and pin the source identity of every shared ancestor whose path can vary. Use
`binnyNamedTypesDeclaredIn` with a list of type names when only some declarations
in a mutually recursive type section are shared. For
an existing binary, pin the consumer declarations to the paths used to build
that binary. This preserves normal `of` checks and checked conversions on both
sides of the library, including for consumer-defined subclasses. A pointer cast
leaves the runtime type metadata attached to the object.

Any types in the shared object's fields must also be available to the consumer.
For example, a declaration module that uses renderer types still requires the
renderer dependencies in both builds.
A generated `opaqueTypes` reference is a handle, not an inheritable Nim class;
select the actual shared base with `typeImports` instead.

Binny imports public descendants declared in the base's module through the
same import path. A consumer therefore sees the producer's original type when
it checks a returned object with `of`. For a descendant declared in another
module, select its declaration in `typeImports` if consumers have the source,
or select its reference in `opaqueTypes` to keep its implementation private.
An explicit child selector takes precedence. For a generic base, give each
shared specialization an exported name such as `IntView* = View[int]` and
select that name with `subclassable`.

Consumers can declare `type MyView = ref object of View` and use ordinary Nim
upcasts, `of`, and checked downcasts between shared or consumer-defined types.
An opaque producer descendant implicitly converts to its shared base. Given
`view: View`, `view of Button` checks the producer's runtime type, and
`toOpaque(view, Button)` returns the opaque reference after a checked downcast
(or raises `ObjectConversionDefect`). A nil base converts to a nil handle.
This preserves the actual object's dynamic destructor, including inherited and
derived managed fields, even if the final reference is released by the other
image. The library and consumer code must stay loaded while their objects exist.

## Virtual methods across images

Nim's default method dispatch is built separately in each image. An override
in the consumer may work in consumer code while a producer call still dispatches
to the base method. For cross-image dispatch, explicitly compile both images
with `--experimental:vtables` and share the base method declarations. At load
time the bindings compare the dispatch mode and the byte offset of the virtual
method table in each image's compiler-generated type metadata. For example,
`-d:nimTypeNames` can shift that offset. Both images also need the same method
declarations in the same slots. Exercise a producer call to a consumer
override when validating the shared protocol.

Use `nim c` for both producer and consumer. Subclassable bindings reject
`nim ic` and `nim cpp` consumers at compile time. Nim 2.4.2's incremental
backend can collide loader symbols across modules, and its C++ backend uses a
different representation for the virtual method table.

Use the normal C backend with matching Nim versions, ARC or atomic ARC (not
ORC), allocator (`-d:useMalloc`), thread, vtable and ARC settings on both sides.
Generated bindings compare the producer and consumer ABI settings and shared
base payload size and alignment and the compiler's inheritance type identity
at load time. A mismatch fails before application code passes objects across the
boundary. These checks do not establish field-by-field layout identity or
detect all incompatible build flags; distributing one declaration module and matching build configurations is essential. This is
a Nim ABI between compatible builds, not a stable C ABI.
