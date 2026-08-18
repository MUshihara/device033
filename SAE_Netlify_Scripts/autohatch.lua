--[[
STEAL AN EGG - AUTO PLACE + AUTO HATCH MANAGER V1.4 / SMART 15-SLOT BATCH + PRIORITY STEAL LOCK
==================================================

VALIDATED FROM THE USER'S NORMAL GAMEPLAY CAPTURE
--------------------------------------------------
Equip:
    EggCmds.RequestEquipTool(uid) -> true

Place:
    EggCmds.RequestPlaceEgg(uid, localCFrame) -> true

Successful placed runtime record:
    record.Placement = {
        LocalCFrame = ...,
        PlacedAt = ...
    }

Hatch:
    EggCmds.RequestHatchEgg(uid) -> true
    PlacedEggRenderer.LocalEggHatchStarted(uid) fires

Normal hatch animation / completion timing observed:
    ~6.06 seconds

Complete:
    EggCmds.RequestCompleteHatchEgg(uid)
        -> true, <unused>, newPetUid

DESIGN
------
* LOW CPU.
* NO FPS changes.
* NO rejoin / teleport.
* NO Firebase.
* NO Workspace scan loop.
* NO GUI clicks.
* NO prompt interaction.
* NO hardcoded plot number.
* V1.3 RAM fix: hatch readiness no longer rebuilds/sorts runtime-record tables every second.
* V1.3 RAM fix: RuntimeOwnerUpdated maintains a tiny placed-UID cache in-place.
* V1.3 RAM fix: produced-pet UID history is bounded instead of growing forever.
* V1.3 RAM fix: debug logging is OFF by default for production farming.
* V1.3: when 2+ UNPLACED owned eggs are waiting, FAST-TWEEN home automatically.
* V1.3: if already home, skip movement and place immediately.
* V1.3: NEVER return while an area/stolen egg is currently being carried.
* V1.3: home destination comes from PlotCmds.GetRespawnPointCFrame() /
  PlotCmds.GetPlotData(), never from a fixed plot number.
* Uses PlotCmds.GetPlotData() for the exact local plot.
* Uses EggCmds runtime records as the source of truth.
* Auto-place is serialized.
* Auto-hatch is serialized.
* Placement only occurs while physically inside the local plot by default.
* Hatching can continue in the background while the farming script leaves.
* RuntimeOwnerUpdated wakes the manager only for the LOCAL player's egg records.
* A tiny readiness worker exists only while local placed eggs exist.

IMPORTANT INTEGRATION POINT
---------------------------
The best final location is inside the egg farming script:

    successful area egg claim
        -> return home confirmed
        -> _G.SAE_AUTO_EGG_MANAGER.ProcessNow("collector_claim")
        -> placement worker places pending owned eggs
        -> collector may leave again

The hatch worker is independent and can hatch ready eggs in the background.

CONTROL
-------
_G.SAE_AUTO_EGG_MANAGER.Status()
_G.SAE_AUTO_EGG_MANAGER.ProcessNow("manual")
_G.SAE_AUTO_EGG_MANAGER.PlaceNow()
_G.SAE_AUTO_EGG_MANAGER.HatchNow()
_G.SAE_AUTO_EGG_MANAGER.SetAutoReturnHome(true/false)
_G.SAE_AUTO_EGG_MANAGER.SetReturnHomeEggThreshold(2)
_G.SAE_AUTO_EGG_MANAGER.SetMaxPlacedEggs(15)
_G.SAE_AUTO_EGG_MANAGER.SetMinFreeSlotsForAwayReturn(5)
_G.SAE_AUTO_EGG_MANAGER.SetPriorityPause(true)
_G.SAE_AUTO_EGG_MANAGER.SetPauseHatchingDuringPriority(false)
_G.SAE_AUTO_EGG_MANAGER.SetHomeTweenSpeed(900)
_G.SAE_AUTO_EGG_MANAGER.Stop()
]]

------------------------------------------------------------
-- SERVICES
------------------------------------------------------------

local Players =
    game:GetService("Players")

local ReplicatedStorage =
    game:GetService("ReplicatedStorage")

local Workspace =
    game:GetService("Workspace")

local TweenService =
    game:GetService("TweenService")

local LP =
    Players.LocalPlayer

while not LP do
    task.wait(0.10)
    LP = Players.LocalPlayer
end

------------------------------------------------------------
-- CONFIG
------------------------------------------------------------

local CONFIG = {
    AutoPlace = true,
    AutoHatch = true,

    --------------------------------------------------------
    -- V1.1 AUTO RETURN HOME BATCH THRESHOLD
    --------------------------------------------------------

    AutoReturnHome = true,

    -- At least this many unplaced eggs must exist before an away-from-base
    -- return is considered.
    ReturnHomeEggThreshold = 2,

    --------------------------------------------------------
    -- V1.4 SMART GARDEN CAP / BATCH REFILL
    --------------------------------------------------------

    -- User-requested soft cap. The manager never intentionally places above 15,
    -- even if the server would allow more.
    MaxPlacedEggs = 15,

    -- Do NOT come home for every single freed slot when a large backlog exists.
    -- While away, wait until at least 5 slots are free (<=10 placed), then return
    -- once and refill toward 15. If already inside the plot, placement may happen
    -- immediately because no movement is required.
    MinFreeSlotsForAwayReturn = 5,

    -- Cheap physical preflight: before returning home, prove that at least one
    -- of the highest-priority unplaced eggs has a valid local placement point.
    MaxSpotPreflightEggs = 4,

    --------------------------------------------------------
    -- V1.4 SECRET / ETERNAL / DIVINE PRIORITY LOCK
    --------------------------------------------------------

    PausePlacementForPriorityAreaEggs = true,

    PriorityRarities = {
        Secret = true,
        Eternal = true,
        Divine = true,
    },

    -- Only while a priority egg is actively blocking placement do we schedule
    -- a tiny delayed recheck. There is no permanent polling loop.
    PriorityRecheckSeconds = 2.5,

    -- main.lua loads autohatch before autosteal. Give the collector enough time
    -- to appear before the first automatic home-return decision.
    CollectorStartupGraceSeconds = 5.0,

    -- Snapshot verification is only used when a home return is actually being
    -- considered, and while a priority lock is active.
    PrioritySnapshotCacheSeconds = 1.0,

    -- Hatching is deliberately allowed while priority eggs exist: it does not
    -- move the character, and it frees garden slots in the background.
    PauseHatchingForPriorityAreaEggs = false,

    -- Prevent repeated movement fights if another script is also moving.
    HomeReturnCooldownSeconds = 3.0,

    --------------------------------------------------------
    -- FAST HOME TWEEN
    --------------------------------------------------------

    -- Studs per second. Intentionally very fast, but still tweened instead
    -- of one-frame teleporting.
    HomeTweenSpeed = 900,

    -- Bounds keep very short trips smooth and very long trips fast.
    HomeTweenMinDuration = 0.06,
    HomeTweenMaxDuration = 0.42,

    -- Linear is predictable and avoids acceleration/deceleration overhead.
    HomeTweenEasingStyle = Enum.EasingStyle.Linear,
    HomeTweenEasingDirection = Enum.EasingDirection.Out,

    -- Short settle after arriving before equip/place calls.
    HomeArrivalDwellSeconds = 0.12,

    -- Small vertical lift above the game's exact respawn/home CFrame.
    HomeVerticalOffset = 2.5,

    -- Safer with the collector: don't try to place while the character is
    -- stealing eggs far away. Placement is a home/base operation.
    RequireInsideOwnPlotForPlacement = true,

    -- V1.1 does not continuously poll position while away. New egg/runtime
    -- events wake the threshold check, and 2+ eggs cause one return-home action.

    PlacementDebounceSeconds = 0.18,
    BetweenPlaceRequests = 0.28,

    -- If the server rejects an attempted position with a position-like reason,
    -- try a few alternative free grid points. Unknown/full errors stop the pass.
    MaxPositionTriesPerEgg = 5,

    -- Never flood the server by attempting an entire giant backlog at once.
    -- A successful runtime update immediately wakes the next pass anyway.
    MaxSuccessfulPlacementsPerPass = 5,

    -- Dynamic plot-relative grid.
    GridStep = 7.5,
    GridMargin = 4.0,

    -- Conservative fallback if PetArea bounds cannot be resolved.
    FallbackHalfX = 18,
    FallbackHalfZ = 12,

    PlacementY = -0.50012,

    -- Collision reservation between placed eggs. Large eggs get more room.
    BaseClearance = 5.5,
    ScaleClearanceFactor = 1.25,

    -- V1.3: readiness checks use the compact placed-UID cache only.
    -- Three seconds is responsive enough for growth while reducing calls
    -- and allocations by ~3x versus the old one-second worker.
    HatchReadyCheckSeconds = 3.0,

    -- Keep only a tiny recent history for Status(). Farming does not need
    -- an unlimited list of every pet UID ever hatched this session.
    ProducedPetUidHistoryLimit = 16,

    -- User capture:
    -- RequestHatchEgg at 50.850
    -- RequestCompleteHatchEgg at 56.906
    -- ~= 6.056 sec
    HatchCompleteDelaySeconds = 6.15,

    HatchCompleteRetrySeconds = 1.0,
    HatchCompleteMaxAttempts = 3,

    HatchRetrySeconds = 2.0,

    Debug = false,
}

