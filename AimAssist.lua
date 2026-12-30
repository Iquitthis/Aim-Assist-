-- Check for table that is shared between executions.
if not shared then
	return warn("No shared, no script.")
end

-- Detach the previous run before this one starts.
if shared.AimAssist then
	shared.AimAssist.detach()
end

-- Services.
local playersService = game:GetService("Players")
local runService = game:GetService("RunService")
local userInputService = game:GetService("UserInputService")
local httpService = game:GetService("HttpService")
local statsService = game:GetService("Stats")
local coreGui = game:GetService("CoreGui")

-- Constants.
local SCAN_INTERVAL = 1 / 30
local SWITCH_MARGIN = 0.7
local PING_INTERVAL = 1
local TOGGLE_GUI_KEY = Enum.KeyCode.RightShift
local CONFIG_PATH = "AimAssist.json"

-- Module tables.
local AimAssist = {}
local Maid = {}
Maid.__index = Maid
local Config = {}
local Fov = {}
local Camera = {}
local Targeting = { lock = nil, scannedAt = 0 }
local Input = { active = false, down = false }
local Gui = { refreshers = {}, dragging = nil, capture = nil }

-- State.
local localPlayer = playersService.LocalPlayer
local lycorisMaid
local pingHalf = 0
local pingAt = 0

-- Colors.
local COLORS = {
	bg = Color3.fromRGB(16, 16, 20),
	card = Color3.fromRGB(25, 25, 31),
	field = Color3.fromRGB(36, 36, 44),
	line = Color3.fromRGB(48, 48, 58),
	text = Color3.fromRGB(228, 228, 236),
	dim = Color3.fromRGB(132, 132, 148),
	accent = Color3.fromRGB(122, 140, 255),
	off = Color3.fromRGB(84, 84, 98),
}

-- Settings: the defaults and the range of each slider.
local DEFAULTS = {
	enabled = true,
	key = "Q",
	mode = "Hold",
	fov = 120,
	showFov = true,
	smoothness = 60,
	prediction = 0,
	part = "Head",
	priority = "Cursor",
	teamCheck = true,
	wallCheck = false,
	switchCloser = false,
	touchButton = userInputService.TouchEnabled and not userInputService.KeyboardEnabled,
}

local RANGES = {
	fov = { 20, 500 },
	smoothness = { 0, 95 },
	prediction = { 0, 300 },
}

local OPTIONS = {
	mode = { "Hold", "Toggle" },
	part = { "Head", "Torso", "HumanoidRootPart" },
	priority = { "Cursor", "Distance", "Health" },
}

local Settings = {}
for name, value in pairs(DEFAULTS) do
	Settings[name] = value
end

-- Maid.

---Create a maid that cleans connections, instances, drawings and functions together.
---@return table
function Maid.new()
	return setmetatable({ tasks = {} }, Maid)
end

---Hold on to a task until the maid is cleaned.
---@param task any
---@return any
function Maid:add(task)
	table.insert(self.tasks, task)
	return task
end

---Clean every task, newest first.
function Maid:clean()
	for index = #self.tasks, 1, -1 do
		local task = table.remove(self.tasks, index)
		local kind = typeof(task)
		if kind == "RBXScriptConnection" then
			task:Disconnect()
		elseif kind == "function" then
			pcall(task)
		elseif kind == "Instance" then
			pcall(task.Destroy, task)
		else
			pcall(function()
				task:Remove()
			end)
		end
	end
end

-- Config.

---Load saved settings over the defaults.
function Config.load()
	if not (isfile and readfile) then
		return
	end

	local ok, decoded = pcall(function()
		return httpService:JSONDecode(readfile(CONFIG_PATH))
	end)

	if not ok or type(decoded) ~= "table" then
		return
	end

	for name, default in pairs(DEFAULTS) do
		local value = decoded[name]
		if type(value) == type(default) then
			if RANGES[name] then
				value = math.clamp(value, RANGES[name][1], RANGES[name][2])
			elseif OPTIONS[name] and not table.find(OPTIONS[name], value) then
				value = default
			end

			Settings[name] = value
		end
	end
end

---Save the settings a moment after the last change.
function Config.queueSave()
	if not writefile then
		return
	end

	Config.saveId = (Config.saveId or 0) + 1
	local id = Config.saveId
	task.delay(0.5, function()
		if Config.saveId ~= id then
			return
		end

		pcall(function()
			writefile(CONFIG_PATH, httpService:JSONEncode(Settings))
		end)
	end)
