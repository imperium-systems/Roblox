--!strict
-- Quaesitor extras: what a game adds to a character on top of the avatar (a vest, a
-- helmet, a weapon in hand or on the back...), whatever system adds it (ACS in any
-- version, another weapon kit, plain scripts).
-- Nothing here knows those systems: a tracker notes the parts present when the avatar has
-- loaded (the base), and every part added afterwards is an extra, grouped by the child of
-- the character that holds it ("HK416", "PlateCarrier"...). The shape of each group is
-- copied as plain data (size, colour, material, mesh, decals, position against the body
-- part it is attached to), so a replay can rebuild it on another server, days later.
-- For an NPC there is no avatar: every visible part is copied, against its root part.
--
-- Limits: SurfaceAppearance textures cannot be recreated by a script, and unions come back
-- as plain blocks of the same size and colour.

local Extras = {}

local MAX_PARTS_GROUP = 150 -- parts copied per group
local CAPTURE_DELAY = 1 -- seconds after a group appears: its welds are in place by then
local RECAPTURE_GAP = 5 -- seconds between two copies of the same group

-- Body parts of R15 and R6 avatars: the only places an extra can be attached to on a
-- rebuilt avatar.
local LIMBS: { [string]: boolean } = {}
for _, name in
	{
		"HumanoidRootPart",
		"Head",
		"UpperTorso",
		"LowerTorso",
		"LeftUpperArm",
		"LeftLowerArm",
		"LeftHand",
		"RightUpperArm",
		"RightLowerArm",
		"RightHand",
		"LeftUpperLeg",
		"LeftLowerLeg",
		"LeftFoot",
		"RightUpperLeg",
		"RightLowerLeg",
		"RightFoot",
		"Torso",
		"Left Arm",
		"Right Arm",
		"Left Leg",
		"Right Leg",
	}
do
	LIMBS[name] = true
end
Extras.LIMBS = LIMBS

export type PartData = { [string]: any }
export type Geometry = { [string]: { PartData } } -- group name -> parts

export type Tracker = {
	character: Model,
	npc: boolean,
	base: { [Instance]: boolean },
	parts: { [BasePart]: string }, -- extra part -> group name
	counts: { [string]: number },
	key: string, -- group names, sorted, one per line
	dirty: boolean,
	geometry: Geometry,
	captured: { [string]: number }, -- group -> os.clock() of the last copy
	connections: { RBXScriptConnection },
}

local function round(n: number, step: number): number
	return math.round(n / step) * step
end

local function vector(v: Vector3): { number }
	return { round(v.X, 0.001), round(v.Y, 0.001), round(v.Z, 0.001) }
end

-- The child of the character (or of a base part) that holds a part: its group.
local function groupOf(tracker: Tracker, part: Instance): string
	local node = part
	while node.Parent and node.Parent ~= tracker.character and not tracker.base[node.Parent] do
		node = node.Parent
	end
	return node.Name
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

local function partData(part: BasePart, ref: BasePart): PartData?
	if part.Transparency >= 1 then
		return nil
	end
	local relative = ref.CFrame:ToObjectSpace(part.CFrame)
	local components = { relative:GetComponents() }
	for i, value in components do
		components[i] = round(value, 0.001)
	end
	local data: PartData = {
		n = part.Name,
		r = ref.Name,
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

-- The body part a group is attached to: through a weld when there is one, else the
-- nearest body part.
local function referenceOf(tracker: Tracker, group: { BasePart }): BasePart?
	local character = tracker.character
	if tracker.npc then
		local root = character:FindFirstChild("HumanoidRootPart") or character.PrimaryPart
		return if root and root:IsA("BasePart") then root else nil
	end
	local inGroup: { [BasePart]: boolean } = {}
	for _, part in group do
		inGroup[part] = true
	end
	local function limb(part: Instance?): BasePart?
		if part and part:IsA("BasePart") and part.Parent == character and LIMBS[part.Name] then
			return part
		end
		return nil
	end
	for _, joint in character:GetDescendants() do
		local a, b
		if joint:IsA("JointInstance") then
			a, b = joint.Part0, joint.Part1
		elseif joint:IsA("WeldConstraint") then
			a, b = joint.Part0, joint.Part1
		end
		if a and b then
			if inGroup[a :: BasePart] and limb(b) then
				return limb(b)
			elseif inGroup[b :: BasePart] and limb(a) then
				return limb(a)
			end
		end
	end
	local center = group[1].Position
	local best: BasePart? = nil
	local bestDistance = math.huge
	for _, child in character:GetChildren() do
		local part = limb(child)
		if part and part.Name ~= "HumanoidRootPart" then
			local distance = (part.Position - center).Magnitude
			if distance < bestDistance then
				best, bestDistance = part, distance
			end
		end
	end
	return best
end

local function capture(tracker: Tracker, name: string)
	if not tracker.character.Parent then
		return
	end
	local group: { BasePart } = {}
	for part, groupName in tracker.parts do
		if groupName == name and part.Parent then
			table.insert(group, part)
			if #group >= MAX_PARTS_GROUP then
				break
			end
		end
	end
	if #group == 0 then
		return
	end
	local ref = referenceOf(tracker, group)
	if not ref then
		return
	end
	local list = {}
	for _, part in group do
		local data = partData(part, ref)
		if data then
			table.insert(list, data)
		end
	end
	tracker.geometry[name] = list
	tracker.captured[name] = os.clock()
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
	local name = groupOf(tracker, instance)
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
-- An NPC has no base: all its visible parts are copied.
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

function Extras.track(character: Model, npc: boolean, geometry: Geometry?): Tracker
	local tracker: Tracker = {
		character = character,
		npc = npc,
		base = setmetatable({}, { __mode = "k" }) :: any,
		parts = {},
		counts = {},
		key = "",
		dirty = true,
		geometry = geometry or {},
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

-- Copies again the groups present now, for a case being frozen.
function Extras.refresh(tracker: Tracker)
	for name in tracker.counts do
		pcall(capture, tracker, name)
	end
end

return Extras