------------------------------------------------------------
-- SINGLETON
------------------------------------------------------------

if type(_G.SAE_AUTO_EGG_MANAGER) == "table"
    and type(_G.SAE_AUTO_EGG_MANAGER.Stop) == "function"
then
    pcall(
        _G.SAE_AUTO_EGG_MANAGER.Stop
    )
end

local App = {}
_G.SAE_AUTO_EGG_MANAGER = App

local Running = true
local Started = os.clock()

local Connections = {}

local State = {
    PlacementBusy = false,
    PlacementScheduled = false,

    HomeReturnBusy = false,
    LastHomeReturnAt = -math.huge,
    HomeReturnCount = 0,
    LastHomeReturnReason = nil,
    LastHomeReturnError = nil,
    LastHomeTweenDistance = nil,
    LastHomeTweenDuration = nil,

    -- Updated from EggCmds.AreaEggCarryStateChanged.
    -- V1.3 stores only the boolean; it does not retain the event payload.
    IsCarryingAreaEgg = false,

    HatchWorkerRunning = false,
    HatchBusy = false,
    HatchingUid = nil,

    PlaceSuccess = 0,
    PlaceFail = 0,
    EquipSuccess = 0,
    EquipFail = 0,

    HatchStartSuccess = 0,
    HatchStartFail = 0,
    HatchCompleteSuccess = 0,
    HatchCompleteFail = 0,

    ProducedPetUids = {},

    -- V1.3 compact event-driven runtime cache.
    -- Only UID strings and counts are retained; full runtime snapshots are not.
    RuntimeCacheReady = false,
    RuntimeCacheRevision = 0,
    RuntimeCacheRefreshes = 0,
    LastRuntimeCacheReason = nil,
    PlacedUidList = {},
    PlacedUidSet = {},
    CachedUnplacedCount = 0,
    CachedPlacedCount = 0,

    LastPlaceReason = nil,
    LastPlaceError = nil,
    LastHatchError = nil,

    LocalPlot = nil,
    LocalPlotName = nil,

    LastUnplacedCount = 0,
    LastPlacedCount = 0,
    LastReadyCount = 0,

    -- V1.4 smart-cap / priority state.
    CapacityPaused = false,
    LastCapacityReason = nil,
    LastFreeSlots = CONFIG.MaxPlacedEggs,
    LastPhysicalSpotAvailable = nil,

    PriorityPaused = false,
    LastPriorityReason = nil,
    PriorityPauseCount = 0,
    PriorityRecheckScheduled = false,
    PrioritySnapshotChecks = 0,
    PrioritySnapshotFailures = 0,
    LastPrioritySnapshotAt = 0,
    LastPrioritySnapshotCount = 0,
}

------------------------------------------------------------
-- LOGGING
------------------------------------------------------------

