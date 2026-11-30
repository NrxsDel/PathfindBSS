--[[
    BEE SWARM SIMULATOR
    SPROUT FINDER + HIVE CLAIMING + AUTO SERVER HOPPER
    + SPROUT PRIORITY + IMPROVED AUTO MOVEMENT
    Delta Android

    INCLUDED:
    - Sprout ESP and scanning
    - Field/type filters
    - Persistent field/type/priority settings
    - Hive claiming and ownership verification
    - Automatic and manual server hopping
    - 30-second post-Sprout loot grace period
    - STOP / RESUME automatic hopping
    - Configurable Sprout priority with UP/DOWN controls
    - Pathfinding-first obstacle avoidance to reachable approach points
    - Ground probing for approach points
    - Jump waypoints, blocked-path detection, stuck recovery and replanning

    NOT INCLUDED:
    - Sprout attacking/breaking
    - Loot/token collection
    - Custom ladder climbing
]]

--==================================================
-- SERVICES
--==================================================
local Players = game:GetService("Players")
local StarterGui = game:GetService("StarterGui")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local PathfindingService = game:GetService("PathfindingService")
local VirtualUser = game:GetService("VirtualUser")

-- Each execution gets a run id. Executing the script again (or a queued
-- reload landing twice) makes older runs shut down instead of running
-- duplicate loops, GUIs and ESP at the same time.
local runEnv = _G
if type(getgenv) == "function" then
    local ok, env = pcall(getgenv)
    if ok and type(env) == "table" then runEnv = env end
end
runEnv.__SproutFinderRun = (runEnv.__SproutFinderRun or 0) + 1
local RUN_ID = runEnv.__SproutFinderRun
local function isCurrentRun()
    return runEnv.__SproutFinderRun == RUN_ID
end

local Player = Players.LocalPlayer
local PlaceId = game.PlaceId
local SproutFolder = workspace:WaitForChild("Sprouts")
local Honeycombs = workspace:WaitForChild("Honeycombs")
local ClaimHiveRemote = ReplicatedStorage:WaitForChild("Events"):WaitForChild("ClaimHive")

--==================================================
-- SETTINGS
--==================================================
local REFRESH_RATE = 0.5
local AUTO_HOP_DELAY = 5
local POST_SPROUT_LOOT_TIME = 30
local HIVE_RETRY_DELAY = 5
local HIVE_CONFIRM_TIMEOUT = 6

local MOVEMENT_UPDATE_RATE = 0.25
local PATH_RETRY_DELAY = 1.5
local STUCK_TIMEOUT = 3.5
local TARGET_REACHED_DISTANCE = 10 -- horizontal studs
local WAYPOINT_REACHED_DISTANCE = 4
local TARGET_REPATH_DISTANCE = 6

local AGENT_RADIUS = 2
local AGENT_HEIGHT = 5
local AGENT_CAN_JUMP = true
local AGENT_JUMP_HEIGHT = 8
local AGENT_MAX_SLOPE = 45

local ESP_COLOR = Color3.fromRGB(80, 255, 120)
local SETTINGS_FILE = "SproutFinder_FieldSettings.json"

local SCRIPT_VERSION = "Fix14"   -- shown in the GUI, the console and error lines so you can tell which build is running
local SHOW_PATH_VISUAL = true    -- draw the planned route in the world (also toggled by the PATH VIZ button)

-- After a server hop the script stops unless it is re-run. To have it reload
-- itself automatically, put the raw URL of your script here (needs an executor
-- with queue_on_teleport). Leave "" if you use Delta's auto-execute instead.
local SCRIPT_URL = ""

local STOP_DISTANCE = 3             -- how close (horizontal studs) you want to end up to the Sprout
local MAX_STRAIGHT_DISTANCE = 0   -- walk straight (no pathfinding) when the whole line is clear and shorter than this
local FINAL_APPROACH_DISTANCE = 0 -- within this (horizontal studs) and with a clear line, walk straight at the Sprout

--==================================================
-- VARIABLES
--==================================================
local Tracked = {}
local hopping = false
local autoHoppingEnabled = true
local noSproutSince = os.clock()
local previouslyFound = false
local lootGraceActive = false

local selectedFields = {}
local allFieldsSelected = true
local availableFields = {}
local fieldZones = {}
local selectedTypes = {}
local allTypesSelected = true

local hiveClaimed = false
local hiveClaiming = false
local currentHive = nil
local hiveStatus = "Checking hive ownership..."

local currentTarget = nil
local pathVizFolder = nil -- folder holding the route visuals
local movementEnabled = true
local movementStatus = "Waiting for hive"
local movementGeneration = 0

local sproutTypes = {
    "Sprout", "Rare Sprout", "Epic Sprout", "Legendary Sprout",
    "Supreme Sprout", "Moon Sprout", "Gummy Sprout"
}

-- First item is highest priority.
local priorityOrder = {
    "Gummy Sprout", "Moon Sprout", "Supreme Sprout",
    "Legendary Sprout", "Epic Sprout", "Rare Sprout", "Sprout"
}

--==================================================
-- NOTIFICATIONS / EXECUTOR FILE FUNCTIONS
--==================================================
local function notify(message)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = "Sprout Finder", Text = tostring(message), Duration = 5
        })
    end)
end

local function getExecutorFunction(name)
    local env
    if type(getgenv) == "function" then
        pcall(function() env = getgenv() end)
    end
    if env and type(env[name]) == "function" then return env[name] end
    if type(_G[name]) == "function" then return _G[name] end
    return nil
end

local idledConnection = Player.Idled:Connect(function()
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
    end)
end)

local queueOnTeleportFunction = getExecutorFunction("queue_on_teleport")
    or getExecutorFunction("queueonteleport")
    or (type(queue_on_teleport) == "function" and queue_on_teleport)
    or nil
local reloadWarned = false

local function queueReload()
    if SCRIPT_URL == "" then
        if not reloadWarned then
            reloadWarned = true
            notify("Auto-reload is off. Set SCRIPT_URL, or use Delta's auto-execute.")
        end
        return
    end
    if not queueOnTeleportFunction then
        if not reloadWarned then
            reloadWarned = true
            notify("queue_on_teleport isn't available in this executor.")
        end
        return
    end
    pcall(function()
        queueOnTeleportFunction(string.format(
            'loadstring(game:HttpGet("%s?v=" .. os.time()))()', SCRIPT_URL
        ))
    end)
end

local isfileFunction = getExecutorFunction("isfile")
local readfileFunction = getExecutorFunction("readfile")
local writefileFunction = getExecutorFunction("writefile")

--==================================================
-- FIELD EXCLUSIONS
--==================================================
local excludedFields = {
    bluebrickfield = true, hubfield = true, mixedbrickfield = true,
    redbrickfield = true, whitebrickfield = true, antfield = true
}

local function normalizeFieldName(name)
    return string.lower(name):gsub("[%s_%-]", "")
end

local function isExcludedField(name)
    return excludedFields[normalizeFieldName(name)] == true
end

--==================================================
-- PERSISTENT SETTINGS
--==================================================
local function saveSettings()
    if not writefileFunction then return false end
    local savedFields, savedTypes = {}, {}
    for name, selected in pairs(selectedFields) do
        if selected and not isExcludedField(name) then
            table.insert(savedFields, name)
        end
    end
    for name, selected in pairs(selectedTypes) do
        if selected then table.insert(savedTypes, name) end
    end
    local settings = {
        version = 4,
        allFieldsSelected = allFieldsSelected,
        selectedFields = savedFields,
        allTypesSelected = allTypesSelected,
        selectedTypes = savedTypes,
        priorityOrder = priorityOrder
    }
    local ok, err = pcall(function()
        writefileFunction(SETTINGS_FILE, HttpService:JSONEncode(settings))
    end)
    if not ok then warn("[Sprout Finder] Save failed:", err) end
    return ok
end

local function loadSettings()
    if not isfileFunction or not readfileFunction then return end
    local exists = false
    pcall(function() exists = isfileFunction(SETTINGS_FILE) == true end)
    if not exists then return end

    local ok, settings = pcall(function()
        return HttpService:JSONDecode(readfileFunction(SETTINGS_FILE))
    end)
    if not ok or type(settings) ~= "table" then
        notify("Saved settings could not be loaded.")
        return
    end

    allFieldsSelected = settings.allFieldsSelected ~= false
    allTypesSelected = settings.allTypesSelected ~= false
    table.clear(selectedFields)
    table.clear(selectedTypes)

    if type(settings.selectedFields) == "table" then
        for _, name in ipairs(settings.selectedFields) do
            if type(name) == "string" and not isExcludedField(name) then
                selectedFields[name] = true
            end
        end
    end
    if type(settings.selectedTypes) == "table" then
        for _, name in ipairs(settings.selectedTypes) do
            for _, valid in ipairs(sproutTypes) do
                if name == valid then selectedTypes[name] = true end
            end
        end
    end

    if type(settings.priorityOrder) == "table" then
        local restored, seen = {}, {}
        for _, name in ipairs(settings.priorityOrder) do
            for _, valid in ipairs(sproutTypes) do
                if name == valid and not seen[name] then
                    table.insert(restored, name)
                    seen[name] = true
                end
            end
        end
        for _, name in ipairs(sproutTypes) do
            if not seen[name] then table.insert(restored, name) end
        end
        priorityOrder = restored
    end
    notify("Previous settings restored.")
end

loadSettings()

--==================================================
-- HIVE CLAIMING
--==================================================
local function getHiveOwner(hive)
    local owner = hive and hive:FindFirstChild("Owner")
    if owner and owner:IsA("ObjectValue") then return owner.Value end
    return nil
end

local function getHiveID(hive)
    local id = hive and hive:FindFirstChild("HiveID")
    if id and (id:IsA("IntValue") or id:IsA("NumberValue")) then
        return id.Value
    end
    return nil
end

local function findOwnedHive()
    for _, hive in ipairs(Honeycombs:GetChildren()) do
        if getHiveOwner(hive) == Player then return hive end
    end
    return nil
end

local function findAvailableHive()
    for _, hive in ipairs(Honeycombs:GetChildren()) do
        local owner = hive:FindFirstChild("Owner")
        local id = getHiveID(hive)
        if owner and owner:IsA("ObjectValue") and owner.Value == nil
            and type(id) == "number" then
            return hive, id
        end
    end
    return nil, nil
end

