--!strict
-- Quaesitor extras: what a game adds to a character on top of the avatar (a vest, a
-- helmet, a weapon in hand or on the back, a grenade...), whatever system adds it (ACS in
-- any version, another weapon kit, plain scripts).
-- Nothing here knows those systems: a tracker notes the parts present when the avatar has
-- loaded (the base), and every part added afterwards is an extra, grouped by the child of
-- the character that holds it ("HK416", "PlateCarrier", "M67"...).
-- Each group is kept two ways:
--   geometry  plain data saved with the case: name, size, colour, material, mesh, decals
--             and position of every part against the root part. Positions are taken
--             against the root, not the hand or torso, because weapon kits pose the arms
--             themselves: the item stays where it was, whatever the replayed arms do.
--   clones    a copy of the real item, kept on this server for a while, so a replay here
--             shows it exactly (meshes, textures, unions).
-- Appearance rebuilds a group from its clone, else from a model of the same name and
-- parts found in the game, else from the plain data.
-- For an NPC there is no avatar: all its parts are extras.

local Extras = {}

local MAX_PARTS_GROUP = 150 -- parts copied per group
local CAPTURE_DELAY = 1.5 -- seconds after a group appears: its welds and pose are set by then
local RECAPTURE_GAP = 5 -- seconds between two copies of the same group

export type PartData = { [string]: any }
export type Geometry = { [string]: { PartData } } -- group name -> parts
export type Clones = { [string]: Instance } -- group name -> copy of the real item

export type Tracker = {
	character: Model,
	npc: boolean,
	base: { [Instance]: boolean },
	parts: { [BasePart]: string }, -- extra part -> group name
	counts: { [string]: number },
	key: string, -- group names, sorted, one per line
	dirty: boolean,
	geometry: Geometry,
	clones: Clones,
	captured: { [string]: number }, -- group -> os.clock() of the last copy
	connections: { RBXScriptConnection },
}

local function round(n: number, step: number): number
	return math.round(n / step) * step
end

local function vector(v: Vector3): { number }
	return { round(v.X, 0.001), round(v.Y, 0.001), round(v.Z, 0.001) }
end

-- The child of the character (or of a base part) that holds a part: the group's item.
local function itemOf(tracker: Tracker, part: Instance): Instance
	local node = part
	while node.Parent and node.Parent ~= tracker.character and not tracker.base[node.Parent] do
		node = node.Parent
	end
	return node
end

local function rootOf(character: Model): BasePart?
	local root = character:FindFirstChild("HumanoidRootPart") or character.PrimaryPart
	return if root and root:IsA("BasePart") then root else nil
end

-- Copying ------------------------------------------------------------------------------

local function decalsOf(part: BasePart): { any }?
	local list = {}
	for _, child in part:GetChildren() do
		if child:IsA("Decal") then
			local entry: { [string]: any } = {
				f = child.Face.Name,
				tex = child.Texture,
				tr = child.Transparency,
				c = child.Color3:ToHex(),
			}
			if child:IsA("Texture") then
				entry.u = child.StudsPerTileU
				entry.v = child.StudsPerTileV
			end
			table.insert(list, entry)
		end
	end
	return if #list > 0 then list else nil
end