end

-- Fov.

---Create the circle that shows the field of view.
function Fov.init()
	local circle = Drawing.new("Circle")
	circle.Filled = false
	circle.Thickness = 1.5
	circle.NumSides = 64
	circle.Transparency = 1
	circle.Visible = false
	Fov.circle = lycorisMaid:add(circle)
end

---Keep the circle on the aim origin at the size of the slider.
---@param origin Vector2
function Fov.update(origin)
	local circle = Fov.circle
	local shown = Settings.enabled and Settings.showFov
	circle.Visible = shown
	if not shown then
		return
	end

	circle.Position = origin
	circle.Radius = Settings.fov
	circle.Color = Targeting.lock and COLORS.accent or COLORS.dim
end

-- Camera.

---Turn the camera toward a point. The position is never moved, only the rotation, and the step is frame rate independent.
---@param dt number
---@param point Vector3
function Camera.step(dt, point)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end

	local goal = CFrame.lookAt(camera.CFrame.Position, point)
	local alpha = 1 - (Settings.smoothness / 100) ^ (dt * 60)
	camera.CFrame = camera.CFrame:Lerp(goal, math.clamp(alpha, 0, 1))
end

---Where the aim starts from: the cursor, or the middle of the screen on a touch device.
---@return Vector2
function Camera.origin()
	local camera = workspace.CurrentCamera
	if userInputService.TouchEnabled and not userInputService.MouseEnabled then
		return camera.ViewportSize / 2
	end

	return userInputService:GetMouseLocation()
end

---A point on the target, led by its velocity over half the ping plus the prediction slider.
---@param part BasePart
---@return Vector3
function Camera.predict(part)
	local lead = pingHalf + Settings.prediction / 1000
	return part.Position + part.AssemblyLinearVelocity * lead
end

-- Targeting.

---The part of a character that is aimed at.
---@param character Model
---@return BasePart?
function Targeting.partOf(character)
	if Settings.part == "Torso" then
		return character:FindFirstChild("UpperTorso") or character:FindFirstChild("Torso") or character:FindFirstChild("HumanoidRootPart")
	end

	return character:FindFirstChild(Settings.part) or character:FindFirstChild("HumanoidRootPart")
end

---Whether nothing solid stands between the camera and a part.
---@param camera Camera
---@param part BasePart
---@param character Model
---@return boolean
function Targeting.visible(camera, part, character)
	Targeting.params = Targeting.params or RaycastParams.new()
	Targeting.params.FilterType = Enum.RaycastFilterType.Exclude
	Targeting.params.FilterDescendantsInstances = { localPlayer.Character, character }
	local origin = camera.CFrame.Position
	return workspace:Raycast(origin, part.Position - origin, Targeting.params) == nil
end

---Judge one player: alive, on the other team if checked, on screen, inside the FOV and in sight if checked.
---@param player Player
---@param origin Vector2
---@param camera Camera
---@return table?
function Targeting.evaluate(player, origin, camera)
	if player == localPlayer then
		return nil
	end

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return nil
	end

	if Settings.teamCheck and localPlayer.Team and player.Team == localPlayer.Team then
		return nil
	end

	local part = Targeting.partOf(character)
	if not part then
		return nil
	end

	local screen, onScreen = camera:WorldToViewportPoint(part.Position)
	if not onScreen then
		return nil
	end

	local screenDistance = (Vector2.new(screen.X, screen.Y) - origin).Magnitude
	if screenDistance > Settings.fov then
		return nil
	end

	if Settings.wallCheck and not Targeting.visible(camera, part, character) then
		return nil
	end

	return {
		player = player,
		part = part,
		screenDistance = screenDistance,
		studs = (part.Position - camera.CFrame.Position).Magnitude,
		health = humanoid.Health,
	}
end

---The number a candidate is ranked by under the chosen priority. Lower is better.
---@param info table
---@return number
function Targeting.score(info)
	if Settings.priority == "Distance" then
		return info.studs
	elseif Settings.priority == "Health" then
		return info.health
	end

	return info.screenDistance
end

---The best candidate inside the FOV.
---@param origin Vector2
---@param camera Camera
---@return table?
function Targeting.scan(origin, camera)
	local best, bestScore
	for _, player in ipairs(playersService:GetPlayers()) do
		local info = Targeting.evaluate(player, origin, camera)
		if info then
			local score = Targeting.score(info)
			if not bestScore or score < bestScore then
				best, bestScore = info, score
			end
		end
	end

	return best
