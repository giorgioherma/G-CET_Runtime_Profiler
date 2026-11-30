using System.Text.RegularExpressions;

namespace GCETRuntimeProfiler.Core.Services;

// Structural observer recognition and a narrow reusable private-guard mirror.
// Source proof remains separate from exact native Context admission.
internal static class GenericObserverGuardSource
{
    private static readonly Regex Lex = new(
        """(?<comment>--\[(?<ce>=*)\[.*?\]\k<ce>\]|--[^\r\n]*)|(?<long>\[(?<le>=*)\[.*?\]\k<le>\])|(?<quoted>"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*')|(?<id>[A-Za-z_][A-Za-z0-9_]*)|\S""",
        RegexOptions.Singleline|RegexOptions.CultureInvariant);
    private static readonly HashSet<string> Keywords=new(StringComparer.Ordinal)
    {"and","break","do","else","elseif","end","false","for","function","goto","if","in","local","nil","not","or","repeat","return","then","true","until","while"};
    private static readonly HashSet<string> Continuation=new(StringComparer.Ordinal)
    {",",".",":","[","(", "{","+","-","*","/","%","^","<",">","=","~","and","or"};
    private static bool At(Match[] t,int i,params string[] values) =>
        i>=0&&i+values.Length<=t.Length&&t.Skip(i).Take(values.Length).Select(x=>x.Value).SequenceEqual(values);
    private static bool Name(Match t)=>t.Groups["id"].Success&&!Keywords.Contains(t.Value);
    private static bool Literal(Match t)=>t.Value is "true" or "false" or "nil";
    private static bool DirectString(Match t)=>t.Groups["quoted"].Success&&!t.Value.Contains('\\')&&t.Length>2;
    private static bool Observer(string v)=>v is "Observe" or "ObserveBefore" or "ObserveAfter" or "Override";
    internal sealed record Write(int Start,int End,string Value);
    internal sealed record Site(int Offset,string Kind,string Class,string Method,string? State,
        bool ActiveWhenTruthy,string Reason,int DeclarationEnd,IReadOnlyList<Write> Writes)
    {
        internal bool SourceProven=>Reason=="SIMPLE_LOCAL_PROVEN";
    }
    // The restricted lexical subset deliberately refuses shadowing and
    // unsupported statement shapes instead of guessing symbol ownership.
    // Depth is only used to prove a single declaration in the main chunk;
    // any unbalanced block/delimiter refuses all suppression in this file.
    private static bool Depths(Match[] t,out int[] depth)
    {
        depth=new int[t.Length];var blocks=new Stack<string>();
        int round=0,square=0,curly=0;
        for(int i=0;i<t.Length;++i)
        {
            var v=t[i].Value;
            depth[i]=blocks.Count+round+square+curly;
            switch(v)
            {
                case "function":case "if":case "repeat":blocks.Push(v);break;
                case "for":case "while":blocks.Push("loop-await-do");break;
                case "do":
                    if(blocks.TryPeek(out var b)&&b=="loop-await-do"){blocks.Pop();blocks.Push("loop");}
                    else blocks.Push("do");
                    break;
                case "end":
                    if(!blocks.TryPop(out var e)||e is "repeat" or "loop-await-do")return false;
                    break;
                case "until":
                    if(!blocks.TryPop(out var r)||r!="repeat")return false;break;
                case "(":round++;break;case ")":round--;break;
                case "[":square++;break;case "]":square--;break;
                case "{":curly++;break;case "}":curly--;break;
            }
            if(round<0||square<0||curly<0)return false;
        }
        return blocks.Count==0&&round==0&&square==0&&curly==0;
    }
    private static bool StartsLine(string s,Match token)
    {
        int start=s.LastIndexOf('\n',Math.Max(0,token.Index-1))+1;
        return string.IsNullOrWhiteSpace(s[start..token.Index].TrimStart('\uFEFF'));
    }
    // CET entrypoints own the event registrar; required modules can have
    // an environment where it is nil. A literal author-owned chunk-level
    // registration is the minimum proof for adding a shutdown handler.
    // A reference in a nested function, string or comment is not proof.
    private static bool HasChunkLifecycle(string source,Match[] t,int[] depth)
    {
        for(int i=0;i+4<t.Length;i++)
        {
            if(depth[i]!=0||!At(t,i,"registerForEvent","(")||!DirectString(t[i+2])||
                !At(t,i+3,",")||!StartsLine(source,t[i])||
                i>0&&(Continuation.Contains(t[i-1].Value)||
                    t[i-1].Value is "local" or "function" or "return" or "not" or "#"))continue;
            if(t[i+2].Value[1..^1] is "onInit" or "onShutdown" or "onUpdate" or "onDraw" or
                "onOverlayOpen" or "onOverlayClose")return true;
        }
        return false;
    }
    private static bool EndsStatement(string source,Match[] t,int last)
    {
        if(last+1==t.Length)return true;
        var next=t[last+1];
        if(next.Value==";")return true;
        if(Continuation.Contains(next.Value)||next.Groups["quoted"].Success||next.Groups["long"].Success)return false;
        // Newline is not a Lua expression terminator by itself. The next
        // token must also be incapable of continuing this literal RHS.
        return source.AsSpan(t[last].Index+t[last].Length,next.Index-t[last].Index-t[last].Length).Contains('\n');
    }
    private static bool SimpleWrite(string s,Match[] t,int i)
    {
        if(i+2>=t.Length||!At(t,i+1,"=")||!Literal(t[i+2])||
            !StartsLine(s,t[i])||!EndsStatement(s,t,i+2))return false;
        if(i==0)return false;
        // A semicolon may be a table-field separator, not a statement
        // boundary. Until the full enclosing expression is proven, refuse.
        return t[i-1].Value is not ("local" or "for" or "function" or "," or "." or ":" or "{" or "[" or ";");
    }
    private static bool SimpleRead(Match[] t,int i)
    {
        if(i<1||i+1>=t.Length)return false;
        var before=i-1;
        if(t[before].Value=="not")before--;
        if(before<0)return false;
        return (t[before].Value is "if" or "elseif")&&t[i+1].Value=="then" ||
               t[before].Value=="while"&&t[i+1].Value=="do";
    }
    internal static IReadOnlyList<Site> Analyze(string source)
    {
        var t=Lex.Matches(source).Cast<Match>().Where(m=>!m.Groups["comment"].Success).ToArray();
        bool balanced=Depths(t,out var depth);
        var result=new List<Site>();
        // Official CET sandbox does not expose debug/upvalue or FFI APIs.
        // If the source explicitly uses reflective/dynamic facilities,
        // refuse this subset; do not assume their implementation is benign.
        bool reflection=t.Any(x=>x.Groups["id"].Success&&
            x.Value is "debug" or "getupvalue" or "setupvalue" or "upvaluejoin" or "getfenv" or "setfenv" or "_G" or "_ENV" or "ffi" or "load" or "loadstring" or "loadfile" or "dofile");
        // Never mistake an observer alias/rebinding for the CET global API.
        // Any non-direct use of these names makes this file ambiguous.
        bool apiAlias=Enumerable.Range(0,t.Length).Any(i=>Observer(t[i].Value)&&
            (!At(t,i+1,"(")||(i>0&&t[i-1].Value is "." or ":" or "function" or "local")));
        for(int i=0;i+5<t.Length;++i)
        {
            if(!Observer(t[i].Value)||!At(t,i+1,"(")||!DirectString(t[i+2])||
                !At(t,i+3,",")||!DirectString(t[i+4])||!At(t,i+5,","))continue;
            string kind=t[i].Value,klass=t[i+2].Value[1..^1],method=t[i+4].Value[1..^1];
            string? state=null;bool truthy=false;
            Site Refuse(string why)=>new(t[i].Index,kind,klass,method,state,truthy,why,-1,Array.Empty<Write>());
            if(kind=="Override"){result.Add(Refuse("OVERRIDE_RETAINED"));continue;}
            if(!At(t,i+6,"function","(")){result.Add(Refuse("NON_INLINE_CALLBACK"));continue;}
            int p=i+8;bool paramsOk=true;
            while(p<t.Length&&t[p].Value!=")")
            {
                // Parameters and varargs are not state ownership evidence.
                if(!Name(t[p])&&t[p].Value is not ("," or ".")){paramsOk=false;break;}p++;
            }
            if(!paramsOk||p>=t.Length){result.Add(Refuse("UNPROVEN_PARAMETERS"));continue;}
            int guard=p+1;if(At(t,guard,";"))guard++;
            if(!At(t,guard,"if")){result.Add(Refuse("NO_LEADING_GUARD"));continue;}
            int name=guard+1;truthy=At(t,name,"not");if(truthy)name++;
            if(name>=t.Length||!Name(t[name])||!At(t,name+1,"then","return","end")&&
                !At(t,name+1,"then","return",";","end"))
            {result.Add(Refuse("COMPLEX_OR_NONEMPTY_RETURN"));continue;}
            state=t[name].Value;
            if(!balanced){result.Add(Refuse("UNBALANCED_SOURCE"));continue;}
            if(reflection){result.Add(Refuse("REFLECTION_OR_DYNAMIC_ENVIRONMENT"));continue;}
            if(apiAlias){result.Add(Refuse("OBSERVER_API_ALIAS_OR_REBIND"));continue;}
            if(t.Skip(i+8).Take(p-(i+8)).Any(x=>x.Value==state))
            {result.Add(Refuse("CALLBACK_PARAMETER_SHADOW"));continue;}
            var uses=Enumerable.Range(0,t.Length).Where(j=>t[j].Value==state&&t[j].Groups["id"].Success).ToArray();
            var declarations=uses.Where(j=>j>0&&depth[j-1]==0&&At(t,j-1,"local",state,"=")&&
                j+2<t.Length&&Literal(t[j+2])&&StartsLine(source,t[j-1])&&EndsStatement(source,t,j+2)).ToArray();
            if(declarations.Length!=1||declarations[0]>=i)
            {result.Add(Refuse("NO_UNIQUE_CHUNK_LITERAL_LOCAL"));continue;}
            int d=declarations[0];var writes=new List<Write>();bool safe=true;
            foreach(int j in uses)
            {
                if(j==d)continue;
                if(j<d){safe=false;break;}
                if(SimpleRead(t,j))continue;
                if(SimpleWrite(source,t,j))
                {
                    // Only proven standalone literal assignment. For a
                    // future emitter, transition at the exact RHS endpoint,
                    // not by replacing the author assignment or its order.
                    writes.Add(new(t[j].Index,t[j+2].Index+t[j+2].Length,t[j+2].Value));
                    continue;
                }
                safe=false;break;
            }
            if(!safe){result.Add(Refuse("UNPROVEN_USE_SHADOW_OR_WRITE"));continue;}
            result.Add(new(t[i].Index,kind,klass,method,state,truthy,
                kind=="ObserveAfter"?"AFTER_SOURCE_PROVEN_NATIVE_PENDING":"SIMPLE_LOCAL_PROVEN",
                t[d+2].Index+t[d+2].Length,writes));
        }
        return result;
    }
    // Generic source-owned compound predicate: private boolean/nil flags
    // and the length of a nonescaping private table compared with a captured
    // length. The existing guard is the ONLY sleep authority. Invalidate
    // before each complete mutation, including error/reentrant paths; never
    // recompute a mod's predicate in native or move its callback.
    private const string DirectGuardHelper = """
-- G-CET native private guard bridge v1
local __gcetDirectGuard = {}
do
    local lane, attempted, requested, registered, retired, holds = nil, false, false, false, false, 0
    function __gcetDirectGuard.Cancel()
        retired = true
        if lane then lane.Cancel(); lane = nil end
        __gcetDirectGuard.entry = nil
    end
    function __gcetDirectGuard.BeforeRegister()
        -- A second registration is not the same Context. Leave both stock.
        if registered then __gcetDirectGuard.Cancel() end
        registered = true
    end
    function __gcetDirectGuard.Begin()
        holds = holds + 1
        if requested then
            requested = false
            if lane then lane.SetActive(true) end
        end
    end
    function __gcetDirectGuard.End()
        holds = holds - 1
    end
    function __gcetDirectGuard.Sleep(klass, method, phase)
        if retired or holds ~= 0 or requested then return end
        requested = true
        if not attempted then
            attempted = true
            local ok, engine = pcall(GetMod, "0-Engine")
            local schedule = ok and type(engine) == "table" and engine.Schedule
            if type(schedule) == "table" and type(schedule.OwnNativeObserver) == "function" then
                local accepted, value = pcall(schedule.OwnNativeObserver, klass, method, function(fn)
                    __gcetDirectGuard.entry = fn
                end, phase)
                if accepted then lane = value end
            end
        end
        if lane then lane.SetActive(false) end
    end
end
registerForEvent("onShutdown", __gcetDirectGuard.Cancel)
-- G-CET native private guard bridge end
""";
    private const string DirectBegin="__gcetDirectGuard.Begin(); ";
    private const string DirectEnd="; __gcetDirectGuard.End()";
    private const string DirectRegister="__gcetDirectGuard.BeforeRegister(); ";
    private const string DirectEntry="if __gcetDirectGuard.entry then __gcetDirectGuard.entry() end; ";
    private const string DirectMarker="-- G-CET native private guard bridge";
    private static bool TryStripPrivateGuard(string source,out string candidate,out List<string> oldSleep,out string reason)
    {
        candidate=source;oldSleep=new();
        reason="PRIVATE_GUARD_SOURCE_UNPROVEN";
        // Recognize exact owned fragments independently, then prove the
        // original current program. Unknown helper drift is never replaced.
        var nl=source.Contains("\r\n",StringComparison.Ordinal)?"\r\n":"\n";
        string NL(string x)=>x.Replace("\r\n","\n",StringComparison.Ordinal).Replace("\n",nl,StringComparison.Ordinal);
        var helper=NL(DirectGuardHelper+"\n");
        var owned=Regex.Matches(candidate,Regex.Escape(helper));
        if(owned.Count>1)return false;
        if(owned.Count==1)candidate=candidate.Remove(owned[0].Index,owned[0].Length);
        // The exact bridge may be partially present. Strip only actual code
        // tokens, not similarly named comments, strings or user examples.
        var prior=Lex.Matches(candidate).Cast<Match>().Where(m=>!m.Groups["comment"].Success).ToArray();
        var removals=new List<(int Start,int Length)>();
        for(int i=0;i<prior.Length;++i)
        {
            var x=prior[i];
            if(x.Value!="__gcetDirectGuard")continue;
            if(i>0&&At(prior,i-1,";","__gcetDirectGuard",".","End","(",")"))
            {
                var start=prior[i-1].Index;
                if(candidate.AsSpan(start).StartsWith(DirectEnd,StringComparison.Ordinal))
                    removals.Add((start,DirectEnd.Length));
            }
            foreach(var f in new[]{DirectBegin,DirectRegister})
                if(candidate.AsSpan(x.Index).StartsWith(f,StringComparison.Ordinal))
                    removals.Add((x.Index,f.Length));
            if(i>0&&prior[i-1].Value=="if"&&candidate.AsSpan(prior[i-1].Index).StartsWith(DirectEntry,StringComparison.Ordinal))
                removals.Add((prior[i-1].Index,DirectEntry.Length));
            if(At(prior,i,"__gcetDirectGuard",".","Sleep","(")&&i+9<prior.Length&&
                DirectString(prior[i+4])&&At(prior,i+5,",")&&DirectString(prior[i+6])&&
                At(prior,i+7,",")&&DirectString(prior[i+8])&&At(prior,i+9,")",";"))
            {
                var fragment="__gcetDirectGuard.Sleep("+prior[i+4].Value+","+prior[i+6].Value+","+prior[i+8].Value+"); ";
                if(candidate.AsSpan(x.Index).StartsWith(fragment,StringComparison.Ordinal))
                {removals.Add((x.Index,fragment.Length));oldSleep.Add(fragment);}
            }
        }
        foreach(var r in removals.Distinct().OrderByDescending(x=>x.Start))
            candidate=candidate.Remove(r.Start,r.Length);
        if(candidate.Contains("__gcetDirectGuard",StringComparison.Ordinal)||candidate.Contains(DirectMarker,StringComparison.Ordinal))
        {reason="UNKNOWN_DIRECT_BRIDGE_FRAGMENT";return false;}
        return true;
    }

