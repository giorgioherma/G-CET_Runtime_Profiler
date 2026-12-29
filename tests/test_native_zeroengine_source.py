#!/usr/bin/env python3
"""Contract: native-only zero-Engine attribution cannot silently become Lua execution routing."""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
native = (root / "native-profiler-build/v2.11.0/CETRuntimeProfiler.h").read_text(encoding="utf-8")
patch = (root / "native-profiler-build/v2.11.0/Patch-CET-v1.37.1.ps1").read_text(encoding="utf-8")
normal = (root / ".github/workflows/native-profiler-rebuild.yml").read_text(encoding="utf-8")

assert 'counter->Mod == "0-Engine"' in native
assert 'counter->Mod == "CETProfilerControls" || calls < 2' in native
assert 'counter->Mod == "0-Engine" ||' not in native, "0-Engine deep sampling is still excluded"
assert "MaxZeroEngineDeepRegistrations = 2" in native, "Frame and action slots must remain independent"
assert "MaxDeepHotRegistrations = 6" in native, "Normal mod quota must remain unchanged"
assert "ZeroEngineDeepTargetSamples = 20" in native
assert "std::vector<Candidate> zeroEngineCandidates;" in native
assert "zeroEngineCandidates.push_back({" in native
assert "MaxZeroEngineProfileEpochs = 5" in native
assert "ZeroEngineResampleAfterNs = 90'000'000'000ULL" in native
assert "DeepCompletedAtCaptureNs" in native
assert 'counter->DeepCompletedAtCaptureNs.store(' in native
assert "chosenFamilies.emplace(family, true)" in native
assert "std::find(selectedZero.begin(), selectedZero.end()," in native
assert "zeroEngineCandidates[i].CounterPtr->DeepSelected" not in native
assert 'counter->DeepProfileEpoch.load(std::memory_order_relaxed) <' in native
assert "std::min(MaxDeepHotRegistrations, candidates.size())" in native
assert "DeepSelected.store(" in native
assert "CET_Runtime_Profile_ZeroEngine_SourceAttribution.csv" in native
assert "CET_Runtime_Profile_ZeroEngine_Callsites.csv" in native
assert "CET_Runtime_Profile_ZeroEngine_ProducerAttribution.csv" in native
assert "CET_Runtime_Profile_ZeroEngine_ConsumerCallsites.csv" in native
assert "CET_Runtime_Profile_ZeroEngine_PressureCandidates.csv" in native
assert "DIRECT_MOD_SOURCE_PATH" in native
assert "CALLER_MOD_CONTEXT_ONLY" in native
assert "FRAMEWORK_SOURCE_PATH" in native
assert "UNRESOLVED_SOURCE" in native
assert "BOUNDED_SAMPLED_CHILD_EXCLUSIVE_NO_RATE_EXTRAPOLATION_" in native
assert "if (!zeroRegistration.count(row.RegistrationId))" in native
assert "entry.OwnPositiveOps += row.SampledChildOwnPositiveOps;" in native
assert "entry.CFunctionPositiveOps +=" in native
assert "MaxDeepHotRegistrations = 6" in native
assert "PHASE3_ZERO_ENGINE_PRODUCER_V1" in native
assert 'callsite.ChildSourceFile = frame.SourceFile' in native
assert 'callsite.SampledChildOwnPositiveBytes += ownBytes' in native
assert 'callsite.SampledChildOwnPositiveOps += ownOps' in native
assert 'SAMPLED_CHILD_EXCLUSIVE_NOT_ADDITIVE_WITH_PARENT' in native
assert 'zeroRegistration.count(row.RegistrationId)' in native
assert 'row->SampledExclusiveAllocBytes' in native
assert 'row->SampledExclusiveAllocations' in native
assert "sampled-relative-composition-not-absolute-runtime" in native
assert "sampled-child-inclusive-overlap-not-additive" in native
assert 'lua_getinfo(aLuaState, "S", aDebug)' in native
assert "RecordDeepLine" in native
assert "DeepTraceScope" in native
assert "CETProfilerSchedulerRegisterJob" in patch
assert "counter->Mod == \"0-Engine\"" in native
assert "dev/resolver-profiler-handoff" in normal
assert "Verify 0-Engine source attribution contract" in normal
assert "CET_Runtime_Profile_ZeroEngine_SourceAttribution.csv" in normal
assert "CET_Runtime_Profile_ZeroEngine_Callsites.csv" in normal
assert "CET_Runtime_Profile_ZeroEngine_ProducerAttribution.csv" in normal
assert "CET_Runtime_Profile_ZeroEngine_ConsumerCallsites.csv" in normal
assert "CET_Runtime_Profile_ZeroEngine_PressureCandidates.csv" in normal
assert "native-profiler-build/v2.11.0/Build-Profiler.ps1" in normal
assert "Get-CETPEInfo.ps1" in normal
assert "DLL_SHA256.txt" in normal
assert "cyber_engine_tweaks.PROFILER.pdb" in normal
print("native 0-Engine source attribution original-CI and schema contract passed")

