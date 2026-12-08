-- ============================================================================
-- TOMDZ HUB - Blox Fruits Client-side Auto Farm (LocalScript)
-- Modules: Maid | Config | Level Scanner | Farm Data | Entity Cache | Movement
--          | ESP | Combat & Auto Farm Controller | Player Stats | GUI | Init
-- ============================================================================

-- Dọn dẹp phiên chạy cũ nếu script được chạy lại (tránh chồng GUI/kết nối)
do
	local g = getgenv and getgenv() or nil
	if g and typeof(g.TOMDZ_CLEANUP) == "function" then
		pcall(g.TOMDZ_CLEANUP)
	end
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local GuiService = game:GetService("GuiService")

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then return end

local isAlive = true
local hubScreenGui: ScreenGui? = nil

-- ============================================================================
-- 0. MAID: quản lý kết nối & dọn dẹp
-- ============================================================================
local Maid = { Conns = {}, Cleanups = {} }

-- Lưu mọi kết nối để có thể Disconnect khi xóa GUI
local function track(conn: RBXScriptConnection): RBXScriptConnection
	table.insert(Maid.Conns, conn)
	return conn
end

local function addCleanup(fn: () -> ())
	table.insert(Maid.Cleanups, fn)
end

local function disconnectAll()
	for _, c in ipairs(Maid.Conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(Maid.Conns)
end

local function runCleanups()
	for _, f in ipairs(Maid.Cleanups) do
		pcall(f)
	end
	table.clear(Maid.Cleanups)
end

-- ============================================================================
-- 1. CONFIG
-- ============================================================================
local Config = {}
Config.State = {
	AutoFarm = false,
	AutoSkills = false,
	SkillDelay = 0.25,
	FlySpeed = 105,
	FarmDistance = 2.0,
	FarmHeightOffset = 0,
	WalkSpeedEnabled = false,
	WalkSpeed = 24,
	JumpPowerEnabled = false,
	JumpPower = 60,
	NoFallDamage = false,
	InfDash = false,
	DashKey = "Q",
	DashPower = 95,
	SavedCFrame = nil :: CFrame?,
	AutoBlock = false,
	BlockMode = "F",
	ParryLeadTime = 0.04,
	ParryWindow = 0.15,
	ParryRange = 18,
	FastAttack = false,
	AttackSpeedMult = 1.8,
	AttackDelay = 0.22,
	DamageInfo = false,
	TargetLock = false,
	AutoAttack = false,
	CooldownTracker = false,
	PlayerESP = false,
	NPCESP = false,
	NPCFilter = "ALL",
	BossESP = false,
	DistanceESP = false,
	HealthESP = false,
}

local FILE_NAME = "TOMDZ_Config.json"

function Config.Save()
	local serializable = {}
	for k, v in pairs(Config.State) do
		if typeof(v) ~= "CFrame" then
			serializable[k] = v
		end
	end
	local ok, encoded = pcall(function()
		return HttpService:JSONEncode(serializable)
	end)
	if ok and typeof(writefile) == "function" then
		pcall(writefile, FILE_NAME, encoded)
	end
end

function Config.Load()
	if typeof(isfile) ~= "function" or typeof(readfile) ~= "function" then return end
	if not isfile(FILE_NAME) then return end
	local ok, raw = pcall(readfile, FILE_NAME)
	if not ok then return end
	local decodeOk, decoded = pcall(function()
		return HttpService:JSONDecode(raw)
	end)
	if decodeOk and type(decoded) == "table" then
		for k, v in pairs(decoded) do
			if Config.State[k] ~= nil and typeof(Config.State[k]) == typeof(v) then
				Config.State[k] = v
			end
		end
	end
end

-- ============================================================================
-- 2. LEVEL SCANNER: đọc Level hiện tại và báo khi Level thay đổi
-- ============================================================================
local LevelScanner = {
	Level = 0,
	Listeners = {},
	_running = false,
	_thread = nil :: thread?,
}

-- Tìm ValueBase chứa Level (Blox Fruits thường có leaderstats.Level)
local function findLevelValue(): ValueBase?
	local roots = {
		LocalPlayer:FindFirstChild("leaderstats"),
		LocalPlayer:FindFirstChild("Data"),
		LocalPlayer:FindFirstChild("PlayerData"),
		LocalPlayer:FindFirstChild("Stats"),
	}
	for _, root in ipairs(roots) do
		if root then
			for _, n in ipairs({ "Level", "level", "Lvl", "LV" }) do
				local v = root:FindFirstChild(n)
				if v and v:IsA("ValueBase") then return v end
			end
		end
	end
	-- Dự phòng: tìm ValueBase tên Level trong toàn bộ Player (game có thể tải dữ liệu muộn)
	for _, d in ipairs(LocalPlayer:GetDescendants()) do
		if d:IsA("ValueBase") and string.lower(d.Name) == "level" then
			return d
		end
	end
	return nil
end

function LevelScanner.Read(): number
	local v = findLevelValue()
	return (v and tonumber(v.Value)) or 0
end

function LevelScanner.OnChange(fn: (number) -> ())
	table.insert(LevelScanner.Listeners, fn)
end

function LevelScanner.Start()
	if LevelScanner._running then return end
	LevelScanner._running = true
	LevelScanner._thread = task.spawn(function()
		while LevelScanner._running and isAlive do
			local lv = LevelScanner.Read()
			if lv ~= LevelScanner.Level then
				LevelScanner.Level = lv
				for _, fn in ipairs(LevelScanner.Listeners) do
					task.spawn(fn, lv)
				end
			end
			task.wait(0.5)
		end
	end)
end

function LevelScanner.Stop()
	LevelScanner._running = false
	if LevelScanner._thread then
		task.cancel(LevelScanner._thread)
		LevelScanner._thread = nil
	end
end

-- ============================================================================
-- 3. FARM DATA: bảng khu vực farm theo Level
-- LƯU Ý: Đây là dữ liệu tham khảo, cần đối chiếu lại với bản game hiện tại.
-- Chỉnh sửa trực tiếp bảng này để thay đổi khu vực/quái farm.
-- ============================================================================
local FarmData = {}

-- Sắp xếp tăng dần theo Min. Mỗi khu vực áp dụng từ Min đến trước Min của khu tiếp theo.
FarmData.Zones = {
	{ Name = "Bandit (Starter)",         Min = 1,   Max = 9,   Mobs = { "Bandit" } },
	{ Name = "Monkey (Jungle)",          Min = 10,  Max = 14,  Mobs = { "Monkey" } },
	{ Name = "Gorilla (Jungle)",         Min = 15,  Max = 29,  Mobs = { "Gorilla" } },
	{ Name = "Pirate (Pirate Village)",  Min = 30,  Max = 39,  Mobs = { "Pirate", "Brute" } },
	{ Name = "Desert (Desert)",          Min = 40,  Max = 59,  Mobs = { "Desert Bandit", "Desert Officer" } },
	{ Name = "Snow (Snow Island)",       Min = 60,  Max = 89,  Mobs = { "Snow Bandit", "Snowman" } },
	{ Name = "Marine (Marine Fortress)", Min = 90,  Max = 119, Mobs = { "Chief Petty Officer" } },
	{ Name = "Sky (Sky Island)",         Min = 120, Max = 149, Mobs = { "Sky Bandit", "Dark Master" } },
	{ Name = "Prison (Prison)",          Min = 150, Max = 999, Mobs = { "Prisoner", "Dangerous Prisoner" } },
}

-- Trả về khu vực phù hợp nhất với Level (khu vực có Min lớn nhất nhưng <= Level)
function FarmData.GetZoneForLevel(level: number)
	local best = nil
	for _, zone in ipairs(FarmData.Zones) do
		if level >= zone.Min then
			best = zone
		end
	end
	return best
end

function FarmData.IsMobInZone(cleanName: string, zone): boolean
	if not zone or not cleanName then return false end
	local n = string.lower(cleanName)
	for _, m in ipairs(zone.Mobs) do
		if string.lower(m) == n then return true end
	end
	return false
end

-- ============================================================================
-- 4. FAST HOSTILE & NPC CACHE
local activeMainFrame: Frame? = nil

type HostileEntry = {
	Model: Model,
	Humanoid: Humanoid,
	Root: BasePart,
	CleanName: string,
	IsBoss: boolean,
}

type NPCEntry = {
	Model: Model,
	Humanoid: Humanoid,
	Root: BasePart,
	Name: string,
}

local HostileCache: { [Model]: HostileEntry } = {}
local NPCCache: { [Model]: NPCEntry } = {}
local PromptLocations: { Vector3 } = {}
local cacheConns: { RBXScriptConnection } = {}
local isScanningWorkspace = false

local function isCursorOverHub(): boolean
	if not activeMainFrame or not activeMainFrame.Visible then return false end
	local mousePos = UserInputService:GetMouseLocation()
	local inset = GuiService:GetGuiInset()
	local topLeft = activeMainFrame.AbsolutePosition
	local size = activeMainFrame.AbsoluteSize
	local mx, my = mousePos.X, mousePos.Y - inset.Y
	return mx >= topLeft.X and mx <= (topLeft.X + size.X) and my >= topLeft.Y and my <= (topLeft.Y + size.Y)
end

local function getCharacterParts(): (Model?, Humanoid?, BasePart?)
	local char = LocalPlayer.Character
	if not char then return nil, nil, nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local hrp = (char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart or char:FindFirstChildWhichIsA("BasePart")) :: BasePart?
	return char, hum, hrp
end

local function getModelRoot(model: Model): BasePart?
	return (model:FindFirstChild("HumanoidRootPart")
		or model:FindFirstChild("Torso")
		or model:FindFirstChild("UpperTorso")
		or model:FindFirstChild("Head")
		or model.PrimaryPart
		or model:FindFirstChildWhichIsA("BasePart", true)) :: BasePart?
end

local function getCleanMonsterName(rawName: string): string
	local name = string.gsub(rawName, "%b[]", "")
	name = string.gsub(name, "%b()", "")
	name = string.gsub(name, "_%d+$", "")
	name = string.gsub(name, "%d+$", "")
	name = string.match(name, "^%s*(.-)%s*$") or rawName
	return name ~= "" and name or rawName
end

local NPC_KEYWORDS = {
	"npc", "merchant", "shop", "dummy", "quest", "preview", "customization",
	"trainer", "blacksmith", "guild", "vendor", "banker", "innkeeper",
	"warlord", "garrick", "ironhorn", "citizen", "villager"
}

local function registerPromptPos(obj: Instance)
	if obj:IsA("ProximityPrompt") or obj:IsA("ClickDetector") then
		local p = obj.Parent
		if p and p:IsA("BasePart") then
			table.insert(PromptLocations, p.Position)
		elseif p and p:IsA("Model") then
			table.insert(PromptLocations, p:GetPivot().Position)
		elseif p and p:IsA("Attachment") then
			table.insert(PromptLocations, p.WorldPosition)
		end
	end
end

local function hasCachedPromptNearby(pos: Vector3): boolean
	for i = 1, #PromptLocations do
		if (PromptLocations[i] - pos).Magnitude <= 8 then
			return true
		end
	end
	return false
end

local function isNPCModel(model: Model, hum: Humanoid, root: BasePart?): boolean
	if model == LocalPlayer.Character or Players:GetPlayerFromCharacter(model) then return false end
	if hum.MaxHealth <= 0 then return false end

	local lower = string.lower(model.Name)
	for _, kw in ipairs(NPC_KEYWORDS) do
		if string.find(lower, kw, 1, true) then
			return true
		end
	end

	local parent = model.Parent
	while parent and parent ~= workspace do
		local pLower = string.lower(parent.Name)
		if string.find(pLower, "npc") or string.find(pLower, "town") or string.find(pLower, "guild")
			or string.find(pLower, "shop") or string.find(pLower, "preview") or string.find(pLower, "village") then
			return true
		end
		parent = parent.Parent
	end

	if model:FindFirstChildWhichIsA("ProximityPrompt", true)
		or model:FindFirstChildWhichIsA("ClickDetector", true)
		or model:FindFirstChildWhichIsA("Dialog", true) then
		return true
	end

	if root and hasCachedPromptNearby(root.Position) then
		return true
	end

	return false
end

local function isHostileModel(model: Model, hum: Humanoid, root: BasePart?): boolean
	if model == LocalPlayer.Character or Players:GetPlayerFromCharacter(model) then return false end
	if hum.MaxHealth <= 0 or hum.MaxHealth == math.huge or hum.Health <= 0 then return false end
	if isNPCModel(model, hum, root) then return false end
	return true
end

local function tryClassifyModel(model: Model)
	local hum = model:FindFirstChildOfClass("Humanoid")
	if not hum then return end

	local root = getModelRoot(model)
	if not root then return end

	if isNPCModel(model, hum, root) then
		HostileCache[model] = nil
		NPCCache[model] = {
			Model = model,
			Humanoid = hum,
			Root = root,
			Name = model.Name,
		}
		return
	end

	if isHostileModel(model, hum, root) then
		NPCCache[model] = nil
		local lower = string.lower(model.Name)
		local isBoss = hum.MaxHealth >= 2500
			or string.find(lower, "boss") ~= nil
			or string.find(lower, "stag king") ~= nil
			or string.find(lower, "king") ~= nil
			or string.find(lower, "queen") ~= nil
			or string.find(lower, "dragon") ~= nil
			or string.find(lower, "overlord") ~= nil

		HostileCache[model] = {
			Model = model,
			Humanoid = hum,
			Root = root,
			CleanName = getCleanMonsterName(model.Name),
			IsBoss = isBoss,
		}
	end
end

local function scanWorkspaceChunked()
	if isScanningWorkspace then return end
	isScanningWorkspace = true
	task.spawn(function()
		local all = workspace:GetDescendants()
		for i = 1, #all do
			local obj = all[i]
			if obj:IsA("ProximityPrompt") or obj:IsA("ClickDetector") then
				registerPromptPos(obj)
			elseif obj:IsA("Model") then
				tryClassifyModel(obj)
			end
			if i % 1500 == 0 then
				task.wait()
			end
		end
		isScanningWorkspace = false
	end)
end

local function getUniqueNPCTypes(): { string }
	local seen: { [string]: boolean } = {}
	local list = { "ALL" }
	for _, data in pairs(NPCCache) do
		if data.Name ~= "" and not seen[data.Name] then
			seen[data.Name] = true
			table.insert(list, data.Name)
		end
	end
	table.sort(list, function(a, b)
		if a == "ALL" then return true end
		if b == "ALL" then return false end
		return a < b
	end)
	return list
end

local function initEntityCaches()
	scanWorkspaceChunked()

	table.insert(cacheConns, workspace.DescendantAdded:Connect(function(desc)
		if desc:IsA("ProximityPrompt") or desc:IsA("ClickDetector") then
			registerPromptPos(desc)
		elseif desc:IsA("Humanoid") and desc.Parent and desc.Parent:IsA("Model") then
			task.defer(function()
				tryClassifyModel(desc.Parent :: Model)
			end)
		elseif desc:IsA("BasePart") and desc.Parent and desc.Parent:IsA("Model") then
			task.defer(function()
				tryClassifyModel(desc.Parent :: Model)
			end)
		end
	end))

	table.insert(cacheConns, workspace.DescendantRemoving:Connect(function(desc)
		if desc:IsA("Model") then
			HostileCache[desc] = nil
			NPCCache[desc] = nil
		end
	end))
end

local function stopEntityCaches()
	for _, c in ipairs(cacheConns) do
		c:Disconnect()
	end
	table.clear(cacheConns)
	table.clear(HostileCache)
	table.clear(NPCCache)
	table.clear(PromptLocations)
end

-- ============================================================================
-- 5. MOVEMENT & INF DASH
-- ============================================================================
local MovementModule = {}
local moveConn: RBXScriptConnection? = nil
local dashInputConn: RBXScriptConnection? = nil
local fallHookInstalled = false

-- Chỉ hoạt động trên executor hỗ trợ hookmetamethod
local function installNoFallHook()
	if fallHookInstalled then return end
	if typeof(hookmetamethod) ~= "function" or typeof(getnamecallmethod) ~= "function" or typeof(checkcaller) ~= "function" then
		return
	end
	fallHookInstalled = true
	local oldNamecall
	oldNamecall = hookmetamethod(game, "__namecall", function(self, ...)
		local method = getnamecallmethod()
		if Config.State.NoFallDamage and not checkcaller() and typeof(self) == "Instance"
			and (method == "FireServer" or method == "InvokeServer") then
			local nameLower = string.lower(self.Name)
			if string.find(nameLower, "fall") or string.find(nameLower, "land") or string.find(nameLower, "impact") then
				return nil
			end
		end
		return oldNamecall(self, ...)
	end)
end

local function executeInfDash()
	if not Config.State.InfDash then return end
	local _, hum, hrp = getCharacterParts()
	if not hum or hum.Health <= 0 or not hrp then return end

	-- Hướng lướt: joystick/WASD trước, rồi theo camera, cuối cùng theo hướng nhân vật
	local moveDir = hum.MoveDirection
	if moveDir.Magnitude < 0.1 then
		local cam = workspace.CurrentCamera
		local look = cam and cam.CFrame.LookVector or hrp.CFrame.LookVector
		moveDir = Vector3.new(look.X, 0, look.Z)
	end
	if moveDir.Magnitude < 0.01 then
		local look = hrp.CFrame.LookVector
		moveDir = Vector3.new(look.X, 0, look.Z)
	end
	if moveDir.Magnitude < 0.01 then return end
	moveDir = moveDir.Unit

	hrp.CFrame = CFrame.lookAt(hrp.Position, hrp.Position + moveDir)

	-- Lướt bằng vận tốc ngang trực tiếp trong 0.14s; giữ nguyên trục Y để không ảnh hưởng trọng lực
	local dashVel = moveDir * Config.State.DashPower
	local startT = os.clock()
	local conn: RBXScriptConnection? = nil
	conn = RunService.Heartbeat:Connect(function()
		local expired = os.clock() - startT >= 0.14
		if expired or not hrp.Parent or hum.Health <= 0 then
			if conn then conn:Disconnect() end
			conn = nil
			if hrp.Parent then
				local cur = hrp.AssemblyLinearVelocity
				hrp.AssemblyLinearVelocity = Vector3.new(moveDir.X * 16, cur.Y, moveDir.Z * 16)
			end
			return
		end
		local cur = hrp.AssemblyLinearVelocity
		hrp.AssemblyLinearVelocity = Vector3.new(dashVel.X, cur.Y, dashVel.Z)
	end)
	track(conn)
end

function MovementModule.SavePosition()
	local _, _, hrp = getCharacterParts()
	if hrp then Config.State.SavedCFrame = hrp.CFrame end
end

function MovementModule.ReturnPosition()
	local char = LocalPlayer.Character
	if char and Config.State.SavedCFrame then char:PivotTo(Config.State.SavedCFrame) end
end

function MovementModule.TeleportToCFrame(targetCFrame: CFrame)
	local char = LocalPlayer.Character
	if char then char:PivotTo(targetCFrame + Vector3.new(0, 3, 0)) end
end

function MovementModule.GetDiscoveredLocations(): { [string]: CFrame }
	local locations = {}
	for _, folderName in ipairs({ "Waypoints", "Spawns", "Areas", "Zones", "NPCs", "Quests" }) do
		local folder = workspace:FindFirstChild(folderName)
		if folder then
			for _, obj in ipairs(folder:GetChildren()) do
				if obj:IsA("BasePart") then
					locations[obj.Name] = obj.CFrame
				elseif obj:IsA("Model") then
					locations[obj.Name] = obj:GetPivot()
				end
			end
		end
	end
	return locations
end

function MovementModule.SyncState()
	if Config.State.InfDash then
		if not dashInputConn then
			dashInputConn = track(UserInputService.InputBegan:Connect(function(input, gameProcessed)
				if gameProcessed or not Config.State.InfDash then return end
				local targetKey = (Enum.KeyCode :: any)[Config.State.DashKey]
				if targetKey and input.KeyCode == targetKey then
					executeInfDash()
				end
			end))
		end
	elseif dashInputConn then
		dashInputConn:Disconnect()
		dashInputConn = nil
	end

	local anyLoopActive = Config.State.WalkSpeedEnabled or Config.State.JumpPowerEnabled or Config.State.NoFallDamage
	if not anyLoopActive then
		if moveConn then
			moveConn:Disconnect()
			moveConn = nil
		end
		local _, hum = getCharacterParts()
		if hum then
			hum.WalkSpeed = 16
			hum.JumpPower = 50
		end
		return
	end

	if Config.State.NoFallDamage then installNoFallHook() end
	if moveConn then return end

	moveConn = track(RunService.Heartbeat:Connect(function()
		local _, hum, hrp = getCharacterParts()
		if not hum or hum.Health <= 0 then return end

		if Config.State.WalkSpeedEnabled then hum.WalkSpeed = Config.State.WalkSpeed end
		if Config.State.JumpPowerEnabled then
			hum.UseJumpPower = true
			hum.JumpPower = Config.State.JumpPower
		end
		if Config.State.NoFallDamage and hrp then
			local vel = hrp.AssemblyLinearVelocity
			if vel.Y < -45 then
				hrp.AssemblyLinearVelocity = Vector3.new(vel.X, -20, vel.Z)
			end
			if hum:GetState() == Enum.HumanoidStateType.Freefall and vel.Y < -30 then
				hum:ChangeState(Enum.HumanoidStateType.Running)
			end
		end
	end))
end

-- ============================================================================
-- 6. X-RAY FULL-MAP ESP MODULE
local ESPModule = {}
local espFolder = Instance.new("Folder")
espFolder.Name = "Tomdz_ESP_Container"
local espThread: thread? = nil
local activeMarkers: { [Instance]: { Highlight: Highlight?, Billboard: BillboardGui, Label: TextLabel } } = {}

local function removeMarker(target: Instance)
	local m = activeMarkers[target]
	if m then
		if m.Highlight then m.Highlight:Destroy() end
		m.Billboard:Destroy()
		activeMarkers[target] = nil
	end
end

local function clearAllMarkers()
	for t in pairs(activeMarkers) do
		removeMarker(t)
	end
end

local function updateOrCreateMarker(target: Instance, labelText: string, color: Color3, dist: number?, hpText: string?, useHighlight: boolean)
	local adornee: BasePart? = nil
	if target:IsA("BasePart") then
		adornee = target
	elseif target:IsA("Model") then
		adornee = getModelRoot(target)
	end
	if not adornee or not adornee.Parent then
		removeMarker(target)
		return
	end

	local marker = activeMarkers[target]
	if not marker then
		local highlight: Highlight? = nil
		if useHighlight then
			local hl = Instance.new("Highlight")
			hl.Adornee = target
			hl.OutlineColor = Color3.new(1, 1, 1)
			hl.FillColor = color
			hl.FillTransparency = 0.55
			hl.OutlineTransparency = 0
			hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
			hl.Parent = espFolder
			highlight = hl
		end

		local billboard = Instance.new("BillboardGui")
		billboard.Name = "XRayESP_Billboard"
		billboard.Adornee = adornee
		billboard.Size = UDim2.new(0, 190, 0, 46)
		billboard.StudsOffset = Vector3.new(0, 4.0, 0)
		billboard.AlwaysOnTop = true
		billboard.MaxDistance = math.huge
		billboard.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
		billboard.Parent = espFolder

		local textLabel = Instance.new("TextLabel")
		textLabel.Size = UDim2.fromScale(1, 1)
		textLabel.BackgroundTransparency = 1
		textLabel.TextColor3 = color
		textLabel.TextStrokeColor3 = Color3.new(0, 0, 0)
		textLabel.TextStrokeTransparency = 0
		textLabel.Font = Enum.Font.GothamBold
		textLabel.TextSize = 13
		textLabel.ZIndex = 10
		textLabel.Parent = billboard

		marker = { Highlight = highlight, Billboard = billboard, Label = textLabel }
		activeMarkers[target] = marker
	end

	if marker.Billboard.Adornee ~= adornee then
		marker.Billboard.Adornee = adornee
	end
	if marker.Highlight then
		marker.Highlight.FillColor = color
		marker.Highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	end
	marker.Billboard.AlwaysOnTop = true
	marker.Billboard.MaxDistance = math.huge
	marker.Label.TextColor3 = color

	local info = labelText
	if hpText then info ..= "\n" .. hpText end
	if dist then info ..= string.format(" [%.0fm]", dist) end
	marker.Label.Text = info
end

function ESPModule.SyncState()
	local anyESP = Config.State.PlayerESP or Config.State.NPCESP or Config.State.BossESP
	if not anyESP then
		if espThread then
			task.cancel(espThread)
			espThread = nil
		end
		clearAllMarkers()
		return
	end

	if espThread then return end
	local coreGui = gethui and gethui() or LocalPlayer:WaitForChild("PlayerGui")
	espFolder.Parent = coreGui

	espThread = task.spawn(function()
		local lastFullRescan = 0
		while true do
			if os.clock() - lastFullRescan > 2.5 then
				lastFullRescan = os.clock()
				scanWorkspaceChunked()
			end

			local _, _, myHRP = getCharacterParts()
			local seen: { [Instance]: boolean } = {}
			local npcFilterLower = string.lower(string.match(Config.State.NPCFilter, "^%s*(.-)%s*$") or "all")

			if Config.State.PlayerESP then
				for _, plr in ipairs(Players:GetPlayers()) do
					if plr ~= LocalPlayer then
						local pChar = plr.Character
						local pRoot = pChar and getModelRoot(pChar) or nil
						if pChar and pRoot then
							seen[pChar] = true
							local hum = pChar:FindFirstChildOfClass("Humanoid")
							local dist = (Config.State.DistanceESP and myHRP) and (myHRP.Position - pRoot.Position).Magnitude or nil
							local hp = (Config.State.HealthESP and hum) and string.format("HP: %.0f/%.0f", hum.Health, hum.MaxHealth) or nil
							updateOrCreateMarker(pChar, plr.Name, Color3.fromRGB(80, 180, 255), dist, hp, true)
						end
					end
				end
			end

			if Config.State.NPCESP then
				for model, data in pairs(NPCCache) do
					if model.Parent and data.Root.Parent then
						local matchFilter = (npcFilterLower == "" or npcFilterLower == "all")
							or string.find(string.lower(model.Name), npcFilterLower, 1, true) ~= nil
						if matchFilter then
							seen[model] = true
							local dist = (Config.State.DistanceESP and myHRP) and (myHRP.Position - data.Root.Position).Magnitude or nil
							local hp = Config.State.HealthESP and string.format("HP: %.0f/%.0f", data.Humanoid.Health, data.Humanoid.MaxHealth) or nil
							updateOrCreateMarker(model, "[NPC] " .. data.Name, Color3.fromRGB(110, 235, 160), dist, hp, npcFilterLower ~= "all" and npcFilterLower ~= "")
						end
					end
				end
			end

			if Config.State.BossESP then
				for model, data in pairs(HostileCache) do
					if model.Parent and data.Humanoid.Health > 0 and data.Root.Parent and data.IsBoss then
						seen[model] = true
						local dist = (Config.State.DistanceESP and myHRP) and (myHRP.Position - data.Root.Position).Magnitude or nil
						local hp = Config.State.HealthESP and string.format("HP: %.0f/%.0f", data.Humanoid.Health, data.Humanoid.MaxHealth) or nil
						updateOrCreateMarker(model, "[BOSS] " .. data.CleanName, Color3.fromRGB(255, 60, 60), dist, hp, true)
					end
				end
			end

			for target in pairs(activeMarkers) do
				if not seen[target] then
					removeMarker(target)
				end
			end
			task.wait(0.45)
		end
	end)
end

function ESPModule.Stop()
	if espThread then
		task.cancel(espThread)
		espThread = nil
	end
	clearAllMarkers()
	espFolder:Destroy()
end

-- ============================================================================
-- 7. AUTO FARM, FAST ATTACK & AUTO BLOCK MODULE (code gốc)
local FarmCombatModule = {}
local fcConn: RBXScriptConnection? = nil
local trackedHumanoids: { [Humanoid]: number } = {}
local hookedEntities: { [Model]: boolean } = {}
local hookedSelfAnimators: { [Animator]: boolean } = {}
local lastBlockTime = 0
local isHoldingBlock = false
local lastSelfHp: number? = nil

local IGNORE_ANIM_KEYWORDS = {
	"idle", "walk", "run", "jump", "fall", "freefall", "climb", "swim", "sit", "land", "strafe", "sprint", "breath"
}

local function isMovementAnimation(track: AnimationTrack): boolean
	local prio = track.Priority
	if prio == Enum.AnimationPriority.Action
		or prio == Enum.AnimationPriority.Action2
		or prio == Enum.AnimationPriority.Action3
		or prio == Enum.AnimationPriority.Action4 then
		return false
	end

	local nameLower = string.lower(track.Name)
	local animObjName = track.Animation and string.lower(track.Animation.Name) or ""
	for _, kw in ipairs(IGNORE_ANIM_KEYWORDS) do
		if string.find(nameLower, kw, 1, true) or string.find(animObjName, kw, 1, true) then
			return true
		end
	end
	return false
end

local function bindSelfFastAttack(hum: Humanoid)
	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator or hookedSelfAnimators[animator] then return end
	hookedSelfAnimators[animator] = true

	animator.AnimationPlayed:Connect(function(track: AnimationTrack)
		if not Config.State.FastAttack then return end
		if not isMovementAnimation(track) then
			task.defer(function()
				pcall(function()
					track:AdjustSpeed(Config.State.AttackSpeedMult)
				end)
			end)
		end
	end)
end

local function executeBlockWindow(forceTest: boolean?)
	if not forceTest and not Config.State.AutoBlock then return end
	if not forceTest and (isHoldingBlock or (os.clock() - lastBlockTime < 0.20)) then return end
	isHoldingBlock = true
	lastBlockTime = os.clock()

	local char = LocalPlayer.Character
	if char and not char:FindFirstChildOfClass("Tool") and not isCursorOverHub() then
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.E, false, game)
		task.delay(0.02, function()
			VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.E, false, game)
		end)
	end

	local mode = Config.State.BlockMode
	local cam = workspace.CurrentCamera
	local cx = cam and (cam.ViewportSize.X * 0.5) or 500
	local cy = cam and (cam.ViewportSize.Y * 0.5) or 300

	if mode == "F" or mode == "BOTH" then
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.F, false, game)
	end
	if mode == "C" then
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.C, false, game)
	end
	if mode == "RMB" or mode == "BOTH" then
		VirtualInputManager:SendMouseButtonEvent(cx, cy, 1, true, game, 1)
	end

	local holdSec = math.clamp(Config.State.ParryWindow, 0.08, 0.15)
	task.delay(holdSec, function()
		if mode == "F" or mode == "BOTH" then
			VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.F, false, game)
		end
		if mode == "C" then
			VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.C, false, game)
		end
		if mode == "RMB" or mode == "BOTH" then
			VirtualInputManager:SendMouseButtonEvent(cx, cy, 1, false, game, 1)
		end
		isHoldingBlock = false
	end)
