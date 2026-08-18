--[[
Steal An Egg - 90-Pet 150M Auto Manager + Automatic 10B Webhook V8.4

LONG-RUN DESIGN
    Runs for the lifetime of the current Roblox client session.
    State is event-driven and remains active until:
      - the account disconnects / client closes, or
      - _G.SAE_90PET_150M_10B_AUTO_V8.Stop() is called.

IMMEDIATE 10B LAYER
    Every newly added / changed inventory UID is checked once.
    If M/s >= 10,000,000,000:
      1. Favorite immediately.
      2. Verify Save.Inventory confirms IsFavorite=true.
      3. Queue exactly one webhook for that UID.
      4. Remember webhook status in getgenv() for the rest of this client session.

90-PET CLEANUP LAYER
    Preserves the validated V7 behavior:
      - Trigger at 90+ inventory.
      - Protect every >=150,000,000 M/s pet.
      - Never sell >=150M/s.
      - Sell only a fresh explicit UID list of verified <150M/s pets.
      - Skip equipped / InFuse low-value pets.
      - Abort selling if deserialize/rate verification fails.

LOW CPU / RAM
    - Save.ConnectForDataChanged event-driven.
    - No RenderStepped / Heartbeat loop.
    - New/changed UID scan only for immediate 10B checks.
    - Headless logging disabled by default.
    - Log serialization is skipped entirely when logging is off.
    - 5-second fallback exists only if Save inventory events are unavailable.
]]

-- =========================
-- CONFIG
-- =========================

-- Existing validated cleanup rules.
local TRIGGER_COUNT = 90
local PROTECT_MPS = 150_000_000

-- New immediate alert threshold.
local ALERT_MPS = 10_000_000_000

-- Webhook:
-- Recommended:
--   getgenv().SAE_WEBHOOK_URL = "YOUR_WEBHOOK_URL"
-- before executing this file.
-- You may also paste it directly below.
local DEFAULT_WEBHOOK_URL = ""
local DEFAULT_WEBHOOK_MENTION = ""

-- V8.3 local fallback:
-- If a 10B+ pet is found but remote delivery is unavailable, keep a
-- local text record so the event is not silently lost.
local LOCAL_ALERT_FALLBACK = true
local LOCAL_ALERT_FILE =
    "SAE_10B_Alerts_" .. tostring(game.Players.LocalPlayer.UserId) .. ".txt"


-- V8.4 AUTOMATIC MODE
-- Once a webhook URL is configured, everything below is automatic.
local AUTO_WEBHOOK_ENABLED = true
local AUTO_10B_PROTECT_ENABLED = true
local AUTO_FLUSH_WAITING_ALERTS = true
local AUTO_90PET_CLEANUP_ENABLED = true

-- Headless defaults for lowest CPU / RAM.
local CONSOLE_LOGS = false
local FILE_LOGGING = false
local MAX_LOG_LINES = 600

local FAVORITE_VERIFY_TIMEOUT = 4.0
local FAVORITE_MAX_ATTEMPTS = 2
local SELL_VERIFY_TIMEOUT = 6.0
local BETWEEN_REQUESTS = 0.18
local EVENT_DEBOUNCE = 0.30

-- Faster than the 90-pet cleanup debounce so a 10B pet is protected first.
local ALERT_EVENT_DEBOUNCE = 0.04
local WEBHOOK_MAX_ATTEMPTS = 3
local WEBHOOK_RETRY_DELAY = 2.0

-- =========================
-- SERVICES / STATE
-- =========================
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

local LocalPlayer = Players.LocalPlayer
local started = os.clock()

local ENV =
    type(getgenv) == "function"
    and getgenv()
    or _G

-- Stop an older copy so re-execution does not stack watchers.
do
    local old =
        rawget(_G, "SAE_90PET_150M_10B_AUTO_V8")
        or rawget(_G, "SAE_90PET_150M_AUTO_V7")
        or rawget(_G, "SAE_50PET_AUTO_V6")

    if type(old) == "table"
        and type(old.Stop) == "function"
    then
        pcall(old.Stop)
    end
end

local effectiveWebhookURL =
    tostring(
        ENV.SAE_WEBHOOK_URL
        or _G.SAE_WEBHOOK_URL
        or DEFAULT_WEBHOOK_URL
        or ""
    )

local effectiveWebhookMention =
    tostring(
        ENV.SAE_WEBHOOK_MENTION
        or _G.SAE_WEBHOOK_MENTION
        or DEFAULT_WEBHOOK_MENTION
        or ""
    )

-- Read configuration dynamically instead of only once during startup.
-- This lets SetWebhook() or a later getgenv().SAE_WEBHOOK_URL assignment
-- take effect without re-executing the whole manager.
local function getWebhookURL()
    local dynamic =
        ENV.SAE_WEBHOOK_URL
        or _G.SAE_WEBHOOK_URL

    if type(dynamic) == "string"
        and dynamic ~= ""
    then
        effectiveWebhookURL =
            dynamic
    end

    return tostring(
        effectiveWebhookURL
        or ""
    )
end

local function getWebhookMention()
    local dynamic =
        ENV.SAE_WEBHOOK_MENTION
        or _G.SAE_WEBHOOK_MENTION

    if type(dynamic) == "string" then
        effectiveWebhookMention =
            dynamic
    end

    return tostring(
        effectiveWebhookMention
        or ""
    )
end

local function webhookConfigured()
    return getWebhookURL() ~= ""
end

-- This table intentionally survives script re-execution for this client.
-- It disappears naturally when the account disconnects / client closes.
ENV.__SAE_10B_ALERT_SESSION =
    ENV.__SAE_10B_ALERT_SESSION
    or {
        WebhookState = {},
        Pending = {},
    }

local sessionAlertState =
    ENV.__SAE_10B_ALERT_SESSION

sessionAlertState.WebhookState =
    sessionAlertState.WebhookState
    or {}

sessionAlertState.Pending =
    sessionAlertState.Pending
    or {}

sessionAlertState.ProtectionState =
    sessionAlertState.ProtectionState
    or {}

local running = true
local processing = false
local highValueProcessing = false

local cycleId = 0
local scheduledCheckId = 0
local scheduledAlertCheckId = 0

local lastProcessedFingerprint = nil

local saveConnection = nil
local equippedConnection = nil

-- Current-inventory lightweight tracking.
-- KnownRaw stores only current UIDs and their raw record reference.
local KnownRaw = {}
local KnownGeneration = {}
local knownScanGeneration = 0

local AlertStats = {
    DeltaScans = 0,
    ChangedUIDs = 0,
    RatedUIDs = 0,
    AlertPetsFound = 0,
    FavoriteVerified = 0,
    FavoriteFailed = 0,
    WebhookQueued = 0,
    WebhookSent = 0,
    WebhookFailed = 0,
}

-- Diagnostic state only. No executor/environment probing occurs at startup.
local LastWebhookTest = {
    Ran = false,
    Ok = nil,
    Error = nil,
    At = nil,
}

local LOG = {}

-- =========================
-- LOGGING
-- =========================