end

---Keep the lock while the target stays eligible, find one when there is none, and move to a clearly better one when
---switching to a closer target is on.
---@param now number
---@param origin Vector2
---@param camera Camera
---@return table?
function Targeting.update(now, origin, camera)
	local locked = Targeting.lock and Targeting.evaluate(Targeting.lock, origin, camera)
	if locked and not Settings.switchCloser then
		return locked
	end

	if now - Targeting.scannedAt < SCAN_INTERVAL then
		Targeting.lock = locked and locked.player or nil
		return locked
	end

	Targeting.scannedAt = now
	local best = Targeting.scan(origin, camera)
	if best and (not locked or (best.player ~= locked.player and Targeting.score(best) < Targeting.score(locked) * SWITCH_MARGIN)) then
		locked = best
	end

	Targeting.lock = locked and locked.player or nil
	return locked
end

---Drop the lock.
function Targeting.release()
	Targeting.lock = nil
end

-- Input.

---Whether aim assist is on and its key or button is in effect.
---@return boolean
function Input.isActive()
	return Settings.enabled and Input.active
end

---A key or touch started.
---@param input InputObject
---@param processed boolean
function Input.began(input, processed)
	if Gui.capture and input.UserInputType == Enum.UserInputType.Keyboard then
		Gui.capture(input.KeyCode)
		return
	end

	if processed then
		return
	end

	if input.KeyCode == TOGGLE_GUI_KEY then
		Gui.setOpen(not Gui.window.Visible)
		return
	end

	if input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode.Name == Settings.key then
		if Settings.mode == "Toggle" then
			Input.active = not Input.active
		else
			Input.active = true
		end
	end
end

---A key or touch ended.
---@param input InputObject
function Input.ended(input)
	if Gui.dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
		Gui.dragging = nil
	end

	if Settings.mode == "Hold" and input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode.Name == Settings.key then
		Input.active = false
	end
end

-- Gui.

---Make an instance with properties and a parent.
---@param class string
---@param props table
---@param parent Instance?
---@return Instance
local function create(class, props, parent)
	local instance = Instance.new(class)
	for name, value in pairs(props) do
		instance[name] = value
	end

	instance.Parent = parent
	return instance
end

---A text label with the look every label here shares.
---@param parent Instance
---@param props table
---@return TextLabel
local function label(parent, props)
	local base = {
		BackgroundTransparency = 1,
		Font = Enum.Font.Gotham,
		TextSize = 13,
		TextColor3 = COLORS.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = "",
	}

	for name, value in pairs(props) do
		base[name] = value
	end

	return create("TextLabel", base, parent)
end

---@param instance Instance
---@param radius number
local function corner(instance, radius)
	create("UICorner", { CornerRadius = UDim.new(0, radius) }, instance)
end

---Whether an input is a mouse press or a touch.
---@param input InputObject
---@return boolean
local function isPointer(input)
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

---Change a setting, redraw what shows it and save.
---@param key string
---@param value any
function Gui.set(key, value)
	if Settings[key] == value then
		return
	end

	Settings[key] = value
	for _, refresh in ipairs(Gui.refreshers[key] or {}) do
		refresh()
	end

	if key == "enabled" and not value then
		Input.active = false
		Targeting.release()
	end

	if key == "mode" then
		Input.active = false
	end

	if key == "touchButton" and Gui.button then
		Gui.button.Visible = value
	end

	Config.queueSave()
end

---Redraw a control whenever its setting changes.
---@param key string
---@param refresh function
function Gui.bindRefresh(key, refresh)
	Gui.refreshers[key] = Gui.refreshers[key] or {}
	table.insert(Gui.refreshers[key], refresh)
end

---A group of rows under a heading.
---@param page Instance
---@param title string
---@return Frame
function Gui.card(page, title)
	local body = create("Frame", {
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = COLORS.card,
		BorderSizePixel = 0,
		LayoutOrder = #page:GetChildren(),
	}, page)
	corner(body, 8)
	create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, body)
	create("UIPadding", { PaddingBottom = UDim.new(0, 8) }, body)

	local header = create("Frame", { Size = UDim2.new(1, 0, 0, 34), BackgroundTransparency = 1, LayoutOrder = 0 }, body)
	label(header, {
		Position = UDim2.fromOffset(14, 4),
		Size = UDim2.new(1, -28, 1, -4),
		Text = title,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
	})

	return body
