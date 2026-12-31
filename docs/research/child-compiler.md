# Research: a child Nim compiler for one-pass dynlib builds

Question: could Binny build its own compiler driver from the Nim compiler
sources, so that checking the producer, choosing the exports, generating C,
linking the dynlib and writing bindings happen in one process?

Short answer: yes, but most of the speedup does not need one. A stock `nim c`
pass can generate the export root in the middle of compilation. A prototype of
that cut the C backend's rebuild from two or three compiler passes to one,
with identical output. A custom driver would save about another 1 to 2 seconds
per build in the measured example. It also costs a ~28 s compiler build per
Nim install and ties Binny to unstable compiler internals.

Measured on FreeBSD 15.1, 16 cores, Nim 2.4.4, December 2026.

## Where the time goes today

`buildNativeDynlib` (`binny/native_dynlib/build.nim`) runs these steps for the
C backend:

1. `nim c -d:nimBetterRun tools/native_dynlib.nim`. Builds the tool, or checks
   that it is current.
2. `nim c --genBif:on --compileOnly producer.nim`. Type-checks everything,
   writes BIF and C.
3. `nim dump`. Records library paths.
4. `native_dynlib prepare`. Reads the BIF and writes `binny_native_root.nim`.
5. `nim c -f --noLinking binny_native_root.nim`. Type-checks everything a
   second time and recompiles every C file.
6. `native_dynlib exports`, `ar`, `promote` and `link`.

`generateNativeDynlibBindings` then repeats step 1 in a new NimScript session
and runs `native_dynlib bindings`.

The "heavy" example is `examples/nim_native_dynlib` with about 75 extra
standard library imports, so that type-checking costs more than process
startup. Times are wall-clock seconds for `buildProducer` followed by
`generateBindings`:

| Scenario | Total | Tool build/check | Producer pass | Root pass | `nim dump` | prepare + exports + bindings |
|---|---|---|---|---|---|---|
| C, cold | 17.7 | 8.4 + 0.4 | 2.8 | 3.4 | 0.4 | 0.3 + 0.3 + 0.7 |
| C, unchanged | 9.6 | 0.4 + 0.4 | 2.8 | 3.3 | 0.4 | 0.3 + 0.3 + 0.7 |
| C, unchanged, `reusePreparedRoot` | 6.4 | 0.4 + 0.4 | – | 2.8 | 0.4 | 0.3 + 0.3 + 0.7 |
| C, new export, `reusePreparedRoot` (`buildProducer` only) | 11.2 | 0.4 | 2.8 | 2.8 + 3.3 | 0.4 | 0.6 + 0.3 |
| IC, cold | 18.3 | 8.5 + 0.4 | 4.8 | 2.4 | 0.4 | 0.1 + 0.2 + 0.6 |
| IC, unchanged | 3.1 | 0.4 + 0.4 | 0.06 | 0.07 | 0.4 | 0.1 + 0.2 + 0.6 |
| IC, new private proc | 4.1 | 0.4 + 0.4 | 0.6 | 0.5 | 0.4 | 0.1 + 0.2 + 0.6 |

About 1 s of each total is NimScript startup for the two tasks.

Observations:

- **C backend:** every build type-checks the whole program twice. The root
  pass's `-f` recompiles all C files even when nothing changed.
  `reusePreparedRoot` skips the first pass only when the export set is
  unchanged. When it changes, the build runs three passes (11.2 s).
- **IC backend:** unchanged rebuilds already spend only about 0.1 s in the
  compiler. The rest is fixed overhead: two tool checks (0.7 s), `nim dump`
  (0.4 s), BIF reads (0.8 s) and NimScript startup (1 s).
- **Small example:** the stock example shows the same pattern. Its unchanged
  C rebuild takes 4.6 s and its unchanged IC rebuild 2.4 s, almost all
  overhead.

## What the compiler offers a custom driver

This summarizes a read of Nim 2.4.4's `compiler/` sources. File references are
relative to that directory.

- **Driving a build:** `commandCompileToC` (`main.nim:157-199`) is private,
  but every step it calls is exported: `setPipeLinePass`,
  `compilePipelineProject`, `cgenWriteModules` and `callCCompiler`. A driver
  can repeat those ~20 lines and insert its own step between
  `compilePipelineProject` and `cgenWriteModules`. That is the only clean
  hook. `PipelinePass` is a closed enum.
- **Generating routines late:** code generation runs per module during
  checking, but no C is written until `cgenWriteModules`. A routine requested
  later is generated into its owning module (`findPendingModule`,
  `cgen.nim:85-105`; `requestProcDef*`, `cgen.nim:2346`). The compiler
  generates method dispatchers this way after the main module closes. A
  driver could preset a routine's C name and `sfExportc` before requesting it.
  That would replace Binny's archive rename step, but only for routines that
  nothing has referenced yet.
- **C cache:** `shouldRecompile` (`cgen.nim:3365`) skips a C file whose text
  is unchanged and whose object is newer. One pass without `-f` therefore
  recompiles only changed modules.
- **Incremental builds:** `nim ic` is multi-process by design. It runs
  `nifler`, then `nim m` per module, then backend stages through nifmake
  (`deps.nim`, `nifbackend.nim`), and never has the whole program in one
  graph. A custom driver would only replace Binny's tool process there.