    // Read-only legacy source ownership checks may ignore exact generated fragments.
    internal static bool TryPrivateGuardAuthor(string source,out string author) =>
        TryStripPrivateGuard(source,out author,out _,out _);

    internal static bool TryMirrorPrivateGuard(string source,string guard,out string next,out string reason)
    {
        next=source;
        if(!TryStripPrivateGuard(source,out var candidate,out var oldSleep,out reason))return false;
        var nl=source.Contains("\r\n",StringComparison.Ordinal)?"\r\n":"\n";
        var helper=(DirectGuardHelper+"\n").Replace("\r\n","\n",StringComparison.Ordinal).Replace("\n",nl,StringComparison.Ordinal);

        var t=Lex.Matches(candidate).Cast<Match>().Where(m=>!m.Groups["comment"].Success).ToArray();
        if(!Depths(t,out var depth))return false;
        if(!HasChunkLifecycle(candidate,t,depth))
        {reason="NO_AUTHOR_CHUNK_LIFECYCLE";return false;}
        // The admitted table is a literal, does not escape, and only the
        // standard ipairs/insert/remove paths may consume it. Reflection,
        // dynamic environments, metatable mutation and registrar aliases
        // cannot establish this source contract.
        if(t.Any(x=>x.Groups["id"].Success&&x.Value is
            "debug" or "getupvalue" or "setupvalue" or "upvaluejoin" or "getfenv" or "setfenv" or "_G" or "_ENV" or "ffi" or "load" or "loadstring" or "loadfile" or "dofile" or "goto" or "setmetatable" or "rawset"))
        {reason="REFLECTION_OR_DYNAMIC_ENVIRONMENT";return false;}
        for(int i=0;i<t.Length;++i)
        {
            if(t[i].Value=="ipairs"&&(!At(t,i+1,"(")||(i>0&&t[i-1].Value is "function" or "local" or "." or ":")))return false;
            if(t[i].Value=="table"&&(!At(t,i+1,".")||i+3>=t.Length||!Name(t[i+2])||!At(t,i+3,"(")))return false;
            if(Observer(t[i].Value)&&(!At(t,i+1,"(")||(i>0&&t[i-1].Value is "." or ":" or "function" or "local")))return false;
            if((t[i].Value is "type" or "pcall")&&!(i>0&&(t[i-1].Value is "." or ":")))
            {
                if(!At(t,i+1,"(")||(i>0&&t[i-1].Value is "local" or "function"))return false;
            }
            if(t[i].Value=="GetMod")
            {
                if(!(At(t,i+1,"(")||(i>=2&&At(t,i-2,"pcall","(","GetMod",",")))||
                    (i>0&&t[i-1].Value is "local" or "function" or "." or ":"))return false;
            }
            if(t[i].Value=="registerForEvent"&&At(t,i+1,"="))return false;
            if(At(t,i,"local","registerForEvent")||At(t,i,"function","registerForEvent"))return false;
        }

        // A deliberately small pure grammar, independent of target/mod and
        // variable names. More predicates are admitted only with equivalent
        // dependency proof. No arbitrary call, global or mutable receiver.
        var declarations=Enumerable.Range(0,t.Length).Where(i=>depth[i]==0&&At(t,i,"local","function",guard,"(",")","return")).ToArray();
        if(declarations.Length!=1)return false;
        var g=declarations[0];int k=g+6;
        if(k+15>=t.Length||!Name(t[k])||!At(t,k+1,"=","=","true","and","not")||
            !Name(t[k+6])||!At(t,k+7,"and","not")||!Name(t[k+9])||
            !At(t,k+10,"and","#")||!Name(t[k+12])||!At(t,k+13,"=","=")||
            !Name(t[k+15])||!At(t,k+16,"end"))return false;
        var flags=new[]{t[k].Value,t[k+6].Value,t[k+9].Value};
        string table=t[k+12].Value,count=t[k+15].Value;
        var deps=flags.Concat(new[]{table,count,guard}).ToArray();
        if(deps.Distinct(StringComparer.Ordinal).Count()!=deps.Length)return false;
        var defs=new Dictionary<string,int>(StringComparer.Ordinal);
        foreach(var dep in deps.Where(d=>d!=guard))
        {
            var matches=Enumerable.Range(0,g).Where(i=>depth[i]==0&&At(t,i,"local",dep,"=")).ToArray();
            if(matches.Length!=1)return false;
            var d=matches[0]+1;
            if(dep==table)
            {
                if(!At(t,d+2,"{"))return false;
                int initializerBraces=1,j=d+3;
                for(;j<t.Length&&initializerBraces!=0;j++)
                {if(t[j].Value=="{")initializerBraces++;else if(t[j].Value=="}")initializerBraces--;}
                if(initializerBraces!=0||!EndsStatement(candidate,t,j-1))return false;
            }
            else if(dep==count)
            {
                if(!At(t,d+2,"#",table)||!EndsStatement(candidate,t,d+3))return false;
            }
            else if(!Literal(t[d+2])||!EndsStatement(candidate,t,d+2))return false;
            defs[dep]=d;
        }

        // One exact inline direct observer. Other uses of the same predicate
        // remain original (e.g. an onUpdate guard); no callback is duplicated.
        var sites=new List<(int Registration,int Guard,int Return,string Sleep)>();
        for(int i=g+17;i+8<t.Length;++i)
        {
            if(t[i].Value is not ("Observe" or "ObserveBefore" or "ObserveAfter")||
                !StartsLine(candidate,t[i])||!At(t,i+1,"(")||!DirectString(t[i+2])||
                !At(t,i+3,",")||!DirectString(t[i+4])||!At(t,i+5,",","function","("))continue;
            int p=i+8;
            while(p<t.Length&&(Name(t[p])||t[p].Value==","||t[p].Value=="."))p++;
            if(!At(t,p,")","if",guard,"(",")","then","return","end"))continue;
            if(t.Skip(i+8).Take(p-i-8).Any(x=>deps.Contains(x.Value)))return false;
            var phase=t[i].Value=="ObserveAfter"?"after":"before";
            var sleep="__gcetDirectGuard.Sleep("+t[i+2].Value+","+t[i+4].Value+",\""+phase+"\"); ";
            sites.Add((i,p+1,p+6,sleep));
        }
        if(sites.Count!=1)return false;
        var site=sites[0];
        if(oldSleep.Any(x=>x!=site.Sleep)||oldSleep.Count>1)return false;
        bool IsGuardRead(int i)=>i>=k&&i<=k+15;
        bool InlineFunctionStart(int i)
        {
            if(i>3&&At(t,i-3,"function","(",")"))return true;
            return i>4&&At(t,i-4,"function","(")&&Name(t[i-2])&&At(t,i-1,")");
        }
        bool StatementStart(int i)=>i>0&&(InlineFunctionStart(i)||
            (StartsLine(candidate,t[i])&&!Continuation.Contains(t[i-1].Value)&&
             t[i-1].Value is not ("local" or "for" or "function" or ";" or "return" or "if" or "elseif" or "while" or "until" or "not" or "#")));
        bool StatementEnd(int i)=>At(t,i+1,"end")||At(t,i+1,";")||EndsStatement(candidate,t,i);
        var writes=new List<(int Start,int End)>();
        for(int i=0;i<t.Length;++i)
        {
            var v=t[i].Value;
            if(!deps.Contains(v)||!t[i].Groups["id"].Success)continue;
            if(v==guard)
            {
                if(i==g+2||i>g&&At(t,i-1,"if",guard,"(",")","then","return","end"))continue;
                return false;
            }
            if(i==defs[v]||IsGuardRead(i))continue;
            if(v==table)
            {
                if(i>0&&At(t,i-1,"#",table))continue;
                if(i>=3&&At(t,i-3,"in","ipairs","(",table,")","do"))continue;
                if(i<4||!At(t,i-4,"table",".")||t[i-2].Value is not ("insert" or "remove")||
                    !At(t,i-1,"(",table,",")||!StatementStart(i-4)||i<=g)return false;
                int paren=1,j=i+1;
                for(;j<t.Length&&paren!=0;j++)
                {if(t[j].Value=="(")paren++;else if(t[j].Value==")")paren--;}
                if(paren!=0||!StatementEnd(j-1))return false;
                writes.Add((t[i-4].Index,t[j-1].Index+t[j-1].Length));
                continue;
            }
            if(v==count)
            {
                // Only an immutable captured length read: equality guard,
                // early length refusal, or value argument followed by a
                // callback (not a declaration or assignment).
                if(i>=6&&At(t,i-6,"if","#",table,"~","=","(",count,")","then","return","end"))continue;
                if(i>=3&&At(t,i-3,"(")&&Name(t[i-2])&&At(t,i-1,",",count,",","function"))continue;
                return false;
            }
            if(i>0&&(t[i-1].Value is "if" or "elseif" or "not" or "and" or "or")&&
                i+1<t.Length&&(t[i+1].Value is "then" or "and" or "or"))continue;
            if(i<=g||!StatementStart(i)||!At(t,i+1,"=")||i+2>=t.Length)return false;
            int last=i+2;
            if(!Literal(t[last]))
            {
                if(!At(t,last,"not")||last+1>=t.Length||!Name(t[last+1]))return false;
                last++;
            }
            if(!StatementEnd(last))return false;
            writes.Add((t[i].Index,t[last].Index+t[last].Length));
        }
        if(writes.Count==0){reason="NO_REACTIVE_MUTATION_EDGES";return false;}
        if(writes.Any(w=>w.Start<t[g].Index)||writes.Distinct().Count()!=writes.Count)return false;
        // Do not accept a table-field assignment as a private scalar write.
        // At a real statement boundary the nearest unmatched constructor
        // cannot contain a scalar assignment unless inside a function.
        // This subset refuses all direct writes lexically in table literals.
        int braces=0;
        var starts=writes.Select(w=>w.Start).ToHashSet();
        foreach(var token in t)
        {
            if(braces>0&&starts.Contains(token.Index))return false;
            if(token.Value=="{")braces++;else if(token.Value=="}")braces--;
        }
        var inserts=new List<(int At,string Fragment)>{(t[g].Index,helper),
            (t[site.Registration].Index,DirectRegister),(t[site.Guard].Index,DirectEntry),
            (t[site.Return].Index,site.Sleep)};
        foreach(var w in writes){inserts.Add((w.Start,DirectBegin));inserts.Add((w.End,DirectEnd));}
        foreach(var edit in inserts.OrderByDescending(x=>x.At))candidate=candidate.Insert(edit.At,edit.Fragment);
        next=candidate;reason="PRIVATE_GUARD_MUTATIONS_PROVEN";return true;
    }

