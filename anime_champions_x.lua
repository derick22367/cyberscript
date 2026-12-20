-- Anime Champions X: automação com interface
-- Build do jogo: NÃO MEDIDO. Todo valor do jogo está em Config e começa como nil (= bloqueado).

local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local CoreGui = game:GetService("CoreGui")

local lp = Players.LocalPlayer

----------------------------------------------------------------------
-- CONFIG: valores do jogo. nil = não medido, a função que depende dele fica bloqueada.
----------------------------------------------------------------------
local Config = {
	-- Caminho até a pasta que contém os inimigos, a partir de game. Medir com Dex.
	-- Formato: {"Workspace", "<pasta>", "<subpasta>"}
	EnemyContainerPath = nil,
	-- Opcional: pasta de inimigos usada só no modo defense (se for diferente da normal).
	DefenseEnemyContainerPath = nil,
	-- true se os inimigos ficam em subpastas e precisam de GetDescendants.
	UseDescendants = false,

	-- function(model) -> boolean. Diz se o modelo é um baú de gema. Medir com Dex.
	IsChest = nil,
	-- Opcional: function(model) -> boolean. Padrão: Humanoid existe e Health > 0.
	IsAlive = nil,

	-- function(target). Executa um ataque no alvo. Medir com Remote Spy (nome e argumentos).
	Attack = nil,

	-- function() -> boolean. Retorna true enquanto uma defense está em andamento.
	DefenseIsActive = nil,
	-- function(). Inicia uma defense (remote ou teleporte). Medir com Remote Spy.
	DefenseStart = nil,

	-- Parâmetros de comportamento (não calibrados).
	StandOffset = Vector3.new(0, 0, 4),
	MoveSpeed = 80,               -- studs por segundo
	ActionDelay = { 0.25, 0.45 }, -- intervalo aleatório entre ações, em segundos
	DefenseRetryDelay = 8,        -- segundos entre tentativas de iniciar defense
	PanicKey = Enum.KeyCode.End,  -- para tudo e remove a interface

	-- function() -> {Instance}. Retorna os modelos das SUAS unidades. Medir com Dex.
	GetMyUnits = nil,
	UnitRadius = 5, -- raio do círculo de unidades ao redor do personagem
	MaxUnits = 12,
}

-- Permite preencher o Config de fora, antes do loadstring:
-- getgenv().ACX_Config = { EnemyContainerPath = {...}, Attack = function(t) ... end }
local override = (getgenv and getgenv().ACX_Config) or {}
for k, v in pairs(override) do
	Config[k] = v
end

----------------------------------------------------------------------
-- Estado
----------------------------------------------------------------------
local State = {
	alive = true,
	antiAfk = true,
	autoFarm = false,
	autoDefense = false,
	chestPriority = true,
	unitsFollow = true,
}

local connections = {}
local gui, statusLabel
local lastDefenseStart = 0

local function setStatus(text)
	if statusLabel then
		statusLabel.Text = "Status: " .. text
	end
end

local function jitter()
	local a, b = Config.ActionDelay[1], Config.ActionDelay[2]
	task.wait(a + math.random() * (b - a))
end

----------------------------------------------------------------------
-- Funções puras e utilidades
----------------------------------------------------------------------
local function resolvePath(path)
	local cur = game
	for _, name in ipairs(path) do
		cur = cur:FindFirstChild(name)
		if not cur then
			return nil
		end
	end
	return cur
end

local function getRoot()
	local char = lp.Character
	return char and char:FindFirstChild("HumanoidRootPart")
end

local function isAlive(model)
	if Config.IsAlive then
		local ok, res = pcall(Config.IsAlive, model)
		return ok and res == true
	end
	local hum = model:FindFirstChildOfClass("Humanoid")
	return hum ~= nil and hum.Health > 0
end

local function isChest(model)
	if not Config.IsChest then
		return false
	end
	local ok, res = pcall(Config.IsChest, model)
	return ok and res == true
end