- **Costs and risks:**
  - Building the compiler as a library took 28 s cold (2 min 46 s CPU). The
    binary is 11.7 MB. It must be rebuilt whenever the user's compiler
    changes.
  - This "2.4.4" is a development snapshot (nifmake, `--genBif`,
    `spawnCodegen`), so the internal APIs will move.
  - Errors call `quit`, and some state is process-global, so plan on one
    build per process.
  - The driver must set `prefixDir` and `libpath` itself. Otherwise it takes
    `lib/` from whichever `nim` is on `PATH`.
  - `nim c`'s default `optSpawnCodegen` re-executes the current binary, which
    would be the driver.

### Reaching or replacing compiler internals

Both mechanisms below only apply to a driver built from the compiler sources.
Neither can change the stock `nim` that compiles the producer today.

- **Private procs: `import m {.all.}`.** `import "$nim"/compiler/main {.all.}`
  and `import "$nim"/compiler/extccomp {.all.}` make `commandCompileToC` and
  `getLinkCmd` visible to the driver, with no copied files. Checked with
  `nim check` and the defines from `compiler/nim.cfg`.
- **Changed behavior: `patchFile`.** `patchFile("compiler", "pipelines",
  "patched/pipelines")` in the driver's `config.nims` replaces the module for
  every importer, including the compiler's own modules. Overrides are keyed
  `<package>_<module>` (`options.nim:1166`, `scriptconfig.nim:173`), and
  `compiler/compiler.nimble` names the package. In a check of
  `import "$nim"/compiler/[main, pipelines]`, the patched file was the only
  `pipelines.nim` processed. Caveats:
  - `patchFile` replaces whole files, not single procs. Each patched module
    must be re-synced with every compiler update; `pipelines.nim` is 865
    lines.
  - A copy outside `compiler/` cannot resolve the original's sibling imports
    (`import sem, cgen, ...`, `../dist/...`). They must be rewritten to
    `"$nim"/compiler/sem` and so on. A 28-line script did this for
    `pipelines.nim`.
  - Use it for behavior the compiler lacks, such as a callback when each
    module closes (`finishPipelineModule`) or errors that don't `quit`. The
    sem-to-cgen hook Binny needs does not require it, because the driver can
    repeat `commandCompileToC`'s steps.

Together they keep a driver's fork small: `{.all.}` for access, and a
patched module only where behavior must change. That lowers a driver's
maintenance cost, but not its build cost or its dependence on unstable
internals.

## Prototype: one pass with stock `nim c`

`--genBif` writes each module's BIF when that module finishes, and an
imported module finishes before its importer continues. So a root module can
import the producer and then run Binny's existing `prepare` at compile time:

```nim
import std/macros
import "/path/to/producer"

macro binnySinglePassRoot(): untyped =
  let (output, code) = gorgeEx(
    "native_dynlib prepare <cache> <sourceRoot> <producer.nim> <cache>/root_body.nim " &
    "--config:<exports.json> --c-build-manifest:<cache>/native_backend.json " &
    "> /dev/null && cat <cache>/root_body.nim")
  if code != 0:
    error("Binny prepare failed:\n" & output)
  result = parseStmt(output)

binnySinglePassRoot()
```

The build becomes: delete the cache's `*.s.bif`, run one
`nim c --genBif:on --app:staticlib --noLinking` on this root without `-f`,
then run the existing `exports`, `ar`, `promote` and `link` steps.

On the heavy example with the C backend, the output matched the normal build
exactly: the generated root, the export list, the dynamic symbol table and
the consumer's output.

| Scenario | Today | One pass |
|---|---|---|
| Unchanged (compiler passes + prepare) | 6.4 s (3.2 s with `reusePreparedRoot`) | 3.1 s |
| All C files recompiled | 6.4 s | 3.6 s |
| New export, `reusePreparedRoot` | 9.5 s (3 passes) | 3.1 s |
| C files recompiled, unchanged build | all (`-f`) | none |
| C files recompiled, after editing an exported proc | all | the edited module only |

Work needed before this can replace the two-pass build:

- **Cold builds:** `prepare` requires an existing C build manifest. It only
  uses it for the `nimbase.h` directory, which the macro can pass in with
  `querySetting(libPath)`, and for the manifest's path, which is known before
  compiling. With those two changes, `reusePreparedRoot`'s snapshot and
  validation would no longer be needed for the C backend.
- **Incremental backend:** not yet tried. IC caches the root's semantic
  result and does not track `gorgeEx` output. The root's source must change
  whenever the export configuration does, for example by embedding its hash.
  `prepare` also reads `.c.nif` files from the previous IC build.
- **Process overhead (independent of the above):** two cheap wins. Key the
  tool check on a stamp instead of running `nim c -d:nimBetterRun` each
  session (0.4 s, twice). Reuse `nim dump` output while its inputs are
  unchanged (0.4 s).

## Recommendation

1. **One-pass build for the C backend,** as prototyped. Implemented in
   `buildNativeDynlib` on this branch. It removes a full
   type-check pass and the forced C rebuild with stock Nim and existing Binny
   code.
2. **Trim the fixed overhead** (tool check, `nim dump`, the second NimScript
   session for bindings). These dominate unchanged IC rebuilds.
3. **Revisit a custom driver only if BIF I/O shows up at scale.** It would
   find exports in memory instead of writing and rereading BIF, and could
   write bindings in the same run. In the heavy example that is at most about
   1.3 s (prepare, exports and bindings) plus 0.4 s for `nim dump`. Measure a
   large producer such as NimKit (788 modules) first.
