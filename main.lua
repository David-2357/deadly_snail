-------------------------------------------------
-- Deadly Snail Mod
-------------------------------------------------
local mod = RegisterMod("Deadly_snail", 1)
local game = Game()

local PLAYER_SNAIL = Isaac.GetPlayerTypeByName("Snail", false)
local COLLECTIBLE_DEADLY_SNAIL = Isaac.GetItemIdByName("Snail")
local COSTUME_SNAIL_SHELL = Isaac.GetCostumeIdByPath("gfx/characters/costume_snail_shell.anm2")

local ENTITY_SNAIL = 4002
local VARIANT_SNAIL = 0
local SNAIL_DAMPING = 0.2
local SNAIL_ACCEL = 0.5
local WALL_MARGIN = 40

-- Hit-based speed scaling (resets each floor)
local SNAIL_SPEED_PER_HIT = 0.15 -- +15% per hit
local SNAIL_MAX_SPEED_MULT = 4.0 -- 400% max speed (20 hits)
local SNAIL_MAX_HITS = 20
local HIT_COOLDOWN_FRAMES = 30   -- 1.0s i-frame cooldown between hit boosts

-- Off-screen room travel timing (30 logic frames = 1 second)
local ROOM_TRAVEL_FRAMES = 165       -- ~5.5s for a normal 1x1 room at 1x speed
local LARGE_ROOM_TRAVEL_FRAMES = 240 -- ~8.0s for 2x1 / 1x2 / 2x2 / L rooms at 1x speed
local MIN_ESCAPE_TRAVEL_FRAMES = 30  -- ~1.0s minimum at 1x speed when escaping past the snail
local NORMAL_ROOM_WIDTH = 520

local playerHadSnail = {}
local playerHasShellCostume = {}
local playerHitCooldown = {}
local snailState = {
    roomIdx = nil,
    playerRoomIdx = nil,
    enteredFromRoomIdx = nil,
    lastPos = nil,
    lastPlayerPos = nil,
    travelTimer = 0,
    travelTotal = 0,
    needsFloorSpawn = true,
    hitCount = 0,
    surgeTimer = 0,
    pendingBrokenEdges = {},
    offGridLinks = {},
}

local hudState = {
    sprite = nil,
    font = nil,
    flashTimer = 0,
    popupTimer = 0,
    popupText = "+15%",
}

-------------------------------------------------
-- External Item Descriptions (EID) Support
-------------------------------------------------
if EID and COLLECTIBLE_DEADLY_SNAIL ~= -1 then
    EID:addCollectible(
        COLLECTIBLE_DEADLY_SNAIL,
        "Grants immortality against all regular damage#Every hit boosts the Deadly Snail's speed by +15% (up to 400%, resets each floor)#The unkillable Deadly Snail hunts you from room to room and breaks through doors#{{Warning}} Touching the Deadly Snail instantly kills you!",
        "Snail",
        "en_us"
    )
    EID:addCollectible(
        COLLECTIBLE_DEADLY_SNAIL,
        "Te hace inmortal frente a todo dano normal#Cada golpe aumenta la velocidad del Caracol Mortal un +15% (hasta 400%, se reinicia cada piso)#El Caracol Mortal te persigue de sala en sala y rompe puertas#{{Warning}} Si te toca, mueres al instante!",
        "Caracol",
        "spa"
    )
end

-------------------------------------------------
-- Helpers
-------------------------------------------------
local function resetFloorSnailState()
    snailState.roomIdx = nil
    snailState.playerRoomIdx = nil
    snailState.enteredFromRoomIdx = nil
    snailState.lastPos = nil
    snailState.lastPlayerPos = nil
    snailState.travelTimer = 0
    snailState.travelTotal = 0
    snailState.needsFloorSpawn = true
    snailState.hitCount = 0
    snailState.surgeTimer = 0
    snailState.pendingBrokenEdges = {}
    snailState.offGridLinks = {}
    hudState.flashTimer = 0
    hudState.popupTimer = 0
end

local function getSnailSpeedMultiplier()
    return math.min(SNAIL_MAX_SPEED_MULT, 1.0 + snailState.hitCount * SNAIL_SPEED_PER_HIT)
end

