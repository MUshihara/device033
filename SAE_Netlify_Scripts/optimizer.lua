--[[
SAE EXTREME COMPAT OPTIMIZER V2.3 — RENDER-SAFE + ANTI-AFK
Aggressive presentation cleanup while preserving automation logic.

Key compatibility rules:
- NO getgc / hookfunction / replaceclosure / getconnections
- NO PlayerScripts deletion
- NO RunService connection disabling
- NO AreaEgg function suppression
- NO AssetComponent constructor patching
- NO PlacedEggRenderer method wrapping / heartbeat disabling

Still aggressive:
- exact non-local plot removal via PlotCmds.GetPlotData()
- foreign ClientRenderedAssets removal
- foreign PlacedEggRenders removal
- runtime audio / particles / lights / world GUI / textures removal
- other-player cosmetic removal
- visual-only BasePart removal when CanCollide/CanTouch/CanQuery are all false
- safe unrelated GUI root cleanup
- one startup sweep + event-driven guards only
]]

local Players=game:GetService("Players")
local RunService=game:GetService("RunService")
local Lighting=game:GetService("Lighting")
local SoundService=game:GetService("SoundService")
local Workspace=game:GetService("Workspace")
local ReplicatedStorage=game:GetService("ReplicatedStorage")
local StatsService=game:GetService("Stats")
local VirtualUser=game:GetService("VirtualUser")

local LP=Players.LocalPlayer
while not LP do task.wait(0.05); LP=Players.LocalPlayer end
local PG=LP:FindFirstChildOfClass("PlayerGui") or LP:WaitForChild("PlayerGui",20)
local Backpack=LP:FindFirstChildOfClass("Backpack") or LP:WaitForChild("Backpack",20)
local PlayerScripts=LP:FindFirstChild("PlayerScripts") or LP:WaitForChild("PlayerScripts",20)

for _,key in ipairs({
    "SAE_EXTREME_COMPAT_V2","SAE_EXTREME_OPT","SAE_SENDER_ULTRA_V7_1",
    "SAE_SENDER_ULTRA_V7","SAE_SENDER_ULTRA_V6","SAE_SENDER_ULTRA_V5"
}) do
    local old=rawget(_G,key)
    if type(old)=="table" and type(old.Stop)=="function" then
        pcall(function() old.Stop(old) end)
    end
end

local App={}
_G.SAE_EXTREME_COMPAT_V2=App
_G.SAE_SENDER_ULTRA_V7_1=App
_G.SAE_SENDER_ULTRA_V7=App
_G.SAE_SENDER_ULTRA_V6=App
_G.SAE_SENDER_ULTRA_V5=App

local CFG={
    FPS=8,

    -- Prevent Roblox's normal idle timeout.
    AntiAFK=true,

    -- 3D rendering switch:
    -- false = keep the Roblox 3D viewport rendering
    -- true  = fully disable 3D rendering (blank/white viewport is expected)
    Disable3D=true,

    -- V2.2 visible-safe mode:
    -- Keeps world textures and visual-only BaseParts so Disable3D=false
    -- actually remains visually usable. Foreign gardens/pets/eggs, audio,
    -- effects and unrelated GUIs are still optimized.
    KeepWorldVisible=true,

    RemoveNonLocalPlots=true,
    RemoveForeignPets=true,
    RemoveForeignPlacedEggs=true,
    RemoveStrongVisualParts=true,
    RemoveRuntimeAudio=true,
    RemoveEffects=true,
    RemoveTextures=true,
    RemoveWorldGui=true,
    RemoveOtherPlayerCosmetics=true,
    PruneSafeGui=true,
    Batch=300,
    Yield=0.015,
}

local Running=true
local Conns={}
local AntiAFKConnection=nil
local AntiAFKTriggers=0
local LocalPlot=nil
local S={
    InitialMemory=0,CurrentMemory=0,
    Plots=0,PlotDesc=0,ForeignPets=0,ForeignPetDesc=0,
    ForeignPlaced=0,ForeignPlacedDesc=0,Audio=0,Effects=0,
    Textures=0,WorldGui=0,VisualParts=0,OtherCosmetics=0,GuiRoots=0,
    GuardHits=0,
}