local function serialize(v, depth, seen)
    depth = depth or 0
    seen = seen or {}

    if depth > 4 then
        return "<MAX_DEPTH>"
    end

    local tv = typeof(v)

    if tv == "nil" or tv == "boolean" or tv == "number" then
        return tostring(v)
    elseif tv == "string" then
        return string.format("%q", v)
    elseif tv == "Instance" then
        return "<" .. v.ClassName .. ":" .. v.Name .. ">"
    elseif tv ~= "table" then
        return "<" .. tv .. ":" .. tostring(v) .. ">"
    end

    if seen[v] then
        return "<CYCLE>"
    end

    seen[v] = true

    local parts = {}
    local n = 0

    for k, val in pairs(v) do
        n += 1

        if n > 40 then
            parts[#parts + 1] = "<TRUNCATED>"
            break
        end

        parts[#parts + 1] =
            "[" .. serialize(k, depth + 1, seen) .. "]="
            .. serialize(val, depth + 1, seen)
    end

    seen[v] = nil
    return "{" .. table.concat(parts, ",") .. "}"
end

local function log(tag, payload)
    -- Critical headless optimization:
    -- do not serialize anything when all logging is disabled.
    if not CONSOLE_LOGS and not FILE_LOGGING then
        return
    end

    local line = string.format(
        "[%08.3f] [%s] %s",
        os.clock() - started,
        tostring(tag),
        serialize(payload)
    )

    if FILE_LOGGING and #LOG < MAX_LOG_LINES then
        LOG[#LOG + 1] = line
    end

    if CONSOLE_LOGS then
        print(line)
    end
end

local function saveLog()
    local filename = string.format(
        "StealAnEgg_90Pet_150M_10B_V8_%s.txt",
        LocalPlayer.Name
    )

    if
        FILE_LOGGING
        and type(writefile) == "function"
        and #LOG > 0
    then
        pcall(
            writefile,
            filename,
            table.concat(LOG, "\n")
        )
    end

    return filename
end

-- =========================
-- MODULE LOADER
-- =========================
local function requireAt(root, parts)
    local node = root

    for _, part in ipairs(parts) do
        node = node and node:FindFirstChild(part)
        if not node then
            return nil, "Missing " .. table.concat(parts, ".")
        end
    end

    local ok, result = pcall(require, node)
    if not ok then
        return nil, tostring(result)
    end

    return result
end

local Save, errSave = requireAt(
    ReplicatedStorage,
    {"Library", "Client", "Save"}
)

local Serialization, errSerialization = requireAt(
    ReplicatedStorage,
    {"Library", "Util", "AssetItemSerialization"}
)

local AssetGenerationUtil, errRate = requireAt(
    ReplicatedStorage,
    {"Library", "Util", "AssetGenerationUtil"}
)

local Network, errNetwork = requireAt(
    ReplicatedStorage,
    {"Library", "Client", "Network"}
)

local Constants, errConstants = requireAt(
    ReplicatedStorage,
    {"Library", "Globals", "Constants"}
)

local moduleErrors = {}

if not Save then
    table.insert(moduleErrors, "Save: " .. tostring(errSave))
end

if not Serialization then
    table.insert(moduleErrors, "Serialization: " .. tostring(errSerialization))
end

if not AssetGenerationUtil then
    table.insert(moduleErrors, "AssetGenerationUtil: " .. tostring(errRate))
end

if not Network then
    table.insert(moduleErrors, "Network: " .. tostring(errNetwork))
end

if not Constants then
    table.insert(moduleErrors, "Constants: " .. tostring(errConstants))
end

if #moduleErrors > 0 then
    log("FATAL", {
        Reason = "Required game modules unavailable",
        Errors = moduleErrors,
    })

    saveLog()
    error("[SAE V7] Required game modules unavailable.")
end

local AssetInventory =
    Constants.NETWORK_MAP
    and Constants.NETWORK_MAP.AssetInventory

if not AssetInventory then
    error("[SAE V7] AssetInventory network map missing.")
end

if not AssetInventory.SET_FAVORITE then
    error("[SAE V7] SET_FAVORITE endpoint missing.")
end

if not AssetInventory.SELL_ALL_ASSETS then
    error("[SAE V7] SELL_ALL_ASSETS endpoint missing.")
end

-- =========================
-- INVENTORY HELPERS
-- =========================
local function getFreshSave()
    local data = Save.Get()

    if not data or type(data.Inventory) ~= "table" then
        return nil, nil, "Save.Inventory unavailable"
    end

    return data, data.Inventory
end

local function rawInventoryCount()
    local _, inventory = getFreshSave()

    if not inventory then
        return 0
    end

    local count = 0

    for _ in pairs(inventory) do
        count += 1
    end

    return count
end

local function inventoryFingerprint()
    local data, inventory = getFreshSave()

    if not inventory then
        return nil
    end

    local equipped = data.EquippedAssets or {}
    local equippedSet = {}

    for _, uid in ipairs(equipped) do
        equippedSet[tostring(uid)] = true
    end

    local rows = {}

    for uid, raw in pairs(inventory) do
        local uidText = tostring(uid)
        local inFuse = false

        local ok, item = pcall(
            Serialization.Deserialize,
            raw
        )

        if ok and type(item) == "table" then
            inFuse = item.InFuse == true
        end

        table.insert(
            rows,
            uidText
                .. "|E="
                .. tostring(
                    equippedSet[uidText] == true
                )
                .. "|FUSE="
                .. tostring(inFuse)
        )
    end

    table.sort(rows)

    return table.concat(rows, "||")
end

local function deserialize(raw)
    local ok, item = pcall(Serialization.Deserialize, raw)

    if not ok or type(item) ~= "table" then
        return nil, ok and "Deserialize returned non-table" or tostring(item)
    end

    return item
end

local function getRate(itemData)
    if type(AssetGenerationUtil.GetRate) ~= "function" then
        return nil, "AssetGenerationUtil.GetRate unavailable"
    end

    local ok, rate = pcall(
        AssetGenerationUtil.GetRate,
        itemData,
        0
    )

    if not ok then
        return nil, tostring(rate)
    end

    if type(rate) ~= "number" then
        return nil, "GetRate returned " .. typeof(rate)
    end

    return rate
end

local function scanInventory(label)
    local data, inventory, saveErr = getFreshSave()

    if not data then
        return nil, saveErr
    end

    local equipped = data.EquippedAssets or {}

    local scan = {
        Label = label,
        InventoryCount = 0,
        RateFailures = {},
        AboveThreshold = {},
        AboveThresholdUnprotected = {},
        AboveThresholdFavorite = 0,
        BelowThreshold = {},
    }

    for uid, raw in pairs(inventory) do
        scan.InventoryCount += 1

        local item, deserializeErr = deserialize(raw)

        if not item then
            table.insert(scan.RateFailures, {
                UID = uid,
                Stage = "Deserialize",
                Error = deserializeErr,
            })
        else
            local rate, rateErr = getRate(item)

            if not rate then
                table.insert(scan.RateFailures, {
                    UID = uid,
                    Category = item.Category,
                    Stage = "GetRate",
                    Error = rateErr,
                })
            else
                local record = {
                    UID = uid,
                    Category = item.Category,
                    MoneyPerSecond = rate,
                    IsFavorite = item.IsFavorite == true,
                    Equipped = table.find(equipped, uid) ~= nil,
                    InFuse = item.InFuse == true,
                }

                if rate >= PROTECT_MPS then
                    table.insert(scan.AboveThreshold, record)

                    if record.IsFavorite then
                        scan.AboveThresholdFavorite += 1
                    else
                        table.insert(
                            scan.AboveThresholdUnprotected,
                            record
                        )
                    end
                else
                    table.insert(scan.BelowThreshold, record)
                end
            end
        end
    end

    local function byRateDescending(a, b)
        if a.MoneyPerSecond == b.MoneyPerSecond then
            return a.UID < b.UID
        end

        return a.MoneyPerSecond > b.MoneyPerSecond
    end

    table.sort(scan.AboveThreshold, byRateDescending)
    table.sort(scan.AboveThresholdUnprotected, byRateDescending)
    table.sort(scan.BelowThreshold, byRateDescending)

    return scan
end

local function readFavorite(uid)
    local _, inventory, err = getFreshSave()

    if not inventory then
        return nil, err
    end

    local raw = inventory[uid]

    if type(raw) ~= "table" then
        return nil, "UID missing from Save.Inventory"
    end

    local item, deserializeErr = deserialize(raw)

    if not item then
        return nil, deserializeErr
    end

    return item.IsFavorite == true, item
end

-- =========================
-- FAVORITE STATE HELPERS
-- =========================
local function setFavoriteVerified(
    target,
    desired,
    id,
    stageName,
    index
)
    local verified = false
    local lastError = nil

    for attempt = 1, FAVORITE_MAX_ATTEMPTS do
        local currentFavorite, currentItem =
            readFavorite(target.UID)

        if currentFavorite == desired then
            verified = true
            break
        end

        -- Extra boundary safety before EVER sending favorite=false.
        if desired == false then
            local freshRate, freshRateErr =
                currentItem and getRate(currentItem)
                or nil, "Current Save item unavailable"

            if type(freshRate) ~= "number" then
                return false, {
                    Reason =
                        "Cannot verify fresh MPS before favorite=false",
                    UID = target.UID,
                    Error =
                        freshRateErr
                        or "Fresh rate unavailable",
                }
            end

            if freshRate >= PROTECT_MPS then
                return false, {
                    Reason =
                        "REFUSED favorite=false because fresh rate is protected",
                    UID = target.UID,
                    Category = target.Category,
                    FreshMoneyPerSecond = freshRate,
                    ProtectMPS = PROTECT_MPS,
                }
            end
        end

        local fireOk, fireErr = pcall(function()
            Network.Fire(
                AssetInventory.SET_FAVORITE,
                target.UID,
                desired
            )
        end)

        log("CYCLE_FAVORITE_REQUEST", {
            Cycle = id,
            Stage = stageName,
            Index = index,
            Attempt = attempt,
            UID = target.UID,
            Category = target.Category,
            MoneyPerSecond = target.MoneyPerSecond,
            DesiredFavorite = desired,
            FireOk = fireOk,
            Error = fireOk and nil or tostring(fireErr),
        })

        if not fireOk then
            lastError = tostring(fireErr)
        else
            local deadline =
                os.clock() + FAVORITE_VERIFY_TIMEOUT

            repeat
                task.wait(0.10)

                local favoriteNow =
                    readFavorite(target.UID)

                if favoriteNow == desired then
                    verified = true
                    break
                end
            until os.clock() >= deadline

            if not verified then
                lastError =
                    "Save.Inventory did not confirm IsFavorite="
                    .. tostring(desired)
            end
        end

        if verified then
            break
        end

        task.wait(BETWEEN_REQUESTS)
    end

    if not verified then
        return false, {
            Reason = "Favorite-state verification failed",
            Stage = stageName,
            UID = target.UID,
            Category = target.Category,
            MoneyPerSecond = target.MoneyPerSecond,
            DesiredFavorite = desired,
            Error = lastError,
        }
    end

    log("CYCLE_FAVORITE_VERIFIED", {
        Cycle = id,
        Stage = stageName,
        Index = index,
        UID = target.UID,
        Category = target.Category,
        MoneyPerSecond = target.MoneyPerSecond,
        IsFavorite = desired,
    })

    return true
end

-- =========================
-- IMMEDIATE 10B ALERT LAYER
-- =========================

local function resolveRequestFunction()
    local env =
        type(getgenv) == "function"
        and getgenv()
        or _G

    if type(env.request) == "function" then
        return env.request
    end

    if type(env.http_request) == "function" then
        return env.http_request
    end

    if type(env.syn) == "table"
        and type(env.syn.request) == "function"
    then
        return env.syn.request
    end

    if type(env.http) == "table"
        and type(env.http.request) == "function"
    then
        return env.http.request
    end

    return nil
end

local function formatRate(rate)
    if type(rate) ~= "number" then
        return "Unknown"
    end

    local absRate = math.abs(rate)

    if absRate >= 1e15 then
        return string.format("%.3fQ/s", rate / 1e15)
    elseif absRate >= 1e12 then
        return string.format("%.3fT/s", rate / 1e12)
    elseif absRate >= 1e9 then
        return string.format("%.3fB/s", rate / 1e9)
    elseif absRate >= 1e6 then
        return string.format("%.3fM/s", rate / 1e6)
    end

    return string.format("%.0f/s", rate)
end

local function countWebhookStates()
    local counts = {
        Pending = 0,
        Sent = 0,
        Failed = 0,
        WaitingURL = 0,
    }

    for _, state
        in pairs(sessionAlertState.WebhookState)
    do
        local status =
            type(state) == "table"
            and state.Status
            or state

        if status == "pending" then
            counts.Pending += 1
        elseif status == "sent" then
            counts.Sent += 1
        elseif status == "failed" then
            counts.Failed += 1
        elseif status == "waiting_url" then
            counts.WaitingURL += 1
        end
    end

    return counts
end

local function webhookPost(payload)
    local currentWebhookURL =
        getWebhookURL()

    if currentWebhookURL == "" then
        return false, "Webhook URL is empty"
    end

    local requestFn =
        resolveRequestFunction()

    if not requestFn then
        return false, "Executor HTTP request function unavailable"
    end

    local okEncode, body =
        pcall(
            HttpService.JSONEncode,
            HttpService,
            payload
        )

    if not okEncode then
        return false, "JSONEncode failed: " .. tostring(body)
    end

    local okRequest, response =
        pcall(
            requestFn,
            {
                Url = currentWebhookURL,
                Method = "POST",
                Headers = {
                    ["Content-Type"] = "application/json",
                },
                Body = body,
            }
        )

    if not okRequest then
        return false, tostring(response)
    end

    local statusCode =
        type(response) == "table"
        and (
            response.StatusCode
            or response.Status
            or response.status_code
        )
        or nil

    if statusCode == nil then
        -- Some executors do not expose a status code on successful requests.
        return true
    end

    statusCode =
        tonumber(statusCode)

    if statusCode
        and statusCode >= 200
        and statusCode < 300
    then
        return true
    end

    return false,
        "HTTP "
        .. tostring(statusCode)
end

local function buildWebhookPayload(
    target,
    favoriteVerified,
    favoriteError
)
    local content = nil

    local currentMention =
        getWebhookMention()

    if currentMention ~= "" then
        content = currentMention
    end

    local favoriteText =
        favoriteVerified
        and "YES - Save confirmed"
        or (
            "NO / UNCONFIRMED"
            .. (
                favoriteError
                and (
                    " | "
                    .. tostring(
                        type(favoriteError) == "table"
                        and favoriteError.Reason
                        or favoriteError
                    )
                )
                or ""
            )
        )

    return {
        username = "Steal An Egg - 10B Alert",
        content = content,
        allowed_mentions = {
            parse = {},
        },
        embeds = {
            {
                title = "10B+/s PET FOUND",
                description =
                    "A high-value pet was detected in inventory.",
                fields = {
                    {
                        name = "Account",
                        value =
                            LocalPlayer.Name
                            .. " ("
                            .. tostring(LocalPlayer.UserId)
                            .. ")",
                        inline = false,
                    },
                    {
                        name = "Pet",
                        value =
                            tostring(
                                target.Category
                                or "Unknown"
                            ),
                        inline = true,
                    },
                    {
                        name = "Income",
                        value =
                            formatRate(
                                target.MoneyPerSecond
                            ),
                        inline = true,
                    },
                    {
                        name = "Favorite Protected",
                        value = favoriteText,
                        inline = false,
                    },
                    {
                        name = "UID",
                        value =
                            tostring(target.UID),
                        inline = false,
                    },
                    {
                        name = "Inventory",
                        value =
                            tostring(rawInventoryCount())
                            .. " / trigger "
                            .. tostring(TRIGGER_COUNT),
                        inline = true,
                    },
                    {
                        name = "Server",
                        value =
                            "PlaceId "
                            .. tostring(game.PlaceId)
                            .. "\nJob "
                            .. tostring(game.JobId),
                        inline = false,
                    },
                },
                footer = {
                    text =
                        "Threshold: "
                        .. formatRate(ALERT_MPS)
                        .. " | 90-pet cleanup remains separate",
                },
                timestamp =
                    os.date(
                        "!%Y-%m-%dT%H:%M:%SZ"
                    ),
            },
        },
    }
end

local function appendLocalAlertFallback(record, reason)
    if not LOCAL_ALERT_FALLBACK then
        return false
    end

    if type(writefile) ~= "function" then
        return false
    end

    local line =
        string.format(
            "[%s] Account=%s | UID=%s | Category=%s | MPS=%s | Reason=%s",
            os.date("%Y-%m-%d %H:%M:%S"),
            tostring(LocalPlayer.Name),
            tostring(record and record.UID or "?"),
            tostring(record and record.Category or "?"),
            formatRate(record and record.MoneyPerSecond),
            tostring(reason or "remote delivery unavailable")
        )

    local existing = ""

    if type(readfile) == "function"
        and type(isfile) == "function"
    then
        local okExists, exists =
            pcall(
                isfile,
                LOCAL_ALERT_FILE
            )

        if okExists
            and exists
        then
            local okRead, previous =
                pcall(
                    readfile,
                    LOCAL_ALERT_FILE
                )

            if okRead
                and type(previous) == "string"
            then
                existing =
                    previous
            end
        end
    end

    local newText =
        existing
        .. (
            existing ~= ""
            and "\n"
            or ""
        )
        .. line

    local ok =
        pcall(
            writefile,
            LOCAL_ALERT_FILE,
            newText
        )

    return ok
end

local function sendWebhookForTarget(
    target,
    favoriteVerified,
    favoriteError
)
    if not AUTO_WEBHOOK_ENABLED then
        return
    end

    local uidKey =
        tostring(target.UID)

    local existing =
        sessionAlertState.WebhookState[
            uidKey
        ]

    local existingStatus =
        type(existing) == "table"
        and existing.Status
        or existing

    if existingStatus == "sent"
        or existingStatus == "pending"
    then
        return
    end

    local pendingRecord = {
        UID = target.UID,
        Category = target.Category,
        MoneyPerSecond =
            target.MoneyPerSecond,
        FavoriteVerified =
            favoriteVerified == true,
        FavoriteError =
            favoriteError,
    }

    sessionAlertState.Pending[
        uidKey
    ] =
        pendingRecord

    if not webhookConfigured() then
        sessionAlertState.WebhookState[
            uidKey
        ] = {
            Status = "waiting_url",
            Attempts = 0,
        }

        appendLocalAlertFallback(
            pendingRecord,
            "WEBHOOK_NOT_CONFIGURED"
        )

        return
    end

    sessionAlertState.WebhookState[
        uidKey
    ] = {
        Status = "pending",
        Attempts = 0,
    }

    AlertStats.WebhookQueued += 1

    task.spawn(function()
        local payload =
            buildWebhookPayload(
                pendingRecord,
                pendingRecord.FavoriteVerified,
                pendingRecord.FavoriteError
            )

        local lastError = nil

        for attempt = 1,
            WEBHOOK_MAX_ATTEMPTS
        do
            if not running then
                return
            end

            local state =
                sessionAlertState
                    .WebhookState[
                        uidKey
                    ]

            if type(state) ~= "table" then
                state = {
                    Status = "pending",
                }

                sessionAlertState
                    .WebhookState[
                        uidKey
                    ] = state
            end

            state.Status = "pending"
            state.Attempts = attempt

            local ok, err =
                webhookPost(
                    payload
                )

            if ok then
                state.Status = "sent"
                state.Error = nil
                state.SentAt =
                    os.time()

                sessionAlertState
                    .Pending[
                        uidKey
                    ] = nil

                AlertStats.WebhookSent += 1

                log(
                    "ALERT_WEBHOOK_SENT",
                    {
                        UID =
                            target.UID,
                        Category =
                            target.Category,
                        MPS =
                            target.MoneyPerSecond,
                        Attempt =
                            attempt,
                    }
                )

                return
            end

            lastError =
                tostring(err)

            state.Error =
                lastError

            if attempt
                < WEBHOOK_MAX_ATTEMPTS
            then
                task.wait(
                    WEBHOOK_RETRY_DELAY
                    * attempt
                )
            end
        end

        local state =
            sessionAlertState
                .WebhookState[
                    uidKey
                ]

        if type(state) ~= "table" then
            state = {}

            sessionAlertState
                .WebhookState[
                    uidKey
                ] = state
        end

        state.Status = "failed"
        state.Error = lastError

        appendLocalAlertFallback(
            pendingRecord,
            lastError
        )

        AlertStats.WebhookFailed += 1

        log(
            "ALERT_WEBHOOK_FAILED",
            {
                UID = target.UID,
                Error = lastError,
            }
        )
    end)
end

local function inspectUIDForAlert(
    uid,
    raw,
    reason
)
    if not AUTO_10B_PROTECT_ENABLED then
        return
    end

    local uidKey =
        tostring(uid)

    if sessionAlertState
        .ProtectionState[
            uidKey
        ] == "verified"
    then
        return
    end

    local item, deserializeErr =
        deserialize(raw)

    if not item then
        log(
            "ALERT_DESERIALIZE_FAIL",
            {
                UID = uid,
                Reason = reason,
                Error =
                    deserializeErr,
            }
        )

        return
    end

    local rate, rateErr =
        getRate(item)

    if type(rate) ~= "number" then
        log(
            "ALERT_RATE_FAIL",
            {
                UID = uid,
                Category =
                    item.Category,
                Reason = reason,
                Error = rateErr,
            }
        )

        return
    end

    AlertStats.RatedUIDs += 1

    if rate < ALERT_MPS then
        return
    end

    AlertStats.AlertPetsFound += 1

    local target = {
        UID = uid,
        Category =
            item.Category,
        MoneyPerSecond =
            rate,
        IsFavorite =
            item.IsFavorite == true,
        Equipped = false,
        InFuse =
            item.InFuse == true,
    }

    log(
        "ALERT_10B_FOUND",
        {
            UID = uid,
            Category =
                target.Category,
            MPS = rate,
            Reason = reason,
            AlreadyFavorite =
                target.IsFavorite,
        }
    )

    local favoriteOK,
        favoriteErr =
        setFavoriteVerified(
            target,
            true,
            0,
            "IMMEDIATE_10B",
            1
        )

    if favoriteOK then
        AlertStats
            .FavoriteVerified += 1

        sessionAlertState
            .ProtectionState[
                uidKey
            ] = "verified"
    else
        AlertStats
            .FavoriteFailed += 1

        sessionAlertState
            .ProtectionState[
                uidKey
            ] = "failed"
    end

    -- Exactly one webhook state per UID for this client session.
    -- Even if favorite verification fails, the alert is still valuable;
    -- the webhook explicitly reports the protection status.
    sendWebhookForTarget(
        target,
        favoriteOK,
        favoriteErr
    )
end

local function scanInventoryDeltaForAlerts(
    reason
)
    if not running
        or highValueProcessing
    then
        return
    end

    highValueProcessing = true
    AlertStats.DeltaScans += 1

    local _, inventory, err =
        getFreshSave()

    if not inventory then
        highValueProcessing = false

        log(
            "ALERT_SCAN_FAIL",
            {
                Reason = reason,
                Error = err,
            }
        )

        return
    end

    knownScanGeneration += 1

    local generation =
        knownScanGeneration

    for uid, raw
        in pairs(inventory)
    do
        local uidKey =
            tostring(uid)

        local changed =
            KnownRaw[uidKey]
            ~= raw

        KnownRaw[uidKey] =
            raw

        KnownGeneration[
            uidKey
        ] =
            generation

        if changed then
            AlertStats
                .ChangedUIDs += 1

            inspectUIDForAlert(
                uid,
                raw,
                reason
            )
        end
    end

    -- Prune current-inventory tracking so RAM does not grow with
    -- every ordinary low-value pet ever seen during a long session.
    for uidKey, seenGeneration
        in pairs(KnownGeneration)
    do
        if seenGeneration
            ~= generation
        then
            KnownGeneration[
                uidKey
            ] = nil

            KnownRaw[
                uidKey
            ] = nil
        end
    end

    highValueProcessing = false
end

local function scheduleAlertCheck(
    reason
)
    if not running then
        return
    end

    scheduledAlertCheckId += 1

    local myId =
        scheduledAlertCheckId

    task.delay(
        ALERT_EVENT_DEBOUNCE,
        function()
            if
                not running
                or myId
                    ~= scheduledAlertCheckId
                or highValueProcessing
            then
                return
            end

            scanInventoryDeltaForAlerts(
                reason
            )
        end
    )
end

local function retryPendingWebhooks()
    if not webhookConfigured() then
        return 0
    end

    local queued = 0

    for uidKey, record
        in pairs(
            sessionAlertState.Pending
        )
    do
        local state =
            sessionAlertState
                .WebhookState[
                    uidKey
                ]

        local status =
            type(state) == "table"
            and state.Status
            or state

        if status ~= "sent"
            and status ~= "pending"
        then
            queued += 1

            sendWebhookForTarget(
                record,
                record.FavoriteVerified,
                record.FavoriteError
            )
        end
    end

    return queued
end

local function fastUidFingerprint()
    local _, inventory =
        getFreshSave()

    if not inventory then
        return nil
    end

    local rows = {}

    for uid in pairs(inventory) do
        rows[#rows + 1] =
            tostring(uid)
    end

    table.sort(rows)

    return table.concat(
        rows,
        "|"
    )
end

-- =========================
-- HIGH-VALUE PROTECT STAGE
-- =========================
local function protectHighValuePets(scan, id)
    if #scan.RateFailures > 0 then
        return false, {
            Reason = "Rate failures in protection scan",
            RateFailures = scan.RateFailures,
        }
    end

    local targets = scan.AboveThresholdUnprotected

    log("CYCLE_PROTECT_BEGIN", {
        Cycle = id,
        Threshold = PROTECT_MPS,
        Targets = #targets,
    })

    for index, target in ipairs(targets) do
        local ok, err =
            setFavoriteVerified(
                target,
                true,
                id,
                "PROTECT_HIGH",
                index
            )

        if not ok then
            return false, err
        end

        task.wait(BETWEEN_REQUESTS)
    end

    return true
end

-- =========================
-- LOW-VALUE UNPROTECT STAGE
-- =========================
local function unprotectSellEligibleLowPets(scan, id)
    if #scan.RateFailures > 0 then
        return false, {
            Reason = "Rate failures in low-value unprotect scan",
            RateFailures = scan.RateFailures,
        }
    end

    local targets = {}
    local blocked = {}

    for _, record in ipairs(scan.BelowThreshold) do
        if record.Equipped then
            table.insert(blocked, {
                Reason = "LOW_BLOCKED_EQUIPPED",
                UID = record.UID,
                Category = record.Category,
                MoneyPerSecond = record.MoneyPerSecond,
                IsFavorite = record.IsFavorite,
            })
        elseif record.InFuse then
            table.insert(blocked, {
                Reason = "LOW_BLOCKED_IN_FUSE",
                UID = record.UID,
                Category = record.Category,
                MoneyPerSecond = record.MoneyPerSecond,
                IsFavorite = record.IsFavorite,
            })
        elseif record.IsFavorite then
            table.insert(targets, record)
        end
    end

    log("CYCLE_LOW_UNPROTECT_BEGIN", {
        Cycle = id,
        Threshold = PROTECT_MPS,
        FavoriteLowTargets = #targets,
        BlockedLow = blocked,
    })

    for index, target in ipairs(targets) do
        local ok, err =
            setFavoriteVerified(
                target,
                false,
                id,
                "UNPROTECT_LOW",
                index
            )

        if not ok then
            return false, err
        end

        task.wait(BETWEEN_REQUESTS)
    end

    return true, {
        Unprotected = #targets,
        Blocked = blocked,
    }
end

-- =========================
-- SAFE SELL STAGE
-- =========================
local function buildSafeSellList(scan)
    if #scan.RateFailures > 0 then
        return nil, nil, {
            Reason = "Rate failures before sell",
            RateFailures = scan.RateFailures,
        }
    end

    if #scan.AboveThresholdUnprotected > 0 then
        return nil, nil, {
            Reason = "High-value pets are not fully favorite-protected",
            Unprotected = scan.AboveThresholdUnprotected,
        }
    end

    if scan.AboveThresholdFavorite ~= #scan.AboveThreshold then
        return nil, nil, {
            Reason = "High-value favorite count mismatch",
            HighValue = #scan.AboveThreshold,
            HighValueFavorite = scan.AboveThresholdFavorite,
        }
    end

    local sellUIDs = {}
    local sellDetails = {}
    local skipped = {}

    for _, record in ipairs(scan.BelowThreshold) do
        if record.IsFavorite then
            table.insert(skipped, {
                Reason = "LOW_STILL_FAVORITE_AFTER_UNPROTECT",
                UID = record.UID,
                Category = record.Category,
                MoneyPerSecond = record.MoneyPerSecond,
            })
        elseif record.Equipped then
            table.insert(skipped, {
                Reason = "LOW_BUT_EQUIPPED",
                UID = record.UID,
                Category = record.Category,
                MoneyPerSecond = record.MoneyPerSecond,
            })
        elseif record.InFuse then
            table.insert(skipped, {
                Reason = "LOW_BUT_IN_FUSE",
                UID = record.UID,
                Category = record.Category,
                MoneyPerSecond = record.MoneyPerSecond,
            })
        else
            -- Explicitly proven below threshold.
            table.insert(sellUIDs, record.UID)
            table.insert(sellDetails, record)
        end
    end

    -- Hard final assertion: no high-value UID may ever be sold.
    local lowMap = {}

    for _, record in ipairs(scan.BelowThreshold) do
        lowMap[record.UID] = record
    end

    for _, uid in ipairs(sellUIDs) do
        local record = lowMap[uid]

        if not record then
            return nil, nil, {
                Reason = "Sell UID was not in verified low-value map",
                UID = uid,
            }
        end

        if
            type(record.MoneyPerSecond) ~= "number"
            or record.MoneyPerSecond >= PROTECT_MPS
        then
            return nil, nil, {
                Reason = "Sell safety assertion failed",
                Record = record,
            }
        end
    end

    return sellUIDs, sellDetails, skipped
end

local function sellLowValuePets(scan, id)
    local sellUIDs, sellDetails, skippedOrErr =
        buildSafeSellList(scan)

    if not sellUIDs then
        return false, skippedOrErr
    end

    local skipped = skippedOrErr

    log("CYCLE_SELL_LIST", {
        Cycle = id,
        SellCount = #sellUIDs,
        SellDetails = sellDetails,
        Skipped = skipped,
    })

    if #sellUIDs == 0 then
        return true, {
            Sold = 0,
            Survivors = {},
            Skipped = skipped,
        }
    end

    local targetMap = {}

    for _, record in ipairs(sellDetails) do
        targetMap[record.UID] = record
    end

    local fireOk, fireErr = pcall(function()
        -- Validated V5 sell protocol:
        -- explicit low-value UID list only.
        Network.Fire(
            AssetInventory.SELL_ALL_ASSETS,
            sellUIDs
        )
    end)

    log("CYCLE_SELL_REQUEST", {
        Cycle = id,
        FireOk = fireOk,
        Error = fireOk and nil or tostring(fireErr),
        Count = #sellUIDs,
        UIDs = sellUIDs,
    })

    if not fireOk then
        return false, {
            Reason = "Sell request failed",
            Error = tostring(fireErr),
        }
    end

    local removed = {}
    local survivors = {}
    local deadline = os.clock() + SELL_VERIFY_TIMEOUT

    repeat
        task.wait(0.15)

        local _, inventory = getFreshSave()

        if inventory then
            removed = {}
            survivors = {}

            for uid, record in pairs(targetMap) do
                if inventory[uid] == nil then
                    table.insert(removed, record)
                else
                    table.insert(survivors, record)
                end
            end

            if #survivors == 0 then
                break
            end
        end
    until os.clock() >= deadline

    return true, {
        Requested = #sellUIDs,
        Sold = #removed,
        Survivors = survivors,
        Removed = removed,
        Skipped = skipped,
    }
end

-- =========================
-- FULL CYCLE
-- =========================
local function processFullInventory(triggerReason)
    if not running or processing then
        return
    end

    local count = rawInventoryCount()

    if count < TRIGGER_COUNT then
        lastProcessedFingerprint = nil
        return
    end

    local fingerprint = inventoryFingerprint()

    if
        fingerprint
        and lastProcessedFingerprint
        and fingerprint == lastProcessedFingerprint
    then
        return
    end

    processing = true
    cycleId += 1

    local id = cycleId

    log("CYCLE_START", {
        Cycle = id,
        Trigger = triggerReason,
        InventoryCount = count,
        TriggerCount = TRIGGER_COUNT,
        ProtectMPS = PROTECT_MPS,
    })

    local initial, initialErr =
        scanInventory("CYCLE_" .. id .. "_INITIAL")

    if not initial then
        log("CYCLE_ABORT", {
            Cycle = id,
            Reason = "Initial scan failed",
            Error = initialErr,
            SellSent = false,
        })

        lastProcessedFingerprint = fingerprint
        processing = false
        saveLog()
        return
    end

    if #initial.RateFailures > 0 then
        log("CYCLE_ABORT", {
            Cycle = id,
            Reason = "Initial scan contains unknown/unrated pets",
            RateFailures = initial.RateFailures,
            SellSent = false,
        })

        lastProcessedFingerprint = fingerprint
        processing = false
        saveLog()
        return
    end

    -- 1) FAVORITE / PROTECT
    local protectOk, protectErr =
        protectHighValuePets(initial, id)

    if not protectOk then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "PROTECT",
            Details = protectErr,
            SellSent = false,
        })

        lastProcessedFingerprint = inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    -- 2) GLOBAL FAVORITE VERIFICATION
    task.wait(0.25)

    local protectedScan, protectedErr =
        scanInventory("CYCLE_" .. id .. "_POST_PROTECT")

    if not protectedScan then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "VERIFY",
            Reason = protectedErr,
            SellSent = false,
        })

        lastProcessedFingerprint = inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    if
        #protectedScan.RateFailures > 0
        or #protectedScan.AboveThresholdUnprotected > 0
        or protectedScan.AboveThresholdFavorite
            ~= #protectedScan.AboveThreshold
    then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "VERIFY",
            Reason = "Protection verification did not fully pass",
            RateFailures = protectedScan.RateFailures,
            HighValue = #protectedScan.AboveThreshold,
            HighValueFavorite =
                protectedScan.AboveThresholdFavorite,
            HighValueUnprotected =
                protectedScan.AboveThresholdUnprotected,
            SellSent = false,
        })

        lastProcessedFingerprint = inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    log("CYCLE_PROTECTION_PASS", {
        Cycle = id,
        Threshold = PROTECT_MPS,
        HighValue = #protectedScan.AboveThreshold,
        HighValueFavorite =
            protectedScan.AboveThresholdFavorite,
        HighValueUnprotected = 0,
    })

    -- 3) UNFAVORITE VERIFIED LOW-VALUE PETS THAT ARE SELL-ELIGIBLE
    local lowUnprotectOk, lowUnprotectResult =
        unprotectSellEligibleLowPets(
            protectedScan,
            id
        )

    if not lowUnprotectOk then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "UNPROTECT_LOW",
            Details = lowUnprotectResult,
            SellSent = false,
        })

        lastProcessedFingerprint =
            inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    task.wait(0.25)

    -- 4) FRESH PRE-SELL SCAN
    local preSell, preSellErr =
        scanInventory("CYCLE_" .. id .. "_PRE_SELL")

    if not preSell then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "PRE_SELL",
            Reason = preSellErr,
            SellSent = false,
        })

        lastProcessedFingerprint = inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    if #preSell.RateFailures > 0 then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "PRE_SELL_VERIFY",
            Reason = "Fresh pre-sell scan has unknown rates",
            RateFailures = preSell.RateFailures,
            SellSent = false,
        })

        lastProcessedFingerprint =
            inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    if #preSell.AboveThresholdUnprotected > 0
        or preSell.AboveThresholdFavorite
            ~= #preSell.AboveThreshold
    then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "PRE_SELL_VERIFY",
            Reason =
                "Protected >=150M state changed before sale",
            HighValue =
                #preSell.AboveThreshold,
            HighValueFavorite =
                preSell.AboveThresholdFavorite,
            HighValueUnprotected =
                preSell.AboveThresholdUnprotected,
            SellSent = false,
        })

        lastProcessedFingerprint =
            inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    -- 5) SAFE LOW-VALUE SALE
    local sellOk, sellResult =
        sellLowValuePets(preSell, id)

    if not sellOk then
        log("CYCLE_ABORT", {
            Cycle = id,
            Stage = "SELL",
            Details = sellResult,
        })

        lastProcessedFingerprint = inventoryFingerprint()
            or fingerprint

        processing = false
        saveLog()
        return
    end

    -- 6) FINAL SAFETY VERIFY
    local finalScan, finalErr =
        scanInventory("CYCLE_" .. id .. "_FINAL")

    if not finalScan then
        log("CYCLE_RESULT", {
            Cycle = id,
            Status = "SELL_SENT_FINAL_SCAN_FAILED",
            Error = finalErr,
            SellResult = sellResult,
        })
    else
        local highSafe =
            #finalScan.RateFailures == 0
            and #finalScan.AboveThresholdUnprotected == 0
            and finalScan.AboveThresholdFavorite
                == #finalScan.AboveThreshold

        log("CYCLE_RESULT", {
            Cycle = id,
            Status = highSafe and "PASS" or "REVIEW",
            InventoryBefore = count,
            InventoryAfter = finalScan.InventoryCount,
            HighValue = #finalScan.AboveThreshold,
            HighValueFavorite =
                finalScan.AboveThresholdFavorite,
            HighValueUnprotected =
                #finalScan.AboveThresholdUnprotected,
            SoldBelow150M = sellResult.Sold,
            SellSurvivors = #sellResult.Survivors,
            RemainingBelow150M =
                #finalScan.BelowThreshold,
            SkippedLow = sellResult.Skipped,
        })
    end

    -- Store UID-only final state so favorite attribute changes do not
    -- retrigger a loop. New pets / removed pets change this fingerprint.
    lastProcessedFingerprint =
        inventoryFingerprint() or fingerprint

    processing = false
    saveLog()

    -- If sale brought inventory below 90, re-arm immediately.
    if rawInventoryCount() < TRIGGER_COUNT then
        lastProcessedFingerprint = nil
        log("WATCH_REARMED", {
            Reason = "Inventory is below trigger after cycle",
            InventoryCount = rawInventoryCount(),
        })
    end
