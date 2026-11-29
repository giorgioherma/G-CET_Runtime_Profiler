#pragma once
#include <RED4ext/Scripting/Functions.hpp>
#include "DemandFrameCache.hpp"
namespace gcet::producer {
// Register pose producers at post-register; Blackboard needs completed
// script signatures and is registered once at the existing Running entry.
// No RunningUpdate hook, retained receiver or polling.
void RegisterProducerReads();
void RegisterBlackboardReads();
void ResetProducerReads() noexcept;
// The existing native location/position owner supplies a short-lived stamp.
// Only the explicitly shared framework pose ABI requests it.
struct SharedSpatialStamp {
    uint64_t generation=0,frame=0;
    static_locations::PositionReceiver receiver{};
    bool valid=false;
};
SharedSpatialStamp BeginSharedSpatialPose(RED4ext::IScriptable* receiver);
void CompleteSharedSpatialPose(const SharedSpatialStamp& stamp,
                               static_locations::Position4 value);
}
