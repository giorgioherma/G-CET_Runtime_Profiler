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

CORRECTED_DLL = "97abf835e1a6717b1b1c855632d6346937c822fd444be819a93a51394bfbe6fa"

def prove_corrected_loops(pe,pdb,ins,start,end,unwind):
    from capstone import CS_AC_WRITE, CS_GRP_RET
    from capstone.x86_const import X86_OP_MEM, X86_REG_RSP, X86_REG_RBP
    by={i.address:i for i in ins}
    require((start,end,unwind)==(0x1148d0,0x115898,0x6ce3c8),"corrected ExecuteChain extent changed")
    def exact(at,raw):
        require(pe.read_rva(at,len(bytes.fromhex(raw))).hex()==raw,f"corrected instruction proof changed at {at:#x}")
    exact(0x114914,"48894c2458")
    exact(0x1149c8,"488b7b1848897d18")
    exact(0x114b87,"488b7d18")
    exact(0x11528f,"488b5c2458")
    exact(0x115301,"4c8b6338")
    exact(0xa37a0,"4883ec288b0dd281310165488b0425580000")
    for i in ins:
        if not 0x114914<i.address<0x1156d1:continue
        for op in i.operands:
            if op.type==X86_OP_MEM and op.access&CS_AC_WRITE and op.mem.base in (X86_REG_RSP,X86_REG_RBP):
                off=op.mem.disp+(0x100 if op.mem.base==X86_REG_RBP else 0)
                require(off+op.size<=0x58 or off>=0x60,f"saved chain overwritten {i.address:#x}")
                if 0x1149cc<i.address<0x114cf4:
                    require(off+op.size<=0x118 or off>=0x120,f"saved Before iterator overwritten {i.address:#x}")
    def unchanged(a,b,aliases):
        for i in ins:
            if a<=i.address<b:
                require(not aliases.intersection(i.reg_name(x) for x in i.regs_access()[1]),
                        f"iterator overwritten {i.address:#x}")
    unchanged(0x1149cc,0x114a2c,{"rdi","edi","di","dil"})
    unchanged(0x114b8b,0x114b93,{"rdi","edi","di","dil"})
    unchanged(0x115305,0x1156d1,{"r12","r12d","r12w","r12b"})
    getter=0xa37a0
    callsymbols=[name for name,section,offset in pdb.public_records(pe)
                 if 1<=section<=len(pe.sections) and pe.sections[section-1][2]+offset==0xa7910]
    require(any("protected_function" in n for n in callsymbols),"corrected protected call PDB identity")
    result={}
    for phase,guard,tail,back,calls,raw,active,tailraw in (
        ("before",0x114a06,0x114cf4,0x114d09,(0x114a27,0x114b8e),"e895edf8ff","0fb68888a400009080f9017422","4883c70848897d18483b7db0488b5de84c8b7c24780f85f1fcffff"),
        ("after",0x115330,0x1156d1,0x1156dd,(0x11535d,0x11553d),"e86be4f8ff","0fb68888a400009080f9010f8491000000","4983c4084c3b65e8488b5d800f854dfcffff")):
        exact(guard,raw);exact(guard+5,active);exact(tail,tailraw)
        require(by[guard].operands[0].imm==getter,"getter target changed")
        require(by[back].mnemonic=="jne" and by[back].operands[0].imm==(0x114a00 if phase=="before" else guard),"loop backedge changed")
        require(not any(i.group(CS_GRP_JUMP) and i.operands and i.operands[0].type==X86_OP_IMM and guard<i.operands[0].imm<guard+5 for i in ins),"incoming branch inside getter")
        returns=[]
        for at in calls:
            i=by[at]
            require(i.group(CS_GRP_CALL) and i.operands[0].type==X86_OP_IMM and i.operands[0].imm==0xa7910,"corrected invocation target changed")
            returns.append(hex(at+i.size))
        def dead(entry,aliases,full,arg):
            pending=[entry];seen=set()
            while pending:
                at=pending.pop()
                if at in seen:continue
                seen.add(at);i=by.get(at)
                require(i is not None,"unknown successor")
                rd,wr=i.regs_access()
                require(not aliases.intersection(i.reg_name(x) for x in rd),f"scratch live at {at:#x}")
                if full.intersection(i.reg_name(x) for x in wr):continue
                if i.group(CS_GRP_CALL):
                    require(not arg or i.operands[0].type==X86_OP_IMM and i.operands[0].imm==getter,"scratch argument not dead")
                    continue
                require(not i.group(CS_GRP_RET),"scratch reaches return")
                if i.group(CS_GRP_JUMP):
                    require(i.operands[0].type==X86_OP_IMM,"unknown jump")
                    pending.append(i.operands[0].imm)
                    if i.mnemonic=="jmp":continue
                pending.append(at+i.size)
        dead(tail,{"rax","eax","ax","al","ah"},{"rax","eax"},False)
        dead(tail,{"rcx","ecx","cx","cl","ch"},{"rcx","ecx"},True)
        result[phase]={"guard":hex(guard),"active":hex(guard+5),"next":hex(tail),"returns":returns,
                       "iterator":"rdi" if phase=="before" else "r12"}
    return result

