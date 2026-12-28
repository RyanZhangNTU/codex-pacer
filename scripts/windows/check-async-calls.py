"""Check return address moves at Swift async tail jumps in a Windows x64 release binary.

Use the entry stack pointer E as zero. A jump with rsp = E + shift needs
the value originally at E in that new slot. Swift 6.4.2 can instead copy
E + 16 to E when a frame-pointer function grows the argument area by 16.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
# Resume points, async functions and closures (including throws, typed throws and generics).
ASYNC = re.compile(r"T[YQ]\d+_$|Ya(?:K|Y[bC])*(?:F|(?:c|XE)fU)|Ya\w+(?:YK|l)F")
SLOT = re.compile(r"(-?(?:0x[\da-f]+|\d+))?\(%(rsp|rbp)\)")


def objdump():
    for folder in sorted((ROOT / "output/toolchains/swift/Toolchains").glob("*/usr/bin"), reverse=True):
        path = folder / "llvm-objdump.exe"
        if path.is_file():
            return str(path)
    return shutil.which("llvm-objdump")


def functions(lines):
    """Keep only one async function, so local branches can be recognized by address."""
    name = None
    code = []
    x64 = False
    for line in lines:
        if not x64:
            x64 = line.rstrip().endswith("file format coff-x86-64")
        elif line.rstrip().endswith(">:"):
            if name and code:
                yield name, code
            symbol = line.strip().partition("<")[2][:-2]
            name = symbol if symbol.startswith(("$s", "_$s")) and ASYNC.search(symbol) else None
            code = []
        elif name:
            fields = line.split(None, 2)
            if len(fields) >= 2 and fields[0].endswith(":"):
                args = fields[2].strip() if len(fields) == 3 else ""
                if not fields[1].startswith("jmp"):
                    args = args.partition("#")[0].rstrip()
                code.append((int(fields[0][:-1], 16), fields[1], args))
    if not x64:
        raise ValueError("expected a Windows x64 binary (coff-x86-64)")
    if name and code:
        yield name, code


def slot(operand, rsp, rbp):
    """All offsets are relative to the return address on entry (E)."""
    match = SLOT.fullmatch(operand)
    if match:
        base = rsp if match[2] == "rsp" else rbp
        if base is not None:
            return base + int(match[1] or "0", 0)
    return None


def frame(code):
    """The fixed frame shared by the function's separate exits."""
    rsp = 0
    rbp = None
    i = 0
    while i < len(code):
        _, op, args = code[i]
        src, _, dst = args.partition(", ")
        if op == "pushq":
            rsp -= 8
        elif op == "subq" and dst == "%rsp" and src.startswith("$"):
            rsp -= int(src[1:], 0)
        elif (op == "movl" and dst == "%eax" and src.startswith("$") and i + 2 < len(code)
              and code[i + 1][1] == "callq" and "_alloca_probe" in code[i + 1][2]
              and code[i + 2][1:] == ("subq", "%rax, %rsp")):
            # Windows probes large constant frames a page at a time.
            rsp -= int(src[1:], 0)
            i += 2
        elif op == "leaq" and dst == "%rbp":
            rbp = slot(src, rsp, rbp)
        elif op == "movq" and args == "%rsp, %rbp":
            rbp = rsp
        else:
            break
        i += 1
    return i, rsp, rbp


def handovers(code):
    """Trace each exit from the fixed frame, including fall-through past cookie checks.

    loads maps registers to their source slots. stores maps stack slots to
    the source of their last write. None means we lost track of the value.
    """
    start, fixed_rsp, fixed_rbp = frame(code)
    rsp, rbp = fixed_rsp, fixed_rbp
    loads = {}
    stores = {}
    tables = set()
    for address, op, args in code[start:]:
        if op in ("jmp", "jmpq", "retq", "ud2"):
            if op.startswith("jmp") and rsp != 0:
                target = args.split(None, 1)[0]
                local = target.startswith("0x") and code[0][0] <= int(target, 16) <= code[-1][0]
                table = target.startswith("*") and (target[1:] in tables or target.endswith(",8)"))
                if not local and not table:
                    symbol = re.search(r"<([^>]+)>", args)
                    # An untouched slot still holds its original value.
                    yield address, symbol[1] if symbol else target, rsp, stores.get(rsp, rsp)
            # The next block does not fall through from this exit.
            rsp, rbp = fixed_rsp, fixed_rbp
            loads.clear()
            stores.clear()
            tables.clear()
            continue

        if op.startswith(("cmp", "test", "j")):
            continue
        src, _, dst = args.rpartition(", ")
        if op == "pushq" and rsp is not None:
            rsp -= 8
        elif op == "popq" and rsp is not None:
            rsp += 8
        elif dst == "%rsp":
            if op in ("addq", "subq") and src.startswith("$") and rsp is not None:
                rsp += int(src[1:], 0) * (1 if op == "addq" else -1)
            elif op == "leaq":
                rsp = slot(src, rsp, rbp)
            elif op == "movq" and src == "%rbp":
                rsp = rbp
            else:
                rsp = None
        if dst == "%rbp":
            rbp = None

        if op == "callq":
            loads.clear()
            tables.clear()
        elif dst.startswith("%"):
            # A switch loads a signed table offset and adds the table base before jmpq.
            if op == "movslq" and src.endswith(",4)"):
                tables.add(dst)
            elif op != "addq":
                tables.discard(dst)
            if op == "movq":
                offset = slot(src, rsp, rbp)
                loads[dst] = loads.get(src) if offset is None else stores.get(offset, offset)
            elif dst.startswith("%e"):
                # A 32-bit write to e.g. ecx also overwrites rcx.
                loads.pop("%r" + dst[2:], None)
            elif dst.startswith("%r") and dst.endswith(("d", "w", "b")):
                loads.pop(dst[:-1], None)
            else:
                loads.pop(dst, None)
        elif op.startswith("mov"):
            offset = slot(dst, rsp, rbp)
            if offset is not None:
                stores[offset] = loads.get(src) if op == "movq" else None


def check(lines):
    count = correct = unchecked = 0
    wrong = []
    for name, code in functions(lines):
        count += 1
        for address, target, shift, origin in handovers(code):
            if origin is None:
                unchecked += 1
            elif origin == 0:
                correct += 1
            else:
                wrong.append(f"0x{address:x} {name} -> {target} (expected E -> E{shift:+#x})")
    if not count:
        raise ValueError("no Swift async function found")
    return count, correct, unchecked, wrong


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--objdump", help="path to llvm-objdump")
    args = parser.parse_args(argv)
    tool = args.objdump or objdump()
    try:
        if not tool:
            raise ValueError("llvm-objdump was not found. Run scripts/windows/setup-swift.ps1 or add LLVM to PATH.")
        with subprocess.Popen([tool, "-d", "--no-show-raw-insn", str(args.binary)],
                              stdout=subprocess.PIPE, encoding="utf-8", errors="replace") as process:
            count, correct, unchecked, wrong = check(process.stdout)
            if process.wait():
                raise ValueError(f"llvm-objdump exited with {process.returncode}")
    except (OSError, ValueError) as error:
        print(f"{args.binary.name}: {error}", file=sys.stderr)
        return 2
    print(f"{args.binary.name}: {count} async functions, stack shifts: "
          f"{correct} correct, {len(wrong)} wrong, {unchecked} not checked")
    for message in wrong:
        print(message)
    if wrong:
        print("Keep heavy work out of the async function or pass fewer than five registers of arguments.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
