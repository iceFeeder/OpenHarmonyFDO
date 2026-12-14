import argparse
import bisect
import os
import re
import struct
import sys
from collections import Counter

# create_llvm_prof converts each text input address with:
#     static_vaddr = input + symbol_exec_vaddr - symbol_exec_offset
# The desired static address for an ET_DYN runtime sample is:
#     static_vaddr = ip - load_base
#                  = (ip - exec_map_start) + align_down(symbol_exec_vaddr)
# Therefore the required AutoFDO input is:
#     input = ip - exec_map_start + align_down(symbol_exec_vaddr)
#             - (symbol_exec_vaddr - symbol_exec_offset)
#
# For an ordinary unstripped ELF this reduces to the original file offset:
#     input = ip - exec_map_start + runtime_pgoff
# Split-symbol files rewrite LOAD offsets, so using runtime_pgoff directly would
# shift symbolization and attribute samples to unrelated functions.

DSOS = {
    "libunity": "libunity.so",
    "libil2cpp": "libil2cpp.so",
}


def read_exec_load(path):
    """Return (p_offset, p_vaddr, p_align) for the executable ELF64 PT_LOAD."""
    with open(path, "rb") as f:
        ident = f.read(16)
        if len(ident) != 16 or ident[:4] != b"\x7fELF":
            raise ValueError(f"not an ELF file: {path}")
        if ident[4] != 2 or ident[5] != 1:
            raise ValueError(f"only little-endian ELF64 is supported: {path}")
        header = f.read(48)
        fields = struct.unpack("<HHIQQQIHHHHHH", header)
        phoff = fields[4]
        phentsize = fields[8]
        phnum = fields[9]
        if phentsize < 56:
            raise ValueError(f"invalid ELF program header size: {path}")
        for index in range(phnum):
            f.seek(phoff + index * phentsize)
            data = f.read(56)
            if len(data) != 56:
                raise ValueError(f"truncated ELF program headers: {path}")
            p_type, p_flags, p_offset, p_vaddr, _, _, _, p_align = struct.unpack(
                "<IIQQQQQQ", data)
            if p_type == 1 and (p_flags & 1):  # PT_LOAD, PF_X
                return p_offset, p_vaddr, p_align
    raise ValueError(f"no executable PT_LOAD segment: {path}")


def parse_exec_segments(path, pid_filter):
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()

    mappings = []
    seen = set()
    blocks = re.split(r"(?=record mmap2:)", text)
    for block in blocks:
        if not block.startswith("record mmap2:"):
            continue
        addr_match = re.search(
            r"\baddr (0x[0-9a-fA-F]+), len (0x[0-9a-fA-F]+)", block)
        pgoff_match = re.search(r"\bpgoff (0x[0-9a-fA-F]+)", block)
        prot_match = re.search(r"\bprot (\d+)", block)
        file_match = re.search(r"\bfilename (\S+)", block)
        pid_match = re.search(r"\bpid (\d+)", block)
        if not (addr_match and pgoff_match and prot_match and file_match and pid_match):
            continue

        pid = int(pid_match.group(1))
        if pid_filter and pid != pid_filter:
            continue
        prot = int(prot_match.group(1))
        if not (prot & 4):  # PROT_EXEC
            continue

        filename = file_match.group(1)
        dso_key = next(
            (key for key, basename in DSOS.items()
             if filename == basename or filename.endswith("/" + basename)),
            None,
        )
        if dso_key is None:
            continue

        start = int(addr_match.group(1), 16)
        length = int(addr_match.group(2), 16)
        pgoff = int(pgoff_match.group(1), 16)
        identity = (pid, dso_key, start, length, pgoff)
        if identity in seen:
            continue
        seen.add(identity)
        mappings.append({
            "pid": pid,
            "dso": dso_key,
            "start": start,
            "end": start + length,
            "pgoff": pgoff,
        })

    if not mappings:
        raise ValueError(
            "no matching libunity.so/libil2cpp.so executable mmap2 records")

    mappings.sort(key=lambda m: (m["start"], m["end"], m["dso"]))
    for previous, current in zip(mappings, mappings[1:]):
        if current["start"] < previous["end"]:
            raise ValueError(
                "overlapping executable mappings found; use --pid with an IP file "
                "pre-filtered to the same process, and --no-inherit for future captures")
    return mappings


