local xiDiag = require("XiDiagnostics")
local xiSeen, print = xiDiag.scope("XiXbr")
local require = xiDiag.load
local M={path="/Game/Mods/Xi/Weapons/BP_Xi_TLS"}
local loadout=require("XiLoadout")
local muzzleFx=require("XiHBRGreen")
local classPath=M.path..".BP_Xi_TLS_C"
local stockClassPath="/Game/Blueprints/Weapons/Laser/Tls/Player/BP_plwp_tls_x0.BP_plwp_tls_x0_C"
local hitRateMultiplier=2
local reportedInterval
local function valid(o) return o and o:IsValid() end
local dyingFlags = EObjectFlags and ((EObjectFlags.RF_BeginDestroyed or 0) | (EObjectFlags.RF_FinishDestroyed or 0)) or 0
local nonInstanceFlags = dyingFlags | (EObjectFlags and ((EObjectFlags.RF_ClassDefaultObject or 0) | (EObjectFlags.RF_ArchetypeObject or 0)) or 0x30)
local function aliveObject(o)
    return valid(o) and (dyingFlags == 0 or not o:HasAnyFlags(dyingFlags))
end
local function aliveInstance(o)
    return valid(o) and not o:HasAnyFlags(nonInstanceFlags)
end
local function private(o)
    return valid(o) and o:GetClass():GetFullName():sub(-#classPath)==classPath
end

-- Native TLS samples a radius-in-metres curve in campaign. Keep its
-- distance axis and extrapolation and give only Xi a scaled copy.
local stockRadiusCurve,wideRadiusCurve
local function campaignCurve(source)
    if valid(wideRadiusCurve) and valid(stockRadiusCurve) and source:GetAddress()==stockRadiusCurve:GetAddress() then
        return wideRadiusCurve
    end
    local copy=StaticConstructObject(source:GetClass(),source,FName("None"),0x40,0,false,false,source)
    assert(valid(copy) and copy:GetAddress()~=source:GetAddress(),"Could not copy HBR radius curve")
    local original=source.FloatCurve.Keys
    local curve=copy.FloatCurve
    local keys=curve.Keys
    assert(keys:GetArrayNum()==original:GetArrayNum(),"HBR radius curve key count mismatch")
    for i=1,keys:GetArrayNum() do
        local key=keys[i]
        key.Value=original[i].Value*2
        -- Preserve each Bezier handle's horizontal extent for weighted tangents.
        for _,side in ipairs({"Arrive","Leave"}) do
            local tangent=side.."Tangent"
            local weight=tangent.."Weight"
            local slope=original[i][tangent]
            key[tangent]=2*slope
            key[weight]=original[i][weight]*math.sqrt((1+4*slope*slope)/(1+slope*slope))
        end
    end
    if math.abs(curve.DefaultValue)<1.7e38 then curve.DefaultValue=curve.DefaultValue*2 end
    for i=1,keys:GetArrayNum() do
        local t=keys[i].Time
        if i>1 then t=(t+keys[i-1].Time)*0.5 end
        local expected=source:GetFloatValue(t)*2
        assert(math.abs(copy:GetFloatValue(t)-expected)<=0.001*math.max(1,math.abs(expected)),
            "HBR radius curve failed sample verification")
    end
    stockRadiusCurve,wideRadiusCurve=source,copy
    return copy
end

local radiusError
local function applyCampaignRadius(weapon,stock)
    local curve=stock.DamageRadiusCampaignCurves
    if valid(curve) then
        local doubled=campaignCurve(curve)
        weapon.DamageRadiusCampaignCurves=doubled
        assert(weapon.DamageRadiusCampaignCurves:GetAddress()==doubled:GetAddress(),"HBR radius curve assignment failed")
    else
        weapon.DamageRadiusCampaign=2*stock.DamageRadiusCampaign
    end
end

-- Use the stock interval so pool reuse and checkpoint rebinds are idempotent.
local function applyHitInterval(weapon)
    local parent=StaticFindObject(stockClassPath)
    local stock=valid(parent) and parent:GetCDO()
    if valid(stock) then
        local ok,why=pcall(applyCampaignRadius,weapon,stock)
        if not ok and radiusError~=tostring(why) then
            radiusError=tostring(why)
            print("[XiXbr] HBR campaign radius: "..radiusError.."\n")
        end
    end
    local interval=valid(stock) and stock.DamageInterval
    if type(interval)~="number" or interval<=0 then
        if reportedInterval~="missing" then
            print("[XiXbr] Stock TLS damage interval unavailable; keeping native timing\n")
            reportedInterval="missing"
        end
        return
    end
    local target=interval/hitRateMultiplier
    weapon.DamageInterval=target
end

M.isPrivate=private

local soundFields={"OneShotSoundEvent","ContinuousFireStartSoundEvent","LoopStartSoundEvent",
    "PassSoundPlayEvent","EndPlaySoundEvent","ContinuousFireStopSoundEvent","LoopStopSoundEvent","PassSoundStopEvent"}
local function mute(weapon)
    for _,key in ipairs(soundFields) do
        if valid(weapon[key]) then
            weapon[key]=nil
            assert(not valid(weapon[key]),"Native XBR sound still assigned: "..key)
        end
    end
end

function M.configure(weapon,manualAudio)
    if not xiSeen.configure then xiDiag.enter("XiXbr","configure") end
    assert(private(weapon),"Expected Xi's private XBR blueprint")
    muzzleFx.silenceEnd(weapon)
    applyHitInterval(weapon)
    weapon.LoadTime=loadout.xbrReloadSeconds
    weapon.WeaponWarmUpTime=0
    weapon.LifeTime=loadout.tlsMaxSeconds
    assert(math.abs(weapon.LoadTime-loadout.xbrReloadSeconds)<0.001,"XBR load-time write rejected")
    assert(weapon.WeaponWarmUpTime==0,"XBR warm-up write rejected")
    if manualAudio then
        mute(weapon)
    else
        local parent=StaticFindObject(stockClassPath)
        local stock=valid(parent) and parent:GetCDO()
        assert(valid(stock),"Original TLS audio defaults missing")
        for _,key in ipairs(soundFields) do
            if valid(stock[key]) then weapon[key]=stock[key] end
        end
    end
end

-- Native pooled instances can precede the first flight update. Silence each
-- private instance before its native BeginPlay can post or cache a loop.
RegisterBeginPlayPreHook(function(ctx)
    local beam=ctx:get()
    if valid(beam) and beam:GetClass():GetFName():ToString()=="BP_Xi_TLS_C" and private(beam) then
        applyHitInterval(beam)
        beam.WeaponWarmUpTime=0
        if not M.nativeAudioFallback then mute(beam) end
    end
end)

function M.equipped(cache)
    if not xiSeen.equipped then xiDiag.enter("XiXbr","equipped") end
    if cache.xbrReady then return end
    local configs=cache.activator.EquippedWeapons.Configs
    if configs:GetArrayNum()<2 then return end
    local cfg
    for i=2,configs:GetArrayNum() do
        if private(configs[i].WeaponClassDefaultObject) then cfg=configs[i]; break end
    end
    if not cfg then return end
    local manual=cache.tls and cache.tls.audio~=nil
    M.nativeAudioFallback=not manual
    M.configure(cfg.WeaponClassDefaultObject,manual)
    if private(cfg.WeaponParameters) then M.configure(cfg.WeaponParameters,manual) end
    cache.xbrReady=true
end

local emissionFields = {"MainLaser","MainLaserNiagara","Diffusion01_2","Diffusion02_2",
    "Diffusion01_2_Niagara","Diffusion02_2_Niagara","EndLaser","EndLaserNiagara"}
-- Keep the shot's renderer references until retirement. The native actor
-- lifespan can expire between two visits to the weapon arrays.
local visualShots=setmetatable({},{__mode="v"})
local function rememberVisuals(shot)
    local beam=shot.beam
    if not aliveInstance(beam) or beam:IsActorBeingDestroyed() then return end
    shot.effects=shot.effects or {}
    for _,field in ipairs(emissionFields) do
        local component=beam[field]
        if aliveInstance(component) then
            local owner=component:GetOwner()
            if aliveInstance(owner) and not owner:IsActorBeingDestroyed() and owner:GetAddress()==shot.address then
                local id=component:GetAddress()
                if not shot.effects[id] then
                    shot.effects[id]={
                        component=component,
                        niagara=(field:sub(-7)=="Niagara"),
                        disableRendering=(field=="MainLaserNiagara" or field=="EndLaserNiagara"),
                    }
                end
            end
        end
    end
end

function M.setBeamVisible(shot,visible)
    if not xiSeen.setBeamVisible then xiDiag.enter("XiXbr","setBeamVisible") end
    if shot.beamVisible==visible or not private(shot.beam) then return end
    if not aliveInstance(shot.beam) or shot.beam:IsActorBeingDestroyed() then return end
    if visible then
        shot.visualsStopped=nil
        visualShots[shot.address]=shot
        rememberVisuals(shot)
    end
    local main=shot.beam.MainLaserNiagara
    if aliveInstance(main) then
        main:SetRenderingEnabled(visible)
        shot.beamVisible=visible
    end
end

function M.stopVisuals(shot,reason)
    if not xiSeen.stopVisuals then xiDiag.enter("XiXbr","stopVisuals") end
    local beamAlive=aliveInstance(shot.beam) and not shot.beam:IsActorBeingDestroyed()
    local destroying=(reason=="EndPlay" or not beamAlive)
    if shot.visualsStopped then
        if destroying then
            shot.effects=nil
            if visualShots[shot.address]==shot then visualShots[shot.address]=nil end
        end
        shot.beamVisible=false
        return
    end
    if beamAlive then rememberVisuals(shot) end
    if beamAlive and reason~="EndPlay" then
        for _,item in pairs(shot.effects or {}) do
            local component=item.component
            if aliveInstance(component) then
                local owner=component:GetOwner()
                -- Only deactivate components whose owning beam is still alive;
                -- calling Niagara Deactivate during teardown can read freed asset memory.
                if aliveInstance(owner) and not owner:IsActorBeingDestroyed() and owner:GetAddress()==shot.address then
                    if item.hidden==nil then item.hidden=component.bHiddenInGame end
                    if item.disableRendering then component:SetRenderingEnabled(false) end
                    component:SetHiddenInGame(true,false)
                    if component:IsActive() then
                        if not item.niagara or aliveObject(component:GetAsset()) then
                            component:Deactivate()
                        end
                    end
                end
            end
        end
    end
    shot.visualsStopped=true
    shot.beamVisible=false
    if destroying then
        shot.effects=nil
        if visualShots[shot.address]==shot then visualShots[shot.address]=nil end
    end
end

RegisterEndPlayPreHook(function(context)
    local beam=context:get()
    if not beam then return end
    local address=beam:GetAddress()
    local shot=visualShots[address]
    if shot then
        M.stopVisuals(shot,"EndPlay")
        visualShots[address]=nil
    end
end)

-- Hide an interrupted beam until the pool hands it to a new shot.
function M.interrupt(shot)
    if not xiSeen.interrupt then xiDiag.enter("XiXbr","interrupt") end
    if shot.interrupted or not private(shot.beam) then return end
    muzzleFx.silenceEnd(shot.beam)
    M.stopVisuals(shot,"switch")
    shot.interrupted=true
end

function M.endEmission(beam,shot)
    if not xiSeen.endEmission then xiDiag.enter("XiXbr","endEmission") end
    if shot.ended or not private(beam) then return end
    muzzleFx.silenceEnd(beam)
    shot.ended=true
    M.stopVisuals(shot,"deadline")
    if shot.duration<loadout.tlsMaxSeconds and aliveInstance(beam) and not beam:IsDestroyed() and not beam:IsActorBeingDestroyed() then
        local sys=StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        if sys:K2_IsTimerActive(beam,"OnLifeTimeExpired") then
            sys:K2_ClearTimer(beam,"OnLifeTimeExpired")
        end
        beam:OnLifeTimeExpired()
        -- The native callback can leave a short shot alive until the original
        -- two-second deadline. Retire this instance after its normal expiry hook.
        if aliveInstance(beam) and not beam:IsDestroyed() and not beam:IsActorBeingDestroyed() then
            beam:K2_DestroyActor()
        end
    end
end

function M.finish(shot)
    if not xiSeen.finish then xiDiag.enter("XiXbr","finish") end
    if visualShots[shot.address]==shot then visualShots[shot.address]=nil end
    if not aliveInstance(shot.beam) or shot.beam:IsActorBeingDestroyed() then
        shot.effects=nil
        return
    end
    M.setBeamVisible(shot,false)
    for _,item in pairs(shot.effects or {}) do
        if item.hidden~=nil and aliveInstance(item.component) then
            local owner=item.component:GetOwner()
            if aliveInstance(owner) and not owner:IsActorBeingDestroyed() and owner:GetAddress()==shot.address then
                item.component:SetHiddenInGame(item.hidden,false)
            end
        end
    end
    shot.effects=nil
end

return M
