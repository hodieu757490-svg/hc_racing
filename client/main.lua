-----------------------
----   Variables   ----
-----------------------
local QBCore = exports['qb-core']:GetCoreObject()
local Countdown = 10
local ToFarCountdown = 10
local FinishedUITimeout = false

local RaceData = {
    InCreator = false,
    InRace = false,
    ClosestCheckpoint = 0,
}

local CreatorData = {
    RaceName = nil,
    RacerName = nil,
    Checkpoints = {},
    TireDistance = 3.0,
    ConfirmDelete = false,
}

local CurrentRaceData = {
    RaceId = nil,
    RaceName = nil,
    RacerName = nil,
    Checkpoints = {},
    Started = false,
    CurrentCheckpoint = nil,
    TotalLaps = 0,
    Lap = 0,
}

local uiReady = false
local lastHudState = {}
local lastPlayerRank = nil
local resultsHideToken = 0

local function getMyCitizenId()
    local pdata = QBCore.Functions.GetPlayerData()
    return pdata and pdata.citizenid or ''
end

local function sendHudConfig()
    SendNUIMessage({
        action       = 'config',
        left         = Config.Left,
        bottom       = Config.Bottom,
        scale        = Config.Scale,
        title        = CurrentRaceData.RaceName or '',
        showTitle    = Config.ShowTitle == true,
        soundEnabled = Config.SoundEnabled ~= false,
        soundVolume  = tonumber(Config.SoundVolume) or 0.55,
        myCitizenId  = getMyCitizenId()
    })
end

local function updateRaceHud(force)
    if not uiReady then return end

    local inRace = RaceData.InRace == true
    local show = (Config.OnlyInRace == false) or inRace
    if show and Config.HideInPauseMenu and IsPauseMenuActive() then
        show = false
    end

    local ped = PlayerPedId()
    local vehicle = GetVehiclePedIsIn(ped, false)
    local engine, maxEngine = 100, 100
    local body, maxBody = 100, 100

    if vehicle ~= 0 and DoesEntityExist(vehicle) then
        engine = math.floor(math.min(math.max(GetVehicleEngineHealth(vehicle) / 10.0, 0.0), 100.0) + 0.5)
        body   = math.floor(math.min(math.max(GetVehicleBodyHealth(vehicle) / 10.0, 0.0), 100.0) + 0.5)
    else
        show = false
    end

    local title = CurrentRaceData.RaceName or ''

    if force or lastHudState.title ~= title then
        lastHudState.title = title
        sendHudConfig()
    end

    if force or lastHudState.engine ~= engine or lastHudState.body ~= body
       or lastHudState.show ~= show then
        lastHudState.engine = engine
        lastHudState.body = body
        lastHudState.show = show
        SendNUIMessage({
            action    = 'update',
            engine    = engine,
            maxEngine = maxEngine,
            body      = body,
            maxBody   = maxBody,
            visible   = show
        })
    end
end

RegisterNUICallback('ready', function(_, cb)
    uiReady = true
    lastHudState = {}
    updateRaceHud(true)
    cb('ok')
end)

AddEventHandler('onClientResourceStart', function(res)
    if res ~= GetCurrentResourceName() then return end
    if uiReady then
        lastHudState = {}
        updateRaceHud(true)
    end
end)

CreateThread(function()
    while true do
        if uiReady then
            updateRaceHud(false)
        end
        local waitMs = math.max(50, tonumber(Config.UpdateMs) or 200)
        Wait(waitMs)
    end
end)

local RaceReturnData
local JoinRequestPending = false
local JoinSetupInProgress = false
local countdownToken = 0
local PlayerMetaDowned = false
local GhostActive = false

RegisterNetEvent('QBCore:Player:SetPlayerData', function(val)
    local md = val and val.metadata or {}
    PlayerMetaDowned = (md.isdead == true) or (md.inlaststand == true)
end)

local function isPlayerDowned(ped)
    if IsEntityDead(ped) or IsPedDeadOrDying(ped, true) then
        return true
    end
    if LocalPlayer.state.isDead or LocalPlayer.state.inLaststand then
        return true
    end
    return PlayerMetaDowned
end
local GhostEndTime = 0
local GhostThreadRunning = false
local GhostAlphaEntities = {}

local function disableCollisionsWithNearbyRaceVehicles(myVeh, raceId, targetCoords, radius)
    if not myVeh or myVeh == 0 or not DoesEntityExist(myVeh) or not raceId then
        return false
    end
    local refCoords = targetCoords and vector3(targetCoords.x, targetCoords.y, targetCoords.z) or GetEntityCoords(myVeh)
    local checkRadius = radius or 20.0
    local hasOverlapAtTarget = false
    local vehicles = GetGamePool('CVehicle')
    for i = 1, #vehicles do
        local veh = vehicles[i]
        if veh ~= myVeh and DoesEntityExist(veh) then
            local vehCoords = GetEntityCoords(veh)
            local dist = #(refCoords - vehCoords)
            if dist <= checkRadius and Entity(veh).state.hc_race_id == raceId then
                SetEntityNoCollisionEntity(myVeh, veh, true)
                SetEntityNoCollisionEntity(veh, myVeh, true)
                if dist < 3.5 then
                    hasOverlapAtTarget = true
                end
            end
        end
    end
    return hasOverlapAtTarget
end

local function resetGhostAlphas()
    for entity, _ in pairs(GhostAlphaEntities) do
        if DoesEntityExist(entity) then
            ResetEntityAlpha(entity)
        end
    end
    GhostAlphaEntities = {}
end

local function disableGhostMode()
    GhostActive = false
    GhostEndTime = 0
    local ped = PlayerPedId()
    local myVeh = GetVehiclePedIsIn(ped, false)
    if myVeh ~= 0 and DoesEntityExist(myVeh) then
        SetEntityInvincible(myVeh, false)
    end
    resetGhostAlphas()
end

