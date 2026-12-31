-------------------------------------------------
-- Deadly Snail Mod
-------------------------------------------------
local mod = RegisterMod("Deadly_snail", 1)
local game = Game()

local PLAYER_SNAIL = Isaac.GetPlayerTypeByName("Snail", false)
local COLLECTIBLE_DEADLY_SNAIL = Isaac.GetItemIdByName("Snail")
local COSTUME_SNAIL_SHELL = Isaac.GetCostumeIdByPath("gfx/characters/costume_snail_shell.anm2")
local COSTUME_SNAIL_ANTENNAE = Isaac.GetCostumeIdByPath("gfx/characters/costume_snail_antennae.anm2")

local ENTITY_SNAIL = 4002
local VARIANT_SNAIL = 0
local SNAIL_DAMPING = 0.2
local SNAIL_ACCEL = 0.5
local SNAIL_KILL_HITBOX_BONUS = 5 -- Slight extra contact radius against players
local WALL_MARGIN = 40

-- Hit-based speed scaling (resets each floor)
local SNAIL_SPEED_PER_HIT = 0.15 -- +15% per half-heart of damage
local SNAIL_MAX_SPEED_MULT = 4.0 -- 400% default max speed (increased permanently by Devil Pacts)
local HIT_COOLDOWN_FRAMES = 30   -- 1.0s i-frame cooldown between hit boosts

-- Off-screen room travel timing (30 logic frames = 1 second)
local ROOM_TRAVEL_FRAMES = 165       -- ~5.5s for a normal 1x1 room at 1x speed
local LARGE_ROOM_TRAVEL_FRAMES = 240 -- ~8.0s for 2x1 / 1x2 / 2x2 / L rooms at 1x speed
local MIN_ESCAPE_TRAVEL_FRAMES = 30  -- ~1.0s minimum at 1x speed when escaping past the snail
local NORMAL_ROOM_WIDTH = 520