end

local function scheduleAutoBlock(targetModel: Model, fromAttackSignal: boolean?)
	if not Config.State.AutoBlock then return end
	local _, myHum, myHRP = getCharacterParts()
	local targetRoot = getModelRoot(targetModel)
	if not myHum or myHum.Health <= 0 or not myHRP or not targetRoot then return end

	local toPlayer = myHRP.Position - targetRoot.Position
	local dist = toPlayer.Magnitude
	if dist > Config.State.ParryRange then return end

	local dirToPlayer = dist > 0.01 and toPlayer.Unit or Vector3.zero
	local facingDot = targetRoot.CFrame.LookVector:Dot(dirToPlayer)
	if not fromAttackSignal and facingDot < 0.25 then return end

	local closingSpeed = math.max(targetRoot.AssemblyLinearVelocity.Magnitude, 24)
	local travelTime = fromAttackSignal and math.clamp(dist / closingSpeed, 0, 0.14) or 0.03
	local waitBeforeBlock = math.max(0, travelTime - Config.State.ParryLeadTime)

	if waitBeforeBlock <= 0.01 then
		executeBlockWindow(false)
	else
		task.delay(waitBeforeBlock, function()
			local _, curHum, curHRP = getCharacterParts()
			if curHum and curHum.Health > 0 and curHRP and targetRoot.Parent then
				if (curHRP.Position - targetRoot.Position).Magnitude <= Config.State.ParryRange + 4 then
					executeBlockWindow(false)
				end
			end
		end)
	end
