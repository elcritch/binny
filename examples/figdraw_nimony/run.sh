#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 FIGDRAW_CHECKOUT" >&2
  exit 1
fi

example_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
binny_dir=$(CDPATH= cd -- "$example_dir/../.." && pwd)
cd "$1"
mkdir -p .nimcache
build_dir=$(mktemp -d "$PWD/.nimcache/binny-nimony.XXXXXX")
printf 'Build directory: %s\n' "$build_dir"
case $(uname -s) in
  Darwin) library="$build_dir/libfigdraw_nimony.dylib" ;;
  MINGW*|MSYS*|CYGWIN*) library="$build_dir/figdraw_nimony.dll" ;;
  *) library="$build_dir/libfigdraw_nimony.so" ;;
esac
cp "$example_dir/producer.nim" "$build_dir/producer.nim"
"${NIM:-nim}" c -d:release --app:lib --mm:arc --nimMainPrefix:binnyFigDraw_ --path:"$binny_dir" --path:src \
  --nimcache:"$build_dir/nim2" --out:"$library" \
  -d:bindings:"$build_dir/figdraw_nimony.nim" -d:library:"$library" \
  "$build_dir/producer.nim"
"${NIMONY:-nimony}" c --nimcache:"$build_dir/nimony" --path:"$build_dir" \
  --out:"$build_dir/render_tree" "$example_dir/consumer.nim"
"$build_dir/render_tree"
