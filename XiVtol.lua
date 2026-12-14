local xiOut = require("XiOut")
local xiDiag = require("XiDiagnostics")
local xiSeen, print, reportError = xiDiag.scope("XiVtol")
local require = xiDiag.load
local bindings=require("XiKeyBindings")
local cabinPilot=require("XiCabinPilot")
local flightSwitch=require("XiFlightSwitch")
local controls={
    KeyForward=bindings.binding("KeyForward","W"),
    KeyBackward=bindings.binding("KeyBackward","S"),
    KeyRight=bindings.binding("KeyRight","D"),
    KeyLeft=bindings.binding("KeyLeft","A"),
    KeyAscend=bindings.binding("KeyAscend","Up"),
    KeyDescend=bindings.binding("KeyDescend","Down"),
    KeyTurnRight=bindings.binding("KeyTurnRight","E"),
    KeyTurnLeft=bindings.binding("KeyTurnLeft","Q"),
    PadTurnRight=bindings.binding("PadTurnRight","Gamepad_RightShoulder"),
    PadTurnLeft=bindings.binding("PadTurnLeft","Gamepad_LeftShoulder"),
    PadStrafe=bindings.binding("PadStrafe","Gamepad_LeftX"),
    PadLift=bindings.binding("PadLift","Gamepad_LeftY"),
    PadForward=bindings.binding("PadForward","Gamepad_RightTriggerAxis"),
    PadBackward=bindings.binding("PadBackward","Gamepad_LeftTriggerAxis"),
}
-- Manual flight for the locally controlled Xi. Distances use Unreal centimetres.
local M = {active = false, binding = "F5"}

local loadout = require("XiLoadout")
local keys = {}
local function key(name)
    if not keys[name] then keys[name] = {KeyName=FName(name)} end
    return keys[name]
end
local function button(pc, name)
    return bindings.down(pc,name) and 1 or 0
end
local function axis(pc, name, deadzone)
    if not name or not name:match("^Gamepad_") then return 0 end
    local v = pc:GetInputAnalogKeyState(key(name))
    local strength = math.max(0, (math.abs(v) - deadzone) / (1 - deadzone))
    return v < 0 and -strength or strength
end
local function clamp(v) return math.max(-1, math.min(v, 1)) end
local function point(v) return {X=v.X, Y=v.Y, Z=v.Z} end

-- The optional Alert download owns the cooked wave. Skip the engine lookup
-- entirely on aircraft-only installations.
local scriptDir = debug.getinfo(1, "S").source:match("^@(.+[\\/])")
local function startAudio(d)
    if not scriptDir then return end
    local container = io.open(scriptDir .. "../../IoStoreLoaderMod/XI Gundam Alert/XiVtolLoop_P.utoc", "rb")
    if not container then return end
    container:close()
    local system = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local path = system:MakeSoftObjectPath("/Game/Mods/XiGundamAlert/XiVtolLoop.XiVtolLoop")
    local wave = system:LoadAsset_Blocking(system:Conv_SoftObjPathToSoftObjRef(path))
    if not wave or not wave:IsValid() then return end
    local audio = d.gameplay:CreateSound2D(d.source, wave, 1, 1, 0, nil, false, true)
    if audio and audio:IsValid() then
        d.hoverAudio = audio
        audio.bIsUISound = false
        audio:FadeIn(0.12, 1, 0, 0)
    end
end

local function stopAudio(audio)
    if audio and audio:IsValid() then audio:FadeOut(0.18, 0, 0) end
end

-- Keep the loop alive across a handoff between landing gear and manual hover.
local function updateAudio(d, wanted)
    if wanted == (d.hoverAudioWanted == true) then return end
    d.hoverAudioWanted = wanted
    if wanted then
        -- A quick redeployment can arrive during the previous fade-out.
        local previous = d.hoverAudio
        if previous and previous:IsValid() then previous:Stop() end
        d.hoverAudio = nil
        startAudio(d)
    else
        stopAudio(d.hoverAudio)
    end
end