end

-- =========================
-- WATCHER
-- =========================

local function scheduleCheck(reason)
    if not running then
        return
    end

    scheduledCheckId += 1
    local myId =
        scheduledCheckId

    task.delay(
        EVENT_DEBOUNCE,
        function()
            if
                not running
                or myId
                    ~= scheduledCheckId
                or processing
            then
                return
            end

            -- Let the immediate 10B protection layer finish first.
            if highValueProcessing then
                task.delay(
                    0.20,
                    function()
                        if running then
                            scheduleCheck(
                                tostring(reason)
                                .. "_AFTER_10B"
                            )
                        end
                    end
                )

                return
            end

            local count =
                rawInventoryCount()

            log(
                "INVENTORY_CHECK",
                {
                    Reason = reason,
                    InventoryCount =
                        count,
                    TriggerCount =
                        TRIGGER_COUNT,
                }
            )

            if count
                < TRIGGER_COUNT
            then
                lastProcessedFingerprint =
                    nil

                return
            end

            processFullInventory(
                reason
            )
        end
    )
end

log(
    "WATCH_START",
    {
        TriggerCount =
            TRIGGER_COUNT,
        ProtectMPS =
            PROTECT_MPS,
        AlertMPS =
            ALERT_MPS,
        InitialInventoryCount =
            rawInventoryCount(),
        WebhookConfigured =
            effectiveWebhookURL
                ~= "",
        FavoriteProtocol =
            "Network.Fire(AssetInventory.SET_FAVORITE, UID, desiredBoolean)",
        SellProtocol =
            "Network.Fire(AssetInventory.SELL_ALL_ASSETS, explicitLowValueUIDList)",
    }
)