end

---A row inside a card.
---@param body Frame
---@param height number
---@return Frame
local function row(body, height)
	return create("Frame", { Size = UDim2.new(1, 0, 0, height), BackgroundTransparency = 1, LayoutOrder = #body:GetChildren() }, body)
end

---A switch bound to a setting.
---@param body Frame
---@param title string
---@param key string
function Gui.toggle(body, title, key)
	local line = row(body, 32)
	label(line, { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -72, 1, 0), Text = title })
	local pill = create("Frame", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -14, 0.5, 0),
		Size = UDim2.fromOffset(34, 18),
		BackgroundColor3 = COLORS.off,
		BorderSizePixel = 0,
	}, line)
	corner(pill, 9)
	local knob = create("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, 2, 0.5, 0),
		Size = UDim2.fromOffset(14, 14),
		BackgroundColor3 = COLORS.text,
		BorderSizePixel = 0,
	}, pill)
	corner(knob, 7)

	local function refresh()
		local on = Settings[key] == true
		pill.BackgroundColor3 = on and COLORS.accent or COLORS.off
		knob.Position = on and UDim2.new(1, -16, 0.5, 0) or UDim2.new(0, 2, 0.5, 0)
	end

	Gui.bindRefresh(key, refresh)
	refresh()

	local hit = create("TextButton", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = "", AutoButtonColor = false }, line)
	lycorisMaid:add(hit.MouseButton1Click:Connect(function()
		Gui.set(key, not Settings[key])
	end))
end

---A slider bound to a setting.
---@param body Frame
---@param title string
---@param key string
---@param suffix string
function Gui.slider(body, title, key, suffix)
	local minimum, maximum = RANGES[key][1], RANGES[key][2]
	local line = row(body, 46)
	label(line, { Position = UDim2.fromOffset(14, 4), Size = UDim2.new(1, -94, 0, 16), Text = title, TextColor3 = COLORS.dim, TextSize = 12 })
	local value = label(line, {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -14, 0, 4),
		Size = UDim2.fromOffset(70, 16),
		TextXAlignment = Enum.TextXAlignment.Right,
		TextSize = 12,
	})

	local hit = create("TextButton", { Position = UDim2.fromOffset(14, 24), Size = UDim2.new(1, -28, 0, 16), BackgroundTransparency = 1, Text = "", AutoButtonColor = false }, line)
	local track = create("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.new(1, 0, 0, 4),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
	}, hit)
	corner(track, 2)
	local fill = create("Frame", { Size = UDim2.fromScale(0, 1), BackgroundColor3 = COLORS.accent, BorderSizePixel = 0 }, track)
	corner(fill, 2)
	local knob = create("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.fromOffset(12, 12),
		BackgroundColor3 = COLORS.text,
		BorderSizePixel = 0,
		ZIndex = 2,
	}, track)
	corner(knob, 6)

	local function refresh()
		local alpha = math.clamp((Settings[key] - minimum) / (maximum - minimum), 0, 1)
		fill.Size = UDim2.fromScale(alpha, 1)
		knob.Position = UDim2.fromScale(alpha, 0.5)
		value.Text = Settings[key] .. suffix
	end

	Gui.bindRefresh(key, refresh)
	refresh()

	lycorisMaid:add(hit.InputBegan:Connect(function(input)
		if not isPointer(input) then
			return
		end

		local function drag(position)
			local alpha = math.clamp((position.X - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1), 0, 1)
			Gui.set(key, math.floor(minimum + (maximum - minimum) * alpha + 0.5))
		end

		Gui.dragging = drag
		drag(input.Position)
	end))
end