local playerHadSnail = {}
local playerHasShellCostume = {}
local playerHasAntennaeCostume = {}
local playerHitCooldown = {}
local playerTookHitInRoom = {}
local snailPactPedestals = {}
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
    bonusBaseSpeed = 0.0,
    bonusMaxSpeed = 0.0,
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
        "Grants immortality against all regular damage#Damage you would take boosts the Deadly Snail's speed (+15% per half-heart, +30% per full heart, resets each floor)#Devil Deals are free in hearts, but permanently raise the snail's initial & max speed#{{Warning}} Touching the Deadly Snail instantly kills you!",
        "Snail",
        "en_us"
    )
    EID:addCollectible(
        COLLECTIBLE_DEADLY_SNAIL,
        "Te hace inmortal frente a todo dano normal#El dano que recibirias acelera al Caracol Mortal (+15% por medio corazon, +30% por corazon entero, se reinicia cada piso)#Los Pactos del Diablo no cuestan corazones, pero aumentan permanentemente la velocidad inicial y maxima del caracol#{{Warning}} Si te toca, mueres al instante!",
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
    snailPactPedestals = {}
    hudState.flashTimer = 0
    hudState.popupTimer = 0
end

local function getSnailBaseSpeed()
    return 1.0 + snailState.bonusBaseSpeed
end

local function getSnailMaxSpeed()
    return math.max(getSnailBaseSpeed() + SNAIL_SPEED_PER_HIT, SNAIL_MAX_SPEED_MULT + snailState.bonusMaxSpeed)
end

local function getSnailSpeedMultiplier()
    return math.min(getSnailMaxSpeed(), getSnailBaseSpeed() + snailState.hitCount * SNAIL_SPEED_PER_HIT)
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

local function anyLivingPlayerHasSnail()
    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and not player:IsDead() and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            return true
        end
    end
    return false
end

local function anyLivingPlayerExists()
    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and not player:IsDead() then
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
        local clamped = room:FindFreeTilePosition(room:GetClampedPosition(pos, WALL_MARGIN), 80)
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
    if not player then
        return
    end

    local seed = player.InitSeed
    local isSnailChar = (player:GetPlayerType() == PLAYER_SNAIL)

    if COSTUME_SNAIL_ANTENNAE ~= -1 then
        if isSnailChar and not playerHasAntennaeCostume[seed] then
            player:AddNullCostume(COSTUME_SNAIL_ANTENNAE)
            playerHasAntennaeCostume[seed] = true
        elseif not isSnailChar and playerHasAntennaeCostume[seed] then
            player:TryRemoveNullCostume(COSTUME_SNAIL_ANTENNAE)
            playerHasAntennaeCostume[seed] = false
        end
    end

    if COSTUME_SNAIL_SHELL ~= -1 then
        local shouldHaveShell =
            isSnailChar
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
end

local function configureSnailEntity(entity)
    if not entity then
        return
    end
    entity:AddEntityFlags(
        EntityFlag.FLAG_FRIENDLY
        | EntityFlag.FLAG_NO_TARGET
        | EntityFlag.FLAG_NO_KNOCKBACK
        | EntityFlag.FLAG_NO_PHYSICS_KNOCKBACK
        | EntityFlag.FLAG_NO_STATUS_EFFECTS
        | EntityFlag.FLAG_DONT_COUNT_BOSS_HP
    )
    entity.EntityCollisionClass = EntityCollisionClass.ENTCOLL_ALL
    entity.GridCollisionClass = EntityGridCollisionClass.GRIDCOLL_GROUND
end

local function deduplicateSnails()
    local existing = Isaac.FindByType(ENTITY_SNAIL, VARIANT_SNAIL, -1, false, false)
    if #existing <= 1 then
        if #existing == 1 then
            configureSnailEntity(existing[1])
            return existing[1]
        end
        return nil
    end

    -- Keep only a single snail (the first/oldest one) and remove any duplicates
    local keeper = existing[1]
    for i = 2, #existing do
        if existing[i].InitSeed < keeper.InitSeed then
            keeper = existing[i]
        end
    end
    for _, snail in ipairs(existing) do
        if snail.InitSeed ~= keeper.InitSeed then
            snail:Remove()
        end
    end
    configureSnailEntity(keeper)
    return keeper
end

function mod:OnPlayerInit(player)
    if not player then
        return
    end

    -- Handle mid-run co-op drop-in players joining as Snail
    if game:GetFrameCount() > 0 and player:GetPlayerType() == PLAYER_SNAIL then
        if not player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            player:AddCollectible(COLLECTIBLE_DEADLY_SNAIL, 0, false)
        end
        syncSnailShellCostume(player)
        playerHadSnail[player.InitSeed] = true
    end
end

mod:AddCallback(ModCallbacks.MC_POST_PLAYER_INIT, mod.OnPlayerInit)

function mod:OnGameStart(isContinued)
    playerHadSnail = {}
    playerHasShellCostume = {}
    playerHasAntennaeCostume = {}
    playerHitCooldown = {}
    playerTookHitInRoom = {}
    snailPactPedestals = {}

    if not isContinued then
        snailState.bonusBaseSpeed = 0.0
        snailState.bonusMaxSpeed = 0.0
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

    if anyPlayerHasSnail() then
        local currentRoomIdx = getSafeRoomIndex(game:GetLevel():GetCurrentRoomIndex())
        local existingSnail = deduplicateSnails()
        if existingSnail then
            snailState.roomIdx = currentRoomIdx
            snailState.playerRoomIdx = currentRoomIdx
            snailState.needsFloorSpawn = false
            snailState.lastPos = existingSnail.Position
        elseif snailState.roomIdx == nil then
            snailState.roomIdx = currentRoomIdx
            snailState.playerRoomIdx = currentRoomIdx
            snailState.needsFloorSpawn = false

            local target = getClosestSnailTarget(game:GetRoom():GetCenterPos())
            mod:SpawnSnailAtPosition(getSafeSpawnPosition(target))
        end
    end
end

mod:AddCallback(ModCallbacks.MC_POST_GAME_STARTED, mod.OnGameStart)

-------------------------------------------------
-- Player Immortality & Snail Invulnerability
-------------------------------------------------
local function getEffectiveHalfHeartDamage(player, amount)
    local halfHearts = math.max(1, math.floor((amount or 1) + 0.5))
    if halfHearts <= 1 or not player then
        return halfHearts
    end

    local effects = player:GetEffects()
    local hasWaferEffect =
        player:HasCollectible(CollectibleType.COLLECTIBLE_WAFER)
        or (effects and effects:HasCollectibleEffect(CollectibleType.COLLECTIBLE_WAFER))
        or (player:HasCollectible(CollectibleType.COLLECTIBLE_CANCER) and playerTookHitInRoom[player.InitSeed])

    if hasWaferEffect then
        return 1
    end

    return halfHearts
end

function mod:OnTakeDamage(entity, amount, flags, source, countdown)
    -- Make the Deadly Snail completely unkillable
    if entity.Type == ENTITY_SNAIL then
        return false
    end

    -- Deny regular damage for players carrying the Deadly Snail, converting damage into snail speed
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

                local halfHearts = getEffectiveHalfHeartDamage(player, amount)
                playerTookHitInRoom[seed] = true

                local prevMult = getSnailSpeedMultiplier()
                local maxMult = getSnailMaxSpeed()
                local wasMax = prevMult >= (maxMult - 0.001)
                local maxHits = math.ceil((maxMult - getSnailBaseSpeed()) / SNAIL_SPEED_PER_HIT)
                snailState.hitCount = math.min(maxHits, snailState.hitCount + halfHearts)
                local newMult = getSnailSpeedMultiplier()

                -- Immediately tighten remaining off-screen travel time proportionally
                if snailState.travelTimer > 0 and newMult > prevMult then
                    snailState.travelTimer = math.max(10, math.floor(snailState.travelTimer * (prevMult / newMult)))
                end

                -- HUD pop/flash + floating +15% / +30% indicator
                hudState.flashTimer = 24
                hudState.popupTimer = 36
                hudState.popupText = wasMax and "MAX!" or string.format("+%d%%", halfHearts * 15)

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

    local room = game:GetRoom()
    local safePos = room:FindFreeTilePosition(pos, 60)

    local entity = Isaac.Spawn(
        ENTITY_SNAIL,
        VARIANT_SNAIL,
        0,
        safePos,
        Vector.Zero,
        nil
    )

    if not entity then
        return
    end

    configureSnailEntity(entity)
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
    playerTookHitInRoom = {}

    if not anyLivingPlayerHasSnail() then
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

    if not anyLivingPlayerHasSnail() or snailState.roomIdx == nil then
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
local function isWalkableLineClear(room, fromPos, toPos)
    local delta = toPos - fromPos
    local dist = delta:Length()
    if dist <= 16 then
        return true
    end

    local dir = delta / dist
    local perp = Vector(-dir.Y, dir.X) * 9
    local stepSize = 18
    local steps = math.floor(dist / stepSize)

    for i = 1, steps do
        local p = fromPos + dir * (i * stepSize)
        if room:GetGridCollisionAtPos(p) ~= GridCollisionClass.COLLISION_NONE
            or room:GetGridCollisionAtPos(p + perp) ~= GridCollisionClass.COLLISION_NONE
            or room:GetGridCollisionAtPos(p - perp) ~= GridCollisionClass.COLLISION_NONE
        then
            return false
        end
    end

    return true
end

function mod:SnailUpdate(npc)
    -- Ensure only 1 Deadly Snail can ever exist in a room (e.g. after Save & Continue)
    local keeper = deduplicateSnails()
    if keeper and keeper.InitSeed ~= npc.InitSeed then
        return
    end

    -- Keep entity collision disabled and ground grid collision enabled (blocks obstacles & water)
    configureSnailEntity(npc)

    snailState.lastPos = npc.Position

    local sprite = npc:GetSprite()

    -- If currently playing the leaving animation (all snail carriers dead while another co-op player lives)
    if sprite:IsPlaying("Leave") or sprite:IsFinished("Leave") then
        npc.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
        npc.Velocity = Vector.Zero
        npc.Color = Color.Default
        if sprite:IsFinished("Leave") then
            local puff = Isaac.Spawn(
                EntityType.ENTITY_EFFECT,
                EffectVariant.DUST_CLOUD,
                0,
                npc.Position,
                Vector.Zero,
                nil
            ):ToEffect()
            if puff then
                puff.SpriteScale = Vector(0.35, 0.35)
                puff.Timeout = 10
                puff.LifeSpan = 10
            end
            snailState.roomIdx = nil
            npc:Remove()
        end
        return
    end

    -- Block Isaac's tears and enemy projectiles against the snail's shell
    for _, tearEnt in ipairs(Isaac.FindByType(EntityType.ENTITY_TEAR, -1, -1, false, false)) do
        local tear = tearEnt:ToTear()
        if tear and not tear:IsDead() and tear.Position:Distance(npc.Position) <= tear.Size + npc.Size + 2 then
            tear:Die()
        end
    end
    for _, projEnt in ipairs(Isaac.FindByType(EntityType.ENTITY_PROJECTILE, -1, -1, false, false)) do
        local proj = projEnt:ToProjectile()
        if proj and not proj:IsDead() and proj.Position:Distance(npc.Position) <= proj.Size + npc.Size + 2 then
            proj:Die()
        end
    end

    local target = getClosestSnailTarget(npc.Position)
    if not target then
        npc.Velocity = Vector.Zero
        if anyLivingPlayerExists() then
            -- All players with the Snail item are dead, but a non-snail co-op player is still alive: leave!
            npc.Color = Color.Default
            sprite.PlaybackSpeed = 1.0
            sprite:Play("Leave", true)
        end
        return
    end

    local speedMult = getSnailSpeedMultiplier()
    local targetSpeed = (SNAIL_ACCEL / (1.0 - SNAIL_DAMPING)) * speedMult
    local toTarget = target.Position - npc.Position
    local room = game:GetRoom()

    -- Move smoothly in any direction (including diagonals) when ground line is clear;
    -- otherwise let Isaac's native ground pathfinder route around rocks & water at the exact same speed.
    if toTarget:Length() > 1 and isWalkableLineClear(room, npc.Position, target.Position) then
        local desiredVel = toTarget:Normalized() * targetSpeed
        npc.Velocity = npc.Velocity * 0.55 + desiredVel * 0.45
    else
        local pathfinder = npc.Pathfinder
        if pathfinder and pathfinder:HasPathToPos(target.Position, false) then
            pathfinder:FindGridPath(target.Position, 0.22 * speedMult, 1, true)
            local velLen = npc.Velocity:Length()
            if velLen > targetSpeed then
                npc.Velocity = (npc.Velocity / velLen) * targetSpeed
            end
        elseif toTarget:Length() > 1 then
            local desiredVel = toTarget:Normalized() * targetSpeed
            npc.Velocity = npc.Velocity * 0.55 + desiredVel * 0.45
        else
            npc.Velocity = Vector.Zero
        end
    end

    if math.abs(npc.Velocity.X) > 0.1 then
        sprite.FlipX = npc.Velocity.X < 0
    elseif math.abs(toTarget.X) > 4 then
        sprite.FlipX = toTarget.X < 0
    end
    sprite.PlaybackSpeed = math.min(2.5, 0.75 + speedMult * 0.35)

    -- Visual indicator when at top speed or during a hit surge
    if speedMult >= (getSnailMaxSpeed() - 0.001) then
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

    -- Instant kill on contact: only kills the touched player(s) carrying the Deadly Snail
    for i = 0, game:GetNumPlayers() - 1 do
        local player = Isaac.GetPlayer(i)
        if player and not player:IsDead() and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            local distance = player.Position:Distance(npc.Position)
            if distance <= player.Size + npc.Size + SNAIL_KILL_HITBOX_BONUS then
                player:Kill()
            end
        end
    end
end

mod:AddCallback(ModCallbacks.MC_NPC_UPDATE, mod.SnailUpdate, ENTITY_SNAIL)

-------------------------------------------------
-- Devil Pacts -> Permanent Snail Speed Upgrades
-------------------------------------------------
local function getDevilPactCost(price)
    if price == PickupPrice.PRICE_ONE_HEART
        or price == PickupPrice.PRICE_ONE_SOUL_HEART
        or price == PickupPrice.PRICE_ONE_HEART_AND_ONE_SOUL_HEART
        or price == -1 or price == -7 or price == -9
    then
        return {
            baseAdd = 0.25,
            maxAdd = 0.50,
            line1 = "+25% BASE",
            line2 = "+50% MAX",
            popup = "+25% BASE / +50% MAX",
        }
    elseif price == PickupPrice.PRICE_TWO_HEARTS
        or price == PickupPrice.PRICE_THREE_SOULHEARTS
        or price == PickupPrice.PRICE_ONE_HEART_AND_TWO_SOULHEARTS
        or price == PickupPrice.PRICE_TWO_SOUL_HEARTS
        or price == -2 or price == -3 or price == -4 or price == -8
    then
        return {
            baseAdd = 0.50,
            maxAdd = 1.00,
            line1 = "+50% BASE",
            line2 = "+100% MAX",
            popup = "+50% BASE / +100% MAX",
        }
    end
    return nil
end

local function applyDevilPactUpgrade(pact)
    local prevMult = getSnailSpeedMultiplier()
    snailState.bonusBaseSpeed = snailState.bonusBaseSpeed + pact.baseAdd
    snailState.bonusMaxSpeed = snailState.bonusMaxSpeed + pact.maxAdd
    local newMult = getSnailSpeedMultiplier()

    if snailState.travelTimer > 0 and newMult > prevMult then
        snailState.travelTimer = math.max(10, math.floor(snailState.travelTimer * (prevMult / newMult)))
    end

    -- Obvious visual pact-sealed feedback on player, snail, and HUD
    hudState.flashTimer = 30
    hudState.popupTimer = 54
    hudState.popupText = pact.popup
    snailState.surgeTimer = 24

    for i = 0, game:GetNumPlayers() - 1 do
        local p = Isaac.GetPlayer(i)
        if p and not p:IsDead() and p:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
            p:SetColor(Color(1.0, 0.25, 0.2, 1.0, 0.5, 0.05, 0.0), 16, 1, true, false)
            spawnRedEnergyBurst(p.Position, 6)
        end
    end
    for _, snail in ipairs(Isaac.FindByType(ENTITY_SNAIL, VARIANT_SNAIL, -1, false, false)) do
        spawnRedEnergyBurst(snail.Position, 6)
    end
end

function mod:OnPrePickupCollision(pickup, collider, low)
    if not anyLivingPlayerHasSnail() then
        return
    end

    local player = collider:ToPlayer()
    if not player or player:IsDead() or player:IsHoldingItem() then
        return
    end

    if pickup.SubType == 0 or pickup.Wait > 0 then
        return
    end

    local seed = pickup.InitSeed
    local pact = snailPactPedestals[seed]
    if pact then
        snailPactPedestals[seed] = nil
        applyDevilPactUpgrade(pact)
    end
end

mod:AddCallback(ModCallbacks.MC_PRE_PICKUP_COLLISION, mod.OnPrePickupCollision, PickupVariant.PICKUP_COLLECTIBLE)

function mod:OnPickupUpdate(pickup)
    if not anyLivingPlayerHasSnail() then
        return
    end

    local seed = pickup.InitSeed
    local pact = snailPactPedestals[seed]

    -- Convert any Devil Deal heart-priced pedestal into a Snail Speed Pact (free in hearts!)
    if not pact and pickup:IsShopItem() and pickup.SubType ~= 0 and pickup.Price < 0 then
        local cost = getDevilPactCost(pickup.Price)
        if cost then
            cost.lastSubType = pickup.SubType
            snailPactPedestals[seed] = cost
            pickup.AutoUpdatePrice = false
            pickup.Price = PickupPrice.PRICE_FREE
            return
        end
    end

    -- Fallback detection if pedestal SubType changed without collision (e.g. Moving Box / item swap)
    if pact then
        if pickup.SubType ~= pact.lastSubType then
            snailPactPedestals[seed] = nil
            applyDevilPactUpgrade(pact)
        elseif pickup.Price ~= PickupPrice.PRICE_FREE then
            pickup.AutoUpdatePrice = false
            pickup.Price = PickupPrice.PRICE_FREE
        end
    end
end

mod:AddCallback(ModCallbacks.MC_POST_PICKUP_UPDATE, mod.OnPickupUpdate, PickupVariant.PICKUP_COLLECTIBLE)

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
    local cx
    local cy = 22 + offsetY

    if CAN_COVER_HEARTS then
        cx = 62 + offsetX
    else
        local p0 = Isaac.GetPlayer(0)
        local heartCols = math.min(6, getPlayerHeartSlotCount(p0))
        cx = 50 + offsetX + heartCols * 12 + 18
    end

    local baseSpeed = getSnailBaseSpeed()
    local maxSpeed = getSnailMaxSpeed()
    local speedMult = getSnailSpeedMultiplier()
    local speedPct = math.floor(speedMult * 100 + 0.5)
    local fillRatio = math.max(0.0, math.min(1.0, (speedMult - baseSpeed) / math.max(0.15, maxSpeed - baseSpeed)))
    local ringFrame = math.max(0, math.min(20, math.floor(fillRatio * 20 + 0.5)))
    local isMax = speedMult >= (maxSpeed - 0.001)
    local flashFrac = hudState.flashTimer / 24.0
    local popScale = 1.0 + 0.14 * flashFrac

    local spr = hudState.sprite

    -- 1. Compact circular gauge ring (0..20 radial steps)
    spr:SetFrame("Ring", ringFrame)
    spr.Scale = Vector(popScale, popScale)
    if isMax then
        local pulse = 0.18 * (0.5 + 0.5 * math.sin(game:GetFrameCount() * 0.35))
        spr.Color = Color(1.0, 0.85 + pulse * 0.5, 0.85, 1.0, 0.25 + pulse, 0.03, 0.0)
    elseif flashFrac > 0 then
        spr.Color = Color(1.0, 1.0 - 0.2 * flashFrac, 1.0 - 0.25 * flashFrac, 1.0, 0.35 * flashFrac, 0.04 * flashFrac, 0.0)
    else
        spr.Color = Color.Default
    end
    spr:Render(Vector(cx, cy), Vector.Zero, Vector.Zero)

    -- 2. Mini Snail icon centered inside the circle
    local iconAnim = (isMax or flashFrac > 0) and "IconEnraged" or "IconNormal"
    spr:SetFrame(iconAnim, 0)
    spr.Scale = Vector(popScale, popScale)
    spr.Color = Color.Default
    spr:Render(Vector(cx, cy), Vector.Zero, Vector.Zero)

    -- 3. Compact speed % centered neatly at the bottom of the circle
    local label = tostring(speedPct) .. "%"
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
    local textW = hudState.font:GetStringWidth(label)
    hudState.font:DrawStringScaled(label, cx - (textW * 0.75) / 2, cy + 12, 0.75, 0.75, textColor, 0, false)

    -- 4. Floating popup rising beside the circle on hit or Devil Pact
    if hudState.popupTimer > 0 then
        local t = 1.0 - (hudState.popupTimer / 36.0)
        local alpha = math.max(0.0, math.min(1.0, 1.3 - math.max(0, t) * 1.3))
        local popY = cy - 8 - math.max(0, t) * 8
        local popColor = KColor(1.0, 0.32, 0.22, alpha)
        hudState.font:DrawStringScaled(hudState.popupText, cx + 17, popY, 0.85, 0.85, popColor, 0, false)
    end

    -- 5. Render obvious Snail Pact price tags directly under Devil Deal pedestals
    local pickups = Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE, -1, false, false)
    for _, ent in ipairs(pickups) do
        local pickup = ent:ToPickup()
        if pickup and pickup.SubType ~= 0 then
            local pact = snailPactPedestals[pickup.InitSeed]
            if pact then
                local screenPos = Isaac.WorldToScreen(pickup.Position)
                local tagY = screenPos.Y + 12

                -- Mini enraged snail icon to the left of the price tag
                spr:SetFrame("IconEnraged", 0)
                spr.Scale = Vector(0.7, 0.7)
                spr.Color = Color.Default
                spr:Render(Vector(screenPos.X - 24, tagY + 6), Vector.Zero, Vector.Zero)

                -- Clear two-line cost label with dark drop shadow
                local w1 = hudState.font:GetStringWidth(pact.line1) * 0.7
                local w2 = hudState.font:GetStringWidth(pact.line2) * 0.7
                local shadowCol = KColor(0.05, 0.03, 0.03, 0.9)
                local col1 = KColor(1.0, 0.72, 0.28, 1.0)
                local col2 = KColor(1.0, 0.28, 0.22, 1.0)

                hudState.font:DrawStringScaled(pact.line1, screenPos.X - w1 / 2 + 8 + 1, tagY + 1, 0.7, 0.7, shadowCol, 0, false)
                hudState.font:DrawStringScaled(pact.line1, screenPos.X - w1 / 2 + 8, tagY, 0.7, 0.7, col1, 0, false)

                hudState.font:DrawStringScaled(pact.line2, screenPos.X - w2 / 2 + 8 + 1, tagY + 9 + 1, 0.7, 0.7, shadowCol, 0, false)
                hudState.font:DrawStringScaled(pact.line2, screenPos.X - w2 / 2 + 8, tagY + 9, 0.7, 0.7, col2, 0, false)
            end
        end
    end
end

mod:AddCallback(HUD_RENDER_CALLBACK, mod.OnRenderHUD)