local connectOk,
    connectionOrErr =
    pcall(function()
        return Save.ConnectForDataChanged(
            {"Inventory"},
            function()
                -- Fast path first: inspect only new/changed raw UIDs.
                scheduleAlertCheck(
                    "SAVE_INVENTORY_CHANGED"
                )

                -- Separate 90+ cleanup path.
                scheduleCheck(
                    "SAVE_INVENTORY_CHANGED"
                )
            end
        )
    end)

if connectOk then
    saveConnection =
        connectionOrErr

    log(
        "WATCH_CONNECTED",
        {
            SaveInventoryWatcher =
                true,
        }
    )
else
    log(
        "WATCH_WARNING",
        {
            SaveInventoryWatcher =
                false,
            Error =
                tostring(
                    connectionOrErr
                ),
            Fallback =
                "5-second UID fingerprint watcher enabled",
        }
    )

    -- Fallback only if Save.ConnectForDataChanged is unavailable.
    -- It compares only UIDs every 5 seconds, not full pet rates.
    task.spawn(function()
        local lastFingerprint =
            nil

        while running do
            local fingerprint =
                fastUidFingerprint()

            if fingerprint
                ~= lastFingerprint
            then
                lastFingerprint =
                    fingerprint

                scheduleAlertCheck(
                    "FALLBACK_UID_CHANGED"
                )

                scheduleCheck(
                    "FALLBACK_UID_CHANGED"
                )
            end

            task.wait(5)
        end
    end)
