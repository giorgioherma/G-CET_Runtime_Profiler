#pragma once
#include <cstdint>
namespace gcet::cet_dispatch {
// Source-owned, automatically used by a compatible generated shared host.
// No configuration switch and no per-frame native scheduler.
bool PrepareObserver(uintptr_t parent,uint64_t fullName) noexcept;
int32_t PrepareObserverLane(uintptr_t parent,uint64_t fullName) noexcept;
int32_t PrepareObserverAfterLane(uintptr_t parent,uint64_t fullName) noexcept;
int32_t BindObserverLane(int32_t ticket) noexcept;
bool CancelObserverLane(int32_t ticket) noexcept;
int32_t BindObserver() noexcept;
int32_t BindObserverTarget(uintptr_t parent,uint64_t fullName) noexcept;
bool CancelObserverTarget(uintptr_t parent,uint64_t fullName) noexcept;
bool SetObserverDemand(int32_t handle,bool active) noexcept;
bool ReleaseObserver(int32_t handle) noexcept;
void RetireObserver() noexcept;
// Borrowed thread-local diagnostic for the most recent cold API call.
// No dispatch counters, logging, or additional scheduler work.
const char* ObserverLastStatus() noexcept;
}
