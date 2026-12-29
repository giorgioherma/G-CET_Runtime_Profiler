using System.Text.RegularExpressions;

namespace GCETRuntimeProfiler.Core.Services;

internal static partial class SemanticInjectors
{
    // The full-screen HUD is not synonymous with a shift: debt, previews,
    // notifications and interaction state can remain visible outside a shift.
    private const string JoyToyHudGuard = """
        -- G-CET semantic:beajoytoy-hud-idle
        if not Shift.Active() and not cetOpen()
            and type(Client.list) == "table" and next(Client.list) == nil
            and type(Client.loot) == "table" and next(Client.loot) == nil
            and Debt.R == nil and not Play.Active() and Talk.cur == nil
            and Approach.aim == nil and Approach.flash == nil and Approach.Note() == nil
            and type(Feed.items) == "table" and next(Feed.items) == nil then
            if Data.s.markClients ~= false then Hud.info.marks = 0 end
            Hud.menuA = T.anim("menuA", 0.0, 10.0)
            return
        end
    """;

    private const string JoyToyInputGuard = """
                    -- G-CET semantic:beajoytoy-input-diagnostic-idle
                    if Input.jtSeen == true then return end
    """;

    private const string JoyToyHudBody = """
    local function body()
        local dl = ImGui.GetWindowDrawList()
        local cam = Proj.Read()
        if cam then
            Proj.Ensure(cam)
            safe(drawWorldMarks, dl, cam)
            safe(drawMarks, dl, cam)
            safe(drawDebts, dl, cam)
        end
        safe(drawAim, dl)
        safe(drawScene, dl)
        safe(drawFeed, dl)
        safe(drawMenu, dl)
    end
    """;

    private static SemanticInjectionResult ApplyBeAJoyToyHudIdle(SemanticPatchContext context)
    {
        var file = context.FindFile("UI/hud.lua", "function Hud.Draw()", "local function body()",
            "local cam = Proj.Read()", "safe(drawMenu, dl)", "local function cetOpen()",
            "local ok, W = pcall(require, \"UI/window.lua\")",
            "return ok and type(W) == \"table\" and W.open == true",
            "if Data.s.markZones ~= false and mode and cetOpen() then",
            "local z, c = Shift.WaitingAtZone()", "ipairs(Client.Marks())",
            "local marks = Debt.Marks()", "ipairs(Client.LootMarks())",
            "local st = Approach.Ring()", "local msg = Approach.Note()",
            "local st = Play.Status()", "if not st or not st.playing then return end",
            "ipairs(Feed.items)", "local v = Talk.View()",
            "if not v then Hud.menuA = T.anim(\"menuA\", 0.0, 10.0) return end",
            "Hud.info.marks = n");
        // Prove the current state providers, not the mod version or a reference hash.
        context.FindFile("Core/shift.lua", "function Shift.Active() return Shift.on end",
            "function Shift.WaitingAtZone()", "for _, c in ipairs(Client.list) do",
            "if c.state == \"atzone\" and c.zone then return c.zone, c end");
        context.FindFile("Core/client.lua", "Client.list = {}", "Client.loot = {}",
            "function Client.Marks()", "for _, c in ipairs(Client.list) do",
            "function Client.LootMarks()", "for _, l in ipairs(Client.loot) do");
        context.FindFile("Core/debt.lua", "function Debt.Marks()", "local R = Debt.R",
            "if not R or not R.h then return {} end");
        context.FindFile("Core/play.lua", "function Play.Active() return Play.run ~= nil end",
            "function Play.Status()", "local r = Play.run", "if not r or not r.bar then return nil end");
        context.FindFile("Core/talk.lua", "function Talk.View()", "local cur = Talk.cur",
            "if not cur then return nil end");
        context.FindFile("Core/approach.lua", "function Approach.Ring()", "local a = Approach.aim",
            "local f = Approach.flash", "if age > 1.0 then Approach.flash = nil return nil end",
            "function Approach.Note()", "local n = Approach.note",
            "if n and U.clock - n.t0 < 1.0 then return n.text end");
        context.FindFile("Core/feed.lua", "Feed.items = {}", "function Feed.Update()");
        context.FindFile("UI/theme.lua", "function T.anim(id, target, speed)", "anims[id] = a", "return a");

        var text = file.Text.Replace("\r\n", "\n", StringComparison.Ordinal);
        // Keep the entire draw dispatch shape as a proof: a new unaccounted
        // draw lane must not be hidden by this optimization.
        if (text.Split(JoyToyHudBody.Replace("\r\n", "\n", StringComparison.Ordinal), StringSplitOptions.None).Length != 2)
            throw new InvalidOperationException("BeAJoyToy HUD draw lanes changed; review demand proof.");
        const string anchor = "    if not Ent.PlayerPos() then return end";
        const string marker = "G-CET semantic:beajoytoy-hud-idle";
        var entry = @"(?m)^function Hud\.Draw\(\)\n    if Data\.s\.hudOn == false then return end\n    if Black\.Covering\(\) then return end[^\n]*\n";
        var matches = Regex.Matches(text, entry);
        if (matches.Count != 1 || text.Split(anchor, StringSplitOptions.None).Length != 2)
            throw new InvalidOperationException("BeAJoyToy HUD entry changed.");
        var start = matches[0].Index + matches[0].Length;
        var guard = JoyToyHudGuard.Replace("\r\n", "\n", StringComparison.Ordinal); // raw C# literal follows checkout line endings
        var guarded = guard + "\n" + anchor;
        if (text.AsSpan(start).StartsWith(guarded, StringComparison.Ordinal) &&
            text.Split(marker, StringSplitOptions.None).Length == 2)
            return SemanticInjectionResult.Skip("BeAJoyToy HUD demand guard already complete.");
        if (text.Contains(marker, StringComparison.Ordinal) ||
            !text.AsSpan(start).StartsWith(anchor, StringComparison.Ordinal))
            throw new InvalidOperationException("BeAJoyToy HUD guard is partial or entry changed.");
        var result = text.Insert(start, guard + "\n");
        context.Write(file, file.Text.Contains("\r\n", StringComparison.Ordinal)
            ? result.Replace("\n", "\r\n", StringComparison.Ordinal) : result);
        return SemanticInjectionResult.Success("BeAJoyToy blank out-of-shift HUD now avoids player, camera and ImGui work; previews, notifications, debt, clients, aim, scene and menu wake immediately.");
    }