end

-- Equipped state may change without changing inventory UIDs.
-- Keep the validated V7 retry behavior for blocked low-value pets.
local equippedOk,
    equippedOrErr =
    pcall(function()
        return Save.ConnectForDataChanged(
            {"EquippedAssets"},
            function()
                scheduleCheck(
                    "SAVE_EQUIPPED_CHANGED"
                )
            end
        )
    end)

if equippedOk then
    equippedConnection =
        equippedOrErr

    log(
        "WATCH_CONNECTED",
        {
            SaveEquippedWatcher =
                true,
        }
    )
else
    log(
        "WATCH_WARNING",
        {
            SaveEquippedWatcher =
                false,
            Error =
                tostring(
                    equippedOrErr
                ),
            Note =
                "Inventory watcher/fallback remains active",
        }
    )
end

-- Initial startup:
-- 1. immediately inspect every CURRENT UID once for 10B+
-- 2. independently arm/run the 90+ cleanup if needed.
task.defer(function()
    scheduleAlertCheck(
        "INITIAL_STARTUP"
    )

    scheduleCheck(
        "INITIAL_STARTUP"
    )

    retryPendingWebhooks()
end)


-- =========================
-- MINIMAL MANUAL DIAGNOSTICS
-- =========================
--
-- IMPORTANT:
--   Diagnose10B() performs inventory/rate checks ONLY.
--   It does NOT resolve or call an HTTP request function.
--
--   TestWebhook() is the ONLY manual test below that attempts HTTP.
--   This makes it possible to isolate whether the HTTP request itself
--   is related to a disconnect.

