

-------------------------------------------------
-- Global variables
-------------------------------------------------
local mod = RegisterMod("Deadly_snail", 1)
local game = Game()
local sfx = SFXManager()

local COLLECTIBLE_DEADLY_SNAIL = Isaac.GetItemIdByName("Snail")

local function getPlayer()
    return Isaac.GetPlayer(0)
end

-------------------------------------------------
-- On Immortality player init
-------------------------------------------------
local inmortalPlayerType = Isaac.GetPlayerTypeByName("Inmortal")

function mod:OnPlayerInit(player)

    if player:GetPlayerType() == inmortalPlayerType then
        player:AddCollectible(COLLECTIBLE_DEADLY_SNAIL, 0, false)

        -- Set player speed to 0.75
        player.MoveSpeed = 0.75

        -- TODO: Remove the snail item from pool
        -- local pool = game:GetItemPool()
        -- pool:RemoveCollectible(COLLECTIBLE_DEADLY_SNAIL)
    end
end

mod:AddCallback(ModCallbacks.MC_POST_PLAYER_INIT, mod.OnPlayerInit)

-------------------------------------------------
-- Debug
-------------------------------------------------

local function DebugStep(text)
    local player = getPlayer()

    -- Sound effect
    SFXManager():Play(SoundEffect.SOUND_POWERUP1)

    -- Visual effect
    Isaac.Spawn(
        EntityType.ENTITY_EFFECT,
        EffectVariant.POOF01,
        0,
        player.Position,
        Vector.Zero,
        nil
    )

    -- Debug message
    Isaac.DebugString("[Deadly Snail] " .. text)
end

------------------------------------------------
-- Player Inmortality
------------------------------------------------

-- On take damage, deny damage if the player has the Deadly Snail collectible
function mod:OnTakeDamage(entity, amount, flags, source, countdown)
    local player = entity:ToPlayer()

    if player and player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
        return false
    end
end

mod:AddCallback(ModCallbacks.MC_ENTITY_TAKE_DMG, mod.OnTakeDamage)

-- Make sure the player has at least 2 hearts, if not, add 2 hearts to the player
function mod:OnPlayerUpdate(player)
    if not player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL) then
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


-------------------------------------------------
-- Snail variables
-------------------------------------------------

local ENTITY_SNAIL = 4002
local VARIANT_SNAIL = 0
local SNAIL_SPEED = 0.2

local snail = nil
local snail_seed = nil
local hadSnail = false

function mod:playerHasSnail(player)
    return player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL)
end

-------------------------------------------------
-- Snail spawn
-------------------------------------------------

function mod:spawnSnail(player)
    local room = game:GetRoom()
    local pos = room:GetTopLeftPos() + Vector(40, room:GetCenterPos().Y)

    local entity = Isaac.Spawn(
        ENTITY_SNAIL,
        VARIANT_SNAIL,
        0,
        pos,
        Vector.Zero,
        nil
    )

    if not entity then
        DebugStep("Failed to spawn snail.")
        return
    end

    -- Make the snail friendly for the doors not close
    entity:AddEntityFlags(EntityFlag.FLAG_FRIENDLY)

    snail = entity:ToNPC()
    snailSeed = snail.InitSeed
end

-- Spawn snail when the player picks up the Deadly Snail collectible
function mod:OnPEffectUpdate(player)
    local hasSnail = player:HasCollectible(COLLECTIBLE_DEADLY_SNAIL)

    if hasSnail and not hadSnail then
        DebugStep("Player picked up Deadly Snail collectible.")
        snail = nil
        mod:spawnSnail()
    end

    hadSnail = hasSnail
end

mod:AddCallback(ModCallbacks.MC_POST_PEFFECT_UPDATE, mod.OnPEffectUpdate)

-- Spawn snail when the player enters a new level (not a new room)
function mod:NewLevel()
    snail = nil

    local player = getPlayer()

    if not mod:playerHasSnail(player) then
        return
    end

    mod:spawnSnail()
end

mod:AddCallback(ModCallbacks.MC_POST_NEW_LEVEL,mod.NewLevel)

-------------------------------------------------
-- Mantain snail between rooms
-------------------------------------------------

-- Spawn snail when the player enters a new room
function mod:NewRoom()
    local player = getPlayer()

    if not mod:playerHasSnail(player) then
        return
    end

    mod:spawnSnail()
end

mod:AddCallback(ModCallbacks.MC_POST_NEW_ROOM,mod.NewRoom)

-------------------------------------------------
-- IA
-------------------------------------------------

-- Make the snail follow the player
function mod:SnailUpdate(npc)
    local player = getPlayer()
    local dir = (player.Position - npc.Position)

    if dir:Length() > 1 then
        dir = dir:Normalized()
    else
        dir = Vector.Zero
    end

    -- Move the snail towards the player with a speed of SNAIL_SPEED
    npc.Velocity = npc.Velocity * SNAIL_SPEED + dir * 0.5

    -- Flip the snail sprite based on the player's position
    local sprite = npc:GetSprite()
    sprite.FlipX = player.Position.X < npc.Position.X

    -- Kill player on touch
    local distance = player.Position:Distance(npc.Position)

    if distance <= player.Size + npc.Size then
        player:Kill()
    end
end

mod:AddCallback(
    ModCallbacks.MC_NPC_UPDATE,
    mod.SnailUpdate,
    ENTITY_SNAIL
)