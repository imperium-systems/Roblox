--!strict
-- Quaesitor appearance: what a character looks like, saved with a case, and the avatar
-- models rebuilt from it for a replay.
--   look      last known avatar of the player (body, clothes, accessories), kept after
--             they leave; { rig = "NPC" } for an NPC
--   extras    what the game added on top (see Extras), welded to the root part where it
--             was, in a "QuaesitorExtras" folder, one model per extra named by its index
--             in track.extras. Rebuilt from the real item when it can be found (kept on
--             this server, or a model of the same name and parts in the game), else part
--             by part from the saved data.
-- An NPC is rebuilt from its extras alone, around a root part.
-- Built models carry no script, sound or prompt, and none of their parts collide.

local AssetService = game:GetService("AssetService")
local Lighting = game:GetService("Lighting")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local StarterPack = game:GetService("StarterPack")

local Extras = require(script.Parent.Extras)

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

-- Models of the game by name (a weapon kit keeps its weapons and grenades somewhere),
-- indexed once per build.
local function storedItems(): { [string]: { Instance } }
	local index: { [string]: { Instance } } = {}
	for _, root in { ReplicatedStorage, ServerStorage, StarterPack, Lighting } do
		for _, descendant in root:GetDescendants() do
			if descendant:IsA("Model") or descendant:IsA("Tool") or descendant:IsA("Accessory") then
				local list = index[descendant.Name]
				if not list then
					list = {}
					index[descendant.Name] = list
				end
				table.insert(list, descendant)
			end
		end
	end
	return index
end

-- The candidate whose parts carry the most names of the copied ones: the same item.
local function bestMatch(candidates: { Instance }?, data: { any }): Instance?
	if not candidates then
		return nil
	end
	local wanted: { [string]: boolean } = {}
	local count = 0
	for _, entry in data do
		if type(entry.n) == "string" and not wanted[entry.n] then
			wanted[entry.n] = true
			count += 1
		end
	end
	local best, bestScore = nil, 0
	for _, candidate in candidates do
		local seen: { [string]: boolean } = {}
		local score = 0
		for _, descendant in candidate:GetDescendants() do
			if descendant:IsA("BasePart") and wanted[descendant.Name] and not seen[descendant.Name] then
				seen[descendant.Name] = true
				score += 1
			end
		end
		if score > bestScore then
			best, bestScore = candidate, score
		end
	end
	if bestScore == 0 or bestScore < count * 0.3 then
		return nil
	end
	return best
end


-- A copy of an instance without the joints that held it together where it came from:
-- the replay welds every part itself. Nil when it cannot be copied.
local function copyParts(source: Instance): (Instance?, { BasePart })
	local archivable = source.Archivable
	source.Archivable = true
	local ok, clone = pcall(source.Clone, source)
	source.Archivable = archivable
	local parts: { BasePart } = {}
	if not ok or not clone then
		return nil, parts
	end
	for _, descendant in clone:GetDescendants() do
		if descendant:IsA("JointInstance") or descendant:IsA("WeldConstraint") or descendant:IsA("Constraint") then
			descendant:Destroy()
		elseif descendant:IsA("BasePart") then
			table.insert(parts, descendant)
		end
	end
	return clone, parts
end

-- Moves the parts of a copied item to their place: anchor sits at anchorWorld and the
-- others keep their layout around it, all welded to ref.
local function weldAround(parts: { BasePart }, anchor: BasePart, anchorWorld: CFrame, ref: BasePart, group: Instance)
	local anchorFrame = anchor.CFrame
	for _, part in parts do
		local world = anchorWorld * anchorFrame:ToObjectSpace(part.CFrame)
		part.CFrame = world
		local weld = Instance.new("Weld")
		weld.Part0 = ref
		weld.Part1 = part
		weld.C0 = ref.CFrame:ToObjectSpace(world)
		weld.Parent = part
		part.Parent = group
	end
end

local function hasVisible(parts: { BasePart }): boolean
	for _, part in parts do
		if part.Transparency < 1 then
			return true
		end
	end
	return false
end

-- Places a copy of a real item where the copied parts were. The anchor is a part whose
-- name appears once in the copy and once in the item, so a "Part" among many never
-- anchors it wrong. Returns whether something visible was placed.
local function placeItem(source: Instance, data: { any }, model: Model, root: BasePart, group: Model): boolean
	local clone, parts = copyParts(source)
	if not clone then
		return false
	end
	local inItem: { [string]: { BasePart } } = {}
	for _, part in parts do
		inItem[part.Name] = inItem[part.Name] or {}
		table.insert(inItem[part.Name], part)
	end
	local inData: { [string]: number } = {}
	for _, entry in data do
		if type(entry.n) == "string" then
			inData[entry.n] = (inData[entry.n] or 0) + 1
		end
	end
	local chosen: any = nil
	for _, entry in data do
		local matches = inItem[entry.n]
		if matches and type(entry.cf) == "table" and #entry.cf == 12 then
			if #matches == 1 and inData[entry.n] == 1 then
				chosen = entry
				break
			end
			chosen = chosen or entry
		end
	end
	if not chosen or not hasVisible(parts) then
		clone:Destroy()
		return false
	end
	local ref = model:FindFirstChild(chosen.r)
	if not (ref and ref:IsA("BasePart")) then
		ref = root
	end
	local refPart = ref :: BasePart
	weldAround(parts, inItem[chosen.n][1], refPart.CFrame * CFrame.new(table.unpack(chosen.cf)), refPart, group)
	clone:Destroy()
	return true
end