local function enableGhostMode(durationSeconds)
    GhostActive = true
    if durationSeconds and durationSeconds > 0 then
        GhostEndTime = GetGameTimer() + math.floor(durationSeconds * 1000)
    else
        GhostEndTime = 0
    end

    if GhostThreadRunning then return end
    GhostThreadRunning = true

    CreateThread(function()
        local otherVehicles = {}
        local lastRefresh = 0

        while GhostActive and RaceData.InRace do
            local now = GetGameTimer()
            local ped = PlayerPedId()
            local myVeh = GetVehiclePedIsIn(ped, false)

            -- Hết thời gian Ghost Mode: chờ tối đa 5s nếu vẫn còn xe khác chồng lấn thân xe (< 5m) để tránh dính/nổ xe
            if GhostEndTime > 0 and now >= GhostEndTime then
                local stillOverlapping = false
                if myVeh ~= 0 and DoesEntityExist(myVeh) and (now - GhostEndTime) < 5000 then
                    local myCoords = GetEntityCoords(myVeh)
                    for i = 1, #otherVehicles do
                        local otherVeh = otherVehicles[i]
                        if DoesEntityExist(otherVeh) and #(myCoords - GetEntityCoords(otherVeh)) < 5.0 then
                            stillOverlapping = true
                            break
                        end
                    end
                end
                if not stillOverlapping then
                    GhostActive = false
                    break
                end
            end

            -- Quét mỗi 100ms để kịp nhận diện xe mới spawn đè lên ô lưới khi 100 người vào liên tiếp
            if now - lastRefresh >= 100 then
                lastRefresh = now
                otherVehicles = {}
                local activeSet = {}
                local selfAlpha = math.max(51, math.min(255, tonumber(Config.GhostSelfAlpha) or 220))
                local otherAlpha = math.max(51, math.min(255, tonumber(Config.GhostOtherAlpha) or 165))
                local radius = math.max(15.0, tonumber(Config.GhostCheckRadius) or 35.0)
                local myRaceId = CurrentRaceData.RaceId

                if myVeh ~= 0 and DoesEntityExist(myVeh) and myRaceId then
                    local myCoords = GetEntityCoords(myVeh)
                    SetEntityAlpha(myVeh, selfAlpha, false)
                    GhostAlphaEntities[myVeh] = true
                    activeSet[myVeh] = true

                    -- Chỉ lọc xe thuộc cùng cuộc đua trong bán kính 35m (nhẹ cực kỳ dù 200 tay đua)
                    local vehicles = GetGamePool('CVehicle')
                    for i = 1, #vehicles do
                        local veh = vehicles[i]
                        if veh ~= myVeh and DoesEntityExist(veh) then
                            if #(myCoords - GetEntityCoords(veh)) <= radius then
                                if Entity(veh).state.hc_race_id == myRaceId then
                                    otherVehicles[#otherVehicles + 1] = veh
                                    SetEntityAlpha(veh, otherAlpha, false)
                                    GhostAlphaEntities[veh] = true
                                    activeSet[veh] = true
                                end
                            end
                        end
                    end
                end

                -- Trả alpha về bình thường cho xe đã đi xa khỏi bán kính 35m
                for entity, _ in pairs(GhostAlphaEntities) do
                    if not activeSet[entity] then
                        if DoesEntityExist(entity) then
                            ResetEntityAlpha(entity)
                        end
                        GhostAlphaEntities[entity] = nil
                    end
                end
            end

            if myVeh ~= 0 and DoesEntityExist(myVeh) then
                for i = 1, #otherVehicles do
                    local otherVeh = otherVehicles[i]
                    if DoesEntityExist(otherVeh) then
                        SetEntityNoCollisionEntity(myVeh, otherVeh, true)
                        SetEntityNoCollisionEntity(otherVeh, myVeh, true)
                    end
                end
            end

            Wait(0)
        end

        resetGhostAlphas()
        GhostThreadRunning = false
    end)
end

local function extendGhostMode(durationSeconds)
    local secs = tonumber(durationSeconds) or 0
    if secs <= 0 then return end
    if GhostActive and GhostEndTime > 0 then
        local targetEnd = GetGameTimer() + math.floor(secs * 1000)
        if targetEnd > GhostEndTime then
            GhostEndTime = targetEnd
        end
    elseif not GhostActive then
        enableGhostMode(secs)
    end
end

local lastVehicleResetTime = 0
local resetKeyHeld = false
local resetHoldToken = 0
local resetTextUiVisible = false

local function cancelVehicleResetHold()
    resetKeyHeld = false
    resetHoldToken = resetHoldToken + 1
    if resetTextUiVisible then
        resetTextUiVisible = false
        lib.hideTextUI()
    end
end

local function CaptureRaceReturnPosition()
    local ped = PlayerPedId()
    local vehicle = GetVehiclePedIsIn(ped, false)
    local isDriver = vehicle ~= 0 and DoesEntityExist(vehicle) and GetPedInVehicleSeat(vehicle, -1) == ped
    local entity = isDriver and vehicle or ped
    local coords = GetEntityCoords(entity)
    local vehicleNetId = nil
    -- Chỉ lưu vehicleNetId khi người chơi thực sự là tài xế (ghế -1), tránh kéo xe của bạn khi ngồi ghế phụ
    if isDriver and NetworkGetEntityIsNetworked(vehicle) then
        local netId = NetworkGetNetworkIdFromEntity(vehicle)
        if netId and netId ~= 0 then
            vehicleNetId = netId
        end
    end
    RaceReturnData = {
        coords = { x = coords.x, y = coords.y, z = coords.z },
        heading = GetEntityHeading(entity),
        vehicleNetId = vehicleNetId
    }
end

local function IsInRequiredRaceVehicle()
    local ped = PlayerPedId()
    local vehicle = GetVehiclePedIsIn(ped, false)
    if vehicle == 0 or GetPedInVehicleSeat(vehicle, -1) ~= ped then return false end

    local requiredModel = CurrentRaceData.VehicleModel
    return not requiredModel or requiredModel == 'all' or GetEntityModel(vehicle) == GetHashKey(requiredModel)
end

-----------------------
----   Functions   ----
-----------------------

function LoadModel(model)
    while not HasModelLoaded(model) do
          RequestModel(model)
          Wait(10)
    end
end

function DeleteClosestObject(coords, model)
    local Obj = GetClosestObjectOfType(coords.x, coords.y, coords.z, 5.0, model, 0, 0, 0)
    if Obj ~= 0 and DoesEntityExist(Obj) then
        DeleteObject(Obj)
    end
end

function CreatePile(offset, model)
    LoadModel(model)

    local Obj = CreateObject(model, offset.x, offset.y, offset.z, false, false, false)
    PlaceObjectOnGroundProperly(Obj)
    FreezeEntityPosition(Obj, true)
    SetEntityAsMissionEntity(Obj, true, true)

    return Obj
end

local function DeletePileEntity(handle, fallbackCoords)
    if handle and handle ~= 0 and DoesEntityExist(handle) then
        SetEntityAsMissionEntity(handle, true, true)
        DeleteObject(handle)
        return
    end
    if fallbackCoords then
        DeleteClosestObject(fallbackCoords, Config.CheckpointPileModel)
    end
end

function DeleteAllCheckpoints()
    for k, _ in pairs(CreatorData.Checkpoints) do
        local CurrentCheckpoint = CreatorData.Checkpoints[k]
        if CurrentCheckpoint then
            if CurrentCheckpoint.pileleft then
                DeletePileEntity(CurrentCheckpoint.pileleft, CurrentCheckpoint.offset and CurrentCheckpoint.offset.left)
                CurrentCheckpoint.pileleft = nil
            end
            if CurrentCheckpoint.pileright then
                DeletePileEntity(CurrentCheckpoint.pileright, CurrentCheckpoint.offset and CurrentCheckpoint.offset.right)
                CurrentCheckpoint.pileright = nil
            end
        end
    end

    for k, _ in pairs(CurrentRaceData.Checkpoints) do
        local CurrentCheckpoint = CurrentRaceData.Checkpoints[k]
        if CurrentCheckpoint then
            if CurrentCheckpoint.pileleft then
                DeletePileEntity(CurrentCheckpoint.pileleft, CurrentCheckpoint.offset and CurrentCheckpoint.offset.left)
                CurrentCheckpoint.pileleft = nil
            end
            if CurrentCheckpoint.pileright then
                DeletePileEntity(CurrentCheckpoint.pileright, CurrentCheckpoint.offset and CurrentCheckpoint.offset.right)
                CurrentCheckpoint.pileright = nil
            end
        end
    end
end

function DeleteCheckpoint()
    local NewCheckpoints = {}
    if RaceData.ClosestCheckpoint ~= 0 then
        local ClosestCheckpoint = CreatorData.Checkpoints[RaceData.ClosestCheckpoint]

        if ClosestCheckpoint then
            if ClosestCheckpoint.blip then
                RemoveBlip(ClosestCheckpoint.blip)
                ClosestCheckpoint.blip = nil
            end
            if ClosestCheckpoint.pileleft then
                DeletePileEntity(ClosestCheckpoint.pileleft, ClosestCheckpoint.offset and ClosestCheckpoint.offset.left)
                ClosestCheckpoint.pileleft = nil
            end
            if ClosestCheckpoint.pileright then
                DeletePileEntity(ClosestCheckpoint.pileright, ClosestCheckpoint.offset and ClosestCheckpoint.offset.right)
                ClosestCheckpoint.pileright = nil
            end

            for id, data in ipairs(CreatorData.Checkpoints) do
                if id ~= RaceData.ClosestCheckpoint then
                    NewCheckpoints[#NewCheckpoints + 1] = data
                end
            end
            CreatorData.Checkpoints = NewCheckpoints
            for id, data in ipairs(CreatorData.Checkpoints) do
                if data.blip then
                    RemoveBlip(data.blip)
                end
                data.blip = CreateCheckpointBlip(data.coords, id)
            end
        else
            QBCore.Functions.Notify(Lang:t("error.slow_down"), 'error')
        end
    else
        QBCore.Functions.Notify(Lang:t("error.slow_down"), 'error')
    end
end

function DeleteCreatorCheckpoints()
    for id, _ in pairs(CreatorData.Checkpoints) do
        local CurrentCheckpoint = CreatorData.Checkpoints[id]
        if CurrentCheckpoint then
            if CurrentCheckpoint.blip then
                RemoveBlip(CurrentCheckpoint.blip)
                CurrentCheckpoint.blip = nil
            end
            if CurrentCheckpoint.pileleft then
                DeletePileEntity(CurrentCheckpoint.pileleft, CurrentCheckpoint.offset and CurrentCheckpoint.offset.left)
                CurrentCheckpoint.pileleft = nil
            end
            if CurrentCheckpoint.pileright then
                DeletePileEntity(CurrentCheckpoint.pileright, CurrentCheckpoint.offset and CurrentCheckpoint.offset.right)
                CurrentCheckpoint.pileright = nil
            end
        end
    end
end

function SetupPiles()
    for k, v in pairs(CreatorData.Checkpoints) do
        if not CreatorData.Checkpoints[k].pileleft then
            CreatorData.Checkpoints[k].pileleft = CreatePile(v.offset.left, Config.CheckpointPileModel)
        end

        if not CreatorData.Checkpoints[k].pileright then
            CreatorData.Checkpoints[k].pileright = CreatePile(v.offset.right, Config.CheckpointPileModel)
        end
    end
end

function SaveRace()
    local RaceDistance = 0

    for k, v in pairs(CreatorData.Checkpoints) do
        if k + 1 <= #CreatorData.Checkpoints then
            local checkpointdistance = #(vector3(v.coords.x, v.coords.y, v.coords.z) - vector3(CreatorData.Checkpoints[k + 1].coords.x, CreatorData.Checkpoints[k + 1].coords.y, CreatorData.Checkpoints[k + 1].coords.z))
            RaceDistance = RaceDistance + checkpointdistance
        end
    end

    CreatorData.RaceDistance = RaceDistance

    TriggerServerEvent('hc_racing:server:SaveRace', CreatorData)
    QBCore.Functions.Notify(Lang:t("success.race_saved")..'('..CreatorData.RaceName..')', 'success')

    DeleteCreatorCheckpoints()

    RaceData.InCreator = false
    CreatorData.RaceName = nil
    CreatorData.RacerName = nil
    CreatorData.Checkpoints = {}
end

function GetClosestCheckpoint()
    local pos = GetEntityCoords(PlayerPedId(), true)
    local current = nil
    local dist = nil
    for id,_ in pairs(CreatorData.Checkpoints) do
        if current ~= nil then
            if #(pos - vector3(CreatorData.Checkpoints[id].coords.x, CreatorData.Checkpoints[id].coords.y, CreatorData.Checkpoints[id].coords.z)) < dist then
                current = id
                dist = #(pos - vector3(CreatorData.Checkpoints[id].coords.x, CreatorData.Checkpoints[id].coords.y, CreatorData.Checkpoints[id].coords.z))
            end
        else
            dist = #(pos - vector3(CreatorData.Checkpoints[id].coords.x, CreatorData.Checkpoints[id].coords.y, CreatorData.Checkpoints[id].coords.z))
            current = id
        end
    end
    RaceData.ClosestCheckpoint = current
end

function CreatorUI()
    CreateThread(function()
        while true do
            if RaceData.InCreator then
                SendNUIMessage({
                    action = "Update",
                    type = "creator",
                    data = CreatorData,
                    racedata = RaceData,
                    active = true,
                })
            else
                SendNUIMessage({
                    action = "Update",
                    type = "creator",
                    data = CreatorData,
                    racedata = RaceData,
                    active = false,
                })
                break
            end
            Wait(200)
        end
    end)
end

function AddCheckpoint()
    local PlayerPed = PlayerPedId()
    local PlayerPos = GetEntityCoords(PlayerPed)
    local PlayerVeh = GetVehiclePedIsIn(PlayerPed)
    local Offset = {
        left = {
            x = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).x,
            y = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).y,
            z = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).z,
        },
        right = {
            x = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).x,
            y = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).y,
            z = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).z,
        }
    }

    CreatorData.Checkpoints[#CreatorData.Checkpoints+1] = {
        coords = {
            x = PlayerPos.x,
            y = PlayerPos.y,
            z = PlayerPos.z,
        },
        offset = Offset,
    }


    for id, CheckpointData in pairs(CreatorData.Checkpoints) do
        if CheckpointData.blip ~= nil then
            RemoveBlip(CheckpointData.blip)
        end

        CheckpointData.blip = CreateCheckpointBlip(CheckpointData.coords, id)
    end
end