end

local function bindBlockSensors(model: Model, hum: Humanoid)
	if hookedEntities[model] then return end
	hookedEntities[model] = true

	local animator = hum:FindFirstChildOfClass("Animator")
	if animator then
		animator.AnimationPlayed:Connect(function(track: AnimationTrack)
			if not isMovementAnimation(track) then
				scheduleAutoBlock(model, true)
			end
		end)
	end
	hum.AnimationPlayed:Connect(function(track: AnimationTrack)
		if not isMovementAnimation(track) then
			scheduleAutoBlock(model, true)
		end
	end)
	model.DescendantAdded:Connect(function(desc)
		if not Config.State.AutoBlock then return end
		if desc:IsA("Highlight") or desc:IsA("Sound") or desc:IsA("Beam") or desc:IsA("Trail") or desc:IsA("ParticleEmitter") then
			scheduleAutoBlock(model, true)
		end
	end)
end

local function attachDamagePopup(model: Model, hum: Humanoid, root: BasePart)
	if trackedHumanoids[hum] then return end
	trackedHumanoids[hum] = hum.Health
	hum.HealthChanged:Connect(function(newHp)
		local oldHp = trackedHumanoids[hum] or newHp
		local diff = oldHp - newHp
		trackedHumanoids[hum] = newHp

		if diff > 0 and model.Parent and Config.State.DamageInfo then
			local bb = Instance.new("BillboardGui")
			bb.Adornee = root
			bb.Size = UDim2.new(0, 100, 0, 30)
			bb.StudsOffset = Vector3.new(math.random(-2, 2), 2, 0)
			bb.AlwaysOnTop = true
			bb.Parent = LocalPlayer:FindFirstChild("PlayerGui")

			local lbl = Instance.new("TextLabel")
			lbl.Size = UDim2.fromScale(1, 1)
			lbl.BackgroundTransparency = 1
			lbl.Text = string.format("-%.0f", diff)
			lbl.TextColor3 = Color3.fromRGB(255, 85, 85)
			lbl.TextStrokeTransparency = 0.2
			lbl.Font = Enum.Font.GothamBlack
			lbl.TextSize = 16
			lbl.Parent = bb

			task.delay(0.75, function()
				bb:Destroy()
			end)
		end
	end)
