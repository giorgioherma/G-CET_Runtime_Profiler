"""Read-only attachment evidence for official CET 1.37.1 (not a hook installer).

Use the upstream release's exact asset digests and PE/PDB CodeView identity.
PDB addresses are section-relative; never assume an RVA from a source version.
No installed files, game process, or profiler payload are opened or modified.
"""
import argparse
import hashlib
import json
import re
import subprocess
import tempfile
import struct
import uuid
import zipfile
from pathlib import Path

RELEASE = {
    "cet_1.37.1.zip": "1855017796a27f518199f5b7d7210ef1db7a5c5f0af468c68e04e6e666ad248c",
    "windows-latest-x64-release-pdb.zip": "1bb2ede3f80e8ac441bdbc24760dbcd2c8a04cfbe1ec68d75c217cc502928838",
}
SOURCE = "61bd6214f0f5f8748589c9e476538614a13908c0"
TARGETS = {
    "HookRunPureScriptFunction": "?HookRunPureScriptFunction@FunctionOverride@@",
    "HandleOverridenFunction": "?HandleOverridenFunction@FunctionOverride@@",
    "ExecuteChain": "?ExecuteChain@FunctionOverride@@",
    "Override": "?Override@FunctionOverride@@",
    "Clear": "?Clear@FunctionOverride@@",
    "ToLua": "?ToLua@Scripting@@",
}
MSF_MAGIC = b"Microsoft C/C++ MSF 7.00\r\n\x1aDS\x00\x00\x00"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def unpack(fmt, data, off):
    require(0 <= off <= len(data) - struct.calcsize(fmt), "truncated record")
    return struct.unpack_from(fmt, data, off)


def take(data, off, size):
    require(0 <= off <= len(data) and 0 <= size <= len(data) - off,
            "range outside input")
    return data[off:off + size]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def checked_archive(path, expected):
    require(sha(path.read_bytes()) == expected, f"release archive digest mismatch: {path.name}")
    return zipfile.ZipFile(path)