function CreateCheckpointBlip(coords, id)
    local Blip = AddBlipForCoord(coords.x, coords.y, coords.z)

    SetBlipSprite(Blip, 1)
    SetBlipDisplay(Blip, 4)
    SetBlipScale(Blip, 0.8)
    SetBlipAsShortRange(Blip, true)
    SetBlipColour(Blip, 26)
    ShowNumberOnBlip(Blip, id)
    SetBlipShowCone(Blip, false)
    BeginTextCommandSetBlipName("STRING")
    AddTextComponentSubstringPlayerName("Chốt: "..id)
    EndTextCommandSetBlipName(Blip)

    return Blip
end

function CreatorLoop()
    CreateThread(function()
        while RaceData.InCreator do
            local PlayerPed = PlayerPedId()
            local PlayerVeh = GetVehiclePedIsIn(PlayerPed)

            if PlayerVeh ~= 0 then
                if IsControlJustPressed(0, 161) or IsDisabledControlJustPressed(0, 161) then
                    AddCheckpoint()
                end

                if IsControlJustPressed(0, 162) or IsDisabledControlJustPressed(0, 162) then
                    if CreatorData.Checkpoints and next(CreatorData.Checkpoints) then
                        DeleteCheckpoint()
                    else
                        QBCore.Functions.Notify(Lang:t("error.no_checkpoints_to_delete"), 'error')
                    end
                end

                if IsControlJustPressed(0, 311) or IsDisabledControlJustPressed(0, 311) then
                    if CreatorData.Checkpoints and #CreatorData.Checkpoints >= Config.MinimumCheckpoints then
                        SaveRace()
                    else
                        QBCore.Functions.Notify(Lang:t("error.not_enough_checkpoints")..Config.MinimumCheckpoints, 'error')
                    end
                end

                if IsControlJustPressed(0, 40) or IsDisabledControlJustPressed(0, 40) then
                    if CreatorData.TireDistance < Config.MaxTireDistance then
                        CreatorData.TireDistance = CreatorData.TireDistance + 1.0
                    else
                        QBCore.Functions.Notify(Lang:t("error.max_tire_distance")..Config.MaxTireDistance)
                    end
                end

                if IsControlJustPressed(0, 39) or IsDisabledControlJustPressed(0, 39) then
                    if CreatorData.TireDistance > Config.MinTireDistance then
                        CreatorData.TireDistance = CreatorData.TireDistance - 1.0
                    else
                        QBCore.Functions.Notify(Lang:t("error.min_tire_distance")..Config.MinTireDistance)
                    end
                end
            else
                local coords = GetEntityCoords(PlayerPedId())
                DrawText3Ds(coords.x, coords.y, coords.z, Lang:t("text.get_in_vehicle"))
            end

            if IsControlJustPressed(0, 163) or IsDisabledControlJustPressed(0, 163) then
                if not CreatorData.ConfirmDelete then
                    CreatorData.ConfirmDelete = true
                    QBCore.Functions.Notify(Lang:t("error.editor_confirm"), 'error')
                else
                    DeleteCreatorCheckpoints()

                    RaceData.InCreator = false
                    CreatorData.RaceName = nil
                    CreatorData.Checkpoints = {}
                    QBCore.Functions.Notify(Lang:t("error.editor_canceled"), 'error')
                    CreatorData.ConfirmDelete = false
                end
            end
            Wait(0)
        end
    end)
end

local raceUiToken = 0

function RaceUI()
    raceUiToken = raceUiToken + 1
    local myToken = raceUiToken
    FinishedUITimeout = false

    CreateThread(function()
        while raceUiToken == myToken do
            if CurrentRaceData.Checkpoints ~= nil and next(CurrentRaceData.Checkpoints) ~= nil then
                if CurrentRaceData.Started then
                    CurrentRaceData.RaceTime = CurrentRaceData.RaceTime + 1
                    CurrentRaceData.TotalTime = CurrentRaceData.TotalTime + 1
                end
                SendNUIMessage({
                    action = "Update",
                    type = "race",
                    data = {
                        CurrentCheckpoint = CurrentRaceData.CurrentCheckpoint,
                        TotalCheckpoints = #CurrentRaceData.Checkpoints,
                        TotalLaps = CurrentRaceData.TotalLaps,
                        CurrentLap = CurrentRaceData.Lap,
                        RaceStarted = CurrentRaceData.Started,
                        RaceName = CurrentRaceData.RaceName,
                        Time = CurrentRaceData.RaceTime,
                        TotalTime = CurrentRaceData.TotalTime,
                        BestLap = CurrentRaceData.BestLap,
                        TimeLimit = CurrentRaceData.TimeLimit or 0,
                    },
                    racedata = RaceData,
                    active = true,
                })
            else
                if not FinishedUITimeout then
                    FinishedUITimeout = true
                    SetTimeout(10000, function()
                        if raceUiToken ~= myToken then return end
                        FinishedUITimeout = false
                        SendNUIMessage({
                            action = "Update",
                            type = "race",
                            data = {},
                            racedata = RaceData,
                            active = false,
                        })
                    end)
                end
                break
            end
            Wait(1000)
        end
    end)
end