local function hideHoverPilots(actor, flight)
    local function hideMesh(pilot)
        if not pilot or not pilot:IsValid() or pilot:IsActorBeingDestroyed() then return end
        if cabinPilot.isSeated(pilot) then return end
        local mesh = pilot.MeshComponent
        if mesh and mesh:IsValid() and not mesh.bHiddenInGame then
            flight.hiddenPilotMeshes[mesh:GetAddress()] = mesh
            mesh:SetHiddenInGame(true, false)
        end
    end
    local activator = actor.PilotCharacterActivator
    if activator and activator:IsValid() then
        local seats = activator.PilotCharacterSpawnSettings
        for i = 1, seats:GetArrayNum() do hideMesh(seats[i].PilotCharacter) end
    end
    local attached = {}
    xiOut.call(actor, "GetAttachedActors", attached, true, false)
    for _, item in ipairs(attached) do
        local pilot = type(item.get) == "function" and item:get() or item
        if pilot and pilot:IsValid() and pilot:IsA("/Script/Live.LivePilotCharacter") then
            hideMesh(pilot)
        end
    end
end

local function releaseFlight(d)
    d.vtolDown, d.vtolController, d.vtolBinding = nil, nil, nil
    if not d.vtol then return end
    for _, mesh in pairs(d.vtol.hiddenPilotMeshes or {}) do
        if mesh:IsValid() then mesh:SetHiddenInGame(false, false) end
    end
    local actor = d.source
    local aliveActor = actor ~= nil and actor:IsValid() and not actor:IsActorBeingDestroyed()
    pcall(flightSwitch.setHoverLimit, aliveActor and actor or nil, false)
    if aliveActor then
        if d.vtol.blockingPsmInput then
            actor:SetEnableMovementInput(true, actor.bEnableWingInput, true)
        end
        if d.vtol.previousPsm ~= nil then actor.XiRuntimePsmMode = d.vtol.previousPsm end
        pcall(function()
            local act = actor.PlayerWeaponActivator
            if act and act:IsValid() and (act.XiPendingShotCount or 0) > 0 then
                act.XiPendingShotCount = 0
            end
        end)
        actor:SetFELocationAndRotation(actor:K2_GetActorLocation(), actor:K2_GetActorRotation(), false, false, nil)
    end
    d.vtol = nil
end

function M.release(d)
    if not xiSeen.release then xiDiag.enter("XiVtol","release") end
    d.vtolExitSync = nil
    pcall(updateAudio,d,false)
    releaseFlight(d)
end

local traceLibrary
local function groundLimit(actor, position, destination)
    if not traceLibrary or not traceLibrary:IsValid() then
        traceLibrary = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    end
    local clearance = math.max(1, actor.EnvCollisionBottomLengthFromCenterInMeter * 100)
    local start = {X=destination.X, Y=destination.Y, Z=math.max(position.Z, destination.Z) + clearance}
    local finish = {X=start.X, Y=start.Y, Z=destination.Z - clearance}
    local hit = {ImpactPoint={}}
    if xiOut.call(traceLibrary, "LineTraceSingle", actor, start, finish, 0, false, {}, 0, hit, true, {}, {}, 0) then
        destination.Z = math.max(destination.Z, hit.ImpactPoint.Z + clearance)
    end
end

local function distanceCm(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx*dx + dy*dy + dz*dz)
end

