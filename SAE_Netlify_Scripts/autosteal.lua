--[[
STEAL AN EGG — V5.1 FINAL (PATCHED)
=====================================
Merged: V5 Patch 3i snapshot architecture + V5 Patch 3g CFrame movement + integrity bypass

PATCHES APPLIED (surgical only):
  - Forward references fixed: cycleValid/invalidateCycle before GC bypass + anti-wall
  - Recovery after death: immediate ProbeGeneration bump on success (no 30s wait)
  - Recovery retry: one retry after 3s on failure
  - finishRestock: RecoverySucceeded == true required
  - CPU/RAM: baselineFunctions cleared after init, MaxLogLines reduced
  - Everything else: IDENTICAL to working V5.1
]]

------------------------------------------------------------
-- SERVICES
------------------------------------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local PathfindingService = game:GetService("PathfindingService")

local LP = Players.LocalPlayer
while not LP do task.wait(0.05); LP = Players.LocalPlayer end

local Network = ReplicatedStorage:WaitForChild("Network", 30)
assert(Network, "[V5.1] Network missing")

------------------------------------------------------------
-- CONFIG
------------------------------------------------------------
local CONFIG = {
    AutoStart = true,

    TargetAreas = {
        Forest = true, Lake = true, Desert = true,
        Jungle = true, Snow = true, Volcano = true,
        ["Abyss Ocean"] = true, Prehistoric = true, Cosmic = true
    },
    TargetRarities = {
        Secret = true, Eternal = true, Divine = true
    },

    TweenSpeed = 600,
    SegmentSize = 500,
    FinalApproachDist = 30,
    WalkSpeed = 200,

    OutsideSigned = -6.20,
    EntrySigned = 0.80,
    EntryRightOffset = 1.48,
    OutsideY = 71.0,
    EntryY = 72.0,
    EggY = 72.0,
    SafeSigned = -60.45,
    SafeYOffset = 11.216,
    SafeRightOffset = 0.11,
    DeathRecoveryDelay = 5.0,
    DirectRayHeight = 2.5,
    AgentRadius = 2,
    AgentHeight = 5,
    AgentCanJump = true,
    AgentCanClimb = true,
    WaypointSpacing = 7,
    MaxPathRecomputes = 2,
    GroundRayUp = 4,
    GroundRayDown = 22,

    CarryConfirmTimeout = 1.25,
    ClaimTimeout = 3.0,
    FailedUidCooldown = 5.0,
    FailureBackoff = 0.50,
    IdleSnapshotProbeSeconds = 30.0,
    PostRestockSecondProbeDelay = 0.75,
    CarryStaleTimeout = 15,

    RestockSettleSeconds = 0.35,
    PrewarningMaxSeconds = 5,
    PrewarningExpireSeconds = 7.0,
    VisualCollapsedY = 0.30,
    StartupWallRetryCount = 10,
    StartupWallRetryDelay = 0.5,

    ConsoleLogs = false,
    FileLogging = false,
    MaxLogLines = 500,
}

------------------------------------------------------------
-- SINGLETON
------------------------------------------------------------
if type(_G.SAE_V5) == "table" and type(_G.SAE_V5.Stop) == "function" then
    pcall(function() _G.SAE_V5:Stop() end)
end
local App = {}
_G.SAE_V5 = App

------------------------------------------------------------
-- STATE
------------------------------------------------------------
local Running = true
local Enabled = CONFIG.AutoStart

local State = {
    Phase = Enabled and "STARTING" or "DISABLED",

    CycleOwner = nil,
    CycleGeneration = 0,
    CycleRuns = 0,
    CycleSuccesses = 0,
    CycleFailures = 0,
    CycleErrors = 0,
    LastError = nil,
    LastResult = nil,
    LastTarget = nil,

    ProbeGeneration = 0,
    ProbeCount = 0,
    LastProbeAt = 0,
    LastProbeReason = nil,
    LastSnapshotRecords = 0,
    LastEligibleCount = 0,
    LastSnapshotError = nil,

    RestockPending = false,
    Restocking = false,
    RestockGeneration = 0,
    RestockCount = 0,
    RestockFinishRunning = false,
    LastRestockReason = nil,
    LastRestockClosedAt = 0,
    LastRestockOpenedAt = 0,

    RecoveryRunning = false,
    RecoveryGeneration = 0,
    RecoverySucceeded = false,
    RecoveryFailures = 0,

    Carrying = false,
    CarryUid = nil,
    CarryStartedAt = 0,
    StaleCarryTimeouts = 0,

    LastClaimAt = 0,
    LastClaimUid = nil,
    Corrections = 0,
    Deaths = 0,
    CharacterGeneration = 0,
    WakeVersion = 0,
    LastWakeReason = nil,

    DirectChecks = 0,
    DirectClear = 0,
    WallDetected = 0,
    PathComputes = 0,
    PathSuccesses = 0,
    PathFailures = 0,
    PathRecomputes = 0,
    PathBlockedEvents = 0,
    UnsafeWaypointRejects = 0,
    NoGroundRejects = 0,
    HomeSideWaypointRejects = 0,
}

local FailedUntil = {}
local FailedCount = {}

local function markFailed(uid)
    FailedCount[uid] = (FailedCount[uid] or 0) + 1
    local mult = math.min(FailedCount[uid], 6)
    FailedUntil[uid] = os.clock() + CONFIG.FailedUidCooldown * mult
end

------------------------------------------------------------
-- LOGGING
------------------------------------------------------------
local StartClock = os.clock()
local LogLines = {}
local HAS_WRITEFILE = type(writefile) == "function"
local HAS_SETCLIPBOARD = type(setclipboard) == "function"
local LOG_FILE = string.format("SAE_V5_1_%s.txt", tostring(LP.UserId))

