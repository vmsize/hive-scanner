-- hive_list_webhook.luau — hive picture + bee type list (icon, name, count)
-- Renders one hive as a PNG (honeycomb cells with bee faces, body colors,
-- level with mutation tint, beequip icons, gifted stars) plus a right-hand
-- list of bee types with counts, and posts the image to a Discord webhook.
--
-- Nothing personal is stored in this file. Set before loading:
--   getgenv().HIVE_WEBHOOK = "https://discord.com/api/webhooks/..."
--   getgenv().HIVE_TARGET = "SomePlayer"  -- optional; omit for own hive
--   loadstring(game:HttpGet("<raw url of this file>"))()

local ENV = (typeof(getgenv) == "function" and getgenv()) or _G
local WEBHOOK_URL = ENV and ENV.HIVE_WEBHOOK
if type(WEBHOOK_URL) ~= "string" or WEBHOOK_URL == "" then
    warn("[hive] missing webhook: set getgenv().HIVE_WEBHOOK before loading")
    return
end
-- Optional target: hive owner nickname/display name on the server; empty = local player's hive.
local HIVE_TARGET = ENV and ENV.HIVE_TARGET
if type(HIVE_TARGET) == "string" then
    HIVE_TARGET = HIVE_TARGET:gsub("^%s+", ""):gsub("%s+$", "")
    if HIVE_TARGET == "" then HIVE_TARGET = nil end
else
    HIVE_TARGET = nil
end
-- 75px is plenty for a 50px face / 26px beequip and decodes ~4x faster than 150px.
local ICON_SIZE = "75x75"
-- Honeycomb geometry per panel: flat-top stretched hexes, even columns raised.
local HEX_W, HEX_H = 100, 72
local STEP_X, STEP_Y = 75, 72
local HALF_SHIFT = STEP_Y / 2
local MARGIN_X = 28
local PANEL_HEADER, PANEL_FOOTER = 74, 12
local LIST_W = 340
local LIST_ROW_MIN = 26
local PANEL_GAP = 18
local OUTER = 18
local TOP_BAR = 62
local FACE_SIZE, EQUIP_SIZE, LEVEL_SCALE = 50, 26, 2
local SKIP_EMPTY = true

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local WSS = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local b32 = bit32

pcall(function()
    setthreadidentity(2)
end)

local plr = Players.LocalPlayer
local plrGui = plr:FindFirstChild("PlayerGui")

local okCache, Cache = pcall(require, RS:FindFirstChild("ClientStatCache"))
if okCache and Cache then
    pcall(function() Cache:WaitUntilLoad() end)
    pcall(function() Cache:Update("Modifiers") end)
end
local okStats, BeeStats = pcall(require, RS:FindFirstChild("BeeStats"))
if not okStats then BeeStats = nil end
local BeeMutations = nil
pcall(function()
    BeeMutations = require(RS.BeeStats.BeeMutations)
end)

local function finite(n)
    if type(n) ~= "number" then return nil end
    if n ~= n or n == math.huge or n == -math.huge then return nil end
    return n
end

