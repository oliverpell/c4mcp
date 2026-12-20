-- Lighting scenes (Advanced Lighting agent)
-- Scenes live in the Advanced Lighting agent's state (project item with
-- config_data_file control4_agent_adv_lighting.c4i), stored as XML-escaped
-- <all_scenes><AdvScene>...</AdvScene></all_scenes>. Scenes are house-wide;
-- rooms are derived from the scene's member lights.
-- Activation: SendToDevice(agent, "ACTIVATE_SCENE", {SCENE_ID = n}), the same
-- command the Control4 app sends (verified on a real controller).

local c4_home = require("modules.c4_home")

local M = {}

local AGENT_C4I = "control4_agent_adv_lighting.c4i"

local _generation = -1
local _agent_id = nil
local _scenes = {}   -- array of {scene_id, name, member_ids, toggle}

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
            local members, seen = {}, {}
            for did in sc:gmatch("<device_id>(%d+)</device_id>") do
                local n = tonumber(did)
                if n and not seen[n] then seen[n] = true; members[#members + 1] = n end
            end
            scenes[#scenes + 1] = {
                scene_id = sid,
                name = name,
                member_ids = members,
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

function M.list_scenes(room_filter)
    ensure_loaded()
    local out = {}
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
            out[#out + 1] = { scene_id = sc.scene_id, name = sc.name, rooms = rooms,
                light_count = #sc.member_ids, toggle = sc.toggle or nil }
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
        description = "List Control4 lighting scenes (Advanced Lighting). Scenes are house-wide; rooms are derived from the lights each scene controls. Optional room filters by those rooms. Scenes named '(Toggle)' are keypad toggle variants; prefer the plain scene.",
        inputSchema = {
            type = "object",
            properties = {
                room = { type = "string", description = "Optional: only scenes that control lights in this room (name)." },
            },
        },
    }, function(args)
        if not M.agent_id() then return err("No Advanced Lighting agent found in this project") end
        return { scenes = M.list_scenes(args.room),
            note = "Control4 does not report whether a non-tracking scene is currently active." }
    end, "read")

    mcp_server:register_tool("control_scene", {
        description = "Activate or deactivate a Control4 lighting scene by name (e.g. scene=\"Movie\") or scene_id. Use this for requests like 'movie time' or 'goodnight' instead of setting lights one by one. deactivate only clears the scene's active state; it does not restore lights for non-tracking scenes.",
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
        local cmd = action == "activate" and "ACTIVATE_SCENE" or "DEACTIVATE_SCENE"
        C4:SendToDevice(agent, cmd, { SCENE_ID = tostring(sc.scene_id) })
        local verb = action == "activate" and "activated" or "deactivated"
        return { content = {{ type = "text", text = "Scene " .. verb .. ": " .. sc.name .. " (scene " .. sc.scene_id .. ")." }}, isError = false }
    end, "write")
end

return M
