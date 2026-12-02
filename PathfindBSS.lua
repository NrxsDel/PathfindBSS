--[[
    Bee Swarm Simulator — Autonomous Pathfinding Trainer
    Stage 1: Foundation

    Implements:
      - Adaptive movement profile from Humanoid + observed jumps
      - Single-owner JumpController with explicit states
      - Bounded episodes with exactly one typed outcome
      - Two strategies: DirectApproach and PathfindingStrict
      - Single Heartbeat follower (no per-pass recursion)
      - Executed distance, duration, jump accounting, trace
      - Reliable reset + respawn verification
      - Minimal on-screen status panel
      - Public API: SetField, SetTarget, SetTimeLimit, Start, Stop

    Not yet implemented (roadmap):
      - Persistence (Stage 7)
      - Strategy bank / learning / exploration (Stage 6)
      - Train vs evaluation loop separation (Stage 5/6)
      - Best-route persistence across sessions (Stage 5/6)
      - Additional strategies, approach samplers, recovery
      - Spatial obstacle memory

    Do NOT copy architecture from SproutFinder Fix41. This file is
    independent. If a design question comes up that Fix41 "solved", the
    answer is in the inspection report, not the old source.
]]

--==================================================
-- SERVICES
--==================================================
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local StarterGui = game:GetService("StarterGui")
local CoreGui = game:GetService("CoreGui")

local Player = Players.LocalPlayer

--==================================================
-- ROOT
--==================================================
local Trainer = {
    Config = {},
    Util = {},
    Cancel = {},
    Movement = {},
    Outcome = {},
    Route = {},
    Jump = {},
    Follower = {},
    Strategies = {},
    Episode = {},
    UI = {},
    State = {
        running = false,
        attempt = 0,
        lastResult = nil,
        best = nil,
        log = {},
        trainCancel = nil,
    },
}

--==================================================
-- CONFIG
--==================================================
Trainer.Config = {
    -- Destination
    FieldName = nil,           -- e.g. "Clover Field"; nil = must set TargetPosition
    TargetPosition = nil,      -- Vector3; overrides FieldName if set

    -- Episode budgets
    AttemptTimeLimit = 45,     -- seconds; hard clock per episode
    MaxAttempts = 0,           -- 0 = unlimited
    CooldownBetweenAttempts = 1.5,
    RespawnTimeout = 15,       -- seconds to wait for respawn

    -- Follower
    HeartbeatHz = 20,
    WaypointReachedRadius = 4,
    WaypointReachedVertical = 6,
    StallTimeout = 4,          -- seconds without progress before abort
    StallProgressEpsilon = 0.35, -- studs of waypoint-distance improvement needed
    TraceSampleDistance = 1.5, -- studs between recorded trace points

    -- Jump
    JumpApproachDistance = 8,  -- request a jump within this distance of a Jump waypoint
    JumpConfirmTimeout = 1.5,  -- seconds airborne before abort
    JumpAirborneGrace = 0.4,   -- seconds allowed before we expect airborne state

    -- Movement profile
    MovementRefreshInterval = 0.5,

    -- Strategies enabled for Stage 1
    EnableDirectApproach = true,
    EnablePathfinding = true,
    ForceStrategy = nil,       -- "DirectApproach" | "PathfindingStrict" | nil (alternate)

    -- Pathfinding
    AgentRadius = 2,
    AgentHeight = 5,
    AgentCanJump = true,
    WaypointSpacing = 8,

    -- Diagnostics
    Verbose = true,
}

--==================================================
-- CANCEL TOKEN
--==================================================
function Trainer.Cancel.new()
    local t = { cancelled = false }
    function t:Cancel() self.cancelled = true end
    function t:IsCancelled() return self.cancelled end
    return t
end

--==================================================
-- UTIL
--==================================================
function Trainer.Util.getCharacter() return Player.Character end
function Trainer.Util.getHumanoid()
    local c = Player.Character
    return c and c:FindFirstChildOfClass("Humanoid")
end
function Trainer.Util.getRoot()
    local c = Player.Character
    return c and c:FindFirstChild("HumanoidRootPart")
end

function Trainer.Util.log(...)
    if not Trainer.Config.Verbose then return end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
    print("[Trainer] " .. table.concat(parts, " "))
end