function SetupRace(RaceData, Laps)
    RaceData.RaceId = RaceData.RaceId
    CurrentRaceData = {
        RaceId = RaceData.RaceId,
        Creator = RaceData.Creator,
        OrganizerCID = RaceData.OrganizerCID,
        RacerName = RaceData.RacerName,
        RaceName = RaceData.RaceName,
        Checkpoints = {},
        Started = false,
        CurrentCheckpoint = 1,
        TotalLaps = Laps,
        TimeLimit = tonumber(RaceData.TimeLimit) or 0,
        VehicleModel = RaceData.VehicleModel or 'all',
        Lap = 1,
        RaceTime = 0,
        TotalTime = 0,
        BestLap = 0,
        Racers = {}
    }

    local availableCheckpoints = RaceData.Checkpoints or {}
    local checkpointCount = tonumber(RaceData.ActiveCheckpointCount) or #availableCheckpoints
    for index = 1, math.min(checkpointCount, #availableCheckpoints) do
        CurrentRaceData.Checkpoints[index] = availableCheckpoints[index]
    end

    LoadModel(Config.CheckpointPileModel)
    for k, v in ipairs(CurrentRaceData.Checkpoints) do
        -- Bỏ cọc lốp ở Checkpoint 1 (vạch xuất phát) để không cản lưới xe 2 hàng; giữ nguyên từ chốt 2 trở đi
        if k ~= 1 then
            CurrentRaceData.Checkpoints[k].pileleft = CreatePile(v.offset.left, Config.CheckpointPileModel)
            CurrentRaceData.Checkpoints[k].pileright = CreatePile(v.offset.right, Config.CheckpointPileModel)
        end
        CurrentRaceData.Checkpoints[k].blip = CreateCheckpointBlip(v.coords, k)
        if k % 10 == 0 then Wait(0) end
    end
    SetModelAsNoLongerNeeded(Config.CheckpointPileModel)

    RaceUI()
end

function showNonLoopParticle(dict, particleName, coords, scale, time)
    while not HasNamedPtfxAssetLoaded(dict) do
        RequestNamedPtfxAsset(dict)
        Wait(0)
    end

    UseParticleFxAssetNextCall(dict)
    local particleHandle = StartParticleFxLoopedAtCoord(particleName, coords.x, coords.y, coords.z, 0.0, 0.0, 0.0, scale, false, false, false)
    SetParticleFxLoopedColour(particleHandle, 0, 255, 0 ,0)
    return particleHandle
end

function DoPilePfx(checkpointIndex)
    local idx = checkpointIndex or CurrentRaceData.CurrentCheckpoint
    local cpData = idx and CurrentRaceData.Checkpoints[idx] or nil
    if cpData ~= nil and cpData.offset ~= nil then
        local Timeout = 500
        local Size = 2.0
        local left = showNonLoopParticle('core', 'ent_sht_flame', cpData.offset.left, Size)
        local right = showNonLoopParticle('core', 'ent_sht_flame', cpData.offset.right, Size)
        if CurrentRaceData.Started then
            SendNUIMessage({ action = 'sound', sound = 'checkpoint' })
        end

        SetTimeout(Timeout, function()
            StopParticleFxLooped(left, false)
            StopParticleFxLooped(right, false)
        end)
    end
end

local function GetMaxDistance(OffsetCoords)
    local Distance = #(vector3(OffsetCoords.left.x, OffsetCoords.left.y, OffsetCoords.left.z) - vector3(OffsetCoords.right.x, OffsetCoords.right.y, OffsetCoords.right.z))
    local Retval = 7.5
    if Distance > 20.0 then
        Retval = 12.5
    end
    return Retval
end

function SecondsToClock(seconds)
    local seconds = tonumber(seconds)
    local retval = 0
    if seconds <= 0 then
        retval = "00:00:00";
    else
        hours = string.format("%02.f", math.floor(seconds/3600));
        mins = string.format("%02.f", math.floor(seconds/60 - (hours*60)));
        secs = string.format("%02.f", math.floor(seconds - hours*3600 - mins *60));
        retval = hours..":"..mins..":"..secs
    end
    return retval
end

local wrongWaySince = 0
local wrongWayActive = false
local cachedArrowVeh = 0
local cachedRoofOffsetZ = 1.95

local function drawQuad2Sided(p1, p2, p3, p4, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p2.x, p2.y, p2.z, p3.x, p3.y, p3.z, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p3.x, p3.y, p3.z, p2.x, p2.y, p2.z, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p3.x, p3.y, p3.z, p4.x, p4.y, p4.z, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p4.x, p4.y, p4.z, p3.x, p3.y, p3.z, r, g, b, a)
end

local function drawTri2Sided(p1, p2, p3, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p2.x, p2.y, p2.z, p3.x, p3.y, p3.z, r, g, b, a)
    DrawPoly(p1.x, p1.y, p1.z, p3.x, p3.y, p3.z, p2.x, p2.y, p2.z, r, g, b, a)
end

local function draw3DGuidanceArrow(origin, dir, isWrongWay)
    local fwd = dir
    local rLen = math.sqrt(fwd.y * fwd.y + fwd.x * fwd.x)
    local right
    if rLen > 0.001 then
        right = vector3(fwd.y / rLen, -fwd.x / rLen, 0.0)
    else
        right = vector3(1.0, 0.0, 0.0)
    end
    local up = vector3(
        right.y * fwd.z - right.z * fwd.y,
        right.z * fwd.x - right.x * fwd.z,
        right.x * fwd.y - right.y * fwd.x
    )

    local function pt(f, r, u)
        return origin + fwd * f + right * r + up * u
    end

    -- Bảng màu đồng bộ xanh dương đậm (đổi sang đỏ rực khi đi ngược chiều)
    local tr, tg, tb, ta = 56, 189, 248, 225     -- Mặt trên mũi tên chính (Electric Sky)
    local br, bg, bb, ba = 29, 78, 216, 235      -- Viền khối 3D / mặt dưới (Deep Royal Blue)
    local cr, cg, cb = 37, 99, 235               -- Đuôi chevron thứ hai (Royal Cobalt)
    if isWrongWay then
        tr, tg, tb, ta = 255, 68, 82, 240
        br, bg, bb, ba = 153, 27, 27, 245
        cr, cg, cb = 239, 68, 68
    end

    local h = 0.055 -- Độ dày khối 3D

    -- 1. Mũi tên Delta chính phía trước (khối 3D có mặt trên, mặt dưới và cạnh vát)
    local tipT    = pt(0.76,  0.00,  h)
    local leftT   = pt(-0.02, -0.44, h)
    local rightT  = pt(-0.02,  0.44, h)
    local notchT  = pt(0.20,  0.00,  h)

    local tipB    = pt(0.76,  0.00, -h)
    local leftB   = pt(-0.02, -0.44, -h)
    local rightB  = pt(-0.02,  0.44, -h)
    local notchB  = pt(0.20,  0.00, -h)

    -- Mặt trên sáng + mặt dưới xanh đậm
    drawTri2Sided(tipT, leftT, notchT, tr, tg, tb, ta)
    drawTri2Sided(tipT, notchT, rightT, tr, tg, tb, ta)
    drawTri2Sided(tipB, leftB, notchB, br, bg, bb, ba)
    drawTri2Sided(tipB, notchB, rightB, br, bg, bb, ba)

    -- Cạnh khối 3D tạo chiều sâu
    drawQuad2Sided(tipT, leftT, leftB, tipB, br, bg, bb, ba)
    drawQuad2Sided(tipT, rightT, rightB, tipB, br, bg, bb, ba)
    drawQuad2Sided(leftT, notchT, notchB, leftB, br, bg, bb, ba)
    drawQuad2Sided(rightT, notchT, notchB, rightB, br, bg, bb, ba)

    -- 2. Đuôi Chevron tốc độ phía sau (nhấp nháy nhẹ tạo cảm giác chỉ hướng về trước)
    local pulse = math.floor(145 + math.sin(GetGameTimer() * 0.008) * 65)
    local cTip    = pt(-0.04,  0.00, 0.0)
    local cNotch  = pt(-0.22,  0.00, 0.0)
    local cOutL   = pt(-0.44, -0.34, 0.0)
    local cInL    = pt(-0.60, -0.34, 0.0)
    local cOutR   = pt(-0.44,  0.34, 0.0)
    local cInR    = pt(-0.60,  0.34, 0.0)

    drawQuad2Sided(cTip, cOutL, cInL, cNotch, cr, cg, cb, pulse)
    drawQuad2Sided(cTip, cNotch, cInR, cOutR, cr, cg, cb, pulse)
end

local function setWrongWayState(state)
    state = state == true
    if wrongWayActive == state then return end
    wrongWayActive = state
    SendNUIMessage({ action = 'wrongWay', active = state })
end

function DeleteCurrentRaceCheckpoints()
    for k, _ in pairs(CurrentRaceData.Checkpoints) do
        local CurrentCheckpoint = CurrentRaceData.Checkpoints[k]
        if CurrentCheckpoint then
            if CurrentCheckpoint.blip then
                RemoveBlip(CurrentCheckpoint.blip)
                CurrentCheckpoint.blip = nil
            end
            if CurrentCheckpoint.pileleft then
                DeletePileEntity(CurrentCheckpoint.pileleft, CurrentCheckpoint.offset and CurrentCheckpoint.offset.left)
                CurrentCheckpoint.pileleft = nil
            end
            if CurrentCheckpoint.pileright then
                DeletePileEntity(CurrentCheckpoint.pileright, CurrentCheckpoint.offset and CurrentCheckpoint.offset.right)
                CurrentCheckpoint.pileright = nil
            end
        end
    end

    CurrentRaceData.RaceName = nil
    CurrentRaceData.Checkpoints = {}
    CurrentRaceData.Started = false
    CurrentRaceData.CurrentCheckpoint = 0
    CurrentRaceData.TotalLaps = 0
    CurrentRaceData.Lap = 0
    CurrentRaceData.RaceTime = 0
    CurrentRaceData.TotalTime = 0
    CurrentRaceData.BestLap = 0
    CurrentRaceData.RaceId = nil
    CurrentRaceData.RacerName = nil
    RaceData.InRace = false
    JoinSetupInProgress = false
    cachedArrowVeh = 0
    countdownToken = countdownToken + 1
    lastVehicleResetTime = 0
    cancelVehicleResetHold()
    wrongWaySince = 0
    setWrongWayState(false)
    SetWaypointOff()
    SendNUIMessage({ action = 'countdown', active = false })
    SendNUIMessage({ action = 'finishGrace', active = false })
    disableGhostMode()
    updateRaceHud(true)
end

local function updateBestLap()
    local lapTime = tonumber(CurrentRaceData.RaceTime) or 0
    if lapTime > 0 and (CurrentRaceData.BestLap == 0 or lapTime < CurrentRaceData.BestLap) then
        CurrentRaceData.BestLap = lapTime
    end
end

function FinishRace()
    local raceId = CurrentRaceData.RaceId
    local totalTime = CurrentRaceData.TotalTime
    local totalLaps = CurrentRaceData.TotalLaps
    local bestLap = CurrentRaceData.BestLap
    TriggerServerEvent('hc_racing:server:FinishPlayer', { RaceId = raceId }, totalTime, totalLaps, bestLap)
    DeleteCurrentRaceCheckpoints()
end

function Info()
    local PlayerPed = PlayerPedId()
    local plyVeh = GetVehiclePedIsIn(PlayerPed, false)
    local IsDriver = GetPedInVehicleSeat(plyVeh, -1) == PlayerPed
    local returnValue = plyVeh ~= 0 and plyVeh ~= nil and IsDriver
    return returnValue, plyVeh
end

exports('IsInRace', IsInRace)
function IsInRace()
    local retval = false
    if RaceData.InRace then
        retval = true
    end
    return retval
end

exports('IsInEditor', IsInEditor)
function IsInEditor()
    local retval = false
    if RaceData.InCreator then
        retval = true
    end
    return retval
end

function DrawText3Ds(x, y, z, text)
	SetTextScale(0.35, 0.35)
    SetTextFont(4)
    SetTextProportional(1)
    SetTextColour(255, 255, 255, 215)
    SetTextEntry("STRING")
    SetTextCentre(true)
    AddTextComponentString(text)
    SetDrawOrigin(x,y,z, 0)
    DrawText(0.0, 0.0)
    local factor = (string.len(text)) / 370
    DrawRect(0.0, 0.0+0.0125, 0.017+ factor, 0.03, 0, 0, 0, 75)
    ClearDrawOrigin()
end

-----------------------
----   Threads     ----
-----------------------

local function SetNextRaceWaypoint(checkpointIndex)
    local checkpoints = CurrentRaceData.Checkpoints or {}
    local checkpointCount = #checkpoints
    if checkpointCount == 0 then return nil end

    if not checkpointIndex or checkpointIndex > checkpointCount then
        checkpointIndex = 1
    end

    local checkpoint = checkpoints[checkpointIndex]
    SetNewWaypoint(checkpoint.coords.x, checkpoint.coords.y)
    return checkpointIndex
end

CreateThread(function()
    while true do
        if RaceData.InCreator then
            GetClosestCheckpoint()
            SetupPiles()
        end
        Wait(1000)
    end
end)

CreateThread(function()
    while true do

        local ped = PlayerPedId()
        local pos = GetEntityCoords(ped)

        if CurrentRaceData.Started then
            local veh = GetVehiclePedIsIn(ped, false)
            local isDead = isPlayerDowned(ped)
            local vehDestroyed = veh ~= 0 and (not IsVehicleDriveable(veh, false) or GetVehicleEngineHealth(veh) <= -300.0)
            if isDead or vehDestroyed then
                local raceId = CurrentRaceData.RaceId
                CurrentRaceData.Started = false
                QBCore.Functions.Notify('Bạn đã gặp tai nạn/hỏng xe và bị loại khỏi cuộc đua.', 'error')
                TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = raceId })
            elseif not IsInRequiredRaceVehicle() then
                local raceId = CurrentRaceData.RaceId
                CurrentRaceData.Started = false
                if CurrentRaceData.VehicleModel and CurrentRaceData.VehicleModel ~= 'all' then
                    QBCore.Functions.Notify(Lang:t('error.vehicle_required') .. CurrentRaceData.VehicleModel, 'error')
                else
                    QBCore.Functions.Notify(Lang:t('error.must_be_in_vehicle'), 'error')
                end
                TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = raceId })
            end
        end

        if CurrentRaceData.RaceName ~= nil then
            if CurrentRaceData.Started then
                local cp = 0
                if CurrentRaceData.CurrentCheckpoint + 1 > #CurrentRaceData.Checkpoints then
                    cp = 1
                else
                    cp = CurrentRaceData.CurrentCheckpoint + 1
                end
                local data = CurrentRaceData.Checkpoints[cp]
                local CheckpointDistance = #(pos - vector3(data.coords.x, data.coords.y, data.coords.z))
                local MaxDistance = GetMaxDistance(CurrentRaceData.Checkpoints[cp].offset)

                -- Mũi tên 3D trên nóc xe + Cảnh báo đi ngược chiều (Wrong Way)
                local activeVeh = GetVehiclePedIsIn(ped, false)
                if activeVeh ~= 0 and data and data.coords then
                    if activeVeh ~= cachedArrowVeh then
                        cachedArrowVeh = activeVeh
                        local _, maxDim = GetModelDimensions(GetEntityModel(activeVeh))
                        cachedRoofOffsetZ = (maxDim and maxDim.z or 1.15) + 0.85
                    end

                    local bob = math.sin(GetGameTimer() * 0.0045) * 0.06
                    local arrowPos = GetOffsetFromEntityInWorldCoords(activeVeh, 0.0, 0.15, cachedRoofOffsetZ + bob)
                    local targetPos = vector3(data.coords.x, data.coords.y, data.coords.z + 1.0)
                    local diff = targetPos - arrowPos
                    local dist = #diff

                    local speedKmh = GetEntitySpeed(activeVeh) * 3.6
                    if dist > 12.0 and speedKmh > 15.0 then
                        local fwd = GetEntityForwardVector(activeVeh)
                        local dir2dLen = math.sqrt(diff.x * diff.x + diff.y * diff.y)
                        local dot = dir2dLen > 0.001 and ((fwd.x * diff.x + fwd.y * diff.y) / dir2dLen) or 1.0
                        if dot < -0.35 then
                            if wrongWaySince == 0 then
                                wrongWaySince = GetGameTimer()
                            end
                            local threshMs = math.max(500, math.floor((tonumber(Config.WrongWaySeconds) or 2.0) * 1000))
                            if (GetGameTimer() - wrongWaySince) >= threshMs then
                                setWrongWayState(true)
                            end
                        else
                            wrongWaySince = 0
                            setWrongWayState(false)
                        end
                    elseif dist <= 12.0 then
                        wrongWaySince = 0
                        setWrongWayState(false)
                    end

                    if Config.EnableGuidanceArrow ~= false and dist > 2.5 then
                        local nd = diff / dist
                        draw3DGuidanceArrow(arrowPos, nd, wrongWayActive)
                    end
                else
                    wrongWaySince = 0
                    setWrongWayState(false)
                end

                if CheckpointDistance < MaxDistance then
                    if CurrentRaceData.TotalLaps == 0 then
                        if CurrentRaceData.CurrentCheckpoint + 1 < #CurrentRaceData.Checkpoints then
                            CurrentRaceData.CurrentCheckpoint = CurrentRaceData.CurrentCheckpoint + 1
                            SetNextRaceWaypoint(CurrentRaceData.CurrentCheckpoint + 1)
                            TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, false)
                            DoPilePfx(CurrentRaceData.CurrentCheckpoint)
                            PlaySound(-1, "SELECT", "HUD_FRONTEND_DEFAULT_SOUNDSET", 0, 0, 1)
                            SetBlipScale(CurrentRaceData.Checkpoints[CurrentRaceData.CurrentCheckpoint].blip, 0.6)
                            SetBlipScale(CurrentRaceData.Checkpoints[CurrentRaceData.CurrentCheckpoint + 1].blip, 1.0)
                        else
                            CurrentRaceData.CurrentCheckpoint = CurrentRaceData.CurrentCheckpoint + 1
                            DoPilePfx(cp)
                            PlaySound(-1, "SELECT", "HUD_FRONTEND_DEFAULT_SOUNDSET", 0, 0, 1)
                            TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, true)
                            FinishRace()
                        end
                    else
                        if CurrentRaceData.CurrentCheckpoint + 1 > #CurrentRaceData.Checkpoints then
                            if CurrentRaceData.Lap + 1 > CurrentRaceData.TotalLaps then
                                updateBestLap()
                                DoPilePfx(cp)
                                PlaySound(-1, "SELECT", "HUD_FRONTEND_DEFAULT_SOUNDSET", 0, 0, 1)
                                CurrentRaceData.CurrentCheckpoint = CurrentRaceData.CurrentCheckpoint + 1
                                TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, true)
                                FinishRace()
                            else
                                DoPilePfx(cp)
                                PlaySound(-1, "SELECT", "HUD_FRONTEND_DEFAULT_SOUNDSET", 0, 0, 1)
                                updateBestLap()
                                CurrentRaceData.RaceTime = 0
                                CurrentRaceData.Lap = CurrentRaceData.Lap + 1
                                CurrentRaceData.CurrentCheckpoint = 1
                                SetNextRaceWaypoint(CurrentRaceData.CurrentCheckpoint + 1)
                                TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, false)
                            end
                        else
                            CurrentRaceData.CurrentCheckpoint = CurrentRaceData.CurrentCheckpoint + 1
                            if CurrentRaceData.CurrentCheckpoint ~= #CurrentRaceData.Checkpoints then
                                SetNextRaceWaypoint(CurrentRaceData.CurrentCheckpoint + 1)
                                TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, false)
                                SetBlipScale(CurrentRaceData.Checkpoints[CurrentRaceData.CurrentCheckpoint].blip, 0.6)
                                SetBlipScale(CurrentRaceData.Checkpoints[CurrentRaceData.CurrentCheckpoint + 1].blip, 1.0)
                            else
                                SetNewWaypoint(CurrentRaceData.Checkpoints[1].coords.x, CurrentRaceData.Checkpoints[1].coords.y)
                                TriggerServerEvent('hc_racing:server:UpdateRacerData', CurrentRaceData.RaceId, CurrentRaceData.CurrentCheckpoint, CurrentRaceData.Lap, false)
                                SetBlipScale(CurrentRaceData.Checkpoints[#CurrentRaceData.Checkpoints].blip, 0.6)
                                SetBlipScale(CurrentRaceData.Checkpoints[1].blip, 1.0)
                            end
                            DoPilePfx(CurrentRaceData.CurrentCheckpoint)
                            PlaySound(-1, "SELECT", "HUD_FRONTEND_DEFAULT_SOUNDSET", 0, 0, 1)
                        end
                    end
                end
            else
                -- Khóa phím F (xuống xe) khi xe đang đóng băng chờ xuất phát trong hàng chờ
                DisableControlAction(0, 75, true)
                DisableControlAction(27, 75, true)
                if not JoinSetupInProgress and isPlayerDowned(ped) then
                    local raceId = CurrentRaceData.RaceId
                    CurrentRaceData.RaceName = nil
                    QBCore.Functions.Notify('Bạn đang bị thương/gục và đã bị loại khỏi hàng chờ đua.', 'error')
                    TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = raceId })
                else
                    local data = CurrentRaceData.Checkpoints[CurrentRaceData.CurrentCheckpoint]
                    if data and data.coords then
                        DrawMarker(4, data.coords.x, data.coords.y, data.coords.z + 1.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.9, 1.5, 1.5, 255, 255, 255, 255, 0, 1, 0, 0, 0, 0, 0)
                    end
                end
            end
        else
            Wait(1000)
        end

        Wait(0)
    end