local function diagnose10BNow()
    local _, inventory, saveErr =
        getFreshSave()

    local result = {
        InventoryAvailable =
            inventory ~= nil,

        InventoryCount = 0,

        Rated = 0,
        RateFailures = 0,

        Above10B = 0,

        HighestMPS = nil,
        HighestUID = nil,
        HighestCategory = nil,

        WebhookConfigured =
            webhookConfigured(),

        WebhookURLPresentInGlobal =
            (
                type(ENV.SAE_WEBHOOK_URL) == "string"
                and ENV.SAE_WEBHOOK_URL ~= ""
            )
            or (
                type(_G.SAE_WEBHOOK_URL) == "string"
                and _G.SAE_WEBHOOK_URL ~= ""
            ),

        SaveError =
            saveErr,
    }

    if not inventory then
        return result
    end

    for uid, raw
        in pairs(inventory)
    do
        result.InventoryCount += 1

        local item =
            deserialize(raw)

        if item then
            local rate =
                getRate(item)

            if type(rate) == "number" then
                result.Rated += 1

                if result.HighestMPS == nil
                    or rate > result.HighestMPS
                then
                    result.HighestMPS =
                        rate

                    result.HighestUID =
                        uid

                    result.HighestCategory =
                        item.Category
                end

                if rate >= ALERT_MPS then
                    result.Above10B += 1
                end
            else
                result.RateFailures += 1
            end
        else
            result.RateFailures += 1
        end
    end

    return result
