import re
import subprocess
import sys

BIN = r"D:\HarmonySDK\sdk\default\10\native\llvm\bin\llvm-profdata.exe"

# Default checks track the real run-map/business workload, not the earlier
# startup-only FormatIntAsDecimal or ComputeShader configuration regressions.
ENGINE_KEYWORDS = [
    "SkinVertices",
    "BatchRendererGroup",
]
MANAGED_KEYWORDS = [
    "Dictionary_2_",
    "List_1_",
]

if len(sys.argv) < 2:
    print("usage: afdo_coverage.py <profile.afdo> [keyword ...]")
    sys.exit(1)
AFDO = sys.argv[1]
if len(sys.argv) > 2:
    keywords = sys.argv[2:]
else:
    basename = AFDO.replace("\\", "/").rsplit("/", 1)[-1].lower()
    if "il2cpp" in basename:
        keywords = MANAGED_KEYWORDS
    elif "unity" in basename:
        keywords = ENGINE_KEYWORDS
    else:
        keywords = ENGINE_KEYWORDS + MANAGED_KEYWORDS

out = subprocess.check_output([BIN, "show", "--sample", AFDO],
                              text=True, errors="replace")

funcs = []
for m in re.finditer(r"Function: (.+?): (\d+), \d+, \d+ sampled lines", out):
    funcs.append((m.group(1), int(m.group(2))))

funcs.sort(key=lambda x: -x[1])
total_funcs = len(funcs)
total_samples = sum(c for _, c in funcs)

print(f"=== {AFDO} ===")
print(f"=== afdo overview: {total_funcs} functions with samples, total {total_samples} samples ===\n")

print("=== Top 30 hot functions (by sample count) ===")
for name, cnt in funcs[:30]:
    short = name if len(name) <= 110 else "..." + name[-107:]
    print(f"{cnt:>9}  {short}")

print("\n=== run-map/business function coverage ===")
if len(sys.argv) > 2:
    print("(using custom command-line keywords)")
for kw in keywords:
    hits = [(n, c) for (n, c) in funcs if kw in n]
    if hits:
        hits.sort(key=lambda x: -x[1])
        top = hits[0]
        topname = top[0] if len(top[0]) <= 90 else "..." + top[0][-87:]
        print(f"  {kw:<28} {len(hits):>3} funcs  top={top[1]:>7}  {topname}")
    else:
        print(f"  {kw:<28} NOT SAMPLED")