function Trainer.Util.notify(msg)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = "Pathfinding Trainer",
            Text = tostring(msg),
            Duration = 4,
        })
    end)
end

function Trainer.Util.waitForCharacter(timeout)
    local deadline = os.clock() + (timeout or 15)
    while os.clock() < deadline do
        local hum = Trainer.Util.getHumanoid()
        local root = Trainer.Util.getRoot()
        if hum and root and hum.Health > 0 and root.Parent then
            return hum, root
        end
        task.wait(0.1)
    end
    return nil, nil
end

-- Reliable reset: kill the current character, wait for a genuinely new one
-- (character identity check), then let physics settle briefly.
function Trainer.Util.resetAndWait(timeout)
    local oldChar = Player.Character
    local hum = oldChar and oldChar:FindFirstChildOfClass("Humanoid")
    if hum and hum.Health > 0 then
        pcall(function() hum.Health = 0 end)
    end
    local deadline = os.clock() + (timeout or 15)
    while os.clock() < deadline do
        local c = Player.Character
        if c and c ~= oldChar then
            local h = c:FindFirstChildOfClass("Humanoid")
            local r = c:FindFirstChild("HumanoidRootPart")
            if h and r and h.Health > 0 then
                task.wait(0.6) -- settle
                return true
            end
        end
        task.wait(0.15)
    end
    Trainer.Util.log("resetAndWait timed out after " .. tostring(timeout) .. "s")
    return false
end

--==================================================
-- MOVEMENT PROFILE
--==================================================
-- Reads only Humanoid physics (WalkSpeed, JumpPower/JumpHeight, Gravity).
-- Observed jump height from real jumps caps the analytic estimate.
function Trainer.Movement.refresh(hum)
    hum = hum or Trainer.Util.getHumanoid()
    if not hum then return nil end
    local now = os.clock()
    local cached = Trainer.Movement.profile
    if cached and cached.updatedAt and now - cached.updatedAt < Trainer.Config.MovementRefreshInterval then
        return cached
    end
    local speed, jumpPower, jumpHeight = 16, 50, 7
    pcall(function() speed = math.max(1, tonumber(hum.WalkSpeed) or 16) end)
    pcall(function()
        local g = math.max(1, workspace.Gravity)
        if hum.UseJumpPower then
            jumpPower = math.max(0, tonumber(hum.JumpPower) or 50)
            jumpHeight = (jumpPower * jumpPower) / (2 * g)
        else
            jumpHeight = math.max(0, tonumber(hum.JumpHeight) or 7)
            jumpPower = math.sqrt(2 * g * jumpHeight)
        end
    end)
    local usable = math.clamp(jumpHeight * 0.82, 1, 25)
    if cached and cached.observedJumpHeight and cached.observedJumpHeight > 0 then
        usable = math.min(usable, cached.observedJumpHeight * 1.10)
    end
    local profile = cached or {}
    profile.speed = speed
    profile.jumpPower = jumpPower
    profile.jumpHeight = jumpHeight
    profile.usableJumpHeight = usable
    profile.canJump = jumpHeight >= 2.5 and jumpPower > 0
    profile.updatedAt = now
    profile.speedSource = "Humanoid.WalkSpeed"
    profile.jumpSource = hum.UseJumpPower and "Humanoid.JumpPower" or "Humanoid.JumpHeight"
    Trainer.Movement.profile = profile
    return profile
end

function Trainer.Movement.observeJump(rise)
    if type(rise) ~= "number" or rise ~= rise or rise <= 0 or rise > 60 then return end
    local profile = Trainer.Movement.profile
    if not profile then return end
    local prev = tonumber(profile.observedJumpHeight)
    profile.observedJumpHeight = prev and (prev * 0.65 + rise * 0.35) or rise
end

--==================================================
-- OUTCOME
--==================================================
Trainer.Outcome = {
    Success            = "Success",
    FailedJump         = "FailedJump",
    FailedObstruction  = "FailedObstruction",
    Stuck              = "Stuck",
    IncorrectApproach  = "IncorrectApproach",
    NoPath             = "NoPath",
    Timeout            = "Timeout",
    CharacterLost      = "CharacterLost",
    Cancelled          = "Cancelled",
    Unknown            = "Unknown",
}

