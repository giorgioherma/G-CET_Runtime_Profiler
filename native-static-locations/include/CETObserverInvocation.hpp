#pragma once
// Cold binding only. Recover the actual innermost CET invocation using
// Windows unwind metadata; never guess an observer from chain count or a
// pending Lua target. Unrecognized/JIT frames fail open to stock.
#include "CETDispatchIdentity.hpp"
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

namespace gcet::cet_dispatch {
enum class BeforeFrameStatus : uint8_t {
    Unavailable, UnsupportedFrame, WrongInvocation, WrongChain, Found
};
struct BeforeFrameResult {
    BeforeFrameStatus status=BeforeFrameStatus::Unavailable;
    uintptr_t iterator=0;
};
inline bool ObserverStackWord(uintptr_t address,uintptr_t low,uintptr_t high)noexcept{
    return high>=sizeof(uintptr_t)&&address>=low&&address<=high-sizeof(uintptr_t)&&!(address&7);
}
inline __declspec(noinline) BeforeFrameResult CaptureBeforeInvocation(
    uintptr_t image,const BeforeInvocationFrame& target,uintptr_t chain)noexcept{
    if(!image||!chain||target.start>=target.end||image>UINTPTR_MAX-target.end)
        return {};
    CONTEXT context{};
    RtlCaptureContext(&context);
    const auto* tib=reinterpret_cast<const NT_TIB*>(NtCurrentTeb());
    const auto low=reinterpret_cast<uintptr_t>(tib->StackLimit);
    const auto high=reinterpret_cast<uintptr_t>(tib->StackBase);
    // The captured stack never leaves this thread. No handlers are run.
    // Keep the SEH body POD-only, including during MSVC /EHsc compilation.
    __try{
        for(unsigned depth=0;depth<96;++depth){
            const auto pc=static_cast<uintptr_t>(context.Rip);
            const auto sp=static_cast<uintptr_t>(context.Rsp);
            if(!pc||!ObserverStackWord(sp,low,high))return {};
            DWORD64 owner=0;
            auto* entry=RtlLookupFunctionEntry(pc,&owner,nullptr);
            if(pc>=image+target.start&&pc<image+target.end){
                // Never look past an unrecognized innermost ExecuteChain
                // invocation to claim an outer or unrelated observer.
                if(!entry||owner!=image||entry->BeginAddress!=target.start||
                   entry->EndAddress!=target.end||entry->UnwindData!=target.unwind)
                    return {BeforeFrameStatus::UnsupportedFrame,0};
                const auto rva=pc-image;
                if(rva!=target.returns[0]&&rva!=target.returns[1])
                    return {BeforeFrameStatus::WrongInvocation,0};
                if(sp>UINTPTR_MAX-target.chainStackOffset)return {};
                const auto slot=sp+target.chainStackOffset;
                if(!ObserverStackWord(slot,low,high))return {};
                if(*reinterpret_cast<const uintptr_t*>(slot)!=chain)
                    return {BeforeFrameStatus::WrongChain,0};
                uintptr_t iterator=0;
                switch(target.iterator){
                    case ObserverIterator::Rsi: iterator=context.Rsi;break;
                    case ObserverIterator::Rdi: iterator=context.Rdi;break;
                    case ObserverIterator::R12: iterator=context.R12;break;
                    default:return {BeforeFrameStatus::UnsupportedFrame,0};
                }
                return {BeforeFrameStatus::Found,iterator};
            }
            if(entry){
                PVOID data=nullptr;DWORD64 establisher=0;
                RtlVirtualUnwind(UNW_FLAG_NHANDLER,owner,pc,entry,&context,&data,&establisher,nullptr);
            }else{
                // Win64 image leaf convention is admissible only within a
                // loaded PE. Do not pretend an unregistered JIT frame is a leaf.
                PVOID module=nullptr;
                if(!RtlPcToFileHeader(reinterpret_cast<void*>(pc),&module)||!module)
                    return {BeforeFrameStatus::UnsupportedFrame,0};
                context.Rip=*reinterpret_cast<const uintptr_t*>(sp);
                context.Rsp=sp+sizeof(uintptr_t);
            }
            if(context.Rsp<=sp||context.Rsp>high)return {BeforeFrameStatus::UnsupportedFrame,0};
        }
    }__except(EXCEPTION_EXECUTE_HANDLER){return {BeforeFrameStatus::UnsupportedFrame,0};}
    return {};
}
}
#endif