local function updateHiveOwnership()
    local owned = findOwnedHive()
    if owned then
        currentHive = owned
        hiveClaimed = true
        hiveStatus = "Hive claimed: " .. owned.Name
        return true
    end
    currentHive = nil
    hiveClaimed = false
    return false
end

local function claimHive(hive, hiveID)
    if not hive or hiveID == nil then return false end
    if getHiveOwner(hive) ~= nil then return getHiveOwner(hive) == Player end

    hiveStatus = "Claiming " .. hive.Name .. "..."
    notify("Attempting to claim " .. hive.Name .. "...")
    local ok, err = pcall(function() ClaimHiveRemote:FireServer(hiveID) end)
    if not ok then
        warn("[Hive Claim] Remote request failed:", err)
        hiveStatus = "Claim request failed"
        return false
    end

    local started = os.clock()
    while os.clock() - started < HIVE_CONFIRM_TIMEOUT do
        if getHiveOwner(hive) == Player then
            currentHive = hive
            hiveClaimed = true
            hiveStatus = "Hive claimed: " .. hive.Name
            notify("Successfully claimed " .. hive.Name .. "!")
            return true
        end
        local owned = findOwnedHive()
        if owned then
            currentHive = owned
            hiveClaimed = true
            hiveStatus = "Hive claimed: " .. owned.Name
            notify("Hive ownership confirmed!")
            return true
        end
        task.wait(0.25)
    end
    hiveStatus = "Claim not confirmed"
    return false
end

task.spawn(function()
    while isCurrentRun() do
        if updateHiveOwnership() then
            task.wait(2)
        else
            hiveClaiming = true
            local hive, id = findAvailableHive()
            if hive and id then
                hiveStatus = "Available hive found: " .. hive.Name
                claimHive(hive, id)
            else
                hiveStatus = "All hives occupied - waiting"
                task.wait(HIVE_RETRY_DELAY)
            end
            hiveClaiming = false
            if not hiveClaimed then task.wait(HIVE_RETRY_DELAY) end
        end
    end
end)

--==================================================
-- FIELD ZONE DETECTION
--==================================================
local function getZoneBounds(zone)
    if zone:IsA("BasePart") then return zone.CFrame, zone.Size end
    if zone:IsA("Model") then
        local ok, cf, size = pcall(function() return zone:GetBoundingBox() end)
        if ok then return cf, size end
    end

    local minX, minY, minZ = math.huge, math.huge, math.huge
    local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
    local found = false
    for _, part in ipairs(zone:GetDescendants()) do
        if part:IsA("BasePart") then
            found = true
            local half, pos = part.Size / 2, part.Position
            minX = math.min(minX, pos.X - half.X)
            minY = math.min(minY, pos.Y - half.Y)
            minZ = math.min(minZ, pos.Z - half.Z)
            maxX = math.max(maxX, pos.X + half.X)
            maxY = math.max(maxY, pos.Y + half.Y)
            maxZ = math.max(maxZ, pos.Z + half.Z)
        end
    end
    if not found then return nil, nil end
    local center = Vector3.new((minX + maxX)/2, (minY + maxY)/2, (minZ + maxZ)/2)
    local size = Vector3.new(maxX-minX, maxY-minY, maxZ-minZ)
    return CFrame.new(center), size
end

