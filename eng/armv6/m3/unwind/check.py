#!/usr/bin/env python3
"""Checks the runtime's recognizer of A32 prologs and epilogs (A32PrologEpilog.h) against the unwind tables.

    check.py CLASSIFY EXECUTABLE...

EXECUTABLE is a gate link of an ARMv6 app, which has mapping symbols, and CLASSIFY classify.cpp built for
this host. The recognizer decides at which instructions the runtime unwinds a thread that a signal stopped
in managed code, for which the tables hold only if the frame of the method is established. Here the SP is
followed through each method with an unwind table instead: the frame is established where the SP is as far
below its value on entry as the table says, or, if the table restores the SP from r9, from where r9 is set
to the first pop. Every instruction at which it is not must be recognized. An instruction that is recognized
although the frame is established only delays the runtime; their number is printed.
"""
import collections
import os
import re
import struct
import subprocess
import sys
import tempfile

READELF = "arm-linux-gnueabihf-readelf"


def run(*command):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout


def constant(word):
    value, rotation = word & 0xFF, (word >> 8 & 15) * 2
    return (value >> rotation | value << (32 - rotation)) & 0xFFFFFFFF


def unwind_tables(path, start, end):
    """The (size of the frame, whether the table restores the SP from r9) of the methods from START to END, by
    address; None for a method that cannot be unwound."""
    tables, address = {}, None
    for line in run(READELF, "-uW", path).splitlines():
        entry = re.match(r"0x([0-9a-f]+)(?: <.*>)?: (.*)", line)
        if entry:
            address = int(entry[1], 16)
            if not start <= address < end:
                address = None
                continue
            tables[address] = None if "cantunwind" in entry[2] else [0, False]
            continue
        if address is None or tables.get(address) is None:
            continue
        code = re.match(r"\s+(?:0x[0-9a-f]{2} )+\s*(.*)", line)
        if not code:
            continue
        text = code[1].strip()
        if text == "finish":
            continue
        table = tables[address]
        if text == "vsp = r9":
            if table[0]:
                raise SystemExit(f"{path}: the table of 0x{address:x} adjusts the SP before it takes it from r9")
            table[1] = True
        elif re.match(r"vsp = vsp \+ \d+$", text):
            table[0] += int(text.split()[-1])
        elif text.startswith("pop {"):
            for item in text[5:-1].split(","):
                item = item.strip()
                span = re.match(r"D(\d+)-D(\d+)$", item)
                table[0] += 8 * (int(span[2]) - int(span[1]) + 1) if span else 8 if item[0] == "D" else 4
        else:
            raise SystemExit(f"{path}: unknown unwind code '{text}' of 0x{address:x}")
    return tables


def established(words, data, frame, from_r9):
    """For each instruction, whether the unwind table holds before it runs."""
    result = []
    depth, r9_set, popped = 0, False, False
    for index, word in enumerate(words):
        if index in data:
            result.append(True)
            continue
        result.append(r9_set and not popped if from_r9 else depth == frame)
        if word & 0xFFFF0000 == 0xE92D0000:
            depth += 4 * bin(word & 0xFFFF).count("1")
        elif word & 0xFFFF0FFF == 0xE52D0004:
            depth += 4
        elif word & 0xFFBF0E00 == 0xED2D0A00:
            depth += 4 * (word & 0xFF)
        elif word & 0xFFFFF000 == 0xE24DD000:
            depth += constant(word)
        elif word & 0xFFFFF000 == 0xE28DD000:
            depth -= constant(word)
        elif word & 0xFFFF0000 == 0xE8BD0000:
            depth -= 4 * bin(word & 0xFFFF).count("1")
            popped = True
        elif word & 0xFFFF0FFF == 0xE49D0004:
            depth -= 4
            popped = True
        elif word & 0xFFBF0E00 == 0xECBD0A00:
            depth -= 4 * (word & 0xFF)
            popped = True
        elif word == 0xE1A0900D:
            r9_set = True
        elif word == 0xE1A0D004 and index and words[index - 1] == 0xE12FFF35:
            # The stack probe has just allocated the rest of the frame, all of it but what later
            # instructions of the prolog do.
            depth = frame
        elif word == 0xE1A0D009:
            depth = frame
        # The branch of a stack probe over the literal that it loads is not a jump out of the prolog.
        over_literal = word == 0xEA000000 and index + 1 in data
        if (word & 0xFF000000 == 0xEA000000 and not over_literal or word & 0xFFFFFFF0 == 0xE12FFF10 or
                word & 0xFFFF8000 == 0xE8BD8000 or word & 0xFFFFF000 == 0xE49DF000 or
                word & 0x0C00F000 == 0x0400F000 and word >> 28 == 14):
            # The code after a jump or a return belongs to the body.
            depth, popped = frame, False
    return result