    // Shared scalar activation source: discover private state ownership, not
    // scanner/keybind/UI/mod names. All eligible observers of the same flag
    // share ONE mutation edge but independently own native callback tickets.
    // Reuse the existing direct guard implementation as a factory; do not
    // maintain a second implementation of preparation, wake or retirement.
    internal const string ScalarMarker="-- G-CET native scalar observer demand v1";
    private static string ScalarHelper(bool dependencyInvalidation=false)
    {
        var old=DirectGuardHelper.Replace("\r\n","\n",StringComparison.Ordinal);
        const string start="local __gcetDirectGuard = {}\ndo\n";
        const string end="\nend\nregisterForEvent(\"onShutdown\", __gcetDirectGuard.Cancel)";
        int a=old.IndexOf(start,StringComparison.Ordinal),b=old.IndexOf(end,StringComparison.Ordinal);
        if(a<0||b<a)throw new InvalidOperationException("Direct guard factory ownership changed.");
        var body=old[(a+start.Length)..b].Replace("__gcetDirectGuard","guard",StringComparison.Ordinal);
        var helper=ScalarMarker+"\nlocal __gcetScalarGuards = {}\ndo\n"+
            "    local groups = {}\n    local function makeGuard()\n        local guard = {}\n"+
            string.Join("\n",body.Split('\n').Select(line=>"    "+line))+
            "\n        return guard\n    end\n"+"""
    function __gcetScalarGuards.Register(id, key, truthy)
        local guard = __gcetScalarGuards[id]
        if not guard then
            guard = makeGuard()
            __gcetScalarGuards[id] = guard
            local group = groups[key]
            if not group then group = {}; groups[key] = group end
            group[#group+1] = {guard=guard, truthy=truthy}
        end
        guard.BeforeRegister()
    end
    function __gcetScalarGuards.Sync(key, truthy)
        local group = groups[key]
        if not group or group.lastTruth == truthy then return end
        group.lastTruth = truthy
        for i=1,#group do
            local item = group[i]
            if item.truthy == truthy then
                item.guard.Begin()
                item.guard.End()
            end
        end
    end
    registerForEvent("onShutdown", function()
        for _, group in pairs(groups) do
            for i=1,#group do group[i].guard.Cancel() end
        end
    end)
end
-- G-CET native scalar observer demand end
""";
        if(!dependencyInvalidation)return helper;
        // Preserve the exact older scalar helper for migration and for
        // simple-polarity-only files. Multi-input guards share the same
        // lane factory; their dependency list has no encoded predicate.
        return helper.Replace("""
            local group = groups[key]
            if not group then group = {}; groups[key] = group end
            group[#group+1] = {guard=guard, truthy=truthy}
""","""
            local function add(dep, polarity)
                local group = groups[dep]
                if not group then group = {}; groups[dep] = group end
                group[#group+1] = {guard=guard, truthy=polarity}
            end
            if type(key) == "table" then
                for i=1,#key do add(key[i],nil) end
            else
                add(key,truthy)
            end
""",StringComparison.Ordinal)
            .Replace("if item.truthy == truthy then","if item.truthy == nil or item.truthy == truthy then",StringComparison.Ordinal)
            .Replace("""
        for _, group in pairs(groups) do
            for i=1,#group do group[i].guard.Cancel() end
        end
""","""
        for id, guard in pairs(__gcetScalarGuards) do
            if type(id) == "number" then guard.Cancel() end
        end
""",StringComparison.Ordinal);
    }
    private static readonly Regex ScalarFragments=new(
        """\G(?:__gcetScalarGuards\.Register\(\d+,(?:"[A-Za-z_]\w*",(?:true|false)|\{"[A-Za-z_]\w*"(?:,"[A-Za-z_]\w*")*\})\); |if __gcetScalarGuards\[\d+\]\.entry then __gcetScalarGuards\[\d+\]\.entry\(\) end; |if not [A-Za-z_]\w* then __gcetScalarGuards\[\d+\]\.Sleep\((?:"[^"\\\r\n]+"|'[^'\\\r\n]+'),(?:"[^"\\\r\n]+"|'[^'\\\r\n]+'),"(?:before|after)"\); end; |__gcetScalarGuards\[\d+\]\.Sleep\((?:"[^"\\\r\n]+"|'[^'\\\r\n]+'),(?:"[^"\\\r\n]+"|'[^'\\\r\n]+'),"(?:before|after)"\); |; __gcetScalarGuards\.Sync\("[A-Za-z_]\w*",(?:true|false)\))""",
        RegexOptions.CultureInvariant);
    private sealed record ScalarSite(int Registration,int Entry,int Return,string[] States,bool? ActiveWhenTruthy,
        int[] ReadIndices,string ClassLiteral,string MethodLiteral,string Phase,bool LeadingOnly=false);

