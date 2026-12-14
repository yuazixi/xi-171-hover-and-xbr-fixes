local M={mode=2}
local selectedMode=2
local gameplay
local directory=assert(debug.getinfo(1,'S').source:match('^@(.+[/\\])'))
local profiles=require('XiFlightProfiles')
local request,status,clear,define,loadFailed
local owner,pending,failedAddress
local hoverActive=false
local function valid(actor)
    return actor and actor:IsValid() and not actor:IsActorBeingDestroyed() and not actor.bIsReplayMode
end
local function paused(actor)
    if not gameplay or not gameplay:IsValid() then
        gameplay=StaticFindObject('/Script/Engine.Default__GameplayStatics')
    end
    return gameplay and gameplay:IsValid() and gameplay:IsGamePaused(actor)
end
function M.select(target)
    assert(target==1 or target==2, 'Unknown flight profile')
    selectedMode=target
    if pending then pending.shortcut=false end
end
local function label(mode)
    return mode==1 and '1.53 / Classic Aircraft' or '1.54 / Minovsky Flight System'
end
local function message(actor,text)
    print('[XiFlightSwitch] '..text..'\n')
    if valid(actor) then pcall(function()
        local system=StaticFindObject('/Script/Engine.Default__KismetSystemLibrary')
        if system and system:IsValid() then
            system:PrintString(actor,text,true,false,{R=.4,G=.9,B=1,A=1},3,FName('XiFlightProfile'))
        end
    end) end
end
local function load()
    if request then return true end
    if loadFailed then return false end
    local why
    request,why=package.loadlib(directory..'native/XiFlightSwitch.dll','xi_flight_request')
    status=package.loadlib(directory..'native/XiFlightSwitch.dll','xi_flight_status')
    clear=package.loadlib(directory..'native/XiFlightSwitch.dll','xi_flight_clear')
    define=package.loadlib(directory..'native/XiFlightSwitch.dll','xi_flight_define')
    if not request or not status or not clear or not define then
        loadFailed=true;request=nil
        message(nil,'Native flight module unavailable: '..tostring(why))
        return false
    end
    return true
end
function M.cancel()
    if pending and pending.shortcut then selectedMode=M.mode end
    if clear then clear() end
    owner,pending,failedAddress=nil,nil,nil
    hoverActive=false
end
local function uploadPackets(list)
    if #list==0 then return false,'profiles are not ready' end
    for _,packet in ipairs(list) do
        local accepted=define(table.unpack(packet))
        if accepted~=1 then return false,'profile upload rejected: '..tostring(accepted) end
    end
    return true
end
function M.setHoverLimit(actor,enabled)
    if enabled then
        if hoverActive then return true end
        if not valid(actor) or not load() then return false,'unavailable' end
        if failedAddress==actor:GetAddress() then return false,'native switch failed' end
        if not valid(owner) or owner:GetAddress()~=actor:GetAddress() then
            return false,'initializing'
        end
        if pending then
            if pending.silent then pending=nil else return false,'initializing' end
        end
        if #profiles.hoverPackets==0 then return false,'hover packets not ready' end
        local ok,why=uploadPackets(profiles.hoverPackets)
        if not ok then
            pcall(uploadPackets,profiles.packets)
            return false,why
        end
        if M.mode~=2 then
            local result=request(actor:GetAddress(),actor:GetClass():GetAddress(),2)
            if result~=0 then
                pcall(uploadPackets,profiles.packets)
                return false,'hover request rejected: '..tostring(result)
            end
        end
        hoverActive=true
        return true
    else
        if not hoverActive then return true end
        hoverActive=false
        if define and #profiles.packets>0 then
            pcall(uploadPackets,profiles.packets)
        end
        if valid(actor) and valid(owner) and owner:GetAddress()==actor:GetAddress() then
            if selectedMode==1 then
                local result=request(actor:GetAddress(),actor:GetClass():GetAddress(),1)
                if result==0 then pending={target=1,attempts=0,silent=true} end
            else
                M.mode=2
            end
        end
        return true
    end