local function Log(tag, data)
    if not CONFIG.ConsoleLogs and not CONFIG.FileLogging then return end
    local parts = {}
    if type(data) == "table" then
        for k, v in pairs(data) do parts[#parts + 1] = tostring(k) .. "=" .. tostring(v) end
    else
        parts[#parts + 1] = tostring(data)
    end
    local line = string.format("[%08.3f][%s] %s", os.clock() - StartClock, tostring(tag), table.concat(parts, " "))
    if CONFIG.FileLogging and #LogLines < CONFIG.MaxLogLines then LogLines[#LogLines + 1] = line end
    if CONFIG.ConsoleLogs then print("[V5.1]", line) end
end

local function FlushLogs()
    if CONFIG.FileLogging and HAS_WRITEFILE and #LogLines > 0 then
        pcall(writefile, LOG_FILE, table.concat(LogLines, "\n") .. "\n")
    end
end

------------------------------------------------------------
-- CONNECTION BAGS
------------------------------------------------------------
local MainConns = {}
local RestockConns = {}
local DeathConn = nil

local function addConn(bag, conn)
    if conn then bag[#bag + 1] = conn end
    return conn
end

local function clearConns(bag)
    for i = 1, #bag do
        if bag[i] then pcall(function() bag[i]:Disconnect() end) end
        bag[i] = nil
    end
end

------------------------------------------------------------
-- WAKE SYSTEM + KEYED TIMER HUB
------------------------------------------------------------
local WakeEvent = Instance.new("BindableEvent")
local WakeVersion = 0
local TimerTokens = {}

local function Wake(reason)
    if not Running then return end
    WakeVersion += 1
    State.WakeVersion = WakeVersion
    State.LastWakeReason = tostring(reason or "UNKNOWN")
    WakeEvent:Fire()
end

local function waitForWake(seen)
    if not Running or WakeVersion ~= seen then return end
    pcall(function() WakeEvent.Event:Wait() end)
end

local function cancelTimer(key)
    TimerTokens[key] = (TimerTokens[key] or 0) + 1
end

local function scheduleTimer(key, delaySeconds, callback)
    local token = (TimerTokens[key] or 0) + 1
    TimerTokens[key] = token
    task.delay(math.max(0, delaySeconds or 0), function()
        if not Running or TimerTokens[key] ~= token then return end
        callback()
    end)
end

------------------------------------------------------------
-- CHARACTER (cached)
------------------------------------------------------------
local CachedCharacter, CachedRoot, CachedHumanoid = nil, nil, nil

local function refreshCharacter(char)
    CachedCharacter = char or LP.Character
    CachedRoot = nil
    CachedHumanoid = nil
    if CachedCharacter then
        CachedRoot = CachedCharacter:FindFirstChild("HumanoidRootPart")
        CachedHumanoid = CachedCharacter:FindFirstChildOfClass("Humanoid")
    end
end

local function characterState()
    if not CachedCharacter or not CachedCharacter.Parent then refreshCharacter() end
    if CachedCharacter then
        if not CachedRoot or not CachedRoot.Parent then
            CachedRoot = CachedCharacter:FindFirstChild("HumanoidRootPart")
        end
        if not CachedHumanoid or not CachedHumanoid.Parent then
            CachedHumanoid = CachedCharacter:FindFirstChildOfClass("Humanoid")
        end
    end
    return CachedCharacter, CachedRoot, CachedHumanoid
end

local function alive()
    local _, root, hum = characterState()
    return root ~= nil and hum ~= nil and hum.Health > 0
end

------------------------------------------------------------
-- SEPARATION LINE + SIDE DETECTION
------------------------------------------------------------
local GuardAreaLookupUtil = nil
pcall(function()
    GuardAreaLookupUtil = require(
        ReplicatedStorage:WaitForChild("Library", 30)
            :WaitForChild("Util", 30)
            :WaitForChild("GuardAreaLookupUtil", 30)
    )
end)

local CachedSeparationLine = nil

local function separationLine()
    if CachedSeparationLine and CachedSeparationLine.Parent then return CachedSeparationLine end
    local obj = Workspace:FindFirstChild("__OBJECTS")
    local areas = obj and obj:FindFirstChild("Areas")
    local line = areas and areas:FindFirstChild("SeparationLine")
    if line and line:IsA("BasePart") then CachedSeparationLine = line; return line end
    CachedSeparationLine = nil
    return nil
end

local function isGameplaySide(pos)
    local line = separationLine()
    if not line or typeof(pos) ~= "Vector3" then return nil end
    if type(GuardAreaLookupUtil) == "table" and type(GuardAreaLookupUtil.IsInGameplaySide) == "function" then
        local ok, r = pcall(GuardAreaLookupUtil.IsInGameplaySide, line, pos)
        if ok then return r == true end
    end
    return (pos - line.Position):Dot(line.CFrame.LookVector) >= 0
end

------------------------------------------------------------
-- HOME / ENTRY / SAFE POINTS
------------------------------------------------------------
local HomePosition = nil
local HomeCapturedAt = 0

local function planePoint(ref, signed, y)
    local line = separationLine()
    if not line or typeof(ref) ~= "Vector3" then return nil end
    local look = line.CFrame.LookVector.Unit
    local proj = ref - look * (ref - line.Position):Dot(look)
    local p = proj + look * signed
    return Vector3.new(p.X, y, p.Z)
end

local function entryPoint()
    local line = separationLine()
    if not line then return nil end
    local p = line.Position
        + line.CFrame.LookVector.Unit * CONFIG.EntrySigned
        + line.CFrame.RightVector.Unit * CONFIG.EntryRightOffset
    return Vector3.new(p.X, CONFIG.EntryY, p.Z)
end

local function safePoint()
    local line = separationLine()
    if not line then return nil end
    local p = line.Position
        + line.CFrame.LookVector.Unit * CONFIG.SafeSigned
        + line.CFrame.RightVector.Unit * CONFIG.SafeRightOffset
    return Vector3.new(p.X, line.Position.Y + CONFIG.SafeYOffset, p.Z)
end

local function getHomeTarget()
    return HomePosition or safePoint()
end

local function captureHome()
    if not alive() or not CachedRoot then return false, "NO_CHARACTER" end
    if isGameplaySide(CachedRoot.Position) == true then return false, "GAMEPLAY_SIDE" end
    HomePosition = CachedRoot.Position
    HomeCapturedAt = os.clock()
    return true, HomePosition
end

------------------------------------------------------------
-- CYCLE OWNERSHIP (DEFINED EARLY — NO FORWARD REFERENCES)
------------------------------------------------------------
local MoveGeneration = 0

local function cancelMovement()
    MoveGeneration += 1
end

local function invalidateCycle(reason)
    State.CycleGeneration += 1
    State.CycleOwner = nil
    cancelMovement()
    State.LastError = tostring(reason)
end

local function cycleValid(generation)
    return Running and Enabled
        and State.CycleOwner ~= nil
        and State.CycleGeneration == generation
        and not State.RestockPending
        and not State.Restocking
        and not State.RecoveryRunning
        and alive()
end

local function acquireCycle(owner)
    if not Running or not Enabled or State.CycleOwner ~= nil
        or State.RestockPending or State.Restocking
        or State.RecoveryRunning or not alive()
    then
        return nil
    end
    State.CycleOwner = owner
    State.CycleGeneration += 1
    return State.CycleGeneration
end

local function releaseCycle(generation)
    if State.CycleOwner and State.CycleGeneration == generation then
        State.CycleOwner = nil
    end
end

------------------------------------------------------------
-- GC INTEGRITY BYPASS
------------------------------------------------------------
local integrityTable = nil
local baselineFunctions = {}
local correctionHooked = false

local function scanGC()
    local tc, fc = {}, {}
    for _, obj in pairs(getgc(true)) do
        local t = type(obj)
        if t == "table" and not getmetatable(obj) then
            local score = 0
            for _, ck in ipairs({
                {"ValidationLocked", 4}, {"LastGameplayTrustedSample", 4},
                {"LastObservedSample", 3}, {"LastValidatedSample", 3},
                {"MovementMode", 2}, {"ThreatLevel", 2}, {"LastGoodSample", 2},
                {"SafeGroundCheckpoints", 2}, {"LastCorrectionAt", 2},
            }) do
                if rawget(obj, ck[1]) ~= nil then score += ck[2] end
            end
            if score >= 5 then tc[#tc + 1] = { obj = obj, score = score } end
        elseif t == "function" then
            local ok, upvals = pcall(getupvalues, obj)
            if ok and type(upvals) == "table" then
                local score = 0
                for _, uv in pairs(upvals) do
                    if type(uv) == "table" then
                        if rawget(uv, "ValidationLocked") ~= nil then score += 3 end
                        if rawget(uv, "LastGameplayTrustedSample") ~= nil then score += 3 end
                    end
                end
                if score >= 3 then fc[#fc + 1] = { func = obj, score = score } end
            end
        end
    end
    table.sort(tc, function(a, b) return a.score > b.score end)
    table.sort(fc, function(a, b) return a.score > b.score end)
    return tc, fc
end

local function makeSample(pos)
    local _, root, hum = characterState()
    return {
        Position = pos, Timestamp = tick(),
        LinearVelocity = root and root.AssemblyLinearVelocity or Vector3.zero,
        WalkSpeed = hum and hum.WalkSpeed or 16,
        JumpPower = hum and hum.JumpPower or 50,
        JumpHeight = hum and hum.JumpHeight or 7.2,
        UseJumpPower = hum and hum.UseJumpPower or true,
        Gravity = workspace.Gravity, IsSupported = true,
    }
end

local function resetIntegrity(pos)
    if not integrityTable then return end
    pcall(function()
        local s = makeSample(pos)
        integrityTable.ValidationLocked = false
        if integrityTable.MovementMode then integrityTable.MovementMode = "Grounded" end
        if integrityTable.ThreatLevel then integrityTable.ThreatLevel = 0 end
        for _, k in ipairs({
            "LastObservedSample", "LastValidatedSample", "LastGameplayTrustedSample",
            "LastValidatedGroundedSample", "LastConfirmedGroundSample", "LastGoodSample",
        }) do
            if integrityTable[k] ~= nil then integrityTable[k] = s end
        end
        if type(integrityTable.SafeGroundCheckpoints) == "table" then
            table.insert(integrityTable.SafeGroundCheckpoints, { Position = pos, Timestamp = tick() })
            while #integrityTable.SafeGroundCheckpoints > 20 do
                table.remove(integrityTable.SafeGroundCheckpoints, 1)
            end
        end
        if integrityTable.LastCorrectionAt then integrityTable.LastCorrectionAt = 0 end
    end)
end

local function initBypass()
    local tc, fc = scanGC()
    if #tc > 0 then integrityTable = tc[1].obj end
    for i, e in ipairs(fc) do
        if i > 8 then break end
        baselineFunctions[#baselineFunctions + 1] = e
    end
    -- Passive correction listener
    local corrRemote = Network:FindFirstChild("ClientCharacter: CorrectionStarted")
    if corrRemote and corrRemote:IsA("RemoteEvent") then
        addConn(MainConns, corrRemote.OnClientEvent:Connect(function(...)
            State.Corrections = (State.Corrections or 0) + 1
            invalidateCycle("CORRECTION")
            Wake("CORRECTION")
        end))
        pcall(function()
            for _, conn in pairs(getconnections(corrRemote.OnClientEvent)) do
                if conn.Function then conn:Disable(); correctionHooked = true end
            end
        end)
    end
end

------------------------------------------------------------
-- CFRAME SEGMENTED TWEEN
------------------------------------------------------------
local TweenGeneration = 0

local function segmentedTween(targetPos, speed, segSize)
    speed = speed or CONFIG.TweenSpeed
    segSize = segSize or CONFIG.SegmentSize
    local _, root, hum = characterState()
    if not root then return false, "NO_CHARACTER" end

    TweenGeneration += 1
    local myGen = TweenGeneration
    local startPos = root.Position
    local totalDist = (targetPos - startPos).Magnitude
    local beforeHP = hum and hum.Health or nil

    if totalDist < 3 then
        resetIntegrity(targetPos)
        pcall(function()
            root.CFrame = CFrame.new(targetPos)
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end)
        return true
    end

    local numSeg = math.max(1, math.ceil(totalDist / segSize))
    local segDist = totalDist / numSeg
    local segDur = segDist / speed

    for seg = 1, numSeg do
        if TweenGeneration ~= myGen then return false, "CANCELLED" end
        local segTarget = startPos:Lerp(targetPos, seg / numSeg)
        local segStart = tick()
        local fromPos = root.Position
        while true do
            if TweenGeneration ~= myGen then return false, "CANCELLED" end
            local a = math.min((tick() - segStart) / segDur, 1)
            local cur = fromPos:Lerp(segTarget, a)
            resetIntegrity(cur)
            pcall(function()
                root.CFrame = CFrame.new(cur)
                root.AssemblyLinearVelocity = Vector3.zero
                root.AssemblyAngularVelocity = Vector3.zero
            end)
            if a >= 1 then break end
            RunService.Heartbeat:Wait()
        end
        root.CFrame = CFrame.new(segTarget)
        resetIntegrity(segTarget)
        if hum and hum.Health <= 0 then return false, "death segment " .. seg end
    end

    resetIntegrity(targetPos)
    pcall(function()
        root.CFrame = CFrame.new(targetPos)
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
    end)
    if beforeHP and hum and hum.Health < beforeHP then return false, "health loss" end
    return true
end

------------------------------------------------------------
-- ANTI-WALL + PATHFINDING
------------------------------------------------------------
local CachedRaycastParams = nil
local CachedRaycastChar = nil

local function getCachedRaycastParams()
    local char = select(1, characterState())
    if not CachedRaycastParams then
        CachedRaycastParams = RaycastParams.new()
        CachedRaycastParams.FilterType = Enum.RaycastFilterType.Exclude
        CachedRaycastParams.IgnoreWater = false
    end
    if CachedRaycastChar ~= char then
        CachedRaycastChar = char
        CachedRaycastParams.FilterDescendantsInstances = char and { char } or {}
    end
    return CachedRaycastParams
end

local function directPathBlocked(fromPos, toPos)
    State.DirectChecks += 1
    local origin = fromPos + Vector3.new(0, CONFIG.DirectRayHeight, 0)
    local target = toPos + Vector3.new(0, CONFIG.DirectRayHeight, 0)
    local dir = target - origin
    if dir.Magnitude <= 1 then State.DirectClear += 1; return false end
    local result = Workspace:Raycast(origin, dir, getCachedRaycastParams())
    if not result then State.DirectClear += 1; return false end
    local inst = result.Instance
    if inst and inst:IsA("BasePart") and inst.CanCollide == false then
        State.DirectClear += 1; return false
    end
    State.WallDetected += 1
    return true
end

local function hasGround(pos)
    local origin = pos + Vector3.new(0, CONFIG.GroundRayUp, 0)
    local dir = Vector3.new(0, -(CONFIG.GroundRayUp + CONFIG.GroundRayDown), 0)
    return Workspace:Raycast(origin, dir, getCachedRaycastParams()) ~= nil
end

local function validateWaypoint(pos)
    if not hasGround(pos) then
        State.UnsafeWaypointRejects += 1; State.NoGroundRejects += 1
        return false, "NO_GROUND"
    end
    if isGameplaySide(pos) == false then
        State.UnsafeWaypointRejects += 1; State.HomeSideWaypointRejects += 1
        return false, "LEFT_GAMEPLAY"
    end
    return true, "SAFE"
end

local function buildPath(startPos, dest)
    State.PathComputes += 1
    local path = PathfindingService:CreatePath({
        AgentRadius = CONFIG.AgentRadius, AgentHeight = CONFIG.AgentHeight,
        AgentCanJump = CONFIG.AgentCanJump, AgentCanClimb = CONFIG.AgentCanClimb,
        WaypointSpacing = CONFIG.WaypointSpacing,
    })
    local ok, err = pcall(function() path:ComputeAsync(startPos, dest) end)
    if not ok or path.Status ~= Enum.PathStatus.Success then
        State.PathFailures += 1; return nil, tostring(err or path.Status)
    end
    local waypoints = path:GetWaypoints()
    if #waypoints == 0 then State.PathFailures += 1; return nil, "EMPTY_PATH" end
    for i = 1, #waypoints do
        local safe, reason = validateWaypoint(waypoints[i].Position)
        if not safe then State.PathFailures += 1; return nil, "UNSAFE_WP_" .. i .. "_" .. reason end
    end
    State.PathSuccesses += 1
    return { Path = path, Waypoints = waypoints }
end

local function walkPathWaypoints(bundle, generation)
    local path, waypoints = bundle.Path, bundle.Waypoints
    local blockedIdx = nil
    local blockedConn = path.Blocked:Connect(function(idx)
        blockedIdx = idx; State.PathBlockedEvents += 1
    end)
    local function cleanup()
        if blockedConn then pcall(function() blockedConn:Disconnect() end); blockedConn = nil end
    end
    for i = 1, #waypoints do
        if not cycleValid(generation) then cleanup(); return false, "TOKEN_INVALID" end
        if blockedIdx and blockedIdx <= i + 1 then cleanup(); return false, "PATH_BLOCKED" end
        local wp = waypoints[i]
        if wp.Action == Enum.PathWaypointAction.Jump and CachedHumanoid then
            CachedHumanoid.Jump = true
        end
        local ok, why = segmentedTween(wp.Position)
        if not ok then cleanup(); return false, why end
    end
    cleanup()
    return true, "REACHED"
end

local function antiWallApproach(eggPos, generation)
    local _, root = characterState()
    if not root then return false, "NO_ROOT" end

    local blocked = directPathBlocked(root.Position, eggPos)
    if not blocked then
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        local dist = (root.Position - eggPos).Magnitude
        local approachDist = math.max(0, dist - CONFIG.FinalApproachDist)
        if approachDist > 5 then
            local dir = (eggPos - root.Position).Unit
            local mid = root.Position + dir * approachDist
            local ok = segmentedTween(Vector3.new(mid.X, CONFIG.EggY, mid.Z))
            if not ok then return false, "TWEEN_FAIL" end
            if not cycleValid(generation) then return false, "TOKEN_INVALID" end
            task.wait(0.15)
        end
        local ok = segmentedTween(Vector3.new(eggPos.X, CONFIG.EggY, eggPos.Z))
        return ok, ok and "DIRECT" or "TWEEN_FAIL"
    end

    for attempt = 1, CONFIG.MaxPathRecomputes do
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        local _, cr = characterState()
        if not cr then return false, "NO_ROOT" end
        if attempt > 1 then State.PathRecomputes += 1 end
        local bundle, buildReason = buildPath(cr.Position, eggPos)
        if not bundle then
            if attempt >= CONFIG.MaxPathRecomputes then return false, buildReason end
            task.wait(0.10)
            continue
        end
        local walkOK, walkReason = walkPathWaypoints(bundle, generation)
        if walkOK then return true, "PATH" end
        if walkReason == "TOKEN_INVALID" then return false, walkReason end
        if attempt >= CONFIG.MaxPathRecomputes then return false, walkReason end
        task.wait(0.10)
    end
    return false, "PATH_EXHAUSTED"
end

------------------------------------------------------------
-- DIRECTORY / TARGET POLICY
------------------------------------------------------------
local Directory = nil
local LastDirectoryResolve = 0

local function resolveDirectory(force)
    if Directory then return true end
    if not force and os.clock() - LastDirectoryResolve < 10 then return false end
    LastDirectoryResolve = os.clock()
    pcall(function()
        local folder = ReplicatedStorage:FindFirstChild("Directory")
        local assets = folder and folder:FindFirstChild("Assets")
        if assets then
            local result = require(assets)
            Directory = result and result.Directory or nil
        end
    end)
    return Directory ~= nil
end

local function rarityName(category)
    if not resolveDirectory(false) or category == nil then return nil end
    local cfg = Directory[category]
    local rarity = cfg and cfg.Rarity
    if typeof(rarity) == "table" then return rarity.DisplayName or rarity.Name
    elseif typeof(rarity) == "string" then return rarity end
    return nil
end

local function recordPosition(record)
    if type(record) ~= "table" then return nil end
    if typeof(record.BottomCFrame) == "CFrame" then return record.BottomCFrame.Position end
    if typeof(record.BoundsCFrame) == "CFrame" then return record.BoundsCFrame.Position end
    return nil
end

local function isTargetRecord(record)
    if type(record) ~= "table" or record.State ~= "Slot" or type(record.Uid) ~= "string" then
        return false, nil
    end
    if CONFIG.TargetAreas[record.AreaId] ~= true then return false, nil end
    local rarity = rarityName(record.AssetCategory)
    if not rarity then return false, nil end
    return CONFIG.TargetRarities[rarity] == true, rarity
end

------------------------------------------------------------
-- REMOTES
------------------------------------------------------------
local R_Snapshot = Network:WaitForChild("Eggs: RequestAreaEggSnapshot", 30)
local R_Carry = Network:WaitForChild("Eggs: RequestAreaEggCarry", 30)
local R_CarryState = Network:WaitForChild("Eggs: AreaEggCarryState", 30)
local R_Claim = Network:WaitForChild("Eggs: AreaEggClaimFeedback", 30)
assert(R_Snapshot and R_Carry and R_CarryState and R_Claim, "[V5.1] egg remotes missing")

local function extractUid(data)
    if type(data) ~= "table" then return nil end
    for _, key in ipairs({"Uid", "UID", "EggUid", "EggUID", "TargetUid", "TargetUID"}) do
        local v = rawget(data, key)
        if type(v) == "string" then return v end
    end
    return nil
end

-- CarryState listener with carry timeout timer
addConn(MainConns, R_CarryState.OnClientEvent:Connect(function(data)
    if type(data) ~= "table" then return end
    if data.IsCarrying == true then
        State.Carrying = true
        State.CarryUid = extractUid(data) or data.Uid
        State.CarryStartedAt = os.clock()
        scheduleTimer("CARRY_TIMEOUT", CONFIG.CarryStaleTimeout, function()
            if not Running then return end
            if State.Carrying and State.CarryStartedAt > 0
                and os.clock() - State.CarryStartedAt >= CONFIG.CarryStaleTimeout
            then
                State.StaleCarryTimeouts += 1
                State.Carrying = false; State.CarryUid = nil; State.CarryStartedAt = 0
                invalidateCycle("CARRY_STALE")
                Wake("CARRY_TIMEOUT")
            end
        end)
    elseif data.IsCarrying == false then
        cancelTimer("CARRY_TIMEOUT")
        State.Carrying = false; State.CarryUid = nil; State.CarryStartedAt = 0
    end
    Wake("CARRY_STATE")
end))

addConn(MainConns, R_Claim.OnClientEvent:Connect(function(data)
    State.LastClaimAt = os.clock()
    State.LastClaimUid = extractUid(data)
    Wake("CLAIM_EVENT")
end))

------------------------------------------------------------
-- SNAPSHOT (no gate — the core fix)
------------------------------------------------------------
local PendingSnapshot = nil

local function requestSnapshot(reason)
    State.ProbeCount += 1
    State.LastProbeAt = os.clock()
    State.LastProbeReason = tostring(reason)

    local ok, data = pcall(function() return R_Snapshot:InvokeServer() end)
    if not ok or type(data) ~= "table" or type(data.Records) ~= "table" then
        State.LastSnapshotError = tostring(ok and "BAD_RESPONSE" or data)
        State.LastSnapshotRecords = 0
        State.LastEligibleCount = 0
        return nil, "SNAPSHOT_FAILED"
    end

    State.LastSnapshotError = nil
    State.LastSnapshotRecords = #data.Records

    local eligible = 0
    for i = 1, #data.Records do
        if isTargetRecord(data.Records[i]) then eligible += 1 end
    end
    State.LastEligibleCount = eligible

    return data
end

local function isCooling(uid)
    local expiry = FailedUntil[uid]
    if not expiry then return false end
    if os.clock() >= expiry then
        FailedUntil[uid] = nil
        FailedCount[uid] = nil
        return false
    end
    return true
end


local function chooseTarget(snapshot)
    if not snapshot or type(snapshot.Records) ~= "table" or not CachedRoot then return nil end
    local best, bestDist, bestRarity = nil, math.huge, nil
    for i = 1, #snapshot.Records do
        local r = snapshot.Records[i]
        local wanted, rarity = isTargetRecord(r)
        if wanted and not isCooling(r.Uid) then
            local pos = recordPosition(r)
            if pos then
                local d = (CachedRoot.Position - pos).Magnitude
                if d < bestDist then best = r; bestDist = d; bestRarity = rarity end
            end
        end
    end
    if not best then return nil end
    return {
        Record = best, Uid = best.Uid, AreaId = best.AreaId,
        AssetCategory = best.AssetCategory, Rarity = bestRarity,
        Position = recordPosition(best), Distance = bestDist,
    }
end

local function verifyUidInSnapshot(uid)
    local snap = requestSnapshot("CLAIM_VERIFY")
    if not snap then return nil, nil end
    for i = 1, #snap.Records do
        local r = snap.Records[i]
        if type(r) == "table" and r.State == "Slot" and r.Uid == uid then
            return true, snap
        end
    end
    return false, snap
end

local function reacquireUid(uid)
    local snapshot = requestSnapshot("REACQUIRE")
    if not snapshot then return nil end
    for i = 1, #snapshot.Records do
        local r = snapshot.Records[i]
        if type(r) == "table" and r.Uid == uid and r.State == "Slot" then
            local wanted, rarity = isTargetRecord(r)
            if wanted then
                return {
                    Record = r, Uid = r.Uid, AreaId = r.AreaId,
                    AssetCategory = r.AssetCategory, Rarity = rarity,
                    Position = recordPosition(r),
                }
            end
        end
    end
    return nil
end

------------------------------------------------------------
-- HOME RECOVERY
------------------------------------------------------------
local finishRestock

local function navigateHome()
    if not alive() or not CachedRoot then return false, "NO_CHARACTER" end
    if isGameplaySide(CachedRoot.Position) == true then
        local inside = planePoint(CachedRoot.Position, CONFIG.EntrySigned, CONFIG.EntryY)
        if inside then
            local ok = segmentedTween(inside)
            if not ok then return false, "CROSS_INSIDE_FAIL" end
        end
        local _, cr = characterState()
        if not cr then return false, "NO_ROOT" end
        local outside = planePoint(cr.Position, CONFIG.OutsideSigned, CONFIG.OutsideY)
        if outside then
            local ok = segmentedTween(outside)
            if not ok then return false, "CROSS_OUTSIDE_FAIL" end
        end
    end
    local home = getHomeTarget()
    if not home then return false, "NO_HOME_TARGET" end
    local _, root = characterState()
    if root and (root.Position - home).Magnitude <= 5 then return true, "ALREADY_HOME" end
    local ok = segmentedTween(home)
    return ok, ok and "HOME_REACHED" or "HOME_FAIL"
end

local function startRecovery(reason)
    if not Running then return end
    State.RecoveryGeneration += 1
    local generation = State.RecoveryGeneration
    State.RecoveryRunning = true
    State.RecoverySucceeded = false

    if State.Restocking or State.RestockPending then
        State.Phase = "RESTOCK_RETURNING"
    else
        State.Phase = "RECOVERY_RETURNING"
    end

    task.spawn(function()
        local ok, why = navigateHome()
        if not Running or State.RecoveryGeneration ~= generation then return end

        State.RecoveryRunning = false

        if ok then
            State.RecoverySucceeded = true
            if State.Restocking or State.RestockPending then
                State.Phase = "RESTOCK_SAFE"
            else
                State.Phase = "READY"
                -- PATCH: immediate probe after recovery (no 30s idle wait)
                State.ProbeGeneration += 1
                Wake("RECOVERY_RESUME")
            end
        else
            State.RecoverySucceeded = false
            State.RecoveryFailures += 1
            State.LastError = tostring(why)
            if State.Restocking then
                State.Phase = "RESTOCK_RECOVERY_FAILED"
            else
                State.Phase = "RECOVERY_FAILED"
            end
            -- PATCH: one retry after 3s
            scheduleTimer("RECOVERY_RETRY", 3, function()
                if not Running or State.RecoveryRunning or State.RecoverySucceeded then return end
                if not alive() then return end
                startRecovery("RECOVERY_RETRY")
            end)
        end

        Wake("RECOVERY_DONE")

        -- Race fix: wall may have opened while recovery was running
        if State.Restocking and finishRestock then
            task.defer(function()
                if Running and State.Restocking then
                    finishRestock("RECOVERY_DONE")
                end
            end)
        end
    end)
end

------------------------------------------------------------
-- RESTOCK STATE
------------------------------------------------------------
local function wallCollision()
    local obj = Workspace:FindFirstChild("__OBJECTS")
    local areas = obj and obj:FindFirstChild("Areas")
    local wall = areas and areas:FindFirstChild("WallStartCollision")
    if wall and wall:IsA("BasePart") then return wall end
    return nil
end

local function wallVisual()
    local obj = Workspace:FindFirstChild("__OBJECTS")
    local areas = obj and obj:FindFirstChild("Areas")
    local vis = areas and areas:FindFirstChild("WallStartVisual")
    if vis and vis:IsA("BasePart") then return vis end
    return nil
end

local function barrierState()
    local wall = wallCollision()
    if not wall then return "UNKNOWN" end
    return wall.CanCollide and "CLOSED" or "OPEN"
end

local function visualState()
    local vis = wallVisual()
    if not vis then return "UNKNOWN" end
    return vis.Size.Y <= CONFIG.VisualCollapsedY and "COLLAPSED" or "TALL"
end

local function endingSoonLabel()
    local pg = LP:FindFirstChildOfClass("PlayerGui")
    local gui = pg and pg:FindFirstChild("GameResetTimer")
    local ending = gui and gui:FindFirstChild("EndingSoon")
    local main = ending and ending:FindFirstChild("Main")
    local label = main and main:FindFirstChild("TextLabel")
    if label and label:IsA("TextLabel") then return label end
    return nil
end

local function parseEndingSoon(text)
    text = tostring(text or "")
    return tonumber(text:match("[Ii][Nn]%s+(%d+)%s*[Ss]"))
        or tonumber(text:match("^%s*(%d+)%s*[Ss]?%s*$"))
end

local function enterRestock(reason)
    if not Running or State.Restocking then return end
    cancelTimer("PREWARN_EXPIRE")
    State.RestockPending = false
    State.Restocking = true
    State.RestockGeneration += 1
    State.RestockCount += 1
    State.LastRestockReason = tostring(reason)
    State.LastRestockClosedAt = os.clock()
    State.Phase = "RESTOCK_CLOSED"
    invalidateCycle("RESTOCK_" .. tostring(reason))
    State.Carrying = false; State.CarryUid = nil; State.CarryStartedAt = 0
    cancelTimer("CARRY_TIMEOUT")
    startRecovery("RESTOCK_" .. tostring(reason))
    Wake("RESTOCK_ENTER")
    Log("RESTOCK_ENTER", { Reason = reason, Gen = State.RestockGeneration })
end

local function beginPrewarning(reason)
    if not Running or State.Restocking then return end
    if not State.RestockPending then
        State.RestockPending = true
        State.Phase = "RESTOCK_PREWARNING"
        invalidateCycle("PREWARN_" .. tostring(reason))
        startRecovery("PREWARN_" .. tostring(reason))
    end
    scheduleTimer("PREWARN_EXPIRE", CONFIG.PrewarningExpireSeconds, function()
        if not Running or State.Restocking or barrierState() == "CLOSED" then return end
        State.RestockPending = false
        if not State.RecoveryRunning then State.Phase = "READY" end
        Wake("PREWARN_EXPIRED")
    end)
end

finishRestock = function(reason)
    if not Running or not State.Restocking or State.RestockFinishRunning then return false end

    -- PATCH: strict — barrier + visual + alive + not recovering + recovery succeeded
    if barrierState() ~= "OPEN"
        or visualState() ~= "COLLAPSED"
        or not alive()
        or State.RecoveryRunning
        or State.RecoverySucceeded ~= true
    then
        return false
    end

    State.RestockFinishRunning = true
    local generation = State.RestockGeneration
    State.Phase = "RESTOCK_SETTLING"

    scheduleTimer("RESTOCK_FINISH", CONFIG.RestockSettleSeconds, function()
        if not Running or not State.Restocking or State.RestockGeneration ~= generation then
            State.RestockFinishRunning = false; return
        end

        -- Re-check all five
        if barrierState() ~= "OPEN"
            or visualState() ~= "COLLAPSED"
            or not alive()
            or State.RecoveryRunning
            or State.RecoverySucceeded ~= true
        then
            State.RestockFinishRunning = false; return
        end

        State.Phase = "RESTOCK_RECONCILE"

        local snapshot, err = requestSnapshot("RESTOCK_FINISH")
        PendingSnapshot = snapshot

        State.Restocking = false
        State.RestockFinishRunning = false
        State.LastRestockOpenedAt = os.clock()
        State.LastRestockReason = tostring(reason or "OPEN")

        if snapshot then
            if State.LastEligibleCount > 0 then
                State.Phase = "TARGET_READY"
                Wake("RESTOCK_TARGET_READY")
            else
                State.Phase = "NO_EGG"
                scheduleTimer("POST_RESTOCK_PROBE", CONFIG.PostRestockSecondProbeDelay, function()
                    if Running and Enabled and not State.Restocking and not State.RestockPending
                        and State.CycleOwner == nil
                    then
                        State.ProbeGeneration += 1
                        Wake("POST_RESTOCK_PROBE")
                    end
                end)
            end
        else
            State.Phase = "SNAPSHOT_RETRY"
            State.LastError = tostring(err)
            scheduleTimer("POST_RESTOCK_PROBE", CONFIG.PostRestockSecondProbeDelay, function()
                if Running and Enabled and not State.Restocking then
                    State.ProbeGeneration += 1
                    Wake("POST_RESTOCK_PROBE")
                end
            end)
        end

        Wake("RESTOCK_DONE")
        Log("RESTOCK_DONE", { Gen = generation, Eligible = State.LastEligibleCount })
    end)

    return true
end

------------------------------------------------------------
-- RESTOCK WATCHERS
------------------------------------------------------------
local CachedWallRef, CachedVisRef, CachedGUIRef, CachedRemoteRef = nil, nil, nil, nil

local function attachRestockWatchers()
    clearConns(RestockConns)

    local wall = wallCollision()
    if wall then
        addConn(RestockConns, wall:GetPropertyChangedSignal("CanCollide"):Connect(function()
            if not Running then return end
            if wall.CanCollide then enterRestock("WALL_CLOSED")
            else finishRestock("WALL_OPEN") end
        end))
        if wall.CanCollide then enterRestock("STARTUP_WALL_CLOSED") end
    end

    local vis = wallVisual()
    if vis then
        addConn(RestockConns, vis:GetPropertyChangedSignal("Size"):Connect(function()
            if Running and State.Restocking then finishRestock("VISUAL_COLLAPSED") end
        end))
    end

    local label = endingSoonLabel()
    if label then
        local function inspect()
            local sec = parseEndingSoon(label.Text)
            if sec and sec >= 1 and sec <= CONFIG.PrewarningMaxSeconds then
                beginPrewarning("ENDING_SOON_" .. tostring(sec))
            end
        end
        addConn(RestockConns, label:GetPropertyChangedSignal("Text"):Connect(inspect))
        inspect()
    end

    local resetRemote = Network:FindFirstChild("Eggs: AreaEggResetStartCountdown")
    if resetRemote and resetRemote:IsA("RemoteEvent") then
        addConn(RestockConns, resetRemote.OnClientEvent:Connect(function()
            if not Running then return end
            if barrierState() == "CLOSED" then enterRestock("REMOTE_CONFIRMED")
            else Wake("REMOTE_HINT") end
        end))
    end
end

local function cacheWatcherRefs()
    CachedWallRef = wallCollision()
    CachedVisRef = wallVisual()
    CachedGUIRef = endingSoonLabel()
    local remote = Network:FindFirstChild("Eggs: AreaEggResetStartCountdown")
    CachedRemoteRef = remote and remote:IsA("RemoteEvent") and remote or nil
end

local function needsWatcherRepair()
    if wallCollision() ~= CachedWallRef then return true end
    if wallVisual() ~= CachedVisRef then return true end
    if endingSoonLabel() ~= CachedGUIRef then return true end
    local remote = Network:FindFirstChild("Eggs: AreaEggResetStartCountdown")
    local ref = remote and remote:IsA("RemoteEvent") and remote or nil
    if ref ~= CachedRemoteRef then return true end
    for i = 1, #RestockConns do
        if RestockConns[i] and not RestockConns[i].Connected then return true end
    end
    return false
end

------------------------------------------------------------
-- CARRY / CLAIM
------------------------------------------------------------
local function claimMatches(uid)
    if State.LastClaimAt <= 0 then return false end
    if State.LastClaimUid == nil or State.LastClaimUid == uid then return true end
    return false
end

local function waitCarry(uid, generation)
    local deadline = os.clock() + CONFIG.CarryConfirmTimeout
    while os.clock() < deadline do
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        if State.Carrying and (State.CarryUid == nil or State.CarryUid == uid) then return true end
        task.wait(0.03)
    end
    return false, "CARRY_NOT_CONFIRMED"
end

local function returnAndClaim(uid, claimBaseline, generation)
    local _, root = characterState()
    if not root then return false, "NO_ROOT" end

    -- Move to inside point
    State.Phase = "RETURN_INSIDE"
    local inside = planePoint(root.Position, CONFIG.EntrySigned, CONFIG.EntryY)
    if inside then
        local ok = segmentedTween(inside)
        if State.LastClaimAt > claimBaseline and claimMatches(uid) then
            return true, "CLAIM_EARLY_INSIDE"
        end
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        if not ok then return false, "RETURN_INSIDE_FAIL" end
    end

    task.wait(0.05)
    if State.LastClaimAt > claimBaseline and claimMatches(uid) then
        return true, "CLAIM_EARLY"
    end
    if not cycleValid(generation) then return false, "TOKEN_INVALID" end

    -- Move to outside point
    State.Phase = "RETURN_CROSS"
    local _, cr = characterState()
    if not cr then return false, "NO_ROOT" end
    local outside = planePoint(cr.Position, CONFIG.OutsideSigned, CONFIG.OutsideY)
    if outside then
        local ok = segmentedTween(outside)
        if State.LastClaimAt > claimBaseline and claimMatches(uid) then
            return true, "CLAIM_EARLY_CROSS"
        end
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        if not ok then return false, "RETURN_CROSS_FAIL" end
    end

    -- Wait for claim event
    State.Phase = "CLAIM_WAIT"
    local deadline = os.clock() + CONFIG.ClaimTimeout
    while os.clock() < deadline do
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end
        if State.LastClaimAt > claimBaseline and claimMatches(uid) then
            return true, "CLAIM_EVENT"
        end
        if not State.Carrying then
            task.wait(0.3)
            if State.LastClaimAt > claimBaseline and claimMatches(uid) then
                return true, "CLAIM_CARRY_DROPPED"
            end
            break
        end
        task.wait(0.05)
    end

    -- Snapshot fallback
    local stillThere, freshSnapshot = verifyUidInSnapshot(uid)
    if stillThere == false then
        PendingSnapshot = freshSnapshot
        return true, "SNAPSHOT_REMOVED"
    end
    return false, "CLAIM_TIMEOUT"
end

------------------------------------------------------------
-- MAIN CYCLE
------------------------------------------------------------
local function runCycle(owner, suppliedSnapshot)
    local generation = acquireCycle(owner)
    if not generation then return false, "LOCKED" end

    State.CycleRuns += 1
    State.Phase = "SNAPSHOT_SELECT"

    local ok, result, reason = xpcall(function()
        local snapshot = suppliedSnapshot
        if not snapshot then
            snapshot = requestSnapshot(owner .. "_PROBE")
        end
        if not snapshot then return nil, "SNAPSHOT_FAILED" end

        local target = chooseTarget(snapshot)
        if not target then return nil, "NO_TARGET" end

        State.LastTarget = { Uid = target.Uid, Area = target.AreaId, Rarity = target.Rarity }
        Log("TARGET", { Uid = target.Uid, Area = target.AreaId, Rarity = target.Rarity, Dist = target.Distance })

        if not alive() or not CachedRoot then return false, "NO_ROOT" end

        -- Move outside if on gameplay side
        if isGameplaySide(CachedRoot.Position) ~= false then
            State.Phase = "MOVE_OUTSIDE"
            local outside = planePoint(CachedRoot.Position, CONFIG.OutsideSigned, CONFIG.OutsideY)
            if outside then
                local moved = segmentedTween(outside)
                if not moved then return false, "OUTSIDE_FAIL" end
                if not cycleValid(generation) then return false, "TOKEN_INVALID" end
                task.wait(0.05)
            end
        end

        -- Move to entry
        State.Phase = "WALK_ENTRY"
        local ep = entryPoint()
        if ep then
            local moved = segmentedTween(ep)
            if not cycleValid(generation) then return false, "TOKEN_INVALID" end
            if not moved then return false, "ENTRY_FAIL" end
        end
        task.wait(0.10)

        -- Re-verify target
        local fresh = reacquireUid(target.Uid)
        if not fresh then
            markFailed(target.Uid)
            return false, "TARGET_GONE"
        end
        target = fresh

        -- Approach egg with anti-wall
        State.Phase = "APPROACH_EGG"
        local eggPos = target.Position
        if not eggPos then
            markFailed(target.Uid)
            return false, "NO_POSITION"
        end

        local approachOK, approachWhy = antiWallApproach(eggPos, generation)
        if not approachOK then
            if approachWhy == "TOKEN_INVALID" then return false, approachWhy end
            markFailed(target.Uid)
            return false, "APPROACH_" .. tostring(approachWhy)
        end
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end

        -- Re-verify after approach
        fresh = reacquireUid(target.Uid)
        if not fresh then
            markFailed(target.Uid)
            return false, "TARGET_GONE_POST_APPROACH"
        end
        target = fresh

        -- Carry request
        State.Phase = "CARRY_REQUEST"
        local claimBaseline = State.LastClaimAt

        local invokeOK, accepted, message = pcall(function()
            return R_Carry:InvokeServer({ Uid = target.Uid })
        end)
        if not cycleValid(generation) then return false, "TOKEN_INVALID" end

        -- "closer" retry
        if invokeOK and accepted == false and tostring(message):find("closer") then
            for _, off in ipairs({
                Vector3.new(2, 0, 0), Vector3.new(-2, 0, 0),
                Vector3.new(0, 0, 2), Vector3.new(0, 0, -2),
            }) do
                if not cycleValid(generation) then return false, "TOKEN_INVALID" end
                segmentedTween(eggPos + off)
                if not cycleValid(generation) then return false, "TOKEN_INVALID" end
                task.wait(0.05)
                invokeOK, accepted, message = pcall(function()
                    return R_Carry:InvokeServer({ Uid = target.Uid })
                end)
                if not cycleValid(generation) then return false, "TOKEN_INVALID" end
                if accepted == true then break end
            end
        end

        -- Early claim check
        if State.LastClaimAt > claimBaseline and claimMatches(target.Uid) then
            return true, "CLAIM_EARLY_CARRY"
        end

        if not invokeOK or accepted ~= true then
            markFailed(target.Uid)
            return false, "CARRY_REJECTED_" .. tostring(message)
        end

        -- Wait carry confirmation
        State.Phase = "CARRY_CONFIRM"
        local carryOK, carryWhy = waitCarry(target.Uid, generation)
        if not carryOK then
            markFailed(target.Uid)
            return false, carryWhy
        end

        -- Return home + claim
        local claimed, claimWhy = returnAndClaim(target.Uid, claimBaseline, generation)
        if claimed then
            markFailed(target.Uid)
            return true, "SUCCESS"
        end
        if claimWhy == "TOKEN_INVALID" then return false, claimWhy end
        markFailed(target.Uid)
        return false, claimWhy
    end, function(err) return tostring(err) end)

    releaseCycle(generation)

    if not ok then
        State.CycleErrors += 1
        State.LastError = tostring(result)
        State.LastResult = "ERROR"
        State.Phase = "CYCLE_ERROR"
        startRecovery("CYCLE_ERROR")
        return false, "ERROR"
    end

    if result == true then
        State.CycleSuccesses += 1
        State.LastResult = "SUCCESS"
        State.LastError = nil
        State.Phase = "CHAIN_NEXT"
        State.ProbeGeneration += 1
        Wake("CHAIN_NEXT")
        return true, reason
    end

    if result == false then
        State.CycleFailures += 1
        State.LastResult = tostring(reason or "FAILED")
        State.LastError = tostring(reason)
        State.Phase = "FAILED"

        -- NEW: if on gameplay side, go home before retrying
        if alive() and CachedRoot and isGameplaySide(CachedRoot.Position) == true then
            startRecovery("POST_CYCLE_FAIL")
            -- Recovery success bumps ProbeGeneration automatically
        else
            scheduleTimer("FAILURE_RETRY", CONFIG.FailureBackoff, function()
                if Running and Enabled and not State.RestockPending and not State.Restocking then
                    State.ProbeGeneration += 1
                    Wake("FAILURE_RETRY")
                end
            end)
        end

        return false, reason
    end

    State.LastResult = tostring(reason or "NO_TARGET")
    State.Phase = "NO_EGG"
    return nil, reason
end

------------------------------------------------------------
-- IDLE PROBE
------------------------------------------------------------
local function shortestFailureCooldown()
    local now = os.clock()
    local earliest = math.huge
    for uid, expiry in pairs(FailedUntil) do
        if expiry <= now then FailedUntil[uid] = nil
        elseif expiry < earliest then earliest = expiry end
    end
    return earliest < math.huge and (earliest - now) or nil
end

local function scheduleIdleProbe()
    local cooldown = shortestFailureCooldown()
    local delay = cooldown
        and math.min(CONFIG.IdleSnapshotProbeSeconds, math.max(0.05, cooldown))
        or CONFIG.IdleSnapshotProbeSeconds
    scheduleTimer("IDLE_PROBE", delay, function()
        if Running and Enabled and not State.RestockPending and not State.Restocking
            and not State.RecoveryRunning and State.CycleOwner == nil
        then
            State.ProbeGeneration += 1
            Wake("IDLE_PROBE")
        end
    end)
end

------------------------------------------------------------
-- SERVICE LOOP
------------------------------------------------------------
local ConsumedProbeGeneration = -1

local function serviceLoop()
    while Running do
        local seen = WakeVersion

        if not Enabled then
            State.Phase = "DISABLED"
            waitForWake(seen)

        elseif State.RestockPending or State.Restocking then
            waitForWake(seen)

        elseif State.RecoveryRunning then
            waitForWake(seen)

        elseif not alive() then
            State.Phase = "WAITING_RESPAWN"
            waitForWake(seen) 

        elseif State.Phase == "DEATH_COOLDOWN" or State.Phase == "RESPAWNING" then
            waitForWake(seen)

        elseif State.CycleOwner ~= nil then
            waitForWake(seen)

        elseif PendingSnapshot then
            local snapshot = PendingSnapshot
            PendingSnapshot = nil
            runCycle("RESTOCK_SNAPSHOT", snapshot)

        elseif State.ProbeGeneration ~= ConsumedProbeGeneration then
            ConsumedProbeGeneration = State.ProbeGeneration
            runCycle("AUTHORITATIVE", nil)
            if State.Phase == "NO_EGG" then scheduleIdleProbe() end

        else
            if State.Phase ~= "NO_EGG" and State.Phase ~= "READY" then
                State.Phase = "READY"
            end
            scheduleIdleProbe()
            waitForWake(seen)
        end
    end
end

------------------------------------------------------------
-- DEATH / RESPAWN
------------------------------------------------------------
local function hookDeath(hum)
    if DeathConn then pcall(function() DeathConn:Disconnect() end); DeathConn = nil end
    if not hum then return end
    DeathConn = hum.Died:Connect(function()
        if not Running then return end
        State.Deaths += 1
        State.Carrying = false; State.CarryUid = nil; State.CarryStartedAt = 0
        cancelTimer("CARRY_TIMEOUT")
        invalidateCycle("HUMANOID_DIED")
        State.Phase = "WAITING_RESPAWN"
        Wake("HUMANOID_DIED")
        Log("DEATH", { Count = State.Deaths })
    end)
end

refreshCharacter()
if CachedHumanoid then hookDeath(CachedHumanoid) end
if CachedRoot and isGameplaySide(CachedRoot.Position) == false then
    HomePosition = CachedRoot.Position
    HomeCapturedAt = os.clock()
end

addConn(MainConns, LP.CharacterRemoving:Connect(function(char)
    if char ~= CachedCharacter then return end
    State.Carrying = false; State.CarryUid = nil; State.CarryStartedAt = 0
    cancelTimer("CARRY_TIMEOUT")
    invalidateCycle("CHARACTER_REMOVING")
    CachedCharacter = nil; CachedRoot = nil; CachedHumanoid = nil
    CachedRaycastChar = nil
    State.CharacterGeneration += 1
    State.Phase = "WAITING_RESPAWN"
    Wake("CHARACTER_REMOVING")
end))

addConn(MainConns, LP.CharacterAdded:Connect(function(char)
    if not Running then return end
    State.CharacterGeneration += 1
    local gen = State.CharacterGeneration
    CachedCharacter = char; CachedRoot = nil; CachedHumanoid = nil
    CachedRaycastChar = nil
    State.Phase = "RESPAWNING"

    task.spawn(function()
        local root = char:WaitForChild("HumanoidRootPart", 15)
        local hum = char:FindFirstChildOfClass("Humanoid") or char:WaitForChild("Humanoid", 15)
        if not Running or State.CharacterGeneration ~= gen or CachedCharacter ~= char then return end
        CachedRoot = root; CachedHumanoid = hum
        hookDeath(hum)
        pcall(function() CachedHumanoid.WalkSpeed = CONFIG.WalkSpeed end)

        if root and HomePosition == nil and isGameplaySide(root.Position) == false then
            HomePosition = root.Position; HomeCapturedAt = os.clock()
        end

        State.Phase = "DEATH_COOLDOWN"
        scheduleTimer("DEATH_RECOVERY", CONFIG.DeathRecoveryDelay, function()
            if not Running or State.CharacterGeneration ~= gen then return end
            startRecovery("RESPAWN")
        end)
        Wake("CHARACTER_READY")
    end)
end))

------------------------------------------------------------
-- WATCHER REPAIR
------------------------------------------------------------
addConn(MainConns, Workspace.ChildAdded:Connect(function(child)
    if not Running then return end
    if child.Name == "__OBJECTS" then
        CachedSeparationLine = nil
        task.defer(function()
            if Running then attachRestockWatchers(); cacheWatcherRefs() end
        end)
    end
end))

addConn(MainConns, LP.ChildAdded:Connect(function(child)
    if child:IsA("PlayerGui") then
        task.defer(function()
            if Running then attachRestockWatchers(); cacheWatcherRefs() end
        end)
    end
end))

task.spawn(function()
    while Running do
        task.wait(60)
        if not Running then break end
        if needsWatcherRepair() then
            attachRestockWatchers()
            cacheWatcherRefs()
        end
    end
end)

------------------------------------------------------------
-- DIAGNOSTIC
------------------------------------------------------------
local function Diagnostic()
    print("")
    print("═══════════════════════════════════════════")
    print("  SAE V5.1 FINAL (PATCHED) — DIAGNOSTIC")
    print("═══════════════════════════════════════════")
    print("Phase:", State.Phase)
    print("Alive:", alive())
    local _, root, hum = characterState()
    print("Pos:", root and string.format("%.0f,%.0f,%.0f", root.Position.X, root.Position.Y, root.Position.Z) or "nil")
    print("HP:", hum and hum.Health, "WS:", hum and hum.WalkSpeed)
    print("")
    print("─── RESTOCK ───")
    print("RestockPending:", State.RestockPending)
    print("Restocking:", State.Restocking, "Gen:", State.RestockGeneration)
    print("Barrier:", barrierState(), "Visual:", visualState())
    print("Recovery:", State.RecoveryRunning, "Succeeded:", State.RecoverySucceeded)
    print("RestockCount:", State.RestockCount)
    print("")
    print("─── SNAPSHOT ───")
    print("ProbeCount:", State.ProbeCount, "Last:", State.LastProbeReason)
    print("Records:", State.LastSnapshotRecords, "Eligible:", State.LastEligibleCount)
    print("SnapshotError:", State.LastSnapshotError or "none")
    print("")
    print("─── CYCLE ───")
    print("Owner:", State.CycleOwner)
    print("Runs:", State.CycleRuns, "OK:", State.CycleSuccesses,
        "Fail:", State.CycleFailures, "Err:", State.CycleErrors)
    local t = State.LastTarget
    print("Target:", t and (t.Uid .. " " .. t.Rarity .. " " .. t.Area) or "none")
    print("Result:", State.LastResult)
    print("Error:", State.LastError or "none")
    print("")
    print("─── CARRY / CLAIM ───")
    print("Carrying:", State.Carrying, "Uid:", State.CarryUid)
    print("StaleTimeouts:", State.StaleCarryTimeouts)
    print("ClaimUid:", State.LastClaimUid)
    print("Corrections:", State.Corrections)
    print("Deaths:", State.Deaths)
    print("")
    print("─── MOVEMENT ───")
    print("DirectChecks:", State.DirectChecks, "Clear:", State.DirectClear, "Wall:", State.WallDetected)
    print("PathComputes:", State.PathComputes, "OK:", State.PathSuccesses, "Fail:", State.PathFailures)
    print("═══════════════════════════════════════════")
    print("")
end

------------------------------------------------------------
-- API
------------------------------------------------------------
function App:Status()
    local _, root, hum = characterState()
    return {
        Running = Running, Enabled = Enabled, Phase = State.Phase,
        Alive = alive(),
        Position = root and root.Position or nil,
        GameplaySide = root and isGameplaySide(root.Position) or nil,
        HomePosition = HomePosition,
        CycleOwner = State.CycleOwner, CycleGeneration = State.CycleGeneration,
        CycleRuns = State.CycleRuns, CycleSuccesses = State.CycleSuccesses,
        CycleFailures = State.CycleFailures, CycleErrors = State.CycleErrors,
        LastTarget = State.LastTarget, LastResult = State.LastResult, LastError = State.LastError,
        ProbeCount = State.ProbeCount, LastProbeReason = State.LastProbeReason,
        LastSnapshotRecords = State.LastSnapshotRecords,
        LastEligibleCount = State.LastEligibleCount,
        LastSnapshotError = State.LastSnapshotError,
        RestockPending = State.RestockPending, Restocking = State.Restocking,
        RestockCount = State.RestockCount, LastRestockReason = State.LastRestockReason,
        BarrierState = barrierState(), VisualState = visualState(),
        RecoveryRunning = State.RecoveryRunning, RecoverySucceeded = State.RecoverySucceeded,
        RecoveryFailures = State.RecoveryFailures,
        Carrying = State.Carrying, CarryUid = State.CarryUid,
        CarryAge = State.CarryStartedAt > 0 and (os.clock() - State.CarryStartedAt) or 0,
        StaleCarryTimeouts = State.StaleCarryTimeouts,
        LastClaimAt = State.LastClaimAt, LastClaimUid = State.LastClaimUid,
        Corrections = State.Corrections, Deaths = State.Deaths,
        WakeVersion = State.WakeVersion, LastWakeReason = State.LastWakeReason,
    }
end

function App:Diagnostic() Diagnostic() end

function App:RunNow()
    if not Running or not Enabled then return false, "DISABLED" end
    if State.RestockPending or State.Restocking or State.RecoveryRunning
        or State.CycleOwner ~= nil
    then
        return false, "BUSY"
    end
    State.ProbeGeneration += 1
    Wake("MANUAL_RUN")
    return true
end

function App:SetEnabled(value)
    Enabled = (value == true)
    if not Enabled then
        invalidateCycle("DISABLED")
        State.Phase = "DISABLED"
    else
        State.ProbeGeneration += 1
        State.Phase = "READY"
        Wake("ENABLED")
    end
    return Enabled
end

function App:EnableLogging(console, file)
    CONFIG.ConsoleLogs = (console == true)
    CONFIG.FileLogging = (file == true)
end

function App:FlushLogs() FlushLogs() end
function App:CaptureHome() return captureHome() end

function App:SetHomePosition(pos)
    if typeof(pos) ~= "Vector3" then return false, "VECTOR3_REQUIRED" end
    HomePosition = pos; HomeCapturedAt = os.clock()
    return true
end

function App:Stop()
    if not Running then return end
    Running = false; Enabled = false
    State.Phase = "STOPPED"
    TweenGeneration += 1
    State.CycleOwner = nil; State.CycleGeneration += 1
    State.RecoveryGeneration += 1; State.RecoveryRunning = false
    clearConns(RestockConns); clearConns(MainConns)
    if DeathConn then pcall(function() DeathConn:Disconnect() end); DeathConn = nil end
    table.clear(FailedUntil); table.clear(TimerTokens)
    PendingSnapshot = nil
    CachedCharacter = nil; CachedRoot = nil; CachedHumanoid = nil
    CachedRaycastParams = nil; CachedRaycastChar = nil
    CachedSeparationLine = nil
    CachedWallRef = nil; CachedVisRef = nil; CachedGUIRef = nil; CachedRemoteRef = nil
    FlushLogs()
    table.clear(LogLines)
    HomePosition = nil; Directory = nil
    table.clear(baselineFunctions)
    integrityTable = nil
    pcall(function() WakeEvent:Destroy() end)
    if rawget(_G, "SAE_V5") == App then _G.SAE_V5 = nil end
end

------------------------------------------------------------
-- START
------------------------------------------------------------
initBypass()
-- PATCH: release function references after bypass is set up (saves RAM)
table.clear(baselineFunctions)

resolveDirectory(true)
attachRestockWatchers()
cacheWatcherRefs()

task.spawn(serviceLoop)

State.ProbeGeneration += 1
Wake("STARTUP_PROBE")

print("════════════════════════════════════════════════")
print("  SAE V5.1 FINAL (PATCHED)")
print("  Snapshot-as-authority + CFrame @700 + bypass")
print("  TweenSpeed: " .. CONFIG.TweenSpeed .. " | WalkSpeed: " .. CONFIG.WalkSpeed)
print("  ──────────────────────────────────────────")
print("  Snapshot authority (no PlacedEggRenders gate)")
print("  ProbeGeneration service loop")
print("  Strict restock: barrier+visual+alive+recovery")
print("  Recovery→finish race fix")
print("  Recovery retry on failure")
print("  Immediate probe after recovery (no 30s wait)")
print("  UID-verified carry + claim + snapshot reuse")
print("  ──────────────────────────────────────────")
print("  .Status() .Diagnostic() .RunNow()")
print("  .SetEnabled() .EnableLogging() .FlushLogs()")
print("  .CaptureHome() .SetHomePosition() .Stop()")
print("════════════════════════════════════════════════")

return App
