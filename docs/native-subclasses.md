# Shared native class hierarchies

A consumer can define a real Nim subtype of a producer's reference type when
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
can have different Nim runtime identities; use a shared source location or an
installation that produces matching Nim identities. Any types in its fields
must also be available to the consumer. A declaration module containing renderer dependencies therefore still
requires those dependencies: Binny does not invent a hidden inheritable layout.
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
