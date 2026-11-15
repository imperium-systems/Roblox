--!strict
-- Quaesitor appearance: what a character looks like, saved with a case, and the avatar
-- models rebuilt from it for a replay.
--   look      last known avatar of the player (body, clothes, accessories), kept after
--             they leave; { rig = "NPC" } for an NPC
--   extras    what the game added on top (see Extras): rebuilt part by part and welded to
--             the same body part, in a "QuaesitorExtras" folder, one model per extra
--             named by its index in track.extras.
-- An NPC is rebuilt from its extras alone, around a root part.
-- Built models carry no script, sound or prompt, and none of their parts collide.

local AssetService = game:GetService("AssetService")
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")

local Appearance = {}

local MESH_WAIT = 20 -- seconds to wait for the meshes of a case

export type Look = { rig: string, description: { [string]: any }? }

local NUMBERS = {
	"Face",
	"Head",
	"Torso",
	"LeftArm",
	"RightArm",
	"LeftLeg",
	"RightLeg",
	"Shirt",
	"Pants",
	"GraphicTShirt",
	"BodyTypeScale",
	"DepthScale",
	"HeadScale",
	"HeightScale",
	"ProportionScale",
	"WidthScale",
}
local COLORS = { "HeadColor", "TorsoColor", "LeftArmColor", "RightArmColor", "LeftLegColor", "RightLegColor" }

-- Recording ----------------------------------------------------------------------------

-- The avatar of a player, as plain data that can be saved.
function Appearance.lookOf(player: Player): Look?
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		return nil
	end
	local look: Look = { rig = humanoid.RigType.Name }
	local ok, description = pcall(function()
		return humanoid:GetAppliedDescription()
	end)
	if not ok or not description then
		return look
	end
	local data: { [string]: any } = {}
	for _, key in NUMBERS do
		data[key] = (description :: any)[key]
	end
	for _, key in COLORS do
		data[key] = ((description :: any)[key] :: Color3):ToHex()
	end
	local accessories = {}
	for _, accessory in description:GetAccessories(true) do
		table.insert(accessories, {
			type = accessory.AccessoryType.Name,
			id = accessory.AssetId,
			layered = accessory.IsLayered,
			order = accessory.Order,
			puffiness = accessory.Puffiness,
		})
	end
	data.accessories = accessories
	look.description = data
	return look
end

-- Rebuilding ---------------------------------------------------------------------------

local function descriptionFrom(data: { [string]: any }): HumanoidDescription
	local description = Instance.new("HumanoidDescription")
	for _, key in NUMBERS do
		if type(data[key]) == "number" then
			pcall(function()
				(description :: any)[key] = data[key]
			end)
		end
	end
	for _, key in COLORS do
		if type(data[key]) == "string" then
			pcall(function()
				(description :: any)[key] = Color3.fromHex(data[key])
			end)
		end
	end
	local list = {}
	for _, accessory in data.accessories or {} do
		local ok, accessoryType = pcall(function()
			return (Enum.AccessoryType :: any)[accessory.type]
		end)
		if ok and accessoryType and type(accessory.id) == "number" then
			table.insert(list, {
				AccessoryType = accessoryType,
				AssetId = accessory.id,
				IsLayered = accessory.layered == true,
				Order = accessory.order,
				Puffiness = accessory.puffiness,
			})
		end
	end
	pcall(function()
		description:SetAccessories(list, true)
	end)
	return description
end

local function avatarOf(track: any): Model?
	local look = track.look
	local rig = if look and look.rig == "R6" then Enum.HumanoidRigType.R6 else Enum.HumanoidRigType.R15
	local description: HumanoidDescription? = nil
	if look and look.description then
		description = descriptionFrom(look.description)
	elseif track.userId > 0 then
		-- No saved look: their avatar of today.
		local ok, current = pcall(Players.GetHumanoidDescriptionFromUserId, Players, track.userId)
		if ok then
			description = current
		end
	end
	if not description then
		-- Nothing known (Studio test players have no Roblox avatar): a plain one.
		description = Instance.new("HumanoidDescription")
	end
	local ok, model = pcall(
		Players.CreateHumanoidModelFromDescription,
		Players,
		description,
		rig,
		Enum.AssetTypeVerification.Always
	)
	return if ok then model else nil
end

-- An NPC: no avatar, a root part its extras are welded to.
local function npcBody(): Model
	local model = Instance.new("Model")
	local root = Instance.new("Part")
	root.Name = "HumanoidRootPart"
	root.Size = Vector3.new(2, 2, 1)
	root.Transparency = 1
	root.Parent = model
	model.PrimaryPart = root
	local humanoid = Instance.new("Humanoid")
	humanoid.Parent = model
	return model
end

local function sanitize(root: Instance)
	for _, descendant in root:GetDescendants() do
		if
			descendant:IsA("LuaSourceContainer")
			or descendant:IsA("Sound")
			or descendant:IsA("ProximityPrompt")
			or descendant:IsA("ClickDetector")
			or descendant:IsA("ForceField")
		then
			descendant:Destroy()
		elseif descendant:IsA("BasePart") then
			descendant.Anchored = false
			descendant.CanCollide = false
			descendant.CanQuery = false
			descendant.CanTouch = false
			descendant.Massless = true
		end
	end
end

