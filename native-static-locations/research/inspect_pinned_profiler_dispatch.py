"""Read-only evidence from the EXISTING profiler ASI/PDB.

Never authorize a hook from a source version, an assumed stock RVA, or
a PDB alone. Reuse the stock proof machinery; keep its stock checks strict.
Candidate evidence and unproven stages are explicit in the resulting JSON.
"""
import argparse
import json
import struct
from pathlib import Path
from capstone import Cs, CS_ARCH_X86, CS_MODE_64, CS_GRP_CALL, CS_GRP_JUMP
from capstone.x86_const import X86_OP_IMM
from inspect_cet_dispatch import (
    PE, PDB, TARGETS, sha, require, check_pair, class_layouts, branch_proof,
    lock_proof, owner_layout_proof, personality_proof, prove_before_invocation_frame, prove_after_invocation_frame,
)

# Exact already-pinned profiler native #104, verified owner artifact.
EXPECTED_DLL = "9408a598fc5d3bc4f38f6a6cb78e0639eb829291aeb93d16dedcbe118b241045"

def inspect(asi, symbols, pdbutil):
    image, debug = asi.read_bytes(), symbols.read_bytes()
    require(sha(image) == EXPECTED_DLL, "pinned profiler DLL identity mismatch")
    pe, pdb = PE(image), PDB(debug)
    check_pair(pe, pdb)
    matches = {name: [] for name in TARGETS}
    for name, section, offset in pdb.public_records(pe):
        for target, prefix in TARGETS.items():
            if name.startswith(prefix):
                item = pe.function(section, offset)
                item["symbol"] = name
                if item not in matches[target]:
                    matches[target].append(item)
    require(all(len(v) == 1 for v in matches.values()),
            "pinned profiler dispatcher symbols are unresolved or ambiguous")
    report = {"asi_sha256": sha(image), "pdb_sha256": sha(debug),
              "image_size": pe.image_size, "symbols": matches,
              "scope": "READ_ONLY_EVIDENCE_NOT_LIVE_ATTACHMENT_AUTHORIZATION",
              "stages": {}}
    def stage(name, operation):
        try:
            value = operation()
            report["stages"][name] = {"status": "EVIDENCE", "result": value}
            return value
        except (ValueError, KeyError, IndexError) as exc:
            report["stages"][name] = {"status": "NOT_PROVEN", "reason": str(exc)}
            return None

    layouts = stage("compiled_layout", lambda: class_layouts(pdb, symbols, pdbutil))
    branches = stage("pre_marshalling", lambda: branch_proof(pe, matches, layouts)) if layouts else None
    # Discover a candidate Clear instruction from the actual profiler's
    # lock acquisition; do not copy stock Clear RVA or assert patch safety.
    if branches:
        preliminary = stage("lock_discovery", lambda: lock_proof(
            pe, matches, layouts, branches, pdb, symbols, pdbutil, clear_site=None))
        if preliminary:
            start = int(preliminary["functions"]["Clear"]["acquire_rva"], 16)
            cs = Cs(CS_ARCH_X86, CS_MODE_64)
            first = next(cs.disasm(pe.read_rva(start, 15), start))
            candidate = start + first.size
            # Exact replay: NOP + MOV, no flag change, relative address,
            # call or epilogue. Reject an incoming edge inside the span.
            cs.detail = True
            clear_start,clear_end=pe.function_extent(int(matches["Clear"][0]["rva"],16))
            body=list(cs.disasm(pe.read_rva(clear_start,clear_end-clear_start),clear_start))
            window=[x for x in body if candidate<=x.address<candidate+5]
            require(candidate==0x1131a2 and pe.read_rva(candidate,5)==bytes.fromhex("90498b5e30"),
                    "pinned profiler Clear span changed")
            require(len(window)==2 and window[0].address==candidate and window[0].mnemonic=="nop" and
                    window[1].mnemonic=="mov" and window[1].address+window[1].size==candidate+5,
                    "Clear span not whole instructions")
            require(not any(x.group(CS_GRP_JUMP) and x.operands and x.operands[0].type==X86_OP_IMM and
                            candidate<x.operands[0].imm<candidate+5 for x in body),
                    "incoming edge inside Clear span")
            report["clear_candidate"] = {"rva": hex(candidate), "bytes": pe.read_rva(candidate,5).hex(),
                                         "patch_boundary_proven": True,
                                         "scope": "instruction boundary only; live unwind and lock lifecycle separate"}
            locks = stage("locked_paths", lambda: lock_proof(
                pe, matches, layouts, branches, pdb, symbols, pdbutil, clear_site=candidate))
            if locks:
                stage("owner_embedding", lambda: owner_layout_proof(
                    pe, pdb, symbols, pdbutil, layouts, locks, verify_stock_constants=False))
    stage("exception_personalities", lambda: personality_proof(pe, matches, pdb))
    # Independent exact compiled ExecuteChain extent; no stock loop offsets.
    def loop_candidates():
        cs = Cs(CS_ARCH_X86, CS_MODE_64)
        cs.detail = True
        start = int(matches["ExecuteChain"][0]["rva"], 16)
        records = {a: (b,u) for a,b,u in struct.iter_unpack("<III",pe.read_rva(*pe.exception_directory))}
        seen = set()
        for _ in range(4):
            require(start in records and start not in seen, "no unique ExecuteChain extent")
            seen.add(start)
            end, unwind = records[start]
            ins = list(cs.disasm(pe.read_rva(start,end-start), start))
            require(ins and ins[-1].address+ins[-1].size == end,"partial ExecuteChain decode")
            if ins[0].mnemonic == "jmp" and ins[0].operands and ins[0].operands[0].type == X86_OP_IMM:
                start = ins[0].operands[0].imm
                continue
            break
        else:
            raise ValueError("ExecuteChain thunk depth exceeded")
        by = {i.address: i for i in ins}
        loops = []
        for i in ins:
            if not i.group(CS_GRP_JUMP) or i.mnemonic == "jmp" or not i.operands:
                continue
            op = i.operands[0]
            if op.type != X86_OP_IMM or not start <= op.imm < i.address:
                continue
            require(op.imm in by,"loop target not an instruction boundary")
            body = [x for x in ins if op.imm <= x.address <= i.address]
            if not any(x.group(CS_GRP_CALL) for x in body):
                continue
            def item(x):
                rd,wr = x.regs_access()
                return {"rva":hex(x.address),"bytes":x.bytes.hex(),
                        "instruction":f"{x.mnemonic} {x.op_str}",
                        "reads":[x.reg_name(r) for r in rd],"writes":[x.reg_name(r) for r in wr]}
            loops.append({"entry":hex(op.imm),"backedge":hex(i.address),
                          "instructions":len(body),"first":[item(x) for x in body[:20]],
                          "last":[item(x) for x in body[-12:]],
                          "calls":[item(x) for x in body if x.group(CS_GRP_CALL)]})
        frame=prove_before_invocation_frame(pe,pdb,ins,start,end,unwind,profiler=True)
        after=prove_after_invocation_frame(pe,pdb,ins,start,end,unwind,profiler=True)
        return {"after_invocation_frame":after,"extent":[hex(start),hex(end)],"unwind":hex(unwind),"loops":loops,
                "before_invocation_frame":frame,"individual_identity_and_skip_edge_proven":False}
    require(stage("observer_loop_candidates", loop_candidates) is not None,
            "pinned profiler cold invocation frame proof failed")
    return report

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("asi",type=Path)
    parser.add_argument("pdb",type=Path)
    parser.add_argument("--pdbutil",required=True)
    parser.add_argument("--output",type=Path,required=True)
    args=parser.parse_args()
    report=inspect(args.asi,args.pdb,args.pdbutil)
    args.output.write_text(json.dumps(report,indent=2),encoding="utf-8")
    for key,value in report["stages"].items():
        print(key,value["status"],value.get("reason",""),flush=True)
    print("Pinned profiler evidence recorded; live attachment not authorized.")