local function spawnRedEnergyBurst(pos, particleCount)
    for i = 1, particleCount do
        local angle = (i / particleCount) * math.pi * 2 + (math.random() - 0.5) * 0.4
        local speed = 1.8 + math.random() * 1.6
        local vel = Vector(math.cos(angle) * speed, math.sin(angle) * speed)
        local spark = Isaac.Spawn(
            EntityType.ENTITY_EFFECT,
            EffectVariant.DUST_CLOUD,
            0,
            pos,
            vel,
            nil
        ):ToEffect()
        if spark then
            spark.Color = Color(1.0, 0.25, 0.15, 0.65, 0.45, 0.05, 0.0)
            spark.SpriteScale = Vector(0.22, 0.22)
            spark.Timeout = 8
            spark.LifeSpan = 8
        end
    end
end

local function getSafeRoomIndex(idx)
    if not idx then
        return nil
    end
    local level = game:GetLevel()
    local desc = level:GetRoomByIdx(idx)
    if desc and desc.Data then
        return desc.SafeGridIndex
    end
    return idx
end

local function getEdgeKey(a, b)
    if a < b then
        return tostring(a) .. ":" .. tostring(b)
    end
    return tostring(b) .. ":" .. tostring(a)
end

local function markPendingBrokenEdge(a, b)
    if a and b and a ~= b then
        snailState.pendingBrokenEdges[getEdgeKey(a, b)] = true
    end
end

local function consumePendingBrokenEdge(a, b)
    if not a or not b or a == b then
        return false
    end
    local key = getEdgeKey(a, b)
    if snailState.pendingBrokenEdges[key] then
        snailState.pendingBrokenEdges[key] = nil
        return true
    end
    return false
end

local function isLargeRoomShape(shape)
    return shape == RoomShape.ROOMSHAPE_1x2
        or shape == RoomShape.ROOMSHAPE_2x1
        or shape == RoomShape.ROOMSHAPE_2x2
        or shape == RoomShape.ROOMSHAPE_LTL
        or shape == RoomShape.ROOMSHAPE_LTR
        or shape == RoomShape.ROOMSHAPE_LBL
        or shape == RoomShape.ROOMSHAPE_LBR
        or shape == RoomShape.ROOMSHAPE_IIV
        or shape == RoomShape.ROOMSHAPE_IIH
end

local function getRoomTravelFrames(roomIdx)
    local baseFrames = ROOM_TRAVEL_FRAMES
    if roomIdx then
        local desc = game:GetLevel():GetRoomByIdx(roomIdx)
        if desc and desc.Data and isLargeRoomShape(desc.Data.Shape) then
            baseFrames = LARGE_ROOM_TRAVEL_FRAMES
        end
    end
    return math.max(15, math.floor(baseFrames / getSnailSpeedMultiplier()))
end

local function computeExitTravelFrames(roomIdx, snailPos, exitPos)
    local fullDuration = getRoomTravelFrames(roomIdx)
    if not snailPos or not exitPos then
        return fullDuration
    end
    local dist = snailPos:Distance(exitPos)
    local ratio = math.min(1.0, dist / NORMAL_ROOM_WIDTH)
    local frames = math.floor(fullDuration * ratio)
    local minFrames = math.max(15, math.floor(MIN_ESCAPE_TRAVEL_FRAMES / getSnailSpeedMultiplier()))
    return math.max(minFrames, frames)
end

local function anyPlayerHasSnail()
    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            return true
        end
    end
    return false
end

local function getClosestSnailTarget(pos)
    local closestPlayer = nil
    local closestDist = math.huge

    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and not player:IsDead() and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            local dist = pos:Distance(player.Position)
            if dist < closestDist then
                closestDist = dist
                closestPlayer = player
            end
        end
    end

    return closestPlayer
end

local function getSafeSpawnPosition(referencePlayer)
    local room = game:GetRoom()
    local tl = room:GetTopLeftPos()
    local br = room:GetBottomRightPos()

    local candidates = {
        Vector(tl.X + WALL_MARGIN, tl.Y + WALL_MARGIN),
        Vector(br.X - WALL_MARGIN, tl.Y + WALL_MARGIN),
        Vector(tl.X + WALL_MARGIN, br.Y - WALL_MARGIN),
        Vector(br.X - WALL_MARGIN, br.Y - WALL_MARGIN),
    }

    local playerPos = referencePlayer and referencePlayer.Position or room:GetCenterPos()
    local bestPos = candidates[1]
    local bestDist = -1

    for _, pos in ipairs(candidates) do
        local clamped = room:GetClampedPosition(pos, WALL_MARGIN)
        local dist = clamped:Distance(playerPos)
        if dist > bestDist then
            bestDist = dist
            bestPos = clamped
        end
    end

    return bestPos
