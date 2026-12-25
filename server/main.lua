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
local JoiningSourceMap = {}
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

local function getRacerSource(r, cid)
    if r and r.Source and GetPlayerName(r.Source) then
        return r.Source
    end
    local rp = QBCore.Functions.GetPlayerByCitizenId(cid)
    local src = rp and rp.PlayerData and rp.PlayerData.source or nil
    if r and src then
        r.Source = src
    end
    return src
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
                local rSrc = getRacerSource(r, cid)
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
            local rSrc = getRacerSource(r, cid)
            if rSrc then
                local payload = {}
                for k, v in pairs(basePayload) do payload[k] = v end
                payload.racers = trimRacersForPlayer(allRacers, cid, mode)
                TriggerClientEvent('hc_racing:client:SyncRaceUI', rSrc, payload)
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
        race.FinishedCount = 0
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
            -- Xử lý những tay đua chưa kịp về đích khi hết Grace Timer / Time Limit (đánh dấu DNF & trả về vị trí cũ)
            for rCid, r in pairs(race.Racers) do
                local rSrc = getRacerSource(r, rCid)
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
            -- Tính bảng xếp hạng 1 lần duy nhất rồi gửi Podium cho toàn bộ tay đua (tránh O(N^2) khi 100 người)
            broadcastRaceSync(RaceId, 'results', 'finish')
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
            race.FinishedCount = 0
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
                    local rSrc = getRacerSource(r, cid)
                    if rSrc then
                        TriggerClientEvent('hc_racing:client:FinishGrace', rSrc, {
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
    Races[RaceId].FinishedCount = 0
    Races[RaceId].GraceStarted = false
    Races[RaceId].GraceEndsAt = nil
    Races[RaceId].RaceEndsAt = timeLimit > 0 and (os.time() + countdown + timeLimit * 60) or nil
    broadcastRaceSync(RaceId, 'racing', nil)
    announceRace(('GIẢI ĐUA BẮT ĐẦU SAU %sS'):format(countdown))
    for CitizenId, r in pairs(Races[RaceId].Racers) do
        local rSrc = getRacerSource(r, CitizenId)
        if rSrc then
            TriggerClientEvent('hc_racing:client:RaceCountdown', rSrc, countdown)
        end
    end

    if timeLimit > 0 then
        CreateThread(function()
            Wait((countdown + timeLimit * 60) * 1000)
            local race = Races[RaceId]
            if not race or not race.Started or RaceSessionTokens[RaceId] ~= sessionToken then return end

            -- Server chủ động kết thúc giải khi hết TimeLimit (không phụ thuộc client gửi LeaveRace)
            for citizenId, racer in pairs(race.Racers) do
                if not racer.Finished then
                    local rSrc = getRacerSource(racer, citizenId)
                    if rSrc then
                        TriggerClientEvent('QBCore:Notify', rSrc, Lang:t('error.race_time_expired'), 'error')
                    end
                end
            end
            finalizeRaceIfComplete(RaceId, true)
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

            -- Chờ động (tối đa 20s) để toàn bộ xe vừa bấm O ở giây cuối kịp spawn xong (kể cả 100 người dồn cuối)
            local waited = 0
            local maxWait = math.min(20000, math.max(5000, #SpawnQueue * 200 + 3000))
            while (#SpawnQueue > 0 or SpawnWorkerRunning) and waited < maxWait do
                Wait(100)
                waited = waited + 100
            end
            -- Đệm thêm 1.2s để client của tay đua cuối cùng kịp stream xe và ngồi vào ghế lái trước khi đếm ngược
            Wait(1200)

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

    for citizenId, r in pairs(race.Racers or {}) do
        local playerSource = getRacerSource(r, citizenId)
        if playerSource then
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
    race.FinishedCount = 0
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
    local raceId = type(RaceData) == 'table' and RaceData.RaceId or RaceData
    if not raceId or not Races[raceId] then return end
    local race = Races[raceId]
    if not race.Started then return end

    local player = QBCore.Functions.GetPlayer(src)
    if not player then return end
    local citizenId = player.PlayerData.citizenid
    local racer = race.Racers[citizenId]
    if not racer or racer.FinishAwarded then return end

    local AvailableKey = GetOpenedRaceKey(raceId)
    if not AvailableKey then return end

    -- Gán thứ hạng tuần tự bằng bộ đếm tăng dần để 2 tay đua về sát nhau (photo-finish) không bao giờ trùng hạng hoặc mất TOP 1
    racer.Finished = true
    racer.FinishAwarded = true
    race.FinishedCount = (race.FinishedCount or 0) + 1
    local PlayersFinished = race.FinishedCount

    local RacerName = racer.RacerName
    local totalTimeNum = math.max(0, tonumber(TotalTime) or 0)
    local bestLapNum = math.max(0, tonumber(BestLap) or 0)
    local authLaps = tonumber(AvailableRaces[AvailableKey].Laps) or tonumber(TotalLaps) or 0

    local BLap = 0
    if authLaps < 2 then
        BLap = totalTimeNum
    else
        BLap = bestLapNum > 0 and bestLapNum or totalTimeNum
    end

    LastRaces[raceId] = LastRaces[raceId] or {}
    LastRaces[raceId][#LastRaces[raceId] + 1] = {
        TotalTime = totalTimeNum,
        BestLap = BLap,
        Holder = RacerName
    }

    if BLap > 0 then
        local existingRecord = race.Records
        local hasValidRecord = type(existingRecord) == 'table' and type(existingRecord.Time) == 'number' and existingRecord.Time > 0
        if not hasValidRecord or BLap < existingRecord.Time then
            race.Records = {
                Time = BLap,
                Holder = RacerName,
                Avatar = racer.Avatar
            }
            MySQL.Async.execute('UPDATE race_tracks SET records = ? WHERE raceid = ?',
                {json.encode(race.Records), raceId})
        end
    end

    racer.FinishPlace = PlayersFinished
    racer.FinishTime = totalTimeNum
    racer.BestLap = BLap
    AvailableRaces[AvailableKey].RaceData = race
    TriggerClientEvent('hc_racing:client:PlayerFinish', -1, raceId, PlayersFinished, RacerName)
    RaceResults[raceId] = RaceResults[raceId] or {}
    RaceResults[raceId][PlayersFinished] = {
        name = RacerName,
        citizenid = citizenId,
        source = src,
        avatar = racer.Avatar,
        time = totalTimeNum,
        bestLap = BLap
    }
    if PlayersFinished <= 3 then rewardRacer(src, PlayersFinished) end
    PlayerRaceMap[src] = nil
    TriggerClientEvent('hc_racing:client:FinishGrace', src, { active = false })
    TriggerClientEvent('hc_racing:client:ReturnFromRace', src)
    RemoveRaceVehicle(raceId, citizenId, true, 300)
    local status = finalizeRaceIfComplete(raceId)
    if status == 'ongoing' then
        if PlayersFinished == 1 then
            startFinishGraceTimer(raceId, RacerName)
        end
        local finishPayload = buildRaceSyncPayload(raceId, 'results', 'finish', citizenId)
        broadcastRaceSync(raceId, 'racing', nil)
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
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end
    local key = GetOpenedRaceKey(AnnouncedRaceId)
    local player = QBCore.Functions.GetPlayer(src)
    if not key or not player then
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end
    if GetCurrentRace(player.PlayerData.citizenid) then
        TriggerClientEvent('QBCore:Notify', src, 'Bạn đang ở trong một cuộc đua rồi.', 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end
    if AvailableRaces[key].RaceData.Started then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua đã bắt đầu, không thể tham gia nữa.', 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end
    local charinfo = player.PlayerData.charinfo or {}
    local racerName = ((charinfo.firstname or '') .. ' ' .. (charinfo.lastname or '')):gsub('^%s*(.-)%s*$', '%1')
    if racerName == '' then racerName = GetPlayerName(src) end
    -- Chỉ gửi RaceId gọn nhẹ thay vì gửi toàn bộ bảng AvailableRaces chứa 100 tay đua qua lại
    TriggerClientEvent('hc_racing:client:JoinAnnouncedRace', src, { RaceId = AvailableRaces[key].RaceId }, racerName)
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
    if not Player then return end

    local RaceId = nil
    local requestedName = nil
    if type(RaceData) == 'table' then
        RaceId = RaceData.RaceId or (type(RaceData.RaceData) == 'table' and RaceData.RaceData.RaceId) or nil
        if not RaceId and type(RaceData.RaceData) == 'table' and RaceData.RaceData.RaceName then
            RaceId = GetRaceId(RaceData.RaceData.RaceName)
        end
        requestedName = RaceData.RacerName
    elseif type(RaceData) == 'string' then
        RaceId = RaceData
    end

    if not RaceId then
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    local citizenId = Player.PlayerData.citizenid
    if JoiningPlayers[citizenId] then
        return
    end

    local eligible, reason = isPlayerEligibleToRace(Player)
    if not eligible then
        TriggerClientEvent('QBCore:Notify', src, reason, 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    local AvailableKey = GetOpenedRaceKey(RaceId)
    if not AvailableKey or not Races[RaceId] then
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.race_doesnt_exist'), 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    if Races[RaceId].Started then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua đã bắt đầu, không thể tham gia nữa.', 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    local avail = AvailableRaces[AvailableKey]
    local requiredVehicle = avail.VehicleModel or 'all'
    requiredVehicle = tostring(requiredVehicle):lower():match('^%s*(.-)%s*$')
    if requiredVehicle == '' or requiredVehicle == 'all' then
        TriggerClientEvent('QBCore:Notify', src, 'Cuộc đua này chưa có model xe bắt buộc. Admin hãy thiết lập lại cuộc đua.', 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end
    if Races[RaceId].Racers[citizenId] then
        TriggerClientEvent('QBCore:Notify', src, 'Bạn đã đăng ký cuộc đua này rồi.', 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    local maxRacers = math.floor(tonumber(Config.MaxRacers) or 0)
    if maxRacers > 0 and countRacers(Races[RaceId]) >= maxRacers then
        TriggerClientEvent('QBCore:Notify', src, ('Cuộc đua đã đủ tối đa %s tay đua.'):format(maxRacers), 'error')
        TriggerClientEvent('hc_racing:client:JoinRejected', src)
        return
    end

    local charinfo = Player.PlayerData.charinfo or {}
    local defaultName = ((charinfo.firstname or '') .. ' ' .. (charinfo.lastname or '')):gsub('^%s*(.-)%s*$', '%1')
    if defaultName == '' then defaultName = GetPlayerName(src) or 'Tay đua' end
    local racerName = tostring(requestedName or ''):gsub('^%s*(.-)%s*$', '%1')
    if racerName == '' then racerName = defaultName end
    local authoritativeLaps = tonumber(avail.Laps) or 0

    JoiningPlayers[citizenId] = true
    JoiningSourceMap[src] = citizenId

    -- Xếp vào hàng đợi FIFO spawn tuần tự để 100+ người bấm O cùng lúc không gây sốc tick server
    local function processJoinJob(job)
        local jSrc = job.src
        local jCid = job.citizenId
        local jRaceId = job.raceId
        local jLaps = job.laps
        local jRacerName = job.racerName
        local jRequiredVehicle = job.requiredVehicle

        if not JoiningPlayers[jCid] then
            JoiningSourceMap[jSrc] = nil
            return
        end

        if not GetPlayerName(jSrc) then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            return
        end

        if not Races[jRaceId] then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        if Races[jRaceId].Started then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, 'Cuộc đua đã bắt đầu trước khi xe kịp xuất phát.', 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        if Races[jRaceId].Racers[jCid] then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        local jAvailableKey = GetOpenedRaceKey(jRaceId)
        if not jAvailableKey then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        local jPlayer = QBCore.Functions.GetPlayer(jSrc)
        local stillEligible, failReason = isPlayerEligibleToRace(jPlayer)
        if not stillEligible then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, failReason, 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        local limit = math.floor(tonumber(Config.MaxRacers) or 0)
        if limit > 0 and countRacers(Races[jRaceId]) >= limit then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, ('Cuộc đua đã đủ tối đa %s tay đua.'):format(limit), 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        local CurrentRace = GetCurrentRace(jCid)
        if CurrentRace ~= nil then
            Races[CurrentRace].Racers[jCid] = nil
            RemoveRaceVehicle(CurrentRace, jCid, true)
            local prevStatus = finalizeRaceIfComplete(CurrentRace)
            TriggerClientEvent('hc_racing:client:LeaveRace', jSrc, { RaceId = CurrentRace }, true)
            if prevStatus == 'ongoing' then
                scheduleRaceSync(CurrentRace, nil, 'leave')
            end
        end

        local gridSlot = allocateGridSlot(Races[jRaceId])
        local gridPos = computeGridPosition(Races[jRaceId], gridSlot)
        if not gridPos then
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.not_enough_checkpoints') .. '2', 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        -- Giữ chỗ ngay lập tức trước khi spawn xe để không ai lấy trùng GridSlot
        Races[jRaceId].Waiting = true
        Races[jRaceId].Racers[jCid] = {
            Source = jSrc,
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
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.vehicle_spawn_failed'), 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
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
            JoiningSourceMap[jSrc] = nil
            TriggerClientEvent('QBCore:Notify', jSrc, Lang:t('error.vehicle_spawn_failed'), 'error')
            TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            return
        end

        -- Kiểm tra lại phòng trường hợp giải bị Admin huỷ/đóng ngay trong lúc spawn xe
        if not Races[jRaceId] or not Races[jRaceId].Waiting or not Races[jRaceId].Racers[jCid] or not GetPlayerName(jSrc) then
            if DoesEntityExist(vehicle) then DeleteEntity(vehicle) end
            if Races[jRaceId] and Races[jRaceId].Racers then
                Races[jRaceId].Racers[jCid] = nil
            end
            PlayerRaceMap[jSrc] = nil
            JoiningPlayers[jCid] = nil
            JoiningSourceMap[jSrc] = nil
            if GetPlayerName(jSrc) then
                TriggerClientEvent('hc_racing:client:JoinRejected', jSrc)
            end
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
        JoiningSourceMap[jSrc] = nil

        local raceObj = Races[jRaceId]
        AvailableRaces[jAvailableKey].RaceData = raceObj
        -- Chỉ gửi payload gọn nhẹ (không kèm danh sách 100 Racers / LastLeaderboard) xuống client
        local clientRaceData = {
            RaceId = raceObj.RaceId,
            Creator = raceObj.Creator,
            OrganizerCID = raceObj.OrganizerCID,
            RaceName = raceObj.RaceName,
            Checkpoints = raceObj.Checkpoints,
            ActiveCheckpointCount = raceObj.ActiveCheckpointCount,
            TimeLimit = raceObj.TimeLimit,
            VehicleModel = raceObj.VehicleModel,
            Distance = raceObj.Distance,
        }
        TriggerClientEvent('hc_racing:client:JoinRace', jSrc, clientRaceData, jLaps, jRacerName, {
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
        laps = authoritativeLaps,
        racerName = racerName,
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
    local pendingCid = JoiningSourceMap[src]
    JoiningSourceMap[src] = nil
    if pendingCid then
        JoiningPlayers[pendingCid] = nil
    end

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
    local info = PlayerRaceMap[src]
    PlayerRaceMap[src] = nil

    local pendingCid = JoiningSourceMap[src]
    JoiningSourceMap[src] = nil
    if pendingCid then
        JoiningPlayers[pendingCid] = nil
    end

    local Player = QBCore.Functions.GetPlayer(src)
    local citizenId = (Player and Player.PlayerData and Player.PlayerData.citizenid) or (info and info.citizenId) or pendingCid
    if not citizenId then
        TriggerClientEvent('hc_racing:client:LeaveRace', src, nil)
        return
    end

    JoiningPlayers[citizenId] = nil

    local RaceId = (info and info.raceId) or GetCurrentRace(citizenId)
    if not RaceId and type(RaceData) == 'table' then
        RaceId = RaceData.RaceId or (type(RaceData.RaceData) == 'table' and RaceData.RaceData.RaceId) or nil
        if not RaceId then
            local raceName = RaceData.RaceName or (type(RaceData.RaceData) == 'table' and RaceData.RaceData.RaceName) or nil
            if raceName then
                RaceId = GetRaceId(raceName)
            end
        end
    end

    local race = RaceId and Races[RaceId] or nil
    local AvailableKey = RaceId and GetOpenedRaceKey(RaceId) or nil
    if not RaceId or not AvailableKey or not race then
        TriggerClientEvent('hc_racing:client:LeaveRace', src, nil)
        if RaceId then
            RemoveRaceVehicle(RaceId, citizenId, true, 300)
        end
        return
    end

    local racer = race.Racers and race.Racers[citizenId] or nil
    local RacerName = (racer and racer.RacerName) or (type(RaceData) == 'table' and RaceData.RacerName) or GetPlayerName(src) or 'Tay đua'

    RemoveRaceVehicle(RaceId, citizenId, true, 300)

    -- Chỉ ghi DNF nếu giải đã thực sự xuất phát (rời lúc đang chờ trong hàng chờ không tính DNF)
    if race.Started and racer and not racer.Finished then
        NotFinished[RaceId] = NotFinished[RaceId] or {}
        NotFinished[RaceId][#NotFinished[RaceId] + 1] = {
            TotalTime = "DNF",
            BestLap = "DNF",
            Holder = RacerName
        }
    end

    if race.Racers then
        race.Racers[citizenId] = nil
    end

    local status = finalizeRaceIfComplete(RaceId)
    TriggerClientEvent('hc_racing:client:LeaveRace', src, { RaceId = RaceId })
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
                Races[RaceId].FinishedCount = 0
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
                        -- Tạm dừng/reset đếm timeout 5 phút khi đang mở đăng ký [O] hoặc đang spawn xe để không bao giờ huỷ ngang giải
                        if AnnouncedRaceId == RaceId or #SpawnQueue > 0 or SpawnWorkerRunning then
                            count = 0
                        elseif count < 5 * 60 then
                            count = count + 1
                        else
                            if AnnouncedRaceId == RaceId then
                                RegistrationToken = RegistrationToken + 1
                                AnnouncedRaceId = nil
                                TriggerClientEvent('hc_racing:client:RegistrationClosed', -1)
                            end
                            local AvailableKey = GetOpenedRaceKey(RaceId)
                            for cid, r in pairs(Races[RaceId].Racers or {}) do
                                local rSrc = getRacerSource(r, cid)
                                if rSrc then
                                    PlayerRaceMap[rSrc] = nil
                                    TriggerClientEvent('QBCore:Notify', rSrc, Lang:t("error.race_timed_out"), 'error')
                                    TriggerClientEvent('hc_racing:client:LeaveRace', rSrc, { RaceId = RaceId })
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
                            Races[RaceId].FinishedCount = 0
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
    if not Player or not RaceId or not Races[RaceId] or not Races[RaceId].Started then return end
    local CitizenId = Player.PlayerData.citizenid
    local racer = Races[RaceId].Racers[CitizenId]
    if not racer or racer.Finished then return end

    racer.Checkpoint = tonumber(Checkpoint) or racer.Checkpoint
    racer.Lap = tonumber(Lap) or racer.Lap
    if Finished == true then
        racer.Finished = true
    end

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
    if not Player or type(RaceData) ~= 'table' or type(RaceData.Checkpoints) ~= 'table' then return end
    local RaceId = GenerateRaceId()
    local Checkpoints = {}
    for k, v in pairs(RaceData.Checkpoints) do
        Checkpoints[k] = {
            offset = v.offset,
            coords = v.coords
        }
    end

    local distance = math.ceil(tonumber(RaceData.RaceDistance) or 0)
    Races[RaceId] = {
        RaceName = RaceData.RaceName,
        Checkpoints = Checkpoints,
        Records = {},
        Creator = Player.PlayerData.citizenid,
        CreatorName = RaceData.RacerName,
        RaceId = RaceId,
        Started = false,
        Waiting = false,
        Distance = distance,
        Racers = {},
        LastLeaderboard = {}
    }
    MySQL.Async.insert('INSERT INTO race_tracks (name, checkpoints, creatorid, creatorname, distance, raceid) VALUES (?, ?, ?, ?, ?, ?)',
        {RaceData.RaceName, json.encode(Checkpoints), Player.PlayerData.citizenid, RaceData.RacerName, distance, RaceId})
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
    for RaceId, race in pairs(Races) do
        local racer = race.Racers and race.Racers[MyCitizenId]
        if racer and not racer.Finished then
            return RaceId
        end
    end
    return nil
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
    local player = QBCore.Functions.GetPlayer(source)
    if not player then
        cb(false)
        return
    end
    cb(HasOpenedRace(player.PlayerData.citizenid))
end)

QBCore.Functions.CreateCallback('hc_racing:server:IsAdmin', function(source, cb)
    cb(isAdmin(source))
end)

QBCore.Functions.CreateCallback('hc_racing:server:IsAuthorizedToCreateRaces', function(source, cb, TrackName)
    cb(isAdmin(source), IsNameAvailable(TrackName))
end)

QBCore.Functions.CreateCallback('hc_racing:server:GetTrackData', function(source, cb, RaceId)
    if not RaceId or not Races[RaceId] then
        cb(nil, nil)
        return
    end
    local result = MySQL.Sync.fetchAll('SELECT * FROM players WHERE citizenid = ?', {Races[RaceId].Creator})
    if result and result[1] ~= nil then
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