end)

CreateThread(function()
    while true do
        if RaceData.InCreator then
            local PlayerPed = PlayerPedId()
            local PlayerVeh = GetVehiclePedIsIn(PlayerPed)

            if PlayerVeh ~= 0 then
                local Offset = {
                    left = {
                        x = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).x,
                        y = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).y,
                        z = (GetOffsetFromEntityInWorldCoords(PlayerVeh, -CreatorData.TireDistance, 0.0, 0.0)).z,
                    },
                    right = {
                        x = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).x,
                        y = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).y,
                        z = (GetOffsetFromEntityInWorldCoords(PlayerVeh, CreatorData.TireDistance, 0.0, 0.0)).z,
                    }
                }

                DrawText3Ds(Offset.left.x, Offset.left.y, Offset.left.z, Lang:t("text.checkpoint_left"))
                DrawText3Ds(Offset.right.x, Offset.right.y, Offset.right.z, Lang:t("text.checkpoint_right"))
            end
        end
        Wait(0)
    end
end)

-----------------------
---- Client Events ----
-----------------------

AddEventHandler('onResourceStop', function(resource)
    if resource == GetCurrentResourceName() then
        cancelVehicleResetHold()
        disableGhostMode()
        DeleteAllCheckpoints()
        local ped = PlayerPedId()
        local veh = GetVehiclePedIsIn(ped, false)
        if veh ~= 0 and DoesEntityExist(veh) then
            FreezeEntityPosition(veh, false)
            SetEntityInvincible(veh, false)
        end
        FreezeEntityPosition(ped, false)
    end
end)

RegisterNetEvent('hc_racing:client:StartRaceEditor', function(RaceName, RacerName)
    if not RaceData.InCreator then
        CreatorData.RaceName = RaceName
        CreatorData.RacerName = RacerName
        RaceData.InCreator = true
        CreatorUI()
        CreatorLoop()
    else
        QBCore.Functions.Notify(Lang:t("error.already_making_race"), 'error')
    end
end)

RegisterNetEvent('hc_racing:client:JoinRejected', function()
    JoinRequestPending = false
    JoinSetupInProgress = false
    if not RaceData.InRace then
        RaceReturnData = nil
    end
end)