end
-- Before the loading screen and opening sequence yield control, the game
-- can create the aircraft without advancing its flight parameters. Only
-- the first profile request per aircraft gets this startup grace period.
local function waitingForFlight(actor,p)
    if not gameplay or not gameplay:IsValid() then return false end
    local ctrl=actor:GetController()
    local target=ctrl and ctrl:IsValid() and ctrl:GetViewTarget()
    if not target or not target:IsValid() or target:GetAddress()~=actor:GetAddress()
        or (ctrl:IsMoveInputIgnored() and ctrl:IsLookInputIgnored()) then return true end
    local mode=gameplay:GetGameMode(actor)
    if mode and mode:IsValid() and not mode:HasMatchStarted() then return true end
    if p.loading==nil then p.loading=FindFirstOf("LiveLoadingScreenSubsystem") or false end
    local root=p.loading and p.loading:IsValid() and p.loading.LoadingScreenRootWidget
    if root and root:IsValid() and root:IsInViewport() and root:IsVisible() then
        local page=root.LoadingScreen
        if page and page:IsValid() and page:IsVisible() and root:GetRenderOpacity()>0 then return true end
    end
    return false
end

local function begin(actor,target)
    if not owner or owner:GetAddress()~=actor:GetAddress() then
        if #profiles.packets==0 then return false,'profiles are not ready' end
        for _,packet in ipairs(profiles.packets) do
            local accepted=define(table.unpack(packet))
            if accepted~=1 then return false,'profile upload rejected: '..tostring(accepted) end
        end
    end
    local result=request(actor:GetAddress(),actor:GetClass():GetAddress(),target)
    if result~=0 then return false,result end
    local initial=not owner or owner:GetAddress()~=actor:GetAddress()
    owner=actor
    pending={target=target,attempts=0,initial=initial}
    return true
end
function M.update(actor)
    if not valid(actor) or paused(actor) or not load() then return end
    local address=actor:GetAddress()
    if failedAddress==address then return end
    if not valid(owner) or owner:GetAddress()~=address then
        M.cancel()
        local ok,why=begin(actor,selectedMode)
        if not ok then
            failedAddress=address
            message(actor,'Native flight switch unavailable ('..tostring(why)..'); using 1.53 baseline.')
            return
        end
    end
    if hoverActive then return end
    if not pending and selectedMode~=M.mode then
        local ok,why=begin(actor,selectedMode)
        if not ok then
            selectedMode=M.mode
            message(actor,'Flight switch rejected: '..tostring(why))
            return
        end
    end
    if not pending then return end
    local result=status(address)
    if result==pending.target then
        local silent=pending.silent
        local shortcut=pending.shortcut
        M.mode=pending.target;pending=nil
        if shortcut and selectedMode==M.mode and M.onShortcut then M.onShortcut(M.mode) end
        if not silent then message(actor,'Flight profile: '..label(M.mode)) end
        return
    end
    if pending.initial and result==0 then
        local ok,covered=pcall(waitingForFlight,actor,pending)
        if ok and covered then return end
    end
    pending.attempts=pending.attempts+1
    if (type(result)=='number' and result<0) or result==nil or pending.attempts>=15 then
        if pending.shortcut then selectedMode=M.mode end
        clear();owner,pending=nil,nil;failedAddress=address
        message(actor,'Native flight application not confirmed ('..tostring(result)..'); using 1.53 baseline.')
    end
end
function M.toggle(actor)
    if not valid(actor) or paused(actor) or not load() then return false end
    if hoverActive then
        selectedMode=selectedMode==1 and 2 or 1
        message(actor,'Flight profile after hover: '..label(selectedMode))
        return true
    end
    if pending then return false end
    if not valid(owner) or owner:GetAddress()~=actor:GetAddress() then M.update(actor);return false end
    local target=M.mode==1 and 2 or 1
    local ok,why=begin(actor,target)
    if not ok then message(actor,'Flight switch rejected: '..tostring(why));return false end
    selectedMode=target
    pending.shortcut=true
    message(actor,'Applying flight profile '..label(target)..'...')
    return true
end
return M