---A dropdown bound to a setting that takes one of a list of options.
---@param body Frame
---@param title string
---@param key string
function Gui.dropdown(body, title, key)
	local holder = create("Frame", {
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 1,
		LayoutOrder = #body:GetChildren(),
	}, body)
	create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, holder)

	local line = row(holder, 34)
	line.LayoutOrder = 0
	label(line, { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -140, 1, 0), Text = title })
	local button = create("TextButton", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -14, 0.5, 0),
		Size = UDim2.fromOffset(112, 24),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		TextColor3 = COLORS.text,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		AutoButtonColor = false,
		Text = "",
	}, line)
	corner(button, 6)

	local list = create("Frame", {
		Size = UDim2.new(1, -28, 0, 0),
		Position = UDim2.fromOffset(14, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		Visible = false,
		LayoutOrder = 1,
	}, holder)
	corner(list, 6)
	create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, list)

	local function refresh()
		button.Text = Settings[key] .. "  v"
	end

	Gui.bindRefresh(key, refresh)
	refresh()

	for index, option in ipairs(OPTIONS[key]) do
		local choice = create("TextButton", {
			Size = UDim2.new(1, 0, 0, 28),
			BackgroundTransparency = 1,
			Text = option,
			TextColor3 = COLORS.text,
			Font = Enum.Font.Gotham,
			TextSize = 12,
			AutoButtonColor = false,
			LayoutOrder = index,
		}, list)
		lycorisMaid:add(choice.MouseButton1Click:Connect(function()
			list.Visible = false
			Gui.set(key, option)
		end))
	end

	lycorisMaid:add(button.MouseButton1Click:Connect(function()
		list.Visible = not list.Visible
	end))
end

---A key box that picks a new key when pressed.
---@param body Frame
---@param title string
---@param key string
function Gui.keybind(body, title, key)
	local line = row(body, 34)
	label(line, { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -100, 1, 0), Text = title })
	local button = create("TextButton", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -14, 0.5, 0),
		Size = UDim2.fromOffset(60, 24),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		TextColor3 = COLORS.text,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		AutoButtonColor = false,
		Text = "",
	}, line)
	corner(button, 6)

	local function refresh()
		button.Text = Settings[key]
	end

	Gui.bindRefresh(key, refresh)
	refresh()

	lycorisMaid:add(button.MouseButton1Click:Connect(function()
		button.Text = "..."
		Gui.capture = function(code)
			Gui.capture = nil
			if code ~= Enum.KeyCode.Escape and code ~= Enum.KeyCode.Unknown then
				Gui.set(key, code.Name)
			end

			refresh()
		end
	end))
end

---Show or hide the window.
---@param open boolean
function Gui.setOpen(open)
	Gui.window.Visible = open
	Gui.opener.Visible = not open
end

