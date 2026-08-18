local CORE_SOURCE = [========[
return function(SELF_SOURCE)
    -- Steal An Egg - Config Account Server Separator V3
    --
    -- USERNAME-ONLY CONFIG.
    -- Passwords are intentionally NOT stored or used.
    --
    -- Main behavior:
    --   * If 2+ configured accounts collide in one server, they server-hop.
    --   * Collision accounts use the same shuffled candidate pool and their
    --     username rank, helping them choose different destination servers.
    --   * Current + recent JobIds are avoided.
    --   * Public-server fetch already ignores full servers.
    --   * If a selected server becomes FULL before teleport completes:
    --         wait 10 seconds before another hop attempt.
    --   * Every caller respects the SAME retry gate, so PlayerAdded,
    --     PlayerRemoving and the fallback loop cannot spam retries.
    --   * When alone for 5 continuous seconds, all watchers stop.
    --
    -- Low CPU:
    --   * PlayerAdded/PlayerRemoving are event-driven.
    --   * Fallback/status timer runs only twice per second.
    --   * No stacked task.delay retry jobs.
    --   * HTTP is used only when a hop is actually allowed.
    --
    -- Teleport continuation:
    --   * queue_on_teleport is used when available.
    --   * No generic Teleport(placeId) fallback is used.

    local ENV = (getgenv and getgenv()) or _G

    if ENV.__SAE_SERVER_SEPARATOR_V3_RUNNING then
        return
    end

    ENV.__SAE_SERVER_SEPARATOR_V3_RUNNING = true

    local Players =
        game:GetService("Players")

    local TeleportService =
        game:GetService("TeleportService")

    local HttpService =
        game:GetService("HttpService")

    if not game:IsLoaded() then
        game.Loaded:Wait()
    end

    local LocalPlayer =
        Players.LocalPlayer

    while not LocalPlayer do
        task.wait(0.05)
        LocalPlayer =
            Players.LocalPlayer
    end

    -- =========================
    -- SETTINGS
    -- =========================

    local CLEAN_STOP_SECONDS = 5

    -- Events do nearly all immediate work.
    -- This timer only handles cooldown expiry + clean-stop timing.
    local CHECK_INTERVAL = 0.50

    local HTTP_PAGE_LIMIT = 5
    local RECENT_SERVER_LIMIT = 30

    -- Requested anti-spam cooldown.
    local SERVER_FULL_RETRY_DELAY = 10.0

    -- When API says there are currently no non-full destinations,
    -- there is no value hammering the endpoint either.
    local NO_SERVER_RETRY_DELAY = 10.0

    -- Shorter backoff for ordinary network/teleport errors.
    local GENERAL_RETRY_DELAY = 4.0
    local HTTP_RETRY_DELAY = 5.0

    -- Prevent a teleport attempt from locking the controller forever if
    -- neither success nor TeleportInitFailed arrives.
    local TELEPORT_ATTEMPT_TIMEOUT = 15.0

    local CONFIG_USERNAMES = {
        "keikoharaes",
        "glas_rayim",
        "rayidarkes",
        "hami_muroyXD",
        "alicezainil",
        "rayityone",
        "kenpachicy",
        "yozarines",
        "avastonx",
        "aizenkeiy",
        "halehayavXO",
        "FirexSCelestialy",
        "SlimeixCyberF42",
        "XzCrimsonALLion5zX19",
        "XzFlickgvPrism6zX49",
        "NightP7Chas3l1998",
        "StrikerOBWarden51991",
        "EchoBlade3xPhoenixKx",
        "Lyndan98248inv",
        "Jarnor63572bolf",
        "Marlin90214riyg",
        "Hovran83657yqc",
        "Xelthar54467wlzg",
        "Aedron48912uuv",
        "Zarnak98653lldx",
        "Faelan86494dzv",
        "Ythor49248mgu",
        "Doranx18639nvz",
        "Ythron72429ldq",
        "Fervon87200bry",
        "Xilorn85493ssgp",
        "Baldron53277jrq",
        "Qualdon14928xley",
        "Moroth20887tvbu",
        "Aedrik76124zelm",
        "Dariok21534jwr",
        "Ralyth39136jpfs",
        "Eldrin21790qiev",
        "Ythir90173pps",
        "Ithryn13782fqw",
        "Nayron15820yayt",
        "Orinor43587wny",
        "Warin94711ivt",
        "Selvar34166mxio",
        "Nivorn30091jmw",
        "Wernon56922mbw",
        "Thoran89132junc",
        "Worlin95269gian",
        "Mordik89176ngt",
        "Roslan37395unm",
        "Quiron44165qit",
        "Vavron81019jzu",
        "Cyllian52859kghq",
        "Eldrin75047wkg",
        "Tervik52784gasw",
        "Jortan73187twpa",
        "Fenron59838xmrf",
        "Mernox85274rsb",
        "Brenkar60618kpfu",
        "Rilvan30121hvua",
        "Yandor47258zqtg",
        "Glyvorn17287gyo",
        "Wolven54350jjt",
        "Brethon62951qiy",
        "Uthron51855hdv",
        "Cyris16877kho",
        "Lamron92957ali",
        "Darion84151vqwz",
        "Varyth34392vjn",
        "Jalron88342wih",
        "Haverin16534sntt",
        "Galdon88829cuw",
        "WardenplBuilderp1990",
        "Snare4ERaven6",
        "CelestialpTGlitchtTE",
        "Xz_ChaosdAShadeSAThu",
        "RiderylEch0XT1995",
        "Xz_DeltaJ6BearL6Echo",
        "ZapE1Drift41Primal20",
        "EliH3roCraz32018",
        "SwitchGfDriftb29",
        "DarkMSViralL1998",
        "cb2800keyg205",
        "cb2800keyg211",
        "Darvin52836dofi",
        "Wylind83881ymwt",
        "Jornan85963hwg",
        "Xz_ThunderAECelestia",
        "Magicl0Run3o",
        "XzDriftUWStormyfWSli",
        "TurbouRNinjau199938",
        "FoxkVSaber016",
        "ViralQ7StealthB7Pixe",
        "NightRfCraze31992",
        "MinerdPZeroAPRaven20",
        "InfernocKChillm1999",
        "Xz_B3astvvL3g3nd2vPr",
        "CookieQOHyperi2002",
        "Fire2tDuckH",
        "Blitz3gDragonggAshen",
        "Moon5lGoldenHlCircui",
        "Blad3FQD3ltaY199541",
        "Thund3rSJZ3roi18",
        "XzGalaxyjGStormydzX1",
        "XzCraft0MShadeyzX",
        "Run305Snar321997",
        "PixelvNCraze1NShadow",
        "XzStormChaserPgRogue",
    }

    -- =========================
    -- CONFIG SET
    -- =========================

    local CONFIG_SET = {}

    for _, name
        in ipairs(CONFIG_USERNAMES)
    do
        CONFIG_SET[
            string.lower(name)
        ] = true
    end

    local LOCAL_KEY =
        string.lower(
            LocalPlayer.Name
        )

    if not CONFIG_SET[LOCAL_KEY] then
        warn(
            "[SAE SEP V3] Local username is not in config; stopping."
        )

        ENV.__SAE_SERVER_SEPARATOR_V3_RUNNING =
            nil

        return
    end

    -- =========================
    -- STATE
    -- =========================

    local running = true
    local stopped = false
    local teleporting = false

    local aloneSince = nil

    local hopAttempt = 0

    -- ONE global retry gate.
    local retryNotBefore = 0
    local retryReason = nil

    local fullServerWaits = 0
    local noServerWaits = 0
    local generalWaits = 0

    local lastTargetJobId = nil
    local lastTeleportResult = nil
    local lastTeleportMessage = nil

    local teleportAttemptToken = 0

    local connections = {}
    local recentServers = {}

    local recentFile =
        "SAE_ServerSeparatorV3_Recent_"
        .. tostring(
            LocalPlayer.UserId
        )
        .. ".json"

    -- =========================
    -- LOG
    -- =========================

    local function log(
        fmt,
        ...
    )
        print(
            "[SAE SEP V3] "
            .. string.format(
                fmt,
                ...
            )
        )
    end

    -- =========================
    -- RETRY GATE
    -- =========================

    local function retryRemaining()
        return math.max(
            0,
            retryNotBefore
                - os.clock()
        )
    end

    local function retryReady()
        return os.clock()
            >= retryNotBefore
    end

    local function armRetry(
        seconds,
        reason
    )
        seconds =
            math.max(
                0,
                tonumber(seconds)
                    or 0
            )

        local candidate =
            os.clock()
            + seconds

        -- Never shorten a cooldown that is already active.
        if candidate
            > retryNotBefore
        then
            retryNotBefore =
                candidate
        end

        retryReason =
            tostring(
                reason
                or "UNKNOWN"
            )

        log(
            "Retry gate armed: %.1fs | %s",
            retryRemaining(),
            retryReason
        )
    end

    local function clearRetry()
        retryNotBefore = 0
        retryReason = nil
    end

    -- =========================
    -- CONNECTION CLEANUP
    -- =========================

    local function disconnectAll()
        for _, connection
            in ipairs(connections)
        do
            pcall(function()
                connection:
                    Disconnect()
            end)
        end

        table.clear(
            connections
        )
    end

    local function stopCompletely(
        reason
    )
        if stopped then
            return
        end

        stopped = true
        running = false
        teleporting = false
        aloneSince = nil

        teleportAttemptToken += 1

        disconnectAll()

        ENV.__SAE_SERVER_SEPARATOR_V3_RUNNING =
            nil

        ENV.SAE_SERVER_SEPARATOR_V3 =
            nil

        log(
            "STOPPED COMPLETELY: %s",
            tostring(reason)
        )
    end

    -- =========================
    -- RECENT SERVER MEMORY
    -- =========================

    local function saveRecent()
        if type(writefile)
            ~= "function"
        then
            return
        end

        pcall(function()
            writefile(
                recentFile,
                HttpService:
                    JSONEncode(
                        recentServers
                    )
            )
        end)
    end

    local function loadRecent()
        if type(isfile)
                ~= "function"
            or type(readfile)
                ~= "function"
            or not isfile(
                recentFile
            )
        then
            return
        end

        local ok,
            decoded =
            pcall(function()
                return HttpService:
                    JSONDecode(
                        readfile(
                            recentFile
                        )
                    )
            end)

        if ok
            and type(decoded)
                == "table"
        then
            for _, jobId
                in ipairs(decoded)
            do
                if type(jobId)
                        == "string"
                    and jobId ~= ""
                then
                    table.insert(
                        recentServers,
                        jobId
                    )
                end
            end
        end
    end

    local function remember(
        jobId
    )
        if type(jobId)
                ~= "string"
            or jobId == ""
        then
            return
        end

        for i =
            #recentServers,
            1,
            -1
        do
            if recentServers[i]
                == jobId
            then
                table.remove(
                    recentServers,
                    i
                )
            end
        end

        table.insert(
            recentServers,
            1,
            jobId
        )

        while #recentServers
            > RECENT_SERVER_LIMIT
        do
            table.remove(
                recentServers
            )
        end

        saveRecent()
    end

    local function wasRecent(
        jobId
    )
        return table.find(
            recentServers,
            jobId
        ) ~= nil
    end

    loadRecent()
    remember(
        game.JobId
    )

    -- =========================
    -- CONFIGURED PLAYER SNAPSHOT
    -- =========================

    local function configuredPlayersSnapshot()
        local list = {}

        for _, player
            in ipairs(
                Players:GetPlayers()
            )
        do
            if CONFIG_SET[
                string.lower(
                    player.Name
                )
            ] then
                table.insert(
                    list,
                    player
                )
            end
        end

        table.sort(
            list,
            function(a, b)
                return string.lower(
                    a.Name
                )
                    < string.lower(
                        b.Name
                    )
            end
        )

        return list
    end

    local function otherConfiguredSnapshot()
        local others = {}

        for _, player
            in ipairs(
                configuredPlayersSnapshot()
            )
        do
            if player
                ~= LocalPlayer
            then
                table.insert(
                    others,
                    player
                )
            end
        end

        return others
    end

    local function collisionSnapshot()
        local group =
            configuredPlayersSnapshot()

        local rank = 1

        for i, player
            in ipairs(group)
        do
            if player
                == LocalPlayer
            then
                rank = i
                break
            end
        end

        return {
            Rank = rank,
            Size = #group,
            Players = group,
        }
    end

    -- =========================
    -- HTTP
    -- =========================

    local function requestText(
        url
    )
        local requestFn =
            (syn and syn.request)
            or (
                http
                and http.request
            )
            or http_request
            or request

        if type(requestFn)
            == "function"
        then
            local ok,
                response =
                pcall(
                    requestFn,
                    {
                        Url = url,
                        Method = "GET",
                        Headers = {
                            ["Accept"] =
                                "application/json",
                        },
                    }
                )

            if ok
                and type(response)
                    == "table"
            then
                local status =
                    response.StatusCode
                    or response.Status
                    or response.status_code

                local body =
                    response.Body
                    or response.body
                    or response.ResponseBody

                if type(body)
                        == "string"
                    and (
                        status == nil
                        or (
                            status >= 200
                            and status < 300
                        )
                    )
                then
                    return body
                end
            end
        end

        local ok,
            body =
            pcall(function()
                return game:
                    HttpGet(url)
            end)

        if ok
            and type(body)
                == "string"
        then
            return body
        end

        return nil
    end

    local function fetchCandidates()
        local result = {}
        local seen = {}
        local cursor = nil

        for _ = 1,
            HTTP_PAGE_LIMIT
        do
            local url =
                "https://games.roblox.com/v1/games/"
                .. tostring(
                    game.PlaceId
                )
                .. "/servers/Public"
                .. "?sortOrder=Asc"
                .. "&excludeFullGames=true"
                .. "&limit=100"

            if cursor
                and cursor ~= ""
            then
                url =
                    url
                    .. "&cursor="
                    .. HttpService:
                        UrlEncode(
                            cursor
                        )
            end

            local body =
                requestText(url)

            if not body then
                return nil,
                    "HTTP_FAILED"
            end

            local ok,
                decoded =
                pcall(function()
                    return HttpService:
                        JSONDecode(body)
                end)

            if not ok
                or type(decoded)
                    ~= "table"
            then
                return nil,
                    "DECODE_FAILED"
            end

            if type(decoded.data)
                == "table"
            then
                for _, server
                    in ipairs(
                        decoded.data
                    )
                do
                    local id =
                        server.id

                    local playing =
                        tonumber(
                            server.playing
                        ) or 0

                    local maxPlayers =
                        tonumber(
                            server.maxPlayers
                        ) or 0

                    if type(id)
                            == "string"
                        and id ~= ""
                        and id
                            ~= game.JobId
                        and not seen[id]
                        and maxPlayers > 0
                        and playing
                            < maxPlayers
                    then
                        seen[id] =
                            true

                        table.insert(
                            result,
                            {
                                Id = id,
                                Playing =
                                    playing,
                                MaxPlayers =
                                    maxPlayers,
                            }
                        )
                    end
                end
            end

            cursor =
                decoded
                    .nextPageCursor

            if not cursor
                or cursor == ""
            then
                break
            end

            task.wait(0.08)
        end

        if #result == 0 then
            return nil,
                "NO_NON_FULL_SERVER"
        end

        table.sort(
            result,
            function(a, b)
                return a.Id
                    < b.Id
            end
        )

        return result
    end

    -- =========================
    -- COORDINATED SHUFFLE
    -- =========================

    local function hash32(
        text
    )
        local h =
            2166136261

        for i = 1,
            #text
        do
            h =
                bit32.bxor(
                    h,
                    string.byte(
                        text,
                        i
                    )
                )

            h =
                (
                    h
                    * 16777619
                )
                % 4294967296
        end

        return h
    end

    local function nextRand(
        state
    )
        return (
            1664525
            * state
            + 1013904223
        )
            % 4294967296
    end

    local function coordinatedShuffle(
        list,
        sourceJobId,
        attempt
    )
        local out =
            table.clone(list)

        local state =
            hash32(
                tostring(
                    sourceJobId
                )
                .. ":"
                .. tostring(
                    attempt
                )
            )

        for i =
            #out,
            2,
            -1
        do
            state =
                nextRand(state)

            local j =
                (state % i)
                + 1

            out[i],
            out[j] =
                out[j],
                out[i]
        end

        return out
    end

    local function chooseTarget(
        candidates,
        snapshot
    )
        local fresh = {}

        for _, server
            in ipairs(candidates)
        do
            if not wasRecent(
                server.Id
            ) then
                table.insert(
                    fresh,
                    server
                )
            end
        end

        local pool =
            #fresh > 0
            and fresh
            or candidates

        local shuffled =
            coordinatedShuffle(
                pool,
                game.JobId,
                hopAttempt
            )

        if #shuffled == 0 then
            return nil
        end

        local index =
            (
                (
                    snapshot.Rank
                    - 1
                )
                % #shuffled
            )
            + 1

        return shuffled[index],
            {
                Rank =
                    snapshot.Rank,

                GroupSize =
                    snapshot.Size,

                CandidateCount =
                    #shuffled,

                SelectedIndex =
                    index,
            }
    end

    -- =========================
    -- TELEPORT CONTINUATION
    -- =========================

    local function queueFunction()
        return queue_on_teleport
            or (
                syn
                and syn.queue_on_teleport
            )
            or (
                fluxus
                and fluxus.queue_on_teleport
            )
    end

    local function queueSelf()
        local q =
            queueFunction()

        if type(q)
            ~= "function"
        then
            log(
                "queue_on_teleport unavailable; executor auto-exec is needed for continuation."
            )

            return false
        end

        local code =
            "local s="
            .. string.format(
                "%q",
                SELF_SOURCE
            )
            .. ";local f=loadstring(s);"
            .. "if f then local r=f();"
            .. "if r then r(s) end end"

        local ok,
            err =
            pcall(
                q,
                code
            )

        if not ok then
            log(
                "queue_on_teleport failed: %s",
                tostring(err)
            )

            return false
        end

        return true
    end

    -- =========================
    -- TELEPORT FAILURE CLASSIFIER
    -- =========================

    local function isFullFailure(
        result,
        message
    )
        if result
            == Enum.TeleportResult.GameFull
        then
            return true
        end

        local combined =
            string.lower(
                tostring(result)
                .. " "
                .. tostring(message)
            )

        return string.find(
            combined,
            "full",
            1,
            true
        ) ~= nil
    end

    -- =========================
    -- HOP
    -- =========================

    local function hop(
        snapshot
    )
        if stopped
            or not running
            or teleporting
            or not retryReady()
        then
            return false
        end

        -- Re-check collision immediately before expensive HTTP.
        local others =
            otherConfiguredSnapshot()

        if #others == 0 then
            return false
        end

        teleporting = true
        aloneSince = nil

        hopAttempt += 1
        teleportAttemptToken += 1

        local myToken =
            teleportAttemptToken

        local names = {}

        for _, player
            in ipairs(
                snapshot.Players
            )
        do
            table.insert(
                names,
                player.Name
            )
        end

        log(
            "COLLISION: configured group=%d [%s]",
            snapshot.Size,
            table.concat(
                names,
                ", "
            )
        )

        local candidates,
            fetchErr =
            fetchCandidates()

        if not candidates then
            teleporting = false

            if fetchErr
                == "NO_NON_FULL_SERVER"
            then
                noServerWaits += 1

                armRetry(
                    NO_SERVER_RETRY_DELAY,
                    "NO_NON_FULL_SERVER"
                )
            else
                generalWaits += 1

                armRetry(
                    HTTP_RETRY_DELAY,
                    tostring(fetchErr)
                )
            end

            return false
        end

        local target,
            meta =
            chooseTarget(
                candidates,
                snapshot
            )

        if not target then
            teleporting = false

            generalWaits += 1

            armRetry(
                GENERAL_RETRY_DELAY,
                "TARGET_SELECTION_FAILED"
            )

            return false
        end

        lastTargetJobId =
            target.Id

        -- Remember BEFORE teleport:
        -- if it fills during the race window, don't immediately pick it again.
        remember(
            target.Id
        )

        queueSelf()

        log(
            "HOP attempt=%d current=%s -> target=%s | rank=%d/%d | candidates=%d | occupancy=%d/%d",
            hopAttempt,
            tostring(
                game.JobId
            ),
            tostring(
                target.Id
            ),
            meta.Rank,
            meta.GroupSize,
            meta.CandidateCount,
            target.Playing,
            target.MaxPlayers
        )

        local failConnection

        failConnection =
            TeleportService
                .TeleportInitFailed:
                Connect(
                    function(
                        player,
                        result,
                        message
                    )
                        if player
                            ~= LocalPlayer
                        then
                            return
                        end

                        if myToken
                            ~= teleportAttemptToken
                        then
                            return
                        end

                        if failConnection then
                            pcall(function()
                                failConnection:
                                    Disconnect()
                            end)

                            failConnection =
                                nil
                        end

                        teleporting =
                            false

                        lastTeleportResult =
                            tostring(result)

                        lastTeleportMessage =
                            tostring(message)

                        if isFullFailure(
                            result,
                            message
                        ) then
                            fullServerWaits += 1

                            armRetry(
                                SERVER_FULL_RETRY_DELAY,
                                "SERVER_FULL"
                            )

                            log(
                                "Target server became FULL. Waiting %.1fs before next attempt.",
                                SERVER_FULL_RETRY_DELAY
                            )
                        else
                            generalWaits += 1

                            armRetry(
                                GENERAL_RETRY_DELAY,
                                "TELEPORT_FAILED:"
                                .. tostring(result)
                            )
                        end

                        log(
                            "Teleport failed: %s | %s",
                            tostring(result),
                            tostring(message)
                        )
                    end
                )

        table.insert(
            connections,
            failConnection
        )

        local ok,
            err =
            pcall(function()
                TeleportService:
                    TeleportToPlaceInstance(
                        game.PlaceId,
                        target.Id,
                        LocalPlayer
                    )
            end)

        if not ok then
            if failConnection then
                pcall(function()
                    failConnection:
                        Disconnect()
                end)

                failConnection =
                    nil
            end

            if myToken
                == teleportAttemptToken
            then
                teleporting =
                    false

                lastTeleportResult =
                    "THREW"

                lastTeleportMessage =
                    tostring(err)

                generalWaits += 1

                armRetry(
                    GENERAL_RETRY_DELAY,
                    "TELEPORT_THROW"
                )
            end

            log(
                "TeleportToPlaceInstance threw: %s",
                tostring(err)
            )

            return false
        end

        -- Watchdog only. This does NOT spam retries; it only opens the
        -- global retry gate if Roblox never reports success/failure.
        task.delay(
            TELEPORT_ATTEMPT_TIMEOUT,
            function()
                if stopped
                    or not running
                then
                    return
                end

                if myToken
                    ~= teleportAttemptToken
                then
                    return
                end

                if teleporting
                    and game.JobId
                        ~= target.Id
                then
                    if failConnection then
                        pcall(function()
                            failConnection:
                                Disconnect()
                        end)

                        failConnection =
                            nil
                    end

                    teleporting =
                        false

                    generalWaits += 1

                    armRetry(
                        GENERAL_RETRY_DELAY,
                        "TELEPORT_ATTEMPT_TIMEOUT"
                    )

                    log(
                        "Teleport attempt timed out after %.1fs; backing off.",
                        TELEPORT_ATTEMPT_TIMEOUT
                    )
                end
            end
        )

        return true
    end

    -- =========================
    -- EVALUATION
    -- =========================

    local function evaluate(
        reason
    )
        if stopped
            or not running
        then
            return
        end

        local others =
            otherConfiguredSnapshot()

        if #others > 0 then
            aloneSince =
                nil

            if not teleporting
                and retryReady()
            then
                log(
                    "Configured collision detected (%s).",
                    tostring(reason)
                )

                task.spawn(
                    hop,
                    collisionSnapshot()
                )
            end

            return
        end

        if teleporting then
            return
        end

        if not aloneSince then
            aloneSince =
                os.clock()

            log(
                "Clean server timer started: %.1fs with no OTHER configured account.",
                CLEAN_STOP_SECONDS
            )
        end
    end

    -- =========================
    -- EVENTS
    -- =========================

    table.insert(
        connections,
        Players.PlayerAdded:
            Connect(
                function(player)
                    if CONFIG_SET[
                        string.lower(
                            player.Name
                        )
                    ] then
                        log(
                            "Configured player joined: %s",
                            player.Name
                        )
                    end

                    task.defer(
                        evaluate,
                        "PlayerAdded"
                    )
                end
            )
    )

    table.insert(
        connections,
        Players.PlayerRemoving:
            Connect(
                function(player)
                    if CONFIG_SET[
                        string.lower(
                            player.Name
                        )
                    ] then
                        log(
                            "Configured player leaving: %s",
                            player.Name
                        )
                    end

                    task.defer(
                        evaluate,
                        "PlayerRemoving"
                    )
                end
            )
    )

    -- =========================
    -- STATUS API
    -- =========================

    ENV.SAE_SERVER_SEPARATOR_V3 = {
        Status =
            function()
                local others =
                    otherConfiguredSnapshot()

                local names = {}

                for _, player
                    in ipairs(others)
                do
                    table.insert(
                        names,
                        player.Name
                    )
                end

                return {
                    Running =
                        running,

                    Stopped =
                        stopped,

                    Teleporting =
                        teleporting,

                    Username =
                        LocalPlayer.Name,

                    JobId =
                        game.JobId,

                    ConfigCount =
                        #CONFIG_USERNAMES,

                    OtherConfiguredUsers =
                        names,

                    CleanForSeconds =
                        aloneSince
                        and (
                            os.clock()
                            - aloneSince
                        )
                        or 0,

                    CleanStopSeconds =
                        CLEAN_STOP_SECONDS,

                    HopAttempt =
                        hopAttempt,

                    -- New V3 anti-spam status:
                    RetryReady =
                        retryReady(),

                    RetryRemaining =
                        retryRemaining(),

                    RetryReason =
                        retryReason,

                    ServerFullRetrySeconds =
                        SERVER_FULL_RETRY_DELAY,

                    FullServerWaits =
                        fullServerWaits,

                    NoServerWaits =
                        noServerWaits,

                    GeneralWaits =
                        generalWaits,

                    LastTargetJobId =
                        lastTargetJobId,

                    LastTeleportResult =
                        lastTeleportResult,

                    LastTeleportMessage =
                        lastTeleportMessage,

                    CheckInterval =
                        CHECK_INTERVAL,
                }
            end,

        Stop =
            function()
                stopCompletely(
                    "manual stop"
                )
            end,

        ForceCheck =
            function()
                -- Intentionally respects retry cooldown.
                evaluate(
                    "manual force check"
                )
            end,
    }

    -- =========================
    -- START
    -- =========================

    local initialGroup =
        configuredPlayersSnapshot()

    local initialNames = {}

    for _, player
        in ipairs(initialGroup)
    do
        table.insert(
            initialNames,
            player.Name
        )
    end

    log(
        "START username=%s | config=%d | configured in server=%d [%s] | full-retry=%.1fs",
        LocalPlayer.Name,
        #CONFIG_USERNAMES,
        #initialGroup,
        table.concat(
            initialNames,
            ", "
        ),
        SERVER_FULL_RETRY_DELAY
    )

    evaluate(
        "startup"
    )

    -- =========================
    -- LOW-FREQUENCY SERVICE LOOP
    -- =========================
    --
    -- No task.delay retry chain is used here.
    -- This one loop is the owner of cooldown expiry.
    --
    task.spawn(function()
        while running
            and not stopped
        do
            if not teleporting then
                local others =
                    otherConfiguredSnapshot()

                if #others > 0 then
                    aloneSince =
                        nil

                    if retryReady() then
                        task.spawn(
                            hop,
                            collisionSnapshot()
                        )
                    end
                else
                    if not aloneSince then
                        aloneSince =
                            os.clock()
                    end

                    if os.clock()
                            - aloneSince
                        >= CLEAN_STOP_SECONDS
                    then
                        stopCompletely(
                            string.format(
                                "no OTHER configured account for %.1f continuous seconds",
                                CLEAN_STOP_SECONDS
                            )
                        )

                        break
                    end
                end
            end

            task.wait(
                CHECK_INTERVAL
            )
        end
    end)
end
]========]

local fn, err =
    loadstring(CORE_SOURCE)

if not fn then
    error(err)
end

local runner =
    fn()

runner(CORE_SOURCE)