local function loadFieldZones()
    table.clear(availableFields)
    table.clear(fieldZones)
    local folder = workspace:FindFirstChild("FlowerZones") or workspace:WaitForChild("FlowerZones", 15)
    if not folder then notify("FlowerZones folder not found!") return end
    for _, zone in ipairs(folder:GetChildren()) do
        if not isExcludedField(zone.Name) then
            local cf, size = getZoneBounds(zone)
            if cf and size then
                table.insert(availableFields, zone.Name)
                table.insert(fieldZones, {name = zone.Name, cf = cf, size = size})
            end
        end
    end
    table.sort(availableFields)
    notify("Loaded " .. #availableFields .. " fields.")
end

local function getSproutField(position)
    local best, smallest = nil, math.huge
    for _, zone in ipairs(fieldZones) do
        local p = zone.cf:PointToObjectSpace(position)
        local s = zone.size
        if math.abs(p.X) <= s.X/2 + 1 and math.abs(p.Y) <= s.Y/2 + 5
            and math.abs(p.Z) <= s.Z/2 + 1 then
            local volume = s.X * s.Y * s.Z
            if volume < smallest then smallest, best = volume, zone.name end
        end
    end
    return best or "Unknown"
end

local function isFieldSelected(name)
    return allFieldsSelected or selectedFields[name] == true
end

--==================================================
-- SPROUT DETECTION / CLASSIFICATION
--==================================================
local function isSprout(obj)
    return obj:IsA("BasePart") and obj:FindFirstChild("GrowthStep") ~= nil
end

local function getBillboardText(sprout)
    local guiPos = sprout:FindFirstChild("GuiPos")
    local gui = guiPos and guiPos:FindFirstChild("Gui")
    local frame = gui and gui:FindFirstChild("Frame")
    local label = frame and frame:FindFirstChild("TextLabel")
    return label and label.Text or "Unknown"
end

local function getGrowth(sprout)
    local growth = sprout:FindFirstChild("GrowthStep")
    return growth and tostring(growth.Value) or "Unknown"
end

local function getSproutType(sprout)
    local hue, saturation, value = sprout.Color:ToHSV()
    local material = sprout.Material
    local transparency = sprout.Transparency
    local light = sprout:FindFirstChild("PointLight")
    local glowing = material == Enum.Material.Neon or
        (light and light:IsA("PointLight") and light.Enabled)

    if (hue >= 0.88 or hue <= 0.04) and
        (transparency > 0.05 or material == Enum.Material.Glass) then
        return "Gummy Sprout"
    end
    if saturation <= 0.13 and value >= 0.45 and value <= 0.9 then
        return "Rare Sprout"
    end
    if hue >= 0.075 and hue <= 0.17 and saturation >= 0.3 then
        return "Epic Sprout"
    end
    if hue >= 0.38 and hue <= 0.52 and saturation >= 0.2 then
        return "Legendary Sprout"
    end
    if hue >= 0.52 and hue <= 0.69 and saturation >= 0.2 and glowing then
        return "Moon Sprout"
    end
    if hue >= 0.18 and hue <= 0.39 and saturation >= 0.2 then
        return glowing and "Supreme Sprout" or "Sprout"
    end
    return "Unknown"
end

local function isTypeSelected(name)
    return allTypesSelected or selectedTypes[name] == true
end

--==================================================
-- CHARACTER HELPERS
--==================================================
local function getCharacter() return Player.Character end
local function getHumanoid()
    local character = getCharacter()
    return character and character:FindFirstChildOfClass("Humanoid")
end
local function getRoot()
    local character = getCharacter()
    return character and character:FindFirstChild("HumanoidRootPart")
end

local function resetCharacter()
    local humanoid = getHumanoid()
    if humanoid and humanoid.Health > 0 then
        notify("Looting finished! Resetting character...")
        pcall(function() humanoid.Health = 0 end)
        task.wait(1)
    end
end

--==================================================
-- TARGET SELECTION
--==================================================
local function getEligibleSprouts()
    local results = {}
    for _, obj in ipairs(SproutFolder:GetChildren()) do
        if isSprout(obj) then
            local fieldName = getSproutField(obj.Position)
            local typeName = getSproutType(obj)
            if isFieldSelected(fieldName) and isTypeSelected(typeName) then
                table.insert(results, {
                    instance = obj, field = fieldName,
                    type = typeName, position = obj.Position
                })
            end
        end
    end
    return results
end

local function getPriorityIndex(typeName)
    for index, name in ipairs(priorityOrder) do
        if name == typeName then return index end
    end
    return math.huge
end

local function chooseTarget()
    if not updateHiveOwnership() then return nil end
    local root = getRoot()
    if not root then return nil end
    local best, bestPriority, bestDistance = nil, math.huge, math.huge
    local current = nil
    for _, candidate in ipairs(getEligibleSprouts()) do
        local priority = getPriorityIndex(candidate.type)
        local distance = (candidate.position - root.Position).Magnitude
        if candidate.instance == currentTarget then current = candidate end
        if priority < bestPriority or (priority == bestPriority and distance < bestDistance) then
            best, bestPriority, bestDistance = candidate, priority, distance
        end
    end
    -- Stay on the current Sprout unless a strictly higher-priority one
    -- appears. Otherwise two equal Sprouts make the script keep switching
    -- targets (and restarting its route) as "nearest" changes while walking.
    if current and getPriorityIndex(current.type) <= bestPriority then
        return current
    end
    return best
end

--==================================================
-- ESP
--==================================================
local function removeESP(sprout)
    local data = Tracked[sprout]
    if not data then return end
    if data.highlight then data.highlight:Destroy() end
    if data.billboard then data.billboard:Destroy() end
    Tracked[sprout] = nil
end

local function createESP(sprout, fieldName, typeName)
    if Tracked[sprout] or not isSprout(sprout) then return end
    local ok, result = pcall(function()
        local highlight = Instance.new("Highlight")
        highlight.Adornee = sprout
        highlight.FillColor = ESP_COLOR
        highlight.OutlineColor = Color3.new(1, 1, 1)
        highlight.FillTransparency = 0.65
        highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
        highlight.Parent = sprout

        local billboard = Instance.new("BillboardGui")
        billboard.Adornee = sprout
        billboard.Size = UDim2.fromOffset(250, 105)
        billboard.StudsOffset = Vector3.new(0, 4, 0)
        billboard.AlwaysOnTop = true
        billboard.Parent = sprout

        local label = Instance.new("TextLabel")
        label.Size = UDim2.fromScale(1, 1)
        label.BackgroundTransparency = 0.2
        label.BackgroundColor3 = Color3.fromRGB(15, 20, 15)
        label.TextColor3 = Color3.new(1, 1, 1)
        label.TextStrokeTransparency = 0
        label.TextScaled = true
        label.Font = Enum.Font.GothamBold
        label.Parent = billboard

        Tracked[sprout] = {
            highlight = highlight, billboard = billboard, label = label,
            field = fieldName, type = typeName
        }
    end)
    if not ok then warn("[Sprout Finder] ESP error:", result) end
end

local function updateESP(sprout, data)
    if not sprout.Parent then removeESP(sprout) return end
    local root = getRoot()
    local distance = root and (sprout.Position - root.Position).Magnitude or 0
    data.label.Text = data.type .. "\n" .. getBillboardText(sprout) ..
        " | Growth: " .. getGrowth(sprout) .. "\nField: " .. data.field ..
        "\nDistance: " .. string.format("%.1f", distance) .. " studs"
end

local function scan()
    local found = false
    for _, obj in ipairs(SproutFolder:GetChildren()) do
        if isSprout(obj) then
            local fieldName = getSproutField(obj.Position)
            local typeName = getSproutType(obj)
            local matches = isFieldSelected(fieldName) and isTypeSelected(typeName)
            if matches then
                found = true
                if not Tracked[obj] then createESP(obj, fieldName, typeName) end
                local data = Tracked[obj]
                if data then
                    data.field, data.type = fieldName, typeName
                    updateESP(obj, data)
                end
            else
                removeESP(obj)
            end
        end
    end
    for sprout in pairs(Tracked) do
        if not sprout.Parent or not isSprout(sprout) then removeESP(sprout) end
    end
    return found
end

--==================================================
-- PATHFINDING-FIRST MOVEMENT HELPERS
--==================================================
--==================================================
-- ROUTE VISUALISATION
--==================================================
-- Green  = pathfinding route          Cyan   = straight route (shortcut)
-- Red    = final approach             Orange = steering fallback (no path)
-- Yellow dots = jump waypoints        White ball = destination
local VIZ_PATH     = Color3.fromRGB(0, 255, 100)
local VIZ_STRAIGHT = Color3.fromRGB(0, 200, 255)
local VIZ_APPROACH = Color3.fromRGB(255, 70, 70)
local VIZ_STEER    = Color3.fromRGB(255, 150, 0)
local VIZ_JUMP     = Color3.fromRGB(255, 220, 0)
local VIZ_GOAL     = Color3.fromRGB(255, 255, 255)

local function getPathVizFolder()
    if pathVizFolder and pathVizFolder.Parent then
        return pathVizFolder
    end
    local old = workspace:FindFirstChild("SproutFinderPathViz")
    if old then old:Destroy() end
    pathVizFolder = Instance.new("Folder")
    pathVizFolder.Name = "SproutFinderPathViz"
    pathVizFolder.Parent = workspace
    return pathVizFolder
end

local function clearPathViz()
    if pathVizFolder then
        pcall(function() pathVizFolder:ClearAllChildren() end)
    end
end

local function vizPart(size, cframe, color, shape)
    local part = Instance.new("Part")
    part.Anchored = true
    part.CanCollide = false
    part.CanTouch = false
    part.CanQuery = false -- raycasts and queries ignore it
    part.CastShadow = false
    part.Material = Enum.Material.Neon
    part.Color = color
    part.Size = size
    if shape then part.Shape = shape end
    part.CFrame = cframe
    part.Parent = getPathVizFolder()
    return part
end

local function drawLine(a, b, color)
    local delta = b - a
    local length = delta.Magnitude
    if length < 0.2 then return end
    vizPart(Vector3.new(0.3, 0.3, length), CFrame.lookAt(a + delta / 2, b), color)
end

local function drawDot(position, color, size)
    vizPart(Vector3.new(size, size, size), CFrame.new(position), color, Enum.PartType.Ball)
end

-- route: list of {Position, Action}
local function drawRoute(route, color)
    if not SHOW_PATH_VISUAL then return end
    pcall(function()
        clearPathViz()
        local lift = Vector3.new(0, 0.6, 0)
        for index = 1, #route do
            local position = route[index].Position + lift
            if index > 1 then
                drawLine(route[index - 1].Position + lift, position, color)
            end
            local isJump = route[index].Action == Enum.PathWaypointAction.Jump
            drawDot(position, isJump and VIZ_JUMP or color, isJump and 1.2 or 0.8)
        end
        local last = route[#route]
        if last then drawDot(last.Position + lift, VIZ_GOAL, 1.6) end
    end)
end

local function drawSimple(from, to, color)
    if not SHOW_PATH_VISUAL then return end
    pcall(function()
        clearPathViz()
        local lift = Vector3.new(0, 0.6, 0)
        drawLine(from + lift, to + lift, color)
        drawDot(to + lift, VIZ_GOAL, 1.6)
    end)
end

local function stopMovement()
    clearPathViz()
    movementGeneration += 1
    currentTarget = nil
    movementStatus = "Idle"

    local humanoid, root = getHumanoid(), getRoot()
    if humanoid and root then
        pcall(function()
            humanoid:MoveTo(root.Position)
        end)
    end
end

local function targetIsValid(target)
    return target ~= nil and target.Parent == SproutFolder and isSprout(target)
end

local DEBUG_PATHING = true -- prints why pathfinding failed (F9 console / executor output)
local COMPUTE_TIMEOUT = 0.75      -- cap solver time per ComputeAsync (seconds)
local PATH_BUDGET_SECONDS = 2.5   -- total time one planning attempt may spend computing paths

local STRICT_AGENT = {
    AgentRadius = AGENT_RADIUS, AgentHeight = AGENT_HEIGHT,
    AgentCanJump = AGENT_CAN_JUMP, AgentJumpHeight = AGENT_JUMP_HEIGHT,
    AgentMaxSlope = AGENT_MAX_SLOPE,
    WaypointSpacing = 10 -- fewer, longer segments = smoother walking
}
-- Thinner agent: squeezes between flowers, props and tight gaps.
local RELAXED_AGENT = {
    AgentRadius = 1, AgentHeight = 3,
    AgentCanJump = true, AgentJumpHeight = 12, AgentMaxSlope = 70,
    WaypointSpacing = 10
}

local function createPath(settings)
    return PathfindingService:CreatePath(settings or STRICT_AGENT)
end

-- Horizontal (XZ) distance. Sprouts sit above the ground, so a 3D check can
-- stay permanently above the "reached" threshold even when you are standing
-- right next to them.
local function flatDistance(a, b)
    return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
end

-- Raycast filter that ignores every player's character and the Sprouts.
local function makeRayParams(target)
    local ignore = {SproutFolder, target}
    if pathVizFolder then table.insert(ignore, pathVizFolder) end
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr.Character then table.insert(ignore, plr.Character) end
    end
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = ignore
    params.IgnoreWater = true
    params.RespectCanCollide = true
    return params
end

-- Project an approach candidate onto actual collidable ground.
local function projectToGround(position, target, character, referenceY, params)
    params = params or makeRayParams(target)

    -- Start only a short distance above the Sprout/player instead of 80 studs
    -- up, otherwise the ray lands on tree canopies, roofs and decorations.
    local origin = Vector3.new(position.X, referenceY + 20, position.Z)
    local result = workspace:Raycast(origin, Vector3.new(0, -120, 0), params)
    if not result then return nil end
    if math.abs(result.Position.Y - referenceY) > 30 then return nil end

    local root = character and character:FindFirstChild("HumanoidRootPart")
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    if not root or not humanoid then return nil end

    local rootHeight = humanoid.HipHeight + root.Size.Y / 2
    return result.Position + Vector3.new(0, rootHeight + 0.15, 0)
end

-- Approach points: the ground under the Sprout first, then rings around it.
-- All radii are inside TARGET_REACHED_DISTANCE so arriving always counts.
local function getApproachPositions(targetPosition, rootPosition)
    local candidates = {targetPosition}
    local radii = {4, 8}

    for index = 0, 7 do
        local angle = (math.pi * 2 * index) / 8
        local direction = Vector3.new(math.cos(angle), 0, math.sin(angle))
        for _, radius in ipairs(radii) do
            table.insert(candidates, targetPosition + direction * radius)
        end
    end

    table.sort(candidates, function(a, b)
        return flatDistance(a, rootPosition) < flatDistance(b, rootPosition)
    end)
    return candidates
end

local function computePath(startPosition, endPosition, settings)
    local path = createPath(settings)
    -- Path.CalculationSecondsTimeout is mentioned by community docs but I could not
    -- confirm it in Roblox's own reference, so set it defensively.
    pcall(function()
        path.CalculationSecondsTimeout = COMPUTE_TIMEOUT
    end)
    local ok, err = pcall(function()
        path:ComputeAsync(startPosition, endPosition)
    end)

    if not ok then
        return nil, "ComputeError"
    end
    if path.Status ~= Enum.PathStatus.Success then
        return nil, (tostring(path.Status):gsub("Enum%.PathStatus%.", ""))
    end

    local waypoints = path:GetWaypoints()
    if #waypoints < 2 then
        return nil, "TooFewWaypoints"
    end

    return path, nil
end

local MAX_PATH_ATTEMPTS = 6
local RELAXED_ATTEMPTS = 3
local CHUNK_DISTANCE = 30
local BEST_OF_PATHS = 3        -- compare up to this many valid routes
local GOOD_ENOUGH_RATIO = 1.35 -- ...but stop at once if a route is this close to a straight line

local function pathLength(waypoints)
    local length = 0
    for index = 2, #waypoints do
        length += (waypoints[index].Position - waypoints[index - 1].Position).Magnitude
    end
    return length
end

local function findApproachPath(root, target, failedGoals)
    local character = getCharacter()
    if not character then
        return nil, nil, "Character unavailable"
    end

    -- Roblox docs: compute paths while grounded (a mid-jump start is unreliable).
    local humanoid = getHumanoid()
    local waited = 0
    while humanoid and humanoid.FloorMaterial == Enum.Material.Air and waited < 2 do
        task.wait(0.05)
        waited += 0.05
    end
    if not root.Parent then
        return nil, nil, "Character unavailable"
    end

    local startedAt = os.clock()
    local function overBudget()
        return os.clock() - startedAt > PATH_BUDGET_SECONDS
    end

    local params = makeRayParams(target)
    local referenceY = math.max(target.Position.Y, root.Position.Y)
    local candidates = getApproachPositions(target.Position, root.Position)
    local straight = math.max(flatDistance(root.Position, target.Position), 6)

    local tally = {}
    local function record(label)
        tally[label] = (tally[label] or 0) + 1
    end

    local grounded = {}

    local function failure(reason)
        if DEBUG_PATHING then
            local parts = {}
            for label, count in pairs(tally) do
                table.insert(parts, label .. " x" .. count)
            end
            warn(string.format(
                "[Sprout Path " .. SCRIPT_VERSION .. "] FAILED (%s) | root=%s target=%s dist=%.0f streaming=%s groundedCandidates=%d | %s",
                tostring(reason), tostring(root.Position), tostring(target.Position),
                (target.Position - root.Position).Magnitude,
                tostring(workspace.StreamingEnabled), #grounded,
                table.concat(parts, ", ")
            ))
        end
        return nil, nil, reason
    end

    local best, bestWaypoints, bestCost, bestGoal = nil, nil, math.huge, nil
    local successes = 0

    -- 1) strict agent
    for index = 1, #candidates do
        if #grounded >= MAX_PATH_ATTEMPTS then break end
        if overBudget() then return failure("Timeout") end
        local g = projectToGround(candidates[index], target, character, referenceY, params)
        if g then
            local skip = false
            for _, bad in ipairs(failedGoals or {}) do
                if flatDistance(g, bad) < 6 then skip = true break end
            end
            if not skip then
                table.insert(grounded, g)
                if not targetIsValid(target) then
                    return nil, nil, "Target disappeared"
                end
                local path, err = computePath(root.Position, g, STRICT_AGENT)
                if path then
                    local waypoints = path:GetWaypoints()
                    local cost = pathLength(waypoints)
                    successes += 1
                    if cost < bestCost then
                        best, bestWaypoints, bestCost, bestGoal = path, waypoints, cost, g
                    end
                    if successes >= BEST_OF_PATHS or bestCost <= straight * GOOD_ENOUGH_RATIO then
                        break
                    end
                else
                    record("strict:" .. tostring(err))
                end
            end
        end
    end
    if best then
        return best, bestWaypoints, nil, bestGoal
    end

    -- 2) thin agent
    for index = 1, math.min(RELAXED_ATTEMPTS, #grounded) do
        if overBudget() then return failure("Timeout") end
        if not targetIsValid(target) then
            return nil, nil, "Target disappeared"
        end
        local path, err = computePath(root.Position, grounded[index], RELAXED_AGENT)
        if path then
            return path, path:GetWaypoints(), nil, grounded[index]
        end
        record("thin:" .. tostring(err))
    end

    local passes = {
        {"strict", STRICT_AGENT},
        {"thin", RELAXED_AGENT},
    }

    -- 3) Long routes sometimes fail outright: path to an intermediate point
    --    30 studs toward the Sprout. Reaching it triggers a fresh replan.
    local offset = target.Position - root.Position
    local flat = Vector3.new(offset.X, 0, offset.Z)
    if flat.Magnitude > CHUNK_DISTANCE + 10 then
        local stepPoint = root.Position + flat.Unit * CHUNK_DISTANCE
        local stepGround = projectToGround(stepPoint, target, character, root.Position.Y, params)
        if stepGround then
            for _, pass in ipairs(passes) do
                if overBudget() then return failure("Timeout") end
                local path, err = computePath(root.Position, stepGround, pass[2])
                if path then
                    return path, path:GetWaypoints(), nil, nil
                end
                record("chunk-" .. pass[1] .. ":" .. tostring(err))
            end
        else
            record("chunk:NoGround")
        end
    end

    -- 4) Alternate start/goal heights.
    local feetOffset = Vector3.new(0, 2.5, 0)
    local starts = {
        {"root", root.Position},
        {"feet", root.Position - feetOffset},
    }
    local goals = {
        {"sprout", target.Position},
        {"sproutAtRootY", Vector3.new(target.Position.X, root.Position.Y, target.Position.Z)},
    }
    if grounded[1] then
        table.insert(goals, {"groundFeet", grounded[1] - Vector3.new(0, 3, 0)})
    end
    for _, s in ipairs(starts) do
        for _, g in ipairs(goals) do
            if overBudget() then return failure("Timeout") end
            if not targetIsValid(target) then
                return nil, nil, "Target disappeared"
            end
            local path, err = computePath(s[2], g[2], RELAXED_AGENT)
            if path then
                if DEBUG_PATHING then
                    print("[Sprout Path] recovered via start=" .. s[1] .. " goal=" .. g[1])
                end
                return path, path:GetWaypoints(), nil, g[2]
            end
            record("alt-" .. s[1] .. "/" .. g[1] .. ":" .. tostring(err))
        end
    end

    -- 5) Probe: route a short 12-stud hop and replan from there.
    local probeResult = "skipped"
    if flat.Magnitude > TARGET_REACHED_DISTANCE and not overBudget() then
        local probeGround = projectToGround(
            root.Position + flat.Unit * 12, target, character, root.Position.Y, params
        )
        if probeGround then
            local path, err = computePath(root.Position, probeGround, RELAXED_AGENT)
            if path then
                if DEBUG_PATHING then
                    print("[Sprout Path] using 12-stud hop route")
                end
                return path, path:GetWaypoints(), nil, nil
            end
            probeResult = tostring(err)
        else
            probeResult = "NoGround"
        end
    end
    record("probe12:" .. probeResult)

    if #grounded == 0 then record("NoGround(all candidates)") end
    return failure((#grounded == 0) and "NoGround" or "NoPath")
end

-- True when you can walk straight at the Sprout: nothing solid in the way at
-- knee/head height, and continuous ground (no gap or cliff) along the line.
local function hasClearLine(root, target, params)
    params = params or makeRayParams(target)
    local from = root.Position
    local goal = Vector3.new(target.Position.X, from.Y, target.Position.Z)
    local delta = goal - from

    for _, height in ipairs({-1.5, 1.5}) do
        if workspace:Raycast(from + Vector3.new(0, height, 0), delta, params) then
            return false
        end
    end

    local feetY = from.Y - 3
    for _, fraction in ipairs({0.33, 0.66, 1}) do
        local point = from + delta * fraction
        local ground = workspace:Raycast(
            Vector3.new(point.X, from.Y + 2, point.Z), Vector3.new(0, -12, 0), params
        )
        if not ground or math.abs(ground.Position.Y - feetY) > 5 then
            return false
        end
    end
    return true
end

-- Last few studs: head straight for the Sprout instead of following path
-- waypoints (which can swing sideways around the approach point).
local function finalApproach(humanoid, root, target, generation)
    local params = makeRayParams(target)
    local started = os.clock()
    local lastPosition, lastProgress = root.Position, started

    while os.clock() - started < 6 do
        if generation ~= movementGeneration then return false, "Cancelled" end
        if not root.Parent or humanoid.Health <= 0 then return false, "Character unavailable" end
        if not targetIsValid(target) then return false, "Target lost" end
        if flatDistance(root.Position, target.Position) <= STOP_DISTANCE then
            return true
        end
        if not hasClearLine(root, target, params) then return false, "Line blocked" end

        humanoid:MoveTo(Vector3.new(target.Position.X, root.Position.Y, target.Position.Z))

        local now = os.clock()
        if (root.Position - lastPosition).Magnitude >= 1 then
            lastPosition, lastProgress = root.Position, now
        elseif now - lastProgress >= 2.5 then
            return false, "No progress"
        elseif now - lastProgress >= 1 then
            humanoid.Jump = true
        end
        task.wait(0.05)
    end
    return false, "Final approach timeout"
end

local SMOOTH_PATHS = true       -- shortcut straight across open ground instead of hugging every corner
local MAX_SMOOTH_LOOKAHEAD = 8
local DEJUMP_MAX_RISE = 1.0        -- jump waypoints with a rise this small (and flat ground) become plain walking
local CLEARANCE_DISTANCE = 3       -- keep waypoints at least this far from walls
local MAX_NUDGE = 2.5              -- never move a waypoint further than this
local STRAIGHT_STEP = 4            -- studs between ground samples on a straight route
local STRAIGHT_MAX_STEP = 2.5      -- biggest ground height change allowed between samples

local NUDGE_DIRECTIONS = {}
for index = 0, 7 do
    local angle = index * math.pi / 4
    table.insert(NUDGE_DIRECTIONS, Vector3.new(math.cos(angle), 0, math.sin(angle)))
end

-- Is a straight walk between two path points safe? Checks knee and head height
-- on the centre line and both sides of the agent, plus continuous ground.
local function segmentClear(a, b, params, groundTolerance)
    groundTolerance = groundTolerance or 2.5
    local flat = Vector3.new(b.X - a.X, 0, b.Z - a.Z)
    local length = flat.Magnitude
    if length < 0.5 then return true end

    local direction = flat / length
    local side = Vector3.new(-direction.Z, 0, direction.X)
    local delta = b - a

    for _, lateral in ipairs({-1.5, 0, 1.5}) do
        for _, height in ipairs({1.2, 3.5}) do
            local offset = side * lateral + Vector3.new(0, height, 0)
            if workspace:Raycast(a + offset, delta, params) then
                return false
            end
        end
    end

    local steps = math.max(1, math.floor(length / 4))
    for step = 1, steps do
        local point = a:Lerp(b, step / steps)
        local ground = workspace:Raycast(
            point + Vector3.new(0, 3, 0), Vector3.new(0, -9, 0), params
        )
        if not ground or math.abs(ground.Position.Y - point.Y) > groundTolerance then
            return false
        end
    end
    return true
end

-- Can you walk in a straight line from `from` to `to` (e.g. the whole way to
-- the Sprout)? Ground is sampled every few studs and must be continuous (no
-- gaps, cliffs or big steps), and nothing solid may block knee/head height on
-- the centre line or either side of the agent. When this is true, pathfinding
-- is skipped entirely, which removes the planning delay and any detours.
local function straightRouteClear(from, to, params)
    local flat = Vector3.new(to.X - from.X, 0, to.Z - from.Z)
    local length = flat.Magnitude
    if length > MAX_STRAIGHT_DISTANCE then return false end
    if length < 1 then return true end

    local direction = flat / length
    local side = Vector3.new(-direction.Z, 0, direction.X)

    local startGround = workspace:Raycast(
        from + Vector3.new(0, 1, 0), Vector3.new(0, -10, 0), params
    )
    if not startGround then return false end

    local previous = startGround.Position
    local steps = math.max(1, math.ceil(length / STRAIGHT_STEP))

    for step = 1, steps do
        local point = from + flat * (step / steps)
        local ground = workspace:Raycast(
            Vector3.new(point.X, previous.Y + 4, point.Z), Vector3.new(0, -10, 0), params
        )
        if not ground then return false end
        if math.abs(ground.Position.Y - previous.Y) > STRAIGHT_MAX_STEP then return false end

        local delta = ground.Position - previous
        for _, lateral in ipairs({-1.5, 0, 1.5}) do
            for _, height in ipairs({1.2, 3.5}) do
                local offset = side * lateral + Vector3.new(0, height, 0)
                if workspace:Raycast(previous + offset, delta, params) then
                    return false
                end
            end
        end
        previous = ground.Position
    end
    return true
end

-- Returns a plain list of {Position, Action, Index}. Index is the waypoint's
-- position in the original path.
--  * Jump waypoints over flat, continuous ground (tiny steps) become walking.
--  * Roblox paths often zig-zag around navmesh corners; waypoints that a
--    straight, obstacle-free walk can skip are removed. It never skips
--    across a (real) jump.
local function smoothWaypoints(waypoints, params)
    local count = #waypoints
    local route = {}

    local actions = {}
    for index = 1, count do
        local action = waypoints[index].Action
        if action == Enum.PathWaypointAction.Jump and index > 1 then
            local previous = waypoints[index - 1].Position
            local current = waypoints[index].Position
            if current.Y - previous.Y <= DEJUMP_MAX_RISE and
                segmentClear(previous, current, params, 0.8) then
                action = Enum.PathWaypointAction.Walk
            end
        end
        actions[index] = action
    end

    local function add(index)
        table.insert(route, {
            Position = waypoints[index].Position,
            Action = actions[index],
            Index = index,
        })
    end

    add(1)
    local i = 1
    while i < count do
        local nextIndex = i + 1
        if SMOOTH_PATHS then
            local limit = math.min(count, i + MAX_SMOOTH_LOOKAHEAD)
            for k = i + 1, limit do
                if actions[k] == Enum.PathWaypointAction.Jump then
                    limit = k - 1
                    break
                end
            end
            for j = limit, i + 2, -1 do
                if segmentClear(waypoints[i].Position, waypoints[j].Position, params) then
                    nextIndex = j
                    break
                end
            end
        end
        add(nextIndex)
        i = nextIndex
    end
    return route
end

-- Roblox sometimes places waypoints hard against walls, so a character with
-- width clips corners and gets stuck. Push each middle waypoint away from nearby
-- walls (never far, and only onto ground at about the same height).
local function nudgeRoute(route, params)
    for index = 2, #route - 1 do
        local waypoint = route[index]
        if waypoint.Action ~= Enum.PathWaypointAction.Jump then
            local push = Vector3.zero
            local origin = waypoint.Position + Vector3.new(0, 1.5, 0)

            for _, direction in ipairs(NUDGE_DIRECTIONS) do
                local hit = workspace:Raycast(origin, direction * CLEARANCE_DISTANCE, params)
                -- only steep surfaces count as walls (gentle slopes are walkable)
                if hit and math.abs(hit.Normal.Y) < 0.5 then
                    push -= direction * (CLEARANCE_DISTANCE - hit.Distance)
                end
            end

            local magnitude = push.Magnitude
            if magnitude > 0.2 then
                if magnitude > MAX_NUDGE then
                    push = push.Unit * MAX_NUDGE
                end
                local candidate = waypoint.Position + push
                local ground = workspace:Raycast(
                    candidate + Vector3.new(0, 3, 0), Vector3.new(0, -8, 0), params
                )
                if ground and math.abs(ground.Position.Y - waypoint.Position.Y) <= 1.5 then
                    waypoint.Position = Vector3.new(candidate.X, ground.Position.Y, candidate.Z)
                end
            end
        end
    end
    return route
end

-- Walk a route without stopping at each waypoint:
--  * MoveTo is re-issued every frame, and a waypoint counts as reached when
--    you are within a speed-scaled radius OR have already gone past it;
--  * low obstacles that the navmesh ignores are hopped over;
--  * stalls escalate: jump, then sidestep + jump, then give up (replan).
--    (Path.Blocked is deliberately NOT used: it is widely reported as
--    unreliable and misfires on jumps and drops.)
-- It also hands control back when a clear straight line to the Sprout
-- appears ("Straight" / "Near").
-- state: {index, isStraight?, verify?(position)->bool, noStraightUntil?}
-- Returns true, "Reached" | "Near" | "Straight" | "End"   or   false, reason
local function followRoute(humanoid, root, route, generation, target, state)
    local params = makeRayParams(target)
    local index = 2
    local lastPosition, lastProgress = root.Position, os.clock()
    local stuckTier, sideSign = 0, 1
    local lastLineCheck, lastHopCheck, lastStraightCheck, lastVerify = 0, 0, 0, 0

    local function aim(newIndex)
        index = newIndex
        state.index = newIndex
        local waypoint = route[newIndex]
        if waypoint and waypoint.Action == Enum.PathWaypointAction.Jump then
            humanoid.Jump = true
            pcall(function()
                humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
            end)
        end
    end
    aim(2)

    while index <= #route do
        if generation ~= movementGeneration then return false, "Cancelled" end
        if not root.Parent or humanoid.Health <= 0 then return false, "Character unavailable" end
        if not targetIsValid(target) then return false, "Target lost" end

        local now = os.clock()
        local position = root.Position
        local toTarget = flatDistance(position, target.Position)

        if toTarget <= TARGET_REACHED_DISTANCE then
            return true, "Reached"
        end
        if toTarget <= FINAL_APPROACH_DISTANCE and now - lastLineCheck >= 0.15 then
            lastLineCheck = now
            if hasClearLine(root, target, params) then
                return true, "Near"
            end
        end

        -- straight-route guard (used when this IS a straight route)
        if state.verify and now - lastVerify >= 0.5 then
            lastVerify = now
            if not state.verify(position) then
                return false, "Line blocked"
            end
        end

        -- a clear straight line to the Sprout appeared: skip the rest of the path
        if not state.isStraight and now >= (state.noStraightUntil or 0) and
            toTarget > FINAL_APPROACH_DISTANCE and toTarget <= MAX_STRAIGHT_DISTANCE and
            now - lastStraightCheck >= 0.6 then
            lastStraightCheck = now
            if straightRouteClear(position, target.Position, params) then
                return true, "Straight"
            end
        end

        local waypoint = route[index]
        local speed = math.max(humanoid.WalkSpeed, 8)
        local reach = math.max(WAYPOINT_REACHED_DISTANCE, speed * 0.12)
        local waypointFlat = flatDistance(position, waypoint.Position)
        local reached = waypointFlat <= reach and
            math.abs(position.Y - waypoint.Position.Y) <= 8

        if not reached then
            -- already gone past it along the segment? (fast movement / corner cutting)
            local previous = route[index - 1].Position
            local segment = Vector3.new(
                waypoint.Position.X - previous.X, 0, waypoint.Position.Z - previous.Z
            )
            local segmentLength = segment.Magnitude
            if segmentLength > 1 then
                local along = Vector3.new(position.X - previous.X, 0, position.Z - previous.Z)
                    :Dot(segment / segmentLength)
                reached = along >= segmentLength and waypointFlat <= 12
            end
        end

        if reached then
            lastPosition, lastProgress, stuckTier = position, now, 0
            if index == #route then
                return true, "End"
            end
            aim(index + 1)
        else
            humanoid:MoveTo(waypoint.Position)

            -- hop over low obstacles (knee-height blocked, head-height clear)
            if now - lastHopCheck >= 0.15 and humanoid.FloorMaterial ~= Enum.Material.Air then
                lastHopCheck = now
                local toward = Vector3.new(
                    waypoint.Position.X - position.X, 0, waypoint.Position.Z - position.Z
                )
                if toward.Magnitude > 0.5 then
                    local probe = toward.Unit * 3
                    local low = workspace:Raycast(position + Vector3.new(0, -1.5, 0), probe, params)
                    local high = workspace:Raycast(position + Vector3.new(0, 1.5, 0), probe, params)
                    if low and not high then
                        humanoid.Jump = true
                    end
                end
            end

            -- stall recovery
            if (position - lastPosition).Magnitude >= 1 then
                lastPosition, lastProgress, stuckTier = position, now, 0
            else
                local stalled = now - lastProgress
                if stalled >= 2.2 then
                    return false, "Stuck at waypoint"
                elseif stalled >= 1.2 and stuckTier < 2 then
                    stuckTier = 2
                    local toward = Vector3.new(
                        waypoint.Position.X - position.X, 0, waypoint.Position.Z - position.Z
                    )
                    if toward.Magnitude > 0.1 then
                        local direction = toward.Unit
                        local side = Vector3.new(-direction.Z, 0, direction.X) * sideSign
                        sideSign = -sideSign
                        humanoid.Jump = true
                        humanoid:MoveTo(position + side * 6 + direction * 2)
                        task.wait(0.4)
                    end
                elseif stalled >= 0.6 and stuckTier < 1 then
                    stuckTier = 1
                    humanoid.Jump = true
                end
            end
        end

        task.wait()
    end

    return true, "End"
end

-- Fallback when PathfindingService cannot produce a route. Instead of
-- walking blindly in a straight line it probes the way ahead with raycasts,
-- steers around walls/props and jumps over low obstacles.
--
-- Anti-wobble design: a detour direction is COMMITTED to for a short time
-- (so the character doesn't flip back toward the obstacle every tick), the
-- straight line must be clear with some side clearance before it is resumed,
-- and the heading is smoothed instead of snapping between directions.
local STEER_PROBE_LENGTH = 8
local STEER_SIDE_PROBE_LENGTH = 5
local STEER_SIDE_ANGLE = 25
local STEER_ANGLES = {0, 30, 60, 90, 120, 150}
local STEER_COMMIT_TIME = 0.9
local STEER_SIDE_MEMORY = 2.0
local STEER_SMOOTHING = 0.35

local function directWalk(humanoid, root, target, generation)
    local ignore = {SproutFolder, target}
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr.Character then table.insert(ignore, plr.Character) end
    end
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = ignore
    params.IgnoreWater = true
    params.RespectCanCollide = true

    local function rotate(vector, degrees)
        return CFrame.Angles(0, math.rad(degrees), 0):VectorToWorldSpace(vector)
    end

    local function hit(direction, height, length)
        return workspace:Raycast(
            root.Position + Vector3.new(0, height, 0),
            direction * length, params
        ) ~= nil
    end

    -- low = knee-height ray, high = head-height ray
    local function lane(direction)
        return hit(direction, -1.5, STEER_PROBE_LENGTH),
               hit(direction, 1.5, STEER_PROBE_LENGTH)
    end

    -- Clear ahead AND a little to each side, so we don't graze corners.
    local function laneClear(direction)
        local low, high = lane(direction)
        if low or high then return false end
        if hit(rotate(direction, STEER_SIDE_ANGLE), 0, STEER_SIDE_PROBE_LENGTH) then return false end
        if hit(rotate(direction, -STEER_SIDE_ANGLE), 0, STEER_SIDE_PROBE_LENGTH) then return false end
        return true
    end

    local started = os.clock()
    local lastPosition, lastProgress = root.Position, started
    local commitDirection, commitUntil = nil, 0
    local preferredSide, preferredUntil = nil, 0
    local heading = nil

    while os.clock() - started < 10 do
        if generation ~= movementGeneration then return false, "Cancelled" end
        if not root.Parent or humanoid.Health <= 0 then return false, "Character unavailable" end
        if not targetIsValid(target) then return false, "Target lost" end
        if flatDistance(root.Position, target.Position) <= TARGET_REACHED_DISTANCE then
            return true
        end

        local now = os.clock()
        local toTarget = target.Position - root.Position
        toTarget = Vector3.new(toTarget.X, 0, toTarget.Z).Unit
        heading = heading or toTarget
        if preferredSide and now > preferredUntil then preferredSide = nil end

        local desired
        if commitDirection and now < commitUntil then
            desired = commitDirection -- keep the detour; no flip-flopping
        else
            commitDirection = nil
            local jumpNow = false

            for _, degrees in ipairs(STEER_ANGLES) do
                local sides
                if degrees == 0 then
                    sides = {1}
                elseif preferredSide then
                    sides = {preferredSide, -preferredSide}
                else
                    sides = {1, -1}
                end

                for _, side in ipairs(sides) do
                    local direction = rotate(toTarget, degrees * side)
                    if laneClear(direction) then
                        desired = direction
                        if degrees ~= 0 then
                            commitDirection = direction
                            commitUntil = now + STEER_COMMIT_TIME
                            preferredSide = side
                            preferredUntil = now + STEER_SIDE_MEMORY
                        end
                        break
                    end
                    if degrees == 0 then
                        local low, high = lane(direction)
                        if low and not high then
                            desired, jumpNow = direction, true -- low obstacle
                            break
                        end
                    end
                end
                if desired then break end
            end

            if not desired then
                -- boxed in: back away along the preferred side
                local side = preferredSide or 1
                desired = rotate(toTarget, 150 * side)
                commitDirection, commitUntil = desired, now + STEER_COMMIT_TIME
                preferredSide, preferredUntil = side, now + STEER_SIDE_MEMORY
            end
            if jumpNow then humanoid.Jump = true end
        end

        -- Smooth the heading rather than snapping to the new direction.
        heading = heading * (1 - STEER_SMOOTHING) + desired * STEER_SMOOTHING
        heading = heading.Magnitude > 0.1 and heading.Unit or desired
        humanoid:MoveTo(root.Position + heading * 12)

        if (root.Position - lastPosition).Magnitude >= 1 then
            lastPosition, lastProgress = root.Position, now
        elseif now - lastProgress >= 0.8 then
            humanoid.Jump = true
            local side = -(preferredSide or 1)
            preferredSide, preferredUntil = side, now + STEER_SIDE_MEMORY
            commitDirection = rotate(toTarget, 90 * side)
            commitUntil = now + 1.2
            lastProgress = now
        end

        task.wait(0.1)
    end
    return false, "Steering timeout"
end

--==================================================
-- PATHFINDING-FIRST MOVEMENT CONTROLLER
--==================================================
local function startMovingTo(target)
    if not targetIsValid(target) then return end
    if not updateHiveOwnership() then
        movementStatus = "Waiting for hive"
        return
    end
    if currentTarget == target then return end

    movementGeneration += 1
    local generation = movementGeneration
    currentTarget = target
    movementStatus = "Calculating path"

    task.spawn(function()
        local ok, err = xpcall(function()
            local failedGoals = {}        -- approach points that got us stuck
            local stuckStreak = 0         -- consecutive stuck routes
            local approachCooldownUntil = 0
            local straightCooldownUntil = 0

            while generation == movementGeneration do
                if not updateHiveOwnership() then
                    movementStatus = "Waiting for hive"
                    break
                end

                local humanoid, root = getHumanoid(), getRoot()
                if not humanoid or not root or humanoid.Health <= 0 then
                    movementStatus = "Waiting for character"
                    break
                end

                if not targetIsValid(target) then
                    movementStatus = "Target lost"
                    break
                end

                local flat = flatDistance(root.Position, target.Position)
                if flat <= STOP_DISTANCE then
                    humanoid:MoveTo(root.Position)
                    movementStatus = "Reached target"
                    break
                end

                local rayParams = makeRayParams(target)
                local handled = false

                -- Last stretch: walk straight at the Sprout when the way is clear.
                if flat <= FINAL_APPROACH_DISTANCE and
                    os.clock() >= approachCooldownUntil and
                    hasClearLine(root, target, rayParams) then
                    movementStatus = "Final approach"
                    drawSimple(root.Position, target.Position, VIZ_APPROACH)
                    local arrived = finalApproach(humanoid, root, target, generation)
                    if generation ~= movementGeneration then break end
                    if arrived then
                        humanoid:MoveTo(root.Position)
                        movementStatus = "Reached target"
                        break
                    end
                    approachCooldownUntil = os.clock() + 4
                    handled = true
                end

                if not handled then
                    -- Close enough: the straight approach wasn't possible (blocked
                    -- line) or stalled, so accept being near the Sprout.
                    if flat <= TARGET_REACHED_DISTANCE then
                        humanoid:MoveTo(root.Position)
                        movementStatus = "Reached target"
                        break
                    end

                    -- Whole line clear? Skip pathfinding entirely.
                    if flat > FINAL_APPROACH_DISTANCE and
                        flat <= MAX_STRAIGHT_DISTANCE and
                        os.clock() >= straightCooldownUntil then
                        if straightRouteClear(root.Position, target.Position, rayParams) then
                            movementStatus = "Walking straight"
                            local route = {
                                {Position = root.Position, Action = Enum.PathWaypointAction.Walk, Index = 1},
                                {Position = target.Position, Action = Enum.PathWaypointAction.Walk, Index = 2},
                            }
                            drawRoute(route, VIZ_STRAIGHT)
                            local state = {
                                index = 2,
                                isStraight = true,
                                verify = function(position)
                                    return straightRouteClear(position, target.Position, rayParams)
                                end,
                            }
                            local followed = followRoute(humanoid, root, route, generation, target, state)
                            if generation ~= movementGeneration then break end
                            if not followed then
                                straightCooldownUntil = os.clock() + 6
                            end
                            handled = true
                        else
                            straightCooldownUntil = os.clock() + 1.5
                        end
                    end
                end

                if not handled then
                    movementStatus = "Calculating path"
                    local path, waypoints, pathError, goal = findApproachPath(root, target, failedGoals)
                    if generation ~= movementGeneration then break end
                    if not targetIsValid(target) then
                        movementStatus = "Target lost"
                        break
                    end

                    if not path then
                        table.clear(failedGoals) -- retry every approach point next time
                        movementStatus = "No route (" .. tostring(pathError) .. "), steering around obstacles"
                        drawSimple(root.Position, target.Position, VIZ_STEER)
                        local walked = directWalk(humanoid, root, target, generation)
                        if generation ~= movementGeneration then break end
                        if not walked then task.wait(PATH_RETRY_DELAY) end
                    else
                        local route = nudgeRoute(smoothWaypoints(waypoints, rayParams), rayParams)
                        drawRoute(route, VIZ_PATH)
                        local state = {index = 2, noStraightUntil = straightCooldownUntil}

                        movementStatus = "Following path"
                        local followed, reason = followRoute(
                            humanoid, root, route, generation, target, state
                        )
                        if generation ~= movementGeneration then break end

                        if not followed then
                            movementStatus = "Replanning: " .. tostring(reason)

                            if reason == "Stuck at waypoint" then
                                stuckStreak += 1
                                if goal then
                                    table.insert(failedGoals, goal)
                                    if #failedGoals > 6 then table.remove(failedGoals, 1) end
                                end

                                -- The same route keeps failing: sidestep the obstacle
                                -- with the raycast steering walk, then replan.
                                if stuckStreak >= 2 then
                                    stuckStreak = 0
                                    movementStatus = "Stuck - steering around obstacle"
                                    drawSimple(root.Position, target.Position, VIZ_STEER)
                                    directWalk(humanoid, root, target, generation)
                                    if generation ~= movementGeneration then break end
                                end
                            end
                        else
                            stuckStreak = 0
                        end
                    end
                end

                task.wait(0.05)
            end
        end, debug.traceback)

        if generation == movementGeneration then clearPathViz() end

        if not ok then
            warn("[Sprout Movement] " .. tostring(err))
            if generation == movementGeneration then
                movementStatus = "Movement error"
                task.wait(2) -- cooldown: currentTarget stays set, so no instant restart
            end
        end

        if generation == movementGeneration then
            if movementStatus == "Reached target" and targetIsValid(target) then
                currentTarget = target
            else
                currentTarget = nil
                if movementStatus ~= "Waiting for hive" and
                    movementStatus ~= "Waiting for character" and
                    movementStatus ~= "Target lost" and
                    movementStatus ~= "Movement error" then
                    movementStatus = "Idle"
                end
            end
        end
    end)
end

--==================================================
-- TARGET SELECTION LOOP
--==================================================
task.spawn(function()
    while isCurrentRun() do
        if movementEnabled and updateHiveOwnership() then
            local targetData = chooseTarget()
            if targetData then
                if currentTarget ~= targetData.instance then
                    startMovingTo(targetData.instance)
                elseif movementStatus == "Reached target" then
                    local root = getRoot()
                    if root and flatDistance(root.Position, targetData.instance.Position) > TARGET_REACHED_DISTANCE then
                        currentTarget = nil
                        startMovingTo(targetData.instance)
                    end
                end
            else
                if currentTarget then stopMovement() end
                movementStatus = "No eligible Sprout"
            end
        else
            if currentTarget then stopMovement() end
            movementStatus = "Waiting for hive"
        end
        task.wait(MOVEMENT_UPDATE_RATE)
    end
end)

--==================================================
-- HTTP SERVER SEARCH
--==================================================
local function getServers()
    local url = "https://games.roblox.com/v1/games/" .. PlaceId ..
        "/servers/Public?sortOrder=Asc&limit=100"
    local requestFunction =
        (typeof(request) == "function" and request) or
        (typeof(http_request) == "function" and http_request) or
        (typeof(syn) == "table" and typeof(syn.request) == "function" and syn.request) or
        (typeof(fluxus) == "table" and typeof(fluxus.request) == "function" and fluxus.request)

    local body
    if requestFunction then
        local response = requestFunction({Url = url, Method = "GET"})
        if not response then error("HTTP request returned no response") end
        local status = response.StatusCode or response.Status
        if status and tonumber(status) ~= 200 then error("HTTP status: " .. tostring(status)) end
        body = response.Body or response.body
    elseif typeof(game.HttpGet) == "function" then
        body = game:HttpGet(url)
    else
        error("No supported HTTP request method found")
    end
    if type(body) ~= "string" or body == "" then error("Empty server-list response") end
    local decoded = HttpService:JSONDecode(body)
    if type(decoded) ~= "table" or type(decoded.data) ~= "table" then
        error("Invalid server-list response")
    end
    return decoded.data
end

--==================================================
-- SERVER HOP
--==================================================
local function hopToRandomServer(force, resetAfterLoot)
    if hopping then return end
    if not force and not updateHiveOwnership() then
        notify("Waiting for a hive before automatic hopping.")
        return
    end
    if not force and not autoHoppingEnabled then return end
    if not force and scan() then
        noSproutSince = os.clock()
        lootGraceActive = false
        return
    end

    hopping = true
    notify("Searching for a random server...")
    task.spawn(function()
        local ok, servers = pcall(getServers)
        if not ok then
            notify("Server search failed: " .. tostring(servers))
            hopping = false
            noSproutSince = os.clock()
            return
        end
        if not force and not autoHoppingEnabled then
            hopping = false
            notify("Automatic hopping stopped.")
            return
        end

        local candidates = {}
        for _, server in ipairs(servers) do
            if server.id and server.id ~= game.JobId and server.playing and
                server.maxPlayers and server.playing < server.maxPlayers then
                table.insert(candidates, server)
            end
        end
        if #candidates == 0 then
            notify("No available servers found.")
            hopping = false
            noSproutSince = os.clock()
            return
        end

        local targetServer = candidates[math.random(1, #candidates)]
        if resetAfterLoot then
            if not force and not autoHoppingEnabled then hopping = false return end
            if scan() then
                hopping = false
                noSproutSince = os.clock()
                lootGraceActive = false
                return
            end
            resetCharacter()
        end
        if not force and not autoHoppingEnabled then
            hopping = false
            notify("Automatic hopping stopped.")
            return
        end

        notify("Joining random server...")
        queueReload()
        local teleportOK, teleportError = pcall(function()
            TeleportService:TeleportToPlaceInstance(PlaceId, targetServer.id, Player)
        end)
        if not teleportOK then
            notify("Teleport failed: " .. tostring(teleportError))
            hopping = false
            noSproutSince = os.clock()
        end
    end)
end

--==================================================
-- GUI SETUP
--==================================================
local oldGui = CoreGui:FindFirstChild("SproutFinderControls")
if oldGui then oldGui:Destroy() end

local previousGui = CoreGui:FindFirstChild("SproutFinderControls")
if previousGui then previousGui:Destroy() end

local screen = Instance.new("ScreenGui")
screen.Name = "SproutFinderControls"
screen.ResetOnSpawn = false
screen.Parent = CoreGui

local function addCorner(object, radius)
    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, radius or 8)
    corner.Parent = object
end

local function makeButton(parent, name, text, size, position, color)
    local button = Instance.new("TextButton")
    button.Name = name
    button.Size = size
    button.Position = position
    button.BackgroundColor3 = color or Color3.fromRGB(35, 120, 65)
    button.TextColor3 = Color3.new(1, 1, 1)
    button.Text = text
    button.TextSize = 14
    button.Font = Enum.Font.GothamBold
    button.Parent = parent
    addCorner(button, 8)
    return button
end

local hopButton = makeButton(screen, "FindRandomServer", "HOP NOW",
    UDim2.fromOffset(190, 42), UDim2.new(1, -12, 0, 12))
hopButton.AnchorPoint = Vector2.new(1, 0)

local timerLabel = Instance.new("TextLabel")
timerLabel.Name = "AutoHopTimer"
timerLabel.Size = UDim2.fromOffset(190, 38)
timerLabel.AnchorPoint = Vector2.new(1, 0)
timerLabel.Position = UDim2.new(1, -12, 0, 60)
timerLabel.BackgroundColor3 = Color3.fromRGB(20, 25, 20)
timerLabel.BackgroundTransparency = 0.1
timerLabel.TextColor3 = Color3.fromRGB(130, 255, 150)
timerLabel.TextSize = 13
timerLabel.Font = Enum.Font.GothamBold
timerLabel.Text = "CHECKING HIVE..."
timerLabel.Parent = screen
addCorner(timerLabel, 8)

local movementLabel = Instance.new("TextLabel")
movementLabel.Name = "MovementStatus"
movementLabel.Size = UDim2.fromOffset(190, 34)
movementLabel.AnchorPoint = Vector2.new(1, 0)
movementLabel.Position = UDim2.new(1, -12, 0, 102)
movementLabel.BackgroundColor3 = Color3.fromRGB(20, 25, 20)
movementLabel.BackgroundTransparency = 0.1
movementLabel.TextColor3 = Color3.fromRGB(150, 210, 255)
movementLabel.TextSize = 12
movementLabel.Font = Enum.Font.GothamBold
movementLabel.Text = "MOVEMENT: IDLE"
movementLabel.Parent = screen
addCorner(movementLabel, 8)

local stopButton = makeButton(screen, "StopButton", "STOP",
    UDim2.fromOffset(112, 42), UDim2.new(1, -244, 0, 144), Color3.fromRGB(160, 55, 55))
local menuButton = makeButton(screen, "MenuButton", "MENU",
    UDim2.fromOffset(112, 42), UDim2.new(1, -124, 0, 144), Color3.fromRGB(45, 80, 145))

local versionLabel = Instance.new("TextLabel")
versionLabel.Name = "BuildVersion"
versionLabel.Size = UDim2.fromOffset(190, 24)
versionLabel.AnchorPoint = Vector2.new(1, 0)
versionLabel.Position = UDim2.new(1, -12, 0, 192)
versionLabel.BackgroundColor3 = Color3.fromRGB(20, 25, 20)
versionLabel.BackgroundTransparency = 0.1
versionLabel.TextColor3 = Color3.fromRGB(255, 220, 120)
versionLabel.TextSize = 12
versionLabel.Font = Enum.Font.GothamBold
versionLabel.Text = "BUILD: " .. SCRIPT_VERSION
versionLabel.Parent = screen
addCorner(versionLabel, 8)

local pathVizButton = makeButton(screen, "PathVizToggle",
    "PATH VIZ: " .. (SHOW_PATH_VISUAL and "ON" or "OFF"),
    UDim2.fromOffset(190, 30), UDim2.new(1, -12, 0, 220), Color3.fromRGB(45, 110, 90))
pathVizButton.AnchorPoint = Vector2.new(1, 0)
pathVizButton.TextSize = 12
pathVizButton.MouseButton1Click:Connect(function()
    SHOW_PATH_VISUAL = not SHOW_PATH_VISUAL
    pathVizButton.Text = "PATH VIZ: " .. (SHOW_PATH_VISUAL and "ON" or "OFF")
    if not SHOW_PATH_VISUAL then clearPathViz() end
end)

--==================================================
-- SETTINGS MENU
--==================================================
local menu = Instance.new("Frame")
menu.Name = "SproutSettingsMenu"
menu.Size = UDim2.new(0.9, 0, 0, 460)
menu.Position = UDim2.fromScale(0.5, 0.5)
menu.AnchorPoint = Vector2.new(0.5, 0.5)
menu.BackgroundColor3 = Color3.fromRGB(24, 28, 35)
menu.Visible = false
menu.Parent = screen
addCorner(menu, 12)

local menuTitle = Instance.new("TextLabel")
menuTitle.Size = UDim2.new(1, -20, 0, 35)
menuTitle.Position = UDim2.fromOffset(10, 8)
menuTitle.BackgroundTransparency = 1
menuTitle.Text = "SPROUT FINDER SETTINGS  |  " .. SCRIPT_VERSION
menuTitle.TextColor3 = Color3.new(1, 1, 1)
menuTitle.Font = Enum.Font.GothamBold
menuTitle.TextSize = 17
menuTitle.Parent = menu

local fieldTab = makeButton(menu, "FieldsTab", "FIELDS",
    UDim2.new(0.31, -5, 0, 36), UDim2.new(0, 10, 0, 48), Color3.fromRGB(45, 110, 70))
local typeTab = makeButton(menu, "TypesTab", "TYPES",
    UDim2.new(0.31, -5, 0, 36), UDim2.new(0.345, 0, 0, 48), Color3.fromRGB(75, 65, 105))
local priorityTab = makeButton(menu, "PriorityTab", "PRIORITY",
    UDim2.new(0.31, -5, 0, 36), UDim2.new(0.69, -5, 0, 48), Color3.fromRGB(100, 75, 45))
local allButton = makeButton(menu, "SelectAll", "ALL FIELDS",
    UDim2.new(0.48, 0, 0, 34), UDim2.new(0, 10, 0, 92), Color3.fromRGB(35, 120, 65))
local closeButton = makeButton(menu, "CloseMenu", "CLOSE",
    UDim2.new(0.48, 0, 0, 34), UDim2.new(0.52, -10, 0, 92), Color3.fromRGB(130, 55, 55))

local selectionList = Instance.new("ScrollingFrame")
selectionList.Name = "SelectionList"
selectionList.Size = UDim2.new(1, -20, 1, -145)
selectionList.Position = UDim2.fromOffset(10, 135)
selectionList.BackgroundColor3 = Color3.fromRGB(17, 20, 26)
selectionList.BorderSizePixel = 0
selectionList.ScrollBarThickness = 5
selectionList.CanvasSize = UDim2.new(0, 0, 0, 0)
selectionList.Parent = menu
addCorner(selectionList, 8)

local listLayout = Instance.new("UIGridLayout")
listLayout.CellSize = UDim2.new(0.5, -6, 0, 38)
listLayout.CellPadding = UDim2.fromOffset(6, 6)
listLayout.SortOrder = Enum.SortOrder.LayoutOrder
listLayout.Parent = selectionList
listLayout:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function()
    selectionList.CanvasSize = UDim2.new(0, 0, 0, listLayout.AbsoluteContentSize.Y + 8)
end)

local activeTab = "FIELDS"
local fieldRows, typeRows, priorityRows = {}, {}, {}

local function clearRows()
    for _, child in ipairs(selectionList:GetChildren()) do
        if child ~= listLayout then child:Destroy() end
    end
    table.clear(fieldRows)
    table.clear(typeRows)
    table.clear(priorityRows)
end

local function updateMenuButtons()
    fieldTab.BackgroundColor3 = activeTab == "FIELDS" and Color3.fromRGB(45,110,70) or Color3.fromRGB(55,55,70)
    typeTab.BackgroundColor3 = activeTab == "TYPES" and Color3.fromRGB(100,70,130) or Color3.fromRGB(55,55,70)
    priorityTab.BackgroundColor3 = activeTab == "PRIORITY" and Color3.fromRGB(140,95,45) or Color3.fromRGB(65,55,45)
    allButton.Visible = activeTab ~= "PRIORITY"
    allButton.Text = activeTab == "FIELDS" and "ALL FIELDS" or "ALL TYPES"
    listLayout.CellSize = activeTab == "PRIORITY"
        and UDim2.new(1, -8, 0, 42)
        or UDim2.new(0.5, -6, 0, 38)
end

local function updateFieldRows()
    for name, row in pairs(fieldRows) do
        local checked = allFieldsSelected or selectedFields[name]
        row.Text = (checked and "[✓] " or "[ ] ") .. name
        row.BackgroundColor3 = checked and Color3.fromRGB(40,105,65) or Color3.fromRGB(45,50,60)
    end
end

local function updateTypeRows()
    for name, row in pairs(typeRows) do
        local checked = allTypesSelected or selectedTypes[name]
        row.Text = (checked and "[✓] " or "[ ] ") .. name
        row.BackgroundColor3 = checked and Color3.fromRGB(100,65,130) or Color3.fromRGB(45,50,60)
    end
end

local function rebuildFieldList()
    clearRows()
    for index, name in ipairs(availableFields) do
        local row = Instance.new("TextButton")
        row.Name = "Field_" .. index
        row.LayoutOrder = index
        row.BackgroundColor3 = Color3.fromRGB(45,50,60)
        row.TextColor3 = Color3.new(1,1,1)
        row.TextSize = 12
        row.Font = Enum.Font.Gotham
        row.TextXAlignment = Enum.TextXAlignment.Left
        row.Parent = selectionList
        addCorner(row, 6)
        row.Activated:Connect(function()
            if allFieldsSelected then
                allFieldsSelected = false
                for _, fieldName in ipairs(availableFields) do selectedFields[fieldName] = true end
            end
            selectedFields[name] = not selectedFields[name]
            updateFieldRows()
            saveSettings()
            noSproutSince, previouslyFound, lootGraceActive = os.clock(), false, false
        end)
        fieldRows[name] = row
    end
    updateFieldRows()
end

local function rebuildTypeList()
    clearRows()
    for index, name in ipairs(sproutTypes) do
        local row = Instance.new("TextButton")
        row.Name = "Type_" .. index
        row.LayoutOrder = index
        row.BackgroundColor3 = Color3.fromRGB(45,50,60)
        row.TextColor3 = Color3.new(1,1,1)
        row.TextSize = 13
        row.Font = Enum.Font.Gotham
        row.TextXAlignment = Enum.TextXAlignment.Left
        row.Parent = selectionList
        addCorner(row, 6)
        row.Activated:Connect(function()
            if allTypesSelected then
                allTypesSelected = false
                for _, typeName in ipairs(sproutTypes) do selectedTypes[typeName] = true end
            end
            selectedTypes[name] = not selectedTypes[name]
            updateTypeRows()
            saveSettings()
            noSproutSince, previouslyFound, lootGraceActive = os.clock(), false, false
        end)
        typeRows[name] = row
    end
    updateTypeRows()
end

local function rebuildPriorityList()
    clearRows()
    for index, name in ipairs(priorityOrder) do
        local row = Instance.new("Frame")
        row.Name = "Priority_" .. index
        row.LayoutOrder = index
        row.BackgroundColor3 = Color3.fromRGB(65,55,43)
        row.Parent = selectionList
        addCorner(row, 6)

        local label = Instance.new("TextLabel")
        label.BackgroundTransparency = 1
        label.Position = UDim2.fromOffset(8, 0)
        label.Size = UDim2.new(1, -104, 1, 0)
        label.Font = Enum.Font.GothamBold
        label.TextSize = 12
        label.TextColor3 = Color3.new(1,1,1)
        label.TextXAlignment = Enum.TextXAlignment.Left
        label.Text = string.format("%d. %s", index, name)
        label.Parent = row

        local up = makeButton(row, "MoveUp", "▲", UDim2.fromOffset(38,30), UDim2.new(1,-88,0.5,-15), Color3.fromRGB(45,110,70))
        local down = makeButton(row, "MoveDown", "▼", UDim2.fromOffset(38,30), UDim2.new(1,-44,0.5,-15), Color3.fromRGB(130,85,40))
        up.TextSize, down.TextSize = 15, 15

        local function movePriority(delta)
            local currentIndex
            for i, typeName in ipairs(priorityOrder) do
                if typeName == name then currentIndex = i break end
            end
            if not currentIndex then return end
            local newIndex = currentIndex + delta
            if newIndex < 1 or newIndex > #priorityOrder then return end
            priorityOrder[currentIndex], priorityOrder[newIndex] = priorityOrder[newIndex], priorityOrder[currentIndex]
            saveSettings()
            rebuildPriorityList()
        end
        up.Activated:Connect(function() movePriority(-1) end)
        down.Activated:Connect(function() movePriority(1) end)
        priorityRows[name] = row
    end
end

local function showTab(tabName)
    activeTab = tabName
    clearRows()
    updateMenuButtons()
    if activeTab == "FIELDS" then
        rebuildFieldList()
    elseif activeTab == "TYPES" then
        rebuildTypeList()
    else
        rebuildPriorityList()
    end
end

fieldTab.Activated:Connect(function() showTab("FIELDS") end)
typeTab.Activated:Connect(function() showTab("TYPES") end)
priorityTab.Activated:Connect(function() showTab("PRIORITY") end)

allButton.Activated:Connect(function()
    if activeTab == "FIELDS" then
        allFieldsSelected = true
        table.clear(selectedFields)
        updateFieldRows()
    elseif activeTab == "TYPES" then
        allTypesSelected = true
        table.clear(selectedTypes)
        updateTypeRows()
    end
    saveSettings()
    noSproutSince, previouslyFound, lootGraceActive = os.clock(), false, false
end)

menuButton.Activated:Connect(function()
    menu.Visible = not menu.Visible
    if menu.Visible then showTab(activeTab) end
end)
closeButton.Activated:Connect(function() menu.Visible = false end)

--==================================================
-- STOP / RESUME, MANUAL HOP, TELEPORT FAILURES
--==================================================
local function updateStopButton()
    if autoHoppingEnabled then
        stopButton.Text = "STOP"
        stopButton.BackgroundColor3 = Color3.fromRGB(160,55,55)
    else
        stopButton.Text = "RESUME"
        stopButton.BackgroundColor3 = Color3.fromRGB(35,125,65)
    end
end

stopButton.Activated:Connect(function()
    autoHoppingEnabled = not autoHoppingEnabled
    noSproutSince = os.clock()
    lootGraceActive = false
    local ok, found = pcall(scan)
    previouslyFound = ok and found or false
    updateStopButton()
    notify(autoHoppingEnabled and "Automatic server hopping resumed." or "Automatic hopping stopped. ESP remains active.")
end)

hopButton.Activated:Connect(function() hopToRandomServer(true, false) end)

TeleportService.TeleportInitFailed:Connect(function(player, result, errorMessage)
    if player == Player then
        hopping = false
        noSproutSince = os.clock()
        notify("Teleport failed: " .. tostring(errorMessage))
    end
end)

--==================================================
-- INITIALIZE
--==================================================
loadFieldZones()
showTab("FIELDS")
updateStopButton()
print("[Sprout Finder] build " .. SCRIPT_VERSION .. " loaded")
notify("Sprout Finder " .. SCRIPT_VERSION .. " loaded. Checking hive ownership...")

--==================================================
-- AUTOMATIC SERVER HOP LOOP
--==================================================
task.spawn(function()
    noSproutSince = os.clock()
    while isCurrentRun() do
        local ok, found = pcall(scan)
        if ok then
            local ownsHive = updateHiveOwnership()
            if not ownsHive then
                timerLabel.Text = hiveStatus
                previouslyFound = found
                noSproutSince = os.clock()
                lootGraceActive = false
            elseif not autoHoppingEnabled then
                previouslyFound = found
                noSproutSince = os.clock()
                lootGraceActive = false
                timerLabel.Text = "AUTO HOP: STOPPED"
            else
                if found then
                    noSproutSince = os.clock()
                    lootGraceActive = false
                elseif previouslyFound then
                    noSproutSince = os.clock()
                    lootGraceActive = true
                    notify("Matching Sprout disappeared! 30 seconds to loot.")
                end
                previouslyFound = found

                if found then
                    timerLabel.Text = "SPROUT FOUND - STAYING"
                elseif hopping then
                    timerLabel.Text = "JOINING SERVER..."
                else
                    local waitTime = lootGraceActive and POST_SPROUT_LOOT_TIME or AUTO_HOP_DELAY
                    local elapsed = os.clock() - noSproutSince
                    local remaining = math.max(0, math.ceil(waitTime - elapsed))
                    timerLabel.Text = (lootGraceActive and "LOOT TIME: " or "NEXT HOP: ") .. remaining .. "s"
                    if remaining <= 0 then
                        local shouldReset = lootGraceActive
                        lootGraceActive = false
                        hopToRandomServer(false, shouldReset)
                    end
                end
            end
        else
            timerLabel.Text = "SCANNER ERROR"
            warn("[Sprout Finder] Scan error:", found)
        end
        movementLabel.Text = "MOVEMENT: " .. movementStatus
        task.wait(REFRESH_RATE)
    end

    -- A newer execution took over: tear this run down.
    movementGeneration += 1
    for sprout in pairs(Tracked) do removeESP(sprout) end
    pcall(function() idledConnection:Disconnect() end)
    pcall(function() if pathVizFolder then pathVizFolder:Destroy() end end)
    pcall(function() screen:Destroy() end)
end)

notify("Sprout Finder initialized!")