RegisterNetEvent('hc_racing:client:JoinRace', function(Data, Laps, RacerName, spawnInfo)
    if not RaceData.InRace then
        JoinRequestPending = false
        JoinSetupInProgress = true
        lastVehicleResetTime = 0
        cancelVehicleResetHold()
        lastPlayerRank = nil
        resultsHideToken = resultsHideToken + 1
        lib.hideTextUI()
        SendNUIMessage({ action = 'registration', active = false })
        if not RaceReturnData then CaptureRaceReturnPosition() end
        Data.RacerName = RacerName
        RaceData.InRace = true
        SetupRace(Data, Laps)
        enableGhostMode(nil)
        updateRaceHud(true)

        local ped = PlayerPedId()
        local vehicle = 0
        if spawnInfo and spawnInfo.vehicleNetId and spawnInfo.vehicleNetId ~= 0 then
            for _ = 1, 25 do
                if NetworkDoesEntityExistWithNetworkId(spawnInfo.vehicleNetId) then
                    vehicle = NetToVeh(spawnInfo.vehicleNetId)
                    if vehicle ~= 0 and DoesEntityExist(vehicle) then break end
                end
                Wait(40)
            end
        end
        if vehicle == 0 or not DoesEntityExist(vehicle) then
            vehicle = GetVehiclePedIsIn(ped, false)
        end

        local targetCoords = spawnInfo and spawnInfo.gridPos
        local targetHeading = targetCoords and targetCoords.heading or nil
        if not targetCoords then
            local startCheckpoint = CurrentRaceData.Checkpoints[1]
            if startCheckpoint and startCheckpoint.coords then
                targetCoords = startCheckpoint.coords
                local nextCheckpoint = CurrentRaceData.Checkpoints[2]
                if nextCheckpoint and nextCheckpoint.coords then
                    targetHeading = GetHeadingFromVector_2d(nextCheckpoint.coords.x - targetCoords.x, nextCheckpoint.coords.y - targetCoords.y)
                end
            end
        end

        if targetCoords then
            RequestCollisionAtCoord(targetCoords.x, targetCoords.y, targetCoords.z)
            local foundGround, groundZ = GetGroundZFor_3dCoord(targetCoords.x, targetCoords.y, targetCoords.z + 2.5, false)
            local placeZ = foundGround and (groundZ + 0.35) or (targetCoords.z + 0.4)
            local heading = targetHeading or GetEntityHeading(vehicle ~= 0 and vehicle or ped)

            if vehicle ~= 0 and DoesEntityExist(vehicle) then
                for _ = 1, 20 do
                    if NetworkHasControlOfEntity(vehicle) then break end
                    NetworkRequestControlOfEntity(vehicle)
                    Wait(0)
                end
                -- Tắt va chạm với toàn bộ xe đua đang đậu ở ô lưới TRƯỚC khi đặt xe xuống để không bật/nhảy lên nóc nhau
                local slotOccupied = disableCollisionsWithNearbyRaceVehicles(vehicle, Data.RaceId, targetCoords, 25.0)
                SetEntityCoordsNoOffset(vehicle, targetCoords.x, targetCoords.y, placeZ, false, false, false)
                SetEntityHeading(vehicle, heading)
                if not slotOccupied then
                    SetVehicleOnGroundProperly(vehicle)
                end
                SetVehicleFixed(vehicle)
                SetVehicleEngineHealth(vehicle, 1000.0)
                SetVehicleBodyHealth(vehicle, 1000.0)
                SetVehicleFuelLevel(vehicle, 100.0)
                Entity(vehicle).state:set('fuel', 100.0, true)
                SetPedIntoVehicle(ped, vehicle, -1)
                disableCollisionsWithNearbyRaceVehicles(vehicle, Data.RaceId, targetCoords, 25.0)
                FreezeEntityPosition(vehicle, true)
                SetEntityInvincible(vehicle, true)
            else
                SetEntityCoordsNoOffset(ped, targetCoords.x, targetCoords.y, placeZ, false, false, false)
                SetEntityHeading(ped, heading)
            end
        end

        JoinSetupInProgress = false
    else
        JoinSetupInProgress = false
        QBCore.Functions.Notify(Lang:t("error.already_in_race"), 'error')
    end
end)

local function ReturnPlayerToOriginalPosition(notifyText)
    local ped = PlayerPedId()
    local currentVehicle = GetVehiclePedIsIn(ped, false)
    if currentVehicle ~= 0 and DoesEntityExist(currentVehicle) then
        SetEntityInvincible(currentVehicle, false)
    end
    FreezeEntityPosition(currentVehicle ~= 0 and currentVehicle or ped, false)

    if RaceReturnData and RaceReturnData.coords then
        local coords = RaceReturnData.coords
        local heading = RaceReturnData.heading or 0.0
        local returnNetId = RaceReturnData.vehicleNetId
        RaceReturnData = nil

        if currentVehicle ~= 0 and DoesEntityExist(currentVehicle) then
            ClearPedTasksImmediately(ped)
        end

        RequestCollisionAtCoord(coords.x, coords.y, coords.z)
        SetEntityCoordsNoOffset(ped, coords.x, coords.y, coords.z, false, false, false)
        SetEntityHeading(ped, heading)
        for _ = 1, 25 do
            if HasCollisionLoadedAroundEntity(ped) then break end
            Wait(20)
        end

        local returnVehicle = 0
        if returnNetId and returnNetId ~= 0 then
            for _ = 1, 10 do
                if NetworkDoesNetworkIdExist(returnNetId) then
                    returnVehicle = NetworkGetEntityFromNetworkId(returnNetId)
                    if returnVehicle ~= 0 and DoesEntityExist(returnVehicle) then break end
                end
                Wait(100)
            end
        end

        -- Chỉ đưa người chơi lại vào xe cũ nếu ghế lái đang trống (tránh kéo/cướp xe khi người khác đang lái)
        if returnVehicle ~= 0 and returnVehicle ~= currentVehicle and DoesEntityExist(returnVehicle) and IsVehicleSeatFree(returnVehicle, -1) then
            for _ = 1, 15 do
                if NetworkHasControlOfEntity(returnVehicle) then break end
                NetworkRequestControlOfEntity(returnVehicle)
                Wait(0)
            end
            SetEntityCoords(returnVehicle, coords.x, coords.y, coords.z, false, false, false, false)
            SetEntityHeading(returnVehicle, heading)
            SetPedIntoVehicle(ped, returnVehicle, -1)
        end

        if notifyText then
            QBCore.Functions.Notify(notifyText, 'primary')
        end
    else
        RaceReturnData = nil
    end
end

RegisterNetEvent('hc_racing:client:ReturnFromRace', function()
    ReturnPlayerToOriginalPosition(nil)
end)

RegisterNetEvent('hc_racing:client:FinishGrace', function(data)
    if type(data) ~= 'table' or not data.active then
        SendNUIMessage({ action = 'finishGrace', active = false })
        return
    end
    local rem = math.max(0, math.floor(tonumber(data.remaining) or 0))
    SendNUIMessage({
        action = 'finishGrace',
        active = true,
        remaining = rem,
        total = math.max(1, math.floor(tonumber(data.total) or 30)),
        winner = data.winner or 'TOP 1',
    })
    if rem >= 1 and rem <= 5 then
        SendNUIMessage({ action = 'sound', sound = 'countdown' })
    end
end)

RegisterNetEvent('hc_racing:client:GraceExpired', function(RaceId)
    if CurrentRaceData.RaceId == RaceId then
        DeleteCurrentRaceCheckpoints()
    else
        wrongWaySince = 0
        setWrongWayState(false)
        SendNUIMessage({ action = 'finishGrace', active = false })
    end
    ReturnPlayerToOriginalPosition(nil)
    CurrentRaceData = { RaceId = nil, RaceName = nil, RacerName = nil, Checkpoints = {}, Started = false, CurrentCheckpoint = nil, TotalLaps = 0, Lap = 0 }
    RaceData.InRace = false
    lastPlayerRank = nil
    updateRaceHud(true)
end)

RegisterNetEvent('hc_racing:client:EndRace', function(RaceId)
    if CurrentRaceData.RaceId ~= RaceId and not RaceReturnData then return end
    if CurrentRaceData.RaceId == RaceId then
        DeleteCurrentRaceCheckpoints()
    end
    ReturnPlayerToOriginalPosition('Cuộc đua đã kết thúc, bạn đã được đưa về vị trí cũ.')
    CurrentRaceData = { RaceId = nil, RaceName = nil, RacerName = nil, Checkpoints = {}, Started = false, CurrentCheckpoint = nil, TotalLaps = 0, Lap = 0 }
    RaceData.InRace = false
    lastPlayerRank = nil
    resultsHideToken = resultsHideToken + 1
    updateRaceHud(true)
    SendNUIMessage({ action = 'raceClear' })
end)

RegisterNetEvent('hc_racing:client:JoinAnnouncedRace', function(raceData, racerName)
    local raceId = type(raceData) == 'table' and raceData.RaceId or nil
    if not raceId then
        JoinRequestPending = false
        return
    end
    if CurrentRaceData.RaceId or RaceData.InRace then
        JoinRequestPending = false
        QBCore.Functions.Notify('Bạn đang ở trong một cuộc đua rồi.', 'error')
        return
    end
    -- Chỉ lưu tọa độ quay về khi chắc chắn có giải đang mở và người chơi chuẩn bị vào hàng chờ
    CaptureRaceReturnPosition()
    TriggerServerEvent('hc_racing:server:JoinRace', { RaceId = raceId, RacerName = racerName })
end)

RegisterCommand('+hc_join_race', function()
    if JoinRequestPending then return end
    if RaceData.InCreator then
        QBCore.Functions.Notify('Hãy thoát trình tạo đường đua trước khi tham gia.', 'error')
        return
    end
    JoinRequestPending = true
    SetTimeout(3000, function() JoinRequestPending = false end)
    TriggerServerEvent('hc_racing:server:JoinAnnouncedRace')
end, false)
RegisterCommand('-hc_join_race', function() end, false)
RegisterKeyMapping('+hc_join_race', 'Tham gia cuộc đua đang mở', 'keyboard', 'O')

local function canResetRaceVehicle(notifyIfBlocked)
    if Config.ResetVehicleEnabled == false then
        if notifyIfBlocked then
            QBCore.Functions.Notify('Tính năng cứu hộ xe hiện đang tắt.', 'error')
        end
        return false
    end
    if not RaceData.InRace or not CurrentRaceData.Started or not CurrentRaceData.RaceId or JoinSetupInProgress then
        if notifyIfBlocked then
            QBCore.Functions.Notify('Chỉ có thể cứu hộ xe khi cuộc đua đã bắt đầu.', 'error')
        end
        return false
    end

    local ped = PlayerPedId()
    if isPlayerDowned(ped) then
        if notifyIfBlocked then
            QBCore.Functions.Notify('Bạn đang bị thương/gục, không thể cứu hộ xe.', 'error')
        end
        return false
    end

    local veh = GetVehiclePedIsIn(ped, false)
    if not IsInRequiredRaceVehicle() or veh == 0 or not DoesEntityExist(veh) then
        if notifyIfBlocked then
            QBCore.Functions.Notify('Bạn phải ngồi ở ghế lái xe đua để cứu hộ.', 'error')
        end
        return false
    end

    if not IsVehicleDriveable(veh, false) or GetVehicleEngineHealth(veh) <= -300.0 then
        if notifyIfBlocked then
            QBCore.Functions.Notify('Xe đã hỏng nặng, không thể cứu hộ.', 'error')
        end
        return false
    end

    local cooldownMs = math.max(1000, math.floor((tonumber(Config.ResetVehicleCooldownSeconds) or 8) * 1000))
    local now = GetGameTimer()
    if lastVehicleResetTime > 0 and (now - lastVehicleResetTime) < cooldownMs then
        local rem = math.ceil((cooldownMs - (now - lastVehicleResetTime)) / 1000)
        if notifyIfBlocked then
            QBCore.Functions.Notify(('Vui lòng chờ %ss nữa để cứu hộ xe.'):format(rem), 'error')
        end
        return false
    end

    local checkpoints = CurrentRaceData.Checkpoints or {}
    if #checkpoints == 0 then
        return false
    end
    return true, veh
