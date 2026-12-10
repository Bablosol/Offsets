-- AnimationTracker v1.2
-- Offsets are built in for Roblox version-70bb79661b974de9.
-- Optional: put a newer dump at  <workspace>/AnimationTracker/Offsets.txt
-- (lines like "Animator::ActiveAnimations = 0x920") and it overrides the defaults,
-- so a Roblox update doesn't require editing this file.

local DEFAULT_OFFSETS = {
    ActiveAnimations = 0x920, -- Animator::ActiveAnimations (list sentinel lives inside the Animator)
    NodeNext         = 0x10,  -- node -> AnimationTrack pointer (verified in-game)
    Animation        = 0xA0,  -- AnimationTrack::Animation
    AnimationId      = 0xA8,  -- Misc::AnimationId (Animation -> string pointer)
    TimePosition     = 0xC0,  -- AnimationTrack::TimePosition
    Speed            = 0xBC,  -- AnimationTrack::Speed
    IsPlaying        = 0xA48, -- AnimationTrack::IsPlaying (unverified, not used by parry logic)
    Name             = 0x68,  -- Instance::NameContainer (Instance::Name in the dump is 0x0 = failed)
}

local OVERRIDE_PATH = "AnimationTracker/Offsets.txt"
local KnownOffsets = table.clone(DEFAULT_OFFSETS)

local OVERRIDE_MAP = {
    ActiveAnimations = {"Animator", "ActiveAnimations"},
    Animation        = {"AnimationTrack", "Animation"},
    TimePosition     = {"AnimationTrack", "TimePosition"},
    Speed            = {"AnimationTrack", "Speed"},
    IsPlaying        = {"AnimationTrack", "IsPlaying"},
    AnimationId      = {"Misc", "AnimationId"},
    Name             = {"Instance", "NameContainer"},
}

local function ApplyOverrides()
    local okExists, exists = pcall(isfile, OVERRIDE_PATH)
    if not (okExists and exists) then return end

    local okRead, text = pcall(readfile, OVERRIDE_PATH)
    if not okRead or type(text) ~= "string" then return end

    local parsed = {}
    for cls, field, hex in text:gmatch("([%w_]+)::([%w_]+)%s*=%s*0x(%x+)") do
        parsed[cls .. "::" .. field] = tonumber(hex, 16)
    end

    local applied = 0
    for key, path in pairs(OVERRIDE_MAP) do
        local value = parsed[path[1] .. "::" .. path[2]]
        if value and value > 0 then
            KnownOffsets[key] = value
            applied = applied + 1
        end
    end
    print(string.format("[AnimationTracker] Applied %d offsets from %s", applied, OVERRIDE_PATH))
end

ApplyOverrides()

-- ==========================================
-- Memory helpers
-- ==========================================

local function GetAnimatorAddress(Character)
    if not Character or Character.Address == 0 then return nil end

    local Humanoid = Character:FindFirstChildWhichIsA("Humanoid")
    if not Humanoid then return nil end

    local Animator = Humanoid:FindFirstChildWhichIsA("Animator")
    return Animator and Animator.Address or nil
end

-- The list sentinel is embedded in the Animator at ActiveAnimations.
-- We walk node -> node until we get back to the sentinel (or a node we already saw).
-- Junk entries are filtered later by ExtractAnimationTrackInfo (it validates the AnimationId),
-- so this also tolerates the "pointer to list head" layout.
local function GetPlayingAnimationTracks(Character)
    local AnimatorAddress = GetAnimatorAddress(Character)
    if not AnimatorAddress then return nil end

    local base = AnimatorAddress + KnownOffsets.ActiveAnimations
    local tracks, count, seenTrack = {}, 0, {}

    local function walk(first, stopAt)
        local node, guard, visited = first, 0, {}
        while node and node ~= 0 and node ~= stopAt and not visited[node] and guard < 64 do
            visited[node] = true
            guard = guard + 1
            local track = memory_read("uintptr_t", node + KnownOffsets.NodeNext)
            if track and track ~= 0 and not seenTrack[track] then
                seenTrack[track] = true
                count = count + 1
                tracks[count] = track
            end
            node = memory_read("uintptr_t", node)
        end
    end

    -- Layout A: sentinel embedded in the Animator
    walk(memory_read("uintptr_t", base), base)

    -- Layout B: Animator holds a pointer to the list head
    local head = memory_read("uintptr_t", base)
    if head and head ~= 0 then
        walk(memory_read("uintptr_t", head), head)
    end

    return tracks
end
local function NormalizeAnimationId(s)
    if type(s) ~= "string" then return nil end
    local direct = s:match("rbxassetid://%d+")
    if direct then return direct end
    local num = s:match("[?&]id=(%d+)")
    if num then return "rbxassetid://" .. num end
    return nil
