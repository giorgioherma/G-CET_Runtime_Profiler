namespace GCETRuntimeProfiler.Core.Services;
internal static partial class SemanticInjectors
{
    private static bool TryCyberStuntsObserverMirror(string source,out string output,out string reason)
    {
        if(!GenericObserverGuardSource.TryMirrorPrivateGuard(source,"__gcetStuntsLocationSleeping",out output,out reason))
            return false;
        if(LuaLocalBudgetAnalyzer.Analyze(output).MaxActiveLocals<=LuaLocalBudgetAnalyzer.Limit)return true;
        output=source;reason="LUA_LOCAL_LIMIT";return false;
    }
    internal static SemanticInjectionResult ApplyCyberStuntsNativeWorker(SemanticPatchContext context)
    {
        var file=context.FindFile("init.lua","local __gcetStuntsFixedCount=#jumps","local function __gcetStuntsAttachNative()","__gcetStuntsLocationSleeping()");
        const string marker="-- G-CET semantic:cyberstunts-native-worker-v1";
        if(file.Text.Contains(marker,StringComparison.Ordinal))
        {
            // The existing source owner supplies the actual predicate; the
            // generic bridge proves every mutation and exact direct callback.
            // A completed spatial stage remains valid if mirroring refuses.
            if(TryCyberStuntsObserverMirror(file.Text,out var mirrored,out var reason)&&mirrored!=file.Text)
            {
                var worker=context.TryReadOwnedCoordinator("cyberstunts_native_worker.lua");
                if(worker is null||
                    !worker.Contains("return host:attachCompiled(10039, count,",StringComparison.Ordinal))
                    return SemanticInjectionResult.Skip("CyberStunts existing worker dependency unproven; direct observer mirror refused.");
                context.Write(file,mirrored);
                return SemanticInjectionResult.Success("Existing native spatial guard connected to generic direct observer demand.");
            }
            return SemanticInjectionResult.Skip("CyberStunts native worker already installed; direct observer: "+reason);
        }
        var crlf=file.Text.Contains("\r\n",StringComparison.Ordinal);
        var s=file.Text.Replace("\r\n","\n",StringComparison.Ordinal);
        const string original="host:attachCompiled(10039,__gcetStuntsFixedCount,\n            function() __gcetStuntsNativeFar=false;wasVehicleAirborne=nil end,\n            function() __gcetStuntsNativeFar=true;wasVehicleAirborne=nil end,\n            function() __gcetStuntsNativeFar=nil;wasVehicleAirborne=nil;return true end)";
        if(s.Split(original,StringSplitOptions.None).Length!=2)
            throw new InvalidOperationException("CyberStunts native fixed-jump callback structure changed.");
        s=s.Replace(original,marker+"\n        require(\"GCET_Semantic/cyberstunts_native_worker\").attach(host,__gcetStuntsFixedCount,\n            function(near) __gcetStuntsNativeFar=not near;wasVehicleAirborne=nil end,\n            function() __gcetStuntsNativeFar=nil;wasVehicleAirborne=nil;return true end)",
            StringComparison.Ordinal);
        var source=crlf?s.Replace("\n","\r\n",StringComparison.Ordinal):s;
        if(TryCyberStuntsObserverMirror(source,out var mirror,out _))source=mirror;
        context.Write(file,source);
        context.WriteCoordinator("cyberstunts_native_worker.lua", """
-- G-CET semantic coordinator:cyberstunts-native-worker
-- Native owner 10039; original stunt detection and jump edits remain local.
local M = {}
function M.attach(host, count, onKnown, onUnknown)
  if not host or type(host.attachCompiled) ~= "function"
      or type(count) ~= "number" or count < 1 then return false end
  local ok, attached = pcall(function()
    return host:attachCompiled(10039, count,
      function() onKnown(true) end,
      function() onKnown(false) end,
      onUnknown)
  end)
  return ok and attached == true
end
return M
""".Replace("-- G-CET semantic coordinator:cyberstunts-native-worker",
        "-- G-CET semantic coordinator:" + context.RuleId, StringComparison.Ordinal));
        return SemanticInjectionResult.Success(
            "CyberStunts compiled fixed-jump native attach moved to Lua worker; custom jumps, vehicle airborne reset, scoring and UNKNOWN remain original.");
    }
}