local function add(c) if c then Conns[#Conns+1]=c end return c end
local function destroy(x) if not x or not x.Parent then return false end return pcall(function() x:Destroy() end) end
local function desc(x,r) if not x or not r then return false end local ok,v=pcall(function() return x:IsDescendantOf(r) end); return ok and v==true end
local function mem() local ok,v=pcall(function() return StatsService:GetTotalMemoryUsageMb() end); return ok and v or nil end

local function resolveLocalPlot()
    if LocalPlot and LocalPlot.Parent then return LocalPlot end
    local ok,PlotCmds=pcall(function()
        return require(ReplicatedStorage:WaitForChild("Library",10):WaitForChild("Client",10):WaitForChild("PlotCmds",10))
    end)
    if not ok or type(PlotCmds)~="table" or type(PlotCmds.GetPlotData)~="function" then return nil end
    local ok2,data=pcall(PlotCmds.GetPlotData)
    if not ok2 or type(data)~="table" then return nil end
    local p=data.PlotFolder
    if typeof(p)=="Instance" and p.Parent and (p:IsA("Model") or p:IsA("Folder")) then LocalPlot=p; return p end
end

local protectedNameFragments={
    "separation","wallstart","trigger","hitbox","detector","touch","prompt",
    "spawn","checkpoint","teleport","portal","areaegg","eggslot","placedegg"
}

local function nameFunctional(x)
    local n=string.lower(tostring(x.Name or ""))
    for _,f in ipairs(protectedNameFragments) do if n:find(f,1,true) then return true end end
    return false
end

local function protected(x)
    if not x then return true end
    local ch=LP.Character
    if ch and (x==ch or desc(x,ch)) then return true end
    if x==LP or x==PG or x==Backpack or x==PlayerScripts then return true end
    if x:IsA("LuaSourceContainer") or x:IsA("RemoteEvent") or x:IsA("RemoteFunction")
        or x:IsA("BindableEvent") or x:IsA("BindableFunction") or x:IsA("ValueBase")
        or x:IsA("Tool") or x:IsA("ProximityPrompt") or x:IsA("ClickDetector")
        or x:IsA("Humanoid") or x:IsA("Animator") or x:IsA("Animation") then return true end

    for _,rootName in ipairs({"Network","Directory","Library"}) do
        local r=ReplicatedStorage:FindFirstChild(rootName)
        if r and (x==r or desc(x,r)) then return true end
    end

    local lp=resolveLocalPlot()
    if lp and (x==lp or desc(x,lp)) then return true end

    local objects=Workspace:FindFirstChild("__OBJECTS")
    local areas=objects and objects:FindFirstChild("Areas")
    if areas then
        for _,n in ipairs({"SeparationLine","WallStartCollision","WallStartVisual"}) do
            local q=areas:FindFirstChild(n)
            if q and (x==q or desc(x,q)) then return true end
        end
    end

    for _,n in ipairs({
        "GameResetTimer","AutoSell","PetList","GrowingEggList","AreaEggDropGui",
        "BackpackGui","GiftNotification","ProximityPrompts","Money"
    }) do
        local q=PG:FindFirstChild(n)
        if q and (x==q or desc(x,q)) then return true end
    end
    return false
end

local effects={ParticleEmitter=true,Trail=true,Beam=true,Smoke=true,Fire=true,Sparkles=true,Highlight=true,PointLight=true,SpotLight=true,SurfaceLight=true}
local textures={Decal=true,Texture=true,SurfaceAppearance=true}

local function isAudio(x)
    if x:IsA("Sound") then return true end
    local c=x.ClassName
    return type(c)=="string" and c:sub(1,5)=="Audio"
end

local function otherPlayer(x)
    local cur=x
    while cur and cur~=Workspace do
        if cur:IsA("Model") then local p=Players:GetPlayerFromCharacter(cur); if p then return p end end
        cur=cur.Parent
    end
end

local function stripOtherCosmetic(x)
    if not CFG.RemoveOtherPlayerCosmetics or not x or not x.Parent then return false end
    local p=otherPlayer(x)
    if not p or p==LP then return false end
    if x:IsA("Accessory") or x:IsA("Shirt") or x:IsA("Pants") or x:IsA("ShirtGraphic")
        or x:IsA("CharacterMesh") or x:IsA("BodyColors") or x:IsA("SurfaceAppearance")
        or x:IsA("Decal") or x:IsA("Texture") or x:IsA("ParticleEmitter")
        or x:IsA("Trail") or x:IsA("Beam") or x:IsA("Highlight") or x:IsA("BillboardGui") then
        if destroy(x) then S.OtherCosmetics+=1; return true end
    end
    return false
end

local function pruneVisual(x)
    if not x or not x.Parent or protected(x) then return false end
    if CFG.RemoveRuntimeAudio and isAudio(x) and not desc(x,ReplicatedStorage) then
        if x:IsA("Sound") then pcall(function() x:Stop(); x.Volume=0; x.Looped=false; x.SoundId="" end) end
        if destroy(x) then S.Audio+=1; return true end
    end
    local c=x.ClassName
    if CFG.RemoveEffects and effects[c] then if destroy(x) then S.Effects+=1; return true end end

    -- V2.2: when KeepWorldVisible=true, do not destroy world textures or
    -- decorative BaseParts. These cannot be restored without the server/game
    -- recreating them, so preserving them prevents a visually blank world.
    if not CFG.KeepWorldVisible and CFG.RemoveTextures and textures[c] and not desc(x,ReplicatedStorage) then
        if destroy(x) then S.Textures+=1; return true end
    end

    if CFG.RemoveWorldGui and (x:IsA("BillboardGui") or x:IsA("SurfaceGui")) and not desc(x,PG) then
        if destroy(x) then S.WorldGui+=1; return true end
    end

    if not CFG.KeepWorldVisible and CFG.RemoveStrongVisualParts and x:IsA("BasePart") and not x.CanCollide and not x.CanTouch and not x.CanQuery and not nameFunctional(x) then
        for _,p in ipairs(Players:GetPlayers()) do if p.Character and desc(x,p.Character) then return false end end
        if destroy(x) then S.VisualParts+=1; return true end
    end
    return false
end

local function ownerId(model)
    local o=tonumber(model:GetAttribute("OwnerUserId") or model:GetAttribute("OwnerId") or model:GetAttribute("UserId"))
    if o then return o end
    return tonumber(tostring(model.Name):match("^(%d+)[_%-:]") or tostring(model.Name):match("^(%d+)_"))
end

local pendingPet=setmetatable({}, {__mode="k"})
local function purgeForeignPet(model)
    if not CFG.RemoveForeignPets or not model or not model.Parent or model.Parent.Name~="ClientRenderedAssets" or model.Parent.Parent~=Workspace then return false end
    local o=ownerId(model)
    if not o or o==LP.UserId then return false end
    local n=0; pcall(function() n=#model:GetDescendants() end)
    if destroy(model) then S.ForeignPets+=1; S.ForeignPetDesc+=n; return true end
end
local function schedulePet(model)
    if pendingPet[model] then return end
    pendingPet[model]=true
    for _,d in ipairs({0,0.05,0.2,0.75}) do task.delay(d,function() if Running and model and model.Parent and purgeForeignPet(model) then pendingPet[model]=nil end end) end
    task.delay(1.2,function() pendingPet[model]=nil end)
end
local function attachPetRoot(root)
    if not root then return end
    for _,m in ipairs(root:GetChildren()) do if m:IsA("Model") then schedulePet(m) end end
    add(root.ChildAdded:Connect(function(m) if Running and m:IsA("Model") then schedulePet(m) end end))
end

local pendingEgg=setmetatable({}, {__mode="k"})
local function purgeForeignPlaced(model)
    if not CFG.RemoveForeignPlacedEggs or not model or not model.Parent or model.Parent.Name~="PlacedEggRenders" or model.Parent.Parent~=Workspace then return false end
    local o=ownerId(model)
    if not o or o==LP.UserId then return false end
    local n=0; pcall(function() n=#model:GetDescendants() end)
    if destroy(model) then S.ForeignPlaced+=1; S.ForeignPlacedDesc+=n; return true end
end
local function scheduleEgg(model)
    if pendingEgg[model] then return end
    pendingEgg[model]=true
    for _,d in ipairs({0,0.05,0.2,0.75}) do task.delay(d,function() if Running and model and model.Parent and purgeForeignPlaced(model) then pendingEgg[model]=nil end end) end
    task.delay(1.2,function() pendingEgg[model]=nil end)
end
local function attachEggRoot(root)
    if not root then return end
    for _,m in ipairs(root:GetChildren()) do if m:IsA("Model") then scheduleEgg(m) end end
    add(root.ChildAdded:Connect(function(m) if Running and m:IsA("Model") then scheduleEgg(m) end end))
end

local function prunePlots()
    if not CFG.RemoveNonLocalPlots then return false end
    local plots=Workspace:FindFirstChild("Plots")
    local mine=resolveLocalPlot()
    if not plots or not mine or mine.Parent~=plots then return false end
    local list=plots:GetChildren()
    for i=#list,1,-1 do
        local p=list[i]
        if p~=mine and p.Parent==plots and (p:IsA("Model") or p:IsA("Folder")) then
            local n=0; pcall(function() n=#p:GetDescendants() end)
            if destroy(p) then S.Plots+=1; S.PlotDesc+=n end
        end
        list[i]=nil
    end
    table.clear(list)
    return true
end

local safeGuiRemove={
    Shop=true,TrailShop=true,TreadmillSpeedShop=true,GearShop=true,
    TradeWindow=true,TradePlayerList=true,TradeMessage=true,Index=true,Rebirth=true,
    GroupReward=true,LimitedStarterPackOffer=true,OfflineCashAndAssetLevelGrew=true,
    OfflineCashOnly=true,TreadmillShop=true,TreadmillScreenComments=true,
    TreadmillScreenFriendLikes=true,TreadmillScreenSideButtons=true,TreadmillClickX2=true,
    TreadmillVideoSurfaceGui=true,StaticTreadmillCover_6=true,StaticTreadmillImageSurfaceGui=true,
    TutorialInstructions=true,TutorialClick=true,TutorialTapScreen=true,Codes=true,Settings=true,
    Friend_Notification=true,SpeedGainAnimation=true,RunBackEffects=true,["Click Effect"]=true,
    FreeGifts=true,FuseMachine=true,Odds_UI=true,Vignette=true,StaticEffect=true,
    ["GUIFX Holder"]=true,LikeBoardGui=true,OfflineMoneyInPlot=true,BaseUpgradeTransitionGui=true,
}
local function pruneGui(g)
    if CFG.PruneSafeGui and g and g.Parent and safeGuiRemove[g.Name] then if destroy(g) then S.GuiRoots+=1; return true end end
end

local function applyRender()
    -- Always apply the requested rendering state explicitly.
    pcall(function()
        RunService:Set3dRenderingEnabled(not CFG.Disable3D)
    end)

    pcall(function()
        if type(setfpscap)=="function" then
            setfpscap(CFG.FPS)
        end
    end)

    pcall(function()
        settings().Rendering.QualityLevel=Enum.QualityLevel.Level01
    end)

    -- V2.2: do not black-out lighting when 3D is meant to remain visible.
    pcall(function()
        Lighting.GlobalShadows=false
        Lighting.FogEnd=9e9

        if CFG.Disable3D then
            Lighting.Brightness=0
            Lighting.EnvironmentDiffuseScale=0
            Lighting.EnvironmentSpecularScale=0
        elseif CFG.KeepWorldVisible then
            Lighting.Brightness=1
            Lighting.EnvironmentDiffuseScale=1
            Lighting.EnvironmentSpecularScale=1
        end
    end)

    pcall(function()
        Workspace.Terrain.Decoration=false
    end)

    if type(sethiddenproperty)=="function" then
        pcall(sethiddenproperty,Workspace.Terrain,"Decoration",false)
    end

    pcall(function()
        SoundService.Volume=0
    end)

    -- In visible mode preserve Sky and Atmosphere. Post effects can still go.
    for _,x in ipairs(Lighting:GetChildren()) do
        if x:IsA("PostEffect")
            or (
                not CFG.KeepWorldVisible
                and (
                    x:IsA("Atmosphere")
                    or x:IsA("Sky")
                )
            )
        then
            destroy(x)
        end
    end
end

local function initialSweep()
    local list=Workspace:GetDescendants()
    for i=#list,1,-1 do
        local x=list[i]
        if x and x.Parent then if not stripOtherCosmetic(x) then pruneVisual(x) end end
        list[i]=nil
        if i%CFG.Batch==0 then task.wait(CFG.Yield) end
    end
    table.clear(list)
    for _,root in ipairs({SoundService,PG,Backpack,PlayerScripts}) do
        local a=root:GetDescendants()
        for i=#a,1,-1 do local x=a[i]; if x and x.Parent and isAudio(x) and not protected(x) then pruneVisual(x) end; a[i]=nil end
        table.clear(a)
    end
end

local function stopAntiAFK()
    if AntiAFKConnection then
        pcall(function()
            AntiAFKConnection:Disconnect()
        end)
        AntiAFKConnection=nil
    end
end

local function startAntiAFK()
    stopAntiAFK()

    if not Running or not CFG.AntiAFK then
        return false
    end

    AntiAFKConnection=LP.Idled:Connect(function()
        if not Running or not CFG.AntiAFK then
            return
        end

        AntiAFKTriggers+=1

        pcall(function()
            VirtualUser:CaptureController()
            VirtualUser:ClickButton2(Vector2.new(0,0))
        end)
    end)

    return true
end

local function attachGuards()
    add(Workspace.DescendantAdded:Connect(function(x)
        if not Running then return end
        task.defer(function()
            if not Running or not x or not x.Parent then return end
            if stripOtherCosmetic(x) or pruneVisual(x) then S.GuardHits+=1 end
        end)
    end))

    add(Workspace.ChildAdded:Connect(function(x)
        if not Running then return end
        task.defer(function()
            if not Running or not x or not x.Parent then return end
            if x.Name=="ClientRenderedAssets" then attachPetRoot(x)
            elseif x.Name=="PlacedEggRenders" then attachEggRoot(x)
            elseif x.Name=="Plots" then
                LocalPlot=nil
                for _,d in ipairs({0,0.25,0.75,2,5}) do task.delay(d,function() if Running then prunePlots() end end) end
                add(x.ChildAdded:Connect(function(p)
                    for _,d in ipairs({0,0.25,0.75,2}) do task.delay(d,function() if Running and p and p.Parent then prunePlots() end end) end
                end))
            end
        end)
    end))

    add(PG.ChildAdded:Connect(function(g) task.defer(function() if Running and g and g.Parent and pruneGui(g) then S.GuardHits+=1 end end) end))

    for _,root in ipairs({SoundService,PG,Backpack,PlayerScripts}) do
        add(root.DescendantAdded:Connect(function(x)
            if not Running then return end
            local c=x.ClassName
            if c=="Sound" or (type(c)=="string" and c:sub(1,5)=="Audio") then
                task.defer(function() if Running and x and x.Parent and pruneVisual(x) then S.GuardHits+=1 end end)
            end
        end))
    end
end

function App.Status()
    S.CurrentMemory=mem()
    return {
        Running=Running,FPS=CFG.FPS,AntiAFK=CFG.AntiAFK,AntiAFKTriggers=AntiAFKTriggers,Disable3D=CFG.Disable3D,KeepWorldVisible=CFG.KeepWorldVisible,
        LocalPlotResolved=LocalPlot~=nil and LocalPlot.Parent~=nil,
        LocalPlotName=LocalPlot and LocalPlot.Name or nil,
        InitialMemoryMb=S.InitialMemory,CurrentMemoryMb=S.CurrentMemory,
        MemoryDeltaMb=(S.InitialMemory and S.CurrentMemory) and (S.CurrentMemory-S.InitialMemory) or nil,
        Compatibility={PlayerScriptsUntouched=true,RunConnectionsUntouched=true,NoGetGC=true,NoFunctionHooks=true,AreaEggLogicUntouched=true,LibraryUntouched=true,AutoSellGuiPreserved=true,PetListPreserved=true,GrowingEggListPreserved=true,GameResetTimerPreserved=true},
        Stats=S,
    }
end

function App.Resweep()
    if not Running then return false end
    initialSweep(); prunePlots()
    local pr=Workspace:FindFirstChild("ClientRenderedAssets"); if pr then attachPetRoot(pr) end
    local er=Workspace:FindFirstChild("PlacedEggRenders"); if er then attachEggRoot(er) end
    for _,g in ipairs(PG:GetChildren()) do pruneGui(g) end
    if type(collectgarbage)=="function" then pcall(collectgarbage,"collect") end
    S.CurrentMemory=mem()
    return true
end

function App.SetAntiAFK(enabled)
    if type(enabled)~="boolean" then
        return false,"BOOLEAN_REQUIRED"
    end

    CFG.AntiAFK=enabled

    if enabled then
        startAntiAFK()
    else
        stopAntiAFK()
    end

    return true,CFG.AntiAFK
end

function App.Set3DEnabled(enabled)
    if type(enabled)~="boolean" then
        return false,"BOOLEAN_REQUIRED"
    end

    CFG.Disable3D = not enabled

    local ok,err=pcall(function()
        RunService:Set3dRenderingEnabled(enabled)
    end)

    if enabled and CFG.KeepWorldVisible then
        pcall(function()
            Lighting.Brightness=1
            Lighting.EnvironmentDiffuseScale=1
            Lighting.EnvironmentSpecularScale=1
        end)
    end

    return ok, ok and enabled or tostring(err)
end

function App.SetKeepWorldVisible(enabled)
    if type(enabled)~="boolean" then
        return false,"BOOLEAN_REQUIRED"
    end

    CFG.KeepWorldVisible=enabled
    applyRender()
    return true,CFG.KeepWorldVisible
end

function App.SetFPS(v)
    v=tonumber(v); if not v then return false,"INVALID_FPS" end
    CFG.FPS=math.max(1,math.floor(v))
    if type(setfpscap)=="function" then local ok,e=pcall(setfpscap,CFG.FPS); return ok,ok and CFG.FPS or tostring(e) end
    return false,"SETFPSCAP_UNAVAILABLE"
end

function App.Stop()
    if not Running then return end
    Running=false
    stopAntiAFK()
    for _,c in ipairs(Conns) do pcall(function() c:Disconnect() end) end
    table.clear(Conns)
    pcall(function() RunService:Set3dRenderingEnabled(true) end)
    for _,k in ipairs({"SAE_EXTREME_COMPAT_V2","SAE_SENDER_ULTRA_V7_1","SAE_SENDER_ULTRA_V7","SAE_SENDER_ULTRA_V6","SAE_SENDER_ULTRA_V5"}) do if rawget(_G,k)==App then _G[k]=nil end end
end

S.InitialMemory=mem()
applyRender()
resolveLocalPlot()
initialSweep()
prunePlots()
for _,g in ipairs(PG:GetChildren()) do pruneGui(g) end
local pr=Workspace:FindFirstChild("ClientRenderedAssets"); if pr then attachPetRoot(pr) end
local er=Workspace:FindFirstChild("PlacedEggRenders"); if er then attachEggRoot(er) end
attachGuards()
startAntiAFK()

-- V2.2 render-state guard during startup. This is bounded (not a loop).
-- It ensures another startup script cannot leave 3D disabled accidentally.
for _,d in ipairs({0.25,1,3,6}) do
    task.delay(d,function()
        if Running then
            pcall(function()
                RunService:Set3dRenderingEnabled(not CFG.Disable3D)
            end)
        end
    end)
end

for _,d in ipairs({0.25,0.75,2,5}) do task.delay(d,function() if Running then resolveLocalPlot(); prunePlots() end end) end
if type(collectgarbage)=="function" then pcall(collectgarbage,"collect") end
S.CurrentMemory=mem()

print("════════════════════════════════════════════════════")
print(" SAE EXTREME COMPAT OPTIMIZER V2.3 — RENDER-SAFE + ANTI-AFK")
print(" Aggressive visuals + foreign pets + foreign gardens")
print(" PlayerScripts / RunService callbacks untouched")
print(" No getgc / hooks / connection disabling")
print(" AutoSell / PetList / GrowingEggList / GameResetTimer preserved")
print(" Memory:",S.InitialMemory,"->",S.CurrentMemory)
print(" API: .Status() .Resweep() .SetAntiAFK(bool) .Set3DEnabled(bool) .SetKeepWorldVisible(bool) .SetFPS(n) .Stop()")
print("════════════════════════════════════════════════════")

return App