def write_afdo_text(path, counts):
    # range_count(0), address_count, <input_address>:<count>, branch_count(0)
    with open(path, "w", encoding="utf-8") as f:
        f.write("0\n")
        f.write(f"{len(counts)}\n")
        for address, count in sorted(counts.items()):
            f.write(f"{address:x}:{count}\n")
        f.write("0\n")


def parse_args():
    parser = argparse.ArgumentParser(
        description="Split hiperf samples by DSO and emit corrected AutoFDO text")
    parser.add_argument("ips")
    parser.add_argument("execseg")
    parser.add_argument("out_prefix")
    parser.add_argument("--pid", type=int, default=0,
                        help="filter mmap2 records; the IP file must already be limited to this process")
    parser.add_argument("--libunity-symbols")
    parser.add_argument("--libil2cpp-symbols")
    parser.add_argument("--page-size", type=lambda value: int(value, 0), default=4096)
    return parser.parse_args()


def main():
    args = parse_args()
    if args.page_size <= 0 or args.page_size & (args.page_size - 1):
        raise ValueError("--page-size must be a positive power of two")

    symbol_paths = {
        "libunity": args.libunity_symbols,
        "libil2cpp": args.libil2cpp_symbols,
    }
    mappings = parse_exec_segments(args.execseg, args.pid)
    active_mappings = []
    for mapping in mappings:
        dso = mapping["dso"]
        symbol_path = symbol_paths[dso]
        if not symbol_path:
            print(f"WARNING: {dso} has runtime mappings but no symbols; its samples will be skipped")
            continue
        exec_offset, exec_vaddr, _ = read_exec_load(symbol_path)
        exec_vaddr_page = exec_vaddr & ~(args.page_size - 1)
        symbol_bias = exec_vaddr - exec_offset
        mapping["input_bias"] = exec_vaddr_page - symbol_bias
        mapping["symbol_path"] = symbol_path
        mapping["symbol_exec_offset"] = exec_offset
        mapping["symbol_exec_vaddr"] = exec_vaddr
        active_mappings.append(mapping)

    starts = [m["start"] for m in active_mappings]
    counts = {key: Counter() for key in DSOS}
    totals = {key: 0 for key in DSOS}
    total_ips = 0
    invalid_ips = 0
    skipped = 0

    with open(args.ips, encoding="utf-8", errors="replace") as f:
        for line in f:
            fields = line.split()
            if len(fields) < 2 or fields[0] != "ip":
                continue
            try:
                ip = int(fields[1], 16)
            except ValueError:
                invalid_ips += 1
                continue
            total_ips += 1

            index = bisect.bisect_right(starts, ip) - 1
            if index < 0:
                skipped += 1
                continue
            mapping = active_mappings[index]
            if not (mapping["start"] <= ip < mapping["end"]):
                skipped += 1
                continue

            address = ip - mapping["start"] + mapping["input_bias"]
            if address < 0:
                raise ValueError(
                    f"negative AutoFDO input address for ip=0x{ip:x} in {mapping['dso']}")
            dso = mapping["dso"]
            counts[dso][address] += 1
            totals[dso] += 1

    output_dir = os.path.dirname(os.path.abspath(args.out_prefix))
    os.makedirs(output_dir, exist_ok=True)
    for dso in DSOS:
        write_afdo_text(f"{args.out_prefix}.{dso}.txt", counts[dso])

    for mapping in active_mappings:
        print(
            f"{mapping['dso']} exec: pid={mapping['pid']} "
            f"start=0x{mapping['start']:x} runtime_pgoff=0x{mapping['pgoff']:x} "
            f"len=0x{mapping['end'] - mapping['start']:x}")
        print(
            f"  symbols={mapping['symbol_path']} "
            f"exec_offset=0x{mapping['symbol_exec_offset']:x} "
            f"exec_vaddr=0x{mapping['symbol_exec_vaddr']:x} "
            f"input_bias=0x{mapping['input_bias']:x}")
        if mapping["input_bias"] == mapping["pgoff"]:
            print("  ordinary ELF layout: AutoFDO input equals runtime file offset")
        else:
            print("  split/relocated symbol layout: using corrected AutoFDO input bias")
    for dso in DSOS:
        print(
            f"{dso}: samples={totals[dso]}, unique_addresses={len(counts[dso])}, "
            f"text={args.out_prefix}.{dso}.txt")
    print(f"other/unmapped/unsupported samples skipped: {skipped}")
    print(f"invalid IP lines: {invalid_ips}; total valid IP lines: {total_ips}")

    if not any(totals.values()):
        return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