local function log(...)
    if not CONFIG.Debug then
        return
    end

    local parts = {}

    for i = 1, select("#", ...) do
        parts[#parts + 1] =
            tostring(
                select(i, ...)
            )
    end

    print(
        string.format(
            "[SAE-AUTO-EGG][%07.2f] %s",
            os.clock() - Started,
            table.concat(parts, " | ")
        )
    )
end

------------------------------------------------------------
-- REQUIRE HELPERS
------------------------------------------------------------

local function requirePath(path)
    local current =
        ReplicatedStorage

    for segment in
        tostring(path):gmatch("[^%.]+")
    do
        current =
            current
            and current:FindFirstChild(segment)

        if not current then
            return nil,
                "missing:"
                .. tostring(segment)
        end
    end

    local ok, result =
        pcall(
            require,
            current
        )

    if not ok then
        return nil,
            tostring(result)
    end

    return result
end

local EggCmds, EggCmdsError =
    requirePath(
        "Library.Client.EggCmds"
    )

local PlotCmds, PlotCmdsError =
    requirePath(
        "Library.Client.PlotCmds"
    )

local PlacedEggRenderer, PlacedRendererError =
    requirePath(
        "Library.Client.Eggs.PlacedEggRenderer"
    )

if type(EggCmds) ~= "table" then
    error(
        "[SAE-AUTO-EGG] EggCmds unavailable: "
        .. tostring(EggCmdsError)
    )
end

if type(PlotCmds) ~= "table" then
    error(
        "[SAE-AUTO-EGG] PlotCmds unavailable: "
        .. tostring(PlotCmdsError)
    )
end

------------------------------------------------------------
-- SIGNAL HELPER
------------------------------------------------------------

local function connectSignal(
    signal,
    callback
)
    if signal == nil then
        return nil
    end

    local connect =
        signal.Connect

    if type(connect) ~= "function" then
        return nil
    end

    local ok, con =
        pcall(
            connect,
            signal,
            callback
        )

    if not ok then
        ok, con =
            pcall(
                connect,
                callback
            )
    end

    if ok and con then
        Connections[
            #Connections + 1
        ] = con

        return con
    end

    return nil
end

------------------------------------------------------------
-- LOCAL PLOT
------------------------------------------------------------

local function getPlotData()
    local ok, data =
        pcall(
            PlotCmds.GetPlotData
        )

    if not ok
        or type(data) ~= "table"
    then
        return nil,
            tostring(data)
    end

    local plot =
        data.PlotFolder

    if typeof(plot) == "Instance" then
        State.LocalPlot = plot
        State.LocalPlotName = plot.Name
    end

    return data
end

local function getRootPosition()
    local char =
        LP.Character

    local root =
        char
        and char:FindFirstChild(
            "HumanoidRootPart"
        )

    return root
        and root.Position
        or nil
end

local function isInsideOwnPlot()
    if not CONFIG
        .RequireInsideOwnPlotForPlacement
    then
        return true
    end

    local pos =
        getRootPosition()

    if not pos then
        return false
    end

    if type(
        PlotCmds
            .IsWorldPositionWithinLocalPlotBounds
    ) == "function"
    then
        local ok, value =
            pcall(
                PlotCmds
                    .IsWorldPositionWithinLocalPlotBounds,
                pos
            )

        if ok then
            return value == true
        end
    end

    local data =
        getPlotData()

    local plot =
        data
        and data.PlotFolder

    if typeof(plot) ~= "Instance"
        or not plot:IsA("Model")
    then
        return false
    end

    local ok,
        cf,
        size =
        pcall(function()
            local a, b =
                plot:GetBoundingBox()

            return a, b
        end)

    if not ok then
        return false
    end

    local localPos =
        cf:PointToObjectSpace(pos)

    local half =
        size * 0.5

    return
        math.abs(localPos.X)
            <= half.X
        and math.abs(localPos.Z)
            <= half.Z
        and math.abs(localPos.Y)
            <= half.Y + 20
end


------------------------------------------------------------
-- V1.2 EXACT HOME + FAST TWEEN RETURN
------------------------------------------------------------

local function resolveHomeCFrame()
    --------------------------------------------------------
    -- Preferred source: exact game PlotCmds respawn CFrame.
    --------------------------------------------------------

    if type(
        PlotCmds.GetRespawnPointCFrame
    ) == "function"
    then
        local ok, cf =
            pcall(
                PlotCmds.GetRespawnPointCFrame
            )

        if ok
            and typeof(cf) == "CFrame"
        then
            return cf,
                "PlotCmds.GetRespawnPointCFrame"
        end
    end

    --------------------------------------------------------
    -- Second source: GetPlotData() already exposes RespawnPointCFrame
    -- in the user's successful diagnostic.
    --------------------------------------------------------

    local data =
        getPlotData()

    if type(data) == "table"
        and typeof(
            data.RespawnPointCFrame
        ) == "CFrame"
    then
        return
            data.RespawnPointCFrame,
            "PlotData.RespawnPointCFrame"
    end

    --------------------------------------------------------
    -- Final safe local-plot fallback: CenterPoint / plot pivot.
    --------------------------------------------------------

    if type(data) == "table" then
        local center =
            data.CenterPoint

        if typeof(center) == "Instance" then
            if center:IsA("BasePart") then
                return
                    center.CFrame,
                    "PlotData.CenterPoint"

            elseif center:IsA("Model") then
                local ok, cf =
                    pcall(
                        center.GetPivot,
                        center
                    )

                if ok then
                    return cf,
                        "PlotData.CenterPointPivot"
                end
            end
        end

        local plot =
            data.PlotFolder

        if typeof(plot) == "Instance"
            and plot:IsA("Model")
        then
            local ok, cf =
                pcall(
                    plot.GetPivot,
                    plot
                )

            if ok then
                return cf,
                    "PlotData.PlotFolderPivot"
            end
        end
    end

    return nil,
        "home_cframe_unavailable"
end

local function returnHomeForEggBatch(
    unplacedCount,
    reason
)
    if not Running
        or not CONFIG.AutoReturnHome
        or State.HomeReturnBusy
    then
        return false,
            "disabled_or_busy"
    end

    unplacedCount =
        tonumber(unplacedCount) or 0

    if unplacedCount
        < CONFIG.ReturnHomeEggThreshold
    then
        return false,
            "below_threshold"
    end

    if State.IsCarryingAreaEgg then
        return false,
            "carrying_area_egg"
    end

    if isInsideOwnPlot() then
        return true,
            "already_home"
    end

    local elapsed =
        os.clock()
        - State.LastHomeReturnAt

    if elapsed
        < CONFIG.HomeReturnCooldownSeconds
    then
        return false,
            "cooldown"
    end

    local char =
        LP.Character

    local root =
        char
        and char:FindFirstChild(
            "HumanoidRootPart"
        )

    local humanoid =
        char
        and char:FindFirstChildOfClass(
            "Humanoid"
        )

    if not char
        or not root
        or (
            humanoid
            and humanoid.Health <= 0
        )
    then
        return false,
            "character_unavailable"
    end

    local homeCF,
        source =
        resolveHomeCFrame()

    if typeof(homeCF) ~= "CFrame" then
        State.LastHomeReturnError =
            tostring(source)

        return false,
            tostring(source)
    end

    State.HomeReturnBusy = true
    State.LastHomeReturnAt =
        os.clock()

    local destination =
        homeCF
        * CFrame.new(
            0,
            CONFIG.HomeVerticalOffset,
            0
        )

    --------------------------------------------------------
    -- V1.2 FAST TWEEN:
    -- duration = distance / speed, clamped to a tiny safe window.
    --------------------------------------------------------

    local distance =
        (
            root.Position
            - destination.Position
        ).Magnitude

    local duration =
        math.clamp(
            distance
                / math.max(
                    1,
                    CONFIG.HomeTweenSpeed
                ),
            CONFIG.HomeTweenMinDuration,
            CONFIG.HomeTweenMaxDuration
        )

    State.LastHomeTweenDistance =
        distance

    State.LastHomeTweenDuration =
        duration

    local tween = nil

    local ok, err =
        pcall(function()
            root.AssemblyLinearVelocity =
                Vector3.zero

            root.AssemblyAngularVelocity =
                Vector3.zero

            tween =
                TweenService:Create(
                    root,
                    TweenInfo.new(
                        duration,
                        CONFIG.HomeTweenEasingStyle,
                        CONFIG.HomeTweenEasingDirection,
                        0,
                        false,
                        0
                    ),
                    {
                        CFrame = destination,
                    }
                )

            tween:Play()
        end)

    if not ok
        or not tween
    then
        State.HomeReturnBusy = false
        State.LastHomeReturnError =
            tostring(err)

        log(
            "AUTO_HOME_TWEEN_FAILED",
            tostring(err)
        )

        return false,
            tostring(err)
    end

    --------------------------------------------------------
    -- Do not depend forever on Completed:Wait(). The duration is known,
    -- so this bounded wait cannot hang if another movement script cancels it.
    --------------------------------------------------------

    task.wait(
        duration + 0.035
    )

    if not Running then
        pcall(function()
            tween:Cancel()
        end)

        State.HomeReturnBusy = false

        return false,
            "stopped"
    end

    root.AssemblyLinearVelocity =
        Vector3.zero

    root.AssemblyAngularVelocity =
        Vector3.zero

    State.HomeReturnCount += 1
    State.LastHomeReturnReason =
        tostring(reason)

    State.LastHomeReturnError =
        nil

    log(
        "AUTO_HOME_TWEEN",
        "eggs="
            .. tostring(
                unplacedCount
            ),
        "distance="
            .. string.format(
                "%.1f",
                distance
            ),
        "duration="
            .. string.format(
                "%.3f",
                duration
            ),
        "source="
            .. tostring(source),
        "reason="
            .. tostring(reason)
    )

    task.wait(
        CONFIG.HomeArrivalDwellSeconds
    )

    State.HomeReturnBusy = false

    return
        isInsideOwnPlot(),
        "tweened_home"
end


------------------------------------------------------------
-- LOCAL EGG RECORDS
------------------------------------------------------------

local function getLocalRecords()
    if type(
        EggCmds.GetOwnerRuntimeRecords
    ) ~= "function"
    then
        return {}
    end

    local ok, records =
        pcall(
            EggCmds.GetOwnerRuntimeRecords,
            LP.UserId
        )

    if not ok
        or type(records) ~= "table"
    then
        -- Some versions expose local owner as no-arg.
        ok, records =
            pcall(
                EggCmds.GetOwnerRuntimeRecords
            )
    end

    return
        ok
        and type(records) == "table"
        and records
        or {}
end

local function recordScale(record)
    return
        math.max(
            0.1,
            tonumber(
                type(record) == "table"
                and record.AssetScale
            )
            or 1
        )
end

local function isPlaced(record)
    return
        type(record) == "table"
        and type(record.Placement)
            == "table"
        and typeof(
            record.Placement.LocalCFrame
        ) == "CFrame"
end

local function mutationScore(record)
    if type(record) ~= "table" then
        return 0
    end

    local score = 0

    if record.BaseMutation ~= nil then
        score += 2
    end

    if type(record.Mutations) == "table" then
        for _ in pairs(record.Mutations) do
            score += 1
        end
    end

    return score
end

------------------------------------------------------------
-- V1.3 COMPACT RUNTIME CACHE
------------------------------------------------------------

local function clearPlacedUidCache(
    reason
)
    table.clear(
        State.PlacedUidList
    )

    table.clear(
        State.PlacedUidSet
    )

    State.CachedPlacedCount = 0
    State.CachedUnplacedCount = 0
    State.RuntimeCacheReady = true
    State.RuntimeCacheRevision += 1
    State.RuntimeCacheRefreshes += 1
    State.LastRuntimeCacheReason =
        tostring(reason or "clear")
end

local function refreshRuntimeCache(
    records,
    reason
)
    if type(records) ~= "table" then
        records =
            getLocalRecords()
    end

    table.clear(
        State.PlacedUidList
    )

    table.clear(
        State.PlacedUidSet
    )

    local placedCount = 0
    local unplacedCount = 0

    for uid, record in pairs(records) do
        if isPlaced(record) then
            local uidText =
                tostring(uid)

            placedCount += 1

            State.PlacedUidList[
                placedCount
            ] =
                uidText

            State.PlacedUidSet[
                uidText
            ] =
                true
        else
            unplacedCount += 1
        end
    end

    -- Stable order without allocating row tables.
    if placedCount > 1 then
        table.sort(
            State.PlacedUidList
        )
    end

    State.CachedPlacedCount =
        placedCount

    State.CachedUnplacedCount =
        unplacedCount

    State.LastPlacedCount =
        placedCount

    State.LastUnplacedCount =
        unplacedCount

    State.RuntimeCacheReady = true
    State.RuntimeCacheRevision += 1
    State.RuntimeCacheRefreshes += 1
    State.LastRuntimeCacheReason =
        tostring(reason or "refresh")

    return placedCount,
        unplacedCount
end

local function ensureRuntimeCache(
    reason
)
    if State.RuntimeCacheReady then
        return true
    end

    refreshRuntimeCache(
        nil,
        reason or "ensure"
    )

    return true
end

local function removePlacedUidFromCache(
    uid
)
    uid = tostring(uid)

    if not State.PlacedUidSet[uid] then
        return false
    end

    State.PlacedUidSet[uid] = nil

    for index = #State.PlacedUidList,
        1,
        -1
    do
        if State.PlacedUidList[index]
            == uid
        then
            table.remove(
                State.PlacedUidList,
                index
            )
            break
        end
    end

    State.CachedPlacedCount =
        #State.PlacedUidList

    State.LastPlacedCount =
        State.CachedPlacedCount

    State.RuntimeCacheRevision += 1

    return true
end

local function rememberProducedPetUid(
    uid
)
    if uid == nil then
        return
    end

    local list =
        State.ProducedPetUids

    list[#list + 1] =
        tostring(uid)

    local limit =
        math.max(
            1,
            tonumber(
                CONFIG
                    .ProducedPetUidHistoryLimit
            )
            or 16
        )

    while #list > limit do
        table.remove(
            list,
            1
        )
    end
end

local function splitRecords()
    local records =
        getLocalRecords()

    local unplaced = {}
    local placed = {}

    for uid, record in pairs(records) do
        local row = {
            Uid = tostring(uid),
            Record = record,
            Scale = recordScale(record),
            MutationScore =
                mutationScore(record),
        }

        if isPlaced(record) then
            placed[#placed + 1] =
                row
        else
            unplaced[#unplaced + 1] =
                row
        end
    end

    -- Mutation first, then larger eggs, then stable UID order.
    table.sort(
        unplaced,
        function(a, b)
            if a.MutationScore
                ~= b.MutationScore
            then
                return
                    a.MutationScore
                    > b.MutationScore
            end

            if a.Scale ~= b.Scale then
                return a.Scale > b.Scale
            end

            return a.Uid < b.Uid
        end
    )

    table.sort(
        placed,
        function(a, b)
            local at =
                tonumber(
                    a.Record
                    and a.Record.Placement
                    and a.Record.Placement.PlacedAt
                )
                or 0

            local bt =
                tonumber(
                    b.Record
                    and b.Record.Placement
                    and b.Record.Placement.PlacedAt
                )
                or 0

            return at < bt
        end
    )

    State.LastUnplacedCount =
        #unplaced

    State.LastPlacedCount =
        #placed

    return unplaced,
        placed
end

------------------------------------------------------------
-- DYNAMIC PET AREA BOUNDS
------------------------------------------------------------

local function boundsOf(instance)
    if typeof(instance) ~= "Instance" then
        return nil
    end

    if instance:IsA("BasePart") then
        return
            instance.CFrame,
            instance.Size
    end

    if instance:IsA("Model") then
        local ok, cf, size =
            pcall(function()
                local a, b =
                    instance:GetBoundingBox()

                return a, b
            end)

        if ok then
            return cf, size
        end
    end

    local parts = {}

    for _, obj in ipairs(
        instance:GetDescendants()
    ) do
        if obj:IsA("BasePart") then
            parts[#parts + 1] = obj
        end
    end

    if #parts == 0 then
        return nil
    end

    -- Lightweight approximate bounds from part centers.
    local minV =
        Vector3.new(
            math.huge,
            math.huge,
            math.huge
        )

    local maxV =
        Vector3.new(
            -math.huge,
            -math.huge,
            -math.huge
        )

    for _, part in ipairs(parts) do
        local p = part.Position
        local h = part.Size * 0.5

        minV =
            Vector3.new(
                math.min(
                    minV.X,
                    p.X - h.X
                ),
                math.min(
                    minV.Y,
                    p.Y - h.Y
                ),
                math.min(
                    minV.Z,
                    p.Z - h.Z
                )
            )

        maxV =
            Vector3.new(
                math.max(
                    maxV.X,
                    p.X + h.X
                ),
                math.max(
                    maxV.Y,
                    p.Y + h.Y
                ),
                math.max(
                    maxV.Z,
                    p.Z + h.Z
                )
            )
    end

    local center =
        (minV + maxV) * 0.5

    local size =
        maxV - minV

    return
        CFrame.new(center),
        size
end

local function localPlacementBounds()
    local data =
        getPlotData()

    if not data then
        return
            0,
            0,
            CONFIG.FallbackHalfX,
            CONFIG.FallbackHalfZ
    end

    local centerPoint =
        data.CenterPoint

    local petArea =
        data.PetArea

    local petCF,
        petSize =
        boundsOf(petArea)

    if not petCF or not petSize then
        return
            0,
            0,
            CONFIG.FallbackHalfX,
            CONFIG.FallbackHalfZ
    end

    local referenceCF = nil

    if typeof(centerPoint) == "Instance" then
        if centerPoint:IsA("BasePart") then
            referenceCF =
                centerPoint.CFrame

        elseif centerPoint:IsA("Model") then
            local ok, cf =
                pcall(
                    centerPoint.GetPivot,
                    centerPoint
                )

            if ok then
                referenceCF = cf
            end
        end
    end

    if not referenceCF
        and typeof(data.PlotFolder)
            == "Instance"
        and data.PlotFolder:IsA("Model")
    then
        local ok, cf =
            pcall(
                data.PlotFolder.GetPivot,
                data.PlotFolder
            )

        if ok then
            referenceCF = cf
        end
    end

    if not referenceCF then
        return
            0,
            0,
            CONFIG.FallbackHalfX,
            CONFIG.FallbackHalfZ
    end

    local localCenter =
        referenceCF:
            ToObjectSpace(
                petCF
            )
            .Position

    local halfX =
        math.max(
            4,
            petSize.X * 0.5
            - CONFIG.GridMargin
        )

    local halfZ =
        math.max(
            4,
            petSize.Z * 0.5
            - CONFIG.GridMargin
        )

    -- Avoid accidental giant plot bounds from decorative descendants.
    halfX =
        math.min(
            halfX,
            24
        )

    halfZ =
        math.min(
            halfZ,
            20
        )

    return
        localCenter.X,
        localCenter.Z,
        halfX,
        halfZ
end

------------------------------------------------------------
-- FREE POSITION GENERATOR
------------------------------------------------------------

local function occupiedRows(placed)
    local out = {}

    for _, row in ipairs(placed) do
        local placement =
            row.Record
            and row.Record.Placement

        local cf =
            placement
            and placement.LocalCFrame

        if typeof(cf) == "CFrame" then
            out[#out + 1] = {
                X = cf.Position.X,
                Z = cf.Position.Z,
                Scale = row.Scale,
                Uid = row.Uid,
            }
        end
    end

    return out
end

local function freeEnough(
    x,
    z,
    newScale,
    occupied
)
    for _, old in ipairs(occupied) do
        local dx =
            x - old.X

        local dz =
            z - old.Z

        local distance =
            math.sqrt(
                dx * dx
                + dz * dz
            )

        local clearance =
            CONFIG.BaseClearance
            + CONFIG
                .ScaleClearanceFactor
            * (
                newScale
                + old.Scale
            )

        if distance < clearance then
            return false
        end
    end

    return true
end

local function buildCandidates(
    newScale,
    placed
)
    local centerX,
        centerZ,
        halfX,
        halfZ =
        localPlacementBounds()

    local occupied =
        occupiedRows(placed)

    local candidates = {}

    local step =
        CONFIG.GridStep

    local xMin =
        centerX - halfX

    local xMax =
        centerX + halfX

    local zMin =
        centerZ - halfZ

    local zMax =
        centerZ + halfZ

    local x =
        xMin

    while x <= xMax + 0.01 do
        local z =
            zMin

        while z <= zMax + 0.01 do
            if freeEnough(
                x,
                z,
                newScale,
                occupied
            )
            then
                candidates[
                    #candidates + 1
                ] = {
                    X = x,
                    Z = z,
                    CenterDistance =
                        (x - centerX) ^ 2
                        + (z - centerZ) ^ 2,
                }
            end

            z += step
        end

        x += step
    end

    table.sort(
        candidates,
        function(a, b)
            return
                a.CenterDistance
                < b.CenterDistance
        end
    )

    return candidates
end


------------------------------------------------------------
-- V1.4 CHEAP PHYSICAL SLOT PREFLIGHT
------------------------------------------------------------

local function hasFreeCandidate(
    newScale,
    placed
)
    local centerX,
        centerZ,
        halfX,
        halfZ =
        localPlacementBounds()

    local occupied =
        occupiedRows(placed)

    local step =
        CONFIG.GridStep

    local x =
        centerX - halfX

    local found = false

    while x <= centerX + halfX + 0.01
        and not found
    do
        local z =
            centerZ - halfZ

        while z <= centerZ + halfZ + 0.01 do
            if freeEnough(
                x,
                z,
                newScale,
                occupied
            )
            then
                found = true
                break
            end

            z += step
        end

        x += step
    end

    table.clear(occupied)

    return found
end

local function placementCapacityState(
    unplaced,
    placed,
    isAway
)
    local placedCount =
        type(placed) == "table"
        and #placed
        or 0

    local freeSlots =
        math.max(
            0,
            CONFIG.MaxPlacedEggs
            - placedCount
        )

    State.LastFreeSlots =
        freeSlots

    if placedCount
        >= CONFIG.MaxPlacedEggs
    then
        State.CapacityPaused = true
        State.LastCapacityReason =
            "soft_cap_"
            .. tostring(
                CONFIG.MaxPlacedEggs
            )
        State.LastPhysicalSpotAvailable =
            false

        return false,
            State.LastCapacityReason
    end

    if type(unplaced) ~= "table"
        or #unplaced == 0
    then
        State.CapacityPaused = true
        State.LastCapacityReason =
            "no_unplaced"
        State.LastPhysicalSpotAvailable =
            false

        return false,
            "no_unplaced"
    end

    if isAway
        and freeSlots
            < CONFIG
                .MinFreeSlotsForAwayReturn
    then
        State.CapacityPaused = true
        State.LastCapacityReason =
            "batch_wait_free_slots_"
            .. tostring(freeSlots)
            .. "_of_"
            .. tostring(
                CONFIG
                    .MinFreeSlotsForAwayReturn
            )
        State.LastPhysicalSpotAvailable =
            nil

        return false,
            State.LastCapacityReason
    end

    local checks =
        math.min(
            #unplaced,
            CONFIG.MaxSpotPreflightEggs
        )

    for index = 1, checks do
        local row =
            unplaced[index]

        if row
            and hasFreeCandidate(
                row.Scale,
                placed
            )
        then
            State.CapacityPaused = false
            State.LastCapacityReason =
                "spot_available"
            State.LastPhysicalSpotAvailable =
                true

            return true,
                "spot_available"
        end
    end

    State.CapacityPaused = true
    State.LastCapacityReason =
        "no_physical_spot"
    State.LastPhysicalSpotAvailable =
        false

    return false,
        "no_physical_spot"
end


local function placementCFrame(
    x,
    z
)
    -- Exact upright -90deg orientation observed in the successful capture:
    --
    -- 0, 0, 1
    -- 0, 1, 0
    -- -1,0, 0
    return CFrame.new(
        x,
        CONFIG.PlacementY,
        z,

        0, 0, 1,
        0, 1, 0,
        -1, 0, 0
    )
end

------------------------------------------------------------
-- POSITION-LIKE ERROR CLASSIFICATION
------------------------------------------------------------

local function looksPositionError(...)
    for i = 1, select("#", ...) do
        local value =
            select(i, ...)

        if type(value) == "string" then
            local text =
                string.lower(value)

            local terms = {
                "position",
                "place",
                "overlap",
                "close",
                "space",
                "bounds",
                "inside",
                "distance",
                "location",
            }

            for _, term in ipairs(terms) do
                if text:find(
                    term,
                    1,
                    true
                )
                then
                    return true
                end
            end
        end
    end

    return false
end

------------------------------------------------------------
-- PLACE ONE
------------------------------------------------------------

local function equipEgg(uid)
    if type(
        EggCmds.RequestEquipTool
    ) ~= "function"
    then
        return false,
            "RequestEquipTool missing"
    end

    local ok,
        success,
        reason =
        pcall(
            EggCmds.RequestEquipTool,
            uid
        )

    if not ok then
        State.EquipFail += 1

        return false,
            tostring(success)
    end

    if success == true then
        State.EquipSuccess += 1

        return true
    end

    State.EquipFail += 1

    return false,
        tostring(reason)
end

local function placeOne(
    eggRow,
    placed
)
    local uid =
        eggRow.Uid

    local equipped,
        equipError =
        equipEgg(uid)

    if not equipped then
        return false,
            "equip:"
            .. tostring(equipError),
            false
    end

    task.wait(0.12)

    local candidates =
        buildCandidates(
            eggRow.Scale,
            placed
        )

    if #candidates == 0 then
        return false,
            "no_free_candidate",
            false
    end

    local tries =
        math.min(
            #candidates,
            CONFIG.MaxPositionTriesPerEgg
        )

    for index = 1, tries do
        local candidate =
            candidates[index]

        local localCF =
            placementCFrame(
                candidate.X,
                candidate.Z
            )

        local ok,
            success,
            reason,
            extra =
            pcall(
                EggCmds.RequestPlaceEgg,
                uid,
                localCF
            )

        if not ok then
            return false,
                tostring(success),
                false
        end

        if success == true then
            State.PlaceSuccess += 1
            State.LastPlaceError = nil

            log(
                "PLACE_OK",
                uid,
                "x="
                    .. string.format(
                        "%.2f",
                        candidate.X
                    ),
                "z="
                    .. string.format(
                        "%.2f",
                        candidate.Z
                    )
            )

            return true,
                nil,
                true
        end

        State.PlaceFail += 1

        local reasonText =
            tostring(
                reason
                or extra
                or "rejected"
            )

        State.LastPlaceError =
            reasonText

        log(
            "PLACE_REJECT",
            uid,
            reasonText,
            "candidate="
                .. tostring(index)
        )

        if not looksPositionError(
            reason,
            extra
        )
        then
            -- Likely capacity/full/state error. Do not spam alternative
            -- coordinates because position probably is not the problem.
            return false,
                reasonText,
                false
        end

        task.wait(
            CONFIG.BetweenPlaceRequests
        )
    end

    return false,
        "all_position_candidates_rejected",
        false
end

------------------------------------------------------------
-- PLACEMENT WORKER
------------------------------------------------------------

local schedulePlacement

------------------------------------------------------------
-- V1.4 PRIORITY AREA-EGG LOCK
------------------------------------------------------------

local PriorityDirectory = nil
local PrioritySnapshotRemote = nil
local PrioritySnapshotCache = {
    At = 0,
    Active = false,
    Count = 0,
    Error = nil,
}

local function resolvePriorityDirectory()
    if PriorityDirectory then
        return PriorityDirectory
    end

    local folder =
        ReplicatedStorage:
            FindFirstChild("Directory")

    local assets =
        folder
        and folder:
            FindFirstChild("Assets")

    if not assets then
        return nil
    end

    local ok,
        result =
        pcall(
            require,
            assets
        )

    if ok
        and type(result)
            == "table"
    then
        PriorityDirectory =
            result.Directory
            or result

        if type(PriorityDirectory)
            == "table"
        then
            return PriorityDirectory
        end
    end

    PriorityDirectory = nil
    return nil
end

local function priorityRarityName(
    category
)
    local directory =
        resolvePriorityDirectory()

    if not directory
        or category == nil
    then
        return nil
    end

    local cfg =
        directory[category]

    local rarity =
        cfg
        and cfg.Rarity

    if type(rarity) == "table" then
        return
            rarity.DisplayName
            or rarity.Name

    elseif type(rarity) == "string" then
        return rarity
    end

    return nil
end

local function collectorPriorityActive()
    local collector =
        rawget(
            _G,
            "SAE_V5"
        )

    if type(collector) ~= "table"
        or type(collector.Status)
            ~= "function"
    then
        if os.clock() - Started
            < CONFIG
                .CollectorStartupGraceSeconds
        then
            return true,
                "collector_startup_grace"
        end

        return false,
            "collector_unavailable"
    end

    local ok,
        status =
        pcall(function()
            return collector:Status()
        end)

    if not ok
        or type(status) ~= "table"
    then
        return false,
            "collector_status_unavailable"
    end

    local eligible =
        tonumber(
            status.LastEligibleCount
        )
        or 0

    if eligible > 0 then
        return true,
            "collector_eligible_"
            .. tostring(eligible)
    end

    local target =
        status.LastTarget

    local rarity =
        type(target) == "table"
        and target.Rarity
        or nil

    if status.CycleOwner ~= nil
        and rarity
        and CONFIG.PriorityRarities[
            tostring(rarity)
        ] == true
    then
        return true,
            "collector_active_"
            .. tostring(rarity)
    end

    return false,
        "collector_clear"
end

local function authoritativePrioritySnapshot(
    force
)
    if not CONFIG
        .PausePlacementForPriorityAreaEggs
    then
        return false,
            "priority_disabled",
            0
    end

    local now =
        os.clock()

    if not force
        and PrioritySnapshotCache.At > 0
        and now
            - PrioritySnapshotCache.At
            <= CONFIG
                .PrioritySnapshotCacheSeconds
    then
        return
            PrioritySnapshotCache.Active,
            PrioritySnapshotCache.Error,
            PrioritySnapshotCache.Count
    end

    if PrioritySnapshotRemote == nil
        or not PrioritySnapshotRemote.Parent
    then
        local network =
            ReplicatedStorage:
                FindFirstChild("Network")

        local remote =
            network
            and network:
                FindFirstChild(
                    "Eggs: RequestAreaEggSnapshot"
                )

        if remote
            and remote:
                IsA("RemoteFunction")
        then
            PrioritySnapshotRemote =
                remote
        end
    end

    if not PrioritySnapshotRemote then
        return nil,
            "snapshot_remote_unavailable",
            0
    end

    State.PrioritySnapshotChecks += 1

    local ok,
        data =
        pcall(function()
            return
                PrioritySnapshotRemote:
                    InvokeServer()
        end)

    if not ok
        or type(data) ~= "table"
        or type(data.Records)
            ~= "table"
    then
        State.PrioritySnapshotFailures += 1

        PrioritySnapshotCache.At = now
        PrioritySnapshotCache.Active = false
        PrioritySnapshotCache.Count = 0
        PrioritySnapshotCache.Error =
            tostring(
                ok
                and "bad_snapshot"
                or data
            )

        State.LastPrioritySnapshotAt =
            now
        State.LastPrioritySnapshotCount =
            0

        return nil,
            PrioritySnapshotCache.Error,
            0
    end

    local count = 0

    for index = 1,
        #data.Records
    do
        local record =
            data.Records[index]

        if type(record) == "table"
            and record.State == "Slot"
        then
            local rarity =
                priorityRarityName(
                    record.AssetCategory
                )

            if rarity
                and CONFIG
                    .PriorityRarities[
                        tostring(rarity)
                    ] == true
            then
                count += 1
            end
        end
    end

    PrioritySnapshotCache.At = now
    PrioritySnapshotCache.Active =
        count > 0
    PrioritySnapshotCache.Count =
        count
    PrioritySnapshotCache.Error =
        count > 0
        and (
            "snapshot_priority_"
            .. tostring(count)
        )
        or "snapshot_clear"

    State.LastPrioritySnapshotAt =
        now
    State.LastPrioritySnapshotCount =
        count

    return
        count > 0,
        PrioritySnapshotCache.Error,
        count
end

local function priorityAreaEggActive(
    forceSnapshot
)
    if not CONFIG
        .PausePlacementForPriorityAreaEggs
    then
        return false,
            "priority_disabled"
    end

    local collectorActive,
        collectorReason =
        collectorPriorityActive()

    if collectorActive then
        return true,
            collectorReason
    end

    -- Keep normal placement/hatching allocation-light:
    -- an authoritative server snapshot is only forced immediately before
    -- an away-from-base home return, or by the temporary priority recheck.
    if forceSnapshot ~= true then
        return false,
            collectorReason
            or "collector_clear"
    end

    local active,
        snapshotReason =
        authoritativePrioritySnapshot(
            true
        )

    if active == true then
        return true,
            snapshotReason
    end

    return false,
        snapshotReason
        or collectorReason
        or "priority_clear"
end

local function schedulePriorityRecheck()
    if not Running
        or State.PriorityRecheckScheduled
    then
        return
    end

    State.PriorityRecheckScheduled =
        true

    task.delay(
        CONFIG.PriorityRecheckSeconds,
        function()
            State.PriorityRecheckScheduled =
                false

            if not Running then
                return
            end

            local active,
                why =
                priorityAreaEggActive(
                    true
                )

            if active then
                State.PriorityPaused =
                    true
                State.LastPriorityReason =
                    tostring(why)

                schedulePriorityRecheck()
                return
            end

            State.PriorityPaused =
                false
            State.LastPriorityReason =
                tostring(
                    why
                    or "priority_cleared"
                )

            schedulePlacement(
                "priority_cleared"
            )
        end
    )
end

local function setPriorityPaused(
    active,
    reason
)
    active =
        active == true

    if active
        and not State.PriorityPaused
    then
        State.PriorityPauseCount += 1
    end

    State.PriorityPaused =
        active

    State.LastPriorityReason =
        tostring(
            reason
            or (
                active
                and "priority_active"
                or "priority_clear"
            )
        )

    if active then
        schedulePriorityRecheck()
    end
end


local function runPlacementPass(
    reason
)
    if not Running
        or not CONFIG.AutoPlace
        or State.PlacementBusy
    then
        return
    end

    State.PlacementBusy = true
    State.LastPlaceReason = reason

    local unplaced,
        placed =
        splitRecords()

    if #unplaced == 0 then
        State.CapacityPaused = false
        State.LastCapacityReason = "no_unplaced"
        State.PlacementBusy = false
        return
    end

    local inside =
        isInsideOwnPlot()

    --------------------------------------------------------
    -- V1.4 PRIORITY LOCK:
    -- Secret / Eternal / Divine always win over a base-return decision.
    -- The authoritative snapshot is only forced while we are away and are
    -- actually considering movement back to base.
    --------------------------------------------------------

    local priorityActive,
        priorityReason =
        priorityAreaEggActive(
            not inside
        )

    if priorityActive then
        setPriorityPaused(
            true,
            priorityReason
        )

        State.PlacementBusy = false
        State.LastPlaceError =
            "priority:"
            .. tostring(
                priorityReason
            )

        return
    end

    setPriorityPaused(
        false,
        priorityReason
    )

    --------------------------------------------------------
    -- V1.4 SMART CAP / PHYSICAL-SPOT PREFLIGHT.
    --------------------------------------------------------

    local capacityOK,
        capacityReason =
        placementCapacityState(
            unplaced,
            placed,
            not inside
        )

    if not capacityOK then
        State.PlacementBusy = false

        -- At the 15 soft-cap or while waiting for the 5-slot refill batch,
        -- the hatch worker remains alive. Every completed hatch naturally
        -- schedules another placement evaluation.
        State.LastPlaceError =
            "capacity:"
            .. tostring(
                capacityReason
            )

        return
    end

    if not inside then
        ----------------------------------------------------
        -- Return only when:
        --   * backlog threshold is met,
        --   * priority area eggs are clear,
        --   * at least MinFreeSlotsForAwayReturn slots are free,
        --   * at least one real physical placement point exists,
        --   * character is not currently carrying an area egg.
        ----------------------------------------------------

        local returned,
            homeReason =
            returnHomeForEggBatch(
                #unplaced,
                reason
            )

        if not returned
            or not isInsideOwnPlot()
        then
            State.PlacementBusy = false

            if homeReason
                ~= "below_threshold"
                and homeReason
                    ~= "carrying_area_egg"
                and homeReason
                    ~= "cooldown"
            then
                State.LastPlaceError =
                    "home:"
                    .. tostring(homeReason)
            end

            return
        end
    end

    local successes = 0

    for _, eggRow in ipairs(unplaced) do
        if not Running then
            break
        end

        if successes
            >= CONFIG
                .MaxSuccessfulPlacementsPerPass
        then
            break
        end

        -- Refresh placed records before each egg so newly occupied spots are
        -- respected and server capacity changes are visible.
        local currentUnplaced,
            currentPlaced =
            splitRecords()

        -- Hard local soft-cap: never intentionally place egg #16.
        if #currentPlaced
            >= CONFIG.MaxPlacedEggs
        then
            State.CapacityPaused = true
            State.LastCapacityReason =
                "soft_cap_"
                .. tostring(
                    CONFIG.MaxPlacedEggs
                )
            State.LastFreeSlots = 0
            break
        end

        -- If a priority target appeared while this pass was already running,
        -- stop placing immediately. Hatching may continue in the background.
        local priorityNow,
            priorityWhy =
            priorityAreaEggActive(
                false
            )

        if priorityNow then
            setPriorityPaused(
                true,
                priorityWhy
            )
            break
        end

        local stillUnplaced = false

        for _, row in ipairs(
            currentUnplaced
        ) do
            if row.Uid == eggRow.Uid then
                eggRow = row
                stillUnplaced = true
                break
            end
        end

        if stillUnplaced then
            local ok,
                err,
                didPlace =
                placeOne(
                    eggRow,
                    currentPlaced
                )

            if didPlace then
                successes += 1

                task.wait(
                    CONFIG.BetweenPlaceRequests
                )

            elseif not ok then
                State.LastPlaceError =
                    err

                -- Stop the pass. Runtime updates / hatch completion will
                -- wake it again when server state changes.
                break
            end
        end
    end

    State.PlacementBusy = false

    -- If successful placements occurred, one coalesced follow-up pass handles
    -- any remaining backlog after replication settles.
    if successes > 0
        and Running
    then
        task.delay(
            0.35,
            function()
                if Running then
                    schedulePlacement(
                        "post_place_followup"
                    )
                end
            end
        )
    end
end

schedulePlacement =
    function(reason)
        if not Running
            or not CONFIG.AutoPlace
            or State.PlacementScheduled
        then
            return
        end

        State.PlacementScheduled =
            true

        task.delay(
            CONFIG.PlacementDebounceSeconds,
            function()
                State.PlacementScheduled =
                    false

                if Running then
                    runPlacementPass(
                        reason
                    )
                end
            end
        )
    end

------------------------------------------------------------
-- HATCH READY
------------------------------------------------------------

local function isReady(uid)
    if type(
        EggCmds.IsLocalEggReady
    ) ~= "function"
    then
        return false
    end

    local ok, ready =
        pcall(
            EggCmds.IsLocalEggReady,
            uid
        )

    return
        ok
        and ready == true
end

local function findReadyPlacedUid()
    ensureRuntimeCache(
        "hatch_ready_check"
    )

    local readyUid = nil
    local readyCount = 0

    -- No runtime snapshot, no row tables, no ready-table allocation.
    for index = 1,
        #State.PlacedUidList
    do
        local uid =
            State.PlacedUidList[
                index
            ]

        if uid
            and isReady(uid)
        then
            readyCount += 1

            if readyUid == nil then
                readyUid = uid
            end
        end
    end

    State.LastReadyCount =
        readyCount

    return readyUid,
        readyCount,
        #State.PlacedUidList
end

------------------------------------------------------------
-- COMPLETE HATCH
------------------------------------------------------------

local function completeHatch(
    uid
)
    for attempt = 1,
        CONFIG.HatchCompleteMaxAttempts
    do
        if not Running then
            return false
        end

        local ok,
            success,
            reason,
            newPetUid =
            pcall(
                EggCmds
                    .RequestCompleteHatchEgg,
                uid
            )

        if ok
            and success == true
        then
            -- Validated return shape:
            -- true, nil, newPetUid
            local producedUid =
                newPetUid

            if producedUid == nil
                and type(reason)
                    == "string"
            then
                -- Defensive alternate executor unpack shape.
                producedUid =
                    reason
            end

            State
                .HatchCompleteSuccess += 1

            State.LastHatchError = nil

            if producedUid ~= nil then
                rememberProducedPetUid(
                    producedUid
                )
            end

            -- Do not wait for a later snapshot to stop checking this UID.
            -- RuntimeOwnerUpdated will reconcile the rest of the cache.
            removePlacedUidFromCache(
                uid
            )

            log(
                "HATCH_COMPLETE_OK",
                uid,
                "newPetUid="
                    .. tostring(
                        producedUid
                    )
            )

            return true,
                producedUid
        end

        State.HatchCompleteFail += 1

        State.LastHatchError =
            tostring(
                reason
                or success
            )

        if attempt
            < CONFIG.HatchCompleteMaxAttempts
        then
            task.wait(
                CONFIG
                    .HatchCompleteRetrySeconds
            )
        end
    end

    log(
        "HATCH_COMPLETE_FAILED",
        uid,
        State.LastHatchError
    )

    return false
end

------------------------------------------------------------
-- START HATCH
------------------------------------------------------------

local function hatchOne(
    uid
)
    if State.HatchBusy
        or not Running
    then
        return false
    end

    State.HatchBusy = true
    State.HatchingUid = uid

    local ok,
        success,
        reason =
        pcall(
            EggCmds.RequestHatchEgg,
            uid
        )

    if not ok
        or success ~= true
    then
        State.HatchStartFail += 1

        State.LastHatchError =
            tostring(
                reason
                or success
            )

        log(
            "HATCH_START_FAILED",
            uid,
            State.LastHatchError
        )

        State.HatchBusy = false
        State.HatchingUid = nil

        return false
    end

    State.HatchStartSuccess += 1
    State.LastHatchError = nil

    log(
        "HATCH_START_OK",
        uid,
        "complete_in="
            .. tostring(
                CONFIG
                    .HatchCompleteDelaySeconds
            )
    )

    task.delay(
        CONFIG.HatchCompleteDelaySeconds,
        function()
            if not Running then
                State.HatchBusy = false
                State.HatchingUid = nil
                return
            end

            completeHatch(uid)

            State.HatchBusy = false
            State.HatchingUid = nil

            -- A completed hatch frees a garden slot and may create the next
            -- pet that the sender/Firebase system will detect independently.
            schedulePlacement(
                "hatch_freed_slot"
            )
        end
    )

    return true
end

------------------------------------------------------------
-- HATCH WORKER
------------------------------------------------------------

local function ensureHatchWorker()
    if not Running
        or not CONFIG.AutoHatch
        or State.HatchWorkerRunning
    then
        return
    end

    ensureRuntimeCache(
        "ensure_hatch_worker"
    )

    if #State.PlacedUidList == 0 then
        return
    end

    State.HatchWorkerRunning = true

    task.spawn(function()
        while Running
            and CONFIG.AutoHatch
        do
            if #State.PlacedUidList
                == 0
            then
                break
            end

            if not State.HatchBusy then
                local pauseHatch = false

                if CONFIG
                    .PauseHatchingForPriorityAreaEggs
                then
                    pauseHatch =
                        select(
                            1,
                            priorityAreaEggActive(
                                false
                            )
                        ) == true
                end

                if not pauseHatch then
                    local readyUid =
                        findReadyPlacedUid()

                    if readyUid ~= nil then
                        hatchOne(
                            readyUid
                        )
                    end
                end
            end

            task.wait(
                CONFIG
                    .HatchReadyCheckSeconds
            )
        end

        State.HatchWorkerRunning =
            false

        -- Event-driven cache updates normally restart this worker.
        -- This tiny check closes the exit race without asking EggCmds
        -- for another runtime snapshot.
        if Running
            and CONFIG.AutoHatch
            and #State.PlacedUidList
                > 0
        then
            task.defer(
                ensureHatchWorker
            )
        end
    end)
end

------------------------------------------------------------
-- LOCAL RUNTIME EVENTS
------------------------------------------------------------

connectSignal(
    EggCmds.RuntimeOwnerUpdated,
    function(ownerUserId, records)
        if not Running then
            return
        end

        if tonumber(ownerUserId)
            ~= LP.UserId
        then
            return
        end

        refreshRuntimeCache(
            records,
            "local_runtime_updated"
        )

        schedulePlacement(
            "local_runtime_updated"
        )

        ensureHatchWorker()
    end
)

connectSignal(
    EggCmds.RuntimeOwnerCleared,
    function(ownerUserId)
        if tonumber(ownerUserId)
            == LP.UserId
        then
            clearPlacedUidCache(
                "local_runtime_cleared"
            )

            schedulePlacement(
                "local_runtime_cleared"
            )
        end
    end
)

if type(PlacedEggRenderer)
    == "table"
then
    connectSignal(
        PlacedEggRenderer
            .LocalEggHatchStarted,
        function(uid)
            if Running then
                log(
                    "LOCAL_HATCH_STARTED_SIGNAL",
                    tostring(uid)
                )
            end
        end
    )
end


------------------------------------------------------------
-- V1.3 AREA-EGG CARRY GUARD
------------------------------------------------------------

connectSignal(
    EggCmds.AreaEggCarryStateChanged,
    function(data)
        if not Running
            or type(data) ~= "table"
        then
            return
        end

        -- Keep only the primitive state needed by the movement guard.
        -- Do not retain the event payload table.
        State.IsCarryingAreaEgg =
            data.IsCarrying == true

        if not State.IsCarryingAreaEgg then
            ------------------------------------------------
            -- A claim/carry just ended. If this produced the second owned
            -- egg, immediately evaluate the threshold without polling.
            ------------------------------------------------

            schedulePlacement(
                "area_egg_carry_ended"
            )
        end
    end
)


------------------------------------------------------------
-- BACKPACK WAKE
------------------------------------------------------------

local Backpack =
    LP:FindFirstChildOfClass(
        "Backpack"
    )

if Backpack then
    Connections[
        #Connections + 1
    ] =
        Backpack.ChildAdded:
        Connect(function(obj)
            if not Running
                or not obj:IsA("Tool")
            then
                return
            end

            local itemType =
                obj:GetAttribute(
                    "ItemType"
                )

            if itemType == "AssetEgg" then
                schedulePlacement(
                    "asset_egg_tool_added"
                )
            end
        end)
end

------------------------------------------------------------
-- PUBLIC API
------------------------------------------------------------

function App.Status()
    ensureRuntimeCache(
        "status"
    )

    -- Status is allocation-light and does not query EggCmds.
    local readyCount =
        State.LastReadyCount

    return {
        Running = Running,

        AutoPlace =
            CONFIG.AutoPlace,

        AutoHatch =
            CONFIG.AutoHatch,

        InsideOwnPlot =
            isInsideOwnPlot(),

        AutoReturnHome =
            CONFIG.AutoReturnHome,

        ReturnHomeEggThreshold =
            CONFIG.ReturnHomeEggThreshold,

        MaxPlacedEggs =
            CONFIG.MaxPlacedEggs,

        MinFreeSlotsForAwayReturn =
            CONFIG.MinFreeSlotsForAwayReturn,

        CurrentFreeSlots =
            State.LastFreeSlots,

        CapacityPaused =
            State.CapacityPaused,

        LastCapacityReason =
            State.LastCapacityReason,

        PhysicalSpotAvailable =
            State.LastPhysicalSpotAvailable,

        PriorityPaused =
            State.PriorityPaused,

        LastPriorityReason =
            State.LastPriorityReason,

        PriorityPauseCount =
            State.PriorityPauseCount,

        PrioritySnapshotChecks =
            State.PrioritySnapshotChecks,

        PrioritySnapshotFailures =
            State.PrioritySnapshotFailures,

        PrioritySnapshotCount =
            State.LastPrioritySnapshotCount,

        PauseHatchingForPriorityAreaEggs =
            CONFIG.PauseHatchingForPriorityAreaEggs,

        HomeReturnBusy =
            State.HomeReturnBusy,

        HomeReturnCount =
            State.HomeReturnCount,

        LastHomeReturnReason =
            State.LastHomeReturnReason,

        LastHomeReturnError =
            State.LastHomeReturnError,

        LastHomeTweenDistance =
            State.LastHomeTweenDistance,

        LastHomeTweenDuration =
            State.LastHomeTweenDuration,

        HomeTweenSpeed =
            CONFIG.HomeTweenSpeed,

        IsCarryingAreaEgg =
            State.IsCarryingAreaEgg,

        LocalPlotName =
            State.LocalPlotName,

        UnplacedEggs =
            State.CachedUnplacedCount,

        PlacedEggs =
            State.CachedPlacedCount,

        ReadyEggs =
            readyCount,

        RuntimeCacheRevision =
            State.RuntimeCacheRevision,

        RuntimeCacheRefreshes =
            State.RuntimeCacheRefreshes,

        LastRuntimeCacheReason =
            State.LastRuntimeCacheReason,

        HatchReadyCheckSeconds =
            CONFIG.HatchReadyCheckSeconds,

        ProducedPetUidHistoryLimit =
            CONFIG.ProducedPetUidHistoryLimit,

        PlacementBusy =
            State.PlacementBusy,

        HatchWorkerRunning =
            State.HatchWorkerRunning,

        HatchBusy =
            State.HatchBusy,

        HatchingUid =
            State.HatchingUid,

        PlaceSuccess =
            State.PlaceSuccess,

        PlaceFail =
            State.PlaceFail,

        EquipSuccess =
            State.EquipSuccess,

        EquipFail =
            State.EquipFail,

        HatchStartSuccess =
            State.HatchStartSuccess,

        HatchStartFail =
            State.HatchStartFail,

        HatchCompleteSuccess =
            State.HatchCompleteSuccess,

        HatchCompleteFail =
            State.HatchCompleteFail,

        ProducedPetUids =
            table.clone(
                State.ProducedPetUids
            ),

        LastPlaceError =
            State.LastPlaceError,

        LastHatchError =
            State.LastHatchError,

        OptimizerV7Present =
            type(
                _G.SAE_SENDER_ULTRA_V7
            ) == "table",

        OptimizerV6Present =
            type(
                _G.SAE_SENDER_ULTRA_V6
            ) == "table",

        FPSManaged =
            false,

        RejoinManaged =
            false,

        FirebaseManaged =
            false,
    }
end

function App.ProcessNow(reason)
    if not Running then
        return false
    end

    schedulePlacement(
        tostring(
            reason
            or "manual_process"
        )
    )

    ensureHatchWorker()

    return true
end

function App.PlaceNow()
    if not Running then
        return false
    end

    schedulePlacement(
        "manual_place"
    )

    return true
end

function App.HatchNow()
    if not Running then
        return false
    end

    ensureHatchWorker()

    return true
end

function App.SetAutoReturnHome(value)
    CONFIG.AutoReturnHome =
        value == true

    return CONFIG.AutoReturnHome
end

function App.SetHomeTweenSpeed(value)
    local speed =
        tonumber(value)

    if not speed then
        return CONFIG.HomeTweenSpeed
    end

    CONFIG.HomeTweenSpeed =
        math.clamp(
            speed,
            100,
            2000
        )

    return CONFIG.HomeTweenSpeed
end

function App.SetReturnHomeEggThreshold(value)
    local n =
        math.floor(
            tonumber(value) or 2
        )

    CONFIG.ReturnHomeEggThreshold =
        math.max(
            1,
            n
        )

    schedulePlacement(
        "home_threshold_changed"
    )

    return
        CONFIG.ReturnHomeEggThreshold
end

function App.SetMaxPlacedEggs(value)
    local n =
        math.floor(
            tonumber(value)
            or CONFIG.MaxPlacedEggs
        )

    CONFIG.MaxPlacedEggs =
        math.max(
            1,
            n
        )

    schedulePlacement(
        "max_placed_changed"
    )

    return CONFIG.MaxPlacedEggs
end

function App.SetMinFreeSlotsForAwayReturn(value)
    local n =
        math.floor(
            tonumber(value)
            or CONFIG
                .MinFreeSlotsForAwayReturn
        )

    CONFIG.MinFreeSlotsForAwayReturn =
        math.clamp(
            n,
            1,
            CONFIG.MaxPlacedEggs
        )

    schedulePlacement(
        "refill_batch_changed"
    )

    return
        CONFIG
            .MinFreeSlotsForAwayReturn
end

function App.SetPriorityPause(value)
    CONFIG
        .PausePlacementForPriorityAreaEggs =
        value == true

    if not CONFIG
        .PausePlacementForPriorityAreaEggs
    then
        setPriorityPaused(
            false,
            "priority_pause_disabled"
        )
        schedulePlacement(
            "priority_pause_disabled"
        )
    else
        schedulePlacement(
            "priority_pause_enabled"
        )
    end

    return
        CONFIG
            .PausePlacementForPriorityAreaEggs
end

function App.SetPauseHatchingDuringPriority(value)
    CONFIG
        .PauseHatchingForPriorityAreaEggs =
        value == true

    ensureHatchWorker()

    return
        CONFIG
            .PauseHatchingForPriorityAreaEggs
end

function App.SetAutoPlace(value)
    CONFIG.AutoPlace =
        value == true

    if CONFIG.AutoPlace then
        schedulePlacement(
            "auto_place_enabled"
        )
    end

    return CONFIG.AutoPlace
end

function App.SetAutoHatch(value)
    CONFIG.AutoHatch =
        value == true

    if CONFIG.AutoHatch then
        ensureHatchWorker()
    end

    return CONFIG.AutoHatch
end

function App.Stop()
    if not Running then
        return
    end

    Running = false

    for _, con in ipairs(
        Connections
    ) do
        pcall(function()
            con:Disconnect()
        end)
    end

    table.clear(
        Connections
    )

    table.clear(
        State.PlacedUidList
    )

    table.clear(
        State.PlacedUidSet
    )

    table.clear(
        State.ProducedPetUids
    )

    log(
        "STOP",
        "placeSuccess="
            .. tostring(
                State.PlaceSuccess
            ),
        "hatchComplete="
            .. tostring(
                State.HatchCompleteSuccess
            )
    )
end

------------------------------------------------------------
-- START
------------------------------------------------------------

getPlotData()

log(
    "START",
    "plot="
        .. tostring(
            State.LocalPlotName
        ),
    "optimizerV7="
        .. tostring(
            type(
                _G.SAE_SENDER_ULTRA_V7
            ) == "table"
        ),
    "optimizerV6Compat="
        .. tostring(
            type(
                _G.SAE_SENDER_ULTRA_V6
            ) == "table"
        ),
    "autoHomeThreshold="
        .. tostring(
            CONFIG.ReturnHomeEggThreshold
        ),
    "maxPlaced="
        .. tostring(
            CONFIG.MaxPlacedEggs
        ),
    "awayRefillFreeSlots="
        .. tostring(
            CONFIG.MinFreeSlotsForAwayReturn
        ),
    "priorityPause="
        .. tostring(
            CONFIG.PausePlacementForPriorityAreaEggs
        ),
    "homeTweenSpeed="
        .. tostring(
            CONFIG.HomeTweenSpeed
        ),
    "fpsManaged=false",
    "rejoinManaged=false"
)

-- One compact startup snapshot initializes the UID cache.
-- After this, RuntimeOwnerUpdated maintains it in-place.
refreshRuntimeCache(
    nil,
    "startup"
)

-- One startup placement pass. After this, runtime/backpack events drive placement.
schedulePlacement(
    "startup"
)

-- Worker only starts if cached placed UIDs currently exist.
ensureHatchWorker()

return App