end

local SKILL_KEYS = {
	Enum.KeyCode.One, Enum.KeyCode.Two, Enum.KeyCode.Three, Enum.KeyCode.Four,
	Enum.KeyCode.Five, Enum.KeyCode.Six, Enum.KeyCode.Seven, Enum.KeyCode.Eight,
}

local function pressSkillKey(keyCode: Enum.KeyCode)
	if isCursorOverHub() or isHoldingBlock then return end
	VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
	task.delay(0.03, function()
		VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
	end)
end

local function performAttack(char: Model)
	if isCursorOverHub() then return end

	local equippedTool = char:FindFirstChildOfClass("Tool")
	if equippedTool then
		equippedTool:Activate()
	end

	local cam = workspace.CurrentCamera
	local cx = cam and (cam.ViewportSize.X * 0.5) or 500
	local cy = cam and (cam.ViewportSize.Y * 0.5) or 300
	VirtualInputManager:SendMouseButtonEvent(cx, cy, 0, true, game, 1)
	task.delay(0.03, function()
		VirtualInputManager:SendMouseButtonEvent(cx, cy, 0, false, game, 1)
	end)
end

local function flyStepTowards(hrp: BasePart, hum: Humanoid, goalPos: Vector3, lookAtPos: Vector3, dt: number): number
	local toGoal = goalPos - hrp.Position
	local dist = toGoal.Magnitude
	hrp.AssemblyLinearVelocity = Vector3.zero
	hum.PlatformStand = false

	if dist > 1.5 then
		local step = math.min(dist, Config.State.FlySpeed * dt)
		local nextPos = hrp.Position + (toGoal.Unit * step)
		hrp.CFrame = CFrame.lookAt(nextPos, lookAtPos)
	else
		hrp.CFrame = CFrame.lookAt(goalPos, lookAtPos)
	end
	return dist
end

local function findNearestHostileFromCache(myPos: Vector3): HostileEntry?
	local bestEntry: HostileEntry? = nil
	local bestDist = math.huge

	for model, data in pairs(HostileCache) do
		if model.Parent and data.Humanoid.Health > 0 and data.Root.Parent then
			if isNPCModel(model, data.Humanoid, data.Root) then
				HostileCache[model] = nil
				continue
			end

			local d = (myPos - data.Root.Position).Magnitude
			if d < bestDist then
				bestDist = d
				bestEntry = data
			end
		end
	end

	return bestEntry
end

function FarmCombatModule.SyncState()
	local anyActive = Config.State.AutoFarm
		or Config.State.AutoSkills
		or Config.State.AutoBlock
		or Config.State.FastAttack
		or Config.State.DamageInfo
		or Config.State.TargetLock
		or Config.State.AutoAttack

	if not anyActive then
		if fcConn then
			fcConn:Disconnect()
			fcConn = nil
		end
		lastSelfHp = nil
		return
	end

	if fcConn then return end
	local lastAttack = 0
	local lastSkill = 0
	local skillIndex = 1
	local lastSensorCheck = 0
	local lastEquipCheck = 0
	local currentTarget: HostileEntry? = nil

	fcConn = RunService.Heartbeat:Connect(function(dt)
		local char, hum, hrp = getCharacterParts()
		if not char or not hrp or not hum or hum.Health <= 0 then return end

		if Config.State.AutoBlock then
			if lastSelfHp and hum.Health < lastSelfHp then
				executeBlockWindow(false)
			end
			lastSelfHp = hum.Health
		end

		if Config.State.FastAttack then
			bindSelfFastAttack(hum)
		end

		if (Config.State.AutoBlock or Config.State.DamageInfo) and (os.clock() - lastSensorCheck > 0.35) then
			lastSensorCheck = os.clock()
			for model, data in pairs(HostileCache) do
				if model.Parent and data.Humanoid.Health > 0 and data.Root.Parent then
					local d = (hrp.Position - data.Root.Position).Magnitude
					if Config.State.AutoBlock and d <= Config.State.ParryRange then
						bindBlockSensors(model, data.Humanoid)
						scheduleAutoBlock(model, false)
					end
					if Config.State.DamageInfo and d <= 60 then
						attachDamagePopup(model, data.Humanoid, data.Root)
					end
				end
			end

			if Config.State.AutoBlock then
				for _, plr in ipairs(Players:GetPlayers()) do
					if plr ~= LocalPlayer and plr.Character then
						local pHum = plr.Character:FindFirstChildOfClass("Humanoid")
						local pRoot = getModelRoot(plr.Character)
						if pHum and pHum.Health > 0 and pRoot and (hrp.Position - pRoot.Position).Magnitude <= Config.State.ParryRange then
							bindBlockSensors(plr.Character, pHum)
							scheduleAutoBlock(plr.Character, false)
						end
					end
				end
			end
		end

		if Config.State.AutoFarm or Config.State.TargetLock or Config.State.AutoAttack then
			if currentTarget and (not currentTarget.Model.Parent or currentTarget.Humanoid.Health <= 0 or isNPCModel(currentTarget.Model, currentTarget.Humanoid, currentTarget.Root)) then
				currentTarget = nil
			end

			if not currentTarget then
				currentTarget = findNearestHostileFromCache(hrp.Position)
			end
		else
			currentTarget = nil
		end

		if currentTarget and Config.State.AutoFarm then
			local targetHRP = currentTarget.Root
			local goalPos = (targetHRP.CFrame * CFrame.new(0, Config.State.FarmHeightOffset, Config.State.FarmDistance)).Position
			local lookTarget = Vector3.new(targetHRP.Position.X, hrp.Position.Y, targetHRP.Position.Z)
			flyStepTowards(hrp, hum, goalPos, lookTarget, dt)
		end

		if Config.State.TargetLock and currentTarget and workspace.CurrentCamera then
			local lockHRP = currentTarget.Root
			if (hrp.Position - lockHRP.Position).Magnitude <= 100 then
				workspace.CurrentCamera.CFrame = CFrame.lookAt(workspace.CurrentCamera.CFrame.Position, lockHRP.Position)
			end
		end

		local shouldAttack = Config.State.AutoAttack or Config.State.AutoFarm
		if shouldAttack then
			if os.clock() - lastEquipCheck > 0.8 and not char:FindFirstChildOfClass("Tool") and not isCursorOverHub() then
				lastEquipCheck = os.clock()
				VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.E, false, game)
				task.delay(0.03, function()
					VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.E, false, game)
				end)
			end

			if Config.State.AutoFarm and Config.State.AutoSkills and currentTarget ~= nil then
				if os.clock() - lastSkill >= Config.State.SkillDelay then
					lastSkill = os.clock()
					local keyToPress = SKILL_KEYS[skillIndex]
					skillIndex = (skillIndex % #SKILL_KEYS) + 1
					pressSkillKey(keyToPress)
				end
			end

			local delayTime = Config.State.FastAttack and math.max(Config.State.AttackDelay, 0.14) or Config.State.AttackDelay
			if os.clock() - lastAttack >= delayTime then
				lastAttack = os.clock()
				performAttack(char)
			end
		end
	end)
end

function FarmCombatModule.Stop()
	if fcConn then
		fcConn:Disconnect()
		fcConn = nil
	end
	isHoldingBlock = false
	lastSelfHp = nil
end

-- ============================================================================
-- 8. PLAYER STATS
-- ============================================================================
local PlayerStatsModule = {}

local function findStatValue(names: { string }): string
	local searchRoots = {
		LocalPlayer:FindFirstChild("leaderstats"),
		LocalPlayer:FindFirstChild("Data"),
		LocalPlayer:FindFirstChild("Stats"),
		LocalPlayer:FindFirstChild("PlayerData"),
		LocalPlayer.Character,
	}
	for _, root in ipairs(searchRoots) do
		if root then
			for _, desc in ipairs(root:GetDescendants()) do
				if desc:IsA("ValueBase") then
					local lower = string.lower(desc.Name)
					for _, targetName in ipairs(names) do
						if lower == targetName then
							return tostring((desc :: any).Value)
						end
					end
				end
			end
		end
	end
	return "N/A"
end

function PlayerStatsModule.GetSummary(): { [string]: string }
	local char, hum = getCharacterParts()
	local hpStr = hum and string.format("%.0f / %.0f", hum.Health, hum.MaxHealth) or "0 / 0"
	local equippedList = {}
	if char then
		for _, item in ipairs(char:GetChildren()) do
			if item:IsA("Tool") then
				table.insert(equippedList, "[Đang cầm] " .. item.Name)
			end
		end
	end
	local backpack = LocalPlayer:FindFirstChildOfClass("Backpack")
	if backpack then
		for _, item in ipairs(backpack:GetChildren()) do
			if item:IsA("Tool") then
				table.insert(equippedList, item.Name)
			end
		end
	end
	return {
		Level = tostring(LevelScanner.Level),
		EXP = findStatValue({ "exp", "xp", "experience" }),
		HP = hpStr,
		Mana = findStatValue({ "mana", "mp", "energy", "stamina" }),
		Class = findStatValue({ "class", "job", "role" }),
		Race = findStatValue({ "race", "species", "clan" }),
		Equipment = #equippedList > 0 and table.concat(equippedList, ", ") or "Trống",
	}
end

-- ============================================================================
-- 8B. HỒI SINH TẠI VỊ TRÍ CHẾT
-- Client không điều khiển được việc Server spawn nhân vật. Script ghi lại vị trí
-- ngay trước khi chết, rồi đưa nhân vật mới về vị trí đó trong ~1 giây đầu.
-- ============================================================================
if Config.State.RespawnAtDeath == nil then
	Config.State.RespawnAtDeath = false
end

local RespawnModule = {
	lastAliveCFrame = nil :: CFrame?,
	deathCFrame = nil :: CFrame?,
	started = false,
}