local function update(d, dt, padPressed)
    local actor = d.source
    if d.channel ~= "Flight" or not d.state.localWeapons or actor.bIsReplayMode or not actor:IsAlive() then
        M.release(d)
        return
    end
    local pc = actor:GetController()
    if not pc or not pc:IsValid() then M.release(d) return end
    local id = pc:GetAddress()
    if d.vtolController and d.vtolController ~= id then M.release(d) end
    local down = M.binding ~= "None" and button(pc, M.binding) == 1
    local pressed = down and d.vtolDown == false and d.vtolBinding == M.binding
    d.vtolDown, d.vtolBinding, d.vtolController = down, M.binding, id
    if pressed or padPressed then
        M.active = not M.active
        if M.onShortcut then M.onShortcut(M.active) end
    end
    if not M.active then
        if d.vtol then
            local needBoost = d.vtol.hoverLimited == true
            releaseFlight(d)
            if needBoost then d.vtolExitSync = 3 end
        elseif d.vtolExitSync then
            d.vtolExitSync = d.vtolExitSync - 1
            if d.vtolExitSync == 1 then
                actor:SetFELocationAndRotation(actor:K2_GetActorLocation(), actor:K2_GetActorRotation(), false, false, nil)
            elseif d.vtolExitSync <= 0 then
                d.vtolExitSync = nil
                local v = actor:GetVelocity()
                local vel = math.sqrt(v.X^2 + v.Y^2 + v.Z^2)
                print(string.format("[XiVTOL] Exit speed restored feSpd=%.0f vel=%.0f\n", actor.Speed or -1, vel))
            end
        end
        pcall(updateAudio, d, (d.pose.landingGear or 0) > 0 and d.gearMoving == true)
        return
    end
    d.vtolExitSync = nil
    if not d.vtol then
        local velocity = actor:GetVelocity()
        local speed = math.sqrt(velocity.X^2 + velocity.Y^2 + velocity.Z^2)
        d.vtol = {
            position = point(actor:K2_GetActorLocation()),
            previousPsm = loadout.getPsmMode(actor),
            travelSpeed = math.max(speed, 41000),
            hoverLimited = false,
            settleTicks = 0,
            fireWindow = false,
            fireAge = 0,
            fireLinger = 0,
            lastDriftCm = 0,
            logT = 0,
        }
    end
    local flight = d.vtol
    if not flight.hoverLimited then
        local ok, applied, why = pcall(flightSwitch.setHoverLimit, actor, true)
        if ok and applied then
            flight.hoverLimited = true
            flight.settleTicks = 2
            print("[XiVTOL] Hover speed limit applied\n")
        elseif ok and why ~= "initializing" and not flight.hoverLimitWarned then
            flight.hoverLimitWarned = true
            print("[XiVTOL] Hover speed limit unavailable: " .. tostring(why) .. "\n")
        end
    end
    if actor.XiRuntimePsmMode ~= 0 then actor.XiRuntimePsmMode = 0 end
    flight.pilotCheck = (flight.pilotCheck or 0) - dt
    if flight.pilotCheck <= 0 then
        flight.hiddenPilotMeshes = flight.hiddenPilotMeshes or {}
        flight.pilotCheck = 0.25
        hideHoverPilots(actor, flight)
    end

    local psmChord = axis(pc,"Gamepad_RightTriggerAxis",0.05) > 0
        and axis(pc,"Gamepad_LeftTriggerAxis",0.05) > 0
    if psmChord then
        if not flight.blockingPsmInput and actor.bEnableMovmentInput then
            flight.blockingPsmInput = true
            actor:SetEnableMovementInput(false, actor.bEnableWingInput, true)
        end
    elseif flight.blockingPsmInput then
        actor:SetEnableMovementInput(true, actor.bEnableWingInput, true)
        flight.blockingPsmInput = nil
    end
    local forward = clamp(button(pc,controls.KeyForward) - button(pc,controls.KeyBackward) + axis(pc,controls.PadForward,0.05)
        - axis(pc,controls.PadBackward,0.05))
    local right = clamp(button(pc,controls.KeyRight) - button(pc,controls.KeyLeft) + axis(pc,controls.PadStrafe,0.16))
    local up = clamp(button(pc,controls.KeyAscend) - button(pc,controls.KeyDescend) + axis(pc,controls.PadLift,0.16))
    flight.forward = forward
    actor.InputThrottle, actor.InputBrake = 0, 0
    flight.pitch, flight.roll = up, right
    local turn = clamp(button(pc,controls.KeyTurnRight) - button(pc,controls.KeyTurnLeft) + button(pc,controls.PadTurnRight)
        - button(pc,controls.PadTurnLeft))
    local rotation = actor:K2_GetActorRotation()
    local yaw = (rotation.Yaw + turn * 60 * dt) % 360
    local heading = math.rad(yaw)
    flight.yaw = -turn

    local movingInput = (forward ~= 0 or right ~= 0 or up ~= 0 or turn ~= 0)
    local act = actor.PlayerWeaponActivator
    local actValid = act ~= nil and act:IsValid()
    local pend = actValid and (act.XiPendingShotCount or 0) or 0
    local trig = actValid and (act.XiMainWeaponPressed or 0) or 0
    local hbrSelected = (loadout.selectedWeapon(actor) == loadout.tls)

    -- Allow native missile-bay door (c24) to open while FE speed is clamped near zero.
    local canOpenWindow = (flight.hoverLimited and (flight.settleTicks or 0) <= 0) or (flight.hoverLimitWarned == true)
    if flight.hoverLimited and flight.settleTicks and flight.settleTicks > 0 then
        flight.settleTicks = flight.settleTicks - 1
    end
    if canOpenWindow and pend > 0 then
        if not flight.fireWindow then
            flight.fireWindow = true
            flight.fireAge = 0
            flight.fireStartPos = point(actor:K2_GetActorLocation())
        end
        flight.fireAge = flight.fireAge + dt
        flight.fireLinger = 0.20
        if flight.fireAge > 1.5 then
            flight.fireWindow = false
            flight.fireAge = 0
            flight.fireLinger = 0
            flight.fireStartPos = nil
            flight.position = point(actor:K2_GetActorLocation())
        end
    elseif flight.fireWindow then
        flight.fireAge = 0
        if hbrSelected and trig == 1 and not movingInput then
            flight.fireLinger = 0.15
        elseif not movingInput and flight.fireLinger > 0 then
            flight.fireLinger = flight.fireLinger - dt
        else
            local cur = point(actor:K2_GetActorLocation())
            if flight.fireStartPos then
                flight.lastDriftCm = distanceCm(cur, flight.fireStartPos)
                local c24 = -1
                pcall(function() c24 = actor:GetBodyPartsAnimationRate(24, false) or -1 end)
                local v = actor:GetVelocity()
                local vel = math.sqrt(v.X^2 + v.Y^2 + v.Z^2)
                print(string.format("[XiVTOL] shotDone drift=%.1fcm spd=%.0f vel=%.0f c24=%.3f\n",
                    flight.lastDriftCm, actor.Speed or -1, vel, c24))
            end
            flight.fireWindow = false
            flight.fireLinger = 0
            flight.fireStartPos = nil
            flight.position = cur
        end
    end

    local p = flight.position
    local dest = p
    if not flight.fireWindow then
        local stride = flight.travelSpeed * dt / math.max(1, math.sqrt(forward^2 + right^2 + up^2))
        dest = {X=p.X + (forward*math.cos(heading) - right*math.sin(heading))*stride,
                Y=p.Y + (forward*math.sin(heading) + right*math.cos(heading))*stride,
                Z=p.Z + up*stride}
        if forward ~= 0 or right ~= 0 or up ~= 0 then
            groundLimit(actor, p, dest)
            xiOut.call(actor, "K2_SetActorLocation", dest, true, {}, true)
            dest = point(actor:K2_GetActorLocation())
        end
        actor:SetFELocationAndRotation(dest, {Pitch=rotation.Pitch, Yaw=yaw, Roll=rotation.Roll}, false, false, nil)
    else
        dest = point(actor:K2_GetActorLocation())
    end
    -- Manual hover sets the actor position directly; sample the actual swept movement.
    local dx, dy, dz = dest.X-p.X, dest.Y-p.Y, dest.Z-p.Z
    flight.speedCms = dt > 0 and math.sqrt(dx*dx + dy*dy + dz*dz) / dt or 0
    local moving = dx*dx + dy*dy + dz*dz > dt*dt  -- 1 cm/s noise floor
    pcall(updateAudio, d, (d.pose.landingGear or 0) == 0 or moving)
    flight.position = dest
    if actor:GetGearDownRate() <= 0.01 and actor:IsWeaponSystemDisabled() then
        actor:DisableWeaponSystem(false)
    end
    if actor:GetGearDownRate() <= 0.01 then actor.bEnableWeaponInput = true end
    local nativeSpd = actor.Speed or -1
    actor.Speed = flight.speedCms
    if dt > 0 then
        local root = actor.RootComponent
        if root and root:IsValid() then
            root.ComponentVelocity = {X=dx/dt, Y=dy/dt, Z=dz/dt}
        end
    end

    flight.logT = (flight.logT or 0) + dt
    if flight.logT >= 0.5 then
        flight.logT = 0
        pcall(function()
            local c24 = actor:GetBodyPartsAnimationRate(24, false) or -1
            local v = actor:GetVelocity()
            local vel = math.sqrt(v.X^2 + v.Y^2 + v.Z^2)
            print(string.format("[XiVTOL] hover lim=%s fw=%s pend=%d c24=%.3f feSpd=%.0f vel=%.0f drift=%.1fcm\n",
                tostring(flight.hoverLimited), tostring(flight.fireWindow), pend, c24, nativeSpd, vel, flight.lastDriftCm or 0))
        end)
    end
end

function M.step(d, dt, padPressed)
    if not xiSeen.step then xiDiag.enter("XiVtol","step") end
    if d.vtolFailed then return end
    local ok, err = pcall(update, d, dt, padPressed)
    if not ok then
        M.release(d)
        d.vtolFailed = true
        reportError("[XiVTOL] Flight control stopped: " .. tostring(err) .. "\n")
    end
end
return M