local function safeCall(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b = pcall(fn, ...)
    if ok then return a, b end
    return nil
end

local function normType(s)
    s = tostring(s or "")
    s = s:gsub("%s+", "")
    s = s:gsub("Bee$", "")
    return s
end

local function prettyType(raw)
    local s = tostring(raw or "Unknown"):gsub("(%l)(%u)", "%1 %2")
    if not s:find("Bee$") then s = s .. " Bee" end
    return s
end

local function colorPart(c)
    if not c then return nil end
    return { r = finite(c.R) or 1, g = finite(c.G) or 1, b = finite(c.B) or 1 }
end

-- ---------------------------------------------------------------------------
-- Bee metadata from the game's own Bees menu (display name, face asset, tint, rarity)
-- ---------------------------------------------------------------------------
local beeMeta = {}
local function buildMeta()
    if not plrGui then return end
    local root = plrGui:FindFirstChild("ScreenGui")
    root = root and root:FindFirstChild("Menus")
    root = root and root:FindFirstChild("Children")
    root = root and root:FindFirstChild("Bees")
    root = root and root:FindFirstChild("Content")
    if not root then return end
    local rarity = "Unknown"
    for _, ch in ipairs(root:GetChildren()) do
        if ch:IsA("TextLabel") and ch.Name == "TypeName" then
            local r = tostring(ch.Text):match("^(.-)%s+Bees$")
            if r and r ~= "" then rarity = r end
        elseif ch:IsA("ImageButton") then
            local tn = ch:FindFirstChild("TypeName")
            local ic = ch:FindFirstChild("Icon")
            if tn and ic and ic:IsA("ImageLabel") then
                local asset = nil
                if type(ic.Image) == "string" then
                    asset = tonumber(ic.Image:match("(%d+)"))
                end
                beeMeta[normType(tn.Text)] = {
                    display = tn.Text,
                    icon = asset,
                    tint = colorPart(ic.ImageColor3),
                    rarity = rarity,
                }
            end
        end
    end
end
pcall(buildMeta)

-- ---------------------------------------------------------------------------
-- Bee type metadata from BeeTypes (fallback face asset per type, e.g. when a
-- cell's Faceplate decal is missing) — FaceOutline matches the in-hive decal.
-- ---------------------------------------------------------------------------
local beeTypeMeta = {}
pcall(function()
    local mod = RS:FindFirstChild("BeeTypes")
    if not mod then return end
    local ok, types = pcall(function() return require(mod).GetTypes() end)
    if not ok or type(types) ~= "table" then return end
    for k, v in pairs(types) do
        if type(v) == "table" then
            local face = type(v.FaceOutline) == "string" and tonumber(v.FaceOutline:match("(%d+)")) or nil
            local thumb = type(v.Thumbnail) == "string" and tonumber(v.Thumbnail:match("(%d+)")) or nil
            local info = {
                face = face,
                thumb = thumb,
                -- Game face tint: Blue bees blue, Red bees red, Colorless near-white.
                faceColor = colorPart(v.FaceColor),
                giftedFaceColor = colorPart(v.GiftedFaceColor),
                colorType = type(v.ColorType) == "string" and v.ColorType or nil,
            }
            beeTypeMeta[normType(k)] = info
            if type(v.Name) == "string" and v.Name ~= "" then
                beeTypeMeta[normType(v.Name)] = info
            end
        end
    end
end)

-- ---------------------------------------------------------------------------
-- Beequip metadata from the game's own BeequipTypes module (name -> icon asset)
-- ---------------------------------------------------------------------------
local beequipMeta = {}
local function beequipKey(s)
    return tostring(s or ""):lower():gsub("[^%w]", "")
end
pcall(function()
    local mod = RS:FindFirstChild("Beequips")
    mod = mod and mod:FindFirstChild("BeequipTypes")
    if not mod then return end
    local ok, types = pcall(function() return require(mod).GetTypes() end)
    if not ok or type(types) ~= "table" then return end
    for k, v in pairs(types) do
        if type(v) == "table" and type(v.Icon) == "string" then
            local asset = tonumber(v.Icon:match("(%d+)"))
            if asset then
                beequipMeta[beequipKey(k)] = asset
                if type(v.Name) == "string" then beequipMeta[beequipKey(v.Name)] = asset end
                if type(v.DisplayName) == "string" then beequipMeta[beequipKey(v.DisplayName)] = asset end
            end
        end
    end
end)

local RARITY_RGB = {
    Common = { 175, 185, 195 },
    Rare = { 90, 160, 255 },
    Epic = { 180, 120, 255 },
    Legendary = { 255, 185, 70 },
    Mythic = { 255, 95, 110 },
    Event = { 90, 225, 190 },
    Unknown = { 130, 140, 155 },
}

-- Static fallback: the Bees menu is not always populated on the client.
local BEE_RARITY = {
    Basic = "Common",
    Bomber = "Rare", Brave = "Rare", Bumble = "Rare", Cool = "Rare", Hasty = "Rare",
    Looker = "Rare", Rad = "Rare", Rascal = "Rare", Stubborn = "Rare",
    Bubble = "Epic", Bucko = "Epic", Commander = "Epic", Demo = "Epic", Exhausted = "Epic",
    Fire = "Epic", Frosty = "Epic", Honey = "Epic", Rage = "Epic", Riley = "Epic", Shocked = "Epic",
    Baby = "Legendary", Carpenter = "Legendary", Demon = "Legendary", Diamond = "Legendary",
    Lion = "Legendary", Music = "Legendary", Ninja = "Legendary", Shy = "Legendary",
    Buoyant = "Mythic", Fuzzy = "Mythic", Precise = "Mythic", Spicy = "Mythic",
    Tadpole = "Mythic", Vector = "Mythic",
    Bear = "Event", Cobalt = "Event", Crimson = "Event", Digital = "Event", Festive = "Event",
    Gummy = "Event", Photon = "Event", Puppy = "Event", Tabby = "Event", Vicious = "Event", Windy = "Event",
}

local function hasTrait(bee, trait)
    if type(bee) ~= "table" then return false end
    if type(bee.Traits) == "table" then
        for k, v in pairs(bee.Traits) do
            if v == trait or k == trait then return true end
        end
    end
    if BeeStats and type(BeeStats.HasTrait) == "function" then
        local ok, res = pcall(BeeStats.HasTrait, bee, trait)
        if ok and res then return true end
    end
    return false
end

local function mutationText(key, value)
    if BeeMutations and type(BeeMutations.Description) == "function" then
        local ok, desc = pcall(BeeMutations.Description, key, value)
        if ok and type(desc) == "string" and desc ~= "" then return desc end
    end
    return tostring(key) .. " = " .. tostring(value)
end

local function getLevelInfo(cell, bee)
    local lp = cell:FindFirstChild("LevelPart")
    if lp then
        local sg = lp:FindFirstChildWhichIsA("SurfaceGui", true) or lp:FindFirstChildWhichIsA("BillboardGui", true)
        if sg then
            for _, d in ipairs(sg:GetDescendants()) do
                if d:IsA("TextLabel") then
                    local n = tonumber((tostring(d.Text):gsub("%s+", "")))
                    if n then
                        -- The game tints the level label by mutation; read it straight off the label.
                        return n, colorPart(d.TextColor3)
                    end
                end
            end
        end
    end
    if bee and finite(bee.Lvl) then return bee.Lvl, nil end
    return 1, nil
end

local function getIconAsset(cell, meta, rawType)
    local face = cell:FindFirstChild("Faceplate")
    if face then
        local dec = face:FindFirstChildWhichIsA("Decal", true)
        if dec and type(dec.Texture) == "string" then
            local id = tonumber(dec.Texture:match("(%d+)"))
            if id then return id end
        end
    end
    local tm = beeTypeMeta[normType(rawType)]
    if tm then
        if tm.face then return tm.face end
        if tm.thumb then return tm.thumb end
    end
    return meta and meta.icon or nil
end

local function getBodyColor(cell, meta)
    local bp = cell:FindFirstChild("Backplate")
    if bp and bp:IsA("BasePart") then
        local c = colorPart(bp.Color)
        if c then return c end
    end
    if meta and meta.tint then return meta.tint end
    return { r = 1, g = 0.78, b = 0.35 }
end

-- Face tint is whatever the game put on the Faceplate decal (Color3) — that's
-- exactly what the hive shows: Blue bees blue, Red bees red, Colorless dark /
-- white per bee. Fallback to BeeTypes FaceColor, then a darkened body color.
local function getFaceTint(cell, rawType, body)
    local face = cell:FindFirstChild("Faceplate")
    if face then
        local dec = face:FindFirstChildWhichIsA("Decal", true)
        if dec then
            local c = colorPart(dec.Color3)
            if c then return c end
        end
    end
    local tm = beeTypeMeta[normType(rawType)]
    if tm and tm.faceColor then
        return tm.faceColor
    end
    local b = body or { r = 1, g = 0.78, b = 0.35 }
    local k = 0.72
    return { r = b.r * k, g = b.g * k, b = b.b * k }
end


-- ---------------------------------------------------------------------------
-- Collect every hive on the server
-- ---------------------------------------------------------------------------
local Honeycombs = WSS:WaitForChild("Honeycombs", 15)
if not Honeycombs then
    warn("[hive] Honeycombs folder missing")
    return
end

local totalServerHives = #Honeycombs:GetChildren()
local ownHoneycomb = plr:FindFirstChild("Honeycomb")
local ownHiveId = ownHoneycomb and tostring(ownHoneycomb.Value) or nil

local playerByHive = {}
for _, p in ipairs(Players:GetPlayers()) do
    local hc = p:FindFirstChild("Honeycomb")
    if hc then
        playerByHive[tostring(hc.Value)] = p
    end
end

local hives = {}
local allIconIds, seenIconIds = {}, {}

for _, hive in ipairs(Honeycombs:GetChildren()) do
    local cellsFolder = hive:FindFirstChild("Cells")
    if cellsFolder then
        local hiveId = hive.Name
        local isOwn = ownHiveId == hiveId
        local ownerValue = hive:FindFirstChild("Owner")
        local hiveOwner = ownerValue and ownerValue.Value
        local ownerName, ownerDisplay, ownerUserId = nil, nil, 0
        if hiveOwner then
            ownerName = tostring(hiveOwner.Name or hiveOwner)
            ownerDisplay = tostring(hiveOwner.DisplayName or ownerName)
            ownerUserId = tonumber(hiveOwner.UserId) or 0
        elseif isOwn then
            ownerName, ownerDisplay, ownerUserId = plr.Name, plr.DisplayName, plr.UserId
        else
            local p = playerByHive[hiveId]
            if p then
                ownerName, ownerDisplay, ownerUserId = p.Name, p.DisplayName, p.UserId
            end
        end
        if not isOwn and ownerName == nil and not SKIP_EMPTY then
            ownerName, ownerDisplay = "Unknown", "Unknown"
        end

        if not SKIP_EMPTY or ownerName ~= nil then
            local entries = {}
            local xsSet, ysSet = {}, {}

            for _, cell in ipairs(cellsFolder:GetChildren()) do
                local cxv = cell:FindFirstChild("CellX")
                local cyv = cell:FindFirstChild("CellY")
                if cxv and cyv and type(cxv.Value) == "number" and type(cyv.Value) == "number" then
                    local x, y = math.floor(cxv.Value), math.floor(cyv.Value)
                    xsSet[x] = true
                    ysSet[y] = true

                    local ct = cell:FindFirstChild("CellType")
                    local rawType = ct and tostring(ct.Value) or "Empty"
                    local occupied = rawType ~= "Empty" and rawType ~= ""
                    local meta = beeMeta[normType(rawType)]

                    local bee = nil
                    if occupied and isOwn and okCache and Cache then
                        local ckey = { "Honeycomb", "x" .. tostring(x), "y" .. tostring(y) }
                        local ok, res = pcall(function() return Cache:Get(ckey) end)
                        if not ok or type(res) ~= "table" then
                            pcall(function() Cache:Update(ckey) end)
                            ok, res = pcall(function() return Cache:Get(ckey) end)
                        end
                        if ok and type(res) == "table" then bee = res end
                    end

                    local gifted = false
                    if occupied then
                        gifted = hasTrait(bee, "Gifted")
                        if not gifted then
                            local g = cell:FindFirstChild("GiftedCell")
                            if g and g:IsA("BasePart") and g.Transparency < 0.99 then gifted = true end
                        end
                    end

                    local mutations = {}
                    if bee and type(bee.Mutas) == "table" then
                        for mk, mv in pairs(bee.Mutas) do
                            mutations[#mutations + 1] = mutationText(mk, mv)
                        end
                        table.sort(mutations)
                    end

                    local beequip = "None"
                    local eqv = cell:FindFirstChild("BeequipType")
                    if eqv and eqv.Value and tostring(eqv.Value) ~= "None" then
                        beequip = tostring(eqv.Value)
                    end
                    if occupied and bee and BeeStats and type(BeeStats.GetBeequip) == "function" then
                        local ok, eq = pcall(BeeStats.GetBeequip, bee)
                        if ok and eq then
                            local ok2, nm = pcall(function() return eq:GetDisplayName() end)
                            if ok2 and nm then beequip = tostring(nm) end
                        end
                    end
                    local beequipIcon = nil
                    if occupied and beequip ~= "None" then
                        beequipIcon = beequipMeta[beequipKey(beequip)]
                    end

                    local levelVal, levelColor = 0, nil
                    if occupied then
                        levelVal, levelColor = getLevelInfo(cell, bee)
                    end
                    -- A non-white label means the game already tinted it for a mutation.
                    local colorMutated = levelColor ~= nil
                        and (levelColor.r < 0.97 or levelColor.g < 0.97 or levelColor.b < 0.97)
                    local isMutated = #mutations > 0 or colorMutated

                    local bodyColor = occupied and getBodyColor(cell, meta) or nil
                    local part = cell:FindFirstChild("Faceplate") or cell:FindFirstChild("Cell")
                        or cell:FindFirstChildWhichIsA("BasePart")
                    local pos = part and part.Position or nil

                    local entry = {
                        cell = cell.Name,
                        x = x, y = y,
                        occupied = occupied,
                        type = rawType,
                        name = occupied and (meta and meta.display or prettyType(rawType)) or "Empty",
                        rarity = (meta and meta.rarity and meta.rarity ~= "Unknown" and meta.rarity)
                            or BEE_RARITY[normType(rawType)] or "Unknown",
                        icon = occupied and getIconAsset(cell, meta, rawType) or nil,
                        body = occupied and bodyColor or nil,
                        faceTint = occupied and getFaceTint(cell, rawType, bodyColor) or nil,
                        level = levelVal,
                        levelColor = levelColor,
                        gifted = gifted,
                        mutated = isMutated,
                        mutations = #mutations > 0 and mutations or nil,
                        beequip = occupied and beequip or nil,
                        beequipIcon = beequipIcon,
                        position = pos and { x = pos.X, y = pos.Y, z = pos.Z } or nil,
                    }
                    entries[#entries + 1] = entry
                end
            end

            if #entries > 0 then
                table.sort(entries, function(a, b)
                    if a.y == b.y then return a.x < b.x end
                    return a.y < b.y
                end)
                local xs, ys = {}, {}
                for x in pairs(xsSet) do xs[#xs + 1] = x end
                for y in pairs(ysSet) do ys[#ys + 1] = y end
                table.sort(xs)
                table.sort(ys)

                local lookup = {}
                local totalCells, totalBees, giftedCount, mutatedCount = 0, 0, 0, 0
                local levelSum = 0
                local tracked = {
                    Buoyant = { total = 0, gifted = 0 },
                    Tadpole = { total = 0, gifted = 0 },
                    Fuzzy = { total = 0, gifted = 0 },
                }
                for _, e in ipairs(entries) do
                    totalCells = totalCells + 1
                    lookup[e.x .. ":" .. e.y] = e
                    if e.occupied then
                        totalBees = totalBees + 1
                        if e.gifted then giftedCount = giftedCount + 1 end
                        if e.mutated then mutatedCount = mutatedCount + 1 end
                        levelSum = levelSum + (finite(e.level) or 1)
                        local tc = tracked[normType(e.type)]
                        if tc then
                            tc.total = tc.total + 1
                            if e.gifted then tc.gifted = tc.gifted + 1 end
                        end
                    end
                    if e.icon and not seenIconIds[e.icon] then
                        seenIconIds[e.icon] = true
                        allIconIds[#allIconIds + 1] = e.icon
                    end
                    if e.beequipIcon and not seenIconIds[e.beequipIcon] then
                        seenIconIds[e.beequipIcon] = true
                        allIconIds[#allIconIds + 1] = e.beequipIcon
                    end
                end

                if #xs > 0 and #ys > 0 then
                    -- Average level rounded to halves (16.5, 17, 17.5 ...)
                    local halfAvg = 0
                    if totalBees > 0 then
                        halfAvg = math.floor((levelSum / totalBees) * 2 + 0.5) / 2
                    end
                    local avgText
                    if halfAvg % 1 == 0 then
                        avgText = tostring(math.floor(halfAvg))
                    else
                        avgText = string.format("%.1f", halfAvg)
                    end
                    hives[#hives + 1] = {
                        id = hiveId,
                        name = hive.Name,
                        ownerName = ownerName or "Unknown",
                        ownerDisplay = ownerDisplay or "Unknown",
                        isOwn = isOwn,
                        entries = entries,
                        lookup = lookup,
                        xs = xs, ys = ys,
                        cols = #xs, rows = #ys,
                        totalCells = totalCells,
                        totalBees = totalBees,
                        giftedCount = giftedCount,
                        mutatedCount = mutatedCount,
                        tracked = tracked,
                        avgLevel = halfAvg,
                        avgText = avgText,
                    }
                end
            end
        end
    end
end

if #hives == 0 then
    warn("[hive] no hives with cells found")
    return
end

table.sort(hives, function(a, b)
    local na = tonumber(tostring(a.id):match("(%d+)$")) or 0
    local nb = tonumber(tostring(b.id):match("(%d+)$")) or 0
    if na == nb then return a.id < b.id end
    return na < nb
end)

-- Pick the hive to render: HIVE_TARGET's hive when specified, otherwise own.
local picked = nil
if HIVE_TARGET then
    local want = HIVE_TARGET:lower()
    for _, h in ipairs(hives) do
        local names = { h.ownerName, h.ownerDisplay }
        for _, nm in ipairs(names) do
            if type(nm) == "string" and nm:lower() == want then
                picked = h
                break
            end
        end
        if picked then break end
    end
    if not picked then
        warn("[hive] target player's hive not found: " .. HIVE_TARGET)
        return
    end
else
    for _, h in ipairs(hives) do
        if h.isOwn then picked = h end
    end
    if picked then
        -- own hive
    else
        warn("[hive] own hive not found, falling back to the first hive")
        picked = hives[1]
    end
end
hives = { picked }

-- Rebuild the icon list from the kept hive only.
allIconIds = {}
local seenOwnIcons = {}
for _, e in ipairs(hives[1].entries) do
    if e.icon and not seenOwnIcons[e.icon] then
        seenOwnIcons[e.icon] = true
        allIconIds[#allIconIds + 1] = e.icon
    end
    if e.beequipIcon and not seenOwnIcons[e.beequipIcon] then
        seenOwnIcons[e.beequipIcon] = true
        allIconIds[#allIconIds + 1] = e.beequipIcon
    end
end

-- Bee type counts for the right-hand list: icon + name + count.
local beeTypeList = {}
do
    local byType = {}
    for _, e in ipairs(hives[1].entries) do
        if e.occupied then
            local key = normType(e.type)
            local row = byType[key]
            if not row then
                row = { name = e.name, icon = e.icon, tint = e.faceTint, count = 0, gifted = 0 }
                byType[key] = row
                beeTypeList[#beeTypeList + 1] = row
            end
            row.count = row.count + 1
            if e.gifted then row.gifted = row.gifted + 1 end
        end
    end
    table.sort(beeTypeList, function(a, b)
        if a.count == b.count then return a.name < b.name end
        return a.count > b.count
    end)
end

-- ---------------------------------------------------------------------------
-- PNG decoder (8-bit, non-interlaced, zlib inflate + scanline unfilter)
-- ---------------------------------------------------------------------------
local LEN_BASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEN_EXTRA = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DIST_BASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DIST_EXTRA = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }
local CL_ORDER = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

local function inflateRaw(src, outSize)
    local bp = 16
    local out = buffer.create(outSize)
    local op = 0

    local function bits(n)
        if n == 0 then return 0 end
        local byteIndex = b32.rshift(bp, 3) + 1
        local bitOff = b32.band(bp, 7)
        local nb = b32.rshift(bitOff + n + 7, 3)
        local acc = 0
        for i = 0, nb - 1 do
            local by = string.byte(src, byteIndex + i) or 0
            acc = b32.bor(acc, b32.lshift(by, i * 8))
        end
        local v = b32.band(b32.rshift(acc, bitOff), b32.lshift(1, n) - 1)
        bp = bp + n
        return v
    end

    local function buildHuff(lengths, count)
        local counts = {}
        for len = 0, 15 do counts[len] = 0 end
        for i = 1, count do
            local l = lengths[i] or 0
            counts[l] = counts[l] + 1
        end
        counts[0] = 0
        local offs = {}
        local total = 0
        for len = 1, 15 do
            offs[len] = total
            total = total + counts[len]
        end
        local symbols = {}
        local nextIdx = {}
        for len = 1, 15 do nextIdx[len] = offs[len] end
        for sym = 0, count - 1 do
            local l = lengths[sym + 1] or 0
            if l ~= 0 then
                nextIdx[l] = nextIdx[l] + 1
                symbols[nextIdx[l]] = sym
            end
        end
        return { counts = counts, symbols = symbols }
    end

    local function decode(h)
        local code, first, index = 0, 0, 0
        local counts, symbols = h.counts, h.symbols
        for len = 1, 15 do
            code = b32.bor(code, bits(1))
            local count = counts[len]
            if code - first < count then
                return symbols[index + (code - first) + 1]
            end
            index = index + count
            first = b32.lshift(first + count, 1)
            code = b32.lshift(code, 1)
        end
        error("bad huffman code")
    end

    local fixedLit, fixedDist
    do
        local litLens = {}
        for sym = 0, 143 do litLens[sym + 1] = 8 end
        for sym = 144, 255 do litLens[sym + 1] = 9 end
        for sym = 256, 279 do litLens[sym + 1] = 7 end
        for sym = 280, 287 do litLens[sym + 1] = 8 end
        fixedLit = buildHuff(litLens, 288)
        local distLens = {}
        for sym = 0, 31 do distLens[sym + 1] = 5 end
        fixedDist = buildHuff(distLens, 32)
    end

    local final = 0
    repeat
        final = bits(1)
        local btype = bits(2)
        if btype == 0 then
            bp = b32.lshift(b32.rshift(bp + 7, 3), 3)
            local len = bits(16)
            local nlen = bits(16)
            if b32.band(b32.bxor(len, nlen), 0xFFFF) ~= 0xFFFF then error("bad stored block") end
            local byteStart = b32.rshift(bp, 3) + 1
            for i = 0, len - 1 do
                buffer.writeu8(out, op, string.byte(src, byteStart + i) or 0)
                op = op + 1
            end
            bp = bp + len * 8
        elseif btype == 1 or btype == 2 then
            local litHuff, distHuff
            if btype == 1 then
                litHuff, distHuff = fixedLit, fixedDist
            else
                local hlit = bits(5) + 257
                local hdist = bits(5) + 1
                local hclen = bits(4) + 4
                local clLens = {}
                for i = 1, 19 do clLens[i] = 0 end
                for i = 1, hclen do
                    clLens[CL_ORDER[i] + 1] = bits(3)
                end
                local clHuff = buildHuff(clLens, 19)
                local total = hlit + hdist
                local lens = {}
                local i = 1
                while i <= total do
                    local sym = decode(clHuff)
                    if sym < 16 then
                        lens[i] = sym
                        i = i + 1
                    elseif sym == 16 then
                        local prev = lens[i - 1] or 0
                        local rep = bits(2) + 3
                        for _ = 1, rep do lens[i] = prev; i = i + 1 end
                    elseif sym == 17 then
                        local rep = bits(3) + 3
                        for _ = 1, rep do lens[i] = 0; i = i + 1 end
                    else
                        local rep = bits(7) + 11
                        for _ = 1, rep do lens[i] = 0; i = i + 1 end
                    end
                end
                local litLens, distLens = {}, {}
                for k = 1, hlit do litLens[k] = lens[k] end
                for k = 1, hdist do distLens[k] = lens[hlit + k] end
                litHuff = buildHuff(litLens, hlit)
                distHuff = buildHuff(distLens, hdist)
            end
            while true do
                local sym = decode(litHuff)
                if sym < 256 then
                    if op >= outSize then error("inflate overflow") end
                    buffer.writeu8(out, op, sym)
                    op = op + 1
                elseif sym == 256 then
                    break
                else
                    local li = sym - 256
                    local length = LEN_BASE[li] + bits(LEN_EXTRA[li])
                    local dsym = decode(distHuff)
                    local dist = DIST_BASE[dsym + 1] + bits(DIST_EXTRA[dsym + 1])
                    local from = op - dist
                    if from < 0 then error("bad distance") end
                    for _ = 1, length do
                        if op >= outSize then error("inflate overflow") end
                        buffer.writeu8(out, op, buffer.readu8(out, from))
                        op = op + 1
                        from = from + 1
                    end
                end
            end
        else
            error("bad block type")
        end
    until final == 1
    return out, op
end

local function u32be(s, p)
    local a, b, c, d = string.byte(s, p, p + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function decodePng(data)
    if string.sub(data, 1, 8) ~= "\137PNG\r\n\26\n" then error("not a png") end
    local pos = 9
    local width, height, bitDepth, colorType, interlace
    local idat, palette, trns = {}, nil, nil
    while pos + 7 <= #data do
        local len = u32be(data, pos)
        local kind = string.sub(data, pos + 4, pos + 7)
        local body = string.sub(data, pos + 8, pos + 7 + len)
        if kind == "IHDR" then
            width = u32be(body, 1)
            height = u32be(body, 5)
            bitDepth = string.byte(body, 9)
            colorType = string.byte(body, 10)
            interlace = string.byte(body, 13)
        elseif kind == "PLTE" then
            palette = body
        elseif kind == "tRNS" then
            trns = body
        elseif kind == "IDAT" then
            idat[#idat + 1] = body
        elseif kind == "IEND" then
            break
        end
        pos = pos + 12 + len
    end
    if not width or not height then error("missing IHDR") end
    if bitDepth ~= 8 or interlace ~= 0 then error("unsupported png mode") end
    local channels
    if colorType == 0 then channels = 1
    elseif colorType == 2 then channels = 3
    elseif colorType == 3 then channels = 1
    elseif colorType == 4 then channels = 2
    elseif colorType == 6 then channels = 4
    else error("unsupported color type " .. tostring(colorType)) end
    local stride = width * channels
    local rawLen = height * (stride + 1)
    local raw, produced = inflateRaw(table.concat(idat), rawLen)
    if produced < rawLen then error("short inflate") end

    local rgba = buffer.create(width * height * 4)
    local prev = buffer.create(stride)
    local cur = buffer.create(stride)
    for y = 0, height - 1 do
        local base = y * (stride + 1)
        local ft = buffer.readu8(raw, base)
        for i = 0, stride - 1 do
            local v = buffer.readu8(raw, base + 1 + i)
            if ft == 1 then
                local a = i >= channels and buffer.readu8(cur, i - channels) or 0
                v = b32.band(v + a, 255)
            elseif ft == 2 then
                local b = buffer.readu8(prev, i)
                v = b32.band(v + b, 255)
            elseif ft == 3 then
                local a = i >= channels and buffer.readu8(cur, i - channels) or 0
                local b = buffer.readu8(prev, i)
                v = b32.band(v + b32.rshift(a + b, 1), 255)
            elseif ft == 4 then
                local a = i >= channels and buffer.readu8(cur, i - channels) or 0
                local b = buffer.readu8(prev, i)
                local c = i >= channels and buffer.readu8(prev, i - channels) or 0
                local pa = math.abs(b - c)
                local pb = math.abs(a - c)
                local pc = math.abs(a + b - 2 * c)
                local pr
                if pa <= pb and pa <= pc then pr = a
                elseif pb <= pc then pr = b
                else pr = c end
                v = b32.band(v + pr, 255)
            end
            buffer.writeu8(cur, i, v)
        end
        for x = 0, width - 1 do
            local s = x * channels
            local d = (y * width + x) * 4
            local r, g, b, a
            if colorType == 0 then
                r = buffer.readu8(cur, s); g = r; b = r; a = 255
            elseif colorType == 2 then
                r = buffer.readu8(cur, s); g = buffer.readu8(cur, s + 1); b = buffer.readu8(cur, s + 2); a = 255
            elseif colorType == 3 then
                local idx = buffer.readu8(cur, s)
                r = string.byte(palette or "", idx * 3 + 1) or 0
                g = string.byte(palette or "", idx * 3 + 2) or 0
                b = string.byte(palette or "", idx * 3 + 3) or 0
                a = (trns and string.byte(trns, idx + 1)) or 255
            elseif colorType == 4 then
                r = buffer.readu8(cur, s); g = r; b = r; a = buffer.readu8(cur, s + 1)
            else
                r = buffer.readu8(cur, s); g = buffer.readu8(cur, s + 1); b = buffer.readu8(cur, s + 2); a = buffer.readu8(cur, s + 3)
            end
            buffer.writeu8(rgba, d, r)
            buffer.writeu8(rgba, d + 1, g)
            buffer.writeu8(rgba, d + 2, b)
            buffer.writeu8(rgba, d + 3, a)
        end
        local tmp = prev; prev = cur; cur = tmp
    end
    return { width = width, height = height, data = rgba }
end

-- ---------------------------------------------------------------------------
-- PNG encoder (stored-deflate zlib, CRC32, Adler32, RGB8)
-- ---------------------------------------------------------------------------
local crcTable = {}
for n = 0, 255 do
    local c = n
    for _ = 1, 8 do
        if b32.band(c, 1) == 1 then
            c = b32.bxor(0xEDB88320, b32.rshift(c, 1))
        else
            c = b32.rshift(c, 1)
        end
    end
    crcTable[n] = c
end

local function crc32(s)
    local c = 0xFFFFFFFF
    for i = 1, #s do
        local idx = b32.band(b32.bxor(c, string.byte(s, i)), 0xFF)
        c = b32.bxor(crcTable[idx], b32.rshift(c, 8))
    end
    return b32.bxor(c, 0xFFFFFFFF)
end

local function be32(v)
    v = v % 4294967296
    local b1 = math.floor(v / 16777216) % 256
    local b2 = math.floor(v / 65536) % 256
    local b3 = math.floor(v / 256) % 256
    local b4 = v % 256
    return string.char(b1, b2, b3, b4)
end

-- ---------------------------------------------------------------------------
-- HTTP helpers + icon library
-- ---------------------------------------------------------------------------
local function httpGet(url)
    local ok, res = pcall(request, { Url = url, Method = "GET" })
    if ok and type(res) == "table" and res.Success and type(res.Body) == "string" and #res.Body > 0 then
        return res.Body
    end
    return nil
end

local function resolveThumbnails(ids)
    local map = {}
    local pending = {}
    for _, id in ipairs(ids) do pending[id] = true end
    for _ = 1, 6 do
        local list = {}
        for id in pairs(pending) do list[#list + 1] = tostring(id) end
        if #list == 0 then break end
        table.sort(list)
        local url = "https://thumbnails.roblox.com/v1/assets?assetIds=" .. table.concat(list, ",") .. "&size=" .. ICON_SIZE .. "&format=Png"
        local body = httpGet(url)
        if body then
            for obj in body:gmatch("{.-}") do
                local id = tonumber(obj:match('"targetId"%s*:%s*(%d+)'))
                local state = obj:match('"state"%s*:%s*"([^"]+)"')
                local img = obj:match('"imageUrl"%s*:%s*"([^"]+)"')
                if id and img and (state == "Completed" or not state) then
                    map[id] = img
                    pending[id] = nil
                end
            end
        end
        if next(pending) ~= nil then task.wait(0.6) end
    end
    return map
end


local icons = {}
local iconCacheTag = "hive_icon_" .. ICON_SIZE:gsub("x", "_") .. "_"

local function iconCachePath(id)
    return iconCacheTag .. tostring(id) .. ".bin"
end

local function readIconCache(id)
    local okRead, data = pcall(function() return readfile(iconCachePath(id)) end)
    if not okRead or type(data) ~= "string" or #data < 2 then return nil end
    local w, h = string.byte(data, 1, 2)
    if not w or not h or #data ~= 2 + w * h * 4 then return nil end
    return { width = w, height = h, data = buffer.fromstring(string.sub(data, 3)) }
end

local function writeIconCache(id, img)
    if img.width > 255 or img.height > 255 then return end
    pcall(function()
        local raw = buffer.readstring(img.data, 0, img.width * img.height * 4)
        writefile(iconCachePath(id), string.char(img.width, img.height) .. raw)
    end)
end

local function fetchIcon(id, url)
    for attempt = 1, 2 do
        local body = httpGet(url)
        if body then
            local ok, img = pcall(decodePng, body)
            if ok then
                icons[id] = img
                writeIconCache(id, img)
                return true
            else
                warn("[hive] icon decode failed " .. tostring(id) .. ": " .. tostring(img))
            end
        end
        if attempt < 2 then task.wait(0.2) end
    end
    return false
end

local function loadIcons()
    if #allIconIds == 0 then return end
    local queue, failed = {}, {}
    for _, id in ipairs(allIconIds) do
        local cached = readIconCache(id)
        if cached then
            icons[id] = cached
        else
            queue[#queue + 1] = id
        end
    end
    if #queue == 0 then return end

    local urls = resolveThumbnails(queue)
    local pending = {}
    for _, id in ipairs(queue) do
        if urls[id] then
            pending[#pending + 1] = id
        else
            failed[#failed + 1] = id
        end
    end
    queue = pending

    -- Parallel download pool (request yields; workers hide the CDN latency).
    local workers = math.min(8, #queue)
    local cursor = 0
    local finished = 0
    for _ = 1, workers do
        task.spawn(function()
            while true do
                cursor = cursor + 1
                local id = queue[cursor]
                if not id then break end
                if not fetchIcon(id, urls[id]) then
                    failed[#failed + 1] = id
                end
            end
            finished = finished + 1
        end)
    end
    while finished < workers do task.wait(0.03) end

    -- Second sweep for whatever the CDN dropped.
    for _, id in ipairs(failed) do
        local urls2 = resolveThumbnails({ id })
        local url = urls2[id]
        if url then task.wait(0.3) end
        if not url or not fetchIcon(id, url) then
            warn("[hive] icon still missing after retries: " .. tostring(id))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Canvas + drawing
-- ---------------------------------------------------------------------------
local maxCols, maxRows = 0, 0
for _, h in ipairs(hives) do
    if h.cols > maxCols then maxCols = h.cols end
    if h.rows > maxRows then maxRows = h.rows end
end
local GRID_W = (maxCols - 1) * STEP_X + HEX_W
local GRID_H = (maxRows - 1) * STEP_Y + HEX_H + HALF_SHIFT
local PANEL_W = GRID_W + MARGIN_X * 2
local PANEL_H = PANEL_HEADER + GRID_H + PANEL_FOOTER
local hiveCount = #hives
local layoutCols = 1
local layoutRows = 1
local CANVAS_W = OUTER * 2 + PANEL_W + PANEL_GAP + LIST_W
local CANVAS_H = TOP_BAR + OUTER + PANEL_H + OUTER
local canvas = buffer.create(CANVAS_W * CANVAS_H * 3)

local fillRect, fillHex, drawBorder, fillDiamond, fillStar, blendPx, drawIcon, drawText, drawTextOutlined

do
    local W, H = CANVAS_W, CANVAS_H

    function fillRect(x, y, w, h, r, g, b)
        x = math.floor(x); y = math.floor(y)
        w = math.floor(w); h = math.floor(h)
        local x0 = math.max(0, x)
        local y0 = math.max(0, y)
        local x1 = math.min(W, x + w)
        local y1 = math.min(H, y + h)
        if x1 <= x0 or y1 <= y0 then return end
        r = math.max(0, math.min(255, math.floor(r + 0.5)))
        g = math.max(0, math.min(255, math.floor(g + 0.5)))
        b = math.max(0, math.min(255, math.floor(b + 0.5)))
        local len = x1 - x0
        local pattern = buffer.fromstring(string.rep(string.char(r, g, b), len))
        for yy = y0, y1 - 1 do
            buffer.copy(canvas, (yy * W + x0) * 3, pattern, 0, len * 3)
        end
    end

    -- Flat-top stretched hexagon, same proportions as the in-game hive cell.
    function fillHex(cx, cy, w, h, r, g, b, shade)
        local hf = h / 2
        local yTop = math.floor(cy - hf + 0.5)
        local yBot = math.floor(cy + hf + 0.5)
        for yy = yTop, yBot - 1 do
            local dy = yy + 0.5 - cy
            local ad = math.abs(dy)
            if ad <= hf then
                local hw = (w / 4) * (2 - ad / hf)
                local x0 = math.floor(cx - hw + 0.5)
                local x1 = math.floor(cx + hw + 0.5)
                if x1 > x0 then
                    local f = 1
                    if shade then f = 1 - 0.12 * (dy / hf) end
                    fillRect(x0, yy, x1 - x0, 1, r * f, g * f, b * f)
                end
            end
        end
    end

    function drawBorder(x, y, w, h, t, r, g, b)
        fillRect(x, y, w, t, r, g, b)
        fillRect(x, y + h - t, w, t, r, g, b)
        fillRect(x, y, t, h, r, g, b)
        fillRect(x + w - t, y, t, h, r, g, b)
    end

    function fillDiamond(cx, cy, rad, r, g, b)
        for dy = -rad, rad do
            local span = rad - math.abs(dy)
            fillRect(cx - span, cy + dy, span * 2 + 1, 1, r, g, b)
        end
    end

    -- Five-point golden star (scanline polygon fill) for gifted bees.
    function fillStar(cx, cy, outer, inner, r, g, b)
        local verts = {}
        for i = 0, 9 do
            local ang = -math.pi / 2 + i * math.pi / 5
            local rad = (i % 2 == 0) and outer or inner
            verts[#verts + 1] = { x = cx + math.cos(ang) * rad, y = cy + math.sin(ang) * rad }
        end
        local n = #verts
        local yMin = math.floor(cy - outer)
        local yMax = math.ceil(cy + outer)
        for py = yMin, yMax do
            local sy = py + 0.5
            local xs = {}
            for i = 1, n do
                local a = verts[i]
                local bpt = verts[(i % n) + 1]
                if (a.y <= sy and bpt.y > sy) or (bpt.y <= sy and a.y > sy) then
                    local t = (sy - a.y) / (bpt.y - a.y)
                    xs[#xs + 1] = a.x + t * (bpt.x - a.x)
                end
            end
            table.sort(xs)
            for k = 1, #xs - 1, 2 do
                local x0 = math.floor(xs[k] + 0.5)
                local x1 = math.ceil(xs[k + 1] - 0.5)
                if x1 > x0 then fillRect(x0, py, x1 - x0, 1, r, g, b) end
            end
        end
    end

    function blendPx(x, y, r, g, b, a)
        if x < 0 or y < 0 or x >= W or y >= H then return end
        if a >= 0.999 then
            local o = (y * W + x) * 3
            buffer.writeu8(canvas, o, math.min(255, math.floor(r + 0.5)))
            buffer.writeu8(canvas, o + 1, math.min(255, math.floor(g + 0.5)))
            buffer.writeu8(canvas, o + 2, math.min(255, math.floor(b + 0.5)))
            return
        end
        local o = (y * W + x) * 3
        local dr = buffer.readu8(canvas, o)
        local dg = buffer.readu8(canvas, o + 1)
        local db = buffer.readu8(canvas, o + 2)
        buffer.writeu8(canvas, o, math.max(0, math.min(255, math.floor(dr + (r - dr) * a + 0.5))))
        buffer.writeu8(canvas, o + 1, math.max(0, math.min(255, math.floor(dg + (g - dg) * a + 0.5))))
        buffer.writeu8(canvas, o + 2, math.max(0, math.min(255, math.floor(db + (b - db) * a + 0.5))))
    end

    function drawIcon(icon, dx, dy, dw, dh, tint)
        local src, sw, sh = icon.data, icon.width, icon.height
        local tr, tg, tb = tint.r or 1, tint.g or 1, tint.b or 1
        for yy = 0, dh - 1 do
            local sy = math.min(sh - 1, math.floor((yy + 0.5) * sh / dh))
            local rowBase = sy * sw
            for xx = 0, dw - 1 do
                local sx = math.min(sw - 1, math.floor((xx + 0.5) * sw / dw))
                local o = (rowBase + sx) * 4
                local a = buffer.readu8(src, o + 3)
                if a > 0 then
                    local r = buffer.readu8(src, o) * tr
                    local g = buffer.readu8(src, o + 1) * tg
                    local b = buffer.readu8(src, o + 2) * tb
                    blendPx(dx + xx, dy + yy, r, g, b, a / 255)
                end
            end
        end
    end

    local FONT = {
        ["A"] = { 14, 17, 17, 31, 17, 17, 17 },
        ["B"] = { 30, 17, 17, 30, 17, 17, 30 },
        ["C"] = { 14, 17, 16, 16, 16, 17, 14 },
        ["D"] = { 28, 18, 17, 17, 17, 18, 28 },
        ["E"] = { 31, 16, 16, 30, 16, 16, 31 },
        ["F"] = { 31, 16, 16, 30, 16, 16, 16 },
        ["G"] = { 14, 17, 16, 23, 17, 17, 15 },
        ["H"] = { 17, 17, 17, 31, 17, 17, 17 },
        ["I"] = { 14, 4, 4, 4, 4, 4, 14 },
        ["J"] = { 7, 2, 2, 2, 2, 18, 12 },
        ["K"] = { 17, 18, 20, 24, 20, 18, 17 },
        ["L"] = { 16, 16, 16, 16, 16, 16, 31 },
        ["M"] = { 17, 27, 21, 21, 17, 17, 17 },
        ["N"] = { 17, 25, 21, 19, 17, 17, 17 },
        ["O"] = { 14, 17, 17, 17, 17, 17, 14 },
        ["P"] = { 30, 17, 17, 30, 16, 16, 16 },
        ["Q"] = { 14, 17, 17, 17, 21, 18, 13 },
        ["R"] = { 30, 17, 17, 30, 20, 18, 17 },
        ["S"] = { 15, 16, 16, 14, 1, 1, 30 },
        ["T"] = { 31, 4, 4, 4, 4, 4, 4 },
        ["U"] = { 17, 17, 17, 17, 17, 17, 14 },
        ["V"] = { 17, 17, 17, 17, 17, 10, 4 },
        ["W"] = { 17, 17, 17, 21, 21, 21, 10 },
        ["X"] = { 17, 17, 10, 4, 10, 17, 17 },
        ["Y"] = { 17, 17, 10, 4, 4, 4, 4 },
        ["Z"] = { 31, 1, 2, 4, 8, 16, 31 },
        ["0"] = { 14, 17, 19, 21, 25, 17, 14 },
        ["1"] = { 4, 12, 4, 4, 4, 4, 14 },
        ["2"] = { 14, 17, 1, 2, 4, 8, 31 },
        ["3"] = { 31, 2, 4, 2, 1, 17, 14 },
        ["4"] = { 2, 6, 10, 18, 31, 2, 2 },
        ["5"] = { 31, 16, 30, 1, 1, 17, 14 },
        ["6"] = { 6, 8, 16, 30, 17, 17, 14 },
        ["7"] = { 31, 1, 2, 4, 8, 8, 8 },
        ["8"] = { 14, 17, 17, 14, 17, 17, 14 },
        ["9"] = { 14, 17, 17, 15, 1, 2, 12 },
        [" "] = { 0, 0, 0, 0, 0, 0, 0 },
        ["-"] = { 0, 0, 0, 31, 0, 0, 0 },
        ["."] = { 0, 0, 0, 0, 0, 6, 6 },
        [":"] = { 0, 0, 4, 0, 0, 4, 0 },
        ["/"] = { 1, 2, 2, 4, 8, 8, 16 },
        ["|"] = { 4, 4, 4, 4, 4, 4, 4 },
        ["+"] = { 0, 4, 4, 31, 4, 4, 0 },
        ["!"] = { 4, 4, 4, 4, 4, 0, 4 },
        ["#"] = { 10, 10, 31, 10, 31, 10, 10 },
        ["("] = { 2, 4, 8, 8, 8, 4, 2 },
        [")"] = { 8, 4, 2, 2, 2, 4, 8 },
        ["%"] = { 25, 26, 2, 4, 8, 11, 19 },
        ["*"] = { 4, 21, 14, 31, 14, 21, 4 },
    }

    function drawText(x, y, text, scale, r, g, b)
        scale = scale or 2
        text = string.upper(tostring(text))
        local cx = x
        for i = 1, #text do
            local glyph = FONT[string.sub(text, i, i)]
            if glyph then
                for row = 1, 7 do
                    local bitsRow = glyph[row]
                    if bitsRow ~= 0 then
                        for col = 0, 4 do
                            if b32.band(bitsRow, b32.lshift(1, 4 - col)) ~= 0 then
                                fillRect(cx + col * scale, y + (row - 1) * scale, scale, scale, r, g, b)
                            end
                        end
                    end
                end
            end
            cx = cx + 6 * scale
        end
    end

    function drawTextOutlined(x, y, text, scale, r, g, b, or_, og, ob, off)
        off = off or 1
        drawText(x - off, y, text, scale, or_, og, ob)
        drawText(x + off, y, text, scale, or_, og, ob)
        drawText(x, y - off, text, scale, or_, og, ob)
        drawText(x, y + off, text, scale, or_, og, ob)
        drawText(x - off, y - off, text, scale, or_, og, ob)
        drawText(x + off, y - off, text, scale, or_, og, ob)
        drawText(x - off, y + off, text, scale, or_, og, ob)
        drawText(x + off, y + off, text, scale, or_, og, ob)
        drawText(x - math.floor(off / 2), y, text, scale, or_, og, ob)
        drawText(x + math.floor(off / 2), y, text, scale, or_, og, ob)
        drawText(x, y - math.floor(off / 2), text, scale, or_, og, ob)
        drawText(x, y + math.floor(off / 2), text, scale, or_, og, ob)
        drawText(x, y, text, scale, r, g, b)
    end
end

-- ---------------------------------------------------------------------------
-- Render
-- ---------------------------------------------------------------------------
local function drawHivePanel(h, px, py)
    -- panel board
    fillRect(px, py, PANEL_W, PANEL_H, 30, 24, 18)
    drawBorder(px, py, PANEL_W, PANEL_H, 2, 62, 46, 16)
    fillRect(px, py + PANEL_HEADER - 8, PANEL_W, 2, 255, 176, 0)

    local hiveLabel = tostring(h.id):match("(%d+)$") or tostring(h.id)
    local title = "HIVE " .. hiveLabel
    drawText(px + MARGIN_X, py + 12, title, 2, 255, 205, 90)
    local sub = string.format("%d/%d BEES | GIFTED %d | MUT %d",
        h.totalBees, h.totalCells, h.giftedCount, h.mutatedCount)
    drawText(px + MARGIN_X, py + 40, sub, 2, 168, 152, 124)

    local yBase = h.ys[1]
    local gridH = GRID_H
    for ri = h.rows, 1, -1 do
        local yVal = h.ys[ri]
        for ci = 1, h.cols do
            local xVal = h.xs[ci]
            local cx = px + MARGIN_X + (ci - 1) * STEP_X + HEX_W / 2
            local cy = py + PANEL_HEADER + gridH - HEX_H / 2 - (yVal - yBase) * STEP_Y
            if xVal % 2 == 0 then cy = cy - HALF_SHIFT end
            local e = h.lookup[xVal .. ":" .. yVal]

            if not e or not e.occupied then
                fillHex(cx, cy, HEX_W, HEX_H, 78, 60, 12, true)
                fillHex(cx, cy, HEX_W * 0.94, HEX_H * 0.94, 140, 117, 30, true)
                fillHex(cx, cy, HEX_W * 0.78, HEX_H * 0.78, 120, 99, 23, true)
                fillHex(cx, cy, HEX_W * 0.62, HEX_H * 0.62, 134, 112, 29, true)
            else
                local body = e.body or { r = 1, g = 0.78, b = 0.35 }
                local br, bg, bb = body.r * 255, body.g * 255, body.b * 255

                if e.gifted then
                    fillHex(cx, cy, HEX_W, HEX_H, 122, 78, 0, true)
                    fillHex(cx, cy, HEX_W * 0.94, HEX_H * 0.94, 255, 214, 56, true)
                    fillHex(cx, cy, HEX_W * 0.80, HEX_H * 0.80, 255, 176, 0, true)
                    fillHex(cx, cy, HEX_W * 0.73, HEX_H * 0.73, br, bg, bb, true)
                else
                    fillHex(cx, cy, HEX_W, HEX_H, 134, 86, 0, true)
                    fillHex(cx, cy, HEX_W * 0.94, HEX_H * 0.94, 255, 184, 20, true)
                    fillHex(cx, cy, HEX_W * 0.83, HEX_H * 0.83, br * 0.82, bg * 0.82, bb * 0.82, true)
                    fillHex(cx, cy, HEX_W * 0.80, HEX_H * 0.80, br, bg, bb, true)
                end

                -- bee face decal
                local icon = e.icon and icons[e.icon]
                if icon then
                    local face = e.faceTint or { r = 0.12, g = 0.12, b = 0.14 }
                    local isz = FACE_SIZE
                    drawIcon(icon, math.floor(cx - isz / 2), math.floor(cy - isz / 2), isz, isz, face)
                end

                -- level number on the left edge; mutation tint comes from the label
                local lvlText = tostring(math.floor(e.level or 1))
                local lvlR, lvlG, lvlB = 255, 255, 255
                if e.levelColor then
                    lvlR = math.floor(e.levelColor.r * 255 + 0.5)
                    lvlG = math.floor(e.levelColor.g * 255 + 0.5)
                    lvlB = math.floor(e.levelColor.b * 255 + 0.5)
                end
                local lw = (#lvlText * 6 - 1) * LEVEL_SCALE
                local lx = math.floor(cx - HEX_W * 0.35 - lw / 2)
                local ly = math.floor(cy - 7)
                drawTextOutlined(lx, ly, lvlText, LEVEL_SCALE, lvlR, lvlG, lvlB, 46, 28, 0, 2)

                -- beequip icon on the right edge, with a dark halo
                if e.beequipIcon and icons[e.beequipIcon] then
                    local esz = EQUIP_SIZE
                    local ex = math.floor(cx + HEX_W * 0.29 - esz / 2)
                    local ey = math.floor(cy - esz / 2)
                    drawIcon(icons[e.beequipIcon], ex - 1, ey, esz, esz, { r = 0.18, g = 0.12, b = 0.04 })
                    drawIcon(icons[e.beequipIcon], ex + 1, ey, esz, esz, { r = 0.18, g = 0.12, b = 0.04 })
                    drawIcon(icons[e.beequipIcon], ex, ey - 1, esz, esz, { r = 0.18, g = 0.12, b = 0.04 })
                    drawIcon(icons[e.beequipIcon], ex, ey + 1, esz, esz, { r = 0.18, g = 0.12, b = 0.04 })
                    drawIcon(icons[e.beequipIcon], ex, ey, esz, esz, { r = 1, g = 1, b = 1 })
                end

                if e.gifted then
                    local sx = math.floor(cx + HEX_W * 0.22)
                    local sy = math.floor(cy - HEX_H * 0.24)
                    fillStar(sx, sy, 10, 4.4, 120, 66, 0)
                    fillStar(sx, sy, 8, 3.4, 255, 226, 40)
                    fillStar(sx, sy, 4.2, 1.8, 255, 255, 210)
                end
            end
        end
    end
end

local function render()
    for yy = 0, CANVAS_H - 1 do
        local t = yy / CANVAS_H
        fillRect(0, yy, CANVAS_W, 1, 28 - 9 * t, 23 - 8 * t, 19 - 7 * t)
    end

    local h = hives[1]
    local hiveLabel = tostring(h.id):match("(%d+)$") or tostring(h.id)

    -- top bar
    fillRect(0, 0, CANVAS_W, TOP_BAR - 6, 31, 25, 19)
    fillRect(0, TOP_BAR - 8, CANVAS_W, 3, 255, 176, 0)
    drawText(OUTER * 2, 20, string.format("HIVE %s", hiveLabel),
        3, 255, 205, 90)

    local px = OUTER
    local py = TOP_BAR + OUTER
    drawHivePanel(h, px, py)

    -- right-hand bee list: icon, name, count
    local lx = px + PANEL_W + PANEL_GAP
    local ly = py
    fillRect(lx, ly, LIST_W, PANEL_H, 30, 24, 18)
    drawBorder(lx, ly, LIST_W, PANEL_H, 2, 62, 46, 16)
    fillRect(lx, ly + PANEL_HEADER - 8, LIST_W, 2, 255, 176, 0)
    drawText(lx + 16, ly + 12, string.format("BEES - %d TYPES", #beeTypeList), 2, 255, 205, 90)

    local n = #beeTypeList
    local top = ly + PANEL_HEADER
    local avail = PANEL_H - PANEL_HEADER - 8
    local rowH = n > 0 and math.floor(avail / n) or 40
    if rowH > 42 then rowH = 42 end
    if rowH < LIST_ROW_MIN then rowH = LIST_ROW_MIN end
    local iconSz = math.min(30, rowH - 4)
    for i, row in ipairs(beeTypeList) do
        local ry = top + (i - 1) * rowH
        local mid = ry + math.floor(rowH / 2)
        local icon = row.icon and icons[row.icon]
        if icon then
            -- In the list all bee faces render as warm off-white, matching the text.
            drawIcon(icon, lx + 18, mid - math.floor(iconSz / 2), iconSz, iconSz,
                { r = 0.91, g = 0.88, b = 0.81 })
        end
        drawText(lx + 18 + iconSz + 12, mid - 7, row.name, 2, 232, 224, 206)
        -- Two counts: gray = total bees of this type, yellow (right) = gifted among them.
        local cntTotal = "x" .. tostring(row.count)
        local cntGift = "x" .. tostring(row.gifted or 0)
        local cwGift = (#cntGift * 6 - 1) * 2
        local cwTotal = (#cntTotal * 6 - 1) * 2
        local gap = 12
        local gx = lx + LIST_W - 18 - cwGift
        local tx = gx - gap - cwTotal
        drawText(tx, mid - 7, cntTotal, 2, 168, 160, 148)
        drawText(gx, mid - 7, cntGift, 2, 255, 205, 90)
    end
end

local function encodePng(w, h)
    local stride = w * 3
    local rawLen = h * (stride + 1)
    local raw = buffer.create(rawLen)
    local off = 0
    for y = 0, h - 1 do
        buffer.writeu8(raw, off, 0)
        buffer.copy(raw, off + 1, canvas, y * stride, stride)
        off = off + stride + 1
    end

    local a, b = 1, 0
    for i = 0, rawLen - 1 do
        a = (a + buffer.readu8(raw, i)) % 65521
        b = (b + a) % 65521
    end
    local adler = b * 65536 + a

    local parts = { "\120\1" }
    local pos = 0
    while pos < rawLen do
        local len = math.min(65535, rawLen - pos)
        local final = (pos + len >= rawLen) and 1 or 0
        local nlen = b32.bxor(len, 0xFFFF)
        parts[#parts + 1] = string.char(final, len % 256, math.floor(len / 256) % 256,
            nlen % 256, math.floor(nlen / 256) % 256)
        parts[#parts + 1] = buffer.readstring(raw, pos, len)
        pos = pos + len
    end
    parts[#parts + 1] = be32(adler)
    local idat = table.concat(parts)

    local ihdr = be32(w) .. be32(h) .. string.char(8, 2, 0, 0, 0)
    local function chunk(kind, data)
        local body = kind .. data
        return be32(#data) .. body .. be32(crc32(body))
    end
    return "\137PNG\r\n\26\n" .. chunk("IHDR", ihdr) .. chunk("IDAT", idat) .. chunk("IEND", "")
end

-- ---------------------------------------------------------------------------
-- Payload + webhook
-- ---------------------------------------------------------------------------
local function buildEmbed()
    local h = hives[1]
    return {
        allowed_mentions = { parse = {} },
        embeds = {
            {
                title = string.format("Hive %s", tostring(h.id):match("(%d+)$") or h.id),
                color = 16106050,
                image = { url = "attachment://hive.png" },
            },
        },
    }
end

local function upload(png)
    local payloadJson = HttpService:JSONEncode(buildEmbed())
    local boundary = "----HiveBoundary" .. tostring(os.time()) .. tostring(math.random(1000, 9999))
    local body = table.concat({
        "--" .. boundary .. "\r\nContent-Disposition: form-data; name=\"payload_json\"\r\nContent-Type: application/json\r\n\r\n",
        payloadJson,
        "\r\n--" .. boundary .. "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"hive.png\"\r\nContent-Type: image/png\r\n\r\n",
        png,
        "\r\n--" .. boundary .. "--\r\n",
    })

    local ok, res = pcall(request, {
        Url = WEBHOOK_URL .. "?wait=true",
        Method = "POST",
        Body = body,
        Headers = { ["Content-Type"] = "multipart/form-data; boundary=" .. boundary },
    })
    if not ok then
        warn("[hive] webhook request failed: " .. tostring(res))
        return false
    end
    local status = type(res) == "table" and res.StatusCode or -1
    if type(res) == "table" and res.Success then
        local bodyText = tostring(res.Body or "")
        pcall(function() writefile("hive_webhook_response.json", bodyText) end)
        local pngUrl = bodyText:match('"filename":"hive%.png".-"url":"([^"]+)"')
        print(string.format("[hive] uploaded: HTTP %s%s", tostring(status), pngUrl and (" -> " .. pngUrl) or ""))
        return true
    end
    warn(string.format("[hive] webhook rejected: HTTP %s %s", tostring(status),
        type(res) == "table" and tostring(res.Body) or tostring(res)))
    return false
end

-- ---------------------------------------------------------------------------
-- Run
-- ---------------------------------------------------------------------------
for _, h in ipairs(hives) do
    print(string.format("[hive] panel %s owner=%s bees=%d/%d gifted=%d mutated=%d avg=%s buoyant=%d/%d tadpole=%d/%d fuzzy=%d/%d",
        h.id, h.ownerName, h.totalBees, h.totalCells, h.giftedCount, h.mutatedCount, h.avgText,
        h.tracked.Buoyant.gifted, h.tracked.Buoyant.total,
        h.tracked.Tadpole.gifted, h.tracked.Tadpole.total,
        h.tracked.Fuzzy.gifted, h.tracked.Fuzzy.total))
end
print(string.format("[hive] %d/%d hives, canvas %dx%d", hiveCount, totalServerHives, CANVAS_W, CANVAS_H))

local t0 = os.clock()
loadIcons()
local t1 = os.clock()
render()
local t2 = os.clock()
local png = encodePng(CANVAS_W, CANVAS_H)
local t3 = os.clock()
print(string.format("[hive] png %d bytes (%.1f KB) | icons %.2fs render %.2fs encode %.2fs",
    #png, #png / 1024, t1 - t0, t2 - t1, t3 - t2))

pcall(function() writefile("hive_list_webhook.png", png) end)

local okUpload = upload(png)
print(string.format("[hive] upload %.2fs, total %.2fs", os.clock() - t3, os.clock() - t0))
return { ok = okUpload, hives = hiveCount, totalHives = totalServerHives, canvas = { CANVAS_W, CANVAS_H } }
