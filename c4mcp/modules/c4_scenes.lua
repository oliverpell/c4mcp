-- Lighting scenes (Advanced Lighting agent)
-- Scenes live in the Advanced Lighting agent's state (project item with
-- config_data_file control4_agent_adv_lighting.c4i), stored as XML-escaped
-- <all_scenes><AdvScene>...</AdvScene></all_scenes>. Scenes are house-wide;
-- rooms are derived from the scene's member lights.
-- Activation: SendToDevice(agent, "ACTIVATE_SCENE", {SCENE_ID = n}), the same
-- command the Control4 app sends (verified on a real controller).

local c4_home = require("modules.c4_home")
local control = require("modules.control")

local M = {}

local AGENT_C4I = "control4_agent_adv_lighting.c4i"

local _generation = -1
local _agent_id = nil
local _scenes = {}   -- array of {scene_id, name, member_ids, toggle}
local _block_scenes = true   -- "Block Scenes with Blocked Lights" property

local function xml_unescape(s)
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", "\""):gsub("&apos;", "'")
    return (s:gsub("&amp;", "&"))
end

--- Parse scenes out of the raw project XML
-- @return agent_id|nil, scenes array
function M.parse_scenes(xml)
    if not xml or xml == "" then return nil, {} end
    local agent_id, state
    for id, body in xml:gmatch("<item><id>(%d+)</id>(.-)</item>") do
        if body:find(AGENT_C4I, 1, true) then
            agent_id = tonumber(id)
            state = body:match("<state>(.-)</state>")
            break
        end
    end
    if not agent_id or not state then return agent_id, {} end
    state = xml_unescape(state)
    local scenes = {}
    for sc in state:gmatch("<AdvScene>(.-)</AdvScene>") do
        local sid = tonumber(sc:match("<scene_id>(%d+)</scene_id>"))
        local name = sc:match("<name>(.-)</name>")
        if sid and name then
            name = xml_unescape(name)
            local members, details, seen = {}, {}, {}
            for m in sc:gmatch("<AdvSceneMember>(.-)</AdvSceneMember>") do
                local n = tonumber(m:match("<device_id>(%d+)</device_id>"))
                if n and not seen[n] then
                    seen[n] = true
                    members[#members + 1] = n
                    local last
                    for e in m:gmatch("<element>(.-)</element>") do last = e end
                    last = last or ""
                    details[#details + 1] = {
                        id = n,
                        level_tracking = tonumber(m:match("<track_level_tracking>(%d+)</track_level_tracking>")) or 0,
                        color_tracking = tonumber(m:match("<track_color_tracking>(%d+)</track_color_tracking>")) or 0,
                        final_level = tonumber(last:match("<level>(%d+)</level>")),
                        color_enabled = last:match("<colorEnabled>(%a+)</colorEnabled>") == "True",
                        color_x = tonumber(last:match("<colorX>([%d%.]+)</colorX>")),
                        color_y = tonumber(last:match("<colorY>([%d%.]+)</colorY>")),
                    }
                end
            end
            local tid = tonumber(sc:match("<toggle_id>(%d+)</toggle_id>"))
            if tid == 65535 then tid = nil end
            scenes[#scenes + 1] = {
                scene_id = sid,
                name = name,
                member_ids = members,
                members = details,
                toggle_id = tid,
                toggle = name:lower():find("%(toggle%)") ~= nil,
            }
        end
    end
    table.sort(scenes, function(a, b) return a.scene_id < b.scene_id end)
    return agent_id, scenes
end

local function ensure_loaded()
    local gen = c4_home.cache_generation or 0
    if gen == _generation then return end
    _generation = gen
    local ok, xml = pcall(function() return C4:GetProjectItems() end)
    if ok then
        _agent_id, _scenes = M.parse_scenes(xml)
    else
        _agent_id, _scenes = nil, {}
    end
end

-- Per-light brightness tracking values (track_level_tracking), decoded on a
-- real controller: 0 = not tracked, 2 = on (any level > 0), 4 = at the
-- scene's final level. Other values (likely "off") are treated as unknown
-- so no state is guessed.
local TRACK_NONE, TRACK_ON, TRACK_FINAL = 0, 2, 4
local LEVEL_TOLERANCE = 1
local COLOR_TOLERANCE = 0.01

--- Current brightness (0-100) and chromaticity of a light
local function light_now(id, cache)
    if cache[id] ~= nil then return cache[id] end
    local now = false
    local ok, vars = pcall(function() return C4:GetDeviceVariables(id) end)
    if ok and type(vars) == "table" then
        local v = {}
        for _, x in pairs(vars) do if x and x.name then v[x.name] = x.value end end
        local level = tonumber(v["Brightness Percent"]) or tonumber(v["LIGHT_LEVEL"])
        if not level and v["LIGHT_STATE"] ~= nil then level = (tostring(v["LIGHT_STATE"]) == "1") and 100 or 0 end
        local cx, cy
        if v["Current Color Chromaticity"] then
            cx, cy = tostring(v["Current Color Chromaticity"]):match("^%s*([%d%.]+)%s*,%s*([%d%.]+)")
        end
        now = { level = level, x = tonumber(cx), y = tonumber(cy) }
    end
    cache[id] = now
    return now
end

--- Is a tracking scene active? Returns true/false, or nil (+ reason) when
-- Control4 has no state for it (no tracked lights) or a value is unknown.
function M.scene_active(scene, cache)
    cache = cache or {}
    local tracked = 0
    for _, m in ipairs(scene.members or {}) do
        local lt, ct = m.level_tracking, m.color_tracking
        if lt ~= TRACK_NONE or ct ~= 0 then
            local now = light_now(m.id, cache)
            if not now or now.level == nil then return nil, "level unavailable for light " .. m.id end
            if lt == TRACK_ON then
                tracked = tracked + 1
                if now.level <= 0 then return false end
            elseif lt == TRACK_FINAL then
                tracked = tracked + 1
                if m.final_level == nil then return nil, "no final level for light " .. m.id end
                if math.abs(now.level - m.final_level) > LEVEL_TOLERANCE then return false end
            elseif lt ~= TRACK_NONE then
                return nil, "unknown tracking mode " .. lt .. " on light " .. m.id
            end
            if ct ~= 0 and m.color_enabled and m.color_x and m.color_y then
                tracked = tracked + 1
                if not now.x or not now.y then return nil, "color unavailable for light " .. m.id end
                if math.abs(now.x - m.color_x) > COLOR_TOLERANCE or math.abs(now.y - m.color_y) > COLOR_TOLERANCE then
                    return false
                end
            end
        end
    end
    if tracked == 0 then return nil, "not a tracking scene" end
    return true
end

--- Rooms of a scene's member lights (names, sorted, unique)
local function scene_rooms(scene)
    local rooms, seen = {}, {}
    for _, id in ipairs(scene.member_ids) do
        local dev = c4_home.get_device(id)
        local rn = dev and dev.room_name
        if rn and rn ~= "" and not seen[rn] then seen[rn] = true; rooms[#rooms + 1] = rn end
    end
    table.sort(rooms)
    return rooms
end

local function norm(s)
    local words = { zero = "0", one = "1", two = "2", three = "3", four = "4", five = "5",
        six = "6", seven = "7", eight = "8", nine = "9", ten = "10" }
    s = string.lower(tostring(s or ""))
    s = s:gsub("%a+", function(w) return words[w] or w end)
    return (s:gsub("[^%w]", ""))
end

--- Find a scene by name (exact normalized match first, then unique partial;
-- a non-toggle scene wins over its "(Toggle)" twin)
function M.find_scene(name)
    ensure_loaded()
    local q = norm(name)
    if q == "" then return nil, "Scene name is empty" end
    local exact, partial = {}, {}
    for _, sc in ipairs(_scenes) do
        local n = norm(sc.name)
        if n == q then exact[#exact + 1] = sc
        elseif n:find(q, 1, true) or q:find(n, 1, true) then partial[#partial + 1] = sc end
    end
    local function pick(list)
        if #list == 1 then return list[1] end
        local plain = {}
        for _, sc in ipairs(list) do if not sc.toggle then plain[#plain + 1] = sc end end
        if #plain == 1 then return plain[1] end
        return nil
    end
    local hit = pick(exact) or (#exact == 0 and pick(partial)) or nil
    if hit then return hit end
    local cands = #exact > 0 and exact or partial
    local names = {}
    for _, sc in ipairs(cands) do names[#names + 1] = sc.name end
    if #cands > 1 then
        return nil, "Scene '" .. tostring(name) .. "' is ambiguous. Matches: " .. table.concat(names, ", ")
    end
    local all = {}
    for _, sc in ipairs(_scenes) do if not sc.toggle then all[#all + 1] = sc.name end end
    return nil, "Scene '" .. tostring(name) .. "' was not found. Scenes: " .. table.concat(all, ", ")
end

function M.get_scene_by_id(id)
    ensure_loaded()
    for _, sc in ipairs(_scenes) do if sc.scene_id == id then return sc end end
    return nil
end

--- Set from the "Block Scenes with Blocked Lights" property
function M.set_block_scenes(enabled)
    _block_scenes = enabled and true or false
end

--- Names of a scene's lights that Write Control blocks (empty when the
-- property is No). Only the Write Control list counts, not navigator visibility:
-- scenes commonly include loads that are hidden from the navigators.
function M.blocked_lights(scene)
    local names = {}
    if not _block_scenes or not scene then return names end
    for _, id in ipairs(scene.member_ids) do
        if not control.is_write_allowed(id) then
            local dev = c4_home.get_device(id)
            names[#names + 1] = dev and dev.name or ("device " .. id)
        end
    end
    return names
end

function M.list_scenes(room_filter)
    ensure_loaded()
    local out = {}
    local cache = {}
    local rq = room_filter and norm(room_filter) or nil
    for _, sc in ipairs(_scenes) do
        local rooms = scene_rooms(sc)
        local keep = true
        if rq and rq ~= "" then
            keep = false
            for _, r in ipairs(rooms) do
                local nr = norm(r)
                if nr == rq or nr:find(rq, 1, true) or rq:find(nr, 1, true) then keep = true end
            end
        end
        if keep then
            local active, why = M.scene_active(sc, cache)
            local tog = sc.toggle_id and M.get_scene_by_id(sc.toggle_id)
            local blocked = M.blocked_lights(sc)
            out[#out + 1] = { scene_id = sc.scene_id, name = sc.name, rooms = rooms,
                light_count = #sc.member_ids, toggle = sc.toggle or nil,
                active = active, active_note = (active == nil and why ~= "not a tracking scene") and why or nil,
                toggle_scene = tog and tog.name or nil,
                blocked_lights = #blocked > 0 and blocked or nil }
        end
    end
    return out
end

function M.agent_id()
    ensure_loaded()
    return _agent_id
end

local function err(text) return { content = {{ type = "text", text = "Error: " .. text }}, isError = true } end

function M.register_scene_tools(mcp_server)
    mcp_server:register_tool("get_scenes", {
        description = "List Control4 lighting scenes (Advanced Lighting) with whether each is active (tracking scenes only; null otherwise) and its toggle scene. Scenes are house-wide; rooms are derived from the lights each scene controls. Optional room filters by those rooms. Prefer plain scenes over '(Toggle)' variants.",
        inputSchema = {
            type = "object",
            properties = {
                room = { type = "string", description = "Optional: only scenes that control lights in this room (name)." },
            },
        },
    }, function(args)
        if not M.agent_id() then return err("No Advanced Lighting agent found in this project") end
        return { scenes = M.list_scenes(args.room),
            note = "active is computed like Control4 does for tracking scenes (tracked lights at their scene condition). "
                .. "It is null for scenes that don't track their lights. toggle_scene is what runs when the scene is deactivated. "
                .. "A scene with blocked_lights can't be activated here: it includes lights blocked by the driver's Write Control setting." }
    end, "read")

    mcp_server:register_tool("control_scene", {
        description = "Activate or deactivate a Control4 lighting scene by name (e.g. scene=\"Movie\") or scene_id. Use this for requests like 'movie time' or 'goodnight' instead of setting lights one by one. deactivate is like tapping an active scene in the app: Control4 runs the scene's toggle scene if it has one (usually turning lights off); without a toggle scene, deactivate changes no lights.",
        inputSchema = {
            type = "object",
            properties = {
                scene = { type = "string", description = "Scene name, e.g. \"Night Lights\"" },
                scene_id = { type = "number", description = "Scene id from get_scenes (alternative to scene)" },
                action = { type = "string", enum = { "activate", "deactivate" }, description = "Default: activate" },
            },
        },
    }, function(args)
        local agent = M.agent_id()
        if not agent then return err("No Advanced Lighting agent found in this project") end
        local action = args.action or "activate"
        if action ~= "activate" and action ~= "deactivate" then
            return err("action must be activate or deactivate")
        end
        local sc
        if args.scene_id ~= nil and tonumber(args.scene_id) then
            sc = M.get_scene_by_id(tonumber(args.scene_id))
            if not sc then return err("Scene id " .. tostring(args.scene_id) .. " not found") end
        elseif args.scene ~= nil then
            local e
            sc, e = M.find_scene(args.scene)
            if not sc then return err(e) end
        else
            return err("scene (name) or scene_id is required")
        end
        -- Deactivating runs the toggle scene, so that is the one whose lights matter
        local runs = sc
        if action == "deactivate" then runs = sc.toggle_id and M.get_scene_by_id(sc.toggle_id) end
        local blocked = M.blocked_lights(runs)
        if #blocked > 0 then
            return err("Scene '" .. sc.name .. "' was not " .. action .. "d: it would change lights blocked by the driver's Write Control setting ("
                .. table.concat(blocked, ", ") .. "). Only the home owner can allow it, in Composer Pro")
        end
        local cmd = action == "activate" and "ACTIVATE_SCENE" or "DEACTIVATE_SCENE"
        C4:SendToDevice(agent, cmd, { SCENE_ID = tostring(sc.scene_id) })
        local text
        if action == "activate" then
            text = "Scene activated: " .. sc.name .. " (scene " .. sc.scene_id .. ")."
        else
            local tog = sc.toggle_id and M.get_scene_by_id(sc.toggle_id)
            if tog then
                text = "Scene deactivated: " .. sc.name .. ". Control4 runs its toggle scene \"" .. tog.name .. "\"."
            else
                text = "Scene deactivated: " .. sc.name .. ". It has no toggle scene, so no lights were changed."
            end
        end
        return { content = {{ type = "text", text = text }}, isError = false }
    end, "write")
end

return M