-- Part by part from the saved data, welded to the same limb.
local function placeData(data: { any }, model: Model, root: BasePart, group: Model, meshes: { [string]: MeshPart }): boolean
	local placed = false
	for _, entry in data do
		if type(entry.t) == "number" and entry.t >= 1 then
			continue
		end
		if type(entry.cf) ~= "table" or #entry.cf ~= 12 then
			continue
		end
		local ok, part = pcall(buildPart, entry, meshes)
		if not ok then
			continue
		end
		local ref = model:FindFirstChild(entry.r)
		if not (ref and ref:IsA("BasePart")) then
			ref = root
		end
		local refPart = ref :: BasePart
		local offset = CFrame.new(table.unpack(entry.cf))
		part.CFrame = refPart.CFrame * offset
		local weld = Instance.new("Weld")
		weld.Part0 = refPart
		weld.Part1 = part
		weld.C0 = offset
		weld.Parent = part
		part.Parent = group
		placed = true
	end
	return placed
end

-- Rebuilds each extra on the limb it was welded to: from the copy of the real item kept
-- on this server, else from a model of the same name in the game (not for NPCs, whose
-- parts have common names), else part by part from the saved data.
-- Returns the names of the extras that show something.
local function buildExtras(
	model: Model,
	track: any,
	meshes: { [string]: MeshPart },
	kept: Extras.Clones?,
	stored: () -> { [string]: { Instance } }
): { [string]: boolean }
	local shown: { [string]: boolean } = {}
	local root = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
	if not root or not root:IsA("BasePart") then
		return shown
	end
	local isNpc = track.look and track.look.rig == "NPC"
	local holder = Instance.new("Folder")
	holder.Name = "QuaesitorExtras"
	holder.Parent = model
	for i, extra in track.extras or {} do
		local data = extra.parts or {}
		local group = Instance.new("Model")
		group.Name = tostring(i)
		group.Parent = holder
		if #data == 0 then
			continue
		end
		local source = kept and kept[extra.name]
		local template = if isNpc then nil else bestMatch(stored()[extra.name], data)
		if
			(source and placeItem(source, data, model, root, group))
			or (template and placeItem(template, data, model, root, group))
			or placeData(data, model, root, group, meshes)
		then
			shown[extra.name] = true
		end
	end
	return shown
end

-- A held tool with nothing visible on the character (some grenades: the server only has
-- an invisible handle, the model is drawn by the client): its model is taken from the
-- player if still here, else from the game, and put in the right hand by its grip.
local function findTool(player: Player?, name: string, stored: () -> { [string]: { Instance } }): Instance?
	if player then
		for _, container in { player.Character, player:FindFirstChildOfClass("Backpack") } do
			local found = container and container:FindFirstChild(name)
			if found and found:IsA("Tool") then
				return found
			end
		end
	end
	local fallback: Instance? = nil
	for _, candidate in stored()[name] or {} do
		if candidate:IsA("Tool") then
			return candidate
		end
		fallback = fallback or candidate
	end
	return fallback
end

local function buildTools(model: Model, track: any, shown: { [string]: boolean }, stored: () -> { [string]: { Instance } })
	if track.look and track.look.rig == "NPC" then
		return
	end
	local hand = model:FindFirstChild("RightHand") or model:FindFirstChild("Right Arm")
	if not hand or not hand:IsA("BasePart") then
		return
	end
	local grip = hand:FindFirstChild("RightGripAttachment")
	local c0 = if grip and grip:IsA("Attachment")
		then grip.CFrame
		else CFrame.new(0, -1, 0) * CFrame.Angles(-math.pi / 2, 0, 0)
	local player = Players:GetPlayerByUserId(track.userId)
	local holder = Instance.new("Folder")
	holder.Name = "QuaesitorTools"
	holder.Parent = model
	for i, name in track.tools or {} do
		if shown[name] then
			continue
		end
		local source = findTool(player, name, stored)
		if not source then
			continue
		end
		local clone, parts = copyParts(source)
		if not clone then
			continue
		end
		local handle = clone:FindFirstChild("Handle", true)
		if not (handle and handle:IsA("BasePart")) then
			handle = parts[1]
		end
		if not handle or not hasVisible(parts) then
			clone:Destroy()
			continue
		end
		local toolGrip = if clone:IsA("Tool") then clone.Grip else CFrame.identity
		local group = Instance.new("Model")
		group.Name = tostring(i)
		group.Parent = holder
		weldAround(parts, handle :: BasePart, hand.CFrame * c0 * toolGrip:Inverse(), hand, group)
		clone:Destroy()
	end
end

-- One avatar model per track, named by UserId (or NPC id), with its extras and the tools
-- that need a model of their own.
-- kept: copies of real items still on this server, by UserId or NPC id.
-- Tracks whose avatar cannot be built are skipped.
function Appearance.build(case: any, kept: { [number]: Extras.Clones }?): Folder
	local folder = Instance.new("Folder")
	-- Accessories only attach to a model in the data model; ServerStorage does not replicate.
	folder.Parent = ServerStorage
	local meshes = loadMeshes(case)
	local index: { [string]: { Instance } }? = nil
	local function stored(): { [string]: { Instance } }
		if not index then
			index = storedItems()
		end
		return index :: { [string]: { Instance } }
	end

	for _, track in case.tracks do
		local isNpc = track.look and track.look.rig == "NPC"
		local model = if isNpc then npcBody() else avatarOf(track)
		if not model then
			continue
		end
		model.Name = tostring(track.userId)
		model.Parent = folder
		sanitize(model)
		local shown = buildExtras(model, track, meshes, kept and kept[track.userId], stored)
		buildTools(model, track, shown, stored)
		sanitize(model)
	end
	for _, mesh in meshes do
		mesh:Destroy()
	end
	return folder
end

return Appearance