end

-------------------------------------------------
-- Floor Graph & Room-to-Room Pathfinding
-------------------------------------------------
local function canConnectHorizontal(shape)
    return shape ~= RoomShape.ROOMSHAPE_IV and shape ~= RoomShape.ROOMSHAPE_IIV
end

local function canConnectVertical(shape)
    return shape ~= RoomShape.ROOMSHAPE_IH and shape ~= RoomShape.ROOMSHAPE_IIH
end

local function getRoomAdjacency(currentRoomIdx)
    local level = game:GetLevel()
    local adj = {}
    local cellToRoom = {}
    local roomShape = {}

    local function addEdge(a, b)
        if not a or not b or a == b then
            return
        end
        if not adj[a] then adj[a] = {} end
        if not adj[b] then adj[b] = {} end
        adj[a][b] = true
        adj[b][a] = true
    end

    for gridIdx = 0, 168 do
        local desc = level:GetRoomByIdx(gridIdx)
        if desc and desc.Data and desc.SafeGridIndex >= 0 then
            cellToRoom[gridIdx] = desc.SafeGridIndex
            roomShape[desc.SafeGridIndex] = desc.Data.Shape
        end
    end

    for gridIdx, roomA in pairs(cellToRoom) do
        local x = gridIdx % 13
        local y = math.floor(gridIdx / 13)
        local shapeA = roomShape[roomA]

        if x < 12 then
            local roomB = cellToRoom[gridIdx + 1]
            if roomB and roomB ~= roomA and canConnectHorizontal(shapeA) and canConnectHorizontal(roomShape[roomB]) then
                addEdge(roomA, roomB)
            end
        end

        if y < 12 then
            local roomB = cellToRoom[gridIdx + 13]
            if roomB and roomB ~= roomA and canConnectVertical(shapeA) and canConnectVertical(roomShape[roomB]) then
                addEdge(roomA, roomB)
            end
        end
    end

    -- Include actual doors in the current room (handles Devil/Angel/Boss Rush/etc.)
    local room = game:GetRoom()
    for slot = 0, DoorSlot.NUM_DOOR_SLOTS - 1 do
        local door = room:GetDoor(slot)
        if door and door.TargetRoomIndex then
            local targetIdx = getSafeRoomIndex(door.TargetRoomIndex)
            if targetIdx then
                addEdge(currentRoomIdx, targetIdx)
                if currentRoomIdx < 0 and targetIdx >= 0 then
                    snailState.offGridLinks[currentRoomIdx] = targetIdx
                elseif targetIdx < 0 and currentRoomIdx >= 0 then
                    snailState.offGridLinks[targetIdx] = currentRoomIdx
                end
            end
        end
    end

    for offIdx, gridIdx in pairs(snailState.offGridLinks) do
        addEdge(offIdx, gridIdx)
    end

    return adj
end