---Build the window, the small opener and the touch button.
function Gui.build()
	local screen = create("ScreenGui", { Name = "AimAssist", ResetOnSpawn = false, IgnoreGuiInset = true, DisplayOrder = 100 })
	screen.Parent = (gethui and gethui()) or coreGui
	Gui.gui = lycorisMaid:add(screen)

	Gui.window = create("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(330, 440),
		BackgroundColor3 = COLORS.bg,
		BorderSizePixel = 0,
		Active = true,
	}, screen)
	corner(Gui.window, 10)
	create("UIStroke", { Color = COLORS.line, Thickness = 1 }, Gui.window)

	-- The title bar drags the window.
	local bar = create("Frame", { Size = UDim2.new(1, 0, 0, 40), BackgroundTransparency = 1, Active = true }, Gui.window)
	label(bar, { Position = UDim2.fromOffset(16, 0), Size = UDim2.new(1, -60, 1, 0), Text = "Aim Assist", Font = Enum.Font.GothamBold, TextSize = 15 })
	local hide = create("TextButton", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -10, 0.5, 0),
		Size = UDim2.fromOffset(28, 24),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		Text = "-",
		TextColor3 = COLORS.text,
		Font = Enum.Font.GothamBold,
		TextSize = 14,
		AutoButtonColor = false,
	}, bar)
	corner(hide, 6)
	lycorisMaid:add(hide.MouseButton1Click:Connect(function()
		Gui.setOpen(false)
	end))

	lycorisMaid:add(bar.InputBegan:Connect(function(input)
		if not isPointer(input) then
			return
		end

		local startInput, startPosition = input.Position, Gui.window.Position
		Gui.dragging = function(position)
			local delta = position - startInput
			Gui.window.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X, startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
		end
	end))

	local page = create("ScrollingFrame", {
		Position = UDim2.fromOffset(0, 40),
		Size = UDim2.new(1, 0, 1, -40),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 2,
		ScrollBarImageColor3 = COLORS.dim,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, Gui.window)
	create("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12), PaddingTop = UDim.new(0, 4), PaddingBottom = UDim.new(0, 12) }, page)
	create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 10) }, page)

	local control = Gui.card(page, "Control")
	Gui.toggle(control, "Aim assist", "enabled")
	Gui.keybind(control, "Activation key", "key")
	Gui.dropdown(control, "Mode", "mode")
	Gui.toggle(control, "Touch button", "touchButton")

	local aiming = Gui.card(page, "Aiming")
	Gui.slider(aiming, "Smoothness", "smoothness", "%")
	Gui.slider(aiming, "Prediction", "prediction", " ms")
	Gui.dropdown(aiming, "Target part", "part")

	local targeting = Gui.card(page, "Targeting")
	Gui.slider(targeting, "FOV radius", "fov", " px")
	Gui.toggle(targeting, "Show FOV circle", "showFov")
	Gui.dropdown(targeting, "Priority", "priority")
	Gui.toggle(targeting, "Team check", "teamCheck")
	Gui.toggle(targeting, "Wall check", "wallCheck")
	Gui.toggle(targeting, "Switch to closer target", "switchCloser")

	-- The small button that brings the window back.
	Gui.opener = create("TextButton", {
		Position = UDim2.fromOffset(12, 64),
		Size = UDim2.fromOffset(44, 30),
		BackgroundColor3 = COLORS.card,
		BorderSizePixel = 0,
		Text = "AA",
		TextColor3 = COLORS.accent,
		Font = Enum.Font.GothamBold,
		TextSize = 12,
		AutoButtonColor = false,
		Visible = false,
	}, screen)
	corner(Gui.opener, 8)
	lycorisMaid:add(Gui.opener.MouseButton1Click:Connect(function()
		Gui.setOpen(true)
	end))

	-- The touch button does what the key does.
	Gui.button = create("TextButton", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -24, 0.5, 0),
		Size = UDim2.fromOffset(64, 64),
		BackgroundColor3 = COLORS.card,
		BackgroundTransparency = 0.15,
		BorderSizePixel = 0,
		Text = "Aim",
		TextColor3 = COLORS.text,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
		AutoButtonColor = false,
		Visible = Settings.touchButton,
	}, screen)
	corner(Gui.button, 32)
	create("UIStroke", { Color = COLORS.accent, Thickness = 1.5 }, Gui.button)

	lycorisMaid:add(Gui.button.InputBegan:Connect(function(input)
		if not isPointer(input) then
			return
		end

		if Settings.mode == "Toggle" then
			Input.active = not Input.active
		else
			Input.active = true
		end
	end))

	lycorisMaid:add(Gui.button.InputEnded:Connect(function(input)
		if isPointer(input) and Settings.mode == "Hold" then
			Input.active = false
		end
	end))

	-- Dragging follows the pointer wherever it goes.
	lycorisMaid:add(userInputService.InputChanged:Connect(function(input)
		if Gui.dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			Gui.dragging(input.Position)
		end
	end))
end

-- Main.

---One frame: keep the circle, and when active, find a target and turn the camera toward it.
---@param dt number
local function onRenderStep(dt)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end

	local now = os.clock()
	if now - pingAt > PING_INTERVAL then
		pingAt = now
		local ok, ping = pcall(function()
			return statsService.Network.ServerStatsItem["Data Ping"]:GetValue()
		end)

		pingHalf = ok and type(ping) == "number" and math.clamp(ping / 2000, 0, 0.3) or 0
	end

	local origin = Camera.origin()
	Fov.update(origin)

	if not Input.isActive() then
		Targeting.release()
		return
	end

	local info = Targeting.update(now, origin, camera)
	if info then
		Camera.step(dt, Camera.predict(info.part))
	end
end

---Stop everything and clean up.
function AimAssist.detach()
	if lycorisMaid then
		lycorisMaid:clean()
	end

	shared.AimAssist = nil
end

---Start every system.
local function initializeScript()
	lycorisMaid = Maid.new()
	Config.load()
	Fov.init()
	Gui.build()

	lycorisMaid:add(userInputService.InputBegan:Connect(Input.began))
	lycorisMaid:add(userInputService.InputEnded:Connect(Input.ended))

	runService:BindToRenderStep("AimAssist", Enum.RenderPriority.Camera.Value + 1, onRenderStep)
	lycorisMaid:add(function()
		runService:UnbindFromRenderStep("AimAssist")
	end)
end

---@param error string
local function onInitializeError(error)
	warn("Failed to initialize.")
	warn(error)
	warn(debug.traceback())
	AimAssist.detach()
end

shared.AimAssist = AimAssist
xpcall(initializeScript, onInitializeError)
