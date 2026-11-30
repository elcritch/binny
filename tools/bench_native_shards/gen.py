#!/usr/bin/env python3
"""Generate a synthetic Binny producer with many projected declarations.

usage: gen.py OUTDIR MODULES CONTRACTS_PER_MODULE PROCS_PER_MODULE TEMPLATES_PER_MODULE

Each module gets a facade, and an umbrella facade covers them all. Each
contract is a registered declaration shaped like a sigils ``protocol(...)``
expansion: a global built from shared object types plus a few routines.
"""
import json, os, sys

here = os.path.dirname(os.path.abspath(__file__))
binny = os.path.dirname(os.path.dirname(here))
out = os.path.abspath(sys.argv[1])
nmod, ncon, nproc, ntpl = map(int, sys.argv[2:6])
app = os.path.join(out, "application")
shared = os.path.join(out, "shared")
os.makedirs(app, exist_ok=True)
os.makedirs(shared, exist_ok=True)
with open(os.path.join(here, "protos.nim")) as src:
    open(os.path.join(shared, "protos.nim"), "w").write(src.read())

modules = [f"mod{i}" for i in range(nmod)]
for i, m in enumerate(modules):
    s = ["import binny/native_dynlib/declarations", "import protos", "export protos", ""]
    s += [f"type Item{i}* = object", "  value*: int", ""]
    for p in range(nproc):
        s += [f"proc op{i}_{p}*(x: int): int = x * {p + 1} + {i}", ""]
    for t in range(ntpl):
        s += [f"template tpl{i}_{t}*(x: int): int = op{i}_0(x) + {t}", ""]
    for c in range(ncon):
        reqs = ", ".join(
            f'req("m{k}", "(x: int): int", @["x"], {"true" if k % 2 else "false"})'
            for k in range(6))
        s += [f'let contract{i}_{c}* = "c{i}_{c}"',
              f"registerPublicNativeNim(contract{i}_{c}):",
              "  import protos",
              f"  let proto{i}_{c}* = initProtocol([{reqs}],",
              f'    [signal("changed{c}", "()")], [slot("update{c}", "(v: int)")])',
              f'  proc protoName{i}_{c}*(): string = proto{i}_{c}.requirements[0].name & "{i}"',
              f"  proc protoCall{i}_{c}*(x: int): int = op{i}_0(x) + proto{i}_{c}.lookup.len",
              f"  template protoTpl{i}_{c}*(x: int): int = protoCall{i}_{c}(x) * 2",
              ""]
    open(os.path.join(app, m + ".nim"), "w").write("\n".join(s))

open(os.path.join(app, "producer.nim"), "w").write(
    "import " + ", ".join(modules) + "\nexport " + ", ".join(modules) + "\n")

cfg = {
    "includeProcs": [{"source": m + ".nim", "name": "*"} for m in modules],
    "includeTemplates": [{"source": m + ".nim", "name": "tpl*"} for m in modules],
    "bindingModules": {f"facades/{m}": [m + ".nim"] for m in modules} |
                      {"facades/umbrella": ["producer.nim"]},
}
json.dump(cfg, open(os.path.join(out, "exports.json"), "w"), indent=2)

open(os.path.join(out, "config.nims"), "w").write(f'''
import binny/native_dynlib/build
import std/os
let fixture = currentSourcePath.parentDir
var config = initNativeDynlibBuildConfig(
  fixture / "application/producer.nim", "libbench",
  buildRoot = fixture / "cache",
  bindingsPath = fixture / "bench_abi.nim",
  exportConfigPath = fixture / "exports.json",
)
config.nimArgs = @["--mm:arc", "-d:useMalloc", "--noNimblePath",
  "--path:" & fixture / "application", "--path:" & fixture / "shared",
  "--path:{binny}"]
task producer, "Build the synthetic library and bindings":
  config.buildNativeDynlibAndBindings()
''')
open(os.path.join(out, "nim.cfg"), "w").write(f'--path:"{binny}"\n')

c = ["import facades/umbrella", "var total = 0"]
for i in range(nmod):
    if ntpl:
        c.append(f"total += op{i}_0(1) + tpl{i}_0(2)")
    if ncon:
        c.append(f"total += protoCall{i}_0(3) + protoName{i}_0().len")
c.append("echo total")
open(os.path.join(out, "consumer.nim"), "w").write("\n".join(c) + "\n")