local function findNextRoomOnPath(startIdx, targetIdx, currentRoomIdx)
    if not startIdx or not targetIdx or startIdx == targetIdx then
        return nil
    end

    local adj = getRoomAdjacency(currentRoomIdx)
    local queue = { startIdx }
    local head = 1
    local cameFrom = { [startIdx] = false }

    while head <= #queue do
        local curr = queue[head]
        head = head + 1

        if curr == targetIdx then
            local step = curr
            while cameFrom[step] and cameFrom[step] ~= startIdx do
                step = cameFrom[step]
            end
            return step
        end

        local neighbors = adj[curr]
        if neighbors then
            for nextIdx in pairs(neighbors) do
                if cameFrom[nextIdx] == nil then
                    cameFrom[nextIdx] = curr
                    queue[#queue + 1] = nextIdx
                end
            end
        end
    end

    return nil
end

-------------------------------------------------
-- Door Breaking
-------------------------------------------------
local function findDoorToRoom(targetRoomIdx)
    local room = game:GetRoom()
    local fallbackDoor = nil

    for slot = 0, DoorSlot.NUM_DOOR_SLOTS - 1 do
        local door = room:GetDoor(slot)
        if door then
            if not fallbackDoor then
                fallbackDoor = door
            end
            if door.TargetRoomIndex and getSafeRoomIndex(door.TargetRoomIndex) == targetRoomIdx then
                return door
            end
        end
    end

    return fallbackDoor
end

local function breakDoorOpen(door, spawnDebris)
    if not door then
        return
    end

    if not door:IsOpen() then
        local source = Isaac.GetPlayer(0)
        local blown = door:TryBlowOpen(true, source)
        if not blown or not door:IsOpen() then
            door:SetLocked(false)
            door:Open()
        end
    end

    if spawnDebris then
        for _ = 1, 6 do
            local angle = math.random() * math.pi * 2
            local speed = 1.5 + math.random() * 2.5
            local vel = Vector(math.cos(angle) * speed, math.sin(angle) * speed)
            Isaac.Spawn(
                EntityType.ENTITY_EFFECT,
                EffectVariant.ROCK_PARTICLE,
                0,
                door.Position,
                vel,
                nil
            )
        end
    end
end

local function applyBrokenDoorsInCurrentRoom(currentRoomIdx)
    local room = game:GetRoom()
    for slot = 0, DoorSlot.NUM_DOOR_SLOTS - 1 do
        local door = room:GetDoor(slot)
        if door and door.TargetRoomIndex then
            local targetIdx = getSafeRoomIndex(door.TargetRoomIndex)
            if consumePendingBrokenEdge(currentRoomIdx, targetIdx) then
                if not door:IsOpen() then
                    door:SetLocked(false)
                    door:Open()
                end
            end
        end
    end
end

local function getReentrySpawnPosition(referencePlayer)
    local room = game:GetRoom()
    local playerPos = referencePlayer and referencePlayer.Position or room:GetCenterPos()
    local pos = nil

    if snailState.lastPos then
        pos = room:GetClampedPosition(snailState.lastPos, WALL_MARGIN)
    elseif snailState.enteredFromRoomIdx then
        local door = findDoorToRoom(snailState.enteredFromRoomIdx)
        if door then
            local progress = 0.5
            if snailState.travelTotal > 0 then
                progress = math.max(0.0, math.min(1.0, 1.0 - (snailState.travelTimer / snailState.travelTotal)))
            end
            local center = room:GetCenterPos()
            local lerped = door.Position + (center - door.Position) * progress
            pos = room:GetClampedPosition(lerped, WALL_MARGIN)
        end
    end

    if not pos or pos:Distance(playerPos) < 80 then
        return getSafeSpawnPosition(referencePlayer)
    end

    return pos
end

-------------------------------------------------
-- Character & Floor Initialization
-------------------------------------------------
function mod:OnNewLevel()
    resetFloorSnailState()
end

mod:AddCallback(ModCallbacks.MC_POST_NEW_LEVEL, mod.OnNewLevel)

local function syncSnailShellCostume(player)
    if not player or COSTUME_SNAIL_SHELL == -1 then
        return
    end

    local seed = player.InitSeed
    local shouldHaveShell =
        player:GetPlayerType() == PLAYER_SNAIL
        and not player.CanFly
        and not player:HasCollectible(CollectibleType.COLLECTIBLE_TRANSCENDENCE)

    if shouldHaveShell and not playerHasShellCostume[seed] then
        player:AddNullCostume(COSTUME_SNAIL_SHELL)
        playerHasShellCostume[seed] = true
    elseif not shouldHaveShell and playerHasShellCostume[seed] then
        player:TryRemoveNullCostume(COSTUME_SNAIL_SHELL)
        playerHasShellCostume[seed] = false
    end
end

function mod:OnGameStart(isContinued)
    playerHadSnail = {}
    playerHasShellCostume = {}
    playerHitCooldown = {}

    if not isContinued then
        for i = 0, game:GetNumPlayers() - 1 do
            local player = Isaac.GetPlayer(i)
            if player and player:GetPlayerType() == PLAYER_SNAIL then
                if not player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
                    player:AddCollectible(COLLECTIBLE_DEADLY_SNAIL, 0, false)
                end
            end
        end
    end

    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player then
            syncSnailShellCostume(player)
            playerHadSnail[player.InitSeed] = player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL)
        end
    end

    if anyPlayerHasSnail() and snailState.roomIdx == nil then
        local currentRoomIdx = getSafeRoomIndex(game:GetLevel():GetCurrentRoomIndex())
        snailState.roomIdx = currentRoomIdx
        snailState.playerRoomIdx = currentRoomIdx
        snailState.needsFloorSpawn = false

        local target = getClosestSnailTarget(game:GetRoom():GetCenterPos())
        mod:SpawnSnailAtPosition(getSafeSpawnPosition(target))
    end
end