end

local function resetRaceVehicleToCheckpoint(notifyIfBlocked)
    local ok, veh = canResetRaceVehicle(notifyIfBlocked)
    if not ok or not veh then return false end

    local checkpoints = CurrentRaceData.Checkpoints or {}
    local cpCount = #checkpoints
    local lastCpIdx = math.max(1, math.min(tonumber(CurrentRaceData.CurrentCheckpoint) or 1, cpCount))
    local lastCp = checkpoints[lastCpIdx]
    if not lastCp or not lastCp.coords then return false end

    local nextCpIdx = lastCpIdx + 1
    if nextCpIdx > cpCount then
        nextCpIdx = 1
    end
    local nextCp = checkpoints[nextCpIdx]

    local target = lastCp.coords
    local heading = GetEntityHeading(veh)
    if nextCp and nextCp.coords then
        heading = GetHeadingFromVector_2d(nextCp.coords.x - target.x, nextCp.coords.y - target.y)
    end

    lastVehicleResetTime = GetGameTimer()
    RequestCollisionAtCoord(target.x, target.y, target.z)
    local foundGround, groundZ = GetGroundZFor_3dCoord(target.x, target.y, target.z + 2.5, false)
    local placeZ = foundGround and (groundZ + 0.35) or (target.z + 0.4)

    for _ = 1, 15 do
        if NetworkHasControlOfEntity(veh) then break end
        NetworkRequestControlOfEntity(veh)
        Wait(0)
    end

    -- Tắt va chạm với xe đua gần chốt trước khi đặt xe để không va chạm/nổ xe với người phía sau
    local slotOccupied = disableCollisionsWithNearbyRaceVehicles(veh, CurrentRaceData.RaceId, target, 25.0)
    SetEntityVelocity(veh, 0.0, 0.0, 0.0)
    SetVehicleForwardSpeed(veh, 0.0)
    SetEntityCoordsNoOffset(veh, target.x, target.y, placeZ, false, false, false)
    SetEntityRotation(veh, 0.0, 0.0, heading, 2, true)
    SetEntityHeading(veh, heading)
    if not slotOccupied then
        SetVehicleOnGroundProperly(veh)
    end
    disableCollisionsWithNearbyRaceVehicles(veh, CurrentRaceData.RaceId, target, 25.0)

    local ghostSecs = tonumber(Config.ResetVehicleGhostSeconds) or 3
    if ghostSecs > 0 then
        extendGhostMode(ghostSecs)
    end

    wrongWaySince = 0
    setWrongWayState(false)
    QBCore.Functions.Notify(('Đã cứu hộ xe về chốt #%s.'):format(lastCpIdx), 'primary')
    return true
end

RegisterCommand('+hc_reset_race_vehicle', function()
    if Config.ResetVehicleEnabled == false then return end
    if not RaceData.InRace or not CurrentRaceData.Started then return end
    if resetKeyHeld then return end

    local ok = canResetRaceVehicle(true)
    if not ok then return end

    resetKeyHeld = true
    resetHoldToken = resetHoldToken + 1
    local myToken = resetHoldToken
    local holdMs = math.max(300, math.floor((tonumber(Config.ResetVehicleHoldSeconds) or 1.5) * 1000))
    local startAt = GetGameTimer()

    CreateThread(function()
        while resetKeyHeld and resetHoldToken == myToken do
            if not RaceData.InRace or not CurrentRaceData.Started or isPlayerDowned(PlayerPedId()) or not IsInRequiredRaceVehicle() then
                cancelVehicleResetHold()
                return
            end
            local elapsed = GetGameTimer() - startAt
            local remainSec = math.max(0, (holdMs - elapsed) / 1000.0)
            if elapsed >= holdMs then
                cancelVehicleResetHold()
                resetRaceVehicleToCheckpoint(true)
                return
            end
            resetTextUiVisible = true
            lib.showTextUI(('[R] Đang cứu hộ xe về chốt gần nhất... %.1fs'):format(remainSec), {
                position = 'bottom-center',
                icon = 'rotate-left',
            })
            Wait(100)
        end
    end)
end, false)

RegisterCommand('-hc_reset_race_vehicle', function()
    cancelVehicleResetHold()
end, false)
RegisterKeyMapping('+hc_reset_race_vehicle', 'Giữ để cứu hộ xe đua về checkpoint gần nhất', 'keyboard', 'R')

RegisterCommand('resetxe', function()
    resetRaceVehicleToCheckpoint(true)
end, false)

RegisterNetEvent('hc_racing:client:SyncRaceUI', function(payload)
    if type(payload) ~= 'table' then return end
    local myCid = getMyCitizenId()
    payload.myCitizenId = myCid

    if payload.mode == 'racing' and type(payload.racers) == 'table' and myCid ~= '' then
        for _, r in ipairs(payload.racers) do
            if r.citizenId == myCid then
                if lastPlayerRank and r.rank and r.rank < lastPlayerRank and not payload.sound then
                    payload.sound = 'overtake'
                end
                lastPlayerRank = r.rank
                break
            end
        end
    elseif payload.mode == 'queue' then
        lastPlayerRank = nil
    end

    SendNUIMessage({
        action = 'raceSync',
        data = payload
    })

    if payload.mode == 'results' then
        resultsHideToken = resultsHideToken + 1
        local token = resultsHideToken
        SetTimeout(10000, function()
            if resultsHideToken == token and not RaceData.InRace then
                SendNUIMessage({ action = 'raceClear' })
            end
        end)
    end
end)

RegisterNetEvent('hc_racing:client:RegistrationCountdown', function(seconds, raceName, info)
    if CurrentRaceData.RaceId then
        SendNUIMessage({ action = 'registration', active = false })
        return
    end
    lib.hideTextUI()
    SendNUIMessage({
        action = 'registration',
        active = true,
        remaining = seconds,
        raceName = raceName,
        info = info or {}
    })
end)

RegisterNetEvent('hc_racing:client:RegistrationClosed', function()
    lib.hideTextUI()
    SendNUIMessage({ action = 'registration', active = false })
end)

RegisterNetEvent('hc_racing:client:LeaveRace', function(data, skipReturn)
    DeleteCurrentRaceCheckpoints()
    lastPlayerRank = nil
    resultsHideToken = resultsHideToken + 1
    SendNUIMessage({ action = 'raceClear' })
    if skipReturn then
        FreezeEntityPosition(GetVehiclePedIsIn(PlayerPedId(), false), false)
    else
        ReturnPlayerToOriginalPosition(nil)
    end
end)

RegisterNetEvent('hc_racing:client:RaceTimeExpired', function()
    if CurrentRaceData.RaceId then
        QBCore.Functions.Notify(Lang:t('error.race_time_expired'), 'error')
    end
end)

RegisterNetEvent('hc_racing:client:RaceCountdown', function(Seconds)
    countdownToken = countdownToken + 1
    local myToken = countdownToken
    local initialCountdown = math.max(1, math.floor(tonumber(Seconds) or 10))
    local countdown = initialCountdown

    -- Chờ tối đa 2s nếu tay đua vừa vào ở giây cuối và client vẫn đang stream xe / đặt vào ghế lái
    local waited = 0
    while (JoinSetupInProgress or not CurrentRaceData.RaceId) and waited < 2000 do
        if countdownToken ~= myToken then return end
        Wait(50)
        waited = waited + 50
    end

    if countdownToken ~= myToken or CurrentRaceData.RaceId == nil then
        return
    end

    if isPlayerDowned(PlayerPedId()) then
        QBCore.Functions.Notify('Bạn đang bị thương/gục và đã bị loại khỏi cuộc đua.', 'error')
        TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = CurrentRaceData.RaceId })
        return
    end

    if not IsInRequiredRaceVehicle() then
        if CurrentRaceData.VehicleModel and CurrentRaceData.VehicleModel ~= 'all' then
            QBCore.Functions.Notify(Lang:t('error.vehicle_required') .. CurrentRaceData.VehicleModel, 'error')
        else
            QBCore.Functions.Notify(Lang:t('error.must_be_in_vehicle'), 'error')
        end
        TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = CurrentRaceData.RaceId })
        return
    end

    while countdown > 0 do
        if countdownToken ~= myToken or CurrentRaceData.RaceName == nil then
            SendNUIMessage({ action = 'countdown', active = false })
            return
        end
        if isPlayerDowned(PlayerPedId()) then
            SendNUIMessage({ action = 'countdown', active = false })
            QBCore.Functions.Notify('Bạn đang bị thương/gục và đã bị loại khỏi cuộc đua.', 'error')
            TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = CurrentRaceData.RaceId })
            return
        end

        SendNUIMessage({
            action = 'countdown',
            active = true,
            value  = countdown,
            max    = initialCountdown
        })
        if countdown == initialCountdown or countdown <= 5 then
            PlaySound(-1, "slow", "SHORT_PLAYER_SWITCH_SOUND_SET", 0, 0, 1)
            SendNUIMessage({ action = 'sound', sound = 'countdown' })
        end
        countdown = countdown - 1
        local freezeVeh = GetVehiclePedIsIn(PlayerPedId(), false)
        if freezeVeh ~= 0 and DoesEntityExist(freezeVeh) then
            FreezeEntityPosition(freezeVeh, true)
        end
        Wait(1000)
    end

    if countdownToken == myToken and CurrentRaceData.RaceName ~= nil then
        local nextCheckpoint = SetNextRaceWaypoint(CurrentRaceData.CurrentCheckpoint + 1)
        SendNUIMessage({ action = 'countdown', active = true, value = 'GO', max = initialCountdown })
        SendNUIMessage({ action = 'sound', sound = 'go' })
        SetTimeout(1300, function()
            if countdownToken == myToken then
                SendNUIMessage({ action = 'countdown', active = false })
            end
        end)
        if nextCheckpoint then
            SetBlipScale(CurrentRaceData.Checkpoints[nextCheckpoint].blip, 1.0)
        end
        local goVeh = GetVehiclePedIsIn(PlayerPedId(), false)
        if goVeh ~= 0 and DoesEntityExist(goVeh) then
            FreezeEntityPosition(goVeh, false)
            SetEntityInvincible(goVeh, false)
        end
        local ghostSecs = tonumber(Config.GhostDurationSeconds) or 15
        if ghostSecs > 0 then
            enableGhostMode(ghostSecs)
        else
            disableGhostMode()
        end
        DoPilePfx(1)
        local pdata = QBCore.Functions.GetPlayerData()
        local md = pdata and pdata.metadata or {}
        PlayerMetaDowned = (md.isdead == true) or (md.inlaststand == true)
        CurrentRaceData.Started = true
    else
        SendNUIMessage({ action = 'countdown', active = false })
        local unfreezeVeh = GetVehiclePedIsIn(PlayerPedId(), false)
        if unfreezeVeh ~= 0 and DoesEntityExist(unfreezeVeh) then
            FreezeEntityPosition(unfreezeVeh, false)
        end
    end