end

local function testWebhookNow()
    if not webhookConfigured() then
        LastWebhookTest = {
            Ran = true,
            Ok = false,
            Error = "Webhook URL is empty",
            At = os.time(),
        }

        return LastWebhookTest
    end

    local payload = {
        username = "Steal An Egg - V8.2 Test",
        content =
            "SAE V8.2 minimal webhook test.\n"
            .. "Account: "
            .. LocalPlayer.Name
            .. " ("
            .. tostring(LocalPlayer.UserId)
            .. ")\n"
            .. "This test was manually requested.",
        allowed_mentions = {
            parse = {},
        },
    }

    local ok, err =
        webhookPost(payload)

    LastWebhookTest = {
        Ran = true,
        Ok = ok == true,
        Error = err,
        At = os.time(),
    }

    return LastWebhookTest
end

-- =========================
-- OPTIONAL CONTROLS
-- =========================

local App = {}

function App.Status()
    return {
        Running =
            running,

        Processing90PetCleanup =
            processing,

        Processing10BScan =
            highValueProcessing,

        CycleId =
            cycleId,

        InventoryCount =
            rawInventoryCount(),

        TriggerCount =
            TRIGGER_COUNT,

        ProtectMPS =
            PROTECT_MPS,

        AlertMPS =
            ALERT_MPS,

        KeepRule =
            "MPS >= 150,000,000",

        SellRule =
            "verified MPS < 150,000,000",

        AlertRule =
            "MPS >= 10,000,000,000 -> favorite immediately -> webhook once per UID",

        WebhookConfigured =
            webhookConfigured(),

        WebhookURLPresentInGlobal =
            (
                type(ENV.SAE_WEBHOOK_URL) == "string"
                and ENV.SAE_WEBHOOK_URL ~= ""
            )
            or (
                type(_G.SAE_WEBHOOK_URL) == "string"
                and _G.SAE_WEBHOOK_URL ~= ""
            ),

        LocalAlertFallback =
            LOCAL_ALERT_FALLBACK,

        LocalAlertFile =
            LOCAL_ALERT_FILE,

        Automatic = {
            Webhook =
                AUTO_WEBHOOK_ENABLED,

            Protect10B =
                AUTO_10B_PROTECT_ENABLED,

            FlushWaitingAlerts =
                AUTO_FLUSH_WAITING_ALERTS,

            CleanupAt90 =
                AUTO_90PET_CLEANUP_ENABLED,
        },

        -- Intentionally does NOT probe executor HTTP APIs here.
        LastWebhookTest =
            LastWebhookTest,

        WebhookStates =
            countWebhookStates(),

        AlertStats =
            AlertStats,

        LastProcessedFingerprint =
            lastProcessedFingerprint,

        Logging = {
            Console =
                CONSOLE_LOGS,
            File =
                FILE_LOGGING,
            BufferedLines =
                #LOG,
        },
    }