mod:AddCallback(ModCallbacks.MC_POST_GAME_STARTED, mod.OnGameStart)

-------------------------------------------------
-- Player Immortality & Snail Invulnerability
-------------------------------------------------
function mod:OnTakeDamage(entity, amount, flags, source, countdown)
    -- Make the Deadly Snail completely unkillable
    if entity.Type == ENTITY_SNAIL then
        return false
    end

    -- Deny regular damage for players carrying the Deadly Snail, converting hits into snail speed
    local player = entity:ToPlayer()
    if player and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
        if (flags & DamageFlag.DAMAGE_FAKE) == 0 then
            local seed = player.InitSeed
            local now = game:GetFrameCount()
            if not playerHitCooldown[seed] or now >= playerHitCooldown[seed] then
                playerHitCooldown[seed] = now + HIT_COOLDOWN_FRAMES
                player:SetMinDamageCooldown(HIT_COOLDOWN_FRAMES)

                -- Brief crimson hit flash + subtle red spark burst on player
                player:SetColor(Color(1.0, 0.3, 0.25, 1.0, 0.45, 0.05, 0.0), 12, 1, true, false)
                spawnRedEnergyBurst(player.Position, 5)

                local prevMult = getSnailSpeedMultiplier()
                local wasMax = snailState.hitCount >= SNAIL_MAX_HITS
                snailState.hitCount = math.min(SNAIL_MAX_HITS, snailState.hitCount + 1)
                local newMult = getSnailSpeedMultiplier()

                -- Immediately tighten remaining off-screen travel time proportionally
                if snailState.travelTimer > 0 and newMult > prevMult then
                    snailState.travelTimer = math.max(10, math.floor(snailState.travelTimer * (prevMult / newMult)))
                end

                -- HUD pop/flash + floating +15% indicator
                hudState.flashTimer = 24
                hudState.popupTimer = 36
                hudState.popupText = wasMax and "MAX!" or "+15%"

                -- Snail surge burst when in the same room
                snailState.surgeTimer = 18
                local snails = Isaac.FindByType(ENTITY_SNAIL, VARIANT_SNAIL, -1, false, false)
                for _, snail in ipairs(snails) do
                    spawnRedEnergyBurst(snail.Position, 5)
                end
            end
        end
        return false
    end
end

mod:AddCallback(ModCallbacks.MC_ENTITY_TAKE_DMG, mod.OnTakeDamage)

-------------------------------------------------
-- Snail Spawning & Room-to-Room Pursuit
-------------------------------------------------
function mod:SpawnSnailAtPosition(pos)
    -- Prevent duplicate snails in the same room
    local existing = Isaac.FindByType(ENTITY_SNAIL, VARIANT_SNAIL, -1, false, false)
    if #existing > 0 then
        return
    end

    local entity = Isaac.Spawn(
        ENTITY_SNAIL,
        VARIANT_SNAIL,
        0,
        pos,
        Vector.Zero,
        nil
    )

    if not entity then
        return
    end

    -- Unkillable, non-blocking, and never locks room doors
    entity:AddEntityFlags(
        EntityFlag.FLAG_FRIENDLY
        | EntityFlag.FLAG_NO_TARGET
        | EntityFlag.FLAG_NO_KNOCKBACK
        | EntityFlag.FLAG_NO_PHYSICS_KNOCKBACK
        | EntityFlag.FLAG_NO_STATUS_EFFECTS
        | EntityFlag.FLAG_DONT_COUNT_BOSS_HP
    )
    entity.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
    snailState.lastPos = entity.Position
end

function mod:SpawnSnailAtDoor(fromRoomIdx)
    local room = game:GetRoom()
    local door = findDoorToRoom(fromRoomIdx)

    if door then
        breakDoorOpen(door, true)
        local toCenter = room:GetCenterPos() - door.Position
        local spawnPos = door.Position
        if toCenter:Length() > 1 then
            spawnPos = door.Position + toCenter:Normalized() * 24
        end
        mod:SpawnSnailAtPosition(spawnPos)
    else
        local target = getClosestSnailTarget(room:GetCenterPos())
        mod:SpawnSnailAtPosition(getSafeSpawnPosition(target))
    end
end

