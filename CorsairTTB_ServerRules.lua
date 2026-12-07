-- Corsair Racing TTB - Server Rules dev18 (CSP online script)
-- Computes league rules on each client. The Corsair TTB app applies the
-- KERS input override through the CSP Lua app API.
--
-- Allocation by starting grid (from qualifying). The last row covers every
-- lower grid slot. secondsPerLap -1 = only the car's own per-lap energy limit.
local RULES = {
    { speed = 140, seconds = 1, laps = 4 },   -- P1
    { speed = 135, seconds = 3, laps = 5 },   -- P2
    { speed = 130, seconds = 5, laps = 6 },   -- P3
    { speed = 125, seconds = 7, laps = 7 },   -- P4
    { speed = 120, seconds = 9, laps = 8 },   -- P5
    { speed = 115, seconds = 11, laps = 10 }, -- P6
    { speed = 110, seconds = 15, laps = 12 }, -- P7
    { speed = 105, seconds = 20, laps = 14 }, -- P8 and below
}
local NO_BOOST_IN_QUALIFYING = true
local NO_BOOST_UNDER_YELLOW = true
-- Add exact car folder IDs here if the league uses TTB cars with custom names
-- for their ERS files. They still need a positive per-lap energy limit.
local TTB_CARS = {
    cr_fordsaloon_btcc_2026 = true,
    fr_bmw_btcc_2025 = true,
    fr_toyota_btcc = true,
    fr_hyundai_btcc = true,
    bc_merc_a35_btcc = true,
}

-- -------------------------------------------------------------------------

-- Status for the Corsair Racing HUD app, if the player has it installed.
local status
pcall(function()
    status = ac.connect({
        ac.StructItem.key('CorsairTTB_server_v2'),
        alive = ac.StructItem.int32(),
        grid = ac.StructItem.int16(),
        laps = ac.StructItem.int16(),      -- boost laps left (-1 unknown)
        seconds = ac.StructItem.int16(),   -- tenths of a second left this lap (-1 none)
        state = ac.StructItem.int16(),     -- 1 ready 2 lap spent 3 race spent 4 locked 5 no TTB 6 waiting 7 opening lap
        minSpeed = ac.StructItem.int16(),
        energyLimit = ac.StructItem.float(),
        blocked = ac.StructItem.boolean(),
    }, false, ac.SharedNamespace.Shared)
end)

if not status then ac.warn('Corsair TTB server rules: shared status unavailable') end

local function iniNumber(file, section, key)
    local ok, v = pcall(function() return ac.INIConfig.carData(0, file):get(section, key, 0) end)
    return ok and type(v) == 'number' and v or 0
end
local function iniString(file, section, key)
    local ok, v = pcall(function() return ac.INIConfig.carData(0, file):get(section, key, '') end)
    return ok and type(v) == 'string' and v:lower() or ''
end

local function ttbLimit()
    local energyLimit = iniNumber('ers.ini', 'KINETIC', 'MAX_KJ_PER_LAP')
    if energyLimit <= 0 then return 0 end
    if TTB_CARS[ac.getCarID(0) or ''] then return energyLimit end
    local curve = iniString('ers.ini', 'KINETIC', 'TORQUE_CURVE')
    if curve ~= 'ttb_torque.lut' and curve ~= 'hems_torque.lut' then return 0 end
    if iniNumber('ers.ini', 'KINETIC', 'DEFAULT_CONTROLLER') ~= 0 then return 0 end
    local name = iniString('ctrl_ers_1.ini', 'HEADER', 'NAME')
    if name ~= 'ttb in use' and name ~= 'hems in use' then return 0 end
    return energyLimit
end

local limit, gridPos, entry
local beat = 0

local function reset()
    limit, gridPos, entry = nil, nil, nil
    if status then status.alive = 0 end
end
if ac.onSessionStart then ac.onSessionStart(reset) end