local function vector(list: any, default: Vector3): Vector3
	if type(list) ~= "table" or type(list[1]) ~= "number" then
		return default
	end
	return Vector3.new(list[1], list[2] or 0, list[3] or 0)
end

local function enumOf(enum: any, name: any, default: EnumItem): any
	if type(name) ~= "string" then
		return default
	end
	local ok, item = pcall(function()
		return enum[name]
	end)
	return if ok and item then item else default
end

-- Every mesh of a case, created once and in parallel: a model can hold dozens.
local function loadMeshes(case: any): { [string]: MeshPart }
	local ids: { [string]: boolean } = {}
	for _, track in case.tracks do
		for _, extra in track.extras or {} do
			for _, data in extra.parts or {} do
				if data.k == "mesh" and type(data.mesh) == "string" and data.mesh ~= "" then
					ids[data.mesh] = true
				end
			end
		end
	end
	local meshes: { [string]: MeshPart } = {}
	local pending = 0
	for id in ids do
		pending += 1
		task.spawn(function()
			local ok, part = pcall(AssetService.CreateMeshPartAsync, AssetService, id)
			if ok and part then
				meshes[id] = part
			end
			pending -= 1
		end)
	end
	local deadline = os.clock() + MESH_WAIT
	while pending > 0 and os.clock() < deadline do
		task.wait(0.1)
	end
	return meshes
end

local function buildPart(data: any, meshes: { [string]: MeshPart }): BasePart
	local part: BasePart
	local template = if data.k == "mesh" then meshes[data.mesh] else nil
	if template then
		part = template:Clone()
		pcall(function()
			(part :: MeshPart).TextureID = if type(data.tex) == "string" then data.tex else ""
		end)
	elseif data.k == "wedge" then
		part = Instance.new("WedgePart")
	elseif data.k == "corner" then
		part = Instance.new("CornerWedgePart")
	else
		local block = Instance.new("Part")
		block.Shape = enumOf(Enum.PartType, data.shape, Enum.PartType.Block)
		part = block
	end
	part.Name = if type(data.n) == "string" then data.n else "Part"
	part.Size = vector(data.s, Vector3.one)
	pcall(function()
		part.Color = Color3.fromHex(data.c)
	end)
	part.Material = enumOf(Enum.Material, data.m, Enum.Material.Plastic)
	part.Transparency = if type(data.t) == "number" then data.t else 0
	part.CastShadow = false

	local sm = data.sm
	if type(sm) == "table" then
		local mesh = Instance.new("SpecialMesh")
		mesh.MeshType = enumOf(Enum.MeshType, sm.type, Enum.MeshType.Brick)
		pcall(function()
			mesh.MeshId = sm.id or ""
			mesh.TextureId = sm.tex or ""
		end)
		mesh.Scale = vector(sm.sc, Vector3.one)
		mesh.Offset = vector(sm.off, Vector3.zero)
		mesh.Parent = part
	end
	for _, decal in data.d or {} do
		local item: Decal = if decal.u then Instance.new("Texture") else Instance.new("Decal")
		item.Face = enumOf(Enum.NormalId, decal.f, Enum.NormalId.Front)
		pcall(function()
			item.Texture = decal.tex or ""
			item.Color3 = Color3.fromHex(decal.c)
		end)
		item.Transparency = if type(decal.tr) == "number" then decal.tr else 0
		if decal.u and item:IsA("Texture") then
			item.StudsPerTileU = decal.u
			item.StudsPerTileV = decal.v or decal.u
		end
		item.Parent = part
	end
	return part
end

-- Welds each rebuilt part to the body part it was attached to.
local function buildExtras(model: Model, track: any, meshes: { [string]: MeshPart })
	local root = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
	local holder = Instance.new("Folder")
	holder.Name = "QuaesitorExtras"
	holder.Parent = model
	for i, extra in track.extras or {} do
		local group = Instance.new("Model")
		group.Name = tostring(i)
		for _, data in extra.parts or {} do
			local ref = model:FindFirstChild(data.r)
			if not (ref and ref:IsA("BasePart")) then
				ref = root
			end
			if not (ref and ref:IsA("BasePart")) or type(data.cf) ~= "table" or #data.cf ~= 12 then
				continue
			end
			local ok, part = pcall(buildPart, data, meshes)
			if not ok then
				continue
			end
			local offset = CFrame.new(table.unpack(data.cf))
			part.CFrame = ref.CFrame * offset
			local weld = Instance.new("Weld")
			weld.Part0 = ref
			weld.Part1 = part
			weld.C0 = offset
			weld.Parent = part
			part.Parent = group
		end
		group.Parent = holder
	end
end

-- One avatar model per track, named by UserId (or NPC id), with its extras.
-- Tracks whose avatar cannot be built are skipped.
function Appearance.build(case: any): Folder
	local folder = Instance.new("Folder")
	-- Accessories only attach to a model in the data model; ServerStorage does not replicate.
	folder.Parent = ServerStorage
	local meshes = loadMeshes(case)

	for _, track in case.tracks do
		local isNpc = track.look and track.look.rig == "NPC"
		local model = if isNpc then npcBody() else avatarOf(track)
		if not model then
			continue
		end
		model.Name = tostring(track.userId)
		model.Parent = folder
		sanitize(model)
		buildExtras(model, track, meshes)
		sanitize(model)
	end
	for _, mesh in meshes do
		mesh:Destroy()
	end
	return folder
end

return Appearance