def inspect(asi, symbols, pdbutil, corrected=False):
    image, debug = asi.read_bytes(), symbols.read_bytes()
    require(sha(image) == (CORRECTED_DLL if corrected else EXPECTED_DLL), "pinned profiler DLL identity mismatch")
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
            require(candidate==(0x113292 if corrected else 0x1131a2) and pe.read_rva(candidate,5)==bytes.fromhex("90498b5e30"),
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
        if corrected:
            return prove_corrected_loops(pe,pdb,ins,start,end,unwind)
        frame=prove_before_invocation_frame(pe,pdb,ins,start,end,unwind,profiler=True)
        after=prove_after_invocation_frame(pe,pdb,ins,start,end,unwind,profiler=True)
        return {"after_invocation_frame":after,"extent":[hex(start),hex(end)],"unwind":hex(unwind),"loops":loops,
                "before_invocation_frame":frame,"individual_identity_and_skip_edge_proven":False}
    require(stage("observer_loop_candidates", loop_candidates) is not None,
            "pinned profiler cold invocation frame proof failed")
    if corrected:
        for name in ("compiled_layout","pre_marshalling","lock_discovery","locked_paths","owner_embedding","exception_personalities","observer_loop_candidates"):
            require(report["stages"].get(name,{}).get("status")=="EVIDENCE",f"corrected profiler proof absent: {name}")
        owner=report["stages"]["owner_embedding"]["result"]
        require(owner["cet_size"]==13272 and owner["override_relative_offset"]==11928 and
                owner["mutex_relative_offset"]==12184 and owner["scripting_back_pointer_offset"]==248 and
                owner["startup_marker_cet_offset"]==12216 and owner["singleton_slot"]=="0x13bdaf0" and
                owner["root_singleton_candidates"][0]["pointer_rva"]=="0x13bdab0","corrected owner embedding changed")
        require(sum(x["offset"] for x in owner["embedded_members"][:2])==11232,"corrected Scripting owner offset")
        members=layouts["CallbackVectorMembership"]
        require(members["element_stride"]==8 and members["context_pointer_offset"]==0 and
                members["chain_relative"]["Before"]["_Myfirst"]==0x18 and
                members["chain_relative"]["After"]["_Myfirst"]==0x38,"corrected callback membership changed")
    return report

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("asi",type=Path)
    parser.add_argument("pdb",type=Path)
    parser.add_argument("--pdbutil",required=True)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument('--corrected',action='store_true')
    args=parser.parse_args()
    report=inspect(args.asi,args.pdb,args.pdbutil,args.corrected)
    args.output.write_text(json.dumps(report,indent=2),encoding="utf-8")
    for key,value in report["stages"].items():
        print(key,value["status"],value.get("reason",""),flush=True)
    print("Pinned profiler evidence recorded; live attachment not authorized.")