# Capture-gated C caller-site and owner-zero native pre-dispatch contracts.
assert 'CET_Runtime_Profile_LuaNative_Callsites.csv' in native
assert 'CET_Runtime_Profile_Native_PreDispatchPressure.csv' in native
assert 'SampledCFunctionOwnPositiveBytes += ownBytes' in native
assert 'frame.What == "C" && frame.SourceFile == "=[C]"' in native
assert 'gcet_gc_unscoped_thread_bytes' in native and 'ResetPreDispatch();' in native
assert 'gcet_unscoped_thread_bytes += newSize - oldSize' in Path('native-profiler-build/v2.11.0/Patch-LuaJIT-GC-Source.ps1').read_text(encoding='utf-8')
patch_text = Path('native-profiler-build/v2.11.0/Patch-CET-v1.37.1.ps1').read_text(encoding='utf-8')
assert patch_text.count('EndPreDispatch(') == 3
assert patch_text.count('BeginPreDispatch()') == 5

# CI #91 regression: the earlier MethodScope patch modifies the same
# Overridden block before this new pre-dispatch patch runs.
# A pristine upstream-only search fails, so match the post-patch marker.
overridden_snapshot = """    -Old @'
        TiltedPhoques::Allocator::Set(pAllocator);

        {
            CETRuntimeProfiler::MethodScope ggcMethodScope(
                7, apFunction->fullName.hash,
'@ \`
"""
assert overridden_snapshot.replace('\\`', '`') in patch_text, "Overridden snapshot must match prior MethodScope insertion"
assert patch_text.index('-Label "OverriddenScript argument marshalling native boundary"') < patch_text.index('-Label "Overridden pre-dispatch allocation snapshot"')

# Exact native method-stage attribution, capture-only and bounded.
assert "NativeStageCount = 5" in native
assert "NativeStageSlots = 256" in native
assert "CET_Runtime_Profile_Native_MethodStages.csv" in native
assert "OWNER_ZERO_POSITIVE_LUAJIT_GROWTH_STAGE_WINDOW_NOT_ADDITIVE" in native
assert "RecordNativeStage(boundary - 6, methodHash, start)" in native
assert native.count("ResetNativeStages();") == 2
assert patch.count('RecordNativeStage(') == 2
assert patch.count('BeginPreDispatch()') == 5
assert patch.count('EndPreDispatch(') == 3
assert 'No RAII across LuaJIT longjmp/Windows SEH' in patch
print("native exact-method stage source contract passed")

# Native PE VERSIONINFO is built into the real DLL, not a renamed artifact.
assert "$gcetNativeVersion = '2.16.1'" in patch
assert "src\\xmake\\Resource.rc.in" in patch
assert "src\\config\\Resource.rc" in patch
assert "G-CET Native Runtime Profiler (CET 1.37.1)" in patch
assert "Do NOT change CET_VERSION C++ macros" in patch
# Reject accidental duplication or corruption of the existing generating script.
assert patch.count("$gcetNativeVersion = '2.16.1'") == 1
assert patch.count("$foHHashAfter = (Get-FileHash -Algorithm SHA256 $foH).Hash") == 1
assert patch.count('Write-Host "No files under cyber_engine_tweaks\\mods were touched."') == 1
assert "('$' + '{1}2,16,1,0')" in patch
assert "('$1' + '2,16,1,0')" not in patch
build_script = Path('native-profiler-build/v2.11.0/Build-Profiler.ps1').read_text(encoding='utf-8')
assert "Compiled G-CET native VERSIONINFO mismatch" in build_script
assert "Compiled native VERSIONINFO mismatch" in normal
assert "NATIVE_VERSION.txt" in normal
print("native resource version 2.16.1 compiler and workflow source contracts passed")


# Retention is independent from sampling/admission: preserve every admitted row
# beyond the original reserve and keep the original sampling budgets.
retention = {
    "SpikeEvents": "m_spikeEvents",
    "TimelineEvents": "m_timelineEvents",
    "MarkerEvents": "m_markers",
    "GcExplicitEvents": "m_gcExplicitEvents",
    "GcCollectorFrames": "m_gcCollectorFrames",
    "SchedulerSpikeEvents": "m_schedulerSpikeEvents",
    "SchedulerFrameBurstEvents": "m_schedulerFrameBursts",
    "DeepSampleEvents": "m_deepSamples",
    "DeepLineEvents": "m_deepLines",
    "DeepCallsiteEvents": "m_deepCallsites",
}
for suffix, rows in retention.items():
    assert f"Max{suffix}" not in native, f"Hard retention cap reintroduced: {suffix}"
    assert f"{rows}.reserve(Initial{suffix}Capacity)" in native
    assert f"RetainEvent({rows}," in native
    assert f"{rows}.size() <" not in native and f"{rows}.size() >=" not in native
assert "rows.push_back(std::move(event))" in native
assert "catch (const std::bad_alloc&)" in native
assert "catch (const std::length_error&)" in native
assert "m_scalarObservations.size() >= 128" not in native
assert "MaxDeepUniqueLinesPerSample = 2'048" in native
assert "MaxDeepPathTransitions = 4'096" in native
gc_probe = (root / "native-profiler-build/v2.11.0/Patch-LuaJIT-GC-Source.ps1").read_text(encoding="utf-8")
assert "GCET_SLOW_CAPACITY" not in gc_probe
assert "gcet_slow_first" in gc_probe and "HeapAlloc(" in gc_probe
assert "gcet_gc_slow_append(&e)" in gc_probe and "gcet_gc_slow_reset();" in gc_probe
assert "gcet_gc_slow_read(nullptr, 0, &dropped)" in native
assert "events(2048)" not in native
assert "gcet_gc_slow_read(events.data(), slowCount, &dropped)" in native
print("native capture retention source contract passed")