function mod:OnPlayerUpdate(player)
    syncSnailShellCostume(player)

    local hasSnail = player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL)
    local seed = player.InitSeed

    if hasSnail and not playerHadSnail[seed] then
        if snailState.roomIdx == nil then
            local currentRoomIdx = getSafeRoomIndex(game:GetLevel():GetCurrentRoomIndex())
            snailState.roomIdx = currentRoomIdx
            snailState.playerRoomIdx = currentRoomIdx
            snailState.needsFloorSpawn = false
            mod:SpawnSnailAtPosition(getSafeSpawnPosition(player))
        end
    end
    playerHadSnail[seed] = hasSnail

    if not hasSnail or player:IsDead() then
        return
    end

    local totalHealth =
        player:GetHearts() +
        player:GetSoulHearts() +
        player:GetBoneHearts() +
        player:GetRottenHearts()

    if totalHealth == 0 then
        player:AddMaxHearts(2, false)
        player:AddHearts(2)
    end
end

mod:AddCallback(ModCallbacks.MC_POST_PEFFECT_UPDATE, mod.OnPlayerUpdate)

function mod:OnNewRoom()
    if not anyPlayerHasSnail() then
        return
    end

    local level = game:GetLevel()
    local currentRoomIdx = getSafeRoomIndex(level:GetCurrentRoomIndex())

    applyBrokenDoorsInCurrentRoom(currentRoomIdx)

    if snailState.needsFloorSpawn or snailState.roomIdx == nil then
        snailState.roomIdx = currentRoomIdx
        snailState.playerRoomIdx = currentRoomIdx
        snailState.enteredFromRoomIdx = nil
        snailState.lastPos = nil
        snailState.travelTimer = 0
        snailState.travelTotal = 0
        snailState.needsFloorSpawn = false

        local target = getClosestSnailTarget(game:GetRoom():GetCenterPos())
        mod:SpawnSnailAtPosition(getSafeSpawnPosition(target))
        return
    end

    local prevPlayerRoomIdx = snailState.playerRoomIdx
    snailState.playerRoomIdx = currentRoomIdx

    if snailState.roomIdx == currentRoomIdx then
        local target = getClosestSnailTarget(game:GetRoom():GetCenterPos())
        local spawnPos = getReentrySpawnPosition(target)
        snailState.travelTimer = 0
        snailState.travelTotal = 0
        mod:SpawnSnailAtPosition(spawnPos)
    else
        if prevPlayerRoomIdx == snailState.roomIdx then
            local duration = computeExitTravelFrames(snailState.roomIdx, snailState.lastPos, snailState.lastPlayerPos)
            snailState.travelTimer = duration
            snailState.travelTotal = duration
        elseif snailState.travelTimer <= 0 then
            local duration = getRoomTravelFrames(snailState.roomIdx)
            snailState.travelTimer = duration
            snailState.travelTotal = duration
        end
    end
end

mod:AddCallback(ModCallbacks.MC_POST_NEW_ROOM, mod.OnNewRoom)

function mod:OnUpdate()
    if hudState.flashTimer > 0 then
        hudState.flashTimer = hudState.flashTimer - 1
    end
    if hudState.popupTimer > 0 then
        hudState.popupTimer = hudState.popupTimer - 1
    end
    if snailState.surgeTimer > 0 then
        snailState.surgeTimer = snailState.surgeTimer - 1
    end

    if not anyPlayerHasSnail() or snailState.roomIdx == nil then
        return
    end

    local currentRoomIdx = getSafeRoomIndex(game:GetLevel():GetCurrentRoomIndex())

    if snailState.roomIdx == currentRoomIdx then
        local target = getClosestSnailTarget(game:GetRoom():GetCenterPos())
        if target then
            snailState.lastPlayerPos = target.Position
        end
        return
    end

    if snailState.travelTimer > 0 then
        snailState.travelTimer = snailState.travelTimer - 1
        return
    end

    local nextRoomIdx = findNextRoomOnPath(snailState.roomIdx, currentRoomIdx, currentRoomIdx)
    if not nextRoomIdx then
        snailState.travelTimer = 30
        return
    end

    local prevRoomIdx = snailState.roomIdx
    snailState.roomIdx = nextRoomIdx
    snailState.enteredFromRoomIdx = prevRoomIdx
    snailState.lastPos = nil

    if nextRoomIdx == currentRoomIdx then
        consumePendingBrokenEdge(prevRoomIdx, nextRoomIdx)
        snailState.travelTimer = 0
        snailState.travelTotal = 0
        mod:SpawnSnailAtDoor(prevRoomIdx)
    else
        markPendingBrokenEdge(prevRoomIdx, nextRoomIdx)
        local duration = getRoomTravelFrames(nextRoomIdx)
        snailState.travelTimer = duration
        snailState.travelTotal = duration
    end