local function missingFor(feature)
	local m = {}
	if not Config.EnemyContainerPath then m[#m + 1] = "EnemyContainerPath" end
	if not Config.Attack then m[#m + 1] = "Attack" end
	if State.chestPriority and not Config.IsChest then m[#m + 1] = "IsChest" end
	if feature == "defense" then
		if not Config.DefenseIsActive then m[#m + 1] = "DefenseIsActive" end
		if not Config.DefenseStart then m[#m + 1] = "DefenseStart" end
	end
	return m
end

-- Retorna alvos vivos ordenados: baús primeiro (se ativado), depois por distância.
local function getTargets(path)
	local container = resolvePath(path)
	local root = getRoot()
	if not container or not root then
		return {}
	end
	local items = Config.UseDescendants and container:GetDescendants() or container:GetChildren()
	local list = {}
	for _, inst in ipairs(items) do
		if inst:IsA("Model") and isAlive(inst) then
			local ok, pivot = pcall(inst.GetPivot, inst)
			if ok then
				list[#list + 1] = {
					model = inst,
					dist = (pivot.Position - root.Position).Magnitude,
					chest = State.chestPriority and isChest(inst),
				}
			end
		end
	end
	table.sort(list, function(a, b)
		if a.chest ~= b.chest then
			return a.chest
		end
		return a.dist < b.dist
	end)
	return list
end

local function moveNear(model)
	local root = getRoot()
	if not root then
		return false
	end
	local ok, pivot = pcall(model.GetPivot, model)
	if not ok then
		return false
	end
	local goal = pivot * CFrame.new(Config.StandOffset)
	local dist = (goal.Position - root.Position).Magnitude
	if dist < 6 then
		return true
	end
	local duration = math.clamp(dist / Config.MoveSpeed, 0.05, 8)
	TweenService:Create(root, TweenInfo.new(duration, Enum.EasingStyle.Linear), { CFrame = goal }):Play()
	task.wait(duration)
	return true
end

----------------------------------------------------------------------
-- Ciclo principal
----------------------------------------------------------------------
-- Reposiciona as unidades em círculo ao redor do personagem. Retorna false se não pôde rodar.
local function followUnits()
	if not State.unitsFollow or not Config.GetMyUnits then
		return false
	end
	local root = getRoot()
	if not root then
		return false
	end
	local ok, units = pcall(Config.GetMyUnits)
	if not ok or type(units) ~= "table" then
		return false
	end
	local count = math.min(#units, Config.MaxUnits)
	for i = 1, count do
		local u = units[i]
		if typeof(u) == "Instance" and u.Parent then
			local angle = (i / count) * math.pi * 2
			local offset = Vector3.new(math.cos(angle) * Config.UnitRadius, 0, math.sin(angle) * Config.UnitRadius)
			pcall(u.PivotTo, u, root.CFrame + offset)
		end
	end
	return true
end

local function runCycle()
	local feature
	if State.autoDefense then
		feature = "defense"
	elseif State.autoFarm then
		feature = "farm"
	else
		setStatus("parado")
		return
	end

	local miss = missingFor(feature)
	if #miss > 0 then
		setStatus("BLOQUEADO, falta em Config: " .. table.concat(miss, ", "))
		return
	end

	if feature == "defense" then
		local ok, active = pcall(Config.DefenseIsActive)
		if not ok then
			setStatus("erro em DefenseIsActive")
			return
		end
		if not active then
			if os.clock() - lastDefenseStart >= Config.DefenseRetryDelay then
				lastDefenseStart = os.clock()
				local okStart = pcall(Config.DefenseStart)
				setStatus(okStart and "iniciando defense" or "erro em DefenseStart")
			else
				setStatus("aguardando para repetir defense")
			end
			return
		end
	end

	local path = (feature == "defense" and Config.DefenseEnemyContainerPath) or Config.EnemyContainerPath
	local targets = getTargets(path)
	local t = targets[1]
	if not t then
		setStatus("sem alvos vivos na pasta configurada")
		return
	end

	setStatus((t.chest and "baú de gema" or "inimigo") .. ", " .. #targets .. " alvos")
	local moved = moveNear(t.model)
	if moved then
		if State.unitsFollow and not Config.GetMyUnits then
			setStatus("units: GetMyUnits não medido, unidades não acompanham")
		end
		followUnits()
	end
	if moved and isAlive(t.model) then
		pcall(Config.Attack, t.model)
	end
end

----------------------------------------------------------------------
-- Interface
----------------------------------------------------------------------
local function buildGui(onClose)
	local parent = (gethui and gethui()) or CoreGui
	gui = Instance.new("ScreenGui")
	gui.Name = "ACX_Panel"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 999
	gui.Parent = parent

	local WIDTH, HEADER_H, BTN_H, GAP, STATUS_H, PAD = 270, 40, 38, 6, 56, 8
	local TOGGLE_COUNT = 5
	local bodyH = PAD + TOGGLE_COUNT * (BTN_H + GAP) + STATUS_H + PAD

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(WIDTH, HEADER_H + bodyH)
	frame.AnchorPoint = Vector2.new(1, 0)
	frame.Position = UDim2.new(1, -10, 0, 60) -- canto superior direito, longe dos botões do Roblox
	frame.BackgroundColor3 = Color3.fromRGB(24, 24, 30)
	frame.Active = true
	frame.Parent = gui
	Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)

	-- Cabeçalho: serve de alça de arrasto (mouse ou toque) e tem minimizar e fechar.
	local header = Instance.new("Frame")
	header.Size = UDim2.new(1, 0, 0, HEADER_H)
	header.BackgroundColor3 = Color3.fromRGB(36, 36, 46)
	header.Parent = frame
	Instance.new("UICorner", header).CornerRadius = UDim.new(0, 8)

	local title = Instance.new("TextLabel")
	title.Position = UDim2.new(0, 10, 0, 0)
	title.Size = UDim2.new(1, -92, 1, 0)
	title.BackgroundTransparency = 1
	title.Text = "Anime Champions X"
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.TextColor3 = Color3.new(1, 1, 1)
	title.Font = Enum.Font.GothamBold
	title.TextSize = 15
	title.Parent = header

	local function headerButton(text, xOffset, color)
		local b = Instance.new("TextButton")
		b.Size = UDim2.fromOffset(36, 34)
		b.Position = UDim2.new(1, xOffset, 0, 3)
		b.BackgroundColor3 = color
		b.Text = text
		b.Font = Enum.Font.GothamBold
		b.TextSize = 18
		b.TextColor3 = Color3.new(1, 1, 1)
		b.Parent = header
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
		return b
	end
	local minBtn = headerButton("-", -80, Color3.fromRGB(70, 70, 85))
	local closeBtn = headerButton("X", -40, Color3.fromRGB(170, 55, 55))

	-- Arrasto manual: funciona com mouse e com toque.
	local dragging, dragStart, startPos = false, nil, nil
	header.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
				end
			end)
		end
	end)
	connections[#connections + 1] = UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch) then
			local d = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
				startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)

	local body = Instance.new("Frame")
	body.Position = UDim2.new(0, 0, 0, HEADER_H)
	body.Size = UDim2.new(1, 0, 0, bodyH)
	body.BackgroundTransparency = 1
	body.Parent = frame

	local function addToggle(index, label, key)
		local btn = Instance.new("TextButton")
		btn.Size = UDim2.new(1, -20, 0, BTN_H)
		btn.Position = UDim2.new(0, 10, 0, PAD + (index - 1) * (BTN_H + GAP))
		btn.Font = Enum.Font.Gotham
		btn.TextSize = 14
		btn.TextColor3 = Color3.new(1, 1, 1)
		btn.Parent = body
		Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)
		local function refresh()
			btn.Text = label .. ": " .. (State[key] and "ON" or "OFF")
			btn.BackgroundColor3 = State[key] and Color3.fromRGB(40, 140, 80) or Color3.fromRGB(60, 60, 70)
		end
		btn.Activated:Connect(function()
			State[key] = not State[key]
			refresh()
		end)
		refresh()
	end

	addToggle(1, "Anti-AFK", "antiAfk")
	addToggle(2, "Auto farm", "autoFarm")
	addToggle(3, "Auto defense (repete)", "autoDefense")
	addToggle(4, "Prioridade baú de gema", "chestPriority")
	addToggle(5, "Unidades acompanham", "unitsFollow")

	statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -20, 0, STATUS_H)
	statusLabel.Position = UDim2.new(0, 10, 0, PAD + TOGGLE_COUNT * (BTN_H + GAP))
	statusLabel.BackgroundTransparency = 1
	statusLabel.TextWrapped = true
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.TextYAlignment = Enum.TextYAlignment.Top
	statusLabel.TextColor3 = Color3.fromRGB(200, 200, 210)
	statusLabel.Font = Enum.Font.Gotham
	statusLabel.TextSize = 13
	statusLabel.Text = "Status: iniciando"
	statusLabel.Parent = body

	local minimized = false
	minBtn.Activated:Connect(function()
		minimized = not minimized
		body.Visible = not minimized
		frame.Size = UDim2.fromOffset(WIDTH, minimized and HEADER_H or (HEADER_H + bodyH))
		minBtn.Text = minimized and "+" or "-"
	end)
	closeBtn.Activated:Connect(onClose)
end

----------------------------------------------------------------------
-- Inicialização e limpeza (mesmo caminho para pânico e encerramento)
----------------------------------------------------------------------
local function shutdown()
	State.alive = false
	for _, c in ipairs(connections) do
		c:Disconnect()
	end
	if gui then
		gui:Destroy()
	end
end

buildGui(shutdown)

-- Anti-AFK: responde ao evento Idled do cliente.
connections[#connections + 1] = lp.Idled:Connect(function()
	if State.antiAfk then
		VirtualUser:CaptureController()
		VirtualUser:ClickButton2(Vector2.new())
	end
end)

connections[#connections + 1] = UserInputService.InputBegan:Connect(function(input, processed)
	if not processed and input.KeyCode == Config.PanicKey then
		shutdown()
	end
end)

task.spawn(function()
	while State.alive do
		local ok, err = pcall(runCycle)
		if not ok then
			setStatus("erro: " .. tostring(err))
		end
		jitter()
	end
end)
