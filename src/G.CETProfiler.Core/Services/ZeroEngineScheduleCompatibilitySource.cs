using System.Text;
using System.Text.RegularExpressions;

namespace GCETRuntimeProfiler.Core.Services;

internal static class ZeroEngineScheduleCompatibilitySource
{
    internal static byte[] Ensure(byte[] source)
    {
        var hasBom = source.Length >= 3 && source[0] == 0xEF &&
            source[1] == 0xBB && source[2] == 0xBF;
        var text = hasBom ? Encoding.UTF8.GetString(source, 3, source.Length - 3)
                          : Encoding.UTF8.GetString(source);

        const string marker = "-- G-CET namespaced scheduler compatibility v1";
        if (text.Contains(marker, StringComparison.Ordinal))
            return source;

        // Existing complete integration is authoritative. A source name,
        // an imported but unused Scheduler module, or version is not proof.
        if (Regex.IsMatch(text,
                @"\b(?:Engine|[A-Za-z_][A-Za-z0-9_]*)\.Schedule\s*=\s*\{",
                RegexOptions.CultureInvariant) &&
            text.Contains("Schedule.Every", StringComparison.Ordinal) &&
            text.Contains("Scheduler.Update", StringComparison.Ordinal) &&
            text.Contains("Scheduler.Init", StringComparison.Ordinal))
            return source;

        var exports = Regex.Matches(text,
            @"(?m)^[ \t]*return[ \t]+(?<name>[A-Za-z_][A-Za-z0-9_]*)[ \t]*;?[ \t]*(?:--[^\r\n]*)?\r?$",
            RegexOptions.CultureInvariant);
        if (exports.Count == 0)
            throw new InvalidOperationException(
                "Cannot attach Scheduler: no final 0-Engine export.");
        var final = exports[^1];
        if (!Regex.IsMatch(text[(final.Index + final.Length)..],
                @"\A(?:\s|--[^\r\n]*)*\z", RegexOptions.CultureInvariant))
            throw new InvalidOperationException(
                "Cannot attach Scheduler after executable statements.");

        // The known 0.18.6 author runtime already owns a single CET onUpdate
        // dispatcher. Adopt it instead of registering another CET callback.
        // Only source-proven core state/export shapes are admitted.
        var normalizedHost = text.Replace("\r\n", "\n", StringComparison.Ordinal);
        const string authorUpdate =
            "    pcall(Cron.Update, delta)\n" +
            "    pcall(UpdateFrame, delta)\n" +
            "end)";
        var canAdoptCentralUpdate =
            normalizedHost.Split(authorUpdate, StringSplitOptions.None).Length == 2 &&
            normalizedHost.Contains("registerForEvent(\"onUpdate\", function(delta)", StringComparison.Ordinal) &&
            normalizedHost.Contains("local currentFrame", StringComparison.Ordinal) &&
            normalizedHost.Contains("local isPlaying", StringComparison.Ordinal) &&
            normalizedHost.Contains("State.inMenu", StringComparison.Ordinal) &&
            normalizedHost.Contains("State.player()", StringComparison.Ordinal) &&
            normalizedHost.Contains("function Engine.GetState(", StringComparison.Ordinal);
        var block = """
-- G-CET namespaced scheduler compatibility v1
do
    local __host = __GCET_HOST__
    if type(__host) == "table" and type(__host.Register) == "function" then
        local __ok, __scheduler = pcall(require, "modules/G-CET/Scheduler")
        if not __ok or type(__scheduler) ~= "table" or
           type(__scheduler.Init) ~= "function" or
           type(__scheduler.Update) ~= "function" or
           type(__scheduler.Every) ~= "function" then
            error("G-CET namespaced scheduler dependency missing or incomplete")
        end
        local __started, __frame = false, 0
        local function __activate()
            if __started then return end
            __scheduler.Init(nil, nil)
            registerForEvent("onUpdate", function(dt)
                __frame = __frame + 1
                -- CET onUpdate delta is an elapsed-frame interval.
                -- os.clock() measures process CPU time, not wall time.
                local __realDt = dt or 0
                local __player = nil
                if Game ~= nil and type(Game.GetPlayer) == "function" then
                    local ok, player = pcall(Game.GetPlayer)
                    if ok then __player = player end
                end
                pcall(__scheduler.Update, {
                    frame = __frame, dt = dt, realDt = __realDt,
                    now = nil, generation = 0, playing = __player ~= nil,
                    inMenu = false, player = __player, state = nil
                })
            end)
            __started = true
        end
        local __names = {
            "EveryFrame", "EveryFrames", "Every", "After", "NextTick"
        }
        local __schedule = type(__host.Schedule) == "table"
            and __host.Schedule or {}
        for _, name in ipairs(__names) do
            if type(__schedule[name]) ~= "function" then
                local method = name
                __schedule[method] = function(...)
                    __activate()
                    return __scheduler[method](...)
                end
            end
        end
        if type(__schedule.GetInfo) ~= "function" then
            __schedule.GetInfo = __scheduler.GetInfo
        end
        __host.Schedule = __schedule
        local __priorRegister = __host.Register
        __host.Register = function(...)
            local mod = __priorRegister(...)
            if type(mod) == "table" then
                local schedule = type(mod.Schedule) == "table" and mod.Schedule or {}
                local owner = mod.name or (select(1, ...)) or "unscoped"
                for _, name in ipairs(__names) do
                    local method = name
                    if type(schedule[method]) ~= "function" then
                        schedule[method] = function(...)
                            local args = {...}
                            local optIdx = (method == "EveryFrames" or
                                method == "Every" or method == "After") and 2 or 1
                            local options = args[optIdx]
                            if type(options) == "function" then
                                args[optIdx + 1] = options
                                options = {}
                            end
                            if type(options) ~= "table" then options = {} end
                            local copy = {}
                            for key, value in pairs(options) do copy[key] = value end
                            copy.owner = owner
                            args[optIdx] = copy
                            return __schedule[method]((table.unpack or unpack)(args))
                        end
                    end
                end
                mod.Schedule = schedule
            end
            return mod
        end
    end
end

""".Replace("__GCET_HOST__", final.Groups["name"].Value);
        if (canAdoptCentralUpdate)
        {
            // This closure is installed by the namespaced bridge before any
            // gameplay update. The author callback supplies the real lifecycle
            // context; no second native CET onUpdate is registered.
            const string existingSchedulerEvent =
                "            registerForEvent(\"onUpdate\", function(dt)";
            const string startedLine = "            __started = true";
            var eventStart = block.IndexOf(existingSchedulerEvent, StringComparison.Ordinal);
            var eventEnd = eventStart < 0 ? -1 :
                block.IndexOf(startedLine, eventStart, StringComparison.Ordinal);
            if (eventStart < 0 || eventEnd < 0)
                throw new InvalidOperationException(
                    "Namespaced scheduler bridge cannot adopt central 0-Engine tick.");
            var driver = """
            local __lastRealClock = os.clock()
            __host.__gcetScheduleDriver = function(ctx)
                -- Match Phase 1+2 clock=real semantics while preserving the
                -- original CET delta for simulation/game-time jobs.
                local __realClock = os.clock()
                ctx.realDt = __realClock - __lastRealClock
                __lastRealClock = __realClock
                __frame = __frame + 1
                pcall(__scheduler.Update, ctx)
            end
""";
            block = block[..eventStart] + driver + block[eventEnd..];
            var authorReplacement = """
    pcall(Cron.Update, delta)
    pcall(UpdateFrame, delta)
    if type(Engine.__gcetScheduleDriver) == "function" then
        local __gcetPlayer = State.player()
        Engine.__gcetScheduleDriver({
            frame = currentFrame, dt = delta, realDt = delta,
            now = State.time, generation = 0, playing = isPlaying,
            inMenu = State.inMenu, player = __gcetPlayer,
            state = Engine.GetState()
        })
    end
end)
""";
            // The C# raw string may contain CRLF on a Windows checkout.
            // Normalize it before converting the composed host back to the
            // author's line endings, otherwise CRCRLF is emitted.
            normalizedHost = normalizedHost.Replace(
                authorUpdate, authorReplacement.Replace("\r\n", "\n", StringComparison.Ordinal),
                StringComparison.Ordinal);
            text = text.Contains("\r\n", StringComparison.Ordinal)
                ? normalizedHost.Replace("\n", "\r\n", StringComparison.Ordinal)
                : normalizedHost;
            // Insertion index changed after author-update injection.
            exports = Regex.Matches(text,
                @"(?m)^[ \t]*return[ \t]+(?<name>[A-Za-z_][A-Za-z0-9_]*)[ \t]*;?[ \t]*(?:--[^\r\n]*)?\r?$",
                RegexOptions.CultureInvariant);
            final = exports[^1];
        }
        var encoded = Encoding.UTF8.GetBytes(text.Insert(final.Index, block));
        if (!hasBom) return encoded;
        var result = new byte[encoded.Length + 3];
        result[0] = 0xEF; result[1] = 0xBB; result[2] = 0xBF;
        Buffer.BlockCopy(encoded, 0, result, 3, encoded.Length);
        return result;
    }
}
