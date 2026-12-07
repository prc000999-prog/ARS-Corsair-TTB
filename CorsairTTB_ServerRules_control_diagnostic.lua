-- Corsair Racing TTB - Server Rules 1.0-dev (CSP online script)
-- Load this file through the server's CSP Extra Options using a named SCRIPT
-- section. The SCRIPT_... notation in the instructions is a pattern: replace
-- the ellipsis with a unique script name, for example:
--
-- [SCRIPT_CorsairTTB]
-- SCRIPT = 'https://raw.githubusercontent.com/prc000999-prog/ARS-Corsair-TTB/refs/heads/main/CorsairTTB_ServerRules.lua'
--
-- Do not enter [SCRIPT_...] literally. Keep the section name and SCRIPT URL
-- in the server's CSP Extra Options; they are not Lua statements.
--
-- The server sends this script to every player who joins, so the BTCC boost
-- allocation is applied to every car and nobody can opt out. It only limits
-- each player's own car: it never adds power and never touches other cars.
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

-- -------------------------------------------------------------------------

-- Status for the Corsair Racing HUD app, if the player has it installed.
local status
pcall(function()
    status = ac.connect({
        ac.StructItem.key('CorsairTTB_server_v1'),
        alive = ac.StructItem.int32(),
        grid = ac.StructItem.int16(),
        laps = ac.StructItem.int16(),      -- boost laps left (-1 unknown)
        seconds = ac.StructItem.int16(),   -- tenths of a second left this lap (-1 none)
        state = ac.StructItem.int16(),     -- 1 ready 2 lap spent 3 race spent 4 locked 5 no TTB 6 waiting 7 enforcement unavailable
        minSpeed = ac.StructItem.int16(),
    }, false, ac.SharedNamespace.Shared)
end)

local function iniNumber(file, section, key)
    local ok, v = pcall(function() return ac.INIConfig.carData(0, file):get(section, key, 0) end)
    return ok and type(v) == 'number' and v or 0
end
local function iniString(file, section, key)
    local ok, v = pcall(function() return ac.INIConfig.carData(0, file):get(section, key, '') end)
    return ok and type(v) == 'string' and v:lower() or ''
end

-- Same TTB test as the Corsair Racing app.
local function ttbLimit()
    local curve = iniString('ers.ini', 'KINETIC', 'TORQUE_CURVE')
    if curve ~= 'ttb_torque.lut' and curve ~= 'hems_torque.lut' then return 0 end
    if iniNumber('ers.ini', 'KINETIC', 'DEFAULT_CONTROLLER') ~= 0 then return 0 end
    local name = iniString('ctrl_ers_1.ini', 'HEADER', 'NAME')
    if name ~= 'ttb in use' and name ~= 'hems in use' then return 0 end
    return iniNumber('ers.ini', 'KINETIC', 'MAX_KJ_PER_LAP')
end

local limit, gridPos, entry
local beat = 0
local controlOK = false
local controlErrorReported = false

-- Apply the control override explicitly and report failure.
-- A missing/failed override must never be silently treated as enforcement.
local function setKers(blocked)
    local override = ac and ac.overrideCarControls
    if type(override) ~= 'function' then
        controlOK = false
        if not controlErrorReported then
            controlErrorReported = true
            if ac and ac.warn then
                ac.warn('Corsair TTB: ac.overrideCarControls is unavailable; boost restrictions CANNOT be enforced.')
            end
        end
        return false
    end

    local want = blocked and 'Disable' or 'Skip'
    local ok, controls = pcall(override, 0)
    if not ok or not controls then
        controlOK = false
        if not controlErrorReported then
            controlErrorReported = true
            if ac and ac.warn then
                ac.warn('Corsair TTB: control override failed (' .. tostring(controls) .. '); boost restrictions CANNOT be enforced.')
            end
        end
        return false
    end

    local flagValue = ac.CarControlsInput and ac.CarControlsInput.Flag
        and ac.CarControlsInput.Flag[want]
    if flagValue == nil then
        controlOK = false
        if not controlErrorReported then
            controlErrorReported = true
            if ac and ac.warn then
                ac.warn('Corsair TTB: CarControlsInput.Flag.' .. want .. ' is unavailable; boost restrictions CANNOT be enforced.')
            end
        end
        return false
    end

    local assigned, assignError = pcall(function()
        controls.kers = flagValue
    end)
    if not assigned then
        controlOK = false
        if not controlErrorReported then
            controlErrorReported = true
            if ac and ac.warn then
                ac.warn('Corsair TTB: could not apply KERS control override (' .. tostring(assignError) .. ').')
            end
        end
        return false
    end

    controlOK = true
    return true