def check(classify, path):
    sections = {}
    for line in run(READELF, "-SW", path).splitlines():
        section = re.match(r"\s*\[\s*\d+\]\s+(\S+)\s+\S+\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)", line)
        if section:
            sections[section[1]] = tuple(int(section[i], 16) for i in (2, 3, 4))
    start, offset, size = sections["__managedcode"]
    with open(path, "rb") as file:
        file.seek(offset)
        code = file.read(size)
    marks, names, sizes = {}, {}, {}
    for line in run(READELF, "-sW", path).splitlines():
        field = line.split()
        if len(field) < 8 or not re.match(r"[0-9a-f]{8}$", field[1]):
            continue
        address = int(field[1], 16)
        if not start <= address < start + size:
            continue
        if field[7] in ("$a", "$d"):
            marks[address] = field[7]
        elif field[3] == "FUNC":
            names[address], sizes[address] = field[7], int(field[2], 0)
    data, mark = set(), "$a"
    for address in range(start, start + size, 4):
        mark = marks.get(address, mark)
        if mark == "$d":
            data.add(address)
    # The symbol of a method covers its funclets too, which have tables of their own.
    tables = unwind_tables(path, start, start + size)
    addresses = sorted(tables)
    for address, following in zip(addresses, addresses[1:]):
        if address in sizes:
            sizes[address] = min(sizes[address], following - address)
    methods = [(address, tables[address]) for address in addresses if tables[address] is not None and sizes.get(address)]
    if not methods:
        raise SystemExit(f"{path}: no managed methods with unwind tables")
    with tempfile.TemporaryDirectory() as temp:
        list_path, code_path = os.path.join(temp, "methods"), os.path.join(temp, "code")
        with open(list_path, "w") as file:
            file.writelines(f"{address - start:x} {sizes[address]:x}\n" for address, _ in methods)
        with open(code_path, "wb") as file:
            file.write(code)
        classes = run(classify, list_path, code_path).split("\n")
    counts, missed = collections.Counter(), []
    for (address, (frame, from_r9)), letters in zip(methods, classes):
        first = address - start
        words = struct.unpack_from(f"<{sizes[address] // 4}I", code, first)
        inline_data = {i for i in range(len(words)) if address + 4 * i in data}
        holds = established(words, inline_data, frame, from_r9)
        if not any(holds[i] for i in range(len(words)) if i not in inline_data):
            missed.append((address, 0, words[0], "the frame is never established"))
        for index, letter in enumerate(letters):
            if index in inline_data:
                continue
            counts["instructions"] += 1
            counts["recognized"] += letter != "."
            if holds[index] and letter != ".":
                counts["recognized with the frame established"] += 1
            elif not holds[index] and letter == ".":
                missed.append((address, index, words[index], "not recognized"))
        counts["methods"] += 1
        counts["methods with the SP in r9"] += from_r9
        if any(pair == (0xE12FFF35, 0xE1A0D004) for pair in zip(words, words[1:])):
            counts["methods with a stack probe"] += 1
            counts["of them in the app"] += names[address].startswith(os.path.basename(path) + "_")
    summary = ", ".join(f"{count} {name}" for name, count in counts.items())
    print(f"{'FAIL' if missed else 'PASS'} {path}: {summary}, {len(missed)} missed")
    for address, index, word, why in missed[:20]:
        print(f"  {names[address]}+0x{4 * index:x}: {word:08x} {why}")
    return not missed


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    passed = [check(sys.argv[1], path) for path in sys.argv[2:]]
    raise SystemExit(0 if all(passed) else 1)


main()