--==================================================
-- PLANNED ROUTE
--==================================================
-- PlannedRoute {
--   strategyId, waypoints = {{Position, Action="Walk"|"Jump"}},
--   totalPlannedLength, destination, jumpSites = {index...}
-- }
function Trainer.Route.build(strategyId, waypoints, destination)
    local length, jumpSites = 0, {}
    for i = 1, #waypoints do
        if i > 1 then
            length = length + (waypoints[i].Position - waypoints[i-1].Position).Magnitude
        end
        if waypoints[i].Action == "Jump" then
            table.insert(jumpSites, i)
        end
    end
    return {
        strategyId = strategyId,
        waypoints = waypoints,
        totalPlannedLength = length,
        destination = destination,
        jumpSites = jumpSites,
    }
end

--==================================================
-- JUMP CONTROLLER (single owner)
--==================================================
-- States: idle → issued → airborne → landed | blocked | timeout
Trainer.Jump = {
    active = false,
    state = "idle",
    takeoffPos = nil,
    takeoffY = 0,
    peakY = 0,
    startedAt = 0,
    attempts = 0,
}

function Trainer.Jump.reset()
    local j = Trainer.Jump
    j.active = false
    j.state = "idle"
    j.takeoffPos, j.takeoffY, j.peakY = nil, 0, 0
    j.startedAt = 0
    j.attempts = 0
end

function Trainer.Jump.canRequest(hum, root)
    if Trainer.Jump.active then return false end
    if not hum or not root or hum.Health <= 0 then return false end
    if hum.FloorMaterial == Enum.Material.Air then return false end
    return true
end

function Trainer.Jump.request(hum, root)
    if not Trainer.Jump.canRequest(hum, root) then return false end
    local ok = pcall(function()
        hum.Jump = true
        hum:ChangeState(Enum.HumanoidStateType.Jumping)
    end)
    if not ok then
        Trainer.Jump.state = "blocked"
        return false
    end
    local j = Trainer.Jump
    j.active = true
    j.state = "issued"
    j.takeoffPos = root.Position
    j.takeoffY = root.Position.Y
    j.peakY = root.Position.Y
    j.startedAt = os.clock()
    j.attempts = j.attempts + 1
    return true
end

function Trainer.Jump.update(hum, root)
    local j = Trainer.Jump
    if not j.active then return j.state end
    local now = os.clock()
    local airborne = hum.FloorMaterial == Enum.Material.Air

    if j.state == "issued" then
        if airborne then
            j.state = "airborne"
            j.peakY = root.Position.Y
        elseif now - j.startedAt > Trainer.Config.JumpAirborneGrace then
            j.active = false
            j.state = "blocked"
            return "blocked"
        end
    end

    if j.state == "airborne" then
        if root.Position.Y > j.peakY then j.peakY = root.Position.Y end
        if not airborne then
            Trainer.Movement.observeJump(j.peakY - j.takeoffY)
            j.active = false
            j.state = "landed"
            return "landed"
        end
        if now - j.startedAt > Trainer.Config.JumpConfirmTimeout then
            j.active = false
            j.state = "timeout"
            return "timeout"
        end
    end

    return j.state
end

--==================================================
-- STRATEGIES
--==================================================
-- DirectApproach: two waypoints (start → destination), walk.
function Trainer.Strategies.DirectApproach(startPos, destPos)
    if (startPos - destPos).Magnitude < 0.5 then
        return nil, "AlreadyAtDestination"
    end
    return Trainer.Route.build("DirectApproach", {
        { Position = startPos, Action = "Walk" },
        { Position = destPos, Action = "Walk" },
    }, destPos)
end

-- PathfindingStrict: single ComputeAsync, strict agent.
function Trainer.Strategies.PathfindingStrict(startPos, destPos)
    local ok, path = pcall(function()
        return PathfindingService:CreatePath({
            AgentRadius = Trainer.Config.AgentRadius,
            AgentHeight = Trainer.Config.AgentHeight,
            AgentCanJump = Trainer.Config.AgentCanJump,
            WaypointSpacing = Trainer.Config.WaypointSpacing,
        })
    end)
    if not ok or not path then return nil, "CreatePathFailed" end
    local computed = pcall(function() path:ComputeAsync(startPos, destPos) end)
    if not computed or path.Status ~= Enum.PathStatus.Success then
        return nil, "NoPath"
    end
    local rawWaypoints = path:GetWaypoints()
    if #rawWaypoints < 2 then return nil, "NoPath" end
    local waypoints = {}
    for _, wp in ipairs(rawWaypoints) do
        table.insert(waypoints, {
            Position = wp.Position,
            Action = wp.Action == Enum.PathWaypointAction.Jump and "Jump" or "Walk",
        })
    end
    return Trainer.Route.build("PathfindingStrict", waypoints, destPos)