end)

RegisterNetEvent('hc_racing:client:PlayerFinish', function(RaceId, Place, RacerName)
    -- Đã hiển thị thứ hạng trực tiếp trên BXH & Podium, không spam notify
end)

local RacerMenuName = ''

local function ShowMainRaceMenu(name)
    RacerMenuName = name or GetPlayerName(PlayerId())

    QBCore.Functions.TriggerCallback('hc_racing:server:IsAdmin', function(isAdmin)
        if not isAdmin then
            QBCore.Functions.Notify(Lang:t('error.no_permission'), 'error')
            return
        end

        local options = {}

        options[#options + 1] = {
            title = Lang:t('menu.available_races'),
            icon = 'flag-checkered',
            onSelect = function()
                TriggerEvent('hc_racing:Client:AvailableRacesMenu')
            end
        }

        options[#options + 1] = {
            title = Lang:t('menu.setup_race'),
            icon = 'sliders',
            onSelect = function()
                TriggerEvent('hc_racing:Client:SetupRaceMenu')
            end
        }

        options[#options + 1] = {
            title = 'Tạo đường đua mới',
            icon = 'map-marked-alt',
            onSelect = function()
                TriggerEvent('hc_racing:Client:CreateRaceMenu')
            end
        }

        lib.registerContext({
            id = 'hc_racing_main',
            title = 'Quản lý Đua xe • ' .. RacerMenuName,
            options = options
        })
        lib.showContext('hc_racing_main')
    end)
end

RegisterNetEvent('hc_racing:Client:OpenMainMenu', function(data)
    ShowMainRaceMenu(data and data.name)
end)

RegisterCommand('duaxe', function()
    local playerData = QBCore.Functions.GetPlayerData()
    local charinfo = playerData and playerData.charinfo or {}
    local name = ((charinfo.firstname or '') .. ' ' .. (charinfo.lastname or '')):gsub('^%s*(.-)%s*$', '%1')
    if name == '' then name = GetPlayerName(PlayerId()) end
    ShowMainRaceMenu(name)
end, false)

RegisterCommand('roidua', function()
    if not CurrentRaceData.RaceId then
        QBCore.Functions.Notify(Lang:t('error.not_in_race'), 'error')
        return
    end
    TriggerServerEvent('hc_racing:server:LeaveRace', { RaceId = CurrentRaceData.RaceId })
end, false)

RegisterNetEvent('hc_racing:Client:CurrentRaceMenu', function()
    if not CurrentRaceData.RaceId then return end
    ShowMainRaceMenu(RacerMenuName)
end)

RegisterNetEvent('hc_racing:Client:AvailableRacesMenu', function()
    QBCore.Functions.TriggerCallback('hc_racing:server:GetRaces', function(races)
        local options = {}
        for _, raceData in ipairs(races or {}) do
            local entry = raceData
            local route = entry.RaceData
            local checkpointCount = tonumber(route.ActiveCheckpointCount) or #(route.Checkpoints or {})
            local racerCount = 0
            for _ in pairs(route.Racers or {}) do racerCount = racerCount + 1 end
            local lapLabel = (tonumber(entry.Laps) or 0) > 0 and (entry.Laps .. ' vòng') or 'Nước rút'
            local statusLabel = route.Started and 'Đang đua' or 'Đang chờ'

            options[#options + 1] = {
                title = route.RaceName,
                description = string.format('%s • %s • %s chốt • %s tay đua', statusLabel, lapLabel, checkpointCount, racerCount),
                icon = 'flag-checkered',
                metadata = {
                    { label = 'Xe đua', value = (entry.VehicleModel and entry.VehicleModel ~= 'all') and entry.VehicleModel or 'Tất cả' },
                    { label = 'Cự ly', value = (route.Distance or 0) .. 'm' },
                    { label = 'Thời hạn', value = (entry.TimeLimit or 0) > 0 and (entry.TimeLimit .. ' phút') or 'Không giới hạn' }
                },
                onSelect = function()
                    local manageOptions = {}
                    if not route.Started then
                        manageOptions[#manageOptions + 1] = {
                            title = 'Mở đăng ký (nhấn O)',
                            icon = 'bullhorn',
                            iconColor = '#38bdf8',
                            onSelect = function()
                                TriggerServerEvent('hc_racing:server:OpenRegistration', route.RaceId)
                            end
                        }
                        if CurrentRaceData.RaceId ~= route.RaceId then
                            manageOptions[#manageOptions + 1] = {
                                title = 'Tham gia đua',
                                icon = 'car',
                                onSelect = function()
                                    if not RaceData.InRace then
                                        CaptureRaceReturnPosition()
                                    end
                                    TriggerServerEvent('hc_racing:server:JoinRace', { RaceId = route.RaceId, RacerName = RacerMenuName })
                                end
                            }
                        end
                    end
                    manageOptions[#manageOptions + 1] = {
                        title = 'Kết thúc cuộc đua',
                        icon = 'stop',
                        iconColor = '#ef4444',
                        onSelect = function()
                            TriggerServerEvent('hc_racing:server:EndRaceById', route.RaceId)
                        end
                    }

                    lib.registerContext({
                        id = 'hc_racing_manage_' .. tostring(route.RaceId),
                        title = route.RaceName .. ' (' .. racerCount .. ' xe)',
                        menu = 'hc_racing_available',
                        options = manageOptions
                    })
                    lib.showContext('hc_racing_manage_' .. tostring(route.RaceId))
                end
            }
        end

        if #options == 0 then
            options[1] = { title = Lang:t('primary.no_pending_races'), disabled = true }
        end
        lib.registerContext({
            id = 'hc_racing_available',
            title = Lang:t('menu.available_races'),
            menu = 'hc_racing_main',
            options = options
        })
        lib.showContext('hc_racing_available')
    end)
end)

RegisterNetEvent('hc_racing:Client:SetupRaceMenu', function()
    QBCore.Functions.TriggerCallback('hc_racing:server:GetListedRaces', function(races)
        local options = {}
        for id, track in pairs(races or {}) do
            if not track.Waiting and not track.Started then
                local checkpointCount = #(track.Checkpoints or {})
                local label = string.format('%s — %s chốt — %sm', track.RaceName, checkpointCount, track.Distance)
                options[#options + 1] = { value = id, label = label }
            end
        end

        if #options == 0 then
            QBCore.Functions.Notify(Lang:t('primary.no_available_tracks'))
            ShowMainRaceMenu(RacerMenuName)
            return
        end

        local input = lib.inputDialog(Lang:t('menu.racing_setup'), {
            {
                type = 'select',
                label = Lang:t('menu.select_track'),
                description = 'Số checkpoint thuộc đường đua đã lưu.',
                options = options,
                required = true
            },
            {
                type = 'number',
                label = Lang:t('menu.number_laps'),
                default = 0,
                min = 0,
                max = 50,
                required = true
            },
            {
                type = 'number',
                label = 'Số checkpoint (0 = dùng toàn bộ)',
                description = 'Có thể rút ngắn đường đua bằng các checkpoint đầu tiên của lộ trình.',
                default = 0,
                min = 0,
                max = 200,
                required = true
            },
            {
                type = 'number',
                label = Lang:t('menu.countdown_seconds'),
                default = 10,
                min = 3,
                max = 60,
                required = true
            },
            {
                type = 'number',
                label = Lang:t('menu.time_limit_minutes'),
                default = 0,
                min = 0,
                max = 180,
                required = true
            },
            {
                type = 'input',
                label = 'Model xe đua',
                description = 'Nhập model xe sẽ được tạo và cấp chìa khóa khi người chơi nhấn O.',
                placeholder = 'Ví dụ: sultan',
                max = 50,
                required = true
            }
        })

        if not input then
            ShowMainRaceMenu(RacerMenuName)
            return
        end

        local vehicleModel = tostring(input[6] or ''):lower():gsub('^%s*(.-)%s*$', '%1')
        if vehicleModel == '' then
            QBCore.Functions.Notify(Lang:t('error.invalid_vehicle_model'), 'error')
            return
        end
        local modelHash = GetHashKey(vehicleModel)
        if not IsModelInCdimage(modelHash) or not IsModelAVehicle(modelHash) then
            QBCore.Functions.Notify(Lang:t('error.invalid_vehicle_model'), 'error')
            return
        end

        TriggerServerEvent('hc_racing:server:SetupRace', input[1], math.floor(input[2]), RacerMenuName, math.floor(input[4]), math.floor(input[5]), math.floor(input[3]), vehicleModel)
    end)
end)

RegisterNetEvent('hc_racing:Client:CreateRaceMenu', function()
    local input = lib.inputDialog(Lang:t('menu.name_track_question'), {
        {
            type = 'input',
            label = Lang:t('menu.name_track'),
            required = true,
            max = Config.MaxTrackNameLength
        }
    })

    if not input then
        ShowMainRaceMenu(RacerMenuName)
        return
    end

    local trackName = tostring(input[1] or ''):gsub('^%s*(.-)%s*$', '%1')
    QBCore.Functions.TriggerCallback('hc_racing:server:IsAuthorizedToCreateRaces', function(isAuthorized, nameAvailable)
        if not isAuthorized then
            QBCore.Functions.Notify(Lang:t('error.no_permission'), 'error')
            return
        end
        if not nameAvailable then
            QBCore.Functions.Notify(Lang:t('error.race_name_exists'), 'error')
            TriggerEvent('hc_racing:Client:CreateRaceMenu')
            return
        end
        TriggerServerEvent('hc_racing:server:CreateLapRace', trackName, RacerMenuName)
    end, trackName)
end)