-- Own starting slot among the connected cars (empty server slots ignored).
local function ownGridPosition()
    local own = ac.getCar(0)
    if not own or (own.racePosition or 0) < 1 then return nil end
    local ahead = 0
    for i = 1, ac.getSim().carsCount - 1 do
        local car = ac.getCar(i)
        if car and car.isConnected ~= false and (car.racePosition or 0) > 0
            and car.racePosition < own.racePosition then
            ahead = ahead + 1
        end
    end
    return ahead + 1
end

local function publish(state, blocked, laps, seconds, minSpeed)
    if not status then return end
    beat = beat % 2000000000 + 1
    status.alive, status.state = beat, state
    status.grid = gridPos or -1
    status.laps = laps or -1
    status.seconds = seconds and math.floor(seconds * 10 + 0.5) or -1
    status.minSpeed = minSpeed or 0
    status.energyLimit = limit or 0
    status.blocked = not not blocked
end

local function update(dt)
    local sim = ac.getSim()
    local car = ac.getCar(0)
    if not car or sim.isReplayActive then return end
    if limit == nil then
        limit = ttbLimit()
        ac.log(string.format('Corsair TTB server rules dev18: %s, per-lap energy %.1f kJ', ac.getCarID(0) or '?', limit))
    end
    if limit <= 0 then publish(5, false) return end

    if NO_BOOST_IN_QUALIFYING and sim.raceSessionType == ac.SessionType.Qualify then
        publish(4, true) return
    end
    if sim.raceSessionType ~= ac.SessionType.Race or sim.isSessionFinished then
        publish(6, sim.raceSessionType == ac.SessionType.Race) return
    end
    if not sim.isSessionStarted then
        gridPos = ownGridPosition() or gridPos
        publish(6, true) return
    end
    gridPos = gridPos or ownGridPosition()
    if not gridPos then publish(6, true) return end

    if not entry then
        local rule = RULES[math.min(gridPos, #RULES)]
        entry = { laps = rule.laps, speed = rule.speed, seconds = rule.seconds >= 0 and rule.seconds or nil,
            used = 0, elapsed = 0, previous = 0 }
    end

    local lap, kj = car.lapCount, car.kersCurrentKJ or 0
    -- lapCount is completed laps, so the race opens at zero.
    -- Ignore any energy samples on the excluded lap for quota and timing.
    if (lap or 0) < 1 then
        publish(7, true, entry.laps, entry.seconds, entry.speed)
        return
    end
    if entry.timingLap ~= lap then
        entry.timingLap, entry.elapsed, entry.previous = lap, 0, kj
    end
    local deploying = kj > entry.previous
    if deploying then entry.elapsed = entry.elapsed + dt end
    entry.previous = kj
    if entry.boostLap ~= lap and deploying and entry.used < entry.laps then
        entry.boostLap, entry.used = lap, entry.used + 1
    end

    local quotaSpent = entry.used >= entry.laps
    local lapSpent = quotaSpent and entry.boostLap ~= lap
    local timeSpent = entry.seconds and entry.elapsed >= entry.seconds
    local raceSpent = lapSpent or (quotaSpent and (timeSpent or kj >= limit))
    local nearLine = quotaSpent and car.splinePosition > 0.5
        and (1 - car.splinePosition) * sim.trackLengthM < math.max(5, car.speedKmh / 18)
    local yellow = NO_BOOST_UNDER_YELLOW and ac.FlagType and sim.raceFlagType == ac.FlagType.Caution

    local blocked = lapSpent or timeSpent or nearLine or yellow or car.isInPitlane or car.isRetired
        or car.isRaceFinished or car.speedKmh < entry.speed or kj >= limit

    local state = raceSpent and 3 or ((lapSpent or timeSpent or kj >= limit) and 2 or 1)
    local secondsLeft = entry.seconds and math.max(0, entry.seconds - entry.elapsed) or nil
    publish(state, blocked, entry.laps - entry.used, secondsLeft, entry.speed)
end

script = script or {}
function script.update(dt)
    local ok, err = pcall(update, dt)
    if not ok and ac.warn then ac.warn('Corsair TTB server rules: ' .. tostring(err)) end
end