end

local function reset()
    setKers(false)
    limit, gridPos, entry = nil, nil, nil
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

local function publish(state, laps, seconds, minSpeed)
    if not status then return end
    beat = beat % 2000000000 + 1
    status.alive, status.state = beat, state
    status.grid = gridPos or -1
    status.laps = laps or -1
    status.seconds = seconds and math.floor(seconds * 10 + 0.5) or -1
    status.minSpeed = minSpeed or 0
end

local function update(dt)
    local sim = ac.getSim()
    local car = ac.getCar(0)
    if not car or sim.isReplayActive then return end
    if limit == nil then limit = ttbLimit() end
    if limit <= 0 then setKers(false) publish(5) return end

    if NO_BOOST_IN_QUALIFYING and sim.raceSessionType == ac.SessionType.Qualify then
        setKers(true) publish(controlOK and 4 or 7) return
    end
    if sim.raceSessionType ~= ac.SessionType.Race or sim.isSessionFinished then
        setKers(false) publish(controlOK and 6 or 7) return
    end
    if not sim.isSessionStarted then
        gridPos = ownGridPosition() or gridPos
        setKers(false) publish(controlOK and 6 or 7) return
    end
    gridPos = gridPos or ownGridPosition()
    if not gridPos then setKers(false) publish(controlOK and 6 or 7) return end

    if not entry then
        local rule = RULES[math.min(gridPos, #RULES)]
        entry = { laps = rule.laps, speed = rule.speed, seconds = rule.seconds >= 0 and rule.seconds or nil,
            used = 0, elapsed = 0, previous = 0 }
    end

    local lap, kj = car.lapCount, car.kersCurrentKJ or 0
    if entry.seconds then
        if entry.timingLap ~= lap then entry.timingLap, entry.elapsed, entry.previous = lap, 0, 0 end
        if kj > entry.previous then entry.elapsed = entry.elapsed + dt end
        entry.previous = kj
    end
    if entry.boostLap ~= lap and kj > 0 and entry.used < entry.laps then
        entry.boostLap, entry.used = lap, entry.used + 1
    end

    local quotaSpent = entry.used >= entry.laps
    local lapSpent = quotaSpent and entry.boostLap ~= lap
    local timeSpent = entry.seconds and entry.elapsed >= entry.seconds
    local raceSpent = lapSpent or (quotaSpent and (timeSpent or kj >= limit))
    local nearLine = quotaSpent and car.splinePosition > 0.5
        and (1 - car.splinePosition) * sim.trackLengthM < math.max(5, car.speedKmh / 18)
    local yellow = NO_BOOST_UNDER_YELLOW and ac.FlagType and sim.raceFlagType == ac.FlagType.Caution

    setKers(lapSpent or timeSpent or nearLine or yellow or car.isInPitlane or car.isRetired
        or car.isRaceFinished or car.speedKmh < entry.speed or kj >= limit)

    local state = raceSpent and 3 or ((lapSpent or timeSpent) and 2 or 1)
    if not controlOK then state = 7 end
    local secondsLeft = entry.seconds and math.max(0, entry.seconds - entry.elapsed) or nil
    publish(state, entry.laps - entry.used, secondsLeft, entry.speed)
end

script = script or {}
function script.update(dt)
    local ok, err = pcall(update, dt)
    if not ok and ac.warn then ac.warn('Corsair TTB server rules: ' .. tostring(err)) end
end