end

function App.RunNow()
    task.spawn(function()
        processFullInventory(
            "MANUAL_RUN_NOW"
        )
    end)
end

function App.AutomaticStatus()
    return {
        Webhook =
            AUTO_WEBHOOK_ENABLED,

        Protect10B =
            AUTO_10B_PROTECT_ENABLED,

        FlushWaitingAlerts =
            AUTO_FLUSH_WAITING_ALERTS,

        CleanupAt90 =
            AUTO_90PET_CLEANUP_ENABLED,

        WebhookConfigured =
            webhookConfigured(),
    }
end

function App.CheckWebhookConfig()
    local url =
        getWebhookURL()

    local lower =
        string.lower(url)

    return {
        Configured =
            url ~= "",

        Length =
            #url,

        GlobalPresent =
            (
                type(ENV.SAE_WEBHOOK_URL) == "string"
                and ENV.SAE_WEBHOOK_URL ~= ""
            )
            or (
                type(_G.SAE_WEBHOOK_URL) == "string"
                and _G.SAE_WEBHOOK_URL ~= ""
            ),

        DefaultPresent =
            DEFAULT_WEBHOOK_URL ~= "",

        -- Do not reveal the webhook secret in Status/diagnostics.
        LooksLikeWebhookURL =
            string.find(
                lower,
                "webhook",
                1,
                true
            ) ~= nil,
    }
end

function App.Diagnose10B()
    return diagnose10BNow()
end

function App.TestWebhook()
    return testWebhookNow()
end

function App.WriteLocalTestAlert()
    local d =
        diagnose10BNow()

    local record = {
        UID =
            d.HighestUID
            or "TEST",

        Category =
            d.HighestCategory
            or "TEST",

        MoneyPerSecond =
            d.HighestMPS
            or 0,
    }

    local ok =
        appendLocalAlertFallback(
            record,
            "MANUAL_LOCAL_TEST"
        )

    return {
        Ok = ok,
        File =
            LOCAL_ALERT_FILE,
    }
end

function App.Rescan10B()
    scheduleAlertCheck(
        "MANUAL_10B_RESCAN"
    )

    return true
end

function App.SetWebhook(url)
    local value =
        tostring(
            url
            or ""
        )

    effectiveWebhookURL =
        value

    ENV.SAE_WEBHOOK_URL =
        value

    _G.SAE_WEBHOOK_URL =
        value

    local configured =
        webhookConfigured()

    local queued = 0

    -- Automatic mode:
    -- If a 10B+ pet was found before the URL was configured,
    -- send those waiting alerts immediately after configuration.
    if configured
        and AUTO_WEBHOOK_ENABLED
        and AUTO_FLUSH_WAITING_ALERTS
    then
        queued =
            retryPendingWebhooks()
    end

    return {
        Configured =
            configured,

        Automatic =
            AUTO_WEBHOOK_ENABLED,

        PendingQueued =
            queued,

        PendingWaiting =
            countWebhookStates()
                .WaitingURL,
    }
end

function App.FlushPendingWebhooks()
    if not webhookConfigured() then
        return {
            Ok = false,
            Error = "Webhook URL is empty",
            Queued = 0,
        }
    end

    local queued =
        retryPendingWebhooks()

    return {
        Ok = true,
        Queued = queued,
    }
end

function App.SetWebhookMention(text)
    effectiveWebhookMention =
        tostring(
            text
            or ""
        )

    ENV.SAE_WEBHOOK_MENTION =
        effectiveWebhookMention

    _G.SAE_WEBHOOK_MENTION =
        effectiveWebhookMention

    return effectiveWebhookMention
end

function App.RetryPendingWebhooks()
    return retryPendingWebhooks()
end

function App.GetWebhookStates()
    return sessionAlertState
        .WebhookState
end

function App.GetLog()
    return table.concat(
        LOG,
        "\n"
    )
end

function App.SaveLog()
    return saveLog()
end

function App.Stop()
    if not running then
        saveLog()
        return
    end

    running = false
    scheduledCheckId += 1
    scheduledAlertCheckId += 1

    if typeof(saveConnection)
        == "RBXScriptConnection"
    then
        pcall(function()
            saveConnection:
                Disconnect()
        end)
    elseif type(saveConnection)
        == "table"
        and type(
            saveConnection.Disconnect
        ) == "function"
    then
        pcall(function()
            saveConnection:
                Disconnect()
        end)
    end

    if typeof(equippedConnection)
        == "RBXScriptConnection"
    then
        pcall(function()
            equippedConnection:
                Disconnect()
        end)
    elseif type(equippedConnection)
        == "table"
        and type(
            equippedConnection.Disconnect
        ) == "function"
    then
        pcall(function()
            equippedConnection:
                Disconnect()
        end)
    end

    log(
        "WATCH_STOPPED",
        {
            InventoryCount =
                rawInventoryCount(),
            AlertStats =
                AlertStats,
            WebhookStates =
                countWebhookStates(),
        }
    )

    saveLog()
end

_G.SAE_90PET_150M_10B_AUTO_V8_4 =
    App

_G.SAE_90PET_150M_10B_AUTO_V8_3 =
    App

_G.SAE_90PET_150M_10B_AUTO_V8_2 =
    App

_G.SAE_90PET_150M_10B_AUTO_V8 =
    App

-- Compatibility aliases.
_G.SAE_90PET_150M_AUTO_V7 =
    App

_G.SAE_50PET_AUTO_V6 =
    App

-- V8.4:
-- If SAE_WEBHOOK_URL was configured before this script executed,
-- automatic webhook delivery is ready immediately.
if AUTO_WEBHOOK_ENABLED
    and AUTO_FLUSH_WAITING_ALERTS
    and webhookConfigured()
then
    task.defer(function()
        retryPendingWebhooks()
    end)
end

print(
    "[SAE V8.4] Active: automatic 10B webhook + 90-pet cleanup. "
    .. "Immediate 10B favorite/webhook + "
    .. tostring(TRIGGER_COUNT)
    .. "+ inventory cleanup. "
    .. "WebhookConfigured="
    .. tostring(
        webhookConfigured()
    )
    .. " | StartupHTTPProbe=false"
)

return App