    // A false first private scalar in a short-circuit OR guard is sufficient
    // for the original return, regardless of the remaining mutable fields.
    // Never sleep on those fields: only the proven leading term authorizes it.
    private static bool TryLeadingDisjunction(Match[] t,int first,out int then,out int[] reads)
    {
        then=-1;reads=Array.Empty<int>();
        if(!At(t,first,"not")||first+2>=t.Length||!Name(t[first+1])||!At(t,first+2,"or"))
            return false;
        int i=first+2;
        while(At(t,i,"or","not")&&i+2<t.Length&&Name(t[i+2]))
        {
            i+=3;
            if(At(t,i,".")&&i+1<t.Length&&Name(t[i+1]))i+=2;
            if(At(t,i,"then")){then=i;reads=[first+1];return true;}
        }
        return false;
    }

    // Recognize the dependency set, not the truth value of the expression.
    // No evaluation, calls, indexing, parameters, comparisons, or external
    // state are admitted here. An iterative grammar avoids unbounded
    // recursion on deeply nested author expressions.
    private static bool TryScalarCondition(Match[] t,int first,out int then,out int[] reads)
    {
        then=-1;reads=Array.Empty<int>();
        var found=new List<int>();
        var operand=true;int nesting=0;
        for(int i=first;i<t.Length;i++)
        {
            var v=t[i].Value;
            if(operand)
            {
                if(v=="not")continue;
                if(v=="("){nesting++;continue;}
                if(!Name(t[i])&&!Literal(t[i]))return false;
                if(Name(t[i]))found.Add(i);
                operand=false;continue;
            }
            if(v==")"&&nesting>0){nesting--;continue;}
            if(v is "and" or "or"){operand=true;continue;}
            if(v=="then"&&nesting==0&&found.Count>0)
            {then=i;reads=found.ToArray();return true;}
            return false;
        }
        return false;
    }
    internal sealed record ScalarMirrorResult(int Groups,int Observers,int Writers);
    internal static bool TryMirrorScalarGuards(string source,out string next,out ScalarMirrorResult result,out string reason)
    {
        next=source;result=new(0,0,0);reason="NO_REACTIVE_SCALAR_GUARD";
        if(!source.Contains("Observe",StringComparison.Ordinal)||!source.Contains("then",StringComparison.Ordinal))return false;
        // Do not compose two source-owned bridge families in one chunk.
        if(source.Contains(DirectMarker,StringComparison.Ordinal))return false;
        var nl=source.Contains("\r\n",StringComparison.Ordinal)?"\r\n":"\n";
        string Normalize(string helper)=>(helper+"\n").Replace("\r\n","\n",StringComparison.Ordinal).Replace("\n",nl,StringComparison.Ordinal);
        var candidate=source;
        bool strippedHelper=false;
        foreach(var known in new[]{Normalize(ScalarHelper()),Normalize(ScalarHelper(true))}.Distinct(StringComparer.Ordinal))
        {
            int start=candidate.IndexOf(known,StringComparison.Ordinal);
            if(start<0)continue;
            if(strippedHelper||candidate.IndexOf(known,start+known.Length,StringComparison.Ordinal)>=0)return false;
            candidate=candidate.Remove(start,known.Length);strippedHelper=true;
        }
        if(candidate.Contains("__gcetScalarGuards",StringComparison.Ordinal))
        {
            var tokens=Lex.Matches(candidate).Cast<Match>().Where(m=>!m.Groups["comment"].Success).ToArray();
            var parts=new List<Match>();
            int end=0;
            foreach(var token in tokens)
            {
                if(token.Index<end||token.Value is not ("if" or "__gcetScalarGuards" or ";"))continue;
                var m=ScalarFragments.Match(candidate,token.Index);
                if(m.Success&&m.Index==token.Index){parts.Add(m);end=m.Index+m.Length;}
            }
            foreach(var m in parts.OrderByDescending(m=>m.Index))candidate=candidate.Remove(m.Index,m.Length);
        }
        if(candidate.Contains("__gcetScalarGuards",StringComparison.Ordinal)||candidate.Contains(ScalarMarker,StringComparison.Ordinal))
        {reason="UNKNOWN_SCALAR_BRIDGE_FRAGMENT";return false;}
        var t=Lex.Matches(candidate).Cast<Match>().Where(m=>!m.Groups["comment"].Success).ToArray();
        if(!Depths(t,out var depth)){reason="UNBALANCED_SOURCE";return false;}
        if(!HasChunkLifecycle(candidate,t,depth))
        {
            // Recover only our exact recognized helper/writer/entry/sleep
            // fragments. No native lane may outlive an unproven owner, and
            // no extra registrar may be invoked by a library at load time.
            // This is the existing generator's authoritative source state,
            // not a follow-up patch. Keep unrelated transforms unchanged.
            if(candidate!=source)
            {
                next=candidate;reason="OWNED_SCALAR_BRIDGE_REMOVED_NO_CHUNK_LIFECYCLE";
                return true;
            }
            reason="NO_AUTHOR_CHUNK_LIFECYCLE";return false;
        }
        if(t.Any(x=>x.Groups["id"].Success&&x.Value is "debug" or "getupvalue" or "setupvalue" or "upvaluejoin" or
            "getfenv" or "setfenv" or "_G" or "_ENV" or "ffi" or "load" or "loadstring" or "loadfile" or "dofile" or "goto"))
        {reason="REFLECTION_OR_DYNAMIC_ENVIRONMENT";return false;}
        for(int i=0;i<t.Length;i++)
        {
            if((Observer(t[i].Value)||t[i].Value=="registerForEvent")&&
                (!At(t,i+1,"(")||(i>0&&t[i-1].Value is "local" or "function" or "." or ":")))
            {reason="OBSERVER_API_ALIAS_OR_REBIND";return false;}
        }
        // A unique chunk-local type variable can safely shadow the builtin
        // in author code if the bridge is defined before that declaration.
        // Keep all other API rebinding refusals.
        var typeDeclarations=Enumerable.Range(0,t.Length).Where(i=>
            depth[i]==0&&At(t,i,"local","type","=")&&StartsLine(candidate,t[i])).ToArray();
        int typeShadow=typeDeclarations.Length==1?typeDeclarations[0]:-1;
        // Do not accidentally capture an author-local replacement of the
        // framework APIs used by the shared bridge.
        for(int i=0;i<t.Length;i++)
            if(t[i].Value is "GetMod" or "pcall" or "type" or "pairs")
            {
                if(i>0&&t[i-1].Value is "." or ":")continue;
                if(t[i].Value=="type"&&typeShadow>=0&&i>typeShadow)continue;
                if(At(t,i+1,"=")||(i>0&&t[i-1].Value is "local" or "function"))return false;
                if(!At(t,i+1,"(")&&!(t[i].Value=="GetMod"&&i>=2&&At(t,i-2,"pcall","(","GetMod",",")))return false;
            }
        var sites=new List<ScalarSite>();
        for(int i=0;i+8<t.Length;i++)
        {
            if(t[i].Value is not ("Observe" or "ObserveBefore" or "ObserveAfter")||
                !StartsLine(candidate,t[i])||(i>0&&(Continuation.Contains(t[i-1].Value)||
                    t[i-1].Value is "return" or "local" or "function" or "if" or "elseif" or "while" or "until" or "not" or "#"))||
                !At(t,i+1,"(")||!DirectString(t[i+2])||
                !At(t,i+3,",")||!DirectString(t[i+4])||!At(t,i+5,",","function","("))continue;
            int p=i+8;
            while(p<t.Length&&(Name(t[p])||t[p].Value is "," or "."))p++;
            if(!At(t,p,")"))continue;
            int entry=p+1;
            if(At(t,entry,";"))entry++;
            if(!At(t,entry,"if"))continue;
            bool leadingOnly=false;
            if(!TryScalarCondition(t,entry+1,out var then,out var reads))
            {
                if(!TryLeadingDisjunction(t,entry+1,out then,out reads))continue;
                leadingOnly=true;
            }
            if(!At(t,then+1,"return"))continue;
            int last=then+2;if(At(t,last,";"))last++;
            var deps=reads.Select(j=>t[j].Value).Distinct(StringComparer.Ordinal).OrderBy(v=>v,StringComparer.Ordinal).ToArray();
            if(!At(t,last,"end")||t.Skip(i+8).Take(p-i-8).Any(x=>deps.Contains(x.Value)))continue;
            // Retain the existing precise single-scalar fast path. More
            // general expressions wake on ANY relevant invalidation; only
            // the original guard can decide whether to sleep again.
            bool? polarity=null;
            if(leadingOnly)polarity=true;
            else if(then==entry+2&&reads.Length==1)polarity=false;
            else if(then==entry+3&&At(t,entry+1,"not")&&reads.Length==1)polarity=true;
            sites.Add(new(i,entry,then+1,deps,polarity,reads,t[i+2].Value,t[i+4].Value,
                t[i].Value=="ObserveAfter"?"after":"before",leadingOnly));
        }
        if(sites.Count==0)return false;
        // Lua scalar values are not alias-mutable. Refuse any shadow,
        // rebinding, nonliteral assignment, multiassignment, table field,
        // or expression use outside this exact restricted read grammar.
        var insertions=new List<(int At,string Code)>();
        var matchedSites=new List<ScalarSite>();
        var groups=new List<(string Name,int Declaration,List<(int Index,bool Truthy)> Writers)>();
        int[] constructorDepth=new int[t.Length];int curly=0;
        for(int i=0;i<t.Length;i++)
        {constructorDepth[i]=curly;if(t[i].Value=="{")curly++;else if(t[i].Value=="}")curly--;}
        bool BoundaryAfter(int last)
        {
            if(last+1==t.Length||t[last+1].Value is "end" or "else" or "elseif" or "return" or ";")return true;
            // Lua permits a new bare assignment on the same line.
            if(last+3<t.Length&&Name(t[last+1])&&At(t,last+2,"=")&&!At(t,last+3,"="))return true;
            return EndsStatement(candidate,t,last);
        }
        // Accept atomic parallel assignment of bare locals only when all
        // RHS values are literals and arity is exact. No callback or
        // metamethod can run between the assignment and publication.
        bool ParallelWrite(int i,out int end,out bool truthy)
        {
            end=-1;truthy=false;
            int first=i;
            while(first>=2&&At(t,first-1,",")&&Name(t[first-2]))first-=2;
            if(first==0||!StartsLine(candidate,t[first])||
               t[first-1].Value is "local" or "function" or "for" or "." or ":" or "," or ";")return false;
            var names=new List<int>{first};int k=first+1;
            while(At(t,k,",")&&k+1<t.Length&&Name(t[k+1]))
            {names.Add(k+1);k+=2;}
            if(names.Count<2||!At(t,k,"=")||!names.Contains(i)||
               names.Select(j=>t[j].Value).Distinct(StringComparer.Ordinal).Count()!=names.Count)return false;
            // All LHS names must be known chunk locals; otherwise an
            // environment assignment could invoke author code.
            foreach(var name in names)
            {
                var declarations=Enumerable.Range(0,first).Where(j=>
                    depth[j]==0&&At(t,j,"local",t[name].Value,"=")).ToArray();
                if(declarations.Length!=1)return false;
            }
            k++;
            for(int j=0;j<names.Count;j++)
            {
                if(k>=t.Length||!Literal(t[k]))return false;
                if(names[j]==i)truthy=t[k].Value=="true";
                if(j+1<names.Count){if(!At(t,k+1,","))return false;k+=2;}
            }
            if(!BoundaryAfter(k))return false;
            end=k;return true;
        }
        var guardReads=sites.SelectMany(site=>site.ReadIndices).ToHashSet();
        foreach(var state in sites.SelectMany(site=>site.States).Distinct(StringComparer.Ordinal))
        {
            var grouping=sites.Where(site=>site.States.Contains(state));
            var uses=Enumerable.Range(0,t.Length).Where(i=>t[i].Groups["id"].Success&&t[i].Value==state).ToArray();
            var declarations=uses.Where(i=>i>0&&depth[i-1]==0&&At(t,i-1,"local",state,"=")&&
                i+2<t.Length&&Literal(t[i+2])&&StartsLine(candidate,t[i-1])&&EndsStatement(candidate,t,i+2)).ToArray();
            if(declarations.Length!=1)continue;
            int d=declarations[0];
            if(grouping.Any(site=>site.Registration<d))continue;
            bool leading=grouping.Any(site=>site.LeadingOnly);
            var writers=new List<(int Index,bool Truthy)>();bool safe=true;
            foreach(int i in uses)
            {
                if(i==d)continue;
                if(i<d){safe=false;break;}
                // Statement-level truth test, including the common
                // parenthesized first operand in a compound condition.
                bool read=guardReads.Contains(i)||SimpleRead(t,i)||
                    (At(t,i-3,"if","(","not",state,")","and")||At(t,i-3,"if","(","not",state,")","or")||
                     At(t,i-2,"if","(",state,")","and")||At(t,i-2,"if","(",state,")","or"))||
                    (At(t,i-1,"return",state)&&BoundaryAfter(i));
                if(leading&&i>0&&i+1<t.Length)
                {
                    int prior=i-1;if(t[prior].Value=="not")prior--;
                    if(prior>=0&&t[prior].Value is ("if" or "elseif" or "and" or "or")&&
                        t[i+1].Value is ("then" or "and" or "or"))read=true;
                }
                if(read)continue;
                if(leading&&constructorDepth[i]==0&&ParallelWrite(i,out var parallelEnd,out var parallelTruthy))
                {writers.Add((parallelEnd,parallelTruthy));continue;}
                if(i+2>=t.Length||!At(t,i+1,"=")||!Literal(t[i+2])||!BoundaryAfter(i+2)||
                    constructorDepth[i]!=0||i==0||
                    !(t[i-1].Value is "then" or "else"||
                      StartsLine(candidate,t[i])&&!Continuation.Contains(t[i-1].Value)&&
                      t[i-1].Value is not ("local" or "for" or "function" or ";" or "return" or "if" or "elseif" or "while" or "until" or "not" or "#")))
                {safe=false;break;}
                writers.Add((i+2,t[i+2].Value=="true"));
            }
            // Avoid the initialization-only permanent-disable class. A
            // recurring active/inactive writer pair is source eligibility,
            // not evidence of frequency or measured savings.
            if(!safe||!writers.Any(w=>w.Truthy)||!writers.Any(w=>!w.Truthy))continue;
            groups.Add((state,d,writers));
        }
        var proven=groups.Select(g=>g.Name).ToHashSet(StringComparer.Ordinal);
        matchedSites.AddRange(sites.Where(site=>site.States.All(proven.Contains)));
        if(matchedSites.Count==0||typeShadow>=0&&!matchedSites.Any(site=>site.LeadingOnly))return false;
        var used=matchedSites.SelectMany(site=>site.States).ToHashSet(StringComparer.Ordinal);
        groups.RemoveAll(g=>!used.Contains(g.Name));
        var helper=Normalize(ScalarHelper(matchedSites.Any(site=>site.ActiveWhenTruthy is null)));
        foreach(var group in groups)
        {
            foreach(var w in group.Writers)
            {
                var literal=w.Truthy?"true":"false";
                // Private literal assignment cannot reenter. Publish the
                // resulting state before any following author statement.
                // A reentrant callback during publication sees the NEW
                // predicate, and repeated identical writes are coalesced.
                var rhs=t[w.Index];
                insertions.Add((rhs.Index+rhs.Length,
                    "; __gcetScalarGuards.Sync(\""+group.Name+"\","+literal+")"));
            }
        }
        int id=0;
        foreach(var site in matchedSites.OrderBy(x=>x.Registration))
        {
            var lane="__gcetScalarGuards["+ (++id) +"]";
            var registration=site.ActiveWhenTruthy is bool polarity
                ? "\""+site.States[0]+"\","+(polarity?"true":"false")
                : "{"+string.Join(",",site.States.Select(s=>"\""+s+"\""))+"}";
            insertions.Add((t[site.Registration].Index,"__gcetScalarGuards.Register("+id+","+registration+"); "));
            insertions.Add((t[site.Entry].Index,"if "+lane+".entry then "+lane+".entry() end; "));
            var sleep=lane+".Sleep("+site.ClassLiteral+","+site.MethodLiteral+",\""+site.Phase+"\"); ";
            if(site.LeadingOnly)sleep="if not "+site.States[0]+" then "+sleep+"end; ";
            insertions.Add((t[site.Return].Index,sleep));
        }
        var helperAt=groups.Min(x=>x.Declaration)-1;
        if(typeShadow>=0)helperAt=Math.Min(helperAt,typeShadow);
        insertions.Add((t[helperAt].Index,helper));
        foreach(var insertion in insertions.OrderByDescending(x=>x.At))candidate=candidate.Insert(insertion.At,insertion.Code);
        next=candidate;result=new(groups.Count,id,groups.Sum(x=>x.Writers.Count));
        reason="REACTIVE_PRIVATE_SCALAR_GROUPS_PROVEN";return true;
    }

}
