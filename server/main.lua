-----------------------
----   Variables   ----
-----------------------
local DISCORD_BOT_TOKEN = ''
local QBCore = exports['qb-core']:GetCoreObject()
local Races = {}
local AvailableRaces = {}
local LastRaces = {}
local NotFinished = {}
local RaceVehicles = {}
local JoiningPlayers = {}
local PlayerRaceMap = {}
local SyncPending = {}
local RaceSessionTokens = {}
local SpawnQueue = {}
local SpawnWorkerRunning = false
local AvatarQueue = {}
local AvatarWorkerRunning = false
local AnnouncedRaceId
local RegistrationToken = 0
local RaceResults = {}

local function isAdmin(src)
    return src == 0 or QBCore.Functions.HasPermission(src, 'admin')
end

if not DISCORD_BOT_TOKEN or DISCORD_BOT_TOKEN == '' then
    DISCORD_BOT_TOKEN = GetConvar('hc_racing_discord_token', '')
end
DISCORD_BOT_TOKEN = tostring(DISCORD_BOT_TOKEN or ''):gsub('^%s*(.-)%s*$', '%1')
local avatarCache = {}

local function getDiscordId(src)
    local ident = GetPlayerIdentifierByType(src, 'discord')
    if ident and ident ~= '' then
        return ident:gsub('discord:', '')
    end
    for _, id in ipairs(GetPlayerIdentifiers(src) or {}) do
        local matched = id:match('^discord:(%d+)$')
        if matched then return matched end
    end
    return nil
end

local function getDiscordAvatar(src)
    if DISCORD_BOT_TOKEN == '' then return nil end
    local id = getDiscordId(src)
    if not id then
        print(('[hc_racing] Người chơi ID %s chưa liên kết/mở Discord khi vào FiveM.'):format(src))
        return nil
    end
    if avatarCache[id] ~= nil then return avatarCache[id] or nil end

    local p = promise.new()
    PerformHttpRequest(('https://discord.com/api/v10/users/%s'):format(id), function(status, body)
        local url = nil
        local cacheable = false
        if status == 200 and body then
            cacheable = true
            local d = json.decode(body)
            if d and d.avatar then
                local ext = d.avatar:sub(1, 2) == 'a_' and 'gif' or 'png' -- a_ = avatar động
                url = ('https://cdn.discordapp.com/avatars/%s/%s.%s?size=256'):format(id, d.avatar, ext)
            elseif d then
                -- chưa đặt avatar -> ảnh mặc định của Discord
                local n = math.tointeger(tonumber(id)) or 0
                url = ('https://cdn.discordapp.com/embed/avatars/%d.png'):format((n >> 22) % 6)
            else
                url = false
            end
        elseif status == 404 then
            cacheable = true
            url = false
        elseif status == 401 then
            print('[hc_racing] Bot Token Discord không hợp lệ hoặc đã bị thu hồi (HTTP 401). Hãy Reset Token trên Discord Developer Portal!')
        else
            print(('[hc_racing] Không lấy được avatar Discord %s (HTTP %s)'):format(id, status))
        end
        p:resolve({ url = url, cacheable = cacheable })
    end, 'GET', '', {
        ['Authorization'] = 'Bot ' .. DISCORD_BOT_TOKEN,
        ['User-Agent'] = 'DiscordBot (hc_racing, 1.0)',
    })

    local res = Citizen.Await(p)
    if res and res.cacheable then
        avatarCache[id] = res.url
    end
    return (res and res.url) or nil
end

local function enqueueAvatarFetch(src, raceId, citizenId, onResolved)
    if DISCORD_BOT_TOKEN == '' then return end
    local id = getDiscordId(src)
    if not id then
        print(('[hc_racing] Người chơi ID %s không có discord identifier.'):format(src))
        return
    end
    if avatarCache[id] ~= nil then
        if avatarCache[id] then onResolved(avatarCache[id]) end
        return
    end

    AvatarQueue[#AvatarQueue + 1] = {
        src = src,
        raceId = raceId,
        citizenId = citizenId,
        onResolved = onResolved,
    }
    if AvatarWorkerRunning then return end
    AvatarWorkerRunning = true

    CreateThread(function()
        while #AvatarQueue > 0 do
            local job = table.remove(AvatarQueue, 1)
            if job and GetPlayerName(job.src) and Races[job.raceId] and Races[job.raceId].Racers[job.citizenId] then
                local url = getDiscordAvatar(job.src)
                if url and Races[job.raceId] and Races[job.raceId].Racers[job.citizenId] then
                    job.onResolved(url)
                end
                Wait(120) -- Điều tiết chống rate-limit Discord HTTP 429 khi 100+ người vào cùng lúc
            end
        end
        AvatarWorkerRunning = false
    end)
end

local function countRacers(race)
    local total = 0
    for _ in pairs(race and race.Racers or {}) do
        total = total + 1
    end
    return total
end

local function allocateGridSlot(race)
    local used = {}
    for _, r in pairs(race.Racers or {}) do
        if r.GridSlot then
            used[r.GridSlot] = true
        end
    end
    local slot = 1
    while used[slot] do
        slot = slot + 1
    end
    return slot
end

local function computeGridPosition(race, slotIndex)
    local startCp = race.Checkpoints and race.Checkpoints[1]
    local startCoords = startCp and startCp.coords
    if not startCoords then return nil end

    local fx, fy = 0.0, 1.0
    local nextCp = race.Checkpoints[2]
    if nextCp and nextCp.coords then
        local dx = nextCp.coords.x - startCoords.x
        local dy = nextCp.coords.y - startCoords.y
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 0.001 then
            fx = dx / len
            fy = dy / len
        end
    end

    -- Vector bên phải hướng chạy trong hệ tọa độ GTA V (+X Đông, +Y Bắc)
    local rx, ry = fy, -fx
    local heading = math.deg(math.atan(-fx, fy))
    if heading < 0 then heading = heading + 360.0 end

    local slot = math.max(1, tonumber(slotIndex) or 1)
    local maxGridSlots = math.max(2, tonumber(Config.GridMaxSlots) or 12)
    -- Xoay vòng gọn trong GridMaxSlots ô trên mặt đường (xếp chồng an toàn nhờ Ghost Mode)
    local physicalSlot = ((slot - 1) % maxGridSlots) + 1
    local row = math.floor((physicalSlot - 1) / 2)
    local side = ((physicalSlot - 1) % 2 == 0) and -1.0 or 1.0
    local latOffset = side * (tonumber(Config.GridLateralOffset) or 2.2)
    local rowSpacing = tonumber(Config.GridRowSpacing) or 6.5
    local stagger = (side > 0) and (tonumber(Config.GridStaggerOffset) or 2.2) or 0.0
    local backDist = row * rowSpacing + stagger

    return {
        x = startCoords.x - fx * backDist + rx * latOffset,
        y = startCoords.y - fy * backDist + ry * latOffset,
        z = startCoords.z + 0.5,
        heading = heading,
    }
end

local function isPlayerEligibleToRace(player)
    local md = player and player.PlayerData and player.PlayerData.metadata or {}
    if md.isdead or md.inlaststand then
        return false, 'Bạn đang bị thương/gục, không thể tham gia đua.'
    end
    if md.ishandcuffed then
        return false, 'Bạn đang bị còng tay, không thể tham gia đua.'
    end
    return true
end

