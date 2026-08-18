-- SAE GITHUB MASTER LOADER
-- Repository: MUshihara/device033

local BASE_URL =
    "https://raw.githubusercontent.com/MUshihara/device033/main/SAE_Netlify_Scripts"

local LOAD_DELAY = 3

local FILES = {
    "optimizer.lua",
    "autosell.lua",
    "autohatch.lua",
    "autosteal.lua",
    "autorejoin.lua",
}

local function loadModule(fileName)
    local url =
        BASE_URL
        .. "/"
        .. fileName
        .. "?t="
        .. tostring(os.time())

    print(
        "[SAE GITHUB LOADER] Fetching:",
        fileName
    )

    local ok,
        result =
        pcall(function()
            local source =
                game:HttpGet(url)

            assert(
                type(source) == "string"
                    and source:match("%S"),
                "empty response"
            )

            local fn,
                compileErr =
                loadstring(source)

            assert(
                fn,
                "compile error: "
                    .. tostring(compileErr)
            )

            return fn()
        end)

    if not ok then
        warn(
            "[SAE GITHUB LOADER] "
            .. fileName
            .. " FAILED: "
            .. tostring(result)
        )

        return false
    end

    print(
        "[SAE GITHUB LOADER] Loaded:",
        fileName
    )

    return true
end

if not game:IsLoaded() then
    game.Loaded:Wait()
end

print(
    "[SAE GITHUB LOADER] Starting | modules:",
    #FILES
)

for index,
    fileName in ipairs(FILES)
do
    loadModule(fileName)

    if index < #FILES then
        task.wait(LOAD_DELAY)
    end
end

print(
    "[SAE GITHUB LOADER] All scripts finished loading."
)