end

--==================================================
-- EPISODE RESULT HELPERS
--==================================================
function Trainer.Episode.emptyResult(strategyId, outcome, reason)
    return {
        strategyId = strategyId,
        outcome = outcome,
        reason = reason,
        mode = "training",
        duration = 0,
        executedDistance = 0,
        plannedDistance = 0,
        jumpsAttempted = 0,
        jumpsConfirmed = 0,
        jumpsFailed = 0,
        detours = 0,
        recoveries = 0,
        waypointsReached = 0,
        waypointTotal = 0,
        trace = {},
        destination = nil,
        reachedDestination = false,
    }
end

--==================================================
-- FOLLOWER (single Heartbeat loop, one outcome)
--==================================================
function Trainer.Follower.run(route, cancelToken)
    local originalCharacter = Player.Character
    local hum = Trainer.Util.getHumanoid()
    local root = Trainer.Util.getRoot()
    if not hum or not root or not originalCharacter then
        return Trainer.Episode.emptyResult(route.strategyId, Trainer.Outcome.CharacterLost, "no character")
    end

    Trainer.Jump.reset()

    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = { originalCharacter, workspace.CurrentCamera }
    params.IgnoreWater = true
    params.RespectCanCollide = true

    local trace = { root.Position }
    local lastTracePos = root.Position
    local lastTickPos = root.Position
    local executedDistance = 0
    local startTime = os.clock()

    local waypointIndex = 2
    local jumpsAttempted, jumpsConfirmed, jumpsFailed = 0, 0, 0
    local waypointTotal = #route.waypoints

    local bestDistToWaypoint = waypointTotal >= 2
        and (root.Position - route.waypoints[2].Position).Magnitude
        or math.huge
    local lastProgressAt = os.clock()

    local outcome, reason
    local finished = false
    local connection
    local accum = 0
    local interval = 1 / math.max(1, Trainer.Config.HeartbeatHz)

    local function finish(o, r)
        if finished then return end
        finished = true
        outcome, reason = o, r
        if connection then connection:Disconnect() end
    end

    if waypointTotal < 2 then
        finish(Trainer.Outcome.Success, "single waypoint")
    end

    connection = RunService.Heartbeat:Connect(function(dt)
        if finished then return end

        if Player.Character ~= originalCharacter or hum.Health <= 0
            or not hum.Parent or not root.Parent then
            finish(Trainer.Outcome.CharacterLost, "character lost")
            return
        end
        if cancelToken:IsCancelled() then
            finish(Trainer.Outcome.Cancelled, "cancelled")
            return
        end

        -- Distance integrated at native Heartbeat rate for accuracy.
        local pos = root.Position
        executedDistance = executedDistance + (pos - lastTickPos).Magnitude
        lastTickPos = pos

        -- Trace sampled at Threshold; stored positions are for reporting/replay.
        if (pos - lastTracePos).Magnitude >= Trainer.Config.TraceSampleDistance then
            table.insert(trace, pos)
            lastTracePos = pos
        end

        -- Movement decisions throttled to configured Hz.
        accum = accum + dt
        if accum < interval then return end
        accum = 0

        if os.clock() - startTime > Trainer.Config.AttemptTimeLimit then
            finish(Trainer.Outcome.Timeout, "time limit")
            return
        end

        -- Jump progression
        local js = Trainer.Jump.update(hum, root)
        if js == "landed" then
            jumpsConfirmed = jumpsConfirmed + 1
        elseif js == "blocked" or js == "timeout" then
            jumpsFailed = jumpsFailed + 1
            finish(Trainer.Outcome.FailedJump, "jump " .. js)
            return
        end

        -- Advance past any waypoints already within tolerance (loop handles
        -- very close-packed waypoints).
        local advanced = false
        while waypointIndex <= waypointTotal do
            local wp = route.waypoints[waypointIndex]
            local dxz = Vector3.new(pos.X - wp.Position.X, 0, pos.Z - wp.Position.Z).Magnitude
            local dy = math.abs(pos.Y - wp.Position.Y)
            if dxz <= Trainer.Config.WaypointReachedRadius
                and dy <= Trainer.Config.WaypointReachedVertical then
                waypointIndex = waypointIndex + 1
                advanced = true
            else
                break
            end
        end
        if waypointIndex > waypointTotal then
            finish(Trainer.Outcome.Success, "all waypoints reached")
            return
        end
        if advanced then
            local wp = route.waypoints[waypointIndex]
            bestDistToWaypoint = (pos - wp.Position).Magnitude
            lastProgressAt = os.clock()
        end

        local wp = route.waypoints[waypointIndex]

        -- Jump waypoint: request once when in approach range.
        if wp.Action == "Jump" and not Trainer.Jump.active then
            if (pos - wp.Position).Magnitude <= Trainer.Config.JumpApproachDistance then
                if Trainer.Jump.request(hum, root) then
                    jumpsAttempted = jumpsAttempted + 1
                    hum:MoveTo(wp.Position)
                    return
                end
            end
        end

        hum:MoveTo(wp.Position)

        -- Stall detection via best-distance-to-waypoint improvement.
        local now = os.clock()
        local distToWp = (pos - wp.Position).Magnitude
        if distToWp <= bestDistToWaypoint - Trainer.Config.StallProgressEpsilon then
            bestDistToWaypoint = distToWp
            lastProgressAt = now
        elseif now - lastProgressAt > Trainer.Config.StallTimeout then
            finish(Trainer.Outcome.Stuck, "no progress")
            return
        end
    end)

    while not finished and not cancelToken:IsCancelled() do
        task.wait(0.05)
    end
    if not finished then finish(Trainer.Outcome.Cancelled, "cancelled") end

    -- Final trace point
    if root and root.Parent then
        table.insert(trace, root.Position)
    end

    local duration = os.clock() - startTime
    local reached = (outcome == Trainer.Outcome.Success)

    return {
        strategyId = route.strategyId,
        outcome = outcome,
        reason = reason,
        mode = "training",
        duration = duration,
        executedDistance = executedDistance,
        plannedDistance = route.totalPlannedLength,
        jumpsAttempted = jumpsAttempted,
        jumpsConfirmed = jumpsConfirmed,
        jumpsFailed = jumpsFailed,
        detours = 0,
        recoveries = 0,
        waypointsReached = waypointIndex - 1,
        waypointTotal = waypointTotal,
        trace = trace,
        destination = route.destination,
        reachedDestination = reached,
    }