local function bindRespawnCharacter(char: Model)
	local hum = char:WaitForChild("Humanoid", 10)
	local hrp = char:WaitForChild("HumanoidRootPart", 10)
	if not hum or not hrp or not hum:IsA("Humanoid") or not hrp:IsA("BasePart") then return end

	-- Ghi vị trí khi còn sống (mỗi 0.2s)
	local lastSample = 0
	local sampler = RunService.Heartbeat:Connect(function()
		if os.clock() - lastSample < 0.2 then return end
		lastSample = os.clock()
		if hum.Health > 0 and hrp.Parent then
			RespawnModule.lastAliveCFrame = hrp.CFrame
		end
	end)
	track(sampler)

	track(hum.Died:Connect(function()
		sampler:Disconnect()
		if not Config.State.RespawnAtDeath then return end
		RespawnModule.deathCFrame = RespawnModule.lastAliveCFrame or (hrp.Parent and hrp.CFrame) or nil
	end))
end

local function onRespawnCharacterAdded(char: Model)
	bindRespawnCharacter(char)

	local cf = RespawnModule.deathCFrame
	if not cf or not Config.State.RespawnAtDeath then return end
	RespawnModule.deathCFrame = nil

	local hrp = char:WaitForChild("HumanoidRootPart", 10)
	if not hrp then return end

	-- Server thường đặt nhân vật ở điểm spawn vài frame sau khi tạo: đưa về vị trí cũ trong ~1 giây
	for _ = 1, 10 do
		if not isAlive or not char.Parent then break end
		char:PivotTo(cf)
		task.wait(0.1)
	end
end

function RespawnModule.Start()
	if RespawnModule.started then return end
	RespawnModule.started = true
	track(LocalPlayer.CharacterAdded:Connect(function(char)
		task.spawn(onRespawnCharacterAdded, char)
	end))
	if LocalPlayer.Character then
		task.spawn(onRespawnCharacterAdded, LocalPlayer.Character)
	end
end

addCleanup(function()
	RespawnModule.deathCFrame = nil
	RespawnModule.lastAliveCFrame = nil
end)

-- ============================================================================
-- 9. UI BUILDER (RAINBOW BORDER + MINIMIZE ORB) - bản mobile có nút nổi
-- ============================================================================
local UIBuilder = {}
local THEME = {
	Bg = Color3.fromRGB(0, 0, 0),
	Sidebar = Color3.fromRGB(18, 18, 18),
	Card = Color3.fromRGB(28, 28, 32),
	Accent = Color3.fromRGB(88, 130, 250),
	Danger = Color3.fromRGB(220, 65, 65),
	Text = Color3.fromRGB(235, 240, 248),
	SubText = Color3.fromRGB(150, 160, 180),
}

local IS_TOUCH = UserInputService.TouchEnabled and not UserInputService.MouseEnabled
local ROW_H = IS_TOUCH and 44 or 36
local BTN_H = IS_TOUCH and 40 or 34
local TEXT_SIZE = IS_TOUCH and 15 or 13
local SIDE_W = IS_TOUCH and 110 or 130
local TAB_W = SIDE_W - 16

if Config.State.FloatBtnSize == nil then
	Config.State.FloatBtnSize = 64
end

local noticeLabel: TextLabel? = nil

-- Các nút nổi: key = "DASH" | "BLOCK"
local floatGui: ScreenGui? = nil
local floatButtons: { [string]: { Frame: Frame, Button: TextButton, Lock: TextButton, Pos: Vector2, Locked: boolean, Visible: boolean } } = {}

local function syncAllModules()
	MovementModule.SyncState()
	ESPModule.SyncState()
	FarmCombatModule.SyncState()
end

local function getRainbowColor(offset: number): Color3
	return Color3.fromHSV((os.clock() * 0.25 + offset) % 1, 1, 1)
end

local function on(signal: RBXScriptSignal, fn: (...any) -> ())
	track(signal:Connect(fn))
end

local function isPointerDown(input: InputObject): boolean
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

local function isPointerMove(input: InputObject): boolean
	return input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch
end

local function isPointerUp(input: InputObject): boolean
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

local function toVector2(p: Vector3): Vector2
	return Vector2.new(p.X, p.Y)
end

local function notify(msg: string)
	if noticeLabel then noticeLabel.Text = msg end
end

local function setFeature(key: string, value: any)
	Config.State[key] = value
	local ok, err = pcall(syncAllModules)
	if not ok then
		notify("Lỗi module: " .. tostring(err))
		warn("[TOMDZ HUB] " .. tostring(err))
	end
end

local function hintFor(key: string): string?
	if key == "NoFallDamage" and typeof(hookmetamethod) ~= "function" then
		return "Executor không có hookmetamethod: chỉ giảm vận tốc rơi"
	end
	if key == "AutoFarm" and Config.State.AutoFarm then
		local lv = LevelScanner.Level
		if lv <= 0 then
			return "Chưa đọc được Level (leaderstats.Level)"
		end
		if not FarmData.GetZoneForLevel(lv) then
			return "Không có khu vực cho Level " .. lv
		end
	end
	return nil
end

-- Giữ nút nổi trong màn hình
local function clampFloatPos(p: Vector2, size: number): Vector2
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
	return Vector2.new(
		math.clamp(p.X, 0, math.max(0, vp.X - size)),
		math.clamp(p.Y, 0, math.max(0, vp.Y - size))
	)
end

local function ensureFloatGui(): ScreenGui
	if floatGui and floatGui.Parent then return floatGui end
	local parentGui = (typeof(gethui) == "function" and gethui()) or LocalPlayer:WaitForChild("PlayerGui")
	local g = Instance.new("ScreenGui")
	g.Name = "TomdzFloatGUI"
	g.ResetOnSpawn = false
	g.DisplayOrder = 1000
	g.Parent = parentGui
	floatGui = g
	return g
end

-- Hành động y hệt phím tắt trên PC
local function runFloatAction(kind: string)
	if kind == "DASH" then
		if not Config.State.InfDash then
			notify("Bật Inf Dash trước")
			return
		end
		executeInfDash()
	else
		executeBlockWindow(true)
	end
end

local function applyFloatSize()
	local s = Config.State.FloatBtnSize
	for _, entry in pairs(floatButtons) do
		entry.Frame.Size = UDim2.fromOffset(s, s)
		if entry.Lock then
			entry.Lock.Size = UDim2.fromOffset(math.floor(s * 0.5), math.floor(s * 0.3))
		end
		entry.Button.TextSize = math.max(10, math.floor(s * 0.2))
		entry.Pos = clampFloatPos(entry.Pos, s)
		entry.Frame.Position = UDim2.fromOffset(entry.Pos.X, entry.Pos.Y)
	end
end

local function createBlockCursor()
	local g = ensureFloatGui()
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
	local startPos = Vector2.new(vp.X * 0.5 + 60, vp.Y * 0.5)

	local frame = Instance.new("Frame")
	frame.Name = "Float_BLOCK_Cursor"
	frame.BackgroundTransparency = 1
	frame.Size = UDim2.fromOffset(44, 44)
	frame.Position = UDim2.fromOffset(startPos.X, startPos.Y)
	frame.Parent = g

	-- Con trỏ: chạm/bấm vào sẽ thực hiện Block như khi chạm trên mobile
	local pointer = Instance.new("TextButton")
	pointer.Size = UDim2.fromScale(1, 1)
	pointer.BackgroundTransparency = 1
	pointer.Text = "↖"
	pointer.TextColor3 = Color3.new(1, 1, 1)
	pointer.TextStrokeColor3 = Color3.new(0, 0, 0)
	pointer.TextStrokeTransparency = 0
	pointer.Font = Enum.Font.GothamBlack
	pointer.TextSize = 36
	pointer.AutoButtonColor = false
	pointer.Parent = frame

	local entry = { Frame = frame, Button = pointer, Lock = nil, Pos = Vector2.new(startPos.X, startPos.Y), Locked = false, Visible = true, IsCursor = true }
	floatButtons["BLOCK"] = entry

	local down = false
	local moved = false
	local startInput = Vector2.zero
	local startPosLocal = entry.Pos

	on(pointer.InputBegan, function(input)
		if not isPointerDown(input) then return end
		down = true
		moved = false
		startInput = toVector2(input.Position)
		startPosLocal = entry.Pos
	end)
	on(UserInputService.InputChanged, function(input)
		if not down or not isPointerMove(input) then return end
		local d = toVector2(input.Position) - startInput
		if d.Magnitude > 6 then moved = true end
		if moved then
			entry.Pos = clampFloatPos(startPosLocal + d, 44)
			frame.Position = UDim2.fromOffset(entry.Pos.X, entry.Pos.Y)
		end
	end)
	on(UserInputService.InputEnded, function(input)
		if isPointerUp(input) then
			down = false
		end
	end)
	on(pointer.MouseButton1Click, function()
		if moved then
			moved = false
			return
		end
		runFloatAction("BLOCK")
	end)
end

local function createFloatButton(kind: string)
	if kind == "BLOCK" then
		local existingCursor = floatButtons["BLOCK"]
		if existingCursor then
			existingCursor.Frame.Visible = true
			existingCursor.Visible = true
			return
		end
		createBlockCursor()
		return
	end
	local entry = floatButtons[kind]
	if entry then
		entry.Frame.Visible = true
		entry.Visible = true
		return
	end

	local g = ensureFloatGui()
	local s = Config.State.FloatBtnSize
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
	local startPos = clampFloatPos(
		Vector2.new(vp.X * 0.5 + (kind == "DASH" and -s - 16 or 16), vp.Y * 0.6),
		s
	)

	local frame = Instance.new("Frame")
	frame.Name = "Float_" .. kind
	frame.BackgroundTransparency = 1
	frame.Size = UDim2.fromOffset(s, s)
	frame.Position = UDim2.fromOffset(startPos.X, startPos.Y)
	frame.Parent = g

	local btn = Instance.new("TextButton")
	btn.Size = UDim2.fromScale(1, 1)
	btn.BackgroundColor3 = THEME.Accent
	btn.Text = kind
	btn.TextColor3 = Color3.new(1, 1, 1)
	btn.Font = Enum.Font.GothamBlack
	btn.TextSize = math.max(10, math.floor(s * 0.2))
	btn.AutoButtonColor = false
	btn.Parent = frame
	Instance.new("UICorner", btn).CornerRadius = UDim.new(1, 0)

	local lock = Instance.new("TextButton")
	lock.Size = UDim2.fromOffset(math.floor(s * 0.5), math.floor(s * 0.3))
	lock.Position = UDim2.new(1, -math.floor(s * 0.5) - 2, 0, 2)
	lock.BackgroundColor3 = Color3.fromRGB(60, 65, 80)
	lock.Text = "KHÓA"
	lock.TextColor3 = THEME.Text
	lock.Font = Enum.Font.GothamBold
	lock.TextSize = 10
	lock.AutoButtonColor = false
	lock.Parent = frame
	Instance.new("UICorner", lock).CornerRadius = UDim.new(0, 6)

	entry = { Frame = frame, Button = btn, Lock = lock, Pos = startPos, Locked = false, Visible = true }
	floatButtons[kind] = entry

	-- Kéo nút chỉ khi MỞ khóa; khi KHÓA thì chạm chỉ thực hiện hành động
	local down = false
	local moved = false
	local startInput = Vector2.zero
	local startPosLocal = startPos

	on(btn.InputBegan, function(input)
		if entry.Locked or not isPointerDown(input) then return end
		down = true
		moved = false
		startInput = toVector2(input.Position)
		startPosLocal = entry.Pos
	end)
	on(UserInputService.InputChanged, function(input)
		if not down or entry.Locked or not isPointerMove(input) then return end
		local d = toVector2(input.Position) - startInput
		if d.Magnitude > 6 then moved = true end
		if moved then
			entry.Pos = clampFloatPos(startPosLocal + d, Config.State.FloatBtnSize)
			frame.Position = UDim2.fromOffset(entry.Pos.X, entry.Pos.Y)
		end
	end)
	on(UserInputService.InputEnded, function(input)
		if isPointerUp(input) then
			down = false
		end
	end)
	on(btn.MouseButton1Click, function()
		if moved then
			moved = false
			return
		end
		runFloatAction(kind)
	end)

	on(lock.MouseButton1Click, function()
		entry.Locked = not entry.Locked
		down = false
		moved = false
		lock.Text = entry.Locked and "MỞ" or "KHÓA"
		lock.BackgroundColor3 = entry.Locked and Color3.fromRGB(200, 120, 40) or Color3.fromRGB(60, 65, 80)
		btn.BackgroundColor3 = entry.Locked and Color3.fromRGB(90, 90, 100) or THEME.Accent
		notify(entry.Locked and (kind .. ": ĐÃ KHÓA vị trí") or (kind .. ": ĐÃ MỞ, có thể kéo"))
	end)
