using System.Reflection;
using System.Text;
using System.Text.Json;
using GCETRuntimeProfiler.Core.Services;

static void Check(bool yes,string why)
{
    if(!yes)throw new InvalidOperationException(why);
}
var core=typeof(PassGeneratorService).Assembly;
var cls=core.GetType("GCETRuntimeProfiler.Core.Services.NativeReadReuseSource",true)!;
MethodInfo M(string name)=>cls.GetMethod(name,BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
var find=M("FindOperations");
var analyze=M("Analyze");
var transform=M("TryTransform");
var stage=M("TryStage");
var root=Path.Combine(Path.GetTempPath(),"gcet-native-read-reuse-"+Guid.NewGuid().ToString("N"));
var mods=Path.Combine(root,"mods");
Directory.CreateDirectory(mods);
try
{
    string Save(string rel,string contents)
    {
        var path=Path.Combine(mods,rel.Replace('/',Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path,contents,new UTF8Encoding(false));
        return path;
    }
    if(args.Length==1 && args[0]=="--provider-admission")
    {
        // Reproduce the post-Prepare verification failure: non-null projection plus
        // validation error must never advertise readiness or pass RequireFramework.
        const BindingFlags viewFlags=BindingFlags.Instance|BindingFlags.NonPublic|BindingFlags.Public;
        var viewType=core.GetType("GCETRuntimeProfiler.Core.Services.EffectiveRuntimeView",true)!;
        var fixedType=core.GetType("GCETRuntimeProfiler.Core.Services.FixedZeroEngineBuild",true)!;
        var invalidProjection=Activator.CreateInstance(fixedType,[new Dictionary<string,byte[]>(), "fixture", "fixture", "fixture", "fixture"])!;
        const string verifyError="Projected 0-Engine has no namespaced G-CET Scheduler dependency.";
        var rejected=viewType.GetConstructors(viewFlags).Single().Invoke([invalidProjection,null,verifyError]);
        Check(viewType.GetProperty("Framework",viewFlags)!.GetValue(rejected) is null &&
            !(bool)viewType.GetProperty("HasFramework",viewFlags)!.GetValue(rejected)! &&
            !(bool)viewType.GetProperty("HasSharedProviderLifetime",viewFlags)!.GetValue(rejected)! &&
            (string)viewType.GetProperty("FrameworkError",viewFlags)!.GetValue(rejected)! == verifyError,
            "failed framework verification must invalidate the projection and preserve the reason");
        bool frameworkRefused=false;
        try { viewType.GetMethod("RequireFramework",viewFlags)!.Invoke(rejected,null); }
        catch(TargetInvocationException ex) when(ex.InnerException is InvalidOperationException &&
            ex.InnerException.Message.Contains(verifyError)) { frameworkRefused=true; }
        Check(frameworkRefused,"generation must reject a prepared but invalid framework with the original reason");
        // The existing fixed-runtime owner emits the canonical root alias.
        // Verify that this intentional deployment is not mistaken for an
        // arbitrary upstream-module replacement.
        var verify=viewType.GetMethod("VerifyFramework",BindingFlags.Static|BindingFlags.NonPublic)!;
        var runtimeType=core.GetType("GCETRuntimeProfiler.Core.Services.FixedZeroEngineRuntime",true)!;
        var canonicalAlias=(string)runtimeType.GetField("CanonicalSchedulerAlias",BindingFlags.Static|BindingFlags.NonPublic)!.GetRawConstantValue()!;
        var projectionFiles=new Dictionary<string,byte[]> {
            ["0-Engine/init.lua"]=Encoding.UTF8.GetBytes("MakeEventRegistrar SubscribeAction Schedule GCETNativeLocationHost GCETWorkQueue"),
            ["0-Engine/modules/G-CET/ActionRouter.lua"]=new byte[1],
            ["0-Engine/modules/GCETNativeLocationHost.lua"]=new byte[1],
            ["0-Engine/modules/G-CET/Scheduler.lua"]=new byte[1]
        };
        bool AdmitsProjection(string state)
        {
            var projection=Activator.CreateInstance(fixedType,[projectionFiles,state,"fixture","fixture","fixture"])!;
            try { verify.Invoke(null,[projection]); return true; }
            catch(TargetInvocationException ex) when(ex.InnerException is InvalidOperationException) { return false; }
        }
        projectionFiles["0-Engine/modules/Scheduler.lua"]=Encoding.UTF8.GetBytes(canonicalAlias);
        Check(AdmitsProjection("SOURCE_PROVEN_GCET_RUNTIME") &&
            AdmitsProjection("PROFILER_MANAGED_SOURCE_PROVEN_GCET_RUNTIME") &&
            !AdmitsProjection("STRUCTURAL_COMPAT"),
            "only proven fixed-runtime ownership can publish the canonical Scheduler alias");
        projectionFiles["0-Engine/modules/Scheduler.lua"]=Encoding.UTF8.GetBytes("return {}");
        Check(!AdmitsProjection("SOURCE_PROVEN_GCET_RUNTIME"),"foreign root Scheduler must remain refused");
        projectionFiles.Remove("0-Engine/modules/Scheduler.lua");
        projectionFiles["0-Engine/modules/ActionRouter.lua"]=new byte[1];
        Check(!AdmitsProjection("SOURCE_PROVEN_GCET_RUNTIME"),"root ActionRouter must remain refused");
        projectionFiles.Remove("0-Engine/modules/ActionRouter.lua");
        Check(AdmitsProjection("STRUCTURAL_COMPAT"),"ordinary structural host must still admit");
                var admissionRecipeType=core.GetType("GCETRuntimeProfiler.Core.Services.PassGeneratorService+SharedProviderRecipe",true)!;
        var makeRecipe=admissionRecipeType.GetMethod("Create",BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
        var makeHeader=typeof(PassGeneratorService).GetMethod("BuildSharedProviderHeader",BindingFlags.Static|BindingFlags.NonPublic)!;
        var admissionCatalog=core.GetType("GCETRuntimeProfiler.Core.Services.SharedProviderCatalog",true)!;
        var entries=(Array)admissionCatalog.GetField("Authorized",BindingFlags.Static|BindingFlags.NonPublic)!.GetValue(null)!;
        var admissionHeaders=new Dictionary<string,IEnumerable<string>>(StringComparer.Ordinal);
        foreach(var entry in entries)
        {
            var p=(string)entry!.GetType().GetProperty("Provider")!.GetValue(entry)!;
            var g=(string)entry.GetType().GetProperty("Getter")!.GetValue(entry)!;
            admissionHeaders[p]=(IEnumerable<string>)makeHeader.Invoke(null,[makeRecipe.Invoke(null,[p,g,"__gcet"+g])!])!;
        }
        Func<string,IEnumerable<string>> headerFor=p=>admissionHeaders[p];
        var gated=M("TryStageWithAdmission");
        using var report=JsonDocument.Parse("{}");
        var stock="return Game.GetPlayer(), Game.GetQuestsSystem(), Game.GetAllBlackboardDefs(), Game.GetSystemRequestsHandler()\n";
        var modPath=Save("Example/init.lua",stock);
        var admissionStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
        var counts=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
        var admissionManifest=new List<object>(); var admissionSkips=new List<object>();
        var mixedCount=(int)gated.Invoke(null,[report.RootElement,mods,admissionStaged,counts,admissionManifest,admissionSkips,false,headerFor])!;
        Check(mixedCount==2 && counts.GetValueOrDefault("Example/init.lua")==2 && admissionManifest.Count==2,
            "mixed source must retain both independent live and player getter occurrences; actual="+mixedCount+"; diagnostics="+string.Join("; ",admissionSkips.Select(s=>JsonSerializer.Serialize(s))));
        var mixed=Encoding.UTF8.GetString(admissionStaged["Example/init.lua"]);
        Check(mixed.Contains("return __gcetGetPlayer(), Game.GetQuestsSystem(), Game.GetAllBlackboardDefs(), __gcetGetSystemRequestsHandler()") &&
            !mixed.Contains("-- G-CET shared provider: QUESTS_SYSTEM") && admissionSkips.Any(s=>JsonSerializer.Serialize(s).Contains("PROVIDER_LIFETIME_UNPROVEN")) && File.ReadAllText(modPath)==stock,
            "unproven cached getters must remain original and refusal must be explicit");
        Check((int)gated.Invoke(null,[report.RootElement,mods,admissionStaged,counts,new List<object>(),new List<object>(),false,headerFor])! ==0,
            "unproven mixed source repeat must not add changes");
        Check((int)gated.Invoke(null,[report.RootElement,mods,admissionStaged,counts,new List<object>(),new List<object>(),true,headerFor])! ==2 && counts.GetValueOrDefault("Example/init.lua")==4 &&
            Encoding.UTF8.GetString(admissionStaged["Example/init.lua"]).Contains("return __gcetGetPlayer(), __gcetGetQuestsSystem(), __gcetGetAllBlackboardDefs(), __gcetGetSystemRequestsHandler()"),
            "protected host must complete only missing cached providers");
        Check((int)gated.Invoke(null,[report.RootElement,mods,admissionStaged,counts,new List<object>(),new List<object>(),true,headerFor])! ==0,
            "protected mixed source repeat must be zero");
        // Force the actual worker generator through the same admission policy.
        var admissionWorkerType=core.GetType("GCETRuntimeProfiler.Core.Services.GenericReadCoordinatorSource",true)!;
        var admissionRewrite=admissionWorkerType.GetMethod("TryRewriteWithAdmission",BindingFlags.Static|BindingFlags.NonPublic)!;
        var workerStock="local "+string.Join(",",Enumerable.Range(1,198).Select(i=>"author"+i))+"\n"+stock;
        object?[] admissionWorkerArgs=[mods,"Worker/init.lua",workerStock,new Dictionary<string,byte[]>(),headerFor,false,null,null,null,0,0,0,null];
        Check((bool)admissionRewrite.Invoke(null,admissionWorkerArgs)! &&
            ((string)admissionWorkerArgs[6]!).Contains("return __gcetNativeReads.GetPlayer(), Game.GetQuestsSystem(), Game.GetAllBlackboardDefs(), __gcetNativeReads.GetSystemRequestsHandler()") &&
            !((string)admissionWorkerArgs[7]!).Contains("-- G-CET shared provider: QUESTS_SYSTEM"),
            "worker must preserve unproven cached getters while emitting independent safe reads");
        Console.WriteLine("PASS actual inline and worker provider admission, mixed safe/unsafe source, completion and repeat");
        return;
    }
    // Full production stage (the standalone Lua project links only source
    // recognizers). Verify one-pass repair of a real installed child module.
    var librarySource="""
local enabled = false
local function setEnabled(value)
    if value then enabled = true return end
    enabled = false
end
registerForEvent("onInit", function()
    Observe("ExampleClass", "ExampleMethod", function()
        if not enabled then return end
        hit()
    end)
end)
return {setEnabled=setEnabled}
""".Replace("\r\n","\n",StringComparison.Ordinal);
    var scalarType=core.GetType("GCETRuntimeProfiler.Core.Services.GenericObserverGuardSource",true)!;
    var scalarMirror=scalarType.GetMethod("TryMirrorScalarGuards",BindingFlags.Static|BindingFlags.NonPublic)!;
    object?[] mirrorArgs=[librarySource,null,null,null];
    Check((bool)scalarMirror.Invoke(null,mirrorArgs)!,"library repair fixture must first generate a valid entrypoint bridge");
    string AsLibrary(string source)=>source
        .Replace("registerForEvent(\"onInit\", function()","local function initModule()",StringComparison.Ordinal)
        .Replace("end)\nreturn {setEnabled=setEnabled}","end\nreturn {setEnabled=setEnabled,init=initModule}",StringComparison.Ordinal);
    var restoredLibrary=AsLibrary(librarySource);
    var brokenLibrary=AsLibrary((string)mirrorArgs[1]!);
    var moduleRoot=Path.Combine(root,"library-lifecycle");
    var moduleOwner=Path.Combine(moduleRoot,"Example");
    Directory.CreateDirectory(moduleOwner);
    File.WriteAllText(Path.Combine(moduleOwner,"init.lua"),"return require('library')\n");
    File.WriteAllText(Path.Combine(moduleOwner,"library.lua"),brokenLibrary);
    var moduleStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var moduleCounts=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var moduleManifest=new List<object>();
    var moduleSkipped=new List<object>();
    var scalarStage=typeof(PassGeneratorService).GetMethod("TryStageScalarObserverDemand",BindingFlags.Static|BindingFlags.NonPublic)!;
    object?[] scalarStageArgs=[moduleRoot,moduleStaged,moduleCounts,moduleManifest,moduleSkipped];
    Check((int)scalarStage.Invoke(null,scalarStageArgs)! ==1&&
        moduleStaged.Count==1&&moduleStaged.TryGetValue("Example/library.lua",out var moduleBytes)&&
        Encoding.UTF8.GetString(moduleBytes)==restoredLibrary&&moduleSkipped.Count==0&&
        moduleManifest.Single().ToString()!.Contains("RESTORED_AUTHOR_LIFECYCLE"),
        "production stage must publish only the restored library and truthful source state");
    Check((int)scalarStage.Invoke(null,[moduleRoot,moduleStaged,moduleCounts,new List<object>(),new List<object>()])! ==0,
        "production stage library repair repeat");
    Console.WriteLine("Production scalar observer stage library lifecycle repair and repeat PASS");
    var main=Save("Example/init.lua", """
        -- Game.GetPlayer() should not change
        local quoted = "Game.GetQuestsSystem()"
        local raw = [=[Game.GetPlayer()]=]
        local actor = Game.GetPlayer()
        local quests = Game.GetQuestsSystem()
        local xyz = actor:GetWorldPosition()
        local data = Game.GetPlayer():GetWorldPosition()
        """.Replace("\n","\r\n"));
    // A multi-file installed CET mod requires its own root entrypoint;
    // helper-only Vortex leftovers are NOT legitimate native-read candidates.
    Save("Other/init.lua","-- installed CET entrypoint\n");
    Save("Other/helper.lua","return Game.GetTransactionSystem()\n");
    // Generated semantic-owned workers are not fresh generic candidates.
    Save("Other/GCET_Semantic/worker.lua","return Game.GetPlayer()\n");
    Save("VortexOrphan/modules/remaining.lua","return Game.GetTransactionSystem()\n");
    Save("VortexOrphan/init.lua.vortex_backup","-- removed entrypoint backup\n");
    Save("0-Engine/init.lua","return Game.GetPlayer()\n");
    // G-GC source is exclusively owned by its dedicated generator.
    Save("G-GC/init.lua","local x=Game.GetAllBlackboardDefs()\nlocal y=Game.GetBlackboardSystem()\n");
    Save("Shadow/init.lua","local Game = require('Game')\nreturn Game.GetPlayer()\n");
    Save("OnlyComments/init.lua","-- Game.GetPlayer()\nreturn 'Game.GetPlayer()'\n");
    Save("HelperCollision/init.lua","local function __gcetGetPlayer() return nil end\nreturn Game.GetPlayer()\n");
    Save("Overflow/init.lua","local "+string.Join(",",Enumerable.Range(1,200).Select(i=>"v"+i))+"\nreturn Game.GetPlayer()\n");
    Save("PreviouslyApplied/init.lua","-- G-CET shared provider: PLAYER\nlocal function __gcetGetPlayer() return Game.GetPlayer() end\n");
    // Scanner must see exact code calls, ignore literals, disallow local Game
    // shadowing, and preserve direct derived Vector4 semantics.
    var plans=(Array)analyze.Invoke(null,[mods])!;
    Check(plans.Length==3,"Expected three candidates; never framework/G-GC/shadow/comments/helper-collision");
    var mainPlan=plans.Cast<object>().Single(x=>
       ((string)x.GetType().GetProperty("RelativeFile")!.GetValue(x)!) == "Example/init.lua");
    var operations=(Array)mainPlan.GetType().GetProperty("Operations")!.GetValue(mainPlan)!;
    Check(operations.Length==2,"Expected two independent authorized providers");
    Check(operations.Cast<object>().Sum(x=>(int)x.GetType().GetProperty("Occurrences")!.GetValue(x)!)==3,
        "Expected two GetPlayer + one Quests calls");
    var headers=new Func<string,IEnumerable<string>>(provider=>
    [
      "-- G-CET shared provider: "+provider,
      "local function __gcet"+(provider=="PLAYER"?"GetPlayer":provider=="QUESTS_SYSTEM"?"GetQuestsSystem":"GetTransactionSystem")+
      "() return nil end"
    ]);
    var mainText=File.ReadAllText(main);
    object?[] transformArgs=[mainText,headers,null,null];
    Check((bool)transform.Invoke(null,transformArgs)!,"Transform refused");
    string output=(string)transformArgs[2]!;
    Check(output.Contains("actor = __gcetGetPlayer()"),"Missing player getter rewrite");
    Check(output.Contains("actor:GetWorldPosition()"),"Derived vector read changed");
    Check(output.Contains("__gcetGetPlayer():GetWorldPosition()"),"Chained player getter was not reused");
    Check(output.Contains("-- Game.GetPlayer()"),"Comment removed");
    Check(output.Contains("\"Game.GetQuestsSystem()\""),"String modified");
    Check(output.Contains("[=[Game.GetPlayer()]=]"),"Long bracket modified");
    Check(output.Contains("\r\n"),"CRLF not preserved");
    object?[] again=[output,headers,null,null];
    Check(!(bool)transform.Invoke(null,again)!,"Transform not idempotent");
    // Exercise version-independent source regeneration on a staged semantic pass.
    // pass: no callback gate, no new hooks, original source remains unmodified.
    var rows=plans.Cast<object>().Select(x=>new {
        relativeFile=(string)x.GetType().GetProperty("RelativeFile")!.GetValue(x)!
    }).ToArray();
    using var document=JsonDocument.Parse(JsonSerializer.Serialize(new {
        nativeReadReuse=new {contract="GCET_NATIVE_READ_REUSE_V1",files=rows}
    }));
    var staged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase)
    {
      ["Example/init.lua"]=Encoding.UTF8.GetBytes("-- semantic pass retained\n"+mainText)
    };
    var applied=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var manifest=new List<object>();
    var skipped=new List<object>();
    object?[] stageArgs=[document.RootElement,mods,staged,applied,manifest,skipped,headers];
    var count=(int)stage.Invoke(null,stageArgs)!;
    Check(count==4,"Expected four safe reads; 200-local overflow must not be staged");
    Check(skipped.Any(x=>x.ToString()!.Contains("LUA_LOCAL_LIMIT")), "Lua local limit skip missing");
    var combined=Encoding.UTF8.GetString(staged["Example/init.lua"]);
    Check(combined.Contains("-- semantic pass retained"),"Existing semantic stage clobbered");
    Check(combined.Contains("__gcetGetPlayer()"),"Generated shared helper missing");
    Check(File.ReadAllText(main)==mainText,"Installed source was modified");
    Check(manifest.Count==3,"Expected per-provider transform manifest");
    // A large Lua file with 199 top-level locals cannot accept two newly
    // generated shared providers, but CAN safely benefit from one. The
    // resolver must keep the higher-impact provider, rather than rejecting
    // all independent getter reuse or deleting author declarations.
    var tightRoot=Path.Combine(root,"tightmodset");
    var tightMods=Path.Combine(tightRoot,"Budget");
    Directory.CreateDirectory(tightMods);
    var authorLine="local "+string.Join(",",
        Enumerable.Range(1,199).Select(i=>"author"+i));
    var tightSource=authorLine+"\n"+
        "return Game.GetPlayer(), Game.GetPlayer(), Game.GetPlayer(), "+
        "Game.GetQuestsSystem()\n";
    File.WriteAllText(Path.Combine(tightMods,"init.lua"),
        tightSource,new UTF8Encoding(false));
    var withinBudget=M("TryTransformWithinBudget");
    object?[] budgetArgs=[tightSource,headers,null,null,0,null];
    Check((bool)withinBudget.Invoke(null,budgetArgs)!,
        "Near-limit source rejected every independently affordable getter");
    var partialOutput=(string)budgetArgs[2]!;
    var picked=(Array)budgetArgs[3]!;
    var unpicked=(string[])budgetArgs[5]!;
    Check((int)budgetArgs[4] == 201 && picked.Length==1 &&
          unpicked.SequenceEqual(["GetQuestsSystem"]) &&
          partialOutput.Contains("return __gcetGetPlayer(), __gcetGetPlayer(), __gcetGetPlayer(), Game.GetQuestsSystem()") &&
          partialOutput.Contains(authorLine, StringComparison.Ordinal),
        "Lua-budget source selector must preserve all 199 author locals "+
        "while applying the highest-value proven getter");
    var tightStages=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var tightApplied=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var tightManifest=new List<object>();
    var tightSkipped=new List<object>();
    object?[] tightArgs=[document.RootElement,tightRoot,tightStages,
        tightApplied,tightManifest,tightSkipped,headers];
    Check((int)stage.Invoke(null,tightArgs)! == 3 &&
          tightStages.ContainsKey("Budget/init.lua") &&
          tightManifest.Count==1 &&
          tightSkipped.Any(x=>x.ToString()!.Contains("LUA_LOCAL_LIMIT_PARTIAL")),
        "Native stage did not preserve the highest-benefit safe partial rewrite");
    var tightAgain=new List<object>();
    object?[] tightRepeat=[document.RootElement,tightRoot,tightStages,
        tightApplied,tightAgain,new List<object>(),headers];
    Check((int)stage.Invoke(null,tightRepeat)! == 0 && tightAgain.Count==0,
        "Lua-budget partial provider was duplicated on a repeat generation");
    Check(File.ReadAllText(Path.Combine(tightMods,"init.lua"))==tightSource,
        "Local-budget fallback mutated installed Lua source");
    Console.WriteLine("GCET 199-local partial reuse: three reads saved, "+
        "all author locals retained, unsafe fourth deferred PASS");

    // Near-limit source can move ONLY exact G-CET generated helpers to a
    // separate, file-owned chunk. Do not delete author code or add another
    // callback. The original Game fallback is inside the new Lua worker.
    var workerType=core.GetType("GCETRuntimeProfiler.Core.Services.GenericReadCoordinatorSource",true)!;
    var workerStage=workerType.GetMethod("TryStage",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    var workerRoot=Path.Combine(root,"worker-budget");
    var workerMod=Path.Combine(workerRoot,"Ready");
    Directory.CreateDirectory(workerMod);
    Func<string,IEnumerable<string>> workerHeaders=provider=>
    {
        var getter=provider switch {
            "PLAYER"=>"GetPlayer",
            "QUESTS_SYSTEM"=>"GetQuestsSystem",
            "STATS_SYSTEM"=>"GetStatsSystem",
            _=>throw new InvalidOperationException("unexpected fixture provider: "+provider)
        };
        return new [] {
            "-- G-CET shared provider: "+provider,
            "local __gcetProvider_"+getter+" = nil",
            "local function __gcet"+getter+"()",
            "    if __gcetProvider_"+getter+" == nil then",
            "        __gcetProvider_"+getter+" = Game."+getter+"",
            "    end",
            "    local answer = __gcetProvider_"+getter+"()",
            "    if answer ~= nil then return answer end",
            "    return Game."+getter+"()",
            "end",
            ""
        };
    };
    // Substantial multi-provider state is external even when source has
    // ample remaining Lua locals. No named mod, author version, or prior
    // optimized worker is necessary. Smaller read sets stay inline.
    var bundledRoot=Path.Combine(root,"source-proven-provider-bundles");
    Directory.CreateDirectory(bundledRoot);
    var bundleFamilies=new [] {
        ("PLAYER","GetPlayer"),
        ("BLACKBOARD_SYSTEM","GetBlackboardSystem"),
        ("MAPPIN_SYSTEM","GetMappinSystem"),
        ("SCRIPTABLE_SYSTEMS_CONTAINER","GetScriptableSystemsContainer"),
        ("STATUS_EFFECT_SYSTEM","GetStatusEffectSystem"),
        ("TELEPORTATION_FACILITY","GetTeleportationFacility"),
        ("TIME_SYSTEM","GetTimeSystem"),
        ("TRANSACTION_SYSTEM","GetTransactionSystem"),
        ("UI_SYSTEM","GetUISystem"),
        ("DYNAMIC_ENTITY_SYSTEM","GetDynamicEntitySystem"),
    };
    Func<string,IEnumerable<string>> bundleHeaders=provider=>
    {
        var getter=bundleFamilies.Single(x=>x.Item1==provider).Item2;
        return new [] {
            "-- G-CET shared provider: "+provider,
            "local __gcetProvider_"+getter+" = nil",
            "local function __gcet"+getter+"()",
            "    if __gcetProvider_"+getter+" == nil then",
            "        local ok, engine = pcall(GetMod, \"0-Engine\")",
            "        if ok and engine then __gcetProvider_"+getter+" = engine."+getter+" end",
            "    end",
            "    if __gcetProvider_"+getter+" ~= nil then",
            "        local value = __gcetProvider_"+getter+"()",
            "        if value ~= nil then return value end",
            "    end",
            "    return Game."+getter+"()",
            "end",
            ""
        };
    };
    var bundleSource="local function keepAuthorAudio() return \"AudioXL-author-owned\" end\n"+
        "local providers = { "+string.Join(", ",
            bundleFamilies.Select(x=>"Game."+x.Item2+"()"))+" }\n"+
        "return keepAuthorAudio(), providers\n";
    var bundlePath=Path.Combine(bundledRoot,"Pristine","init.lua");
    Directory.CreateDirectory(Path.GetDirectoryName(bundlePath)!);
    File.WriteAllText(bundlePath,bundleSource,new UTF8Encoding(false));
    var bundleStages=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var bundleCounts=new Dictionary<string,int>();
    var bundleManifest=new List<object>();
    var bundleSkipped=new List<object>();
    object?[] bundleArgs=[bundledRoot,bundleStages,bundleCounts,bundleManifest,
                          bundleSkipped,bundleHeaders];
    Check((int)workerStage.Invoke(null,bundleArgs)! ==1 &&
          bundleManifest.Count==1 && bundleSkipped.Count==0,
        "Pristine source with substantial lazy-provider state was not externalized");
    var bundledMain=Encoding.UTF8.GetString(bundleStages["Pristine/init.lua"]);
    var bundledWorkerRel=bundleStages.Keys.Single(x=>
        x.StartsWith("Pristine/GCET_Semantic/gcet_native_reads_",StringComparison.Ordinal));
    var bundledWorker=Encoding.UTF8.GetString(bundleStages[bundledWorkerRel]);
    Check(bundledMain.StartsWith("-- G-CET generic native reads coordinator:v1 ",
              StringComparison.Ordinal) &&
          bundledMain.Contains("local function keepAuthorAudio() return \"AudioXL-author-owned\" end",
              StringComparison.Ordinal) &&
          !bundledMain.Contains("-- G-CET shared provider: ",StringComparison.Ordinal) &&
          bundleFamilies.All(x=>bundledMain.Contains("__gcetNativeReads."+x.Item2+"()",
              StringComparison.Ordinal) &&
              bundledWorker.Contains("return Game."+x.Item2+"()",StringComparison.Ordinal)) &&
          File.ReadAllText(bundlePath)==bundleSource,
        "Large provider bundle lost the source or source-owned worker fallback");
    var sameBundle=new List<object>();
    object?[] bundleRepeat=[bundledRoot,bundleStages,bundleCounts,sameBundle,
                           new List<object>(),bundleHeaders];
    Check((int)workerStage.Invoke(null,bundleRepeat)! ==0 && sameBundle.Count==0,
        "Complete provider worker duplicated during a second pass");
    // Simulate an installed caller whose generated worker is absent. Repair
    // just the missing worker in one generation; reject alias escape and
    // foreign files at the owned path, retain all unrelated author code.
    var partialRoot=Path.Combine(root,"missing-read-worker");
    var partialCaller=Path.Combine(partialRoot,"Pristine","init.lua");
    Directory.CreateDirectory(Path.GetDirectoryName(partialCaller)!);
    File.WriteAllText(partialCaller,bundledMain,new UTF8Encoding(false));
    var repairedStages=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var missingWorkerCounts=new Dictionary<string,int>();
    var repairRows=new List<object>();
    var repairSkips=new List<object>();
    Check((int)workerStage.Invoke(null,[partialRoot,repairedStages,missingWorkerCounts,
          repairRows,repairSkips,bundleHeaders])! ==1 &&
          repairedStages.Count==1 &&
          repairedStages.TryGetValue(bundledWorkerRel,out var restoredWorker) &&
          Encoding.UTF8.GetString(restoredWorker)==bundledWorker &&
          repairSkips.Count==0 && File.ReadAllText(partialCaller)==bundledMain,
        "Partial source-owned read worker was not reconstructed independently");
    Check((int)workerStage.Invoke(null,[partialRoot,repairedStages,missingWorkerCounts,
          new List<object>(),new List<object>(),bundleHeaders])! ==0,
        "Restored worker duplicated on repeat generation");
    File.WriteAllText(partialCaller,bundledMain+"\nlocal escaped = __gcetNativeReads\n");
    Check((int)workerStage.Invoke(null,[partialRoot,
          new Dictionary<string,byte[]>(),new Dictionary<string,int>(),
          new List<object>(),new List<object>(),bundleHeaders])! ==0,
        "Missing worker recovery accepted an escaped alias");
    File.WriteAllText(partialCaller,bundledMain+"\nfunction __gcetNativeReads.GetPlayer() return nil end\n");
    Check((int)workerStage.Invoke(null,[partialRoot,
          new Dictionary<string,byte[]>(),new Dictionary<string,int>(),
          new List<object>(),new List<object>(),bundleHeaders])! ==0,
        "Missing worker recovery accepted a rewritten getter definition");
    File.WriteAllText(partialCaller,bundledMain);
    var partialWorkerPath=Path.Combine(partialRoot,bundledWorkerRel.Replace('/',Path.DirectorySeparatorChar));
    Directory.CreateDirectory(Path.GetDirectoryName(partialWorkerPath)!);
    File.WriteAllText(partialWorkerPath,"-- unrelated author file\nreturn {}\n");
    Check((int)workerStage.Invoke(null,[partialRoot,
          new Dictionary<string,byte[]>(),new Dictionary<string,int>(),
          new List<object>(),new List<object>(),bundleHeaders])! ==0 &&
          File.ReadAllText(partialWorkerPath)=="-- unrelated author file\nreturn {}\n",
        "Missing worker recovery overwrote a foreign worker");
    Console.WriteLine("GCET missing generic read worker repair, no-op repeat, alias/foreign refusal PASS");
    // A source-aware semantic, applied LAST, may add an owned header before
    // the existing generic coordinator marker. This must remain a no-op,
    // not a generation failure. Unreviewed author code before the marker
    // must still refuse source ownership.
    bundleStages["Pristine/init.lua"]=Encoding.UTF8.GetBytes(
        "-- G-CET semantic:reviewed-stage\n"+bundledMain);
    var semanticRepeatSkips=new List<object>();
    Check((int)workerStage.Invoke(null,[bundledRoot,bundleStages,bundleCounts,
          new List<object>(),semanticRepeatSkips,bundleHeaders])! ==0 &&
          semanticRepeatSkips.Count==0,
        "Complete coordinator was rejected behind a source-aware semantic header");
    bundleStages["Pristine/init.lua"]=Encoding.UTF8.GetBytes(
        "local foreignOwner = true\n"+bundledMain);
    var foreignPrefixSkips=new List<object>();
    Check((int)workerStage.Invoke(null,[bundledRoot,bundleStages,bundleCounts,
          new List<object>(),foreignPrefixSkips,bundleHeaders])! ==0 &&
          foreignPrefixSkips.Any(row=>JsonSerializer.Serialize(row)
              .Contains("Read coordinator source bridge changed.",
                  StringComparison.Ordinal)),
        "Foreign source statements before a coordinator were silently accepted");
    bundleStages["Pristine/init.lua"]=Encoding.UTF8.GetBytes(bundledMain+
        "\nlocal later = Game.GetStatsSystem()\n");
    var extendedFamilies=bundleFamilies.Append(("STATS_SYSTEM","GetStatsSystem")).ToArray();
    Func<string,IEnumerable<string>> extensionHeaders=provider=>
    {
        var getter=extendedFamilies.Single(x=>x.Item1==provider).Item2;
        return bundleHeadersWithGetter(provider,getter);
    };
    static IEnumerable<string> bundleHeadersWithGetter(string provider,string getter) =>
    [
        "-- G-CET shared provider: "+provider,
        "local __gcetProvider_"+getter+" = nil",
        "local function __gcet"+getter+"()",
        "    if __gcetProvider_"+getter+" == nil then",
        "        local ok, engine = pcall(GetMod, \"0-Engine\")",
        "        if ok and engine then __gcetProvider_"+getter+" = engine."+getter+" end",
        "    end",
        "    if __gcetProvider_"+getter+" ~= nil then",
        "        local value = __gcetProvider_"+getter+"()",
        "        if value ~= nil then return value end",
        "    end",
        "    return Game."+getter+"()",
        "end",
        ""
    ];
    var updatedBundle=new List<object>();
    object?[] extendArgs=[bundledRoot,bundleStages,bundleCounts,updatedBundle,
                         new List<object>(),extensionHeaders];
    Check((int)workerStage.Invoke(null,extendArgs)! ==1 &&
          updatedBundle.Count==1 &&
          Encoding.UTF8.GetString(bundleStages["Pristine/init.lua"])
              .Contains("__gcetNativeReads.GetStatsSystem()",StringComparison.Ordinal) &&
          Encoding.UTF8.GetString(bundleStages[bundledWorkerRel])
              .Contains("return Game.GetStatsSystem()",StringComparison.Ordinal) &&
          bundleStages.Keys.Count(x=>x.Contains("/GCET_Semantic/gcet_native_reads_",
              StringComparison.Ordinal))==1,
        "Partial installation did not preserve and extend its existing worker");
    bundleStages[bundledWorkerRel]=Encoding.UTF8.GetBytes(
        Encoding.UTF8.GetString(bundleStages[bundledWorkerRel])
        .Replace("return Game.GetPlayer()","return nil",StringComparison.Ordinal));
    var corruptedSkips=new List<object>();
    object?[] corruptArgs=[bundledRoot,bundleStages,bundleCounts,new List<object>(),
                          corruptedSkips,extensionHeaders];
    // Already complete worker with corruption cannot be "fixed" from markers.
    // A pending source call prompts structural validation of the worker.
    bundleStages["Pristine/init.lua"]=Encoding.UTF8.GetBytes(
        Encoding.UTF8.GetString(bundleStages["Pristine/init.lua"])+
        "\nlocal verify = Game.GetQuestsSystem()\n");
    var corruptHeaders=new Func<string,IEnumerable<string>>(provider=>
    {
        var getter=provider=="QUESTS_SYSTEM"?"GetQuestsSystem":
            extendedFamilies.Single(x=>x.Item1==provider).Item2;
        return bundleHeadersWithGetter(provider,getter);
    });
    corruptArgs[5]=corruptHeaders;
    Check((int)workerStage.Invoke(null,corruptArgs)! ==0 && corruptedSkips.Count>0,
        "Corrupted previous provider fallback was silently accepted");
    var smallRoot=Path.Combine(root,"small-inline-provider-state");
    Directory.CreateDirectory(Path.Combine(smallRoot,"Small"));
    File.WriteAllText(Path.Combine(smallRoot,"Small","init.lua"),
        "return Game.GetPlayer(), Game.GetTimeSystem()\n");
    Check((int)workerStage.Invoke(null,[smallRoot,
        new Dictionary<string,byte[]>(),new Dictionary<string,int>(),
        new List<object>(),new List<object>(),bundleHeaders])! ==0,
        "Small source-local getter substitutions were incorrectly externalized");
    Console.WriteLine("Pristine substantial provider ownership / existing worker "+
        "/ partial upgrade / corrupted worker / small-inline differentiation PASS");

    var workerSource=string.Join("\n",workerHeaders("PLAYER"))+"\n"+
        "local "+string.Join(",",Enumerable.Range(1,198).Select(i=>"author"+i))+
        "\nreturn __gcetGetPlayer(), Game.GetQuestsSystem()\n";
    File.WriteAllText(Path.Combine(workerMod,"init.lua"),workerSource,
        new UTF8Encoding(false));
    var workerStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var workerCounts=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var workerManifest=new List<object>();
    var workerSkips=new List<object>();
    object?[] workerArgs=[workerRoot,workerStaged,workerCounts,workerManifest,
                          workerSkips,workerHeaders];
    Check((int)workerStage.Invoke(null,workerArgs)==1,
        "Near-limit G-CET generated helpers were not moved to a separate Lua chunk");
    var workerMain=Encoding.UTF8.GetString(workerStaged["Ready/init.lua"]);
    var workerFile=workerStaged.Keys.Single(x=>x.StartsWith(
        "Ready/GCET_Semantic/gcet_native_reads_",StringComparison.Ordinal));
    var workerBody=Encoding.UTF8.GetString(workerStaged[workerFile]);
    Check(workerMain.Contains("local __gcetNativeReads = require(") &&
          workerMain.Contains("__gcetNativeReads.GetPlayer()") &&
          workerMain.Contains("__gcetNativeReads.GetQuestsSystem()") &&
          !workerMain.Contains("local function __gcetGetPlayer") &&
          workerMain.Contains("local author1,author2,author3") &&
          workerBody.Contains("return Game.GetPlayer()") &&
          workerBody.Contains("return Game.GetQuestsSystem()") &&
          workerManifest.Count==1 && workerSkips.Count==0,
        "Worker must own only generated helpers, preserve author locals and exact fallbacks");
    var budgetType=core.GetType("GCETRuntimeProfiler.Core.Services.LuaLocalBudgetAnalyzer",true)!;
    var budgetMethod=budgetType.GetMethods(BindingFlags.NonPublic|BindingFlags.Static)
        .Single(m=>m.Name=="Analyze" && m.GetParameters().Length==1 &&
                   m.GetParameters()[0].ParameterType==typeof(string));
    var beforeBudget=budgetMethod.Invoke(null,[workerSource])!;
    var afterBudget=budgetMethod.Invoke(null,[workerMain])!;
    var peakProperty=beforeBudget.GetType().GetProperty("MaxActiveLocals")!;
    Check((int)peakProperty.GetValue(beforeBudget)==200 &&
          (int)peakProperty.GetValue(afterBudget)==199,
        "Separate Lua import must reduce 200-local source to 199 without touching author code");
    var againWorkers=new List<object>();
    object?[] againArgs=[workerRoot,workerStaged,workerCounts,againWorkers,
                         new List<object>(),workerHeaders];
    Check((int)workerStage.Invoke(null,againArgs)==0&&againWorkers.Count==0,
        "Repeated generation duplicated read coordinator");
    workerStaged["Ready/init.lua"]=Encoding.UTF8.GetBytes(workerMain+
        "\nlocal extra = Game.GetStatsSystem()\n");
    // Existing worker and source can adopt newly introduced source getters
    // without a second import or a second copy of the old fallback helpers.
    var updatedManifest=new List<object>();
    object?[] newerWorkerArgs=[workerRoot,workerStaged,workerCounts,updatedManifest,
                               new List<object>(),workerHeaders];
    Check((int)workerStage.Invoke(null,newerWorkerArgs)==1,
        "Existing G-CET read worker did not adopt a new current-source getter");
    var upgraded=Encoding.UTF8.GetString(workerStaged["Ready/init.lua"]);
    var upgradedWorker=Encoding.UTF8.GetString(workerStaged[workerFile]);
    Check(upgraded.Contains("__gcetNativeReads.GetStatsSystem()") &&
          upgraded.Split("local __gcetNativeReads = require(",StringSplitOptions.None).Length==2 &&
          upgradedWorker.Contains("return Game.GetStatsSystem()") &&
          upgradedWorker.Split("-- G-CET shared provider: PLAYER").Length==2,
        "Worker upgrade duplicated an import/provider or lost a fallback");
    Check(File.ReadAllText(Path.Combine(workerMod,"init.lua"))==workerSource,
        "Worker upgrade changed installed mod source");
    Console.WriteLine("GCET near-limit source -> separate Lua worker; 200 to 199 locals, "+
        "current-source upgrade and idempotence: PASS");

    // Hotscenes was already at 200 main-chunk locals after the English-only
    // worker. An additional main-chunk frame registrar is illegal, while an
    // equivalent one-time registrar factory inside its own closure is legal.
    var scopedRegistrarMethod=typeof(PassGeneratorService).GetMethod(
        "BuildScopedFrameRegistrar",BindingFlags.Static|BindingFlags.NonPublic)!;
    var scopedRegistrar=(string)scopedRegistrarMethod.Invoke(null,["hotscenes"])!;
    var authorChunk="local "+
        string.Join(",",Enumerable.Range(1,200).Select(i=>"author"+i))+"\n";
    var overBudget=authorChunk+
        "local __gcetRegisterEvent_469 = registerForEvent\n"+
        "__gcetRegisterEvent_469('onUpdate', function(dt) end)\n";
    var scopedBudgetSource=authorChunk+scopedRegistrar+
        "('onUpdate', function(dt) end)\n";
    Check((int)peakProperty.GetValue(budgetMethod.Invoke(null,[overBudget])!)!>200 &&
          (int)peakProperty.GetValue(budgetMethod.Invoke(null,[scopedBudgetSource])!)! <=200 &&
          scopedRegistrar.Contains("MakeEventRegistrar",StringComparison.Ordinal) &&
          scopedRegistrar.Contains("return __gcetRegister end",StringComparison.Ordinal) &&
          scopedRegistrar.Contains("registerForEvent",StringComparison.Ordinal),
        "Scoped registrar did not keep a saturated Lua main chunk within 200 locals");
    Console.WriteLine("Saturated Hotscenes main chunk: registrar locals are isolated "+
        "inside one-time Lua function scope, original CET fallback retained: PASS");



    // Four previously refused live owners used the real G-CET 0-Engine
    // provider body, but with CRLF or cosmetic indentation differences.
    // Exercise that complete recipe (not a simplified synthetic helper).
    var recipeType=core.GetType(
        "GCETRuntimeProfiler.Core.Services.PassGeneratorService+SharedProviderRecipe",true)!;
    var mkRecipe=recipeType.GetMethod("Create",
        BindingFlags.NonPublic|BindingFlags.Public|BindingFlags.Static)!;
    var mkHeader=typeof(PassGeneratorService).GetMethod(
        "BuildSharedProviderHeader",BindingFlags.NonPublic|BindingFlags.Static)!;
    Func<string,IEnumerable<string>> actualRecipes=p=>
    {
        var getter=p switch
        {
            "MAPPIN_SYSTEM"=>"GetMappinSystem",
            "BLACKBOARD_SYSTEM"=>"GetBlackboardSystem",
            "DYNAMIC_ENTITY_SYSTEM"=>"GetDynamicEntitySystem",
            "AI_NAVIGATION_SYSTEM"=>"GetAINavigationSystem",
            "PLAYER"=>"GetPlayer",
            "UI_SYSTEM"=>"GetUISystem",
            "STATS_SYSTEM"=>"GetStatsSystem",
            "ALL_BLACKBOARD_DEFS"=>"GetAllBlackboardDefs",
            "CAMERA_SYSTEM"=>"GetCameraSystem",
            "QUESTS_SYSTEM"=>"GetQuestsSystem",
            "WORKSPOT_SYSTEM"=>"GetWorkspotSystem",
            "STATUS_EFFECT_SYSTEM"=>"GetStatusEffectSystem",
            "SCRIPTABLE_SYSTEMS_CONTAINER"=>"GetScriptableSystemsContainer",
            "TELEPORTATION_FACILITY"=>"GetTeleportationFacility",
            "TIME_SYSTEM"=>"GetTimeSystem",
            "TRANSACTION_SYSTEM"=>"GetTransactionSystem",
            _=>throw new InvalidOperationException("Unreviewed test provider "+p)
        };
        var recipe=mkRecipe.Invoke(null,[p,getter,"__gcet"+getter])!;
        return (IEnumerable<string>)mkHeader.Invoke(null,[recipe])!;
    };
    // Independently verify every catalog recipe. An earlier C# literal
    // omitted '$' before a placeholder; tests built from that same recipe
    // falsely passed because expected and actual Lua were both malformed.
    var authType=core.GetType(
        "GCETRuntimeProfiler.Core.Services.SharedProviderCatalog",true)!;
    var authEntries=(Array)authType.GetField("Authorized",
        BindingFlags.NonPublic|BindingFlags.Static)!.GetValue(null)!;
    var reviewedHeaders=new Dictionary<string,(string Getter,string Header)>(
        StringComparer.Ordinal);
    foreach(var entry in authEntries)
    {
        var model=entry!;
        var provider=(string)model.GetType().GetProperty("Provider")!.GetValue(model)!;
        var getter=(string)model.GetType().GetProperty("Getter")!.GetValue(model)!;
        var recipe=mkRecipe.Invoke(null,[provider,getter,"__gcet"+getter])!;
        var header=string.Join("\n",(IEnumerable<string>)mkHeader.Invoke(null,[recipe])!);
        Check(!header.Contains("{recipe.",StringComparison.Ordinal) &&
              header.Contains("return Game."+getter+"()",StringComparison.Ordinal),
            "Unexpanded C# template or lost fallback: "+provider);
        if(provider!="PLAYER")
        {
            var independentlyExpected=
                "local __gcetApi = type(__gcetEngine.GCET) == \"table\" and type(__gcetEngine.GCET."+
                getter+") == \"function\" and __gcetEngine.GCET or __gcetEngine";
            Check(header.Contains(independentlyExpected,StringComparison.Ordinal),
                "Generated 0-Engine API selection must name the actual getter: "+provider);
        }
        reviewedHeaders.Add(provider,(getter,header));
    }

    // Source-aware semantics reuse the exact already-generated player
    // provider, whether inline or in an externally owned generic coordinator.
    {
        var patchType=core.GetType(
            "GCETRuntimeProfiler.Core.Services.SemanticPatchContext",true)!;
        var luaType=core.GetType(
            "GCETRuntimeProfiler.Core.Services.SemanticTextFile",true)!;
        var patchCtor=patchType.GetConstructors(
            BindingFlags.Instance|BindingFlags.NonPublic)
            .Single(x=>x.GetParameters().Length==4);
        var fromLua=luaType.GetMethod("From",
            BindingFlags.Static|BindingFlags.NonPublic)!;
        var call=typeof(PassGeneratorService).GetMethod(
            "ComposedSharedProviderCall",
            BindingFlags.Static|BindingFlags.NonPublic)!;
        var relative="TunnelFixture/init.lua";
        Save(relative,"local p=Game.GetPlayer()\n");
        object Lua(string source)=>fromLua.Invoke(null,
            [relative,Encoding.UTF8.GetBytes(source)])!;
        object Patch(Dictionary<string,byte[]> pending)=>
            patchCtor.Invoke([mods,"TunnelFixture","tunnel-rescue",pending]);
        string Player(object context,string source)=>
            (string)call.Invoke(null,[context,Lua(source),"PLAYER"])!;
        var pristine="local p=Game.GetPlayer()\n";
        Check(Player(Patch(new(StringComparer.OrdinalIgnoreCase)),pristine)==
            "Game.GetPlayer()","Author fallback must be preserved");
        var inline=reviewedHeaders["PLAYER"].Header+"\n"+
            "local p=__gcetGetPlayer()\n";
        Check(Player(Patch(new(StringComparer.OrdinalIgnoreCase)),inline)==
            "__gcetGetPlayer()","Tunnel failed to reuse verified inline provider");
        var coordType=core.GetType(
            "GCETRuntimeProfiler.Core.Services.GenericReadCoordinatorSource",true)!;
        var rewrite=coordType.GetMethod("TryRewrite",
            BindingFlags.Static|BindingFlags.NonPublic)!;
        var pending=new Dictionary<string,byte[]>(
            StringComparer.OrdinalIgnoreCase);
        object?[] coordinatorArgs=[mods,relative,pristine,pending,actualRecipes,
            null,null,null,0,0,0,null];
        Check((bool)rewrite.Invoke(null,coordinatorArgs)!,
            "Cannot create reviewed coordinator fixture");
        var source=(string)coordinatorArgs[5]!;
        var worker=(string)coordinatorArgs[6]!;
        var workerRel=(string)coordinatorArgs[7]!;
        pending[workerRel]=Encoding.UTF8.GetBytes(worker);
        Check(Player(Patch(pending),source)=="__gcetNativeReads.GetPlayer()",
            "Tunnel failed to reuse proven external coordinator getter");
        var missing=false;
        try { Player(Patch(new(StringComparer.OrdinalIgnoreCase)),source); }
        catch(TargetInvocationException e)
        {
            missing=e.InnerException?.Message.Contains(
                "dependency is missing",StringComparison.Ordinal)==true;
        }
        Check(missing,"Missing read-coordinator worker was silently accepted");
        var drift=false;
        var bad=inline.Replace(
            "return Game.GetPlayer()","return nil",StringComparison.Ordinal);
        try { Player(Patch(new(StringComparer.OrdinalIgnoreCase)),bad); }
        catch(TargetInvocationException e)
        {
            drift=e.InnerException?.Message.Contains(
                "helper drifted",StringComparison.Ordinal)==true;
        }
        Check(drift,"Drifted current provider fallback was silently accepted");
        // Fixture has a real installed owner so source/worker proof is valid.
        // Remove it before the later broad native-read discovery assertions:
        // this test must not create an unrelated extra generic candidate.
        Directory.Delete(Path.Combine(mods,"TunnelFixture"),true);
        Console.WriteLine("Tunnel source-aware player provider first-pass contract PASS");
    }

    // Real staged-pass regression: previously installed shared-provider helpers
    // retain their Game.* fallback, even when a stale callback range includes
    // the entire helper. Newly discovered author callsites remain eligible.
    var frameGenerator = typeof(PassGeneratorService).GetMethod("TransformFile",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    var candidateType = typeof(PassGeneratorService).GetNestedType(
        "PassCandidate",BindingFlags.NonPublic)!;
    var kindType = typeof(PassGeneratorService).GetNestedType(
        "CandidateKind",BindingFlags.NonPublic)!;
    object NewCandidate(string kind, string owner, string file,
        string provider, string evt, string lua, long id)
    {
        var candidate = Activator.CreateInstance(candidateType,true)!;
        void Set(string property,object value) =>
            candidateType.GetProperty(property)!.SetValue(candidate,value);
        Set("Kind",Enum.Parse(kindType,kind));
        Set("Owner",owner);
        Set("RelativeFile",file);
        Set("RegistrationId",id);
        Set("Provider",provider);
        Set("FrameEvent",evt);
        Set("LineStart",1);
        Set("LineEnd",lua.Split('\n').Length);
        if(kind=="Frame")Set("ApplyFrameDispatch",true);
        return candidate;
    }
    (string Result,int Applied) GenerateGeneric(string lua,object candidate)
    {
        var listType=typeof(List<>).MakeGenericType(candidateType);
        var list=(System.Collections.IList)Activator.CreateInstance(listType)!;
        list.Add(candidate);
        var manifest=new List<object>();
        var skips=new List<object>();
        var value=frameGenerator.Invoke(null,[
            Encoding.UTF8.GetBytes(lua),list,mods,manifest,skips])!;
        var bytes=(byte[])value.GetType().GetProperty("Bytes")!.GetValue(value)!;
        var applied=(int)value.GetType().GetProperty("AppliedTransforms")!.GetValue(value)!;
        return (Encoding.UTF8.GetString(bytes),applied);
    }
    // ANALYZE must use identical source-owned helper proof to GENERATE.
    // A capture's obsolete callback span must not re-admit the generated
    // Game fallback, but a genuinely new author getter remains eligible.
    var maskVerified=typeof(PassGeneratorService).GetMethod(
        "MaskVerifiedSharedProviderFallbacks",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    var reviewedMap=reviewedHeaders["MAPPIN_SYSTEM"].Header;
    var firstRead=reviewedMap+"\nlocal current = __gcetGetMappinSystem()\n";
    string MaskRead(string source) => (string)maskVerified.Invoke(null,[source])!;
    Check(!MaskRead(firstRead).Contains("Game.GetMappinSystem()",
              StringComparison.Ordinal) &&
          MaskRead(firstRead).Contains("current = __gcetGetMappinSystem()",
              StringComparison.Ordinal),
        "ANALYZE rediscovered the preserved Game fallback as new work");
    var partialRead=firstRead+"local additional = Game.GetMappinSystem()\n";
    Check(MaskRead(partialRead).Contains("additional = Game.GetMappinSystem()",
              StringComparison.Ordinal),
        "ANALYZE suppressed an independently missing author getter");
    var driftRead=firstRead.Replace(
        "if __gcetProvider_GetMappinSystem == nil then",
        "if false then",StringComparison.Ordinal);
    Check(MaskRead(driftRead).Contains("return Game.GetMappinSystem()",
              StringComparison.Ordinal),
        "Malformed marked fallback was treated as fully optimized");

    // Verify the Resolver's actual shared-provider admission method,
    // not just the generator's mask in isolation.
    var resolverModel=core.GetType(
        "GCETRuntimeProfiler.Core.Services.CallbackResolverService",true)!;
    var sourceModel=resolverModel.GetNestedType("ResolvedSource",
        BindingFlags.NonPublic)!;
    var inspectProvider=resolverModel.GetMethod("DetectSharedProviderSourceMatches",
        BindingFlags.Static|BindingFlags.NonPublic)!;
    object[] InspectProvider(string lua)
    {
        var model=Activator.CreateInstance(sourceModel,true)!;
        var length=lua.Replace("\r\n","\n",StringComparison.Ordinal).Split('\n').Length;
        sourceModel.GetProperty("FullText")!.SetValue(model,lua);
        sourceModel.GetProperty("CallbackText")!.SetValue(model,lua);
        sourceModel.GetProperty("LineStart")!.SetValue(model,(int?)1);
        sourceModel.GetProperty("LineEnd")!.SetValue(model,(int?)length);
        return ((System.Collections.IEnumerable)inspectProvider.Invoke(null,
            [model,MaskRead(lua)])!).Cast<object>().ToArray();
    }
    Check(InspectProvider(firstRead).Length==0,
        "ANALYZE admitted a completed shared-provider fallback");
    var missingRead=InspectProvider(partialRead);
    Check(missingRead.Length==1 &&
          (string)missingRead[0].GetType().GetProperty("Provider")!
              .GetValue(missingRead[0])! == "MAPPIN_SYSTEM",
        "ANALYZE failed to admit a genuinely missing getter in a partial mod");
    var spoofed=reviewedMap.Replace("return Game.GetMappinSystem()",
        "return Game.GetPlayer()",StringComparison.Ordinal)+
        "\nlocal missing = Game.GetMappinSystem()\n";
    Check(InspectProvider(spoofed).Any(row =>
          (string)row.GetType().GetProperty("Provider")!.GetValue(row)! ==
              "MAPPIN_SYSTEM"),
        "ANALYZE accepted a marker-bearing malformed helper as complete");

    // One owner may register both frame events in a main chunk already
    // holding the LuaJIT maximum of 200 author locals. The authoritative
    // generator must compose BOTH callbacks in one pass without adding any
    // main-chunk local and without duplicating either callback.
    var saturatedOwner = "SaturatedFrameOwner";
    var saturatedLocals = "local " +
        string.Join(",", Enumerable.Range(1,200).Select(i=>"author"+i))+"\n";
    var saturatedSource = saturatedLocals +
        "registerForEvent(\"onUpdate\", function(delta) return delta end)\n" +
        "registerForEvent(\"onDraw\", function() return true end)\n";
    var saturatedFrameCandidates = (System.Collections.IList)
        Activator.CreateInstance(typeof(List<>).MakeGenericType(candidateType))!;
    saturatedFrameCandidates.Add(NewCandidate("Frame",saturatedOwner,
        saturatedOwner+"/init.lua","", "onUpdate", saturatedSource,34101));
    saturatedFrameCandidates.Add(NewCandidate("Frame",saturatedOwner,
        saturatedOwner+"/init.lua","", "onDraw", saturatedSource,34102));
    candidateType.GetProperty("LineStart")!.SetValue(saturatedFrameCandidates[0],2);
    candidateType.GetProperty("LineEnd")!.SetValue(saturatedFrameCandidates[0],2);
    candidateType.GetProperty("LineStart")!.SetValue(saturatedFrameCandidates[1],3);
    candidateType.GetProperty("LineEnd")!.SetValue(saturatedFrameCandidates[1],3);
    var saturatedManifest=new List<object>();
    var saturatedSkips=new List<object>();
    var saturatedResult=frameGenerator.Invoke(null,[
        Encoding.UTF8.GetBytes(saturatedSource),saturatedFrameCandidates,
        mods,saturatedManifest,saturatedSkips])!;
    var saturatedBytes=(byte[])saturatedResult.GetType()
        .GetProperty("Bytes")!.GetValue(saturatedResult)!;
    var saturatedOutput=Encoding.UTF8.GetString(saturatedBytes);
    Check((int)saturatedResult.GetType()
        .GetProperty("AppliedTransforms")!.GetValue(saturatedResult)! == 2 &&
        saturatedManifest.Count==2 && saturatedSkips.Count==0 &&
        saturatedOutput.StartsWith(saturatedLocals,StringComparison.Ordinal) &&
        saturatedOutput.Split("MakeEventRegistrar(\""+saturatedOwner+"\"",
            StringSplitOptions.None).Length==3 &&
        !saturatedOutput.Contains("__gcetRegisterEvent_34101(",
            StringComparison.Ordinal) &&
        !saturatedOutput.Contains("registerForEvent(\"onUpdate\"",
            StringComparison.Ordinal) &&
        !saturatedOutput.Contains("registerForEvent(\"onDraw\"",
            StringComparison.Ordinal) &&
        saturatedOutput.Contains("function(delta) return delta end)",
            StringComparison.Ordinal) &&
        saturatedOutput.Contains("function() return true end)",
            StringComparison.Ordinal) &&
        (int)peakProperty.GetValue(
            budgetMethod.Invoke(null,[saturatedOutput])!)!<=200,
        "Two frame callbacks in a 200-local author chunk were not both "+
        "consolidated in one source-safe scoped pass.");
    Console.WriteLine("200-local author chunk with onUpdate+onDraw: "+
        "two exact scoped registrations; no new main locals PASS");

    var providerIndex=0L;
    foreach(var (provider, pair) in reviewedHeaders)
    {
        providerIndex++;
        var fallback="return Game."+pair.Getter+"()";
        var helper="__gcet"+pair.Getter+"()";
        var source=pair.Header+"\nlocal authorValue = Game."+
            pair.Getter+"()\n"+
            "--[[\nGame."+pair.Getter+"()\n]]\n"+
            "local authorString = \"Game."+pair.Getter+"()\"\n";
        var first=GenerateGeneric(source,NewCandidate("SharedProvider",
            "ProviderRegression","ProviderRegression/init.lua",provider,
            "",source,providerIndex));
        Check(first.Applied==1 &&
              first.Result.Contains(fallback,StringComparison.Ordinal) &&
              first.Result.Contains("local authorValue = "+helper,
                  StringComparison.Ordinal) &&
              !first.Result.Contains("return "+helper,StringComparison.Ordinal) &&
              first.Result.Contains("--[[\nGame."+pair.Getter+"()\n]]",
                  StringComparison.Ordinal) &&
              first.Result.Contains("authorString = \"Game."+pair.Getter+"()\"",
                  StringComparison.Ordinal),
            "Previously optimized "+provider+
            " helper recursively rewrote its fallback or changed inert Lua");
        var repeat=GenerateGeneric(first.Result,NewCandidate("SharedProvider",
            "ProviderRegression","ProviderRegression/init.lua",provider,
            "",first.Result,providerIndex));
        Check(repeat.Applied==0 && repeat.Result==first.Result,
            "Repeated generic shared-provider optimization mutated "+
            provider+" already-complete stage");
        var onlyFallback=pair.Header+"\n";
        var unchanged=GenerateGeneric(onlyFallback,NewCandidate("SharedProvider",
            "ProviderRegression","ProviderRegression/init.lua",provider,
            "",onlyFallback,providerIndex));
        Check(unchanged.Applied==0 && unchanged.Result==onlyFallback,
            "Old capture source range reprocessed "+provider+" fallback");
    }

    var commentedOnly = "--[[\nGame.GetMappinSystem()\n]]\n"+
        "local authorString = \"Game.GetMappinSystem()\"\n";
    var commentedNoop=GenerateGeneric(commentedOnly,
        NewCandidate("SharedProvider","CommentOnly","CommentOnly/init.lua",
            "MAPPIN_SYSTEM","",commentedOnly,8500));
    Check(commentedNoop.Applied==0 && commentedNoop.Result==commentedOnly,
        "Shared provider rewrote Game getter text inside non-executable Lua");

    // One-pass pristine source must emit complete generic helper and re-entry
    // must preserve that helper when no original callsite remains.
    var pristineProvider="local sourceValue = Game.GetMappinSystem()\n";
    var pristineCandidate=NewCandidate("SharedProvider","Pristine",
        "Pristine/init.lua","MAPPIN_SYSTEM","",pristineProvider,9101);
    var pristinePass=GenerateGeneric(pristineProvider,pristineCandidate);
    Check(pristinePass.Applied==1 &&
          pristinePass.Result.Contains("return Game.GetMappinSystem()") &&
          pristinePass.Result.Contains(
              "sourceValue = __gcetGetMappinSystem()"),
        "Pristine generic pass did not generate a safe full helper");
    var pristineRepeat=GenerateGeneric(pristinePass.Result,
        NewCandidate("SharedProvider","Pristine","Pristine/init.lua",
            "MAPPIN_SYSTEM","",pristinePass.Result,9101));
    Check(pristineRepeat.Applied==0 &&
          pristineRepeat.Result==pristinePass.Result,
        "Newly generated helper was reapplied on the next pass");

    // Multiple callbacks in one already optimized mod must use its single
    // source-proven owner registrar, irrespective of subsequent capture IDs.
    const string frameOwner = "FrameRegression";
    var oldFrameHeader =
        "-- G-CET generated frame registrar: source-selected from resolver evidence.\n"+
        "local __gcetRegisterEvent_254 = registerForEvent\n"+
        "do\n"+
        "    local __gcetOk, __gcetEngine = pcall(GetMod, \"0-Engine\")\n"+
        "    local __gcetApi = __gcetEngine\n"+
        "    if __gcetOk and type(__gcetApi) == \"table\" and type(__gcetApi.MakeEventRegistrar) == \"function\" then\n"+
        "        __gcetRegisterEvent_254 = __gcetApi.MakeEventRegistrar(\"FrameRegression\", registerForEvent)\n"+
        "    end\n"+
        "end\n";
    var previouslyOptimized=oldFrameHeader+
        "__gcetRegisterEvent_254(\"onDraw\", function() end)\n"+
        "registerForEvent(\"onUpdate\", function(dt) end)\n";
    var registered=GenerateGeneric(previouslyOptimized,
        NewCandidate("Frame",frameOwner,"FrameRegression/init.lua","",
            "onUpdate",previouslyOptimized,800001));
    Check(registered.Applied==1 &&
          registered.Result.Contains(
              "__gcetRegisterEvent_254(\"onUpdate\", function(dt) end)") &&
          registered.Result.Split(
              "G-CET generated frame registrar:").Length==2 &&
          !registered.Result.Contains("__gcetRegisterEvent_800001"),
        "Later callback inserted duplicate frame-registration owner");
    var registeredAgain=GenerateGeneric(registered.Result,
        NewCandidate("Frame",frameOwner,"FrameRegression/init.lua","",
            "onUpdate",registered.Result,800002));
    Check(registeredAgain.Applied==0 && registeredAgain.Result==registered.Result,
        "Second regeneration duplicated already routed frame callback");
    // A newly discovered source-first onUpdate must NOT suppress a different
    // measured onUpdate in the same Lua file. This used to discard an entire
    // measured frame stage just because both shared file/event identity.
    var readCandidates=typeof(PassGeneratorService).GetMethod(
        "ReadCandidates",BindingFlags.NonPublic|BindingFlags.Static)!;
    string DistinctStageDecision(int secondLine) => JsonSerializer.Serialize(new
    {
        callbackFamilies = new[] { new
        {
            resolverFamily="ONUPDATE",
            topConsumers = new object[] {
                new {
                    registrationId=103L,owner="TwoCallbacks",
                    sourceFirst=false,
                    source=new { RelativeFile="TwoCallbacks/init.lua",LineStart=1,LineEnd=3 },
                    generic=new {
                        Automatable=true,Pattern="FRAME_DISPATCH_CONSOLIDATION",
                        RecipeFamilies=new[]{"FRAME_DISPATCH_CONSOLIDATION"}
                    }
                },
                new {
                    registrationId=104L,owner="TwoCallbacks",
                    sourceFirst=true,
                    source=new { RelativeFile="TwoCallbacks/init.lua",
                        LineStart=secondLine,LineEnd=secondLine+2 },
                    generic=new {
                        Automatable=true,Pattern="FRAME_DISPATCH_CONSOLIDATION",
                        RecipeFamilies=new[]{"FRAME_DISPATCH_CONSOLIDATION"}
                    }
                }
            }
        }}
    });
    int CandidateCount(string decision) {
        using var j=JsonDocument.Parse(decision);
        var list=(System.Collections.ICollection)readCandidates.Invoke(
            null,[j.RootElement])!;
        return list.Count;
    }
    Check(CandidateCount(DistinctStageDecision(5))==2,
        "Distinct source-first callback in same file/event discarded measured stage");
    Check(CandidateCount(DistinctStageDecision(1))==1,
        "Same source callback was admitted through both measured and source-first paths");
    Console.WriteLine("Distinct source-first / measured callback coalescing: PASS");
    Console.WriteLine("Generic source-complete provider fallback and single-owner frame rerun: PASS");

    // CyberStunts plus other unrelated authors used the current-context
    // handler. A player-epoch-only cached native reference may become stale
    // while loading menus without changing the PlayerPuppet identity.
    // Prove the actual 0-Engine generator, not a handwritten expected snippet.
    var fixedRuntime=core.GetType(
        "GCETRuntimeProfiler.Core.Services.FixedZeroEngineRuntime",true)!;
    var sharedAccessor=fixedRuntime.GetMethod("AddSharedSystemAccessors",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    var hostBuild=fixedRuntime.GetMethod("BuildHostCompatibilityBlock",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    var hostUpgrade=fixedRuntime.GetMethod("TryBuildHostCompatibilityInit",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    byte[] MakeShared(string text) =>
        (byte[])sharedAccessor.Invoke(null,[Encoding.UTF8.GetBytes(text)])!;
    var stockEngine="local Engine={}\nfunction Engine.GetPlayer()\n    return GetPlayer()\nend\nreturn Engine\n";
    var shared=Encoding.UTF8.GetString(MakeShared(stockEngine));
    const string liveRequest="function Engine.GetSystemRequestsHandler()\n    return Game.GetSystemRequestsHandler()\nend";
    const string oldCachedRequest="function Engine.GetSystemRequestsHandler()\n    return __gcetGetSharedProvider(\"SYSTEM_REQUESTS_HANDLER\")\nend";
    Check(shared.Contains(liveRequest,StringComparison.Ordinal) &&
          !shared.Contains(oldCachedRequest,StringComparison.Ordinal) &&
          shared.Contains("function Engine.GetQuestsSystem()\n    return __gcetGetSharedProvider(\"QUESTS_SYSTEM\")",StringComparison.Ordinal),
        "Native requests must resolve fresh while unrelated providers retain source-proven caching");
    Check(Encoding.UTF8.GetString(MakeShared(shared)) == shared,
        "Fresh shared-provider generation is not idempotent");
    var historicShared=shared.Replace(liveRequest,oldCachedRequest,
        StringComparison.Ordinal);
    Check(Encoding.UTF8.GetString(MakeShared(historicShared)) == shared,
        "Previous cached runtime could not upgrade in its existing authoritative generator");
    var driftedShared=historicShared.Replace(oldCachedRequest,
        "function Engine.GetSystemRequestsHandler()\n    return Game.GetQuestsSystem()\nend",
        StringComparison.Ordinal);
    var refusedDrift=false;
    try { MakeShared(driftedShared); }
    catch (TargetInvocationException ex) when (ex.InnerException is InvalidOperationException)
    { refusedDrift=true; }
    Check(refusedDrift,"Unrecognized native context getter drift was silently accepted");

    var hostSource=(string)hostBuild.Invoke(null,["Mod","\n"])!;
    const string liveHost="function __gcetApi.GetSystemRequestsHandler()\n            return Game.GetSystemRequestsHandler()\n        end";
    const string cachedHost="function __gcetApi.GetSystemRequestsHandler()\n            return __gcetGetSharedProvider(\"SYSTEM_REQUESTS_HANDLER\")\n        end";
    Check(hostSource.Contains(liveHost,StringComparison.Ordinal) &&
          !hostSource.Contains(cachedHost,StringComparison.Ordinal) &&
          hostSource.Contains("function __gcetApi.GetQuestsSystem()",StringComparison.Ordinal),
        "Generic host compatibility bridge still memoizes menu-specific native context");
    // The real live source carries BOTH exported Engine and Engine.GCET
    // bridges. Native-read Lua chooses GCET first, so a fixed top-level
    // Engine accessor alone is a false completion signal. Reproduce the
    // old stale adapter from the user's crash overlay without importing
    // their third-party original source or depending on exact file hashes.
    var mixedStock = stockEngine.Replace("return Engine\n",
        hostSource.Replace(liveHost,cachedHost,StringComparison.Ordinal) +
        "\nreturn Engine\n",StringComparison.Ordinal);
    var mixedGenerated = Encoding.UTF8.GetString(MakeShared(mixedStock));
    Check(mixedGenerated.Contains(liveRequest,StringComparison.Ordinal) &&
          mixedGenerated.Contains(liveHost,StringComparison.Ordinal) &&
          !mixedGenerated.Contains(cachedHost,StringComparison.Ordinal),
        "Crash regression: known Engine plus preferred GCET adapter still caches a volatile native handler");
    Check(Encoding.UTF8.GetString(MakeShared(mixedGenerated)) == mixedGenerated,
        "Paired known-runtime host repair is not idempotent");
    var mixedOlder = mixedGenerated
        .Replace(liveRequest,oldCachedRequest,StringComparison.Ordinal)
        .Replace(liveHost,cachedHost,StringComparison.Ordinal);
    Check(Encoding.UTF8.GetString(MakeShared(mixedOlder)) == mixedGenerated,
        "Previously optimized double-cached runtime did not upgrade both methods");
    var mixedDrift=mixedOlder.Replace(cachedHost,
        cachedHost.Replace("__gcetGetSharedProvider", "__unrecognized"),
        StringComparison.Ordinal);
    var mixedDriftRefused=false;
    try { MakeShared(mixedDrift); }
    catch(TargetInvocationException ex) when(ex.InnerException is InvalidOperationException)
    { mixedDriftRefused=true; }
    Check(mixedDriftRefused,
        "Unrecognized live host adapter drift was accepted instead of refusing");

    var historicHost="local Mod={}\n"+hostSource.Replace(liveHost,cachedHost,
        StringComparison.Ordinal)+"\nreturn Mod\n";
    object?[] hostArgs=[Encoding.UTF8.GetBytes(historicHost),null,null];
    var hostOk=(bool)hostUpgrade.Invoke(null,hostArgs)!;
    var normalizedHost=Encoding.UTF8.GetString((byte[])hostArgs[1]!);
    Check(hostOk && normalizedHost.Contains(liveHost,StringComparison.Ordinal) &&
          !normalizedHost.Contains(cachedHost,StringComparison.Ordinal),
        "Existing host compatibility runtime did not upgrade cached native handler");
    hostArgs=[Encoding.UTF8.GetBytes(normalizedHost),null,null];
    Check((bool)hostUpgrade.Invoke(null,hostArgs)! &&
          Encoding.UTF8.GetString((byte[])hostArgs[1]!)==normalizedHost,
        "Host compatibility upgrade must be idempotent");
    Console.WriteLine("Volatile requests-handler: current getter on menu transition, staged upgrade, host compatibility and drift refusal PASS");

    Check(reviewedHeaders.Count==26,
        "Unexpected 0-Engine shared-provider catalog size; re-review full recipes.");
    Console.WriteLine("26 shared provider recipes have fully resolved getter names "+
        "and independently verified original fallbacks: PASS");

    // Regression from the 2026-10-24 CLEAN AudioXL-base pass: the pristine
    // Dedrapanamgoondate source had NO existing G-CET provider helpers and
    // projected to >200 locals. The old worker-only-if-marked admission
    // silently applied seven getters inline and deferred BlackboardSystem /
    // TeleportationFacility. One composed pass must emit an owned read worker.
    // Build a source-shaped pristine near-limit case that specifically proves
    // projection triggers from author getter calls, not pre-existing G-CET.
    var pristineReadRoot=Path.Combine(root,"pristine-audioxl-native-reads");
    var pristineReadPath=Path.Combine(pristineReadRoot,"CleanAudioXL","init.lua");
    Directory.CreateDirectory(Path.GetDirectoryName(pristineReadPath)!);
    var authorLocals="local "+string.Join(",",
        Enumerable.Range(1,195).Select(i=>"author"+i));
    var pristineAudioSource=authorLocals+"\n"+
        "local cue = 'AudioXL.AudioXLLua'\n"+
        "-- Game.GetStatusEffectSystem() is not executable\n"+
        "return Game.GetPlayer(), Game.GetQuestsSystem(), "+
        "Game.GetScriptableSystemsContainer(), "+
        "Game.GetBlackboardSystem(), Game.GetTeleportationFacility()\n";
    File.WriteAllText(pristineReadPath,pristineAudioSource,new UTF8Encoding(false));
    var pristineStages=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var pristineCounts=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var pristineManifest=new List<object>();
    var pristineSkips=new List<object>();
    Func<string,IEnumerable<string>> pristineHeaders=p=>reviewedHeaders[p].Header.Split('\n');
    object?[] pristineArgs=[pristineReadRoot,pristineStages,pristineCounts,
                            pristineManifest,pristineSkips,pristineHeaders];
    Check((int)workerStage.Invoke(null,pristineArgs)! ==1 && pristineSkips.Count==0,
        "Pristine AudioXL-style near-limit source must get a worker in ONE pass: "+
        string.Join("; ",pristineSkips.Select(x=>JsonSerializer.Serialize(x))));
    var pristineGenerated=Encoding.UTF8.GetString(
        pristineStages["CleanAudioXL/init.lua"]);
    var pristineWorkerPath=pristineStages.Keys.Single(x=>
        x.StartsWith("CleanAudioXL/GCET_Semantic/gcet_native_reads_",
            StringComparison.Ordinal));
    var pristineWorker=Encoding.UTF8.GetString(pristineStages[pristineWorkerPath]);
    foreach(var getter in new[]{
        "GetPlayer","GetQuestsSystem","GetScriptableSystemsContainer",
        "GetBlackboardSystem","GetTeleportationFacility"})
    {
        Check(pristineGenerated.Contains("__gcetNativeReads."+getter+"()",
                  StringComparison.Ordinal) &&
              pristineWorker.Contains("return Game."+getter+"()",
                  StringComparison.Ordinal),
            "Pristine worker lost original getter fallback: "+getter);
    }
    Check(pristineGenerated.Contains(authorLocals,StringComparison.Ordinal) &&
          pristineGenerated.Contains("AudioXL.AudioXLLua",StringComparison.Ordinal) &&
          pristineGenerated.Contains("-- Game.GetStatusEffectSystem()",
              StringComparison.Ordinal) &&
          (int)peakProperty.GetValue(
              budgetMethod.Invoke(null,[pristineGenerated])!)! <=200 &&
          File.ReadAllText(pristineReadPath)==pristineAudioSource,
        "Pristine read coordinator damaged author code, cue, local budget or input");
    var pristineRepeatManifest=new List<object>();
    object?[] pristineRepeatArgs=[pristineReadRoot,pristineStages,pristineCounts,
        pristineRepeatManifest,new List<object>(),pristineHeaders];
    Check((int)workerStage.Invoke(null,pristineRepeatArgs)! ==0 &&
          pristineRepeatManifest.Count==0,
        "Pristine source coordinator duplicated on repeat pass");
    object?[] pristineNativeArgs=[document.RootElement,pristineReadRoot,
        pristineStages,pristineCounts,new List<object>(),new List<object>(),
        pristineHeaders];
    Check((int)stage.Invoke(null,pristineNativeArgs)! ==0,
        "Native-read stage must not duplicate or bypass a composed worker");
    Console.WriteLine("Pristine AudioXL-style 196-local five-provider source "+
        "-> owned worker; zero deferrals, idempotence and fallback: PASS");

    // Full legacy-placeholder inventory from the supplied 08:14 live stack:
    // 45 invalid generated expressions in 16 Lua source files owned by two
    // installed mods. Recreate only G-CET-generated provider blocks.
    var brokenByFile=new (string Path,string[] Families)[]
    {
        ("DedraThirdPersonCombatAddon/init.lua",
            ["BLACKBOARD_SYSTEM","SCRIPTABLE_SYSTEMS_CONTAINER","TRANSACTION_SYSTEM"]),
        ("marmurbank/external/GameUI.lua",
            ["ALL_BLACKBOARD_DEFS","BLACKBOARD_SYSTEM","QUESTS_SYSTEM","TIME_SYSTEM"]),
        ("marmurbank/external/InteractionUI.lua",
            ["AUDIO_SYSTEM","STATUS_EFFECT_SYSTEM","BLACKBOARD_SYSTEM"]),
        ("marmurbank/external/Lang.lua",["SCRIPTABLE_SYSTEMS_CONTAINER"]),
        ("marmurbank/external/Util.lua",
            ["ALL_BLACKBOARD_DEFS","BLACKBOARD_SYSTEM","MAPPIN_SYSTEM",
             "QUESTS_SYSTEM","TIME_SYSTEM","TRANSACTION_SYSTEM","UI_SYSTEM"]),
        ("marmurbank/init.lua",
            ["ALL_BLACKBOARD_DEFS","BLACKBOARD_SYSTEM","JOURNAL_MANAGER","QUESTS_SYSTEM"]),
        ("marmurbank/module/Bank.lua",
            ["AUDIO_SYSTEM","DYNAMIC_ENTITY_SYSTEM","QUESTS_SYSTEM",
             "SCRIPTABLE_SYSTEMS_CONTAINER","STATUS_EFFECT_SYSTEM",
             "TIME_SYSTEM","TRANSACTION_SYSTEM"]),
        ("marmurbank/module/Calendar.lua",
            ["QUESTS_SYSTEM","SCRIPTABLE_SYSTEMS_CONTAINER","TIME_SYSTEM"]),
        ("marmurbank/module/PartsFinancing.lua",["SCRIPTABLE_SYSTEMS_CONTAINER"]),
        ("marmurbank/module/PhoneAlerts.lua",
            ["ALL_BLACKBOARD_DEFS","BLACKBOARD_SYSTEM","SYSTEM_REQUESTS_HANDLER"]),
        ("marmurbank/module/Spawn.lua",["DYNAMIC_ENTITY_SYSTEM","MAPPIN_SYSTEM"]),
        ("marmurbank/module/SpawnHub.lua",["STATUS_EFFECT_SYSTEM"]),
        ("marmurbank/module/SpawnListener.lua",["MAPPIN_SYSTEM"]),
        ("marmurbank/module/SpawnUtil.lua",["DYNAMIC_ENTITY_SYSTEM","WORKSPOT_SYSTEM"]),
        ("marmurbank/module/TheftProtection.lua",["TIME_SYSTEM"]),
        ("marmurbank/ui/ATMKeypad.lua",["AUDIO_SYSTEM","QUESTS_SYSTEM"])
    };
    var legacyRoot=Path.Combine(root,"legacy-interpolation-repair");
    foreach(var row in brokenByFile)
    {
        var file=Path.Combine(legacyRoot,row.Path.Replace('/',Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        var blocks=row.Families.Select(f=>{
            var (getter,header)=reviewedHeaders[f];
            return header.TrimEnd('\r','\n').Replace(
                "__gcetEngine.GCET."+getter,
                "__gcetEngine.GCET.{recipe.EngineGetter}",StringComparison.Ordinal);
        });
        var source=string.Join("\n\n",blocks)+"\n\nreturn true\n";
        File.WriteAllText(file,source,new UTF8Encoding(false));
    }
    var repairType=core.GetType(
        "GCETRuntimeProfiler.Core.Services.SharedProviderTemplateRepairSource",true)!;
    var repairStage=repairType.GetMethod("TryStage",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    Func<string,IEnumerable<string>> fullHeaders=f=>reviewedHeaders[f].Header.Split('\n');
    var repairedStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var repairCounts=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var repairManifest=new List<object>();
    var repairSkipped=new List<object>();
    object?[] repairArgs=[legacyRoot,repairedStaged,repairCounts,
        repairManifest,repairSkipped,fullHeaders];
    Check((int)repairStage.Invoke(null,repairArgs)==1 &&
          repairSkipped.Count==0 && repairManifest.Count==1 &&
          repairCounts.Values.Sum()==3,
        "Legacy placeholders not recovered for all 16 files/45 expressions: "+
        string.Join("; ",repairSkipped.Select(x=>
            System.Text.Json.JsonSerializer.Serialize(x))));
    foreach(var row in brokenByFile)
    {
        if (ModOptimizationBlacklist.IsBlacklistedPath(row.Path))
        {
            Check(!repairedStaged.ContainsKey(row.Path) &&
                  File.ReadAllText(Path.Combine(legacyRoot,
                      row.Path.Replace('/',Path.DirectorySeparatorChar)))
                      .Contains("{recipe.EngineGetter}",StringComparison.Ordinal),
                "Blacklisted bank source was touched: "+row.Path);
            continue;
        }
        var result=Encoding.UTF8.GetString(repairedStaged[row.Path]);
        Check(!result.Contains("{recipe.EngineGetter}",StringComparison.Ordinal) &&
              result.Contains("return Game.",StringComparison.Ordinal) &&
              File.ReadAllText(Path.Combine(legacyRoot,row.Path.Replace('/',
                  Path.DirectorySeparatorChar))).Contains("{recipe.EngineGetter}"),
            "Legacy worker repair was incomplete or mutated installed Lua: "+row.Path);
        foreach(var family in row.Families)
        {
            var (getter,_) = reviewedHeaders[family];
            Check(result.Contains("GCET."+getter,StringComparison.Ordinal),
                "Correct getter missing in source-owned repair "+row.Path+"/"+family);
        }
    }
    var repeatLedger=new List<object>();
    object?[] repeatRepairArgs=[legacyRoot,repairedStaged,repairCounts,
        repeatLedger,new List<object>(),fullHeaders];
    Check((int)repairStage.Invoke(null,repeatRepairArgs)==0 &&
          repeatLedger.Count==0,
        "Repeat generation rewrote already-corrected legacy provider blocks");
    // A text replacement is NOT permission to accept other source drift.
    var invalidSource=File.ReadAllText(Path.Combine(legacyRoot,
        "marmurbank/external/GameUI.lua")).Replace(
        "return Game.GetQuestsSystem()",
        "return Game.GetChangedQuestsSystem()",StringComparison.Ordinal);
    var tryRepair=repairType.GetMethod("TryRepair",
        BindingFlags.NonPublic|BindingFlags.Static)!;
    object?[] invalidArgs=[invalidSource,fullHeaders,null,0,null,null];
    Check(!(bool)tryRepair.Invoke(null,invalidArgs)! &&
          (string)invalidArgs[2]! == invalidSource,
        "Semantic drift passed unreviewed legacy source repair");
    Console.WriteLine("Legacy provider migration: combat addon repaired; "+
        "all 15 Marmur Bank files/42 expressions excluded from generated output: PASS");

    foreach(var (provider,getter) in new[]{
        ("MAPPIN_SYSTEM","GetMappinSystem"),
        ("BLACKBOARD_SYSTEM","GetBlackboardSystem"),
        ("DYNAMIC_ENTITY_SYSTEM","GetDynamicEntitySystem"),
        ("AI_NAVIGATION_SYSTEM","GetAINavigationSystem")})
    {
        var testRoot=Path.Combine(root,"reviewed-provider-"+provider);
        var owner=Path.Combine(testRoot,"Reviewed");
        Directory.CreateDirectory(owner);
        var helper=string.Join("\n",actualRecipes(provider))
            .Replace("    if ","\tif ",StringComparison.Ordinal);
        var code=helper+"\n"+"local "+
            string.Join(",",Enumerable.Range(1,198).Select(n=>"v"+n))+
            "\nreturn __gcet"+getter+"(), Game.GetPlayer()\n";
        code=code.Replace("\n","\r\n",StringComparison.Ordinal);
        var target=Path.Combine(owner,"init.lua");
        File.WriteAllText(target,code,new UTF8Encoding(false));
        var changed=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
        var diagnostics=new List<object>();
        object?[] arguments=[testRoot,changed,new Dictionary<string,int>(),
            new List<object>(),diagnostics,actualRecipes];
        Check((int)workerStage.Invoke(null,arguments)==1&&diagnostics.Count==0,
            "Production helper with CRLF/indentation was rejected: "+provider);
        var bridge=Encoding.UTF8.GetString(changed["Reviewed/init.lua"]);
        var workerPath=changed.Keys.Single(x=>x.Contains("GCET_Semantic/gcet_native_reads_"));
        var emitted=Encoding.UTF8.GetString(changed[workerPath]);
        Check(bridge.Contains("\r\n",StringComparison.Ordinal) &&
              bridge.Contains("__gcetNativeReads."+getter+"()") &&
              !bridge.Contains("local function __gcet"+getter+"()") &&
              emitted.Contains("return Game."+getter+"()") &&
              emitted.Contains("pcall(GetMod, \"0-Engine\")") &&
              File.ReadAllText(target)==code,
            "Relocation did not preserve exact 0-Engine/Game fallback "+provider);
        var drift=code.Replace("return Game."+getter+"()",
            "return Game.Nonmatching"+getter+"()",StringComparison.Ordinal);
        File.WriteAllText(target,drift,new UTF8Encoding(false));
        var negative=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
        var reasons=new List<object>();
        object?[] rejectArgs=[testRoot,negative,new Dictionary<string,int>(),
            new List<object>(),reasons,actualRecipes];
        Check((int)workerStage.Invoke(null,rejectArgs)==0 &&
              negative.Count==0 && reasons.Count==1,
            "Non-layout source change must refuse the "+provider+" worker");
    }
    Console.WriteLine("Production 0-Engine provider bodies: CRLF and indentation admitted, "+
        "unknown getter bodies refused: PASS");

    // Match the full generated helper inventories in the four owners that
    // reported false semantic source drift in the 07:21 pass. The 28 family
    // markers/ordering come from the supplied modsLIVER archive; only G-CET
    // generated helpers are recreated, no author mod source is committed.
    var currentStackSpecs=new[] {
        (Owner:"CourierJobs", File:"init.lua",
         Families:new[]{"MAPPIN_SYSTEM","UI_SYSTEM"}, AuthorLocals:196, CRLF:true),
        (Owner:"DedraJNCJoytoy", File:"init.lua",
         Families:new[]{"BLACKBOARD_SYSTEM","MAPPIN_SYSTEM","PLAYER",
            "SCRIPTABLE_SYSTEMS_CONTAINER","STATUS_EFFECT_SYSTEM",
            "TELEPORTATION_FACILITY","TIME_SYSTEM","TRANSACTION_SYSTEM",
            "UI_SYSTEM"}, AuthorLocals:182, CRLF:false),
        (Owner:"Dedrapanamgoondate", File:"init.lua",
         Families:new[]{"DYNAMIC_ENTITY_SYSTEM","MAPPIN_SYSTEM","PLAYER",
            "QUESTS_SYSTEM","SCRIPTABLE_SYSTEMS_CONTAINER",
            "STATUS_EFFECT_SYSTEM","TELEPORTATION_FACILITY","TIME_SYSTEM"},
         AuthorLocals:184, CRLF:false),
        (Owner:"hotscenes", File:"hotscenes_nc_delights.lua",
         Families:new[]{"AI_NAVIGATION_SYSTEM","ALL_BLACKBOARD_DEFS",
            "BLACKBOARD_SYSTEM","CAMERA_SYSTEM","DYNAMIC_ENTITY_SYSTEM",
            "MAPPIN_SYSTEM","QUESTS_SYSTEM",
            "SCRIPTABLE_SYSTEMS_CONTAINER","WORKSPOT_SYSTEM"},
         AuthorLocals:181, CRLF:true)
    };
    var liveCasesRoot=Path.Combine(root,"live-provider-inventory");
    foreach(var x in currentStackSpecs)
    {
        var folder=Path.Combine(liveCasesRoot,x.Owner);
        Directory.CreateDirectory(folder);
        // Source helpers may reside in author submodules, but the current
        // CET inventory still requires the mod's root entrypoint. A Vortex
        // orphan without it must not be discovered as an installed owner.
        if (!x.File.Equals("init.lua",StringComparison.OrdinalIgnoreCase))
            File.WriteAllText(Path.Combine(folder,"init.lua"),
                "-- valid installed CET owner\n",new UTF8Encoding(false));
        var helpers=string.Join("\n\n",x.Families.Select(
            family=>string.Join("\n",actualRecipes(family)).TrimEnd('\r','\n')));
        var source=helpers+"\n\nlocal "+
            string.Join(",",Enumerable.Range(1,x.AuthorLocals).Select(i=>"v"+i))+
            "\nreturn Game.GetStatsSystem()\n";
        if(x.CRLF)source=source.Replace("\n","\r\n",StringComparison.Ordinal);
        File.WriteAllText(Path.Combine(folder,x.File),source,new UTF8Encoding(false));
    }
    var groupedStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var groupedCounts=new Dictionary<string,int>();
    var groupedManifest=new List<object>();
    var groupedSkips=new List<object>();
    object?[] groupedArgs=[liveCasesRoot,groupedStaged,groupedCounts,
        groupedManifest,groupedSkips,actualRecipes];
    Check((int)workerStage.Invoke(null,groupedArgs)==4 &&
          groupedSkips.Count==0 && groupedManifest.Count==4,
        "Full source helper inventories were rejected: "+
            string.Join("; ",groupedSkips.Select(item=>System.Text.Json.JsonSerializer.Serialize(item))));
    foreach(var x in currentStackSpecs)
    {
        var file=x.Owner+"/"+x.File;
        var groupedSource=Encoding.UTF8.GetString(groupedStaged[file]);
        var generatedFiles=groupedStaged.Keys
            .Where(k=>k.StartsWith(x.Owner+"/GCET_Semantic/gcet_native_reads_",
                StringComparison.OrdinalIgnoreCase)).ToArray();
        Check(generatedFiles.Length==1,
            "Missing or duplicated extracted Lua worker for "+x.Owner);
        var workerText=Encoding.UTF8.GetString(groupedStaged[generatedFiles[0]]);
        foreach(var family in x.Families)
        {
            var reviewedMarker="-- G-CET shared provider: "+family;
            Check(!groupedSource.Contains(reviewedMarker,StringComparison.Ordinal) &&
                  workerText.Contains(reviewedMarker,StringComparison.Ordinal),
                "Provider not moved exactly once to owner worker: "+x.Owner+"/"+family);
        }
        Check(groupedSource.Contains("__gcetNativeReads.GetStatsSystem()") &&
              workerText.Contains("return Game.GetStatsSystem()") &&
              groupedSource.Contains("local v1,v2,v3") &&
              File.ReadAllText(Path.Combine(liveCasesRoot,x.Owner,x.File))
                  .Contains("-- G-CET shared provider: "+x.Families[0],
                      StringComparison.Ordinal),
            "Owner source, fallback or author declarations changed: "+x.Owner);
    }
    Console.WriteLine("07:21 live provider inventories: 4 owners, 28 generated helpers "+
        "relocated, 4 workers, exact author source retained: PASS");

    // October 23 CourierJobs had a genuine older provider selection recipe,
    // not an author edit: permit precisely this reviewed historical expression
    // while keeping that source helper's unchanged body in the worker.
    var uireview=reviewedHeaders["UI_SYSTEM"].Header;
    var latestGuard=
        "local __gcetApi = type(__gcetEngine.GCET) == \"table\" and " +
        "type(__gcetEngine.GCET.GetUISystem) == \"function\" and " +
        "__gcetEngine.GCET or __gcetEngine";
    var formerGuard=
        "local __gcetApi = type(__gcetEngine.GCET) == \"table\" and " +
        "__gcetEngine.GCET or __gcetEngine";
    Check(uireview.Contains(latestGuard,StringComparison.Ordinal),
        "Current UI_SYSTEM recipe unavailable");
    var olderUi=uireview.Replace(latestGuard,formerGuard,StringComparison.Ordinal);
    var validateProvider=workerType.GetMethod("TryFindProviderBlock",
        BindingFlags.Static|BindingFlags.NonPublic)!;
    object?[] legacyArgs=[olderUi,"UI_SYSTEM","GetUISystem",uireview,"",""];
    Check((bool)validateProvider.Invoke(null,legacyArgs)! &&
          ((string)legacyArgs[4]!).TrimEnd('\r','\n') == olderUi.TrimEnd('\r','\n'),
        "Legacy UI_SYSTEM selection was not source-proven verbatim");
    var poisoned=olderUi.Replace("return Game.GetUISystem()",
        "return Game.GetQuestsSystem()",StringComparison.Ordinal);
    object?[] poisonArgs=[poisoned,"UI_SYSTEM","GetUISystem",uireview,"",""];
    Check(!(bool)validateProvider.Invoke(null,poisonArgs)!,
        "Different original Game getter must not pass historical recipe proof");
    var driftRoot=Path.Combine(root,"legacy-courier-ui");
    Directory.CreateDirectory(Path.Combine(driftRoot,"CourierJobs"));
    var oldFile=olderUi+"\nlocal "+
        string.Join(",",Enumerable.Range(1,195).Select(i=>"l"+i))+
        "\nreturn __gcetGetUISystem(), Game.GetPlayer()\n";
    File.WriteAllText(Path.Combine(driftRoot,"CourierJobs","init.lua"),
        oldFile,new UTF8Encoding(false));
    var legacyStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var legacySkips=new List<object>();
    object?[] legacyStage=[driftRoot,legacyStaged,
        new Dictionary<string,int>(),new List<object>(),
        legacySkips,actualRecipes];
    Check((int)workerStage.Invoke(null,legacyStage)==1 && legacySkips.Count==0 &&
          legacyStaged.Keys.Any(x=>x.Contains("/GCET_Semantic/gcet_native_reads_",
              StringComparison.OrdinalIgnoreCase)),
        "Older CourierJobs provider helper still rejected by worker migration");
    Check(legacyStaged.Where(x=>x.Key.Contains("/GCET_Semantic/"))
          .Any(x=>Encoding.UTF8.GetString(x.Value).Contains(
              formerGuard,StringComparison.Ordinal)),
        "Legacy helper's original 0-Engine preference was silently rewritten");

    // Initial 190-ish main chunk locals need not trigger the old 197
    // threshold: if full native read reuse would exceed 200, extract the
    // G-CET-owned provider now and share the other native reads via worker.
    var projectionRoot=Path.Combine(root,"projected-native-limit");
    Directory.CreateDirectory(Path.Combine(projectionRoot,"Projected"));
    var projectionSource=string.Join("\n",actualRecipes("UI_SYSTEM"))+
        "\nlocal "+string.Join(",",Enumerable.Range(1,187).Select(i=>"author"+i))+
        "\nreturn Game.GetBlackboardSystem(), Game.GetQuestsSystem(), "+
        "Game.GetTimeSystem(), Game.GetPlayer(), Game.GetTransactionSystem(), "+
        "Game.GetMappinSystem(), Game.GetStatsSystem(), Game.GetWorkspotSystem()\n";
    var projectionPeak=(int)peakProperty.GetValue(
        budgetMethod.Invoke(null,[projectionSource])!)!;
    Check(projectionPeak<197,"Projected-overflow test must begin below 197");
    File.WriteAllText(Path.Combine(projectionRoot,"Projected","init.lua"),
        projectionSource,new UTF8Encoding(false));
    var projectionStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var projectionSkips=new List<object>();
    object?[] projectionArgs=[projectionRoot,projectionStaged,
        new Dictionary<string,int>(),new List<object>(),
        projectionSkips,actualRecipes];
    Check((int)workerStage.Invoke(null,projectionArgs)==1 &&
          projectionSkips.Count==0,
        "Projected overflow did not trigger worker extraction below 197 locals");
    var projectionMain=Encoding.UTF8.GetString(projectionStaged["Projected/init.lua"]);
    var projectionWorker=Encoding.UTF8.GetString(projectionStaged.Single(x=>
        x.Key.StartsWith("Projected/GCET_Semantic/gcet_native_reads_",
           StringComparison.Ordinal)).Value);
    Check(projectionMain.Contains("__gcetNativeReads.GetWorkspotSystem()") &&
          projectionWorker.Contains("return Game.GetWorkspotSystem()") &&
          (int)peakProperty.GetValue(budgetMethod.Invoke(null,[projectionMain])!)!
              <=200,
        "Native reads lost or generated chunk exceeds 200 in projected case");
    Console.WriteLine("October 23 legacy CourierJobs/low-local projection: "+
        "exact previous fallback retained; 200-local boundary avoided: PASS");


    // Drift must refuse without modifying staged file.
    File.AppendAllText(main,"-- changed\n");
    var before=staged["Example/init.lua"].ToArray();
    var newManifest=new List<object>();
    var drifts=new List<object>();
    object?[] driftArgs=[document.RootElement,mods,staged,applied,newManifest,drifts,headers];
    var afterDrift=(int)stage.Invoke(null,driftArgs)!;
    Check(afterDrift==0,"Drift accepted unexpectedly");
    Check(before.SequenceEqual(staged["Example/init.lua"]),"Drift mutated staged file");
    Check(!drifts.Any(x=>x.ToString()!.Contains("LIVE_SOURCE_CHANGED_DURING_GENERATION")),
        "Unrelated live-source change was incorrectly used as a digest gate");
    // Source evidence is refreshed from the actual installed tree. An update
    // arriving after the report was generated is not a compatibility failure.
    Save("AddedAfterCapture/init.lua","local late = Game.GetQuestsSystem()\n");
    Save("StagedOnly/init.lua","return 'author code'\n");
    var newStages=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase)
    {
        ["StagedOnly/init.lua"]=Encoding.UTF8.GetBytes(
            "-- prior semantic stage\nlocal introduced=Game.GetQuestsSystem()\n")
    };
    var newApplied=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var newerManifest=new List<object>();
    var newerSkipped=new List<object>();
    object?[] freshArgs=[document.RootElement,mods,newStages,
                         newApplied,newerManifest,newerSkipped,headers];
    var accepted=(int)stage.Invoke(null,freshArgs)!;
    Check(accepted>0 && newStages.ContainsKey("AddedAfterCapture/init.lua"),
        "Updated mod was wrongly gated by stale report file inventory/SHA");
    Check(Encoding.UTF8.GetString(newStages["AddedAfterCapture/init.lua"])
              .Contains("__gcetGetQuestsSystem()"),
        "Updated mod direct getter was not source-adopted");
    Check(Encoding.UTF8.GetString(newStages["StagedOnly/init.lua"])
            .Contains("local introduced=__gcetGetQuestsSystem()") &&
          Encoding.UTF8.GetString(newStages["StagedOnly/init.lua"])
            .Contains("-- prior semantic stage"),
        "Semantically staged new getter was not adopted after source scan");

    // Existing helpers stay intact. A newly added getter call gets adopted
    // without creating a duplicate provider or rewriting its own fallback.
    var partialProvider="""
        -- G-CET shared provider: PLAYER
        local function __gcetGetPlayer()
            return Game.GetPlayer()
        end
        local added = Game.GetPlayer()
        """;
    object?[] providerArgs=[partialProvider,headers,null,null];
    Check((bool)transform.Invoke(null,providerArgs)!,
        "New getter beside previously installed shared provider not adopted");
    var providerResult=(string)providerArgs[2]!;
    Check(providerResult.Contains("local added = __gcetGetPlayer()") &&
          providerResult.Contains("return Game.GetPlayer()") &&
          providerResult.Split("-- G-CET shared provider: PLAYER").Length==2,
        "Existing provider was duplicated or original fallback rewritten");
    object?[] providerAgain=[providerResult,headers,null,null];
    Check(!(bool)transform.Invoke(null,providerAgain)!,
        "Already completed provider callsites must skip on a second pass");

    // Native typed player Vector4 provider follows the same stage-local rule.
    var vectorType=core.GetType("GCETRuntimeProfiler.Core.Services.NativePlayerVectorStage",true)!;
    var vector=vectorType.GetMethod("TryTransform",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    object?[] vectorInit=["local pos = Game.GetPlayer():GetWorldPosition()\n",null,0];
    Check((bool)vector.Invoke(null,vectorInit)! && (int)vectorInit[2]==1,
        "Initial native player Vector4 source transform failed");
    var vectorFirst=(string)vectorInit[1]!;
    object?[] vectorUpdate=[vectorFirst+"\nlocal newPos = Game.GetPlayer():GetWorldPosition()\n",null,0];
    Check((bool)vector.Invoke(null,vectorUpdate)! && (int)vectorUpdate[2]==1,
        "A later source version did not adopt its new player position callsite");
    var vectorResult=(string)vectorUpdate[1]!;
    Check(vectorResult.Contains("local newPos = __gcetNativePlayerWorldPosition()") &&
          vectorResult.Contains("return Game.GetPlayer():GetWorldPosition()") &&
          vectorResult.Split("-- G-CET native player Vector4 on-demand live v1").Length==2,
        "Existing native player helper was duplicated or its live fallback lost");
    object?[] vectorAgain=[vectorResult,null,0];
    Check(!(bool)vector.Invoke(null,vectorAgain)!,
        "Native player stage is not idempotent after incremental source update");


    // Two source-shaped independent diagnostic panels (actual DAV/DriveBus
    // acquisition and display forms), not a mod-name authorization.
    var displayTransform=vectorType.GetMethod("TryFrameDisplay",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var panelA="""
        function D:Position()
            self.visible = ImGui.Checkbox("Position", self.visible)
            if self.visible then
                local x = string.format("%.2f", Game.GetPlayer():GetWorldPosition().x)
                local y = string.format("%.2f", Game.GetPlayer():GetWorldPosition().y)
                local z = string.format("%.2f", Game.GetPlayer():GetWorldPosition().z)
                ImGui.Text("[world]X:" .. x .. ", Y:" .. y .. ", Z:" .. z)
                local strict = Game.GetPlayer():GetWorldPosition()
                useForGameplay(strict)
            end
        end
        """;
    var panelB="""
        function B:Position()
            self.visible = ImGui.Checkbox("Position", self.visible)
            if self.visible then
                local pos = Game.GetPlayer():GetWorldPosition()
                local x = string.format('%.2f', pos.x)
                local y = string.format('%.2f', pos.y)
                local z = string.format('%.2f', pos.z)
                ImGui.Text("X:" .. x .. ", Y:" .. y .. ", Z:" .. z)
            end
        end
        """.Replace("\r\n","\n",StringComparison.Ordinal).Replace("\n","\r\n",StringComparison.Ordinal);
    string LiveDisplay(string source)
    {
        object?[] args=[source,null,0];
        Check((bool)vector.Invoke(null,args)!,"stock native display live stage");
        return (string)args[1]!;
    }
    string Display(string source,int expected)
    {
        object?[] args=[source,null,0];
        Check((bool)displayTransform.Invoke(null,args)! && (int)args[2]==expected,
            "source-proven display upgrade "+expected);
        return (string)args[1]!;
    }
    var aLive=LiveDisplay(panelA);
    var aDisplay=Display(aLive,3);
    var bDisplay=Display(LiveDisplay(panelB),1);
    Check(aDisplay.Contains("local __gcetFrameDisplaySample = __gcetReadFrameDisplayPosition()") &&
        aDisplay.Contains("local strict = __gcetNativePlayerWorldPosition()") &&
        bDisplay.Contains("local pos = (__gcetReadFrameDisplayPosition() or __gcetNativePlayerWorldPosition())"),
        "independent display sample and exact gameplay reader");
    foreach(var panelOutput in new[]{aDisplay,bDisplay})
    {
        object?[] repeat=[panelOutput,null,0];
        Check(!(bool)displayTransform.Invoke(null,repeat)! && (string)repeat[1]! == panelOutput,
            "display repeat must add no changes");
    }
    var headerEnd=aDisplay.IndexOf("-- G-CET native player Vector4 on-demand live v1",StringComparison.Ordinal);
    Check(headerEnd>0&&Display(aDisplay[headerEnd..],3)==aDisplay,
        "missing display adapter partial completion");
    object?[] displayEscapeDrift=[aLive.Replace("useForGameplay(strict)","useForGameplay(strict, x)"),null,0];
    Check(!(bool)displayTransform.Invoke(null,displayEscapeDrift)!,"display local escaped into gameplay");
    object?[] aliasDrift=[LiveDisplay(panelB.Replace("ImGui.Text(\"X:", "consume(pos)\r\n        ImGui.Text(\"X:")),null,0];
    Check(!(bool)displayTransform.Invoke(null,aliasDrift)!,"display vector escaped into gameplay");
    Console.WriteLine("Native independent display source: stock, existing live, CRLF, partial, repeat, gameplay drift PASS");

    // Player ownership evidence is built from callback registration metadata
    // and source analysis; it must not equate PlayerPuppet class context with
    // the receiver of unrelated NPC getter calls.
    var ownership=core.GetType("GCETRuntimeProfiler.Core.Services.PlayerOwnershipEvidenceSource",true)!;
    var classify=ownership.GetMethod("Context",BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    Check((string)classify.Invoke(null,["Observe","PlayerPuppet::OnAction"])! ==
        "PLAYER_PUPPET_CLASS_CONTEXT","PlayerPuppet context tag missing");
    Check((string)classify.Invoke(null,["event","onUpdate"])! ==
        "GLOBAL_EVENT_CONTEXT","Global event must not be tagged as player");
    var analyzeOwnership=ownership.GetMethod("Analyze",BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var playerScript="""
        -- Game.GetPlayer():GetWorldPosition()
        local ignored = "this:GetWorldPosition()"
        local direct = Game.GetPlayer():GetWorldPosition()
        local player = Game.GetPlayer()
        local actor = player
        local pos = actor:GetWorldPosition()
        local npc = findNearestNPC()
        local hostile = npc:GetWorldOrientation()
        local changing = Game.GetPlayer()
        changing = npc
        local dynamic = changing:IsInCombat()
        local observer = this:GetWorldPosition()
        """;
    var siteRows=(Array)analyzeOwnership.Invoke(null,[playerScript,null,null,null,null])!;
    Check(siteRows.Length==5,"Unexpected getter receiver callsite count");
    string Tag(object x)=>(string)x.GetType().GetProperty("ReceiverTag")!.GetValue(x)!;
    var playerTags=siteRows.Cast<object>().Select(Tag).ToArray();
    Check(playerTags.Count(x=>x=="CURRENT_PLAYER_SOURCE_PROVEN")==1,
        "Direct source player getter proof not classified");
    Check(playerTags.Count(x=>x=="PLAYER_ALIAS_SOURCE_EVIDENCE")==1,
        "Straight-line local alias not recognized");
    Check(playerTags.Count(x=>x=="UNKNOWN")==3,
        "NPC, rebound alias or PlayerPuppet 'this' must remain UNKNOWN");
    var shadowedRows=(Array)analyzeOwnership.Invoke(null,[
        "local Game = something\nlocal pos=Game.GetPlayer():GetWorldPosition()",null,null,null,null])!;
    Check(shadowedRows.Length==1&&Tag(shadowedRows.GetValue(0)!)=="UNKNOWN",
        "Shadowed Game facade was falsely proven");
    var boundaryRows=(Array)analyzeOwnership.Invoke(null,[
        "local p = Game.GetPlayer()\nif ready then return end\nlocal x=p:GetWorldPosition()",null,null,null,null])!;
    Check(boundaryRows.Length==1&&Tag(boundaryRows.GetValue(0)!)=="UNKNOWN",
        "Cross-scope local alias was falsely proven");
    Check(siteRows.Cast<object>().All(x=>
        !(bool)x.GetType().GetProperty("RuntimeObserved")!.GetValue(x)! &&
        !(bool)x.GetType().GetProperty("AuthorizesRewrite")!.GetValue(x)!),
        "Source-only ownership tag must never impersonate runtime evidence");
    // Class-registered callback first parameter is a real instance receiver;
    // it may be called 'self', 'actor', etc. Matching the class/target and
    // lexical body is mandatory. The tag does not prove current local player.
    var observedScript="""
        -- Observe("PlayerPuppet", "OnAction", function(fake)
        --    fake:GetWorldPosition()
        -- end)
        Observe("PlayerPuppet", "OnAction", function(actor, action)
            local p = actor
            local a = actor:GetWorldPosition()
            local b = p:GetWorldOrientation()
            if action then
                local c = actor:IsInCombat()
            end
            local npcPos = nearbyNpc:GetWorldPosition()
            local inner = function() return actor:GetWorldPosition() end
        end)
        Observe("NPCPuppet", "OnAction", function(npc, action)
            local d = npc:GetWorldPosition()
        end)
        """;
    var observedRows=(Array)analyzeOwnership.Invoke(null,
        [observedScript,"observe","PlayerPuppet::OnAction",null,null])!;
    var observedTags=observedRows.Cast<object>().Select(Tag).ToArray();
    Check(observedTags.Length==6,"Wrong full-file registered-callsite inventory");
    Check(observedTags.Count(x=>x=="PLAYER_PUPPET_OBSERVER_RECEIVER")==2,
        "PlayerPuppet first argument not bound to registration, including if body");
    Check(observedTags.Count(x=>x=="PLAYER_PUPPET_OBSERVER_ALIAS")==1,
        "Safe straight-line first-parameter alias not recognized");
    Check(observedTags.Count(x=>x=="UNKNOWN")==3,
        "NPC, nested function or different registration falsely bound to player");
    Check(observedRows.Cast<object>().Any(x=>
        (string)x.GetType().GetProperty("ReceiverClass")!.GetValue(x)! == "PlayerPuppet"),
        "Registered callback receiver class provenance missing");
    var overridden="""
        Override("PlayerPuppet", "OnAction", function(entity, action, wrapped)
            return entity:GetWorldPosition()
        end)
        """;
    var overrideRows=(Array)analyzeOwnership.Invoke(null,
        [overridden,"Override","PlayerPuppet::OnAction",null,null])!;
    Check(overrideRows.Length==1&&Tag(overrideRows.GetValue(0)!)==
        "PLAYER_PUPPET_OBSERVER_RECEIVER","Override first receiver not recognized");
    var wrapped="""
        Event.Observe("PlayerPuppet", "OnAction", function(self)
            return self:GetWorldPosition()
        end)
        """;
    var wrappedRows=(Array)analyzeOwnership.Invoke(null,
        [wrapped,"observe","PlayerPuppet::OnAction",null,null])!;
    Check(wrappedRows.Length==1&&Tag(wrappedRows.GetValue(0)!)=="UNKNOWN",
        "Wrapped Observe must not inherit direct CET first-arg contract");
    var rebound="""
        Observe("PlayerPuppet", "OnAction", function(self)
            if condition then self = npc end
            return self:GetWorldPosition()
        end)
        """;
    var reboundRows=(Array)analyzeOwnership.Invoke(null,
        [rebound,"observe","PlayerPuppet::OnAction",null,null])!;
    Check(reboundRows.Length==1&&Tag(reboundRows.GetValue(0)!)=="UNKNOWN",
        "Rebound self incorrectly classified as player");
    var globalEvent="""
        registerForEvent("onUpdate", function(self)
            local pos = self:GetWorldPosition()
        end)
        """;
    var globalRows=(Array)analyzeOwnership.Invoke(null,
        [globalEvent,"event","onUpdate",null,null])!;
    Check(globalRows.Length==1&&Tag(globalRows.GetValue(0)!)=="UNKNOWN",
        "Event callback first arg incorrectly assumed to be player");
    var otherClass="""
        Observe("ScriptedPuppet", "OnAction", function(self)
            return self:GetWorldPosition()
        end)
        """;
    var otherRows=(Array)analyzeOwnership.Invoke(null,
        [otherClass,"observe","ScriptedPuppet::OnAction",null,null])!;
    Check(otherRows.Length==1&&Tag(otherRows.GetValue(0)!)==
        "CLASS_BOUND_OBSERVER_RECEIVER","Other class must not be PlayerPuppet");
    // Full-file metadata windows restrict a callback to its measured span:
    // an unrelated PlayerPuppet registration cannot leak across callbacks.
    var scopedRows=(Array)analyzeOwnership.Invoke(null,
        [observedScript,"observe","PlayerPuppet::OnAction",10,14])!;
    Check(scopedRows.Cast<object>().All(x=>Tag(x)!="CLASS_BOUND_OBSERVER_RECEIVER"),
        "Source span leaked a different registration");
    Check(observedRows.Cast<object>().All(x=>
        !(bool)x.GetType().GetProperty("RuntimeObserved")!.GetValue(x)! &&
        !(bool)x.GetType().GetProperty("AuthorizesRewrite")!.GetValue(x)!),
        "Registered self evidence falsely enabled an optimization");

    Console.WriteLine("GCET PlayerOwnership source-only receiver evidence PASS");

    // All installed mod sources participate, including dormant callbacks
    // absent from profiler registration traces. Only direct Game.GetPlayer
    // position calls qualify for guarded strict-live native substitution.
    Save("0-Engine/NativeProbe.lua",
        "local current=Game.GetPlayer():GetWorldPosition()\n");
    Save("DormantPlayerObserver/init.lua", """
        Observe("PlayerPuppet", "OnAction", function(self, action)
            local pos = self:GetWorldPosition()
            local npc = findNpc()
            local npcPos = npc:GetWorldPosition()
        end)
        """);
    var catalogType=core.GetType(
        "GCETRuntimeProfiler.Core.Services.NativePlayerAdoptionCatalog",true)!;
    var scan=catalogType.GetMethod("Scan",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var catalog=scan.Invoke(null,[mods])!;
    var files=(Array)catalog.GetType().GetProperty("Files")!.GetValue(catalog)!;
    Check(files.Cast<object>().Any(x=>
        (string)x.GetType().GetProperty("RelativeFile")!.GetValue(x)! ==
            "0-Engine/NativeProbe.lua"),
        "Whole-stack inventory silently omitted the managed runtime");
    var dormant=files.Cast<object>().Single(x=>(string)x.GetType()
        .GetProperty("RelativeFile")!.GetValue(x)! == "DormantPlayerObserver/init.lua");
    var dormantSites=(Array)dormant.GetType().GetProperty("Sites")!
        .GetValue(dormant)!;
    Check(dormantSites.Length==2,"Dormant observer inventory omitted getter");
    string InventoryTag(object x)=>(string)x.GetType().GetProperty("IdentityTag")!
        .GetValue(x)!;
    Check(dormantSites.Cast<object>().Count(x=>
        InventoryTag(x)=="PLAYER_PUPPET_OBSERVER_RECEIVER")==1,
        "Dormant PlayerPuppet self not recognized");
    Check(dormantSites.Cast<object>().Count(x=>
        InventoryTag(x)=="UNKNOWN")==1,
        "NPC getter was incorrectly promoted to player");
    Check((int)catalog.GetType().GetProperty("NativeRewriteAuthorizedSites")!
        .GetValue(catalog)! >= 1,
        "Direct Game.GetPlayer native live candidate was not authorized");
    var saveCatalog=catalogType.GetMethod("Write",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var savedCatalog=Path.Combine(root,"native-player-discovery.json");
    saveCatalog.Invoke(null,[mods,savedCatalog]);
    using(var saved=JsonDocument.Parse(File.ReadAllText(savedCatalog)))
    {
        Check(saved.RootElement.GetProperty("Files").GetArrayLength()>0,
            "Installer-native inventory was not emitted");
        Check(saved.RootElement.GetProperty("Contract").GetString()==
            "GCET_NATIVE_PLAYER_ADOPTION_DISCOVERY_V1",
            "Native inventory contract mismatch");
    }
    Console.WriteLine("GCET NativePlayerAdoption full-source catalog PASS");

    // Native adoption must be mechanical, fail-open, CRLF/idempotent,
    // and never substitute other NPC receivers or comments/strings.
    var vectorStage=core.GetType(
        "GCETRuntimeProfiler.Core.Services.NativePlayerVectorStage",true)!;
    var tryVector=vectorStage.GetMethod("TryTransform",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var vecSource="""
        -- Game.GetPlayer():GetWorldPosition() is only a comment
        local str="Game.GetPlayer():GetWorldPosition()"
        local a=Game.GetPlayer():GetWorldPosition()
        local npc=findNpc()
        local b=npc:GetWorldPosition()
        """.Replace("\n","\r\n");
    object?[] vecArgs=[vecSource,null,0];
    Check((bool)tryVector.Invoke(null,vecArgs)! &&
        (int)vecArgs[2]! == 1,"Direct GetPlayer source should be rewritten once");
    var transformed=(string)vecArgs[1]!;
    Check(transformed.Contains("GCETPlayerVector4Live") &&
        transformed.Contains("GCETPlayerVector4Valid") &&
        transformed.Contains("return Game.GetPlayer():GetWorldPosition()"),
        "Typed native live provider or original fallback missing");
    Check(transformed.Contains("npc:GetWorldPosition()") &&
        transformed.Contains("-- Game.GetPlayer():GetWorldPosition()") &&
        transformed.Contains("\"Game.GetPlayer():GetWorldPosition()\""),
        "NPC, quoted or commented getter modified");
    Check(transformed.Contains("\r\n"),"Native vector helper lost CRLF");
    object?[] vecAgain=[transformed,null,0];
    Check(!(bool)tryVector.Invoke(null,vecAgain)!,"Native vector transform not idempotent");
    object?[] shadowVec=[
        "local Game={}\nreturn Game.GetPlayer():GetWorldPosition()",null,0];
    Check(!(bool)tryVector.Invoke(null,shadowVec)!,"Shadowed Game should be rejected");
    // Cross-component contract runs against the real Core assembly rather
    // than pulling the complete generator into the portable demand fixture.
    foreach(var shadow in new[]{
        "local other, Game = pair()\n",
        "for other, Game in pairs(table) do consume(Game) end\n",
        "register(function(Game) consume(Game) end)\n",
        "function foreign:read(Game) consume(Game) end\n",
        "Game, other = pair()\n",
        "Game.GetPlayer = foreign\n",
        "local function Game() return foreign() end\n",
        "function Game() return foreign() end\n",
        "function Game.GetPlayer() return foreign() end\n",
        "Game[\"GetPlayer\"] = foreign\n"
    }){
        var source=shadow+"return Game.GetPlayer():GetWorldPosition()\n";
        Check(((Array)find.Invoke(null,[source])!).Length==0,
            "shared provider facade proof: "+shadow);
        object?[] vectorShadow=[source,null,0];
        Check(!(bool)tryVector.Invoke(null,vectorShadow)!,"native vector facade proof: "+shadow);
    }
    // Source discovery includes RTTI-grounded future candidates, but they
    // are NOT automatically rewritten just because a return type is known.
    var rttiType=catalogType.GetMethod("RttiReturnType",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    string TypeOf(string method)=>(string)rttiType.Invoke(null,[method])!;
    Check(TypeOf("GetWorldOrientation")=="Quaternion" &&
          TypeOf("GetVelocity")=="Vector4" &&
          TypeOf("GetMountedVehicle")=="handle:vehicleBaseObject" &&
          TypeOf("IsInCombat")=="Bool",
          "RTTI signature catalog mismatch");
    var future=(Array)analyzeOwnership.Invoke(null,
        ["local a=Game.GetPlayer():GetVelocity()\n"+
         "local b=Game.GetPlayer():GetWorldOrientation()\n"+
         "local c=Game.GetPlayer():GetMountedVehicle()",null,null,null,null])!;
    Check(future.Length==3&&future.Cast<object>().All(x=>
        Tag(x)=="CURRENT_PLAYER_SOURCE_PROVEN"),
        "RTTI getter source inventory lost direct player proof");

    // Exercise the full generator staging handoff, not just local rewrites.
    // No capture activity is needed; the installer source scan is authoritative.
    var vecInstalled=Save("NativeVectorFixture/init.lua", """
        local pos=Game.GetPlayer():GetWorldPosition()
        local npc=findNpc()
        local npcPos=npc:GetWorldPosition()
        """);
    var vecBefore=File.ReadAllText(vecInstalled);
    var stageVector=vectorStage.GetMethod("TryStage",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public)!;
    var vecStaged=new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase);
    var vecApplied=new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    var vecManifest=new List<object>();
    var vecSkipped=new List<object>();
    var stagedCount=(int)stageVector.Invoke(null,
        [mods,vecStaged,vecApplied,vecManifest,vecSkipped])!;
    Check(stagedCount>=1&&vecStaged.ContainsKey("NativeVectorFixture/init.lua"),
        "Native live candidate was not auto-staged from the source catalog");
    var vecText=Encoding.UTF8.GetString(vecStaged["NativeVectorFixture/init.lua"]);
    Check(vecText.Contains("__gcetNativePlayerWorldPosition()") &&
          vecText.Contains("npc:GetWorldPosition()") &&
          vecText.Contains("GCETPlayerVector4Live"),
          "Auto-staged player native pass lost required guards");
    Check(File.ReadAllText(vecInstalled)==vecBefore,
        "Native auto-adoption modified installed author source");
    Check(!vecStaged.ContainsKey("0-Engine/NativeProbe.lua"),
        "Native author-mod auto-adopter must not rewrite managed 0-Engine");
    var afterCount=(int)stageVector.Invoke(null,
        [mods,vecStaged,vecApplied,vecManifest,vecSkipped])!;
    Check(afterCount==0,"Native stage not idempotent");
    Check(vecManifest.Any(m=>m.ToString()!.Contains("NATIVE_PLAYER_VECTOR_LIVE")),
        "Native live stage manifest missing");

    Console.WriteLine("GCET NativePlayerVector guarded live source PASS");

    // A reviewed semantic may emit an owned Lua coordinator in the same
    // overlay. It is a distinct Lua chunk with its own 200-local budget.
    // Never rewrite an unrelated existing module or allow path traversal.
    var coordinatorOwner="CoordinatorFixture";
    var coordinatorRoot=Path.Combine(mods,coordinatorOwner);
    Directory.CreateDirectory(coordinatorRoot);
    File.WriteAllText(Path.Combine(coordinatorRoot,"init.lua"),
        "local "+string.Join(",",Enumerable.Range(1,199).Select(i=>"v"+i))+"\n"+
        "(function() local ok,mod=pcall(require,'GCET_Semantic/Controller') end)()\n");
    var semanticContext=core.GetType(
        "GCETRuntimeProfiler.Core.Services.SemanticPatchContext",true)!;
    var createCoordinator=semanticContext.GetMethod("WriteCoordinator",
        BindingFlags.Instance|BindingFlags.NonPublic|BindingFlags.Public)!;
    var context=Activator.CreateInstance(semanticContext,
        BindingFlags.Instance|BindingFlags.NonPublic|BindingFlags.Public,
        null,new object[]{mods,coordinatorOwner,"reviewed-controller",
            new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase)},null)!;
    var body="-- G-CET semantic coordinator:reviewed-controller\n"+
        "local "+string.Join(",",Enumerable.Range(1,160).Select(i=>"n"+i))+"\n"+
        "return function(author) return author.update end\n";
    createCoordinator.Invoke(context,["Controller.lua",body]);
    // Identical re-injection in the same pass is a no-op. The existing
    // conflicting-write assertion below must still refuse different bytes.
    createCoordinator.Invoke(context,["Controller.lua",body]);
    var changes=(System.Collections.IEnumerable)semanticContext.GetProperty(
        "Changes",BindingFlags.Instance|BindingFlags.NonPublic|BindingFlags.Public)!
        .GetValue(context)!;
    var changeRows=changes.Cast<object>().ToArray();
    Check(changeRows.Length==1,"Reviewed coordinator must stage exactly one new owned file");
    var change=changeRows[0];
    var rel=(string)change.GetType().GetProperty("RelativeFile")!.GetValue(change)!;
    Check(rel=="CoordinatorFixture/GCET_Semantic/Controller.lua",
        "Coordinator path escaped its owning mod");
    Check(!File.Exists(Path.Combine(coordinatorRoot,"GCET_Semantic","Controller.lua")),
        "Semantic coordinator generation modified installed mods");
    var luaBudget=core.GetType(
        "GCETRuntimeProfiler.Core.Services.LuaLocalBudgetAnalyzer",true)!;
    var analyzeBudget=luaBudget.GetMethod("Analyze",
        BindingFlags.Static|BindingFlags.NonPublic|BindingFlags.Public,
        [typeof(string)])!;
    var sourceBudget=analyzeBudget.Invoke(null,
        [File.ReadAllText(Path.Combine(coordinatorRoot,"init.lua"))])!;
    var coordinatorBudget=analyzeBudget.Invoke(null,[body])!;
    int Active(object value)=>(int)value.GetType().GetProperty("MaxActiveLocals")!.GetValue(value)!;
    Check(Active(sourceBudget)<=200 && Active(coordinatorBudget)<=200,
        "Semantic sidecar must keep its Lua locals in an independent chunk");
    try {
        createCoordinator.Invoke(context,["../hijack.lua",body]);
        throw new InvalidOperationException("Path traversal was accepted");
    } catch(TargetInvocationException e) when(e.InnerException is InvalidOperationException) {}
    try {
        createCoordinator.Invoke(context,["Controller.lua",
            "-- G-CET semantic coordinator:reviewed-controller\nreturn nil\n"]);
        throw new InvalidOperationException("Conflicting coordinator update was accepted");
    } catch(TargetInvocationException e) when(e.InnerException is InvalidOperationException) {}
    Console.WriteLine("GCET semantic coordinator packaging/source/local-budget PASS");


    // Previously generated source may still contain every native bridge
    // while a worker file is missing, or may contain a marker with damaged
    // runtime semantics. ANALYZE and GENERATE must use the same authoritative
    // injector for independent source/worker proof and incremental recovery.
    var nativeLocationType=core.GetType(
        "GCETRuntimeProfiler.Core.Services.NativeLocationAdditionalOwnersSource",true)!;
    var nativeInjectors=core.GetType(
        "GCETRuntimeProfiler.Core.Services.SemanticInjectors",true)!;
    const BindingFlags internalStatic=BindingFlags.Static|
        BindingFlags.NonPublic|BindingFlags.Public;
    object NewNativeContext(string owner,string rule) =>
        Activator.CreateInstance(semanticContext,
            BindingFlags.Instance|BindingFlags.NonPublic|BindingFlags.Public,
            null,new object[]{mods,owner,rule,
                new Dictionary<string,byte[]>(StringComparer.OrdinalIgnoreCase)},
            null)!;
    object[] NativeChanges(object context)=>
        ((System.Collections.IEnumerable)semanticContext.GetProperty(
            "Changes",BindingFlags.Instance|BindingFlags.NonPublic|
                      BindingFlags.Public)!.GetValue(context)!).Cast<object>().ToArray();
    bool NativeApplied(object result)=>(bool)result.GetType().GetProperty(
        "Applied")!.GetValue(result)!;
    string NativeChangePath(object change)=>(string)change.GetType()
        .GetProperty("RelativeFile")!.GetValue(change)!;
    byte[] NativeChangeBytes(object change)=>(byte[])change.GetType()
        .GetProperty("Bytes")!.GetValue(change)!;

    var cardSource = """
        -- G-CET native location:card-collection-v1
        local __gcetCardNativeFar=false
        local spatialHandle
        local Mod={}
        local engine={}
        local function buildSpatialEntries() return {} end
        local function collectCard(entry) return entry end
        local function registerSpatialSet()
          if __gcetCardNativeFar or spatialHandle then return end
          spatialHandle = Mod.RegisterSpatialSet("card_collection", {}, {})
        end
        local function unregisterSpatialSet()
          if spatialHandle then spatialHandle:unregister() end
        end
        -- G-CET semantic:card-collection-native-worker-v1
        local function __gcetAttachCardNative()
          return require("GCET_Semantic/card_collection_native_worker").attach(
            engine, (#buildSpatialEntries() > 0) and 100 or 0,
            function(far)
              __gcetCardNativeFar = far == true
              if __gcetCardNativeFar then
                unregisterSpatialSet()
              elseif engine.IsPlaying() then
                registerSpatialSet()
              end
            end)
        end
        registerForEvent("onInit", function()
          __gcetAttachCardNative()
        end)
        """;
    var cardsBridge=nativeLocationType.GetMethod(
        "CardsBridgeComplete",internalStatic)!;
    Check((bool)cardsBridge.Invoke(null,[cardSource])! &&
          !(bool)cardsBridge.Invoke(null,[cardSource.Replace(
              "if __gcetCardNativeFar or spatialHandle then return end",
              "if spatialHandle then return end",StringComparison.Ordinal)])!,
        "Card marker incorrectly completed a broken FAR guard");
    Save("Card Collection/init.lua",cardSource);
    var cards=nativeLocationType.GetMethod("ApplyCards",internalStatic)!;
    var cardContext=NewNativeContext("Card Collection",
        "native-location-card-collection");
    Check(NativeApplied(cards.Invoke(null,[cardContext])!) &&
          NativeChanges(cardContext).Length==1 &&
          NativeChangePath(NativeChanges(cardContext)[0]) ==
             "Card Collection/GCET_Semantic/card_collection_native_worker.lua",
        "Card partial installation did not regenerate ONLY missing worker");
    var cardWorker=NativeChangeBytes(NativeChanges(cardContext)[0]);
    Save("Card Collection/GCET_Semantic/card_collection_native_worker.lua",
        Encoding.UTF8.GetString(cardWorker));
    cardContext=NewNativeContext("Card Collection","native-location-card-collection");
    Check(!NativeApplied(cards.Invoke(null,[cardContext])!) &&
          NativeChanges(cardContext).Length==0,
        "Complete Card native bridge and worker were treated as new work");
    Save("Card Collection/GCET_Semantic/card_collection_native_worker.lua",
        Encoding.UTF8.GetString(cardWorker).Replace(
            "host:attachCompiled(10035, count,",
            "host:attachCompiled(10034, count,",StringComparison.Ordinal));
    bool cardDriftRefused=false;
    try {cards.Invoke(null,[NewNativeContext("Card Collection",
        "native-location-card-collection")]);}
    catch(TargetInvocationException ex) when(ex.InnerException is InvalidOperationException)
    {cardDriftRefused=true;}
    Check(cardDriftRefused,"Card worker drift was called ALREADY_IMPLEMENTED");
    Save("Card Collection/GCET_Semantic/card_collection_native_worker.lua",
        Encoding.UTF8.GetString(cardWorker));

    Save("yaibaPenthouse/init.lua","-- installed source entrypoint\n");
    var bathSource = """
        local bathtub={}
        local CONFIG={iconRange=2}
        local ui={}
        local function togglePin(near) end
        bathtub.waterApplied=false
        -- G-CET native location:yaiba-bathtub-v1
        local __gcetBathNativeFar=nil
        function bathtub.init()
            ui.init()
            local ok,engine=pcall(GetMod,"0-Engine")
            local lookup=ok and engine and engine.GCET and engine.GCET.NativeLocationHost
            if lookup and type(lookup.attachCompiled)=="function" then
                -- G-CET semantic:yaiba-native-worker-v1
                require("GCET_Semantic/yaiba_native_worker").attach(lookup,
                    function(near) __gcetBathNativeFar=not near end,
                    function() __gcetBathNativeFar=nil;return true end)
            end
        end
        function bathtub.update(player, pPos)
            -- G-CET semantic:yaiba-penthouse-distant-bathtub
            if player and pPos and not bathtub.hubVisible and not ui.hubShown and not bathtub.pinID and not bathtub.waterApplied then
                if __gcetBathNativeFar == true then return end
                if __gcetBathNativeFar == nil then
                local __gcetBathPos = CONFIG.position
                local __gcetDx = pPos.x - __gcetBathPos.x
                local __gcetDy = pPos.y - __gcetBathPos.y
                local __gcetDz = pPos.z + 1.0 - __gcetBathPos.z
                if __gcetDx * __gcetDx + __gcetDy * __gcetDy + __gcetDz * __gcetDz > (CONFIG.iconRange + 1.0)^2 then return end
                end -- original distance check used only until first native snapshot / UNKNOWN
            end
            ui.update()
        end
        """;
    var bathtubProof=nativeLocationType.GetMethod(
        "BathtubBridgeComplete",internalStatic)!;
    Check((bool)bathtubProof.Invoke(null,[bathSource])! &&
          !(bool)bathtubProof.Invoke(null,[bathSource.Replace(
              "if __gcetBathNativeFar == nil then",
              "if false then",StringComparison.Ordinal)])!,
        "Bathtub marker incorrectly completed missing UNKNOWN fallback");
    Save("yaibaPenthouse/bathtub.lua",bathSource);
    var bathtub=nativeLocationType.GetMethod("ApplyBathtub",internalStatic)!;
    var bathContext=NewNativeContext("yaibaPenthouse",
        "native-location-yaiba-bathtub");
    Check(NativeApplied(bathtub.Invoke(null,[bathContext])!) &&
          NativeChanges(bathContext).Length==1 &&
          NativeChangePath(NativeChanges(bathContext)[0]) ==
              "yaibaPenthouse/GCET_Semantic/yaiba_native_worker.lua",
        "Bath partial installation did not regenerate ONLY missing worker");
    var bathWorker=NativeChangeBytes(NativeChanges(bathContext)[0]);
    Save("yaibaPenthouse/GCET_Semantic/yaiba_native_worker.lua",
        Encoding.UTF8.GetString(bathWorker));
    bathContext=NewNativeContext("yaibaPenthouse","native-location-yaiba-bathtub");
    Check(!NativeApplied(bathtub.Invoke(null,[bathContext])!) &&
          NativeChanges(bathContext).Length==0,
        "Complete Bath native bridge and worker were not recognized");
    Save("yaibaPenthouse/GCET_Semantic/yaiba_native_worker.lua",
        Encoding.UTF8.GetString(bathWorker).Replace(
            "host:attachCompiled(10037, 1,",
            "host:attachCompiled(10036, 1,",StringComparison.Ordinal));
    bool bathDriftRefused=false;
    try {bathtub.Invoke(null,[NewNativeContext("yaibaPenthouse",
        "native-location-yaiba-bathtub")]);}
    catch(TargetInvocationException ex) when(ex.InnerException is InvalidOperationException)
    {bathDriftRefused=true;}
    Check(bathDriftRefused,"Bath worker drift was called ALREADY_IMPLEMENTED");

    Console.WriteLine("Native card/bathtub same-source completion, isolated worker restore and drift refusal PASS");

    Console.WriteLine("GCET NativeReadReuse source-first contracts PASS");
}
finally { Directory.Delete(root,true); }