end

mod:AddCallback(ModCallbacks.MC_POST_UPDATE, mod.OnUpdate)

-------------------------------------------------
-- Snail AI
-------------------------------------------------
function mod:SnailUpdate(npc)
    -- Keep collision disabled in case any effect resets it
    if npc.EntityCollisionClass ~= EntityCollisionClass.ENTCOLL_NONE then
        npc.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
    end

    snailState.lastPos = npc.Position

    local target = getClosestSnailTarget(npc.Position)
    if not target then
        npc.Velocity = Vector.Zero
        return
    end

    local dir = target.Position - npc.Position
    if dir:Length() > 1 then
        dir = dir:Normalized()
    else
        dir = Vector.Zero
    end

    local speedMult = getSnailSpeedMultiplier()
    npc.Velocity = npc.Velocity * SNAIL_DAMPING + dir * (SNAIL_ACCEL * speedMult)

    local sprite = npc:GetSprite()
    sprite.FlipX = target.Position.X < npc.Position.X
    sprite.PlaybackSpeed = math.min(2.5, 0.75 + speedMult * 0.35)

    -- Visual indicator when at top speed (400%) or during a hit surge
    if speedMult >= SNAIL_MAX_SPEED_MULT then
        if not sprite:IsPlaying("Enraged") then
            sprite:Play("Enraged", true)
        end

        local pulse = 0.15 * (0.5 + 0.5 * math.sin(npc.FrameCount * 0.35))
        npc.Color = Color(1.0, 0.35 + pulse, 0.25 + pulse, 1.0, 0.35 + pulse, 0.05, 0.0)

        if npc.FrameCount % 7 == 0 then
            local trailOffset = Vector(math.random(-4, 4), math.random(-2, 2))
            local trailVel = -npc.Velocity * 0.1
            local effect = Isaac.Spawn(
                EntityType.ENTITY_EFFECT,
                EffectVariant.DUST_CLOUD,
                0,
                npc.Position + trailOffset,
                trailVel,
                npc
            ):ToEffect()
            if effect then
                effect.Color = Color(1.0, 0.25, 0.15, 0.55, 0.4, 0.05, 0.0)
                effect.SpriteScale = Vector(0.18, 0.18)
                effect.Timeout = 7
                effect.LifeSpan = 7
            end
        end
    elseif snailState.surgeTimer > 0 then
        if not sprite:IsPlaying("Enraged") then
            sprite:Play("Enraged", true)
        end
        local intensity = snailState.surgeTimer / 20.0
        npc.Color = Color(1.0, 1.0 - 0.7 * intensity, 1.0 - 0.8 * intensity, 1.0, 0.65 * intensity, 0.08 * intensity, 0.0)
    else
        if not sprite:IsPlaying("Idle") then
            sprite:Play("Idle", true)
        end
        npc.Color = Color.Default
    end

    -- Instant kill on contact with any player carrying the Deadly Snail
    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and not player:IsDead() and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            local distance = player.Position:Distance(npc.Position)
            if distance <= player.Size + npc.Size then
                player:Kill()
            end
        end
    end
end

mod:AddCallback(ModCallbacks.MC_NPC_UPDATE, mod.SnailUpdate, ENTITY_SNAIL)

-------------------------------------------------
-- Snail Speed % HUD (Replaces Top-Left Hearts)
-------------------------------------------------
local function ensureHudAssets()
    if not hudState.sprite then
        hudState.sprite = Sprite()
        hudState.sprite:Load("gfx/ui/hud_snail_speed.anm2", true)
    end
    if not hudState.font then
        hudState.font = Font()
        hudState.font:Load("font/pftempestasevencondensed.fnt")
    end
end

local HUD_RENDER_CALLBACK = ModCallbacks.MC_HUD_RENDER or ModCallbacks.MC_POST_RENDER
local CAN_COVER_HEARTS = (ModCallbacks.MC_HUD_RENDER ~= nil)

local function getPlayerHeartSlotCount(player)
    if not player then
        return 3
    end
    local redContainers = math.ceil(player:GetMaxHearts() / 2)
    local soulContainers = math.ceil(player:GetSoulHearts() / 2)
    local boneContainers = player:GetBoneHearts()
    local brokenContainers = player:GetBrokenHearts()
    return math.max(1, redContainers + soulContainers + boneContainers + brokenContainers)
end