end

local function hideFloatButton(kind: string)
	local entry = floatButtons[kind]
	if entry then
		entry.Frame.Visible = false
		entry.Visible = false
	end
end

local function isFloatShown(kind: string): boolean
	local entry = floatButtons[kind]
	return entry ~= nil and entry.Visible
end

function UIBuilder.Build(onPanicClose: () -> ())
	local parentGui = (typeof(gethui) == "function" and gethui()) or LocalPlayer:WaitForChild("PlayerGui")
	local existing = parentGui:FindFirstChild("TomdzUniversalGUI")
	if existing then existing:Destroy() end
	local oldFloat = parentGui:FindFirstChild("TomdzFloatGUI")
	if oldFloat then oldFloat:Destroy() end
	table.clear(floatButtons)
	floatGui = nil

	local screenGui = Instance.new("ScreenGui")
	screenGui.Name = "TomdzUniversalGUI"
	screenGui.ResetOnSpawn = false
	screenGui.DisplayOrder = 999
	screenGui.Parent = parentGui
	hubScreenGui = screenGui

	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
	local menuW = math.floor(math.min(560, vp.X - 12))
	local menuH = math.floor(math.min(390, vp.Y - 12))

	local main = Instance.new("Frame")
	main.Name = "MainFrame"
	main.Size = UDim2.new(0, menuW, 0, menuH)
	main.Position = UDim2.new(0.5, -menuW / 2, 0.5, -menuH / 2)
	main.BackgroundColor3 = THEME.Bg
	main.BorderSizePixel = 0
	main.Visible = true
	main.Parent = screenGui
	activeMainFrame = main
	Instance.new("UICorner", main).CornerRadius = UDim.new(0, 10)

	local rainbowStroke = Instance.new("UIStroke")
	rainbowStroke.Thickness = 3
	rainbowStroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	rainbowStroke.Parent = main

	local rainbowGradient = Instance.new("UIGradient")
	rainbowGradient.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0.00, Color3.fromRGB(255, 0, 0)),
		ColorSequenceKeypoint.new(0.17, Color3.fromRGB(255, 165, 0)),
		ColorSequenceKeypoint.new(0.34, Color3.fromRGB(255, 255, 0)),
		ColorSequenceKeypoint.new(0.50, Color3.fromRGB(0, 255, 0)),
		ColorSequenceKeypoint.new(0.67, Color3.fromRGB(0, 200, 255)),
		ColorSequenceKeypoint.new(0.84, Color3.fromRGB(130, 0, 255)),
		ColorSequenceKeypoint.new(1.00, Color3.fromRGB(255, 0, 0)),
	})
	rainbowGradient.Parent = rainbowStroke

	local orbSize = IS_TOUCH and 60 or 54
	local orb = Instance.new("TextButton")
	orb.Name = "TomdzOrb"
	orb.Size = UDim2.new(0, orbSize, 0, orbSize)
	orb.Position = UDim2.new(0, 12, 0.5, -orbSize / 2)
	orb.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	orb.Text = "T"
	orb.TextColor3 = Color3.new(1, 1, 1)
	orb.TextStrokeTransparency = 0
	orb.TextStrokeColor3 = Color3.new(0, 0, 0)
	orb.Font = Enum.Font.GothamBlack
	orb.TextSize = 24
	orb.Visible = false
	orb.AutoButtonColor = false
	orb.Parent = screenGui
	Instance.new("UICorner", orb).CornerRadius = UDim.new(1, 0)

	local orbGradient = Instance.new("UIGradient")
	orbGradient.Color = rainbowGradient.Color
	orbGradient.Parent = orb

	local orbStroke = Instance.new("UIStroke")
	orbStroke.Thickness = 3
	orbStroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	orbStroke.Parent = orb

	task.spawn(function()
		while isAlive and screenGui.Parent do
			rainbowGradient.Rotation = (os.clock() * 60) % 360
			orbGradient.Rotation = (os.clock() * 90) % 360
			task.wait(0.03)
		end
	end)

	-- TOPBAR
	local topH = IS_TOUCH and 44 or 38
	local topbar = Instance.new("Frame")
	topbar.Size = UDim2.new(1, 0, 0, topH)
	topbar.BackgroundColor3 = THEME.Sidebar
	topbar.BorderSizePixel = 0
	topbar.Parent = main
	Instance.new("UICorner", topbar).CornerRadius = UDim.new(0, 10)

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, -200, 1, 0)
	title.Position = UDim2.new(0, 14, 0, 0)
	title.BackgroundTransparency = 1
	title.Text = "TOMDZ HUB"
	title.TextColor3 = THEME.Text
	title.Font = Enum.Font.GothamBold
	title.TextSize = 14
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Parent = topbar

	local minBtn = Instance.new("TextButton")
	minBtn.Size = UDim2.new(0, IS_TOUCH and 38 or 28, 0, IS_TOUCH and 30 or 24)
	minBtn.Position = UDim2.new(1, IS_TOUCH and -128 or -110, 0.5, IS_TOUCH and -15 or -12)
	minBtn.BackgroundColor3 = THEME.Card
	minBtn.Text = "—"
	minBtn.TextColor3 = THEME.Text
	minBtn.Font = Enum.Font.GothamBold
	minBtn.TextSize = 12
	minBtn.Parent = topbar
	Instance.new("UICorner", minBtn).CornerRadius = UDim.new(0, 6)

	local deleteBtn = Instance.new("TextButton")
	deleteBtn.Size = UDim2.new(0, IS_TOUCH and 74 or 68, 0, IS_TOUCH and 30 or 24)
	deleteBtn.Position = UDim2.new(1, IS_TOUCH and -82 or -76, 0.5, IS_TOUCH and -15 or -12)
	deleteBtn.BackgroundColor3 = THEME.Danger
	deleteBtn.Text = "XÓA"
	deleteBtn.TextColor3 = Color3.new(1, 1, 1)
	deleteBtn.Font = Enum.Font.GothamBlack
	deleteBtn.TextSize = 11
	deleteBtn.Parent = topbar
	Instance.new("UICorner", deleteBtn).CornerRadius = UDim.new(0, 6)

	on(deleteBtn.MouseButton1Click, function()
		onPanicClose()
	end)

	-- KÉO MENU
	local dragging = false
	local dragStart: Vector2? = nil
	local startPos: UDim2? = nil
	on(topbar.InputBegan, function(input)
		if isPointerDown(input) then
			dragging = true
			dragStart = toVector2(input.Position)
			startPos = main.Position
		end
	end)
	on(UserInputService.InputChanged, function(input)
		if dragging and isPointerMove(input) and dragStart and startPos then
			local delta = toVector2(input.Position) - dragStart
			main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end)
	on(UserInputService.InputEnded, function(input)
		if isPointerUp(input) then
			dragging = false
		end
	end)

	local body = Instance.new("Frame")
	body.Size = UDim2.new(1, 0, 1, -topH)
	body.Position = UDim2.new(0, 0, 0, topH)
	body.BackgroundTransparency = 1
	body.Parent = main

	noticeLabel = Instance.new("TextLabel")
	noticeLabel.Size = UDim2.new(0, SIDE_W - 12, 0, 40)
	noticeLabel.Position = UDim2.new(0, 6, 1, -46)
	noticeLabel.BackgroundTransparency = 1
	noticeLabel.TextWrapped = true
	noticeLabel.TextSize = IS_TOUCH and 11 or 10
	noticeLabel.TextColor3 = THEME.SubText
	noticeLabel.Font = Enum.Font.Gotham
	noticeLabel.TextXAlignment = Enum.TextXAlignment.Left
	noticeLabel.Text = "Sẵn sàng"
	noticeLabel.Parent = main

	-- THU GỌN / MỞ LẠI
	local isMinimized = false

	local function minimizeToOrb()
		if isMinimized then return end
		isMinimized = true
		orb.Position = main.Position
		main.Visible = false
		orb.Visible = true
	end

	local function restoreFromOrb()
		if not isMinimized then return end
		isMinimized = false
		main.Position = orb.Position
		main.Visible = true
		orb.Visible = false
	end

	on(minBtn.MouseButton1Click, minimizeToOrb)

	local orbDragging = false
	local orbMoved = false
	local orbDragStart: Vector2? = nil
	local orbStartPos: UDim2? = nil
	on(orb.InputBegan, function(input)
		if isPointerDown(input) then
			orbDragging = true
			orbMoved = false
			orbDragStart = toVector2(input.Position)
			orbStartPos = orb.Position
		end
	end)
	on(UserInputService.InputChanged, function(input)
		if orbDragging and isPointerMove(input) and orbDragStart and orbStartPos then
			local delta = toVector2(input.Position) - orbDragStart
			if delta.Magnitude > 6 then orbMoved = true end
			orb.Position = UDim2.new(orbStartPos.X.Scale, orbStartPos.X.Offset + delta.X, orbStartPos.Y.Scale, orbStartPos.Y.Offset + delta.Y)
		end
	end)
	on(UserInputService.InputEnded, function(input)
		if isPointerUp(input) then
			orbDragging = false
		end
	end)
	on(orb.MouseButton1Click, function()
		if orbMoved then
			orbMoved = false
			return
		end
		restoreFromOrb()
	end)

	-- SIDEBAR
	local sidebar = Instance.new("Frame")
	sidebar.Size = UDim2.new(0, SIDE_W, 1, 0)
	sidebar.BackgroundColor3 = THEME.Sidebar
	sidebar.BorderSizePixel = 0
	sidebar.Parent = body

	local sideLayout = Instance.new("UIListLayout")
	sideLayout.Padding = UDim.new(0, 6)
	sideLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	sideLayout.Parent = sidebar

	local sidePad = Instance.new("UIPadding")
	sidePad.PaddingTop = UDim.new(0, 8)
	sidePad.Parent = sidebar

	local contentHolder = Instance.new("Frame")
	contentHolder.Size = UDim2.new(1, -(SIDE_W + 12), 1, -12)
	contentHolder.Position = UDim2.new(0, SIDE_W + 6, 0, 6)
	contentHolder.BackgroundTransparency = 1
	contentHolder.Parent = body

	local pages: { [string]: ScrollingFrame } = {}
	local tabButtons: { [string]: TextButton } = {}

	local function selectTab(name: string)
		for pName, pFrame in pairs(pages) do
			pFrame.Visible = (pName == name)
			tabButtons[pName].TextColor3 = (pName == name) and THEME.Text or THEME.SubText
			tabButtons[pName].BackgroundColor3 = (pName == name) and THEME.Accent or THEME.Card
		end
	end

	local function createPage(name: string): ScrollingFrame
		local page = Instance.new("ScrollingFrame")
		page.Name = name
		page.Size = UDim2.fromScale(1, 1)
		page.BackgroundTransparency = 1
		page.BorderSizePixel = 0
		page.ScrollBarThickness = IS_TOUCH and 6 or 4
		page.AutomaticCanvasSize = Enum.AutomaticSize.Y
		page.CanvasSize = UDim2.new(0, 0, 0, 0)
		page.Visible = false
		page.Parent = contentHolder

		local layout = Instance.new("UIListLayout")
		layout.Padding = UDim.new(0, 8)
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Parent = page

		pages[name] = page

		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(0, TAB_W, 0, IS_TOUCH and 38 or 32)
		btn.BackgroundColor3 = THEME.Card
		btn.Text = name
		btn.TextColor3 = THEME.SubText
		btn.Font = Enum.Font.GothamSemibold
		btn.TextSize = IS_TOUCH and 13 or 12
		btn.Parent = sidebar
		Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)
		tabButtons[name] = btn

		on(btn.MouseButton1Click, function()
			selectTab(name)
		end)

		return page
	end

	local function addToggle(page: ScrollingFrame, label: string, configKey: string)
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -8, 0, ROW_H)
		row.BackgroundColor3 = THEME.Card
		row.Parent = page
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -86, 1, 0)
		lbl.Position = UDim2.new(0, 12, 0, 0)
		lbl.BackgroundTransparency = 1
		lbl.Text = label
		lbl.TextColor3 = THEME.Text
		lbl.Font = Enum.Font.Gotham
		lbl.TextSize = TEXT_SIZE
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = row

		local toggleBtn = Instance.new("TextButton")
		toggleBtn.Size = UDim2.new(0, 62, 0, IS_TOUCH and 30 or 24)
		toggleBtn.Position = UDim2.new(1, -72, 0.5, IS_TOUCH and -15 or -12)
		toggleBtn.Font = Enum.Font.GothamBold
		toggleBtn.TextSize = 12
		toggleBtn.TextColor3 = Color3.new(1, 1, 1)
		toggleBtn.Parent = row
		Instance.new("UICorner", toggleBtn).CornerRadius = UDim.new(0, 6)

		local function refresh()
			local active = Config.State[configKey] == true
			toggleBtn.Text = active and "ON" or "OFF"
			toggleBtn.BackgroundColor3 = active and THEME.Accent or Color3.fromRGB(60, 65, 80)
		end

		on(toggleBtn.MouseButton1Click, function()
			local newVal = Config.State[configKey] ~= true
			setFeature(configKey, newVal)
			refresh()
			notify(hintFor(configKey) or string.format("%s: %s", label, newVal and "ĐÃ BẬT" or "ĐÃ TẮT"))
		end)

		refresh()
	end

	-- Hàng tạo/ẩn nút nổi
	local function addFloatRow(page: ScrollingFrame, kind: string, label: string)
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -8, 0, ROW_H)
		row.BackgroundColor3 = THEME.Card
		row.Parent = page
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -110, 1, 0)
		lbl.Position = UDim2.new(0, 12, 0, 0)
		lbl.BackgroundTransparency = 1
		lbl.Text = label
		lbl.TextColor3 = THEME.Text
		lbl.Font = Enum.Font.Gotham
		lbl.TextSize = TEXT_SIZE
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = row

		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(0, 96, 0, IS_TOUCH and 30 or 24)
		btn.Position = UDim2.new(1, -106, 0.5, IS_TOUCH and -15 or -12)
		btn.Font = Enum.Font.GothamBold
		btn.TextSize = 12
		btn.TextColor3 = Color3.new(1, 1, 1)
		btn.Parent = row
		Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)

		local function refresh()
			local shown = isFloatShown(kind)
			btn.Text = shown and "ẨN NÚT" or "TẠO NÚT"
			btn.BackgroundColor3 = shown and Color3.fromRGB(60, 65, 80) or THEME.Accent
		end

		on(btn.MouseButton1Click, function()
			if isFloatShown(kind) then
				hideFloatButton(kind)
			else
				createFloatButton(kind)
			end
			refresh()
		end)

		refresh()
	end

	local function addCycleButton(page: ScrollingFrame, label: string, configKey: string, optionsOrGetter: { string } | () -> { string }): () -> ()
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -8, 0, ROW_H)
		row.BackgroundColor3 = THEME.Card
		row.Parent = page
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -140, 1, 0)
		lbl.Position = UDim2.new(0, 12, 0, 0)
		lbl.BackgroundTransparency = 1
		lbl.Text = label
		lbl.TextColor3 = THEME.Text
		lbl.Font = Enum.Font.Gotham
		lbl.TextSize = TEXT_SIZE
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = row

		local modeBtn = Instance.new("TextButton")
		modeBtn.Size = UDim2.new(0, 120, 0, IS_TOUCH and 30 or 24)
		modeBtn.Position = UDim2.new(1, -130, 0.5, IS_TOUCH and -15 or -12)
		modeBtn.BackgroundColor3 = THEME.Accent
		modeBtn.Font = Enum.Font.GothamBold
		modeBtn.TextSize = 11
		modeBtn.TextColor3 = Color3.new(1, 1, 1)
		modeBtn.TextTruncate = Enum.TextTruncate.AtEnd
		modeBtn.Parent = row
		Instance.new("UICorner", modeBtn).CornerRadius = UDim.new(0, 6)

		local function refresh()
			modeBtn.Text = tostring(Config.State[configKey])
		end

		on(modeBtn.MouseButton1Click, function()
			local opts = type(optionsOrGetter) == "function" and (optionsOrGetter :: () -> { string })() or (optionsOrGetter :: { string })
			if #opts == 0 then opts = { "ALL" } end
			local idx = table.find(opts, Config.State[configKey]) or 0
			setFeature(configKey, opts[(idx % #opts) + 1])
			refresh()
		end)

		refresh()
		return refresh
	end

	local function addTextInput(page: ScrollingFrame, label: string, configKey: string, placeholder: string, onChanged: (() -> ())?)
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -8, 0, ROW_H)
		row.BackgroundColor3 = THEME.Card
		row.Parent = page
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(0.5, -6, 1, 0)
		lbl.Position = UDim2.new(0, 12, 0, 0)
		lbl.BackgroundTransparency = 1
		lbl.Text = label
		lbl.TextColor3 = THEME.Text
		lbl.Font = Enum.Font.Gotham
		lbl.TextSize = TEXT_SIZE
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = row

		local box = Instance.new("TextBox")
		box.Size = UDim2.new(0.5, -12, 0, IS_TOUCH and 30 or 24)
		box.Position = UDim2.new(0.5, 0, 0.5, IS_TOUCH and -15 or -12)
		box.BackgroundColor3 = Color3.fromRGB(45, 50, 65)
		box.Text = tostring(Config.State[configKey])
		box.PlaceholderText = placeholder
		box.TextColor3 = THEME.Text
		box.Font = Enum.Font.GothamSemibold
		box.TextSize = 12
		box.ClearTextOnFocus = false
		box.Parent = row
		Instance.new("UICorner", box).CornerRadius = UDim.new(0, 6)

		on(box.FocusLost, function()
			local txt = string.match(box.Text, "^%s*(.-)%s*$") or ""
			setFeature(configKey, (txt == "") and "ALL" or txt)
			box.Text = tostring(Config.State[configKey])
			if onChanged then onChanged() end
		end)
	end

	local function addButton(page: ScrollingFrame, label: string, callback: () -> ())
		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(1, -8, 0, BTN_H)
		btn.BackgroundColor3 = THEME.Accent
		btn.Text = label
		btn.TextColor3 = Color3.new(1, 1, 1)
		btn.Font = Enum.Font.GothamBold
		btn.TextSize = TEXT_SIZE
		btn.TextTruncate = Enum.TextTruncate.AtEnd
		btn.Parent = page
		Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)
		on(btn.MouseButton1Click, callback)
	end

	-- Thanh trượt: chạm hoặc kéo; onChanged chạy sau mỗi lần đổi giá trị
	local function addSlider(page: ScrollingFrame, label: string, configKey: string, minVal: number, maxVal: number, step: number, onChanged: (() -> ())?)
		local box = Instance.new("Frame")
		box.Size = UDim2.new(1, -8, 0, IS_TOUCH and 54 or 48)
		box.BackgroundColor3 = THEME.Card
		box.Parent = page
		Instance.new("UICorner", box).CornerRadius = UDim.new(0, 6)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -20, 0, 22)
		lbl.Position = UDim2.new(0, 10, 0, 2)
		lbl.BackgroundTransparency = 1
		lbl.TextColor3 = THEME.Text
		lbl.Font = Enum.Font.Gotham
		lbl.TextSize = TEXT_SIZE - 1
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.Parent = box

		local bar = Instance.new("TextButton")
		bar.Size = UDim2.new(1, -20, 0, IS_TOUCH and 14 or 10)
		bar.Position = UDim2.new(0, 10, 0, IS_TOUCH and 32 or 28)
		bar.BackgroundColor3 = Color3.fromRGB(50, 55, 70)
		bar.Text = ""
		bar.AutoButtonColor = false
		bar.Parent = box
		Instance.new("UICorner", bar).CornerRadius = UDim.new(1, 0)

		local fill = Instance.new("Frame")
		fill.BackgroundColor3 = THEME.Accent
		fill.BorderSizePixel = 0
		fill.Parent = bar
		Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)

		local function updateVisual()
			local val = tonumber(Config.State[configKey]) or minVal
			local alpha = math.clamp((val - minVal) / (maxVal - minVal), 0, 1)
			fill.Size = UDim2.fromScale(alpha, 1)
			lbl.Text = string.format("%s: %s", label, tostring(val))
		end

		local sliding = false
		local function setFromPointer(x: number)
			local alpha = math.clamp((x - bar.AbsolutePosition.X) / bar.AbsoluteSize.X, 0, 1)
			local raw = minVal + (maxVal - minVal) * alpha
			local snapped = math.floor(raw / step + 0.5) * step
			Config.State[configKey] = math.clamp(tonumber(string.format("%.2f", snapped)) or minVal, minVal, maxVal)
			updateVisual()
			if onChanged then onChanged() end
		end

		on(bar.InputBegan, function(inp)
			if isPointerDown(inp) then
				sliding = true
				setFromPointer(inp.Position.X)
			end
		end)
		on(UserInputService.InputChanged, function(inp)
			if sliding and isPointerMove(inp) then
				setFromPointer(inp.Position.X)
			end
		end)
		on(UserInputService.InputEnded, function(inp)
			if isPointerUp(inp) then
				sliding = false
			end
		end)

		updateVisual()
	end

	-- ===================== FARM =====================
	local farmPage = createPage("FARM")

	local farmInfo = Instance.new("TextLabel")
	farmInfo.LayoutOrder = -1
	farmInfo.Size = UDim2.new(1, -8, 0, IS_TOUCH and 74 or 64)
	farmInfo.BackgroundColor3 = THEME.Card
	farmInfo.TextColor3 = THEME.Text
	farmInfo.Font = Enum.Font.GothamMedium
	farmInfo.TextSize = IS_TOUCH and 13 or 12
	farmInfo.TextXAlignment = Enum.TextXAlignment.Left
	farmInfo.TextYAlignment = Enum.TextYAlignment.Center
	farmInfo.Text = "Đang quét Level..."
	farmInfo.Parent = farmPage
	Instance.new("UICorner", farmInfo).CornerRadius = UDim.new(0, 6)
	local farmInfoPad = Instance.new("UIPadding")
	farmInfoPad.PaddingLeft = UDim.new(0, 12)
	farmInfoPad.Parent = farmInfo

	addToggle(farmPage, "Auto Farm (Tự chọn khu vực theo Level)", "AutoFarm")
	addToggle(farmPage, "Auto Skills 1-8 (Tự bấm 12345678 khi Auto Farm)", "AutoSkills")
	addSlider(farmPage, "Nhịp bấm Skill (giây)", "SkillDelay", 0.08, 1.5, 0.05)
	addSlider(farmPage, "Khoảng cách áp sát (Farm Distance)", "FarmDistance", 1.0, 8.0, 0.2)
	addSlider(farmPage, "Độ cao áp sát (Height Offset)", "FarmHeightOffset", -4, 10, 1)
	addSlider(farmPage, "Tốc độ bay (Fly Speed)", "FlySpeed", 30, 200, 5)

	-- ===================== MOVEMENT =====================
	local movePage = createPage("MOVEMENT")
	addToggle(movePage, "Inf Dash (Lướt không hồi chiêu)", "InfDash")
	addToggle(movePage, "Hồi sinh tại vị trí chết", "RespawnAtDeath")
	addFloatRow(movePage, "DASH", "Nút lướt (DASH)")
	addSlider(movePage, "Kích thước nút nổi", "FloatBtnSize", 40, 120, 4, applyFloatSize)
	addCycleButton(movePage, "Phím Dash", "DashKey", { "Q", "LeftShift", "LeftControl" })
	addSlider(movePage, "Dash Power (Lực lướt)", "DashPower", 40, 180, 5)
	addToggle(movePage, "No Fall Damage (Không sát thương rơi)", "NoFallDamage")
	addToggle(movePage, "Bật tùy chỉnh WalkSpeed", "WalkSpeedEnabled")
	addSlider(movePage, "WalkSpeed", "WalkSpeed", 16, 120, 1)
	addToggle(movePage, "Bật tùy chỉnh JumpPower", "JumpPowerEnabled")
	addSlider(movePage, "JumpPower", "JumpPower", 50, 200, 5)
	addButton(movePage, "Save Position (Lưu tọa độ hiện tại)", function()
		MovementModule.SavePosition()
		notify("Đã lưu vị trí")
	end)
	addButton(movePage, "Return Position (Quay lại vị trí đã lưu)", function()
		if not Config.State.SavedCFrame then
			notify("Chưa lưu vị trí")
			return
		end
		MovementModule.ReturnPosition()
	end)
	for locName, locCFrame in pairs(MovementModule.GetDiscoveredLocations()) do
		addButton(movePage, "Teleport -> " .. locName, function()
			MovementModule.TeleportToCFrame(locCFrame)
		end)
	end

	addButton(movePage, "Teleport -> quái khu vực hiện tại", function()
		local zone = FarmData.GetZoneForLevel(LevelScanner.Level)
		if not zone then
			notify("Chưa có khu vực cho Level này")
			return
		end
		local _, _, hrp = getCharacterParts()
		if not hrp then return end
		local best, bestD = nil, math.huge
		for _, data in pairs(HostileCache) do
			if data.Model.Parent and data.Humanoid.Health > 0 and data.Root.Parent and FarmData.IsMobInZone(data.CleanName, zone) then
				local d = (hrp.Position - data.Root.Position).Magnitude
				if d < bestD then
					best, bestD = data, d
				end
			end
		end
		if not best then
			notify("Không thấy quái của " .. zone.Name)
			return
		end
		MovementModule.TeleportToCFrame(best.Root.CFrame)
		notify("Đã dịch chuyển tới " .. best.CleanName)
	end)

	-- ===================== COMBAT =====================
	local combatPage = createPage("COMBAT")
	addFloatRow(combatPage, "BLOCK", "Con trỏ chặn (BLOCK)")
	addToggle(combatPage, "Fast Attack (Tăng tốc animation đòn đánh)", "FastAttack")
	addSlider(combatPage, "Tốc độ đánh (Multiplier)", "AttackSpeedMult", 1.0, 4.0, 0.2)
	addSlider(combatPage, "Auto Attack Delay (giây)", "AttackDelay", 0.14, 1.0, 0.02)
	addToggle(combatPage, "Auto Attack (Tự động đánh liên tục)", "AutoAttack")
	addToggle(combatPage, "Target Lock (Khóa camera mục tiêu)", "TargetLock")
	addToggle(combatPage, "Auto Block (Cửa sổ 0.15s - No KB/Ragdoll)", "AutoBlock")
	addCycleButton(combatPage, "Phím Block", "BlockMode", { "F", "RMB", "BOTH", "C" })
	addSlider(combatPage, "Parry Window (giây - tối đa 0.15s)", "ParryWindow", 0.08, 0.15, 0.01)
	addSlider(combatPage, "Parry Lead Time (giây)", "ParryLeadTime", 0.0, 0.12, 0.01)
	addSlider(combatPage, "Parry Range (Studs)", "ParryRange", 8, 35, 1)
	addToggle(combatPage, "Damage Info (Hiển thị sát thương)", "DamageInfo")
	addToggle(combatPage, "Cooldown Tracker (Theo dõi hồi chiêu)", "CooldownTracker")

	-- ===================== ESP =====================
	local espPage = createPage("ESP")
	addToggle(espPage, "Player ESP (X-Ray Toàn bản đồ)", "PlayerESP")
	addToggle(espPage, "NPC ESP (X-Ray Toàn bản đồ)", "NPCESP")
	local refreshNPCFilterBtn = addCycleButton(espPage, "Chọn loại NPC (Bấm đổi)", "NPCFilter", getUniqueNPCTypes)
	addTextInput(espPage, "Hoặc nhập tên NPC:", "NPCFilter", "ALL / Garrick...", function()
		refreshNPCFilterBtn()
	end)
	addToggle(espPage, "Boss ESP (X-Ray Toàn bản đồ)", "BossESP")
	addToggle(espPage, "Distance ESP (Hiển thị khoảng cách)", "DistanceESP")
	addToggle(espPage, "Health ESP (Hiển thị máu mục tiêu)", "HealthESP")

	-- ===================== PLAYER =====================
	local playerPage = createPage("PLAYER")
	local statsLabel = Instance.new("TextLabel")
	statsLabel.Size = UDim2.new(1, -8, 0, 220)
	statsLabel.BackgroundColor3 = THEME.Card
	statsLabel.TextColor3 = THEME.Text
	statsLabel.Font = Enum.Font.GothamMedium
	statsLabel.TextSize = TEXT_SIZE - 1
	statsLabel.TextXAlignment = Enum.TextXAlignment.Left
	statsLabel.TextYAlignment = Enum.TextYAlignment.Top
	statsLabel.TextWrapped = true
	statsLabel.Parent = playerPage
	Instance.new("UICorner", statsLabel).CornerRadius = UDim.new(0, 6)
	local statsPad = Instance.new("UIPadding")
	statsPad.PaddingLeft = UDim.new(0, 12)
	statsPad.PaddingTop = UDim.new(0, 12)
	statsPad.Parent = statsLabel

	-- ===================== SETTINGS =====================
	local settingsPage = createPage("SETTINGS")
	addButton(settingsPage, "Lưu cấu hình hiện tại (Save Config)", function()
		Config.Save()
		notify("Đã lưu cấu hình")
	end)
	addButton(settingsPage, "XÓA GUI (Tắt toàn bộ & dọn dẹp)", function()
		onPanicClose()
	end)

	task.spawn(function()
		while isAlive and screenGui.Parent do
			local lv = LevelScanner.Level
			local recommended = FarmData.GetZoneForLevel(lv)
			local zoneText = recommended
				and string.format("%s (Lv %d-%d)", recommended.Name, recommended.Min, recommended.Max)
				or "Chưa có khu vực phù hợp"
			farmInfo.Text = string.format(
				"Level hiện tại: %d\nKhu vực phù hợp: %s\nTrạng thái: %s",
				lv, zoneText, (Config.State.AutoFarm and "Auto Farm BẬT" or "Auto Farm TẮT")
			)

			if playerPage.Visible then
				local info = PlayerStatsModule.GetSummary()
				statsLabel.Text = string.format(
					"• Level: %s  |  EXP: %s\n\n• HP: %s  |  Mana: %s\n\n• Class: %s  |  Race: %s\n\n• Trang bị & Túi đồ:\n  %s",
					info.Level, info.EXP, info.HP, info.Mana, info.Class, info.Race, info.Equipment
				)
			end
			task.wait(0.5)
		end
	end)

	-- Dọn GUI nổi khi XÓA
	addCleanup(function()
		if floatGui then
			pcall(function() floatGui:Destroy() end)
			floatGui = nil
		end
		table.clear(floatButtons)
	end)

	selectTab("FARM")
	return screenGui