end

--==================================================
-- EPISODE RUNNER
--==================================================
function Trainer.Episode.resolveDestination()
    if Trainer.Config.TargetPosition then return Trainer.Config.TargetPosition end
    if not Trainer.Config.FieldName then
        Trainer.Util.log("No field or target position configured")
        return nil
    end
    local folder = workspace:FindFirstChild("FlowerZones")
    if not folder then
        Trainer.Util.log("FlowerZones folder missing")
        return nil
    end
    local zone = folder:FindFirstChild(Trainer.Config.FieldName)
    if not zone then
        Trainer.Util.log("Zone missing: " .. tostring(Trainer.Config.FieldName))
        return nil
    end
    local ok, cf = pcall(function() return zone:GetBoundingBox() end)
    if ok and cf then return cf.Position end
    Trainer.Util.log("Could not derive zone centre")
    return nil
end

function Trainer.Episode.pickStrategy()
    if Trainer.Config.ForceStrategy then
        return Trainer.Config.ForceStrategy
    end
    local options = {}
    if Trainer.Config.EnableDirectApproach then table.insert(options, "DirectApproach") end
    if Trainer.Config.EnablePathfinding then table.insert(options, "PathfindingStrict") end
    if #options == 0 then return "DirectApproach" end
    return options[(Trainer.State.attempt - 1) % #options + 1]
end

function Trainer.Episode.run(strategyName, startPos, destPos, mode)
    local strategyFn = Trainer.Strategies[strategyName]
    if not strategyFn then
        return Trainer.Episode.emptyResult(strategyName, Trainer.Outcome.Unknown,
            "unknown strategy: " .. tostring(strategyName))
    end
    local cancelToken = Trainer.Cancel.new()
    local ok, route, err = pcall(strategyFn, startPos, destPos)
    if not ok then
        local r = Trainer.Episode.emptyResult(strategyName, Trainer.Outcome.Unknown,
            "strategy error: " .. tostring(route))
        r.mode = mode or "training"
        return r
    end
    if not route then
        local r = Trainer.Episode.emptyResult(strategyName,
            err == "NoPath" and Trainer.Outcome.NoPath or Trainer.Outcome.Unknown,
            tostring(err or "no route"))
        r.mode = mode or "training"
        return r
    end
    local result = Trainer.Follower.run(route, cancelToken)
    result.mode = mode or "training"
    return result
end

-- Best-route memory (in-memory only for Stage 1). Later stages persist this
-- record and preserve it across sessions.
function Trainer.Episode.updateBest(result)
    if not result.reachedDestination then return end
    local best = Trainer.State.best
    if not best or result.duration < best.duration then
        Trainer.State.best = {
            duration = result.duration,
            distance = result.executedDistance,
            jumps = result.jumpsConfirmed,
            outcome = result.outcome,
            strategyId = result.strategyId,
            attempt = Trainer.State.attempt,
            trace = result.trace,
            destination = result.destination,
        }
    end
end

--==================================================
-- TRAINING LOOP
--==================================================
function Trainer.Episode.startTrainingLoop()
    if Trainer.State.running then
        Trainer.Util.log("Already running")
        return
    end
    Trainer.State.running = true
    local cancelToken = Trainer.Cancel.new()
    Trainer.State.trainCancel = cancelToken

    task.spawn(function()
        while Trainer.State.running and not cancelToken:IsCancelled() do
            Trainer.State.attempt = Trainer.State.attempt + 1
            local attempt = Trainer.State.attempt
            if Trainer.Config.MaxAttempts > 0 and attempt > Trainer.Config.MaxAttempts then
                Trainer.Util.log("Max attempts reached")
                break
            end

            Trainer.UI.setStatus("Attempt " .. attempt .. " — preparing")

            local hum, root = Trainer.Util.waitForCharacter(Trainer.Config.RespawnTimeout)
            if not hum or not root then
                Trainer.Util.log("No character; retrying")
                Trainer.UI.setStatus("Waiting for character")
                task.wait(2)
                continue
            end

            local startPos = root.Position
            local destPos = Trainer.Episode.resolveDestination()
            if not destPos then
                Trainer.UI.setStatus("No destination configured")
                Trainer.Util.notify("Set Trainer:SetField() or Trainer:SetTarget() first")
                break
            end

            local strategyName = Trainer.Episode.pickStrategy()
            Trainer.UI.setStatus(string.format("Attempt %d — %s", attempt, strategyName))

            local result = Trainer.Episode.run(strategyName, startPos, destPos, "training")
            Trainer.State.lastResult = result
            table.insert(Trainer.State.log, result)
            Trainer.Episode.updateBest(result)
            Trainer.UI.update()

            Trainer.Util.log(string.format(
                "Attempt %d [%s] %s in %.2fs, %.1f studs, jumps %d/%d, reason=%s",
                attempt, result.strategyId, result.outcome, result.duration,
                result.executedDistance, result.jumpsConfirmed, result.jumpsAttempted,
                tostring(result.reason)))

            if Trainer.State.running and not cancelToken:IsCancelled() then
                if result.outcome == Trainer.Outcome.CharacterLost then
                    Trainer.Util.waitForCharacter(Trainer.Config.RespawnTimeout)
                else
                    Trainer.Util.resetAndWait(Trainer.Config.RespawnTimeout)
                end
                task.wait(Trainer.Config.CooldownBetweenAttempts)
            end
        end
        Trainer.State.running = false
        Trainer.State.trainCancel = nil
        Trainer.UI.setStatus("Stopped")
        Trainer.Util.log("Training loop stopped")
    end)
end

function Trainer.Episode.stop()
    Trainer.State.running = false
    if Trainer.State.trainCancel then
        Trainer.State.trainCancel:Cancel()
    end
end

--==================================================
-- UI
--==================================================
function Trainer.UI.init()
    if Trainer.UI.gui and Trainer.UI.gui.Parent then return end
    local gui = Instance.new("ScreenGui")
    gui.Name = "PathfindingTrainerUI"
    gui.ResetOnSpawn = false
    gui.Parent = CoreGui

    local frame = Instance.new("Frame")
    frame.Size = UDim2.new(0, 300, 0, 220)
    frame.Position = UDim2.new(0, 10, 0, 10)
    frame.BackgroundColor3 = Color3.fromRGB(20, 25, 20)
    frame.BackgroundTransparency = 0.15
    frame.BorderSizePixel = 0
    frame.Parent = gui

    local status = Instance.new("TextLabel")
    status.Size = UDim2.new(1, -10, 0, 28)
    status.Position = UDim2.new(0, 5, 0, 5)
    status.BackgroundTransparency = 1
    status.TextColor3 = Color3.new(1, 1, 1)
    status.TextXAlignment = Enum.TextXAlignment.Left
    status.Font = Enum.Font.GothamBold
    status.TextSize = 14
    status.Text = "Status: idle"
    status.Parent = frame

    local info = Instance.new("TextLabel")
    info.Size = UDim2.new(1, -10, 1, -40)
    info.Position = UDim2.new(0, 5, 0, 35)
    info.BackgroundTransparency = 1
    info.TextColor3 = Color3.fromRGB(200, 200, 200)
    info.TextXAlignment = Enum.TextXAlignment.Left
    info.TextYAlignment = Enum.TextYAlignment.Top
    info.Font = Enum.Font.Gotham
    info.TextSize = 12
    info.Text = ""
    info.Parent = frame

    Trainer.UI.gui = gui
    Trainer.UI.statusLabel = status
    Trainer.UI.infoLabel = info
end

function Trainer.UI.setStatus(s)
    if Trainer.UI.statusLabel then
        Trainer.UI.statusLabel.Text = "Status: " .. tostring(s)
    end
end

function Trainer.UI.update()
    if not Trainer.UI.infoLabel then return end
    local s = Trainer.State
    local lines = { "Attempts: " .. tostring(s.attempt) }
    local last = s.lastResult
    if last then
        table.insert(lines, string.format("Last: %s (%.2fs, %.1f studs)",
            last.outcome, last.duration, last.executedDistance))
        table.insert(lines, string.format("  strategy=%s jumps %d/%d",
            last.strategyId, last.jumpsConfirmed, last.jumpsAttempted))
    end
    if s.best then
        table.insert(lines, string.format("Best: %.2fs / %.1f studs (attempt %d)",
            s.best.duration, s.best.distance, s.best.attempt))
    end
    if #s.log > 0 then
        local ok = 0
        for _, r in ipairs(s.log) do if r.reachedDestination then ok = ok + 1 end end
        table.insert(lines, string.format("Success: %.1f%% (%d/%d)",
            100 * ok / #s.log, ok, #s.log))
    end
    Trainer.UI.infoLabel.Text = table.concat(lines, "\n")
end

--==================================================
-- PUBLIC API
--==================================================
function Trainer:SetField(name)
    self.Config.FieldName = name
    self.Config.TargetPosition = nil
end

function Trainer:SetTarget(pos)
    if typeof(pos) ~= "Vector3" then
        error("SetTarget expects a Vector3")
    end
    self.Config.TargetPosition = pos
    self.Config.FieldName = nil
end

function Trainer:SetTimeLimit(seconds)
    self.Config.AttemptTimeLimit = math.max(5, tonumber(seconds) or 45)
end

function Trainer:Start() self.Episode.startTrainingLoop() end
function Trainer:Stop() self.Episode.stop() end

--==================================================
-- BOOTSTRAP
--==================================================
Trainer.UI.init()
Trainer.UI.setStatus("Ready — configure and Start")

print("[Pathfinding Trainer] Stage 1 loaded.")
print("[Pathfinding Trainer] Set a field:        Trainer:SetField('Clover Field')")
print("[Pathfinding Trainer] Or a target:        Trainer:SetTarget(Vector3.new(x,y,z))")
print("[Pathfinding Trainer] Set time limit:     Trainer:SetTimeLimit(45)")
print("[Pathfinding Trainer] Begin training:     Trainer:Start()")
print("[Pathfinding Trainer] Stop:               Trainer:Stop()")

-- Uncomment to autostart on a specific field:
-- Trainer:SetField("Clover Field")
-- Trainer:Start()