local function buildSortedRacers(race)
    local list = {}
    local checkpoints = race.Checkpoints or {}
    local activeCpCount = math.max(1, tonumber(race.ActiveCheckpointCount) or #checkpoints)
    local isStarted = race.Started == true

    for cid, r in pairs(race.Racers or {}) do
        local distToNext = 999999999.0
        if isStarted and not r.Finished then
            local effCp = math.max(1, r.Checkpoint or 0)
            local nextCpIdx = effCp + 1
            if nextCpIdx > activeCpCount then
                nextCpIdx = 1
            end
            local nextCp = checkpoints[nextCpIdx]
            if nextCp and nextCp.coords then
                local rp = QBCore.Functions.GetPlayerByCitizenId(cid)
                local rSrc = rp and rp.PlayerData and rp.PlayerData.source
                if rSrc then
                    local ped = GetPlayerPed(rSrc)
                    if ped and ped ~= 0 then
                        local pcoords = GetEntityCoords(ped)
                        local dx = pcoords.x - nextCp.coords.x
                        local dy = pcoords.y - nextCp.coords.y
                        local dz = pcoords.z - nextCp.coords.z
                        distToNext = dx * dx + dy * dy + dz * dz
                    end
                end
            end
        end

        list[#list + 1] = {
            citizenId = cid,
            name = r.RacerName or 'Tay đua',
            avatar = r.Avatar or nil,
            checkpoint = r.Checkpoint or 0,
            lap = r.Lap or 1,
            finished = r.Finished == true,
            finishPlace = r.FinishPlace,
            finishTime = r.FinishTime,
            bestLap = r.BestLap,
            isOrganizer = r.IsOrganizer == true or race.OrganizerCID == cid,
            gridSlot = r.GridSlot or 999,
            joinedAt = r.JoinedAt or 0,
            distToNext = distToNext,
        }
    end

    table.sort(list, function(a, b)
        if a.finished ~= b.finished then
            return a.finished
        end
        if a.finished and b.finished then
            return (a.finishPlace or 999) < (b.finishPlace or 999)
        end
        if a.lap ~= b.lap then
            return a.lap > b.lap
        end
        if a.checkpoint ~= b.checkpoint then
            return a.checkpoint > b.checkpoint
        end
        if isStarted and a.distToNext ~= b.distToNext then
            return a.distToNext < b.distToNext
        end
        if a.gridSlot ~= b.gridSlot then
            return a.gridSlot < b.gridSlot
        end
        if a.joinedAt ~= b.joinedAt then
            return a.joinedAt < b.joinedAt
        end
        return a.name < b.name
    end)

    for idx, item in ipairs(list) do
        item.rank = idx
        item.distToNext = nil
    end
    return list
end

local function trimRacersForPlayer(sortedRacers, citizenId, mode)
    local maxRows = math.max(3, tonumber(Config.LeaderboardMaxRows) or 10)
    if mode == 'results' then
        maxRows = math.max(maxRows, 10)
    end
    if #sortedRacers <= maxRows then
        return sortedRacers
    end

    local trimmed = {}
    local selfIncluded = false
    for i = 1, maxRows do
        local item = sortedRacers[i]
        trimmed[i] = item
        if item.citizenId == citizenId then
            selfIncluded = true
        end
    end

    if not selfIncluded and citizenId then
        for i = maxRows + 1, #sortedRacers do
            local item = sortedRacers[i]
            if item.citizenId == citizenId then
                local copy = {}
                for k, v in pairs(item) do copy[k] = v end
                copy.isOutsideTop = true
                trimmed[#trimmed + 1] = copy
                break
            end
        end
    end

    return trimmed
end

local function buildRaceSyncPayload(RaceId, modeOverride, sound, targetCitizenId)
    local race = Races[RaceId]
    if not race then return nil end

    local availableKey = GetOpenedRaceKey(RaceId)
    local available = availableKey and AvailableRaces[availableKey] or nil
    local allRacers = buildSortedRacers(race)
    local mode = modeOverride or (race.Started and 'racing' or 'queue')
    local totalCheckpoints = tonumber(race.ActiveCheckpointCount) or #(race.Checkpoints or {})
    local visibleRacers = trimRacersForPlayer(allRacers, targetCitizenId, mode)

    return {
        mode = mode,
        raceId = RaceId,
        raceName = race.RaceName,
        laps = available and available.Laps or 0,
        totalCheckpoints = totalCheckpoints,
        distance = race.Distance or 0,
        vehicleModel = race.VehicleModel or (available and available.VehicleModel) or 'all',
        countdown = race.Countdown or 10,
        timeLimit = race.TimeLimit or 0,
        started = race.Started == true,
        waiting = race.Waiting == true,
        totalRacers = #allRacers,
        racers = visibleRacers,
        sound = sound,
    }
end

local function broadcastRaceSync(RaceId, modeOverride, sound)
    local race = Races[RaceId]
    if not race then return end

    local availableKey = GetOpenedRaceKey(RaceId)
    local available = availableKey and AvailableRaces[availableKey] or nil
    local allRacers = buildSortedRacers(race)
    local mode = modeOverride or (race.Started and 'racing' or 'queue')
    local totalCheckpoints = tonumber(race.ActiveCheckpointCount) or #(race.Checkpoints or {})

    local basePayload = {
        mode = mode,
        raceId = RaceId,
        raceName = race.RaceName,
        laps = available and available.Laps or 0,
        totalCheckpoints = totalCheckpoints,
        distance = race.Distance or 0,
        vehicleModel = race.VehicleModel or (available and available.VehicleModel) or 'all',
        countdown = race.Countdown or 10,
        timeLimit = race.TimeLimit or 0,
        started = race.Started == true,
        waiting = race.Waiting == true,
        totalRacers = #allRacers,
        sound = sound,
    }

    for cid, r in pairs(race.Racers or {}) do
        -- Không gửi mode 'racing' đè lên màn hình Podium của người đã về đích sớm
        if not (mode == 'racing' and r.Finished == true) then
            local player = QBCore.Functions.GetPlayerByCitizenId(cid)
            if player and player.PlayerData and player.PlayerData.source then
                local payload = {}
                for k, v in pairs(basePayload) do payload[k] = v end
                payload.racers = trimRacersForPlayer(allRacers, cid, mode)
                TriggerClientEvent('hc_racing:client:SyncRaceUI', player.PlayerData.source, payload)
            end
        end
    end
end

local function scheduleRaceSync(RaceId, modeOverride, sound)
    local entry = SyncPending[RaceId]
    if entry then
        if modeOverride then entry.mode = modeOverride end
        if sound then entry.sound = sound end
        return
    end
    SyncPending[RaceId] = { mode = modeOverride, sound = sound }
    local racerTotal = countRacers(Races[RaceId])
    local delayMs = racerTotal > 15 and 350 or 150
    SetTimeout(delayMs, function()
        local pending = SyncPending[RaceId]
        SyncPending[RaceId] = nil
        if pending and Races[RaceId] then
            broadcastRaceSync(RaceId, pending.mode, pending.sound)
        end
    end)
end

local VN_UPPER = {
    ['à']='À', ['á']='Á', ['ả']='Ả', ['ã']='Ã', ['ạ']='Ạ',
    ['ă']='Ă', ['ằ']='Ằ', ['ắ']='Ắ', ['ẳ']='Ẳ', ['ẵ']='Ẵ', ['ặ']='Ặ',
    ['â']='Â', ['ầ']='Ầ', ['ấ']='Ấ', ['ẩ']='Ẩ', ['ẫ']='Ẫ', ['ậ']='Ậ',
    ['đ']='Đ',
    ['è']='È', ['é']='É', ['ẻ']='Ẻ', ['ẽ']='Ẽ', ['ẹ']='Ẹ',
    ['ê']='Ê', ['ề']='Ề', ['ế']='Ế', ['ể']='Ể', ['ễ']='Ễ', ['ệ']='Ệ',
    ['ì']='Ì', ['í']='Í', ['ỉ']='Ỉ', ['ĩ']='Ĩ', ['ị']='Ị',
    ['ò']='Ò', ['ó']='Ó', ['ỏ']='Ỏ', ['õ']='Õ', ['ọ']='Ọ',
    ['ô']='Ô', ['ồ']='Ồ', ['ố']='Ố', ['ổ']='Ổ', ['ỗ']='Ỗ', ['ộ']='Ộ',
    ['ơ']='Ơ', ['ờ']='Ờ', ['ớ']='Ớ', ['ở']='Ở', ['ỡ']='Ỡ', ['ợ']='Ợ',
    ['ù']='Ù', ['ú']='Ú', ['ủ']='Ủ', ['ũ']='Ũ', ['ụ']='Ụ',
    ['ư']='Ư', ['ừ']='Ừ', ['ứ']='Ứ', ['ử']='Ử', ['ữ']='Ữ', ['ự']='Ự',
    ['ỳ']='Ỳ', ['ý']='Ý', ['ỷ']='Ỷ', ['ỹ']='Ỹ', ['ỵ']='Ỵ',
}

local function upperVN(str)
    str = tostring(str or ''):upper()
    return (str:gsub('[\194-\244][\128-\191]*', function(ch)
        return VN_UPPER[ch] or ch
    end))
end

local function announceRace(message)
    TriggerClientEvent('annoucement_nui:annouce_themed', -1, upperVN(message), 'admin')
end

local function RemoveRaceVehicle(RaceId, CitizenId, deleteEntity, delayMs)
    local vehicles = RaceVehicles[RaceId]
    local vehicle = vehicles and vehicles[CitizenId]
    if vehicles then
        vehicles[CitizenId] = nil
        if not next(vehicles) then RaceVehicles[RaceId] = nil end
    end
    if vehicle and deleteEntity ~= false then
        if delayMs and delayMs > 0 then
            SetTimeout(delayMs, function()
                if DoesEntityExist(vehicle) then
                    DeleteEntity(vehicle)
                end
            end)
        elseif DoesEntityExist(vehicle) then
            DeleteEntity(vehicle)
        end
    end
end

local function finalizeRaceIfComplete(RaceId, forceFinish)
    local race = Races[RaceId]
    if not race then return 'missing' end

    local availableKey = GetOpenedRaceKey(RaceId)
    local remaining = countRacers(race)

    if remaining == 0 then
        if RaceVehicles[RaceId] then
            for cid, _ in pairs(RaceVehicles[RaceId]) do
                RemoveRaceVehicle(RaceId, cid, true, 300)
            end
        end
        if AnnouncedRaceId == RaceId then
            RegistrationToken = RegistrationToken + 1
            AnnouncedRaceId = nil
            TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
        end
        if NotFinished[RaceId] and next(NotFinished[RaceId]) then
            LastRaces[RaceId] = LastRaces[RaceId] or {}
            for _, v in pairs(NotFinished[RaceId]) do
                LastRaces[RaceId][#LastRaces[RaceId] + 1] = {
                    TotalTime = v.TotalTime,
                    BestLap = v.BestLap,
                    Holder = v.Holder
                }
            end
        end
        race.LastLeaderboard = LastRaces[RaceId] or {}
        race.Racers = {}
        race.Started = false
        race.Waiting = false
        race.GraceStarted = false
        race.GraceEndsAt = nil
        race.RaceEndsAt = nil
        RaceSessionTokens[RaceId] = (RaceSessionTokens[RaceId] or 0) + 1
        if availableKey then table.remove(AvailableRaces, availableKey) end
        LastRaces[RaceId] = nil
        NotFinished[RaceId] = nil
        RaceResults[RaceId] = nil
        return 'empty'
    end

    if race.Started then
        local allFinished = forceFinish == true
        if not allFinished then
            allFinished = true
            for _, r in pairs(race.Racers) do
                if not r.Finished then
                    allFinished = false
                    break
                end
            end
        end

        if allFinished then
            -- Xử lý những tay đua chưa kịp về đích khi hết Grace Timer (đánh dấu DNF & trả về vị trí cũ)
            for rCid, r in pairs(race.Racers) do
                local rp = QBCore.Functions.GetPlayerByCitizenId(rCid)
                local rSrc = rp and rp.PlayerData and rp.PlayerData.source or nil
                if rSrc then
                    TriggerClientEvent('hc_racing:client:FinishGrace', rSrc, { active = false })
                end
                if not r.Finished then
                    NotFinished[RaceId] = NotFinished[RaceId] or {}
                    NotFinished[RaceId][#NotFinished[RaceId] + 1] = {
                        TotalTime = 'DNF',
                        BestLap = 'DNF',
                        Holder = r.RacerName
                    }
                    if rSrc then
                        PlayerRaceMap[rSrc] = nil
                        TriggerClientEvent('hc_racing:client:GraceExpired', rSrc, RaceId)
                    end
                end
            end

            if RaceVehicles[RaceId] then
                for cid, _ in pairs(RaceVehicles[RaceId]) do
                    RemoveRaceVehicle(RaceId, cid, true, 300)
                end
            end
            for rCid, _ in pairs(race.Racers) do
                local rp = QBCore.Functions.GetPlayerByCitizenId(rCid)
                if rp and rp.PlayerData and rp.PlayerData.source then
                    local finishPayload = buildRaceSyncPayload(RaceId, 'results', 'finish', rCid)
                    if finishPayload then
                        TriggerClientEvent('hc_racing:client:SyncRaceUI', rp.PlayerData.source, finishPayload)
                    end
                end
            end
            local podium = RaceResults[RaceId] or {}
            local names = {}
            for place = 1, 3 do
                if podium[place] then
                    names[#names + 1] = ('TOP %s: %s'):format(place, podium[place].name)
                end
            end
            if #names > 0 then
                announceRace(('GIẢI ĐUA KẾT THÚC | %s'):format(table.concat(names, ' • ')))
            else
                announceRace('GIẢI ĐUA ĐÃ KẾT THÚC')
            end
            if AnnouncedRaceId == RaceId then
                RegistrationToken = RegistrationToken + 1
                AnnouncedRaceId = nil
                TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
            end
            if NotFinished[RaceId] and next(NotFinished[RaceId]) then
                LastRaces[RaceId] = LastRaces[RaceId] or {}
                for _, v in pairs(NotFinished[RaceId]) do
                    LastRaces[RaceId][#LastRaces[RaceId] + 1] = {
                        TotalTime = v.TotalTime,
                        BestLap = v.BestLap,
                        Holder = v.Holder
                    }
                end
            end
            race.LastLeaderboard = LastRaces[RaceId] or {}
            race.Racers = {}
            race.Started = false
            race.Waiting = false
            race.GraceStarted = false
            race.GraceEndsAt = nil
            race.RaceEndsAt = nil
            RaceSessionTokens[RaceId] = (RaceSessionTokens[RaceId] or 0) + 1
            if availableKey then table.remove(AvailableRaces, availableKey) end
            LastRaces[RaceId] = nil
            NotFinished[RaceId] = nil
            RaceResults[RaceId] = nil
            return 'completed'
        end
    end

    if availableKey then
        AvailableRaces[availableKey].RaceData = race
    end
    return 'ongoing'
end

local function startFinishGraceTimer(RaceId, winnerName)
    local graceSecs = math.floor(tonumber(Config.FinishGraceSeconds) or 0)
    if graceSecs <= 0 then return end

    local race = Races[RaceId]
    if not race or not race.Started or race.GraceStarted then return end

    local hasUnfinished = false
    for _, r in pairs(race.Racers or {}) do
        if not r.Finished then
            hasUnfinished = true
            break
        end
    end
    if not hasUnfinished then return end

    local now = os.time()
    if race.RaceEndsAt and race.RaceEndsAt > now then
        local remainLimit = race.RaceEndsAt - now
        if remainLimit < graceSecs then
            graceSecs = math.max(1, remainLimit)
        end
    end

    race.GraceStarted = true
    race.GraceEndsAt = now + graceSecs
    local sessionToken = RaceSessionTokens[RaceId]

    CreateThread(function()
        while Races[RaceId] and Races[RaceId].Started and RaceSessionTokens[RaceId] == sessionToken do
            local rObj = Races[RaceId]
            local rem = math.max(0, (rObj.GraceEndsAt or 0) - os.time())
            for cid, r in pairs(rObj.Racers or {}) do
                if not r.Finished then
                    local rp = QBCore.Functions.GetPlayerByCitizenId(cid)
                    if rp and rp.PlayerData and rp.PlayerData.source then
                        TriggerClientEvent('hc_racing:client:FinishGrace', rp.PlayerData.source, {
                            active = true,
                            remaining = rem,
                            total = graceSecs,
                            winner = winnerName or 'TOP 1',
                        })
                    end
                end
            end
            if rem <= 0 then
                break
            end
            Wait(1000)
        end

        if Races[RaceId] and Races[RaceId].Started and RaceSessionTokens[RaceId] == sessionToken then
            finalizeRaceIfComplete(RaceId, true)
        end
    end)
end

local function startRaceSession(RaceId, src)
    local AvailableKey = GetOpenedRaceKey(RaceId)
    if not RaceId or not Races[RaceId] or not AvailableKey then
        if src and src ~= 0 then
            TriggerClientEvent('QBCore:Notify', src, Lang:t("error.race_doesnt_exist"), 'error')
        end
        return false
    end

    if AvailableRaces[AvailableKey].RaceData.Started then
        if src and src ~= 0 then
            TriggerClientEvent('QBCore:Notify', src, Lang:t("error.race_already_started"), 'error')
        end
        return false
    end

    if countRacers(Races[RaceId]) < 1 then
        if src and src ~= 0 then
            TriggerClientEvent('QBCore:Notify', src, 'Chưa có tay đua nào trong hàng chờ.', 'error')
        end
        return false
    end

    if AnnouncedRaceId == RaceId then
        RegistrationToken = RegistrationToken + 1
        AnnouncedRaceId = nil
        TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
    end

    local sessionToken = RaceSessionTokens[RaceId]
    local countdown = tonumber(Races[RaceId].Countdown) or 10
    local timeLimit = tonumber(Races[RaceId].TimeLimit) or 0
    AvailableRaces[AvailableKey].RaceData.Started = true
    AvailableRaces[AvailableKey].RaceData.Waiting = false
    Races[RaceId].GraceStarted = false
    Races[RaceId].GraceEndsAt = nil
    Races[RaceId].RaceEndsAt = timeLimit > 0 and (os.time() + countdown + timeLimit * 60) or nil
    broadcastRaceSync(RaceId, 'racing', nil)
    announceRace(('GIẢI ĐUA BẮT ĐẦU SAU %sS'):format(countdown))
    for CitizenId, _ in pairs(Races[RaceId].Racers) do
        local Player = QBCore.Functions.GetPlayerByCitizenId(CitizenId)
        if Player ~= nil then
            TriggerClientEvent('hc_racing:client:RaceCountdown', Player.PlayerData.source, countdown)
        end
    end

    if timeLimit > 0 then
        CreateThread(function()
            Wait((countdown + timeLimit * 60) * 1000)
            local race = Races[RaceId]
            if not race or not race.Started or RaceSessionTokens[RaceId] ~= sessionToken then return end

            for citizenId, racer in pairs(race.Racers) do
                if not racer.Finished then
                    local player = QBCore.Functions.GetPlayerByCitizenId(citizenId)
                    if player then
                        TriggerClientEvent('hc_racing:client:RaceTimeExpired', player.PlayerData.source)
                    end
                end
            end
        end)
    end

    CreateThread(function()
        Wait(countdown * 1000)
        local race = Races[RaceId]
        if race and race.Started and RaceSessionTokens[RaceId] == sessionToken then
            -- Cập nhật BXH liên tục mỗi 1 giây theo khoảng cách tới chốt kế tiếp (server-side OneSync)
            while Races[RaceId] and Races[RaceId].Started and RaceSessionTokens[RaceId] == sessionToken do
                broadcastRaceSync(RaceId, 'racing', nil)
                Wait(1000)
            end
        end
    end)
    return true
end

local function openRaceRegistration(src, raceId)
    local selected
    for _, race in ipairs(AvailableRaces) do
        if race.RaceData and not race.RaceData.Started then
            if not raceId or race.RaceId == raceId then
                selected = race
            end
        end
    end
    if not selected then
        if src and src ~= 0 then
            TriggerClientEvent('QBCore:Notify', src, 'Không có cuộc đua nào đang chờ để mở đăng ký.', 'error')
        end
        return false
    end

    AnnouncedRaceId = selected.RaceId
    RegistrationToken = RegistrationToken + 1
    local token = RegistrationToken
    local registrationSeconds = math.max(5, math.min(300, math.floor(tonumber(Config.RaceRegistrationSeconds) or 60)))
    announceRace(('GIẢI ĐUA MỞ ĐĂNG KÝ %sS | NHẤN [O] THAM GIA'):format(registrationSeconds))
    CreateThread(function()
        for remaining = registrationSeconds, 1, -1 do
            if AnnouncedRaceId ~= selected.RaceId or RegistrationToken ~= token then return end
            local raceObj = Races[selected.RaceId]
            if not raceObj or raceObj.Started or not raceObj.Waiting then
                AnnouncedRaceId = nil
                TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
                return
            end
            local racersCount = countRacers(raceObj)
            TriggerClientEvent('hc_racing:client:RegistrationCountdown', -1, remaining, selected.RaceData.RaceName, {
                totalSeconds = registrationSeconds,
                vehicleModel = selected.VehicleModel,
                laps = selected.Laps,
                totalCheckpoints = selected.ActiveCheckpointCount or #(selected.RaceData.Checkpoints or {}),
                distance = selected.RaceData.Distance or 0,
                racersCount = racersCount,
            })
            Wait(1000)
        end
        if AnnouncedRaceId == selected.RaceId and RegistrationToken == token then
            AnnouncedRaceId = nil
            TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)

            -- Chờ tối đa 4s cho các xe vừa bấm O ở giây cuối cùng spawn xong vào hàng chờ
            local waited = 0
            while (#SpawnQueue > 0 or SpawnWorkerRunning) and waited < 4000 do
                Wait(100)
                waited = waited + 100
            end

            local raceObj = Races[selected.RaceId]
            if raceObj and raceObj.Waiting and not raceObj.Started then
                if countRacers(raceObj) >= 1 then
                    startRaceSession(selected.RaceId, nil)
                elseif src and src ~= 0 then
                    TriggerClientEvent('QBCore:Notify', src, 'Hết thời gian đăng ký nhưng chưa có tay đua nào tham gia.', 'error')
                end
            end
        end
    end)
    return true
end

local function endRaceByAdmin(src, targetRaceId)
    local selected
    for _, race in ipairs(AvailableRaces) do
        if race.RaceData then
            if not targetRaceId or race.RaceId == targetRaceId then
                selected = race
            end
        end
    end
    if not selected then
        if src and src ~= 0 then
            TriggerClientEvent('QBCore:Notify', src, 'Không có cuộc đua nào để kết thúc.', 'error')
        end
        return false
    end

    local raceId = selected.RaceId
    local race = Races[raceId]
    if AnnouncedRaceId == raceId then
        RegistrationToken = RegistrationToken + 1
        AnnouncedRaceId = nil
        TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
    end

    for citizenId, _ in pairs(race.Racers or {}) do
        local player = QBCore.Functions.GetPlayerByCitizenId(citizenId)
        if player then
            local playerSource = player.PlayerData.source
            PlayerRaceMap[playerSource] = nil
            TriggerClientEvent('hc_racing:client:FinishGrace', playerSource, { active = false })
            TriggerClientEvent('hc_racing:client:EndRace', playerSource, raceId)
            RemoveRaceVehicle(raceId, citizenId, true, 300)
        else
            RemoveRaceVehicle(raceId, citizenId, true)
        end
    end

    if RaceVehicles[raceId] then
        for cid, _ in pairs(RaceVehicles[raceId]) do
            RemoveRaceVehicle(raceId, cid, true, 300)
        end
    end

    race.Racers = {}
    race.Started = false
    race.Waiting = false
    race.GraceStarted = false
    race.GraceEndsAt = nil
    race.RaceEndsAt = nil
    RaceSessionTokens[raceId] = (RaceSessionTokens[raceId] or 0) + 1
    race.LastLeaderboard = LastRaces[raceId] or {}
    LastRaces[raceId] = nil
    NotFinished[raceId] = nil
    RaceResults[raceId] = nil
    local openedKey = GetOpenedRaceKey(raceId)
    if openedKey then table.remove(AvailableRaces, openedKey) end
    return true
end

local function rewardRacer(src, place)
    local reward = Config.RaceRewards and Config.RaceRewards[place]
    local item = reward and reward.item
    local amount = reward and math.floor(tonumber(reward.amount) or 0) or 0
    if not item or item == false or amount < 1 then return end

    local player = QBCore.Functions.GetPlayer(src)
    if not player then return end
    local added = player.Functions.AddItem(item, amount, false, false, 'hc_racing:top_' .. place)
    if added then
        TriggerClientEvent('QBCore:Notify', src, ('Hạng %s: nhận %s x%s.'):format(place, item, amount), 'success')
    else
        TriggerClientEvent('QBCore:Notify', src, ('Túi đồ đầy, chưa nhận được %s x%s.'):format(item, amount), 'error')
    end
end

-----------------------
----   Threads     ----
-----------------------
local function ensureDatabase()
    local existing = MySQL.Sync.fetchAll("SHOW TABLES LIKE 'race_tracks'", {})
    local tableExists = existing and existing[1] ~= nil

    local createQuery = [[
        CREATE TABLE IF NOT EXISTS `race_tracks` (
            `id` int(11) NOT NULL AUTO_INCREMENT,
            `name` varchar(50) DEFAULT NULL,
            `checkpoints` text DEFAULT NULL,
            `records` text DEFAULT NULL,
            `creatorid` varchar(50) DEFAULT NULL,
            `creatorname` varchar(50) DEFAULT NULL,
            `distance` int(11) DEFAULT NULL,
            `raceid` varchar(50) DEFAULT NULL,
            PRIMARY KEY (`id`)
        ) ENGINE=InnoDB AUTO_INCREMENT=1 DEFAULT CHARSET=utf8mb4
    ]]

    if MySQL.query and MySQL.query.await then
        MySQL.query.await(createQuery)
    else
        MySQL.Sync.execute(createQuery, {})
    end

    if not tableExists then
        print('[hc_racing] Đã tự động tạo bảng `race_tracks` trong database.')
    end
end

MySQL.ready(function ()
    ensureDatabase()
    local races = MySQL.Sync.fetchAll('SELECT * FROM race_tracks', {})
    if races and races[1] ~= nil then
        for _, v in pairs(races) do
            local Records = {}
            if v.records ~= nil then
                Records = json.decode(v.records)
            end
            Races[v.raceid] = {
                RaceName = v.name,
                Checkpoints = json.decode(v.checkpoints),
                Records = Records,
                Creator = v.creatorid,
                CreatorName = v.creatorname,
                RaceId = v.raceid,
                Started = false,
                Waiting = false,
                Distance = v.distance,
                LastLeaderboard = {},
                Racers = {}
            }
        end
    end
end)

AddEventHandler('onResourceStop', function(resource)
    if resource ~= GetCurrentResourceName() then return end
    for _, vehicles in pairs(RaceVehicles) do
        for _, vehicle in pairs(vehicles) do
            if DoesEntityExist(vehicle) then DeleteEntity(vehicle) end
        end
    end
end)

-----------------------
---- Server Events ----
-----------------------
RegisterNetEvent('hc_racing:server:FinishPlayer', function(RaceData, TotalTime, TotalLaps, BestLap)
    local src = source
    if type(RaceData) ~= 'table' or not RaceData.RaceId or not Races[RaceData.RaceId] then return end
    local player = QBCore.Functions.GetPlayer(src)
    if not player then return end
    local racer = Races[RaceData.RaceId].Racers[player.PlayerData.citizenid]
    if not racer or not racer.Finished or racer.FinishAwarded then return end
    racer.FinishAwarded = true
    local AvailableKey = GetOpenedRaceKey(RaceData.RaceId)
    if not AvailableKey then return end
    local RacerName = racer.RacerName
    local PlayersFinished = 0
    local AmountOfRacers = 0

    for k, v in pairs(Races[RaceData.RaceId].Racers) do
        if v.Finished then
            PlayersFinished = PlayersFinished + 1
        end
        AmountOfRacers = AmountOfRacers + 1
    end
    local BLap = 0
    if TotalLaps < 2 then
        BLap = TotalTime
    else
        BLap = BestLap
    end

    if LastRaces[RaceData.RaceId] ~= nil then
        LastRaces[RaceData.RaceId][#LastRaces[RaceData.RaceId]+1] =  {
            TotalTime = TotalTime,
            BestLap = BLap,
            Holder = RacerName
        }
    else
        LastRaces[RaceData.RaceId] = {}
        LastRaces[RaceData.RaceId][#LastRaces[RaceData.RaceId]+1] =  {
            TotalTime = TotalTime,
            BestLap = BLap,
            Holder = RacerName
        }
    end
    if Races[RaceData.RaceId].Records ~= nil and next(Races[RaceData.RaceId].Records) ~= nil then
        if BLap < Races[RaceData.RaceId].Records.Time then
            Races[RaceData.RaceId].Records = {
                Time = BLap,
                Holder = RacerName,
                Avatar = racer.Avatar
            }
            MySQL.Async.execute('UPDATE race_tracks SET records = ? WHERE raceid = ?',
                {json.encode(Races[RaceData.RaceId].Records), RaceData.RaceId})
        end
    else
        Races[RaceData.RaceId].Records = {
            Time = BLap,
            Holder = RacerName,
            Avatar = racer.Avatar
        }
        MySQL.Async.execute('UPDATE race_tracks SET records = ? WHERE raceid = ?',
            {json.encode(Races[RaceData.RaceId].Records), RaceData.RaceId})
    end
    racer.FinishPlace = PlayersFinished
    racer.FinishTime = TotalTime
    racer.BestLap = BLap
    AvailableRaces[AvailableKey].RaceData = Races[RaceData.RaceId]
    TriggerClientEvent('hc_racing:client:PlayerFinish', -1, RaceData.RaceId, PlayersFinished, RacerName)
    RaceResults[RaceData.RaceId] = RaceResults[RaceData.RaceId] or {}
    RaceResults[RaceData.RaceId][PlayersFinished] = {
        name = RacerName,
        citizenid = player and player.PlayerData.citizenid,
        source = src,
        avatar = racer.Avatar,
        time = TotalTime,
        bestLap = BLap
    }
    if PlayersFinished <= 3 then rewardRacer(src, PlayersFinished) end
    PlayerRaceMap[src] = nil
    TriggerClientEvent('hc_racing:client:FinishGrace', src, { active = false })
    TriggerClientEvent('hc_racing:client:ReturnFromRace', src)
    if player then RemoveRaceVehicle(RaceData.RaceId, player.PlayerData.citizenid, true, 300) end
    local status = finalizeRaceIfComplete(RaceData.RaceId)
    if status == 'ongoing' then
        if PlayersFinished == 1 then
            startFinishGraceTimer(RaceData.RaceId, RacerName)
        end
        local finishPayload = buildRaceSyncPayload(RaceData.RaceId, 'results', 'finish', player.PlayerData.citizenid)
        broadcastRaceSync(RaceData.RaceId, 'racing', nil)
        if finishPayload then
            TriggerClientEvent('hc_racing:client:SyncRaceUI', src, finishPayload)
        end
    end
end)

RegisterCommand('start_racing', function(src)
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    openRaceRegistration(src, nil)
end, false)

RegisterCommand('end_racing', function(src)
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    endRaceByAdmin(src, nil)
end, false)

RegisterNetEvent('hc_racing:server:OpenRegistration', function(raceId)
    local src = source
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    openRaceRegistration(src, raceId)
end)

RegisterNetEvent('hc_racing:server:EndRaceById', function(raceId)
    local src = source
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    endRaceByAdmin(src, raceId)
end)

RegisterNetEvent('hc_racing:server:JoinAnnouncedRace', function()
    local src = source
    if not AnnouncedRaceId then
        return
    end
    local key = GetOpenedRaceKey(AnnouncedRaceId)
    local player = QBCore.Functions.GetPlayer(src)
    if not key or not player then return end
    if GetCurrentRace(player.PlayerData.citizenid) then
        TriggerClientEvent('QBCore:Notify', src, 'Bạn đang ở trong một cuộc đua rồi.', 'error')
        return
    end
    if AvailableRaces[key].RaceData.Started then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua đã bắt đầu, không thể tham gia nữa.', 'error')
        return
    end
    local charinfo = player.PlayerData.charinfo or {}
    local racerName = ((charinfo.firstname or '') .. ' ' .. (charinfo.lastname or '')):gsub('^%s*(.-)%s*$', '%1')
    if racerName == '' then racerName = GetPlayerName(src) end
    TriggerClientEvent('hc_racing:client:JoinAnnouncedRace', src, AvailableRaces[key], racerName)
end)

RegisterNetEvent('hc_racing:server:CreateLapRace', function(RaceName, RacerName)
    local src = source
    if not QBCore.Functions.HasPermission(src, 'admin') then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end

    RaceName = tostring(RaceName or ''):match('^%s*(.-)%s*$')
    local nameLength = utf8.len(RaceName) or #RaceName
    if nameLength == 0 then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.name_too_short'), 'error')
        return
    end
    if nameLength > Config.MaxTrackNameLength then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.name_too_long'), 'error')
        return
    end

    if IsNameAvailable(RaceName) then
        TriggerClientEvent('hc_racing:client:StartRaceEditor', src, RaceName, RacerName)
    else
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.race_name_exists'), 'error')
    end
end)

RegisterNetEvent('hc_racing:server:JoinRace', function(RaceData)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player or type(RaceData) ~= 'table' or not RaceData.RaceData then return end

    local citizenId = Player.PlayerData.citizenid
    if JoiningPlayers[citizenId] then
        return
    end

    local eligible, reason = isPlayerEligibleToRace(Player)
    if not eligible then
        TriggerClientEvent('QBCore:Notify', src, reason, 'error')
        return
    end

    local RaceName = RaceData.RaceData.RaceName
    local RaceId = GetRaceId(RaceName)
    local AvailableKey = GetOpenedRaceKey(RaceData.RaceId)
    if not AvailableKey or not Races[RaceData.RaceId] then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.race_doesnt_exist'), 'error')
        return
    end

    if Races[RaceData.RaceId].Started then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua đã bắt đầu, không thể tham gia nữa.', 'error')
        return
    end

    local requiredVehicle = AvailableRaces[AvailableKey].VehicleModel or 'all'
    requiredVehicle = tostring(requiredVehicle):lower():match('^%s*(.-)%s*$')
    if requiredVehicle == '' or requiredVehicle == 'all' then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua này chưa có model xe bắt buộc. Admin hãy thiết lập lại cuộc đua.', 'error')
        return
    end
    if Races[RaceData.RaceId].Racers[citizenId] then
        TriggerClientEvent('QBCore:Notify', src, 'Bạn đã đăng ký cuộc đua này rồi.', 'error')
        return
    end

    local maxRacers = math.floor(tonumber(Config.MaxRacers) or 0)
    if maxRacers > 0 and countRacers(Races[RaceData.RaceId]) >= maxRacers then
        TriggerClientEvent('QBCore:Notify', src, ('Cuộc đua đã đủ tối đa %s tay đua.'):format(maxRacers), 'error')
        return
    end

    JoiningPlayers[citizenId] = true

    -- Xếp vào hàng đợi FIFO spawn tuần tự để 100+ người bấm O cùng lúc không gây sốc tick server
    local function processJoinJob(job)
        local jSrc = job.src
        local jCid = job.citizenId
        local jRaceId = job.raceId
        local jLaps = job.laps
        local jRacerName = job.racerName
        local jRequiredVehicle = job.requiredVehicle

        if not GetPlayerName(jSrc) or not Races[jRaceId] or Races[jRaceId].Started or Races[jRaceId].Racers[jCid] then
            JoiningPlayers[jCid] = nil
            return
        end
        local jAvailableKey = GetOpenedRaceKey(jRaceId)
        if not jAvailableKey then
            JoiningPlayers[jCid] = nil
            return
        end
        local limit = math.floor(tonumber(Config.MaxRacers) or 0)
        if limit > 0 and countRacers(Races[jRaceId]) >= limit then
            JoiningPlayers[jCid] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, ('Cuộc đua đã đủ tối đa %s tay đua.'):format(limit), 'error')
            return
        end

        local CurrentRace = GetCurrentRace(jCid)
        if CurrentRace ~= nil then
            Races[CurrentRace].Racers[jCid] = nil
            RemoveRaceVehicle(CurrentRace, jCid, true)
            local prevStatus = finalizeRaceIfComplete(CurrentRace)
            TriggerClientEvent('hc_racing:client:LeaveRace', jSrc, Races[CurrentRace], true)
            if prevStatus == 'ongoing' then
                scheduleRaceSync(CurrentRace, nil, 'leave')
            end
        end

        local gridSlot = allocateGridSlot(Races[jRaceId])
        local gridPos = computeGridPosition(Races[jRaceId], gridSlot)
        if not gridPos then
            JoiningPlayers[jCid] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.not_enough_checkpoints') .. '2', 'error')
            return
        end

        -- Giữ chỗ ngay lập tức trước khi spawn xe để không ai lấy trùng GridSlot
        Races[jRaceId].Waiting = true
        Races[jRaceId].Racers[jCid] = {
            Checkpoint = 0,
            Lap = 1,
            Finished = false,
            FinishPlace = nil,
            FinishTime = nil,
            BestLap = nil,
            RacerName = jRacerName,
            Avatar = nil,
            GridSlot = gridSlot,
            JoinedAt = os.time(),
            IsOrganizer = isAdmin(jSrc),
        }
        PlayerRaceMap[jSrc] = { raceId = jRaceId, citizenId = jCid }

        local ped = GetPlayerPed(jSrc)
        if not ped or ped == 0 then
            Races[jRaceId].Racers[jCid] = nil
            PlayerRaceMap[jSrc] = nil
            JoiningPlayers[jCid] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.vehicle_spawn_failed'), 'error')
            return
        end

        -- Spawn tại vị trí ped để luôn có network owner ngay lập tức (không timeout khi đứng xa đường đua),
        -- sau đó gắn StateBag + bơm 100% xăng ox_fuel rồi đưa ngay vào ô lưới F1
        local ok, netId, vehicle = pcall(qbx.spawnVehicle, {
            model = jRequiredVehicle,
            spawnSource = ped,
            warp = true
        })
        if not ok or not netId or netId == 0 or not vehicle or vehicle == 0 then
            Races[jRaceId].Racers[jCid] = nil
            PlayerRaceMap[jSrc] = nil
            JoiningPlayers[jCid] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.vehicle_spawn_failed'), 'error')
            return
        end

        -- Gắn StateBag nhận diện xe đua + bơm đầy 100% xăng (ox_fuel)
        local vehState = Entity(vehicle).state
        vehState:set('hc_race_id', jRaceId, true)
        vehState:set('fuel', 100.0, true)
        SetEntityCoords(vehicle, gridPos.x, gridPos.y, gridPos.z, false, false, false, false)
        SetEntityHeading(vehicle, gridPos.heading)
        exports.qbx_vehiclekeys:GiveKeys(jSrc, vehicle, true)
        RaceVehicles[jRaceId] = RaceVehicles[jRaceId] or {}
        RaceVehicles[jRaceId][jCid] = vehicle
        JoiningPlayers[jCid] = nil

        AvailableRaces[jAvailableKey].RaceData = Races[jRaceId]
        TriggerClientEvent('hc_racing:client:JoinRace', jSrc, Races[jRaceId], jLaps, jRacerName, {
            gridSlot = gridSlot,
            gridPos = gridPos,
            vehicleNetId = netId,
        })
        scheduleRaceSync(jRaceId, 'queue', 'join')

        -- Xếp vào hàng đợi tải Avatar Discord có điều tiết (chống rate-limit 429)
        enqueueAvatarFetch(jSrc, jRaceId, jCid, function(avatar)
            if Races[jRaceId] and Races[jRaceId].Racers[jCid] then
                Races[jRaceId].Racers[jCid].Avatar = avatar
                scheduleRaceSync(jRaceId, nil, nil)
            end
        end)
    end

    SpawnQueue[#SpawnQueue + 1] = {
        src = src,
        citizenId = citizenId,
        raceId = RaceId,
        laps = RaceData.Laps,
        racerName = RaceData.RacerName,
        requiredVehicle = requiredVehicle,
    }

    if not SpawnWorkerRunning then
        SpawnWorkerRunning = true
        CreateThread(function()
            local interval = math.max(30, tonumber(Config.JoinSpawnIntervalMs) or 80)
            while #SpawnQueue > 0 do
                local job = table.remove(SpawnQueue, 1)
                if job then
                    processJoinJob(job)
                end
                Wait(interval)
            end
            SpawnWorkerRunning = false
        end)
    end
end)

AddEventHandler('playerDropped', function()
    local src = source
    local info = PlayerRaceMap[src]
    PlayerRaceMap[src] = nil
    if not info then return end

    local raceId = info.raceId
    local cid = info.citizenId
    JoiningPlayers[cid] = nil
    RemoveRaceVehicle(raceId, cid, true)

    local race = Races[raceId]
    if not race or not race.Racers or not race.Racers[cid] then return end
    race.Racers[cid] = nil

    local status = finalizeRaceIfComplete(raceId)
    if status == 'ongoing' then
        scheduleRaceSync(raceId, nil, 'leave')
    end
end)

RegisterNetEvent('hc_racing:server:LeaveRace', function(RaceData)
    local src = source
    PlayerRaceMap[src] = nil
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    local RacerName = RaceData.RacerName
    local RaceName = RaceData.RaceName
    if RaceData.RaceData then
        RaceName = RaceData.RaceData.RaceName
    end

    local RaceId = GetRaceId(RaceName)
    local AvailableKey = GetOpenedRaceKey(RaceData.RaceId)
    if not AvailableKey or not Races[RaceData.RaceId] then
        TriggerClientEvent('hc_racing:client:LeaveRace', src, RaceData)
        RemoveRaceVehicle(RaceData.RaceId, Player.PlayerData.citizenid, true, 300)
        return
    end
    RemoveRaceVehicle(RaceData.RaceId, Player.PlayerData.citizenid, true, 300)

    if NotFinished[RaceData.RaceId] ~= nil then
        NotFinished[RaceData.RaceId][#NotFinished[RaceData.RaceId]+1] = {
            TotalTime = "DNF",
            BestLap = "DNF",
            Holder = RacerName
        }
    else
        NotFinished[RaceData.RaceId] = {}
        NotFinished[RaceData.RaceId][#NotFinished[RaceData.RaceId]+1] = {
            TotalTime = "DNF",
            BestLap = "DNF",
            Holder = RacerName
        }
    end
    Races[RaceId].Racers[Player.PlayerData.citizenid] = nil
    local status = finalizeRaceIfComplete(RaceId)
    TriggerClientEvent('hc_racing:client:LeaveRace', src, Races[RaceId])
    if status == 'ongoing' then
        scheduleRaceSync(RaceId, nil, 'leave')
    end
end)

RegisterNetEvent('hc_racing:server:SetupRace', function(RaceId, Laps, RacerName, CountdownSeconds, TimeLimitMinutes, CheckpointCount, VehicleModel)
    local src = source
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if Races[RaceId] ~= nil then
        if not Races[RaceId].Waiting then
            if not Races[RaceId].Started then
                local totalCheckpoints = #(Races[RaceId].Checkpoints or {})
                local minCheckpoints = math.max(2, tonumber(Config.MinimumCheckpoints) or 2)
                local selectedCheckpoints = math.floor(tonumber(CheckpointCount) or 0)
                if selectedCheckpoints <= 0 or selectedCheckpoints > totalCheckpoints then
                    selectedCheckpoints = totalCheckpoints
                end
                if selectedCheckpoints < minCheckpoints then
                    TriggerClientEvent('QBCore:Notify', src, Lang:t('error.not_enough_checkpoints') .. minCheckpoints, 'error')
                    return
                end

                Races[RaceId].ActiveCheckpointCount = selectedCheckpoints
                local laps = math.max(0, math.min(50, math.floor(tonumber(Laps) or 0)))
                Races[RaceId].Countdown = math.max(3, math.min(60, math.floor(tonumber(CountdownSeconds) or 10)))
                Races[RaceId].TimeLimit = math.max(0, math.min(180, math.floor(tonumber(TimeLimitMinutes) or 0)))
                local vehicleModel = tostring(VehicleModel or ''):lower():match('^%s*(.-)%s*$')
                if vehicleModel == '' or vehicleModel == 'all' or not vehicleModel:match('^[%w_%-]+$') then
                    TriggerClientEvent('QBCore:Notify', src, Lang:t('error.invalid_vehicle_model'), 'error')
                    return
                end
                Races[RaceId].VehicleModel = vehicleModel
                Races[RaceId].OrganizerCID = Player.PlayerData.citizenid
                Races[RaceId].Waiting = true
                RaceSessionTokens[RaceId] = (RaceSessionTokens[RaceId] or 0) + 1
                local sessionToken = RaceSessionTokens[RaceId]
                local allRaceData = {
                    RaceData = Races[RaceId],
                    Laps = laps,
                    RaceId = RaceId,
                    Countdown = Races[RaceId].Countdown,
                    TimeLimit = Races[RaceId].TimeLimit,
                    ActiveCheckpointCount = selectedCheckpoints,
                    VehicleModel = Races[RaceId].VehicleModel,
                    SetupCitizenId = Player.PlayerData.citizenid,
                    SetupRacerName = RacerName
                }
                AvailableRaces[#AvailableRaces+1] = allRaceData
                RaceResults[RaceId] = {}
                TriggerClientEvent('QBCore:Notify', src,  Lang:t("success.race_created"), 'success')

                CreateThread(function()
                    local count = 0
                    while Races[RaceId] and Races[RaceId].Waiting and not Races[RaceId].Started and RaceSessionTokens[RaceId] == sessionToken do
                        Wait(1000)
                        if not Races[RaceId] or not Races[RaceId].Waiting or Races[RaceId].Started or RaceSessionTokens[RaceId] ~= sessionToken then
                            return
                        end
                        if count < 5 * 60 then
                            count = count + 1
                        else
                            if AnnouncedRaceId == RaceId then
                                RegistrationToken = RegistrationToken + 1
                                AnnouncedRaceId = nil
                                TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
                            end
                            local AvailableKey = GetOpenedRaceKey(RaceId)
                            for cid, _ in pairs(Races[RaceId].Racers or {}) do
                                local RacerData = QBCore.Functions.GetPlayerByCitizenId(cid)
                                if RacerData ~= nil then
                                    PlayerRaceMap[RacerData.PlayerData.source] = nil
                                    TriggerClientEvent('QBCore:Notify', RacerData.PlayerData.source, Lang:t("error.race_timed_out"), 'error')
                                    TriggerClientEvent('hc_racing:client:LeaveRace', RacerData.PlayerData.source, Races[RaceId])
                                    RemoveRaceVehicle(RaceId, cid, true, 300)
                                else
                                    RemoveRaceVehicle(RaceId, cid, true)
                                end
                            end
                            if AvailableKey then table.remove(AvailableRaces, AvailableKey) end
                            Races[RaceId].LastLeaderboard = {}
                            Races[RaceId].Racers = {}
                            Races[RaceId].Started = false
                            Races[RaceId].Waiting = false
                            LastRaces[RaceId] = nil
                            NotFinished[RaceId] = nil
                            RaceResults[RaceId] = nil
                            return
                        end
                    end
                end)
            else
                TriggerClientEvent('QBCore:Notify', src, Lang:t("error.race_already_started"), 'error')
            end
        else
            TriggerClientEvent('QBCore:Notify', src, Lang:t("error.race_already_started"), 'error')
        end
    else
        TriggerClientEvent('QBCore:Notify', src, Lang:t("error.race_doesnt_exist"), 'error')
    end
end)

-- Trạng thái Started/Waiting do server quản lý hoàn toàn (không cho client tự ghi đè)

RegisterNetEvent('hc_racing:server:UpdateRacerData', function(RaceId, Checkpoint, Lap, Finished)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player or not Races[RaceId] then return end
    local CitizenId = Player.PlayerData.citizenid
    if not Races[RaceId].Racers[CitizenId] then return end

    Races[RaceId].Racers[CitizenId].Checkpoint = Checkpoint
    Races[RaceId].Racers[CitizenId].Lap = Lap
    Races[RaceId].Racers[CitizenId].Finished = Finished

    scheduleRaceSync(RaceId, 'racing', nil)
end)

RegisterNetEvent('hc_racing:server:StartRace', function(RaceId)
    local src = source
    if not isAdmin(src) then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end
    startRaceSession(RaceId, src)
end)

RegisterNetEvent('hc_racing:server:SaveRace', function(RaceData)
    local src = source
    if not QBCore.Functions.HasPermission(src, 'admin') then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.no_permission'), 'error')
        return
    end

    local Player = QBCore.Functions.GetPlayer(src)
    local RaceId = GenerateRaceId()
    local Checkpoints = {}
    for k, v in pairs(RaceData.Checkpoints) do
        Checkpoints[k] = {
            offset = v.offset,
            coords = v.coords
        }
    end

    Races[RaceId] = {
        RaceName = RaceData.RaceName,
        Checkpoints = Checkpoints,
        Records = {},
        Creator = Player.PlayerData.citizenid,
        CreatorName = RaceData.RacerName,
        RaceId = RaceId,
        Started = false,
        Waiting = false,
        Distance = math.ceil(RaceData.RaceDistance),
        Racers = {},
        LastLeaderboard = {}
    }
    MySQL.Async.insert('INSERT INTO race_tracks (name, checkpoints, creatorid, creatorname, distance, raceid) VALUES (?, ?, ?, ?, ?, ?)',
        {RaceData.RaceName, json.encode(Checkpoints), Player.PlayerData.citizenid, RaceData.RacerName, RaceData.RaceDistance, RaceId})
end)

-----------------------
----   Functions   ----
-----------------------

function SecondsToClock(seconds)
    local seconds = tonumber(seconds)
    local retval = 0
    if seconds <= 0 then
        retval = "00:00:00";
    else
        hours = string.format("%02.f", math.floor(seconds / 3600));
        mins = string.format("%02.f", math.floor(seconds / 60 - (hours * 60)));
        secs = string.format("%02.f", math.floor(seconds - hours * 3600 - mins * 60));
        retval = hours .. ":" .. mins .. ":" .. secs
    end
    return retval
end


function IsNameAvailable(RaceName)
    local retval = true
    for RaceId, _ in pairs(Races) do
        if Races[RaceId].RaceName == RaceName then
            retval = false
            break
        end
    end
    return retval
end

function HasOpenedRace(CitizenId)
    local retval = false
    for k, v in pairs(AvailableRaces) do
        if v.SetupCitizenId == CitizenId then
            retval = true
        end
    end
    return retval
end

function GetOpenedRaceKey(RaceId)
    local retval = nil
    for k, v in pairs(AvailableRaces) do
        if v.RaceId == RaceId then
            retval = k
            break
        end
    end
    return retval
end

function GetCurrentRace(MyCitizenId)
    local retval = nil
    for RaceId, _ in pairs(Races) do
        for cid, _ in pairs(Races[RaceId].Racers) do
            if cid == MyCitizenId then
                retval = RaceId
                break
            end
        end
    end
    return retval
end

function GetRaceId(name)
    local retval = nil
    for k, v in pairs(Races) do
        if v.RaceName == name then
            retval = k
            break
        end
    end
    return retval
end

function GenerateRaceId()
    local RaceId = "LR-" .. math.random(1111, 9999)
    while Races[RaceId] ~= nil do
        RaceId = "LR-" .. math.random(1111, 9999)
    end
    return RaceId
end

QBCore.Functions.CreateCallback('hc_racing:server:GetRacingLeaderboards', function(source, cb)
    local Leaderboard = {}
    for RaceId, RaceData in pairs(Races) do
        Leaderboard[RaceData.RaceName] = RaceData.Records
    end
    cb(Leaderboard)
end)

QBCore.Functions.CreateCallback('hc_racing:server:GetRaces', function(source, cb)
    cb(AvailableRaces)
end)

QBCore.Functions.CreateCallback('hc_racing:server:GetListedRaces', function(source, cb)
    cb(Races)
end)

QBCore.Functions.CreateCallback('hc_racing:server:GetRacingData', function(source, cb, RaceId)
    cb(Races[RaceId])
end)

QBCore.Functions.CreateCallback('hc_racing:server:HasCreatedRace', function(source, cb)
    cb(HasOpenedRace(QBCore.Functions.GetPlayer(source).PlayerData.citizenid))
end)

QBCore.Functions.CreateCallback('hc_racing:server:IsAdmin', function(source, cb)
    cb(isAdmin(source))
end)

QBCore.Functions.CreateCallback('hc_racing:server:IsAuthorizedToCreateRaces', function(source, cb, TrackName)
    cb(isAdmin(source), IsNameAvailable(TrackName))
end)

QBCore.Functions.CreateCallback('hc_racing:server:GetTrackData', function(source, cb, RaceId)
    local result = MySQL.Sync.fetchAll('SELECT * FROM players WHERE citizenid = ?', {Races[RaceId].Creator})
    if result[1] ~= nil then
        result[1].charinfo = json.decode(result[1].charinfo)
        cb(Races[RaceId], result[1])
    else
        cb(Races[RaceId], {
            charinfo = {
                firstname = "Unknown",
                lastname = "Unknown"
            }
        })
    end
end)