class PE:
    def __init__(self, data):
        self.data = data
        require(data[:2] == b"MZ", "not a PE")
        nt, = unpack("<I", data, 0x3c)
        require(take(data, nt, 4) == b"PE\0\0", "bad PE signature")
        machine, count, self.timestamp, _, _, optional_size, _ = unpack("<HHIIIHH", data, nt + 4)
        opt = nt + 24
        require(machine == 0x8664 and unpack("<H", data, opt)[0] == 0x20b,
                "CET is not AMD64 PE32+")
        require(optional_size >= 168 and unpack("<I", data, opt + 108)[0] > 6,
                "PE lacks debug data directory")
        self.image_size, = unpack("<I", data, opt + 56)
        self.exception_directory = unpack("<II", data, opt + 112 + 3 * 8)
        self.import_directory = unpack("<II", data, opt + 112 + 8)
        self.sections = []
        for i in range(count):
            off = opt + optional_size + 40 * i
            raw = take(data, off, 40)
            virtual_size, rva, size, pointer = unpack("<IIII", raw, 8)
            flags, = unpack("<I", raw, 36)
            self.sections.append((raw[:8].rstrip(b"\0").decode("ascii"),
                                  virtual_size, rva, size, pointer, flags))
        rva, size = unpack("<II", data, opt + 112 + 6 * 8)
        require(size > 0 and size % 28 == 0, "bad PE debug directory")
        directory = self.read_rva(rva, size)
        ids = set()
        for off in range(0, len(directory), 28):
            _, _, _, _, kind, length, address, pointer = unpack("<IIHHIIII", directory, off)
            if kind == 2 and length >= 24:
                cv = take(data, pointer, length)
                if cv[:4] == b"RSDS":
                    require(self.read_rva(address, length) == cv, "CodeView file/RVA mismatch")
                    ids.add((cv[4:20], unpack("<I", cv, 20)[0]))
        require(len(ids) == 1, "missing or ambiguous RSDS identity")
        self.identity = ids.pop()

    def read_rva(self, rva, size):
        for _, _, base, rawsize, pointer, _ in self.sections:
            if base <= rva and rva - base + size <= rawsize:
                return take(self.data, pointer + rva - base, size)
        raise ValueError("RVA not backed by PE section bytes")

    def cstring(self, rva):
        result = bytearray()
        for i in range(4096):
            char = self.read_rva(rva + i, 1)
            if char == b"\0":
                return result.decode("ascii")
            result.extend(char)
        raise ValueError("unterminated PE string")

    def imports(self):
        rva, size = self.import_directory
        require(rva and size >= 20, "missing import directory")
        result = {}
        for i in range(size // 20):
            original, stamp, forwarder, name, iat = unpack("<IIIII", self.read_rva(rva + i * 20, 20), 0)
            if not any((original, stamp, forwarder, name, iat)):
                return result
            require(name and iat, "invalid import descriptor")
            dll = self.cstring(name)
            for j in range(65536):
                value, = unpack("<Q", self.read_rva((original or iat) + j * 8, 8), 0)
                if not value:
                    break
                symbol = f"ordinal:{value & 0xffff}" if value >> 63 else self.cstring(value + 2)
                result[iat + j * 8] = f"{dll}!{symbol}"
            else:
                raise ValueError("unterminated import thunk array")
        raise ValueError("unterminated import descriptor array")

    def function_extent(self, start):
        rva, size = self.exception_directory
        require(size > 0 and size % 12 == 0, "bad x64 exception directory")
        ends = [end for begin, end, _ in struct.iter_unpack("<III", self.read_rva(rva, size))
                if begin == start and end > begin]
        require(len(ends) == 1, f"no unique x64 runtime function at {start:#x}")
        return start, ends[0]

    def function(self, segment, offset):
        require(1 <= segment <= len(self.sections), "invalid symbol section")
        name, virtual_size, rva, size, _, flags = self.sections[segment - 1]
        require(flags & 0x20000000 and offset < min(virtual_size or size, size),
                "symbol is not executable image code")
        address = rva + offset
        require(address < self.image_size, "symbol outside image")
        # Evidence only, not a verified detour span.
        sample = self.read_rva(address, min(16, size - offset))
        return {"section": name, "rva": f"0x{address:x}", "entry_bytes": sample.hex()}


class PDB:
    def __init__(self, data):
        self.data = data
        require(data.startswith(MSF_MAGIC), "not an MSF 7 PDB")
        block, _, blocks, directory_size, _, block_map = unpack("<6I", data, 32)
        require(block in (512, 1024, 2048, 4096, 8192) and blocks * block == len(data),
                "unsupported PDB block layout")
        self.block = block
        self.blocks = blocks
        n = self.count(directory_size)
        require(n * 4 <= block, "multi-block directory map is not supported")
        directory = self.join(unpack(f"<{n}I", self.page(block_map), 0), directory_size)
        streams, = unpack("<I", directory, 0)
        sizes = unpack(f"<{streams}I", directory, 4)
        off = 4 + 4 * streams
        self.streams = []
        for size in sizes:
            if size == 0xffffffff:
                self.streams.append(None)
                continue
            n = self.count(size)
            pages = unpack(f"<{n}I", directory, off)
            off += n * 4
            self.streams.append((pages, size))
        require(off <= len(directory), "truncated stream directory")
        info = self.stream(1)
        self.identity = (take(info, 12, 16), unpack("<I", info, 8)[0])

    def count(self, size):
        return (size + self.block - 1) // self.block

    def page(self, index):
        require(index < self.blocks, "PDB page outside file")
        return take(self.data, index * self.block, self.block)

    def join(self, pages, size):
        require(len(pages) == self.count(size), "PDB stream block count mismatch")
        return b"".join(self.page(x) for x in pages)[:size]

    def stream(self, index):
        require(0 <= index < len(self.streams) and self.streams[index] is not None,
                f"missing PDB stream {index}")
        return self.join(*self.streams[index])

    def type_records(self):
        tpi = self.stream(2)
        header, first, last, size = unpack("<IIII", tpi, 4)
        data = take(tpi, header, size)
        records = {}
        pos = 0
        for index in range(first, last):
            length, kind = unpack("<HH", data, pos)
            require(length >= 2, "invalid TPI record length")
            records[index] = (kind, take(data, pos + 4, length - 2))
            pos += length + 2
        require(pos == len(data), "TPI record range mismatch")
        return records

    def public_records(self, pe):
        dbi = self.stream(3)
        require(unpack("<I", dbi, 8)[0] == self.identity[1], "DBI age mismatch")
        sym_stream, = unpack("<H", dbi, 20)
        # Reject OMAP remapping rather than silently treating source offsets
        # as linked image RVAs. Compare linked section table when present.
        sizes = [unpack("<i", dbi, i)[0] for i in (24, 28, 32, 36, 40, 52)]
        debug_size, = unpack("<i", dbi, 48)
        require(all(x >= 0 for x in sizes) and debug_size >= 0 and debug_size % 2 == 0,
                "bad DBI substream sizes")
        debug = take(dbi, 64 + sum(sizes), debug_size)
        debug_ids = unpack(f"<{debug_size // 2}H", debug, 0)
        require(all(i >= len(debug_ids) or debug_ids[i] == 0xffff for i in (3, 4)),
                "PDB contains OMAP; direct section mapping is unproven")
        if len(debug_ids) > 5 and debug_ids[5] != 0xffff:
            sections = self.stream(debug_ids[5])
            require(len(sections) == 40 * len(pe.sections), "PDB/PE section count mismatch")
            for i, (_, vsize, rva, rawsize, _, flags) in enumerate(pe.sections):
                off = 40 * i
                require(unpack("<III", sections, off + 8) == (vsize, rva, rawsize)
                        and unpack("<I", sections, off + 36)[0] == flags,
                        "PDB/PE section layout mismatch")
        records = self.stream(sym_stream)
        off = 0
        while off < len(records):
            length, kind = unpack("<HH", records, off)
            require(length >= 2, "invalid CodeView record length")
            payload = take(records, off + 4, length - 2)
            if kind == 0x110e:  # S_PUB32: flags, offset, segment, NUL name
                flags, address, segment = unpack("<IIH", payload, 0)
                name, sep, _ = payload[10:].partition(b"\0")
                require(sep, "unterminated public symbol name")
                if flags & 2:  # function, not data
                    yield name.decode("utf-8", errors="replace"), segment, address
            off += length + 2


def global_data_records(pdb, pe):
    """Read linked CodeView S_LDATA32/S_GDATA32 records from the same PDB."""
    dbi = pdb.stream(3)
    sym_stream, = unpack("<H", dbi, 20)
    records = pdb.stream(sym_stream)
    off = 0
    while off < len(records):
        length, kind = unpack("<HH", records, off)
        require(length >= 2, "invalid CodeView data record length")
        payload = take(records, off + 4, length - 2)
        if kind in (0x110c, 0x110d):
            type_index, address, segment = unpack("<IIH", payload, 0)
            name, sep, _ = payload[10:].partition(b"\0")
            require(sep, "unterminated global data symbol")
            if 1 <= segment <= len(pe.sections):
                sec = pe.sections[segment-1]
                if address < max(sec[1], sec[3]):
                    yield name.decode("utf-8", errors="replace"), type_index, sec[2]+address, sec[5]
        off += length + 2


def numeric(data, pos):
    leaf, = unpack("<H", data, pos)
    if leaf < 0x8000:
        return leaf, pos + 2
    formats = {0x8000: "<b", 0x8001: "<h", 0x8002: "<H",
               0x8003: "<i", 0x8004: "<I", 0x8009: "<q", 0x800a: "<Q"}
    require(leaf in formats, f"unsupported numeric leaf {leaf:#x}")
    fmt = formats[leaf]
    return unpack(fmt, data, pos + 2)[0], pos + 2 + struct.calcsize(fmt)


class TypeLayouts:
    """Decode the actual PDB class/field records, never a guessed STL ABI."""
    def __init__(self, pdb, pdb_path, pdbutil):
        self.types = pdb.type_records()
        self.pdb_path, self.pdbutil = pdb_path, pdbutil
        self.classes = {}
        self.by_name = {}
        self.cache = {}
        for index, (kind, data) in self.types.items():
            if kind not in (0x1504, 0x1505):
                continue
            _, props, fields, _, _ = unpack("<HHIII", data, 0)
            size, off = numeric(data, 16)
            name = data[off:].split(b"\0", 1)[0].decode("utf-8", errors="replace")
            self.classes[index] = (name, fields, size)
            if not (props & 0x80) and fields:
                self.by_name.setdefault(name, []).append(index)

    def full_index(self, index):
        require(index in self.classes, f"type {index:#x} is not a class")
        name, _, _ = self.classes[index]
        candidates = self.by_name.get(name, [])
        require(len(candidates) == 1, f"missing or ambiguous full PDB type: {name}: {candidates}")
        return candidates[0]

    def named(self, name):
        candidates = self.by_name.get(name, [])
        require(len(candidates) == 1, f"missing or ambiguous full PDB type: {name}: {candidates}")
        return self.layout(candidates[0])

    def layout(self, index):
        index = self.full_index(index)
        if index in self.cache:
            return self.cache[index]
        name, fields, size = self.classes[index]
        seen, members, queue = set(), {}, [fields]
        while queue:
            field_index = queue.pop()
            require(field_index not in seen, "cyclic field-list continuation")
            seen.add(field_index)
            require(self.types[field_index][0] == 0x1203, "not a field list")
            output = subprocess.check_output(
                [self.pdbutil, "dump", "-types", f"-type-index=0x{field_index:x}", str(self.pdb_path)],
                text=True, stderr=subprocess.STDOUT)
            for match in re.finditer(r"\[name = \x60([^\x60]+)\x60, Type = ([^,]+), offset = (0x[0-9a-fA-F]+|\d+), attrs =", output):
                member, member_type, off = match.groups()
                offset = int(off, 16 if off.startswith("0x") else 10)
                require(0 <= offset < size, f"{name}.{member} outside class")
                require(member not in members, f"duplicate field {name}.{member}")
                members[member] = {"offset": offset, "type": member_type}
            queue.extend(int(x, 16) for x in re.findall(r"continuation = (0x[0-9a-fA-F]+)", output))
        result = {"name": name, "size": size, "type_index": hex(index), "fields": members}
        self.cache[index] = result
        return result

    @staticmethod
    def member_index(member):
        m = re.match(r"0x([0-9a-fA-F]+)\b", member["type"])
        require(m is not None, f"unresolved member type {member}")
        return int(m.group(1), 16)

    def field(self, index, path):
        root = self.layout(index)
        offset = 0
        layout = root
        for step, field in enumerate(path):
            require(field in layout["fields"], f"missing {layout['name']}.{field}: {layout['fields']}")
            member = layout["fields"][field]
            offset += member["offset"]
            index = self.member_index(member)
            if step + 1 != len(path):
                child = self.layout(index)
                require(member["offset"] + child["size"] <= layout["size"], "embedded member exceeds class size")
                layout = child
        require(offset < root["size"], "member path outside root")
        return offset, index

    def pointer_target(self, index):
        kind, data = self.types[index]
        require(kind == 0x1002, f"{index:#x} is not LF_POINTER")
        target, attrs = unpack("<II", data, 0)
        require((attrs & 0x1f) == 0x0c and ((attrs >> 5) & 7) == 0
                and ((attrs >> 13) & 0x3f) == 8, "not an ordinary x64 pointer")
        return target


def class_layouts(pdb, pdb_path, pdbutil):
    targets = {
        "FunctionOverride": ("m_functions", "m_trampolines", "m_pScripting", "m_lock"),
        "FunctionOverride::CallChain": ("Trampoline", "pScripting", "Before", "After", "Overrides", "IsEmpty", "CollectGarbage"),
        "FunctionOverride::Context": ("ScriptFunction", "Environment", "Forward"),
    }
    types = TypeLayouts(pdb, pdb_path, pdbutil)
    result = {}
    for name, expected in targets.items():
        layout = types.named(name)
        missing = set(expected) - layout["fields"].keys()
        require(not missing, f"missing PDB members: {name}: {sorted(missing)}")
        result[name] = layout

    # A narrow future gate needs to prove exactly one managed Before
    # callback and zero After/Overrides without scanning or mutating CET's
    # vectors. Derive begin/end/capacity and element ownership from the
    # embedded concrete types in the matched release PDB.
    chain = result["FunctionOverride::CallChain"]
    context = result["FunctionOverride::Context"]
    vectors = [chain["fields"][name] for name in ("Before", "After", "Overrides")]
    indices = [types.full_index(types.member_index(v)) for v in vectors]
    require(len(set(indices)) == 1, "callback vector types differ")
    vi = indices[0]
    vector = types.layout(vi)
    pointers = {}
    element_types = []
    for name in ("_Myfirst", "_Mylast", "_Myend"):
        offset, ti = types.field(vi, ("_Mypair", "_Myval2", name))
        require(offset % 8 == 0 and offset + 8 <= vector["size"], "invalid vector pointer position")
        pointers[name] = offset
        element_types.append(types.full_index(types.pointer_target(ti)))
    require(len(set(pointers.values())) == 3 and len(set(element_types)) == 1,
            "inconsistent callback vector storage")
    ei = element_types[0]
    element = types.layout(ei)
    ptr_offset, ti = types.field(ei, ("_Mypair", "_Myval2"))
    require(ptr_offset % 8 == 0 and ptr_offset + 8 <= element["size"], "invalid Context owner pointer position")
    require(types.full_index(types.pointer_target(ti)) == int(context["type_index"], 16),
            "callback vector element does not own the exact Context type")
    for v in vectors:
        require(v["offset"] + vector["size"] <= chain["size"], "callback vector exceeds chain")
    result["CallbackVectorMembership"] = {
        "vector_type": vector["name"], "vector_size": vector["size"],
        "pointer_offsets": pointers, "element_type": element["name"],
        "element_stride": element["size"], "context_pointer_offset": ptr_offset,
        "chain_relative": {
            name: {key: v["offset"] + value for key, value in pointers.items()}
            for name, v in zip(("Before", "After", "Overrides"), vectors)
        },
        "scope": "read-only compiled membership layout; runtime identity/lifetime not proven",
    }
    return result


def branch_proof(pe, matches, layouts):
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_GRP_JUMP, CS_GRP_RET, CS_GRP_CALL
    from capstone.x86_const import X86_OP_IMM, X86_OP_MEM
    cs = Cs(CS_ARCH_X86, CS_MODE_64)
    cs.detail = True
    off = layouts["FunctionOverride::CallChain"]["fields"]["IsEmpty"]["offset"]
    result = {}
    addresses = {name: int(values[0]["rva"], 16) for name, values in matches.items()
                 if len(values) == 1}
    require(all(x in addresses for x in ("ToLua", "ExecuteChain")), "dispatch symbols not unique")
    for name in ("HookRunPureScriptFunction", "HandleOverridenFunction"):
        start, end = pe.function_extent(addresses[name])
        instructions = list(cs.disasm(pe.read_rva(start, end - start), start))
        by_addr = {i.address: i for i in instructions}
        require(instructions and instructions[-1].address + instructions[-1].size == end,
                f"partial decode: {name}")
        candidates = []
        for i in instructions:
            if i.mnemonic != "cmp" or len(i.operands) != 2:
                continue
            lhs, rhs = i.operands
            if not (lhs.type == X86_OP_MEM and lhs.size == 1 and lhs.mem.disp == off
                    and rhs.type == X86_OP_IMM and rhs.imm == 0):
                continue
            branch = by_addr.get(i.address + i.size)
            if not branch or branch.mnemonic not in ("je", "jne") or branch.operands[0].type != X86_OP_IMM:
                continue
            target = branch.operands[0].imm
            fall = branch.address + branch.size

            def walk(entry):
                seen, pending, calls, indirect, exits = set(), [entry], set(), set(), set()
                while pending:
                    address = pending.pop()
                    if address in seen:
                        continue
                    seen.add(address)
                    ins = by_addr.get(address)
                    if ins is None:
                        exits.add(hex(address))
                        continue
                    next_addr = address + ins.size
                    if ins.group(CS_GRP_RET):
                        exits.add(hex(address))
                        continue
                    if ins.group(CS_GRP_CALL):
                        if ins.operands and ins.operands[0].type == X86_OP_IMM:
                            calls.add(ins.operands[0].imm)
                        else:
                            indirect.add(hex(address))
                    if ins.group(CS_GRP_JUMP):
                        if ins.operands and ins.operands[0].type == X86_OP_IMM:
                            pending.append(ins.operands[0].imm)
                        else:
                            indirect.add(hex(address))
                        if ins.mnemonic == "jmp":
                            continue
                    pending.append(next_addr)
                return {"direct_targets": [key for key in ("ToLua", "ExecuteChain") if addresses[key] in calls],
                        "indirect_sites": len(indirect), "exits": sorted(exits)}

            active_edge, empty_edge = (target, fall) if branch.mnemonic == "je" else (fall, target)
            active, empty = walk(active_edge), walk(empty_edge)
            if set(active["direct_targets"]) == {"ToLua", "ExecuteChain"} and not empty["direct_targets"]:
                candidates.append({"compare_rva": hex(i.address), "compare": f"{i.mnemonic} {i.op_str}",
                                   "branch_rva": hex(branch.address), "branch": f"{branch.mnemonic} {branch.op_str}",
                                   "active_edge": hex(active_edge), "empty_edge": hex(empty_edge),
                                   "active": active, "empty": empty})
        require(len(candidates) == 1, f"{name}: expected one pre-marshalling branch, found {len(candidates)}")
        result[name] = {"extent": [hex(start), hex(end)], **candidates[0]}
        guard = int(candidates[0]["compare_rva"], 16)
        active = int(candidates[0]["active_edge"], 16)
        empty = int(candidates[0]["empty_edge"], 16)
        # A branch-island design must not assume arbitrary volatile registers
        # are dead at an interior point. Show both successors and the exact
        # surrounding instructions with explicit register access.
        def describe(i):
            reads, writes = i.regs_access()
            return {"rva": hex(i.address), "bytes": i.bytes.hex(),
                    "instruction": f"{i.mnemonic} {i.op_str}",
                    "reads": [i.reg_name(r) for r in reads],
                    "writes": [i.reg_name(r) for r in writes]}
        # RAX is the ONLY scratch register allowed by the proposed stackless
        # gate. Walk each original successor until a full RAX write or a
        # Win64 call (RAX not an argument register). Refuse any prior read,
        # indirect/unknown control flow, return, or undecoded path.
        aliases = {"rax", "eax", "ax", "al", "ah"}
        full = {"rax", "eax"}
        def prove_rax_dead(entry):
            pending, seen, killers = [entry], set(), []
            while pending:
                at = pending.pop()
                if at in seen:
                    continue
                seen.add(at)
                ins = by_addr.get(at)
                require(ins is not None, f"{name}: unknown RAX path at {at:#x}")
                reads, writes = ins.regs_access()
                require(not aliases.intersection(ins.reg_name(r) for r in reads),
                        f"{name}: RAX live at {at:#x}: {ins.mnemonic} {ins.op_str}")
                require(not ins.group(CS_GRP_RET), f"{name}: RAX reaches return")
                if full.intersection(ins.reg_name(r) for r in writes) or ins.group(CS_GRP_CALL):
                    killers.append(hex(at))
                    continue
                if ins.group(CS_GRP_JUMP):
                    require(ins.operands and ins.operands[0].type == X86_OP_IMM,
                            f"{name}: unknown branch before RAX kill")
                    pending.append(ins.operands[0].imm)
                    if ins.mnemonic == "jmp":
                        continue
                pending.append(ins.address + ins.size)
            require(killers, f"{name}: no RAX kill proven")
            return sorted(killers)
        require(by_addr[empty].mnemonic == "cmp" and
                by_addr[empty].operands[0].type == X86_OP_MEM and
                by_addr[empty].operands[0].mem.disp == layouts["FunctionOverride::CallChain"]["fields"]["CollectGarbage"]["offset"],
                f"{name}: empty successor does not immediately reset flags at GC check")
        require(not any(ins.group(CS_GRP_JUMP) and ins.operands and
                        ins.operands[0].type == X86_OP_IMM and
                        guard < ins.operands[0].imm < active
                        for ins in instructions), f"{name}: incoming branch inside guard")
        result[name]["rax_dead_before_use"] = {"active": prove_rax_dead(active), "empty": prove_rax_dead(empty)}
        result[name]["guard_bytes"] = pe.read_rva(guard, active - guard).hex()
        execute = addresses["ExecuteChain"]
        direct = [i.address for i in instructions
                  if i.group(CS_GRP_CALL) and i.operands and i.operands[0].type == X86_OP_IMM
                  and i.operands[0].imm == execute]
        scan = [r for r in range(start, end-4)
                if pe.read_rva(r,1) == b"\xe8" and r+5+unpack("<i",pe.read_rva(r+1,4),0)[0] == execute]
        require(len(direct)==1 and scan==direct,
                f"{name}: production ExecuteChain callsite scanner differs from decoded instruction")
        result[name]["execute_callsite"] = hex(direct[0])
        result[name]["guard_context"] = [describe(i) for i in instructions
                                         if guard - 48 <= i.address < active + 64]
        result[name]["empty_context"] = [describe(i) for i in instructions
                                         if empty <= i.address < empty + 96]
        directory_rva, directory_size = pe.exception_directory
        records = [row for row in struct.iter_unpack("<III", pe.read_rva(directory_rva, directory_size))
                   if row[0] == start and row[1] == end]
        require(len(records) == 1, f"no unique unwind record for {name}")
        unwind = records[0][2]
        header = pe.read_rva(unwind, 4)
        count = header[2]
        result[name]["unwind"] = {"rva": hex(unwind), "version": header[0] & 7,
                                  "flags": header[0] >> 3, "prologue_size": header[1],
                                  "slot_count": count, "frame": header[3],
                                  "header_and_slots": pe.read_rva(unwind, 4 + ((count + 1) & ~1) * 2).hex()}

    return result


def prove_before_invocation_frame(pe, pdb, ins, start, end, unwind, profiler=False):
    """Prove cold exact-frame descriptors against compiled PE/PDB evidence.

    Not permission to skip a loop. The two protected invocation return
    sites, preserved iterator and saved chain are independent of gate code.
    """
    from capstone import CS_AC_WRITE, CS_GRP_CALL, CS_GRP_JUMP
    from capstone.x86_const import X86_OP_MEM, X86_OP_IMM, X86_REG_RSP, X86_REG_RBP
    by = {i.address:i for i in ins}
    if profiler:
        expected=(0x1147e0,0x11545a,0x6ce410)
        save, slot, first, tail = 0x114823,0x58,0x1148e0,0x114a96
        calls, callee = (0x114904,0x114945),0xa7860
        setup=(0x1148c8, "488b7318")
        savebytes="48894c2458"
    else:
        expected=(0x1092d0,0x109fab,0x675380)
        save, slot, first, tail = 0x109313,0x68,0x1093e0,0x10961c
        calls, callee = (0x10945d,0x1094e7),0x54df00
        setup=(0x1093bd, "488b7718")
        savebytes="48894c2468"
    require((start,end,unwind)==expected,"mixed Before frame extent or unwind changed")
    require(by[save].bytes.hex()==savebytes and by[setup[0]].bytes.hex()==setup[1],
            "mixed Before chain or iterator origin changed")
    require(by[tail].bytes.hex()=="4883c608","mixed Before iterator step changed")
    if profiler:
        # Actual profiler getter precedes every per-observer temporary.
        # Its inputs do not depend on RAX/RCX: first writes precede any reads.
        require(pe.read_rva(first,5).hex()=="e80beef8ff" and
                by[first].operands[0].imm==0xa36f0,"profiled Before getter call changed")
        require(pe.read_rva(0xa36f0,18).hex()=="4883ec288b0d8282310165488b0425580000",
                "profiled getter scratch inputs changed")
        require(pe.read_rva(0x1148e5,11).hex()=="0fb69088a400009083cf20",
                "profiled active return/flags changed")
        require(pe.read_rva(tail,18).hex()=="4883c608483b75904c8b75b80f8538feffff",
                "profiled Before original next edge changed")
        require(pe.read_rva(0x114aa8,10).hex()=="488b4d00ff159e2d4f00",
                "profiled exit RCX kill/original unlock changed")
        require(not any(x.group(CS_GRP_JUMP) and x.operands and x.operands[0].type==X86_OP_IMM and
                        first<x.operands[0].imm<first+5 for x in ins),
                "incoming edge inside profiled getter call")
    # RSI and RSP remain stable at both actual callback return PCs.
    # RBP is RSP+0x100 in both matched frames; check direct stack aliases.
    for x in ins:
        if not first<=x.address<tail:
            continue
        _,writes=x.regs_access()
        require(not {"rsi","esi","si","sil","rsp","esp","sp","spl"}.intersection(x.reg_name(r) for r in writes
                if not (x.group(CS_GRP_CALL) and x.reg_name(r) in ("rsp","esp","sp","spl"))),
                "mixed Before frame register changed")
        for op in x.operands:
            if op.type==X86_OP_MEM and op.access & CS_AC_WRITE and op.mem.base in (X86_REG_RSP,X86_REG_RBP):
                offset=op.mem.disp+(0x100 if op.mem.base==X86_REG_RBP else 0)
                require(offset+op.size<=slot or offset>=slot+8,"mixed Before chain slot overwritten")
    returns=[]
    for at in calls:
        x=by[at]
        require(x.group(CS_GRP_CALL) and x.operands[0].type==X86_OP_IMM and x.operands[0].imm==callee,
                "mixed Before protected call changed")
        returns.append(hex(x.address+x.size))
    # Matched PDB symbol of the protected invocation itself (official
    # lua_pcall, pinned sol protected_function wrapper calling lua_pcall).
    names=[]
    for name,section,offset in pdb.public_records(pe):
        if 1<=section<=len(pe.sections) and pe.sections[section-1][2]+offset==callee:
            names.append(name)
    require(any("lua_pcall" in name for name in names) if not profiler else
            any("protected_function" in name for name in names),
            "mixed Before protected invocation symbol not proven")
    result={"frame":[hex(start),hex(end)],"unwind":hex(unwind),"chain_stack_offset":hex(slot),
            "iterator":"rsi","before_returns":returns,"protected_invocation":names[:8],
            "scope":"COLD_FRAME_IDENTITY_ONLY; live JIT unwind and skip admission not proven"}
    print("MIXED BEFORE FRAME PROOF:",json.dumps(result),flush=True)
    return result


def prove_after_invocation_frame(pe, pdb, ins, start, end, unwind, profiler=False):
    """Independently prove the After invocation and both island continuations.

    The original function and all shared preparation/cleanup remain stock.
    Exact frame, saved chain, phase membership and post-original demand are
    separate from the already admitted Before path.
    """
    from capstone import CS_AC_WRITE, CS_GRP_CALL, CS_GRP_JUMP, CS_GRP_RET
    from capstone.x86_const import X86_OP_MEM, X86_OP_IMM, X86_OP_REG, X86_REG_RSP, X86_REG_RBP
    by = {i.address:i for i in ins}
    if profiler:
        expected=(0x1147e0,0x11545a,0x6ce410)
        save, slot, first, tail, back = 0x114823,0x58,0x115090,0x1152a5,0x1152ac
        calls, callee = (0x1150ba,0x11515d),0xa7860
        stock="e85be6f8ff"
        savebytes="48894c2458"
        active=first+5
        require(pe.read_rva(callee,1)!=b"", "profiled protected invocation unavailable")
        require(pe.read_rva(0xa36f0,18).hex()=="4883ec288b0d8282310165488b0425580000",
                "profiled After getter scratch inputs changed")
        require(by[first].operands[0].imm==0xa36f0 and
                pe.read_rva(active,11).hex()=="0fb69088a400009083cf04",
                "profiled After getter/flags changed")
    else:
        expected=(0x1092d0,0x109fab,0x675380)
        save, slot, first, tail, back = 0x109313,0x68,0x109b70,0x109e1a,0x109e23
        calls, callee = (0x109bee,0x109ccd),0x54df00
        stock="488b3e8b4710"
        savebytes="48894c2468"
        active=first+6
    require((start,end,unwind)==expected,"After frame extent or unwind changed")
    require(by[save].bytes.hex()==savebytes,"After chain save changed")
    require(pe.read_rva(first,len(bytes.fromhex(stock))).hex()==stock,"After entry span changed")
    require(active in by and by[tail].bytes.hex()=="4883c608" and
            by[back].mnemonic=="jne" and by[back].operands[0].imm==first,
            "After iterator advance/backedge changed")
    require(not any(x.group(CS_GRP_JUMP) and x.operands and x.operands[0].type==X86_OP_IMM and
                    first<x.operands[0].imm<active for x in ins),
            "incoming edge inside After entry")
    # Locate the actual After vector origin (PDB offset 48 + vector begin 8).
    # The base must derive from the saved chain; no intervening base write.
    setups=[x for x in ins if first-0x200<=x.address<first and x.mnemonic=="mov" and
            len(x.operands)==2 and x.operands[0].type==X86_OP_REG and
            x.reg_name(x.operands[0].reg)=="rsi" and x.operands[1].type==X86_OP_MEM and
            x.operands[1].mem.disp==0x38 and not x.operands[1].mem.index]
    require(len(setups)==1,"After vector iterator origin missing or ambiguous")
    setup=setups[0]; base=setup.operands[1].mem.base
    previous=[x for x in ins if setup.address-0x300<=x.address<setup.address and
              base in x.regs_access()[1]]
    require(previous,"After vector base origin missing")
    origin=previous[-1]
    require(origin.mnemonic=="mov" and len(origin.operands)==2 and
            origin.operands[0].type==X86_OP_REG and origin.operands[0].reg==base and
            origin.operands[1].type==X86_OP_MEM and
            origin.operands[1].mem.base==X86_REG_RSP and origin.operands[1].mem.disp==slot,
            f"After vector base is not saved chain: {origin.address:#x} {origin.mnemonic} {origin.op_str}")
    for x in ins:
        if setup.address<x.address<first:
            require(not {"rsi","esi","si","sil"}.intersection(x.reg_name(r) for r in x.regs_access()[1]),
                    "After iterator overwritten before loop")
        if not save<x.address<tail: continue
        _,writes=x.regs_access()
        require(not {"rsp","esp","sp","spl"}.intersection(x.reg_name(r) for r in writes
                if not (x.group(CS_GRP_CALL) and x.reg_name(r) in ("rsp","esp","sp","spl"))),
                "After frame stack pointer changed")
        if first<=x.address:
            require(not {"rsi","esi","si","sil"}.intersection(x.reg_name(r) for r in writes),
                    "After callback iterator changed")
        for op in x.operands:
            if op.type==X86_OP_MEM and op.access & CS_AC_WRITE and op.mem.base in (X86_REG_RSP,X86_REG_RBP):
                offset=op.mem.disp+(0x100 if op.mem.base==X86_REG_RBP else 0)
                require(offset+op.size<=slot or offset>=slot+8,
                        f"After saved chain slot overwritten at {x.address:#x}")
    returns=[]
    for at in calls:
        x=by[at]
        require(x.group(CS_GRP_CALL) and x.operands[0].type==X86_OP_IMM and x.operands[0].imm==callee,
                "After protected invocation changed")
        returns.append(hex(x.address+x.size))
    names=[name for name,section,offset in pdb.public_records(pe)
           if 1<=section<=len(pe.sections) and pe.sections[section-1][2]+offset==callee]
    require(any("protected_function" in x for x in names) if profiler else any("lua_pcall" in x for x in names),
            "After protected invocation symbol missing")
    # The skip edge may not consume clobbered volatile scratch. A known
    # no-argument getter on the profiler loop kills both RAX and RCX.
    def dead(entry, aliases, full, call_argument):
        pending, seen, kills=[entry],set(),[]
        while pending:
            at=pending.pop()
            if at in seen: continue
            seen.add(at)
            x=by.get(at)
            require(x is not None,"unknown After successor")
            rd,wr=x.regs_access()
            require(not aliases.intersection(x.reg_name(r) for r in rd),
                    f"After scratch live at {at:#x}: {x.mnemonic} {x.op_str}")
            if full.intersection(x.reg_name(r) for r in wr):
                require(x.mnemonic in ("mov","lea","movzx","movsxd","pop"),"unproven After scratch kill")
                kills.append(hex(at));continue
            if x.group(CS_GRP_CALL):
                known_getter=profiler and x.operands[0].type==X86_OP_IMM and x.operands[0].imm==0xa36f0
                require(not call_argument or known_getter,"After scratch live as call argument")
                kills.append(hex(at));continue
            require(not x.group(CS_GRP_RET),"After scratch reaches return")
            if x.group(CS_GRP_JUMP):
                require(x.operands and x.operands[0].type==X86_OP_IMM,"indirect After successor")
                pending.append(x.operands[0].imm)
                if x.mnemonic=="jmp":continue
            pending.append(at+x.size)
        require(kills,"no After scratch kill")
        return sorted(kills)
    rcx={"rcx","ecx","cx","cl","ch"};rax={"rax","eax","ax","al","ah"}
    scratch={"next_rcx":dead(tail,rcx,{"rcx","ecx"},True),
             "next_rax":dead(tail,rax,{"rax","eax"},False)}
    if not profiler: scratch["active_rcx"]=dead(active,rcx,{"rcx","ecx"},True)
    result={"frame":[hex(start),hex(end)],"unwind":hex(unwind),"chain_stack_offset":hex(slot),
            "iterator":"rsi","origin":hex(origin.address),"setup":hex(setup.address),
            "after_returns":returns,"guard":hex(first),"active":hex(active),"next":hex(tail),
            "stock":stock,"tail_bytes":pe.read_rva(tail,back+by[back].size-tail).hex(),
            "scratch":scratch,"protected_invocation":names[:8],
            "scope":"AFTER FRAME AND SCRATCH EVIDENCE; live installation separate"}
    print("INDIVIDUAL AFTER FRAME PROOF:",json.dumps(result),flush=True)
    return result


def observer_loop_evidence(pe, matches, layouts, pdb):
    """Locate actual observer callback loop evidence in the matched binary.

    This is intentionally read-only. A chain-wide ExecuteScope does not
    identify the individual Context invoking a managed bind. Do not grant
    a mixed-chain sleep authorization based on a count or a guessed slot.
    """
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_GRP_CALL, CS_GRP_JUMP
    from capstone.x86_const import X86_OP_IMM, X86_OP_MEM, X86_REG_RIP
    cs = Cs(CS_ARCH_X86, CS_MODE_64)
    cs.detail = True
    start = int(matches["ExecuteChain"][0]["rva"], 16)
    records = {a: (b, u) for a, b, u in struct.iter_unpack(
        "<III", pe.read_rva(*pe.exception_directory))}
    # MSVC may emit a short entry thunk. Follow only a decoded direct jump
    # to an independently recorded function entry, never an arbitrary RVA.
    path = []
    for _ in range(4):
        require(start in records and start not in path,
                "ExecuteChain body lacks independent unwind extent")
        path.append(start)
        end, unwind = records[start]
        ins = list(cs.disasm(pe.read_rva(start, end-start), start))
        require(ins and ins[-1].address + ins[-1].size == end,
                "ExecuteChain partial body decode")
        if (ins[0].mnemonic == "jmp" and ins[0].operands and
                ins[0].operands[0].type == X86_OP_IMM):
            start = ins[0].operands[0].imm
            continue
        break
    else:
        raise ValueError("ExecuteChain thunk depth exceeded")
    symbols = {}
    for name, section, offset in pdb.public_records(pe):
        if 1 <= section <= len(pe.sections):
            symbols.setdefault(pe.sections[section-1][2]+offset, []).append(name)
    imports = pe.imports()
    chain = layouts["FunctionOverride::CallChain"]
    context = layouts["FunctionOverride::Context"]
    def describe(i):
        reads, writes = i.regs_access()
        item = {"rva":hex(i.address), "bytes":i.bytes.hex(),
                "instruction":f"{i.mnemonic} {i.op_str}",
                "reads":[i.reg_name(r) for r in reads],
                "writes":[i.reg_name(r) for r in writes]}
        if i.group(CS_GRP_CALL) and i.operands:
            op = i.operands[0]
            if op.type == X86_OP_IMM:
                item["callee_symbols"] = symbols.get(op.imm, [])[:4]
            elif op.type == X86_OP_MEM and op.mem.base == X86_REG_RIP:
                target = i.address+i.size+op.mem.disp
                item["import"] = imports.get(target)
        return item
    by_address = {i.address:i for i in ins}
    # A backwards conditional edge with a call in its interval is a
    # candidate callback loop, not proof that the call invokes Lua or that
    # the current iterator is a particular Context. Report its exact
    # instructions and live registers for the next admission step.
    loops = []
    for i in ins:
        if not i.group(CS_GRP_JUMP) or i.mnemonic == "jmp" or not i.operands:
            continue
        op = i.operands[0]
        if op.type != X86_OP_IMM or not start <= op.imm < i.address:
            continue
        require(op.imm in by_address, "loop target not an instruction boundary")
        body = [x for x in ins if op.imm <= x.address <= i.address]
        if not any(x.group(CS_GRP_CALL) for x in body):
            continue
        # Bound diagnostics, not eligibility. Large/ambiguous loops still
        # report their entry and call sites; no machine code is generated.
        loops.append({"start":hex(op.imm), "backedge":hex(i.address),
                      "instruction_count":len(body),
                      "calls":[describe(x) for x in body if x.group(CS_GRP_CALL)],
                      "context":[describe(x) for x in body[:160]],
                      "truncated":len(body)>160})
    # Confirm the observed original iterator/Context load and exact tail.
    # The skip boundary is not a hook authorization: record adjacent blocks
    # for full register/cleanup/unwind proof without editing the CET image.
    before = next((x for x in loops if x["start"]=="0x1093e0"), None)
    require(before is not None and before["backedge"]=="0x109625",
            "Before candidate moved")
    require(pe.read_rva(0x1093e0,6)==bytes.fromhex("488b3e8b4710"),
            "Before Context load changed")
    require(pe.read_rva(0x10961c,15)==bytes.fromhex("4883c608483b7424700f85b5fdffff"),
            "Before iterator tail changed")
    require(not any(x.group(CS_GRP_JUMP) and x.operands and
                    x.operands[0].type==X86_OP_IMM and
                    0x1093e0<x.operands[0].imm<0x1093e6 for x in ins),
            "incoming edge into Context load")
    # The native individual island uses RAX/RCX only (besides the
    # original RDI Context load). Verify both actual resume paths.
    from capstone import CS_GRP_RET
    def dead_on_path(entry, aliases, full, call_argument):
        pending, seen, kills = [entry], set(), []
        while pending:
            at=pending.pop()
            if at in seen: continue
            seen.add(at)
            x=by_address.get(at)
            require(x is not None, "unknown individual guard successor")
            rd, wr=x.regs_access()
            require(not aliases.intersection(x.reg_name(r) for r in rd),
                    f"individual guard scratch live at {at:#x}: {x.mnemonic} {x.op_str}")
            if full.intersection(x.reg_name(r) for r in wr):
                require(x.mnemonic in ("mov","lea","movzx","movsxd","pop"),
                        "unproven scratch register kill")
                kills.append(hex(at));continue
            if x.group(CS_GRP_CALL):
                require(not call_argument, "scratch is live as Win64 call argument")
                kills.append(hex(at));continue
            require(not x.group(CS_GRP_RET), "scratch reaches return")
            if x.group(CS_GRP_JUMP):
                require(x.operands and x.operands[0].type==X86_OP_IMM,
                        "indirect branch before scratch kill")
                pending.append(x.operands[0].imm)
                if x.mnemonic=="jmp":continue
            pending.append(at+x.size)
        require(kills, "no scratch kill")
        return sorted(kills)
    rcx={"rcx","ecx","cx","cl","ch"}
    rax={"rax","eax","ax","al","ah"}
    scratch={"active_rcx":dead_on_path(0x1093e6,rcx,{"rcx","ecx"},True),
             "next_rcx":dead_on_path(0x10961c,rcx,{"rcx","ecx"},True),
             "next_rax":dead_on_path(0x10961c,rax,{"rax","eax"},False)}
    print("INDIVIDUAL BEFORE SCRATCH PROOF:",json.dumps(scratch),flush=True)
    print("BEFORE LOOP NEIGHBORHOOD:",json.dumps({
        "entry_setup":[describe(x) for x in ins if start<=x.address<0x1093e0],
        "loop_exit":[describe(x) for x in ins if 0x10962b<=x.address<0x109720]}),flush=True)
    frame_proof=prove_before_invocation_frame(pe,pdb,ins,start,end,unwind)
    after_proof=prove_after_invocation_frame(pe,pdb,ins,start,end,unwind)
    return {"after_invocation_frame":after_proof,"entry_path":[hex(x) for x in path],
            "before_invocation_frame":frame_proof,
            "body_extent":[hex(start),hex(end)],"unwind_rva":hex(unwind),
            "before_offset":chain["fields"]["Before"]["offset"],
            "after_offset":chain["fields"]["After"]["offset"],
            "script_function_offset":context["fields"]["ScriptFunction"]["offset"],
            "candidate_loops":loops,
            "scope":"READ_ONLY_CANDIDATE_EVIDENCE; exact individual slot identity and skip edge NOT PROVEN"}


def personality_proof(pe, matches, pdb):
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_GRP_CALL, CS_GRP_JUMP
    from capstone.x86_const import X86_OP_MEM, X86_OP_IMM, X86_REG_RIP
    cs = Cs(CS_ARCH_X86, CS_MODE_64)
    cs.detail = True
    imports = pe.imports()
    records = list(struct.iter_unpack("<III", pe.read_rva(*pe.exception_directory)))
    by_start = {begin: (end, unwind) for begin, end, unwind in records}
    symbols = {}
    for name, section, offset in pdb.public_records(pe):
        if 1 <= section <= len(pe.sections):
            symbols.setdefault(pe.sections[section-1][2] + offset, []).append(name)

    def trace(start, depth=0, seen=None):
        seen = set() if seen is None else seen
        if start in seen or depth > 3:
            return {"rva": hex(start), "limited": True}
        seen.add(start)
        end = by_start.get(start, (start + 16, 0))[0]
        size = min(end - start, 512)
        result = {"rva": hex(start), "symbols": symbols.get(start, []), "edges": []}
        for ins in cs.disasm(pe.read_rva(start, size), start):
            if not (ins.group(CS_GRP_CALL) or ins.group(CS_GRP_JUMP)) or not ins.operands:
                continue
            op = ins.operands[0]
            if op.type == X86_OP_MEM and op.mem.base == X86_REG_RIP:
                target = ins.address + ins.size + op.mem.disp
                if target in imports:
                    result["edges"].append({"at": hex(ins.address), "import": imports[target]})
            elif op.type == X86_OP_IMM and (ins.group(CS_GRP_CALL) or ins.mnemonic == "jmp"):
                target = op.imm
                if start <= target < end:
                    continue
                try:
                    result["edges"].append({"at": hex(ins.address), "target": trace(target, depth+1, seen)})
                except ValueError:
                    result["edges"].append({"at": hex(ins.address), "unresolved_rva": hex(target)})
        return result

    result = {}
    for name in ("HookRunPureScriptFunction", "HandleOverridenFunction", "ExecuteChain", "Clear"):
        start = int(matches[name][0]["rva"], 16)
        require(start in by_start, f"missing unwind record: {name}")
        end, unwind = by_start[start]
        header = pe.read_rva(unwind, 4)
        flags = header[0] >> 3
        item = {"function_rva": hex(start), "unwind_rva": hex(unwind), "flags": flags}
        if flags & 3 and not flags & 4:
            tail = unwind + 4 + ((header[2]+1)&~1)*2
            handler, = unpack("<I", pe.read_rva(tail, 4), 0)
            item.update(handler_rva=hex(handler), handler_data_rva=hex(tail+4),
                        handler_data_prefix=pe.read_rva(tail+4, 16).hex(),
                        handler=trace(handler))
        result[name] = item
    return {"exception_imports": sorted(v for v in imports.values()
        if any(k in v.lower() for k in ("handler", "cxxthrow", "unwind"))), "functions": result}


def lock_proof(pe, matches, layouts, branches, pdb, pdb_path, pdbutil, clear_site=0x107f0c):
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_GRP_CALL, CS_GRP_JUMP, CS_GRP_RET
    from capstone.x86_const import X86_OP_MEM, X86_OP_IMM, X86_OP_REG, X86_REG_RIP
    cs = Cs(CS_ARCH_X86, CS_MODE_64)
    cs.detail = True
    imports = pe.imports()
    symbols = {}
    for name, segment, offset in pdb.public_records(pe):
        if 1 <= segment <= len(pe.sections):
            symbols.setdefault(pe.sections[segment-1][2]+offset, []).append(name)
    types = TypeLayouts(pdb, pdb_path, pdbutil)
    owner = layouts["FunctionOverride"]
    lock = owner["fields"]["m_lock"]
    mutex = types.layout(types.member_index(lock))
    require(mutex["size"] == 8 and mutex["fields"].get("_Myhandle", {}).get("offset") == 0,
            f"unexpected compiled shared mutex ABI: {mutex}")
    offset = lock["offset"]
    ops = {"AcquireSRWLockShared":"_Smtx_lock_shared",
           "ReleaseSRWLockShared":"_Smtx_unlock_shared",
           "AcquireSRWLockExclusive":"_Smtx_lock_exclusive",
           "ReleaseSRWLockExclusive":"_Smtx_unlock_exclusive"}

    def operation(ins):
        if not ins.group(CS_GRP_CALL) or not ins.operands:
            return None
        op = ins.operands[0]
        if op.type == X86_OP_IMM:
            target = op.imm
            names = symbols.get(target, [])
            # Confirm the actual imported symbol, not merely a PDB name.
            first = next(cs.disasm(pe.read_rva(target, 15), target), None)
            if not first or first.mnemonic != "jmp" or not first.operands:
                return None
            op = first.operands[0]
            if op.type != X86_OP_MEM or op.mem.base != X86_REG_RIP:
                return None
            imported = imports.get(first.address+first.size+op.mem.disp, "")
        elif op.type == X86_OP_MEM and op.mem.base == X86_REG_RIP:
            imported = imports.get(ins.address+ins.size+op.mem.disp, "")
        else:
            return None
        dll, _, name = imported.partition("!")
        return ops.get(name) if dll.lower() == "kernel32.dll" else None

    result = {}
    for name in ("HookRunPureScriptFunction", "HandleOverridenFunction", "Clear", "Override"):
        start, end = pe.function_extent(int(matches[name][0]["rva"],16))
        instructions = list(cs.disasm(pe.read_rva(start,end-start), start))
        by_addr = {i.address:i for i in instructions}
        lock_calls = [(i,operation(i)) for i in instructions if i.group(CS_GRP_CALL)]
        lock_calls = [(i,op) for i,op in lock_calls if op]
        print("LOCK CALLS", name, [(hex(i.address),op) for i,op in lock_calls],flush=True)
        guard = int(branches[name]["compare_rva"],16) if name in branches else None
        expected = "_Smtx_lock_shared" if guard else "_Smtx_lock_exclusive"
        acquires = [i for i,op in lock_calls if op==expected and (guard is None or i.address<guard)]
        for i in acquires:
            index = instructions.index(i)
            print("LOCK ACQUIRE CONTEXT",name,[(hex(j.address),j.mnemonic,j.op_str)
                    for j in instructions[max(0,index-16):index+2]],flush=True)
        require(len(acquires)==1,f"{name}: no unique compiled {expected} before guard")
        acquire=acquires[0]
        # Backtrack the argument to a direct LEA of the verified lock member.
        # Stop on unknown writes or branches, never guess a register origin.
        reg = "rcx"
        index=instructions.index(acquire)
        lea=None
        for ins in reversed(instructions[max(0,index-16):index]):
            if ins.group(CS_GRP_JUMP) or ins.group(CS_GRP_CALL):
                break
            reads,writes=ins.regs_access()
            if reg not in [ins.reg_name(v) for v in writes]:
                continue
            if len(ins.operands)==2 and ins.operands[0].type==X86_OP_REG:
                src=ins.operands[1]
                if ins.mnemonic=="mov" and src.type==X86_OP_REG:
                    reg=ins.reg_name(src.reg)
                    continue
                if ins.mnemonic=="lea" and src.type==X86_OP_MEM and src.mem.disp==offset and not src.mem.index:
                    lea=ins
                elif ins.mnemonic=="add" and src.type==X86_OP_IMM and src.imm==offset:
                    lea=ins
            break
        require(lea is not None,f"{name}: lock argument is not proven member +{offset:#x}")
        owner_reg=lea.reg_name(lea.operands[1].mem.base if lea.mnemonic=="lea" else lea.operands[0].reg)
        singleton=None
        # Find the last assignment to the base register before the LEA.
        # Report direct RIP-relative owner loads; entry-this for Override
        # is independently source-defined. Branch dominance is tested below.
        for ins in reversed(instructions[:instructions.index(lea)]):
            if owner_reg not in [ins.reg_name(v) for v in ins.regs_access()[1]]:
                continue
            if ins.mnemonic=="mov" and len(ins.operands)==2:
                src=ins.operands[1]
                if src.type==X86_OP_MEM and src.mem.base==X86_REG_RIP:
                    singleton=ins.address+ins.size+src.mem.disp
            break
        item={"acquire_rva":hex(acquire.address),"operation":expected,"lock_argument":f"{lea.mnemonic} {lea.op_str}",
              "member_offset":offset,"owner_register":owner_reg,"singleton_slot":hex(singleton) if singleton is not None else None,
              "lock_calls":[{"rva":hex(i.address),"operation":op} for i,op in lock_calls]}
        protected_sites = ([guard, int(branches[name]["execute_callsite"],16)] if guard is not None
                           else [clear_site] if name=="Clear" and clear_site is not None else [])
        for protected in protected_sites:
            calls={i.address:op for i,op in lock_calls}
            pending=[(start,False)];seen=set();arrivals=set()
            while pending:
                at,held=pending.pop()
                if (at,held) in seen:continue
                seen.add((at,held))
                if at==protected:
                    arrivals.add(held);continue
                ins=by_addr.get(at)
                if ins is None or ins.group(CS_GRP_RET):continue
                op=calls.get(at)
                if op==expected:held=True
                if op in ("_Smtx_unlock_shared","_Smtx_unlock_exclusive"):held=False
                if ins.group(CS_GRP_JUMP):
                    require(ins.operands and ins.operands[0].type==X86_OP_IMM,
                            f"{name}: indirect branch before protected-site proof at {at:#x}")
                    pending.append((ins.operands[0].imm,held))
                    if ins.mnemonic=="jmp":continue
                pending.append((at+ins.size,held))
            require(arrivals=={True},f"{name}: site {protected:#x} not dominated by acquisition: {arrivals}")
        if protected_sites:
            item["normal_paths_protected_sites_held"]=[hex(x) for x in protected_sites]
            if guard is not None:item["normal_paths_guard_held"]=True
        result[name]=item
    slots=[result[k]["singleton_slot"] for k in ("HookRunPureScriptFunction","HandleOverridenFunction","Clear")]
    require(None not in slots and len(set(slots))==1,f"singleton owner loads not proven common: {slots}")
    return {"mutex":mutex,"singleton_slot":slots[0],"functions":result,
            "scope":"normal guard paths and compiled CRT lock ABI; singleton destruction/lifetime and entry patching not proven"}


def check_pair(pe, pdb):
    require(pe.identity == pdb.identity, "PE/PDB GUID or age mismatch")


def owner_layout_proof(pe, pdb, pdb_path, pdbutil, layouts, locks, verify_stock_constants=True):
    """Prove compiled embedded owner identity, not its runtime lifetime."""
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_AC_WRITE
    from capstone.x86_const import X86_OP_MEM, X86_REG_RIP

    types = TypeLayouts(pdb, pdb_path, pdbutil)
    owner = types.named("CET")
    vm = types.named("LuaVM")
    scripting = types.named("Scripting")
    override = layouts["FunctionOverride"]
    chain = ((owner, "m_vm", vm), (vm, "m_scripting", scripting),
             (scripting, "m_override", override))
    members = []
    relative = 0
    for outer, name, inner in chain:
        require(name in outer["fields"], f"{outer['name']}.{name} not found")
        member = outer["fields"][name]
        require(types.full_index(types.member_index(member)) == int(inner["type_index"], 16),
                f"{outer['name']}.{name} is not embedded {inner['name']}")
        require(member["offset"] + inner["size"] <= outer["size"],
                f"{outer['name']}.{name} exceeds enclosing object")
        members.append({"owner": outer["name"], "member": name, "offset": member["offset"],
                        "embedded_type": inner["name"], "embedded_size": inner["size"]})
        relative += member["offset"]
    owner_offset, owner_index = types.field(int(owner["type_index"], 16),
                                           ("m_vm", "m_scripting", "m_override"))
    require(owner_offset == relative and types.full_index(owner_index) == int(override["type_index"], 16),
            "nested owner path inconsistent")
    lock_offset, lock_type = types.field(int(owner["type_index"], 16),
                                        ("m_vm", "m_scripting", "m_override", "m_lock"))
    mutex = types.layout(lock_type)
    require(lock_offset == relative + override["fields"]["m_lock"]["offset"] and
            mutex["size"] == locks["mutex"]["size"] and lock_offset + mutex["size"] <= owner["size"],
            "nested lock does not match verified dispatcher mutex")
    back = override["fields"]["m_pScripting"]
    require(types.full_index(types.pointer_target(types.member_index(back))) == int(scripting["type_index"], 16),
            "FunctionOverride back pointer does not identify enclosing Scripting")
    # Targeted compiled evidence for the source-defined lifetime functions.
    # Inlining and indirect stores can conceal writes: never treat absence
    # here as proof of no other writer, or as permission for live attachment.
    slot = int(locks["singleton_slot"], 16)
    prefixes = {"FunctionOverride ctor": "??0FunctionOverride@@",
                "FunctionOverride dtor": "??1FunctionOverride@@",
                "Scripting ctor": "??0Scripting@@", "Scripting dtor": "??1Scripting@@",
                "LuaVM ctor": "??0LuaVM@@", "LuaVM dtor": "??1LuaVM@@",
                "CET ctor": "??0CET@@", "CET dtor": "??1CET@@",
                "CET Initialize": "?Initialize@CET@@", "CET Shutdown": "?Shutdown@CET@@"}
    candidates = {key: [] for key in prefixes}
    for name, section, offset in pdb.public_records(pe):
        for label, prefix in prefixes.items():
            if not name.startswith(prefix):
                continue
            item = pe.function(section, offset)
            item["symbol"] = name
            if item not in candidates[label]:
                candidates[label].append(item)
    cs = Cs(CS_ARCH_X86, CS_MODE_64)
    cs.detail = True
    for matches in candidates.values():
        for item in matches:
            start = int(item["rva"], 16)
            try:
                _, end = pe.function_extent(start)
            except ValueError:
                item["scope"] = "no exact runtime-function extent; not inspected"
                continue
            instructions = list(cs.disasm(pe.read_rva(start, end-start), start))
            item["singleton_references"] = [
                {"rva": hex(ins.address), "instruction": f"{ins.mnemonic} {ins.op_str}",
                 "write": bool(op.access & CS_AC_WRITE)}
                for ins in instructions for op in ins.operands
                if op.type == X86_OP_MEM and op.mem.base == X86_REG_RIP and
                ins.address + ins.size + op.mem.disp == slot]
    # The file-static owning unique_ptr is different from FunctionOverride's
    # observer pointer. Resolve its exact data symbol and embedded pointer
    # type in the matched PDB. Report unresolved records rather than infer an
    # address from a neighbouring global or a source-only symbol.
    root_candidates = []
    slot_candidates = []
    for name, type_index, rva, flags in global_data_records(pdb, pe):
        if name == "s_pInstance" or name.startswith("?s_pInstance@@"):
            if type_index not in types.classes:
                continue
            full = types.layout(type_index)
            if not full["name"].startswith("std::unique_ptr<CET,"):
                continue
            member_off, pointer_type = types.field(int(full["type_index"],16), ("_Mypair", "_Myval2"))
            require(types.full_index(types.pointer_target(pointer_type)) == int(owner["type_index"],16),
                    "root singleton unique_ptr does not own exact CET")
            require(member_off + 8 <= full["size"] and flags & 0x80000000,
                    "root singleton storage invalid")
            record = {"symbol": name, "object_rva": hex(rva), "pointer_rva": hex(rva+member_off),
                      "pointer_offset": member_off, "owner_type": full["name"]}
            if record not in root_candidates:
                root_candidates.append(record)
        if name == "s_pOverride" or name.startswith("?s_pOverride@@"):
            if type_index in types.types and types.types[type_index][0] == 0x1002:
                if types.full_index(types.pointer_target(type_index)) == int(override["type_index"],16):
                    record = {"symbol": name, "rva": hex(rva)}
                    if record not in slot_candidates:
                        slot_candidates.append(record)
    require(len(root_candidates)==1 and len(slot_candidates)==1 and
            int(slot_candidates[0]["rva"],16)==slot,
            "unique compiled root and override singleton data identity not proven")
    initialized = vm["fields"].get("m_initialized")
    require(initialized is not None and initialized["type"].startswith("0x0030"),
            "LuaVM startup-complete marker is not a compiled bool")
    init_offset = chain[0][0]["fields"]["m_vm"]["offset"] + initialized["offset"]
    require(initialized["offset"] < vm["size"] and init_offset < owner["size"],
            "startup-complete marker outside embedded LuaVM")
    # Cross-check the exact constants consumed by the actual native owner probe.
    native_header = Path(__file__).resolve().parent.parent / "include" / "CETDispatchIdentity.hpp"
    native_text = native_header.read_text(encoding="utf-8")
    expected = {"RootSlot": int(root_candidates[0]["pointer_rva"],16),
                "OverrideSlot": slot, "CETSize": owner["size"],
                "ScriptingOffset": sum(x["offset"] for x in members[:2]),
                "OverrideOffset": relative, "MutexOffset": lock_offset,
                "ScriptingBackPointer": back["offset"], "StartupMarker": init_offset}
    for key,value in expected.items() if verify_stock_constants else ():
        found = re.findall(r"static constexpr uint32_t\s+"+key+r"\s*=\s*(0x[0-9a-fA-F]+|[0-9]+)\s*;", native_text)
        require(len(found)==1 and int(found[0],0)==value, f"native owner constant mismatch: {key}")
    return {"startup_marker_cet_offset": init_offset,
            "startup_marker_vm_offset": initialized["offset"],
            "root_singleton_candidates": root_candidates,
            "override_singleton_data_symbols": slot_candidates,
            "embedded_members": members, "cet_size": owner["size"],
            "override_relative_offset": relative, "mutex_relative_offset": lock_offset,
            "scripting_back_pointer_offset": back["offset"], "singleton_slot": hex(slot),
            "lifetime_symbol_evidence": candidates,
            "scope": "compiled embedding and targeted symbol references; live owner lifetime and complete writer graph NOT PROVEN"}


def inspect(release, symbols, pdbutil=None):
    with checked_archive(release, RELEASE["cet_1.37.1.zip"]) as z:
        names = [n for n in z.namelist()
                 if Path(n.replace("\\", "/")).name.lower() == "cyber_engine_tweaks.asi"]
        require(len(names) == 1, "official CET ASI missing or ambiguous")
        image = z.read(names[0])
    pe = PE(image)
    with checked_archive(symbols, RELEASE["windows-latest-x64-release-pdb.zip"]) as z:
        candidates = [n for n in z.namelist() if n.lower().endswith(".pdb")]
        matching = []
        for name in candidates:
            pdb = PDB(z.read(name))
            if pdb.identity == pe.identity:
                matching.append((name, pdb))
        require(len(matching) == 1, "no unique official PDB matches actual CET ASI")
        pdb_name, pdb = matching[0]
    check_pair(pe, pdb)
    # Negative control against the actual release identity, no new files.
    wrong = object.__new__(PDB)
    wrong.identity = (pdb.identity[0], pdb.identity[1] + 1)
    try:
        check_pair(pe, wrong)
    except ValueError:
        pass
    else:
        raise AssertionError("mismatched PDB was accepted")
    matches = {target: [] for target in TARGETS}
    for name, section, offset in pdb.public_records(pe):
        for target, prefix in TARGETS.items():
            if name.startswith(prefix):
                evidence = pe.function(section, offset)
                evidence["symbol"] = name
                if evidence not in matches[target]:
                    matches[target].append(evidence)
    layouts, branches, personalities, locks, ownership, observer_loops = None, None, None, None, None, None
    if pdbutil is not None:
        require(all(len(v) == 1 for v in matches.values()), "unresolved dispatcher symbols")
        with tempfile.TemporaryDirectory() as tmp:
            pdb_path = Path(tmp) / "verified.pdb"
            pdb_path.write_bytes(pdb.data)
            layouts = class_layouts(pdb, pdb_path, pdbutil)
        print("VERIFIED COMPILED LAYOUTS:", json.dumps(layouts), flush=True)
        branches = branch_proof(pe, matches, layouts)
        observer_loops = observer_loop_evidence(pe, matches, layouts, pdb)
        print("OBSERVER LOOP CANDIDATE EVIDENCE:", json.dumps(observer_loops), flush=True)
        require(pe.read_rva(0x107f0c,5)==bytes.fromhex("498b5c2430"),
                "production Clear locked instruction differs")
        personalities = personality_proof(pe, matches, pdb)
        print("VERIFIED EXCEPTION PERSONALITIES:", json.dumps(personalities), flush=True)
        with tempfile.TemporaryDirectory() as tmp:
            pdb_path = Path(tmp) / "verified.pdb"
            pdb_path.write_bytes(pdb.data)
            locks = lock_proof(pe, matches, layouts, branches, pdb, pdb_path, pdbutil)
            ownership = owner_layout_proof(pe, pdb, pdb_path, pdbutil, layouts, locks)
        print("VERIFIED COMPILED OWNER EMBEDDING:", json.dumps(ownership), flush=True)
        print("VERIFIED DISPATCH LOCK:", json.dumps(locks), flush=True)
        field = layouts["FunctionOverride::CallChain"]["fields"]["IsEmpty"]
        original_offset = field["offset"]
        field["offset"] = layouts["FunctionOverride::CallChain"]["size"] + 4096
        try:
            branch_proof(pe, matches, layouts)
        except ValueError:
            pass
        else:
            raise AssertionError("wrong CallChain member offset accepted")
        finally:
            field["offset"] = original_offset
    return {
        "layouts": layouts,
        "pre_marshalling_branches": branches,
        "observer_loop_candidate_evidence": observer_loops,
        "exception_personalities": personalities,
        "dispatch_lock": locks,
        "embedded_owner": ownership,
        "wrong_offset_negative_test": "PASS" if pdbutil is not None else "NOT_RUN",
        "source_commit": SOURCE,
        "asi_sha256": sha(image),
        "pdb_sha256": sha(pdb.data),
        "pdb_name": pdb_name,
        "codeview_guid": str(uuid.UUID(bytes_le=pe.identity[0])),
        "codeview_age": pe.identity[1],
        "image_size": pe.image_size,
        "negative_identity_test": "PASS",
        "symbols": matches,
        "missing_or_ambiguous": [k for k, v in matches.items() if len(v) != 1],
        "scope": "offline symbol/layout/control-flow evidence; no detour, live ABI or gameplay proof",
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("release", type=Path)
    parser.add_argument("symbols", type=Path)
    parser.add_argument("--pdbutil", help="require compiled layout and control-flow proof using LLVM and Capstone")
    args = parser.parse_args()
    report = inspect(args.release, args.symbols, args.pdbutil)
    print(json.dumps(report, indent=2))
    # Missing public symbols are a research finding, not permission to attach.
    # Report exact unresolved targets; the later attachment gate must prove them.
    if report["missing_or_ambiguous"]:
        print("ATTACHMENT NOT PROVEN: unresolved or ambiguous public symbols")


if __name__ == "__main__":
    main()
