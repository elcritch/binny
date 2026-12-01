#!/bin/zsh
# Measures how generated binding modules affect consumer compile time.
#
# usage: bench.sh OUTDIR [MODULES CONTRACTS PROCS TEMPLATES] [-- nim-flags...]
#
# Generates a synthetic producer in OUTDIR (default 20 8 10 2), builds the
# library and bindings, then reports for the consumer:
#   c_files   generated C files
#   cold      wall time with an empty nimcache
#   warm      wall time after touching consumer.nim
#   nim_only  Nim front end and C generation (median of 3, --compileOnly)
#   c_cpu     serial CPU time to compile every C file (what fewer cores pay)
set -e
here=${0:A:h}
out=${1:A}; shift
sizes=(20 8 10 2)
if [[ $# -ge 4 && $1 != -- ]]; then sizes=($1 $2 $3 $4); shift 4; fi
[[ ${1:-} == -- ]] && shift
python3 $here/gen.py $out $sizes
(cd $out && nim producer >$out/producer.log 2>&1) || { tail -30 $out/producer.log; exit 1 }
echo "generated modules: $(ls $out/bench_abi_parts | wc -l | tr -d ' ')" \
  "($(ls $out/bench_abi_parts | grep -c publicDeclarations) declaration modules)"

cache=$out/consumer-cache
flags=(--hints:off --warnings:off --mm:arc -d:useMalloc --noNimblePath
  --path:$out --path:$out/shared --nimcache:$cache --out:$out/consumer "$@")
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time' }
build() {
  local t0=$(now)
  nim c $flags "${@}" $out/consumer.nim >/dev/null 2>$out/consumer.log ||
    { cat $out/consumer.log; exit 1 }
  local t1=$(now)
  echo $(( t1 - t0 ))
}

rm -rf $cache
cold=$(build)
echo "# touch" >> $out/consumer.nim
warm=$(build)
sed -i.bak '$d' $out/consumer.nim && rm -f $out/consumer.nim.bak
$out/consumer >/dev/null

times=()
for i in 1 2 3; do
  rm -rf $cache
  times+=$(build --compileOnly:on)
done
nim_only=$(printf "%s\n" $times | sort -n | sed -n 2p)

rm -rf $cache
build >/dev/null
python3 - $cache $cold $warm $nim_only <<'EOF'
import glob, json, os, subprocess, sys, time
cache, cold, warm, nim_only = sys.argv[1], *map(float, sys.argv[2:5])
manifest = json.load(open(glob.glob(os.path.join(cache, "*.json"))[0]))
os.chdir(cache)
start = time.time()
for _, command in manifest["compile"]:
    subprocess.run(command, shell=True, check=True)
c_cpu = time.time() - start
print(f"c_files={len(manifest['compile'])} cold={cold:.2f}s warm={warm:.2f}s "
      f"nim_only={nim_only:.2f}s c_cpu={c_cpu:.2f}s")
EOF