end
local function GetTimePosition(AnimationTrackAddress)
    if not AnimationTrackAddress or AnimationTrackAddress == 0 then return nil end
    return memory_read("float", AnimationTrackAddress + KnownOffsets.TimePosition)
end

local function ExtractAnimationTrackInfo(AnimationTrackAddress)
    if not AnimationTrackAddress or AnimationTrackAddress == 0 then return nil end

    local Animation = memory_read("uintptr_t", AnimationTrackAddress + KnownOffsets.Animation)
    if not Animation or Animation == 0 then return nil end

    local AnimationIdPointer = memory_read("uintptr_t", Animation + KnownOffsets.AnimationId)
    if not AnimationIdPointer or AnimationIdPointer == 0 then return nil end

local AnimationId = NormalizeAnimationId(memory_read("string", AnimationIdPointer))
if not AnimationId then return nil end
    local NamePtr = memory_read("uintptr_t", AnimationTrackAddress + KnownOffsets.Name)
    local Name = (NamePtr and NamePtr ~= 0) and memory_read("string", NamePtr) or nil

    return {
        Address = AnimationTrackAddress,
        Name = Name,
        AnimationId = AnimationId,
        TimePosition = memory_read("float", AnimationTrackAddress + KnownOffsets.TimePosition),
        Speed = memory_read("float", AnimationTrackAddress + KnownOffsets.Speed),
        IsPlaying = memory_read("byte", AnimationTrackAddress + KnownOffsets.IsPlaying),
    }
end

-- ==========================================
-- Signal
-- ==========================================

local Signal = {}
Signal.__index = Signal

function Signal.new()
    return setmetatable({ _listeners = {} }, Signal)
end

function Signal:Connect(callback)
    table.insert(self._listeners, callback)
    return {
        Disconnect = function()
            for i = 1, #self._listeners do
                if self._listeners[i] == callback then
                    table.remove(self._listeners, i)
                    break
                end
            end
        end
    }
end

function Signal:Fire(...)
    for i = 1, #self._listeners do
        self._listeners[i](...)
    end
end

-- ==========================================
-- AnimationTracker
-- ==========================================

local AnimationTracker = {}
AnimationTracker.__index = AnimationTracker
AnimationTracker.Offsets = KnownOffsets

function AnimationTracker.new(IgnoreIds)
    local self = setmetatable({}, AnimationTracker)

    self.AnimationAdded = Signal.new()
    self.AnimationUpdated = Signal.new()
    self.AnimationRemoved = Signal.new()
    self.IgnoreIds = IgnoreIds or {}

    self._cachedTracks = {}

    return self
end

-- Reads, updates, cleans up, and returns all active animations at once
function AnimationTracker:Update(character)
    local tracksPlaying = GetPlayingAnimationTracks(character)
    if not tracksPlaying then return {} end

    local currentAddresses = {}
    local activeSnapshot = {}

    for i = 1, #tracksPlaying do
        local address = tracksPlaying[i]

        local info = self._cachedTracks[address]
        local newlyExtracted = false

        if not info then
            info = ExtractAnimationTrackInfo(address)
            if info then
                self._cachedTracks[address] = info
                newlyExtracted = true
            end
        end

        if info then
            -- only real tracks are marked active (junk nodes never get here)
            currentAddresses[address] = true

            local numericId = tonumber(string.match(tostring(info.AnimationId), "%d+"))
            if numericId and table.find(self.IgnoreIds, numericId) then
                continue
            end

            if newlyExtracted then
                self.AnimationAdded:Fire(info)
            end

            local liveTime = GetTimePosition(address) or info.TimePosition
            info.TimePosition = liveTime
            info.Speed = memory_read("float", address + KnownOffsets.Speed)

            self.AnimationUpdated:Fire(info, liveTime)
            table.insert(activeSnapshot, info)
        end
    end

    for address, cachedInfo in pairs(self._cachedTracks) do
        if not currentAddresses[address] then
            self.AnimationRemoved:Fire(cachedInfo)
            self._cachedTracks[address] = nil
        end
    end

    return activeSnapshot
end

-- Returns true if offsets look right, false if they look wrong,
-- nil if inconclusive (no animations were playing). Call with your own character.
function AnimationTracker.SelfTest(character)
    local tracks = GetPlayingAnimationTracks(character)
    if not tracks or #tracks == 0 then return nil end
    for _, address in ipairs(tracks) do
        if ExtractAnimationTrackInfo(address) then return true end
    end
    return false
end

print("[AnimationTracker] Functions were imported, use Tracker:Update() in a loop v1.2")

_G.AnimationTracker = AnimationTracker
return AnimationTracker
