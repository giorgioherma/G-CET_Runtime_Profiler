#pragma once
// Temporary CP2.31 #131 regression diagnostics. Cold control points only.
// No RED4ext logger dependency, no gameplay or dispatch changes.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <atomic>
#include <cstdio>
#include <cwchar>

namespace gcet::crash_trace {
// Temporary developer A/B control, not a GCO setting or gameplay policy.
// Read once on Load; default is no checkpoint I/O. Both modes use one DLL.
inline std::atomic<bool> enabled{false};
inline std::atomic<unsigned> remaining{512};
inline bool Configure() noexcept {
    const DWORD previous=GetLastError();
    wchar_t value[2]{};
    const bool active=GetEnvironmentVariableW(L"GCO_CP231_CRASH_TRACE",value,2)==1&&value[0]==L'1';
    enabled.store(active,std::memory_order_release);
    SetLastError(previous);
    return active;
}
inline void Checkpoint(const char* stage,const char* detail="") noexcept {
    if(!enabled.load(std::memory_order_acquire))return;
    // Preserve the caller's Win32 error state even if the diagnostic I/O fails.
    const DWORD previous=GetLastError();
    struct Restore { DWORD code; ~Restore(){SetLastError(code);} } restore{previous};
    auto count=remaining.load(std::memory_order_relaxed);
    while(count&&!remaining.compare_exchange_weak(count,count-1,std::memory_order_relaxed)){}
    if(!count)return;
    wchar_t path[MAX_PATH+1]{};
    const DWORD n=GetTempPathW(MAX_PATH+1,path);
    if(!n||n>=MAX_PATH)return;
    const int suffix=std::swprintf(path+n,MAX_PATH+1-n,L"G-Engine-crash-%lu.log",
                                   static_cast<unsigned long>(GetCurrentProcessId()));
    if(suffix<0)return;
    char line[768]{};
    const int length=std::snprintf(line,sizeof(line),"%llu tid=%lu %s %s\r\n",
        static_cast<unsigned long long>(GetTickCount64()),
        static_cast<unsigned long>(GetCurrentThreadId()),stage,detail);
    if(length<=0||length>=static_cast<int>(sizeof(line)))return;
    // Append-only access and write-through: completed records survive an
    // abnormal process exit without relying on logger flush or unload.
    const HANDLE file=CreateFileW(path,FILE_APPEND_DATA,FILE_SHARE_READ|FILE_SHARE_WRITE,
        nullptr,OPEN_ALWAYS,FILE_ATTRIBUTE_NORMAL|FILE_FLAG_WRITE_THROUGH,nullptr);
    if(file==INVALID_HANDLE_VALUE)return;
    DWORD written=0;
    WriteFile(file,line,static_cast<DWORD>(length),&written,nullptr);
    CloseHandle(file);
}
}