-- Invisible parts are kept too: their names and places anchor the real item when it is
-- found again (a grenade's handle is often invisible).
local function partData(part: BasePart, root: BasePart): PartData
	local relative = root.CFrame:ToObjectSpace(part.CFrame)
	local components = { relative:GetComponents() }
	for i, value in components do
		components[i] = round(value, 0.001)
	end
	local data: PartData = {
		n = part.Name,
		r = root.Name,
		s = vector(part.Size),
		cf = components,
		c = part.Color:ToHex(),
		m = part.Material.Name,
		t = round(part.Transparency, 0.01),
	}
	if part:IsA("MeshPart") then
		data.k = "mesh"
		data.mesh = part.MeshId
		data.tex = part.TextureID
	elseif part:IsA("WedgePart") then
		data.k = "wedge"
	elseif part:IsA("CornerWedgePart") then
		data.k = "corner"
	elseif part:IsA("Part") then
		data.k = "part"
		data.shape = part.Shape.Name
	else
		data.k = "part" -- unions and others: a block of the same size
	end
	local special = part:FindFirstChildOfClass("SpecialMesh")
	if special then
		data.sm = {
			type = special.MeshType.Name,
			id = special.MeshId,
			tex = special.TextureId,
			sc = vector(special.Scale),
			off = vector(special.Offset),
		}
	end
	data.d = decalsOf(part)
	return data
end

-- A copy of the real item, without anything that could run or make a sound.
local function cloneOf(item: Instance): Instance?
	local archivable = item.Archivable
	item.Archivable = true
	local ok, clone = pcall(item.Clone, item)
	item.Archivable = archivable
	if not ok or not clone then
		return nil
	end
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("LuaSourceContainer") or descendant:IsA("Sound") then
			descendant:Destroy()
		end
	end
	return clone
end

local function capture(tracker: Tracker, name: string)
	local root = rootOf(tracker.character)
	if not tracker.character.Parent or not root then
		return
	end
	local group: { BasePart } = {}
	local item: Instance? = nil
	for part, groupName in tracker.parts do
		if groupName == name and part.Parent then
			table.insert(group, part)
			item = item or itemOf(tracker, part)
			if #group >= MAX_PARTS_GROUP then
				break
			end
		end
	end
	if #group == 0 then
		return
	end
	local list = {}
	for _, part in group do
		table.insert(list, partData(part, root))
	end
	tracker.geometry[name] = list
	tracker.captured[name] = os.clock()

	if item then
		local clone = cloneOf(item)
		if clone then
			local old = tracker.clones[name]
			tracker.clones[name] = clone
			if old then
				old:Destroy()
			end
		end
	end
end

local function scheduleCapture(tracker: Tracker, name: string)
	local last = tracker.captured[name]
	if last and os.clock() - last < RECAPTURE_GAP then
		return
	end
	tracker.captured[name] = os.clock()
	task.delay(CAPTURE_DELAY, function()
		pcall(capture, tracker, name)
	end)
end

-- Tracking -----------------------------------------------------------------------------

local function add(tracker: Tracker, instance: Instance)
	if not instance:IsA("BasePart") or tracker.base[instance] or tracker.parts[instance] then
		return
	end
	if instance.Name == "HumanoidRootPart" and instance.Parent == tracker.character then
		return
	end
	local name = itemOf(tracker, instance).Name
	tracker.parts[instance] = name
	tracker.counts[name] = (tracker.counts[name] or 0) + 1
	tracker.dirty = true
	scheduleCapture(tracker, name)
end

local function remove(tracker: Tracker, instance: Instance)
	local name = tracker.parts[instance :: BasePart]
	if not name then
		return
	end
	tracker.parts[instance :: BasePart] = nil
	local count = (tracker.counts[name] or 1) - 1
	tracker.counts[name] = if count > 0 then count else nil
	tracker.dirty = true
end

-- The parts present now become the base (the avatar); everything else is an extra.
-- An NPC has no base: all its parts are extras.
function Extras.setBase(tracker: Tracker)
	table.clear(tracker.base)
	table.clear(tracker.parts)
	table.clear(tracker.counts)
	tracker.dirty = true
	if not tracker.npc then
		for _, descendant in tracker.character:GetDescendants() do
			if descendant:IsA("BasePart") then
				tracker.base[descendant] = true
			end
		end
	end
	for _, descendant in tracker.character:GetDescendants() do
		add(tracker, descendant)
	end
end

function Extras.track(character: Model, npc: boolean, geometry: Geometry, clones: Clones): Tracker
	local tracker: Tracker = {
		character = character,
		npc = npc,
		base = setmetatable({}, { __mode = "k" }) :: any,
		parts = {},
		counts = {},
		key = "",
		dirty = true,
		geometry = geometry,
		clones = clones,
		captured = {},
		connections = {},
	}
	table.insert(
		tracker.connections,
		character.DescendantAdded:Connect(function(instance)
			add(tracker, instance)
		end)
	)
	table.insert(
		tracker.connections,
		character.DescendantRemoving:Connect(function(instance)
			remove(tracker, instance)
		end)
	)
	Extras.setBase(tracker)
	return tracker
end

function Extras.stop(tracker: Tracker)
	for _, connection in tracker.connections do
		connection:Disconnect()
	end
	table.clear(tracker.connections)
end

-- Destroys the copies of real items kept for a player or NPC.
function Extras.dropClones(clones: Clones)
	for _, clone in clones do
		clone:Destroy()
	end
	table.clear(clones)
end

-- Groups present now, sorted, one per line ("" for none).
function Extras.keyOf(tracker: Tracker): string
	if tracker.dirty then
		local names = {}
		for name in tracker.counts do
			table.insert(names, name)
		end
		table.sort(names)
		tracker.key = table.concat(names, "\n")
		tracker.dirty = false
	end
	return tracker.key
end

-- Copies again the groups present now, for a case being frozen: their latest pose.
function Extras.refresh(tracker: Tracker)
	for name in tracker.counts do
		pcall(capture, tracker, name)
	end
end

return Extras