function mod:OnRenderHUD()
    if not anyPlayerHasSnail() then
        return
    end

    local hud = game:GetHUD()
    if hud and not hud:IsVisible() then
        return
    end

    ensureHudAssets()

    local offsetX = (Options.HUDOffset or 0) * 20
    local offsetY = (Options.HUDOffset or 0) * 12
    local x
    local y = 10 + offsetY

    if CAN_COVER_HEARTS then
        -- Draws above vanilla HUD, cleanly covering the heart bar
        x = 46 + offsetX
    else
        -- Vanilla MC_POST_RENDER draws behind HUD hearts; place cleanly beside the hearts so they never overlap
        local p0 = Isaac.GetPlayer(0)
        local heartCols = math.min(6, getPlayerHeartSlotCount(p0))
        x = 50 + offsetX + heartCols * 12 + 4
    end

    local speedMult = getSnailSpeedMultiplier()
    local speedPct = math.floor(speedMult * 100 + 0.5)
    local fillRatio = math.max(0.0, math.min(1.0, (speedMult - 1.0) / (SNAIL_MAX_SPEED_MULT - 1.0)))
    local isMax = speedMult >= SNAIL_MAX_SPEED_MULT
    local flashFrac = hudState.flashTimer / 24.0

    local spr = hudState.sprite

    -- 1. Opaque HUD panel covering vanilla hearts (brief warm flash on hit)
    spr:SetFrame("Panel", 0)
    spr.Scale = Vector(1.0, 1.0)
    if flashFrac > 0 then
        spr.Color = Color(1.0, 1.0 - 0.25 * flashFrac, 1.0 - 0.3 * flashFrac, 1.0, 0.35 * flashFrac, 0.04 * flashFrac, 0.0)
    else
        spr.Color = Color.Default
    end
    spr:Render(Vector(x, y), Vector.Zero, Vector.Zero)

    -- 2. Snail icon (pops slightly and turns red-eyed on hit or at max speed)
    local iconAnim = (isMax or flashFrac > 0) and "IconEnraged" or "IconNormal"
    local iconPop = 1.0 + 0.15 * flashFrac
    spr:SetFrame(iconAnim, 0)
    spr.Scale = Vector(iconPop, iconPop)
    spr.Color = Color.Default
    spr:Render(Vector(x + 4, y + 4), Vector.Zero, Vector.Zero)

    -- 3. Horizontal fill bar (gold -> orange -> pulsing fiery red at max)
    if fillRatio > 0 then
        spr:SetFrame("BarFill", 0)
        spr.Scale = Vector(fillRatio, 1.0)
        if isMax then
            local pulse = 0.2 * (0.5 + 0.5 * math.sin(game:GetFrameCount() * 0.35))
            spr.Color = Color(1.0, 0.25 + pulse, 0.15, 1.0, 0.35 + pulse, 0.05, 0.0)
        else
            local g = 0.82 - 0.55 * fillRatio
            local b = 0.25 * (1.0 - fillRatio)
            spr.Color = Color(1.0, g, b, 1.0, 0.15 * flashFrac, 0, 0)
        end
        spr:Render(Vector(x + 28, y + 17), Vector.Zero, Vector.Zero)
    end

    -- 4. Speed % text
    local label = isMax and (tostring(speedPct) .. "% MAX") or (tostring(speedPct) .. "%")
    local textColor
    if flashFrac > 0 then
        textColor = KColor(1.0, 0.55 + 0.45 * (1 - flashFrac), 0.45, 1.0)
    elseif isMax then
        textColor = KColor(1.0, 0.3, 0.2, 1.0)
    elseif fillRatio > 0.5 then
        textColor = KColor(1.0, 0.65, 0.25, 1.0)
    else
        textColor = KColor(0.98, 0.92, 0.72, 1.0)
    end
    hudState.font:DrawString(label, x + 28, y + 2, textColor, 0, false)

    -- 5. Floating "+15%" popup on hit
    if hudState.popupTimer > 0 then
        local t = 1.0 - (hudState.popupTimer / 36.0)
        local alpha = math.max(0.0, math.min(1.0, 1.3 - t * 1.3))
        local popY = y + 2 - t * 8
        local popColor = KColor(1.0, 0.32, 0.22, alpha)
        hudState.font:DrawString(hudState.popupText, x + 76, popY, popColor, 0, false)
    end
end

mod:AddCallback(HUD_RENDER_CALLBACK, mod.OnRenderHUD)
