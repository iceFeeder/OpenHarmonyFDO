#!/usr/bin/env bash
# Convert one DSO's AutoFDO text profile with its own matching symbols.
set -uo pipefail

if [[ $# -ne 4 ]]; then
    echo "usage: run_text2afdo.sh <symbols.so> <input.txt> <output.afdo> <create_llvm_prof>" >&2
    exit 2
fi

BIN=$1
TXT=$2
OUT=$3
TOOL=$4
TOOL_DIR=$(cd "$(dirname "$TOOL")" && pwd)
# Support relocating the AutoFDO runtime into the WSL root filesystem.
# The first three directories cover propeller proto libs, glog and LLVM libs.
export LD_LIBRARY_PATH="$TOOL_DIR:$TOOL_DIR/third_party/glog:$TOOL_DIR/third_party/llvm-project/llvm/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

if [[ ! -f "$BIN" ]]; then
    echo "symbols file not found: $BIN" >&2
    exit 2
fi
if [[ ! -f "$TXT" ]]; then
    echo "text profile not found: $TXT" >&2
    exit 2
fi
if [[ ! -x "$TOOL" ]]; then
    echo "create_llvm_prof not executable: $TOOL" >&2
    exit 2
fi

mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"

echo "=== create_llvm_prof: $TXT -> $OUT ==="
OUTPUT=$("$TOOL" \
    --binary="$BIN" \
    --profile="$TXT" \
    --profiler=text \
    --use_lbr=false \
    --format=extbinary \
    --out="$OUT" 2>&1)
STATUS=$?
printf '%s\n' "$OUTPUT" | tail -25

if [[ $STATUS -ne 0 ]]; then
    echo "create_llvm_prof exit code: $STATUS" >&2
    exit "$STATUS"
fi
if grep -q "Got an empty profile map" <<< "$OUTPUT"; then
    echo "create_llvm_prof produced an empty profile map" >&2
    echo "check the corrected per-DSO input addresses and ensure --binary has DWARF .debug_info/.debug_line; .symtab alone is insufficient" >&2
    exit 3
fi
if [[ ! -s "$OUT" ]]; then
    echo "afdo output was not created or is empty: $OUT" >&2
    exit 4
fi
ls -l "$OUT"