end

-- ============================================================================
-- 10. INIT & SHUTDOWN
-- ============================================================================
local function shutdown()
	if not isAlive then return end
	isAlive = false

	for k, v in pairs(Config.State) do
		if type(v) == "boolean" then
			Config.State[k] = false
		end
	end

	syncAllModules()
	ESPModule.Stop()
	FarmCombatModule.Stop()
	stopEntityCaches()
	LevelScanner.Stop()

	for _, bb in ipairs(activePopups) do
		pcall(function() bb:Destroy() end)
	end
	table.clear(activePopups)

	disconnectAll()
	runCleanups()
	pcall(function() espFolder:Destroy() end)

	if hubScreenGui then
		pcall(function() hubScreenGui:Destroy() end)
		hubScreenGui = nil
	end

	local g = getgenv and getgenv() or nil
	if g then g.TOMDZ_CLEANUP = nil end
end

local function init()
	Config.Load()
	LevelScanner.Start()
	initEntityCaches()
	RespawnModule.Start()
	UIBuilder.Build(shutdown)
	syncAllModules()

	local g = getgenv and getgenv() or nil
	if g then g.TOMDZ_CLEANUP = shutdown end
end

addCleanup(LevelScanner.Stop)
addCleanup(function() table.clear(LevelScanner.Listeners) end)

local ok, err = xpcall(init, debug.traceback)
if not ok then
	warn("[TOMDZ HUB] Lỗi khởi chạy:\n" .. tostring(err))
end