    private static SemanticInjectionResult ApplyBeAJoyToyInputDiagnosticIdle(SemanticPatchContext context)
    {
        var file = context.FindFile("Core/input.lua", "function Input.Install()", "Input.jtSeen = false",
            "Observe(\"PlayerPuppet\", \"OnAction\", function(_self, action, consumer)",
            "if not (Input.menu or Input.pump) then",
            "local ok2, name = pcall(function() return Game.NameToString(action:GetName(action)) end)",
            "if ok2 and JT[name] then Input.jtSeen = true end", "pcall(onAction, action, consumer)");
        var text = file.Text.Replace("\r\n", "\n", StringComparison.Ordinal);
        const string marker = "G-CET semantic:beajoytoy-input-diagnostic-idle";
        // Only bypass the author's exact diagnostic-only branch, and only
        // after successful detection. The active input handler stays intact.
        const string entry = "            if not (Input.menu or Input.pump) then\n";
        var entryIndex = text.IndexOf(entry, StringComparison.Ordinal);
        if (entryIndex < 0 || text.Split(entry, StringSplitOptions.None).Length != 2)
            throw new InvalidOperationException("BeAJoyToy idle action branch changed.");
        var start = entryIndex + entry.Length;
        var tail = @"\A(?:[ \t]*--[^\n]*\n)*                local ok2, name = pcall\(function\(\) return Game\.NameToString\(action:GetName\(action\)\) end\)\n                if ok2 and JT\[name\] then Input\.jtSeen = true end\n                return\n            end\n            pcall\(onAction, action, consumer\)";
        var installed = JoyToyInputGuard.Replace("\r\n", "\n", StringComparison.Ordinal) + "\n";
        if (text.AsSpan(start).StartsWith(installed, StringComparison.Ordinal) &&
            text.Split(marker, StringSplitOptions.None).Length == 2 &&
            Regex.IsMatch(text[(start + installed.Length)..], tail))
            return SemanticInjectionResult.Skip("BeAJoyToy idle input detection guard already complete.");
        if (text.Contains(marker, StringComparison.Ordinal) || !Regex.IsMatch(text[start..], tail))
            throw new InvalidOperationException("BeAJoyToy idle input diagnostic branch is partial or changed.");
        var result = text.Insert(start, installed);
        context.Write(file, file.Text.Contains("\r\n", StringComparison.Ordinal)
            ? result.Replace("\n", "\r\n", StringComparison.Ordinal) : result);
        return SemanticInjectionResult.Success("BeAJoyToy idle OnAction stops name conversion after Input Loader detection; active menu/pump routing and first detection remain unchanged.");
    }
}
