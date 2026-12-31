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
local tweenService = game:GetService("TweenService")

-- Constants.
local SCAN_INTERVAL = 1 / 30
local SWITCH_MARGIN = 0.7
local PING_INTERVAL = 1
local FIRE_COOLDOWN = 0.09
local FLICK_SPEED = 45
local FLICK_LEAVE = math.rad(30)
local PANIC_KEY = Enum.KeyCode.End
local PROFILE_FOLDER = "AimAssistProfiles"
local TOGGLE_GUI_KEY = Enum.KeyCode.RightShift
local CONFIG_PATH = "AimAssist.json"

-- Module tables.
local AimAssist = {}
local Maid = {}
Maid.__index = Maid
local Config = {}
local Fov = {}
local Camera = { seed = math.random() * 100, lastPlayer = nil, lockedSince = 0, rampTime = 0.15, losAt = 0, los = true, flicking = false, flickAt = 0 }
local Targeting = { lock = nil, scannedAt = 0 }
local Input = { active = false, down = false, movedAt = 0, speed = 0, trigger = false, pending = false }
local Trigger = { seenAt = nil, delay = 0, firedAt = 0 }
local Notify = { lastText = nil, lastAt = 0, order = 0 }
local Hud = {}
local Profiles = {}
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
	bufferTime = 200,
	releaseBuffer = 100,
	lockGrace = 750,
	flickHold = 300,
	magnet = 30,
	flickLand = 40,
	closeSoft = 30,
	aimMode = "Legit",
	moveOnly = false,
	strength = 55,
	lockTime = 100,
	stickiness = 40,
	drift = 48,
	backoff = 60,
	vertical = 100,
	trigger = false,
	triggerKey = "T",
	triggerMode = "Hold",
	triggerDelay = 60,
	triggerFilter = "Everyone",
	triggerList = "",
	knifeKey = "E",
	hud = false,
	toasts = true,
	autoProfile = false,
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
	bufferTime = { 0, 500 },
	releaseBuffer = { 0, 400 },
	lockGrace = { 0, 2000 },
	flickHold = { 100, 600 },
	flickLand = { 0, 100 },
	closeSoft = { 0, 100 },
	magnet = { 0, 100 },
	strength = { 0, 100 },
	lockTime = { 20, 400 },
	stickiness = { 0, 100 },
	drift = { 0, 100 },
	backoff = { 0, 100 },
	vertical = { 0, 100 },
	triggerDelay = { 0, 300 },
}

local OPTIONS = {
	mode = { "Hold", "Toggle" },
	aimMode = { "Legit", "Standard" },
	triggerMode = { "Hold", "Toggle", "Always" },
	triggerFilter = { "Everyone", "Whitelist", "MM2 auto" },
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

---Read a settings file and keep only the valid values, clamped into their ranges.
---@param path string
---@return table?
function Config.read(path)
	if not (isfile and readfile and isfile(path)) then
		return nil
	end

	local ok, decoded = pcall(function()
		return httpService:JSONDecode(readfile(path))
	end)

	if not ok or type(decoded) ~= "table" then
		return nil
	end

	local clean = {}
	for name, default in pairs(DEFAULTS) do
		local value = decoded[name]
		if type(value) == type(default) then
			if RANGES[name] then
				value = math.clamp(value, RANGES[name][1], RANGES[name][2])
			elseif OPTIONS[name] and not table.find(OPTIONS[name], value) then
				value = default
			end

			clean[name] = value
		end
	end

	return clean
end

---Load saved settings over the defaults.
function Config.load()
	local saved = Config.read(CONFIG_PATH)
	if not saved then
		return
	end

	for name, value in pairs(saved) do
		Settings[name] = value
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

---How far into its ease-in a lock is, 0 to 1. Each fresh lock takes a slightly different time to build up, around the
---lock-on time, like a person finding the target.
---@param player Player
---@param now number
---@return number
function Camera.ramp(player, now)
	if player ~= Camera.lastPlayer then
		Camera.lastPlayer = player
		Camera.lockedSince = now
		Camera.lastDir = nil
		Camera.losAt = 0
		Camera.lastAngle = nil
		Camera.rampTime = Settings.lockTime / 1000 * (0.6 + math.random() * 0.8)
	end

	return math.clamp((now - Camera.lockedSince) / Camera.rampTime, 0, 1)
end

---Pull a turn's vertical part back toward the camera's own pitch, so the crosshair is corrected sideways first, the way a
---hand tracks. Only the pitch of the goal changes.
---@param current CFrame
---@param goal CFrame
---@param factor number 0 keeps the pitch, 1 leaves the goal as it is.
---@return CFrame
function Camera.dampVertical(current, goal, factor)
	local currentLook, goalLook = current.LookVector, goal.LookVector
	local currentPitch, goalPitch = math.asin(math.clamp(currentLook.Y, -1, 1)), math.asin(math.clamp(goalLook.Y, -1, 1))
	local yaw = math.atan2(-goalLook.X, -goalLook.Z)
	return CFrame.new(current.Position) * CFrame.fromOrientation(currentPitch + (goalPitch - currentPitch) * factor, yaw, 0)
end

---Turn the camera toward a point. The position is never moved, only the rotation, and the step is frame rate independent.
---Standard mode is a plain smooth pull. Legit mode is an assist shaped like a person's own aim: it carries the crosshair
---along with the target's motion, builds up over the lock-on time on each new lock, pulls harder the further the player
---drags off the target and holds them with a sticky zone right on it, backs off when the player aims deliberately, lets
---the aim point drift inside the part, corrects sideways more than up and down, and never turns faster than a quick flick.
---A flick of the player's own switches the assist off for a moment, then it either moves the lock to whoever the player
---flicked onto or eases back in, so it never drags them back against their own movement.
---@param dt number
---@param point Vector3
---@param part BasePart
---@param player Player
---@param now number
function Camera.step(dt, point, part, player, now)
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end

	if Settings.aimMode == "Standard" then
		local alpha = 1 - (Settings.smoothness / 100) ^ (dt * 60)
		camera.CFrame = camera.CFrame:Lerp(CFrame.lookAt(camera.CFrame.Position, point), math.clamp(alpha, 0, 1))
		return
	end

	-- The aim point wanders a little inside the part instead of sitting on one exact spot.
	local seed = Camera.seed
	local size = part.Size
	point = point + Vector3.new(
		math.noise(now * 1.3, seed, 0) * size.X,
		math.noise(now * 1.1, seed, 7) * size.Y,
		math.noise(now * 0.9, seed, 13) * size.Z
	) * (Settings.drift / 100 * 0.25)

	local ramp = Camera.ramp(player, now)

	-- How hard the player is steering right now. Their own aim comes first, so the assist backs off as it rises.
	local speed = now - Input.movedAt < 0.1 and Input.speed or 0
	local override = math.clamp(math.clamp((speed - 25) / 60, 0, 1) * Settings.backoff / 60, 0, 1)

	-- Only wall check decides whether a target behind something is pulled toward, so with it off nothing is held back.
	if Settings.wallCheck then
		if now - Camera.losAt > 0.1 then
			Camera.losAt = now
			Camera.los = Targeting.visible(camera, part, player.Character)
		end

		if not Camera.los then
			Camera.lastDir = nil
			return
		end
	end

	-- Follow the target's own motion first, so a moving target stays under the crosshair and the pull below only has to
	-- fix the player's error.
	local position = camera.CFrame.Position
	local dir = (point - position).Unit
	if Camera.lastDir then
		local axis = Camera.lastDir:Cross(dir)
		if axis.Magnitude > 1e-5 then
			local moved = math.min(math.asin(math.clamp(axis.Magnitude, 0, 1)), math.rad(8))
			local follow = 0.85 * (Settings.strength / 100) ^ 0.8 * ramp * (1 - override) * (Camera.flicking and 0 or 1)
			local rotation = CFrame.fromAxisAngle(axis.Unit, moved * follow)
			camera.CFrame = CFrame.new(position) * rotation * (camera.CFrame - position)
		end
	end

	Camera.lastDir = dir

	local goal = CFrame.lookAt(camera.CFrame.Position, point)
	if Settings.vertical < 100 then
		goal = Camera.dampVertical(camera.CFrame, goal, Settings.vertical / 100)
	end

	local angle = math.acos(math.clamp(camera.CFrame.LookVector:Dot(goal.LookVector), -1, 1))
	local movedAway = Camera.lastAngle ~= nil and angle > Camera.lastAngle + 1e-4
	local movedOn = Camera.lastAngle ~= nil and angle < Camera.lastAngle - 1e-4
	Camera.lastAngle = angle
	if angle < 1e-4 then
		return
	end

	-- A hard move away from the target is a flick. The assist lets go completely while it lasts, so nothing pulls back.
	if speed > FLICK_SPEED and movedAway and angle > math.rad(4) and not Camera.flicking then
		Camera.flicking = true
		Camera.flickAt = now
	end

	if Camera.flicking then
		if now - Camera.flickAt < Settings.flickHold / 1000 or speed > FLICK_SPEED then
			Camera.lastDir = nil
			return
		end

		-- The flick is over. If it ended on someone else the lock moves to them, if it went far from everyone the lock is
		-- dropped, and otherwise the assist eases back in on the same target.
		Camera.flicking = false
		Camera.lastPlayer = nil
		if angle > math.rad(6) then
			local best = Targeting.scan(Camera.origin(), camera)
			if best and best.player ~= player then
				Targeting.lock = best.player
				return
			elseif angle > FLICK_LEAVE then
				Targeting.release()
				return
			end
		end
	end

	-- The assist keeps following the lock when the player stops, unless it is set to work only while they move.
	local moving = now - Input.movedAt < 0.3
	if Settings.moveOnly and not moving then
		return
	end

	local strength = Settings.strength / 100
	local rate = 0.32 * strength ^ 1.3
	local alpha = 1 - (1 - rate) ^ (dt * 60)
	if moving then
		alpha = alpha * math.clamp(0.5 + Input.speed / 30, 0.5, 1)
	else
		alpha = alpha * 0.85
	end

	-- Ease in on a new lock and ease out only right at the target, so it stays on it.
	alpha = alpha * ramp
	alpha = alpha * math.clamp(angle / math.rad(0.6), 0.75, 1)

	-- The player's own aim comes first. A fast, deliberate mouse movement makes the assist back off, and while the player
	-- is already closing on the target the assist only finishes the job, so it never fights or overshoots their input.
	-- A flick that is arriving on the target is helped, not held back, so it lands.
	local arriving = movedOn and speed > FLICK_SPEED and angle < math.rad(10)
	if moving and movedOn and not arriving then
		alpha = alpha * 0.5
	end

	-- The further the player drags away from the lock, the harder it holds them, up to four times the pull, less when
	-- they are plainly steering away on purpose.
	alpha = alpha * (1 + 3 * math.clamp(angle / math.rad(25), 0, 1) * (1 - override))
	if moving and not arriving then
		alpha = alpha * (1 - 0.9 * override)
	end

	if arriving then
		alpha = alpha * (1 + 3 * Settings.flickLand / 100 * math.clamp(1 - angle / math.rad(10), 0, 1))
	end

	-- Sticky zone: inside a few degrees of the target, moving off it meets friction, and moving onto it does not.
	if movedAway then
		alpha = alpha * (1 + 3 * Settings.stickiness / 100 * math.clamp(1 - angle / math.rad(4), 0, 1))
	end

	-- Magnetism: close to the target and moving onto it, the pull strengthens, so a small miss is finished for you.
	if not movedAway then
		alpha = alpha * (1 + 2 * Settings.magnet / 100 * math.clamp(1 - angle / math.rad(3), 0, 1))
	end

	-- Right up close a target crosses the view fast, so the pull softens there instead of whipping after it.
	local studs = (point - position).Magnitude
	alpha = alpha * (1 - Settings.closeSoft / 100 * (1 - math.clamp(studs / 15, 0, 1)))

	-- No turn faster than a quick human flick.
	local maxStep = math.rad(500 + 900 * strength) * dt
	alpha = math.min(alpha, maxStep / angle)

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

---A point on the target, led by its smoothed velocity over half the ping and the prediction slider. A target in the air
---also falls under gravity over that time, and a grounded one is led only sideways, so walking down a slope is not read
---as a drop.
---@param part BasePart
---@param humanoid Humanoid?
---@return Vector3
function Camera.predict(part, humanoid)
	local velocity = part.AssemblyLinearVelocity
	if Camera.velPart ~= part then
		Camera.velPart = part
		Camera.velocity = velocity
	end

	-- The smoothed velocity follows a steady target gently, but a target that turns around is picked up at once so the
	-- lead never points the wrong way.
	local turned = velocity:Dot(Camera.velocity) < 0
	Camera.velocity = Camera.velocity:Lerp(velocity, turned and 0.75 or 0.3)
	local position = part.Position
	local lead = pingHalf + Settings.prediction / 1000
	lead = math.min(lead, 1)
	local airborne = humanoid ~= nil and humanoid.FloorMaterial == Enum.Material.Air
	local vertical = airborne and (Camera.velocity.Y * lead - 0.5 * workspace.Gravity * lead * lead) or 0
	return position + Vector3.new(Camera.velocity.X * lead, vertical, Camera.velocity.Z * lead)
end

-- Targeting.

---The part of a character that is aimed at.
---@param character Model
---@return BasePart?
function Targeting.partOf(character)
	local name = Settings.part
	if name == "Torso" then
		return character:FindFirstChild("UpperTorso") or character:FindFirstChild("Torso") or character:FindFirstChild("HumanoidRootPart")
	end

	return character:FindFirstChild(name) or character:FindFirstChild("HumanoidRootPart")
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
---A target that is already locked skips the screen and FOV checks, so the lock holds when it leaves the circle.
---@param player Player
---@param origin Vector2
---@param camera Camera
---@param keep boolean?
---@return table?
function Targeting.evaluate(player, origin, camera, keep)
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
	if not onScreen and not keep then
		return nil
	end

	local screenDistance = (Vector2.new(screen.X, screen.Y) - origin).Magnitude
	if screenDistance > Settings.fov and not keep then
		return nil
	end

	if Settings.wallCheck and not keep and not Targeting.visible(camera, part, character) then
		return nil
	end

	return {
		player = player,
		part = part,
		screenDistance = screenDistance,
		studs = (part.Position - camera.CFrame.Position).Magnitude,
		health = humanoid.Health,
		humanoid = humanoid,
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

---The lock is picked once, at the moment the key goes down, from whoever is inside the FOV then. After that the FOV
---plays no part: the lock stays on that player until the key is released or they die. Looking at someone later does
---not lock them.
---@param now number
---@param origin Vector2
---@param camera Camera
---@return table?
function Targeting.update(now, origin, camera)
	local lock = Targeting.lock
	if not lock then
		if not Input.pending then
			Targeting.bufferAt = nil
			return nil
		end

		-- A press with nobody in the FOV is remembered for the buffer time and locks the moment someone steps in.
		if now - Targeting.scannedAt < SCAN_INTERVAL then
			return nil
		end

		Targeting.scannedAt = now
		Targeting.bufferAt = Targeting.bufferAt or now
		local best = Targeting.scan(origin, camera)

		if best then
			Input.pending = false
			Targeting.bufferAt = nil
			Targeting.lock = best.player
			return best
		end

		if now - Targeting.bufferAt >= Settings.bufferTime / 1000 then
			Input.pending = false
			Targeting.bufferAt = nil
			Notify.show("No target in FOV")
		end

		return nil
	end

	local locked = Targeting.evaluate(lock, origin, camera, true)
	if not locked then
		-- A target that is still alive but briefly not eligible, like a respawning character, keeps the lock for a moment.
		local humanoid = lock.Character and lock.Character:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 then
			Targeting.lostAt = Targeting.lostAt or now
			if now - Targeting.lostAt < Settings.lockGrace / 1000 then
				return nil
			end
		end

		Targeting.release()
		return nil
	end

	Targeting.lostAt = nil
	if not Settings.switchCloser or locked.screenDistance > Settings.fov or now - Targeting.scannedAt < SCAN_INTERVAL then
		return locked
	end

	Targeting.scannedAt = now
	local best = Targeting.scan(origin, camera)
	if best and best.player ~= locked.player and Targeting.score(best) < Targeting.score(locked) * SWITCH_MARGIN then
		Targeting.lock = best.player
		return best
	end

	return locked
end

---Drop the lock.
function Targeting.release()
	Targeting.lock = nil
	Targeting.lostAt = nil
	Targeting.bufferAt = nil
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

	if input.KeyCode == PANIC_KEY then
		AimAssist.detach()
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
			Input.pending = Input.active
			Notify.show(Input.active and "Aim assist on" or "Aim assist off")
		else
			Input.active = true
			Input.pending = true
		end
	end

	if input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode.Name == Settings.triggerKey then
		if Settings.triggerMode == "Toggle" then
			Input.trigger = not Input.trigger
			Notify.show(Input.trigger and "Triggerbot on" or "Triggerbot off")
		else
			Input.trigger = true
		end
	end
end

---Remember when and how fast the player moves their own aim, so legit mode only assists while they do.
---@param input InputObject
function Input.changed(input)
	if input.UserInputType ~= Enum.UserInputType.MouseMovement and input.UserInputType ~= Enum.UserInputType.Touch then
		return
	end

	Input.movedAt = os.clock()
	Input.speed = math.max(input.Delta.Magnitude, Input.speed * 0.75)
end

---A key or touch ended.
---@param input InputObject
function Input.ended(input)
	if Gui.dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
		Gui.dragging = nil
	end

	if Settings.mode == "Hold" and input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode.Name == Settings.key then
		Input.active = false
		Input.pending = false
	end

	if Settings.triggerMode == "Hold" and input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode.Name == Settings.triggerKey then
		Input.trigger = false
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

	if key == "trigger" or key == "triggerMode" then
		Input.trigger = false
		Trigger.seenAt = nil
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
---@param note string? A short line under the title saying what the group is for.
---@return Frame
function Gui.card(page, title, note)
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

	local header = create("Frame", { Size = UDim2.new(1, 0, 0, note and 52 or 34), BackgroundTransparency = 1, LayoutOrder = 0 }, body)
	label(header, {
		Position = UDim2.fromOffset(14, 4),
		Size = UDim2.new(1, -28, 0, note and 20 or 30),
		Text = title,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
	})

	if note then
		label(header, {
			Position = UDim2.fromOffset(14, 26),
			Size = UDim2.new(1, -28, 0, 16),
			Text = note,
			TextColor3 = COLORS.dim,
			TextSize = 11,
			TextTruncate = Enum.TextTruncate.AtEnd,
		})
	end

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

---A switch that picks one value of a setting. Switches for the same setting work as a set: turning one on turns the others
---off, and the one that is on cannot be turned off, so a choice is always made.
---@param body Frame
---@param title string
---@param key string
---@param value string
function Gui.modeToggle(body, title, key, value)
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
		local on = Settings[key] == value
		pill.BackgroundColor3 = on and COLORS.accent or COLORS.off
		knob.Position = on and UDim2.new(1, -16, 0.5, 0) or UDim2.new(0, 2, 0.5, 0)
	end

	Gui.bindRefresh(key, refresh)
	refresh()

	local hit = create("TextButton", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = "", AutoButtonColor = false }, line)
	lycorisMaid:add(hit.MouseButton1Click:Connect(function()
		Gui.set(key, value)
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

---A text box that remembers what was typed.
---@param body Frame
---@param placeholder string
function Gui.textbox(body, placeholder)
	local line = row(body, 34)
	local box = create("TextBox", {
		Position = UDim2.fromOffset(14, 5),
		Size = UDim2.new(1, -28, 0, 24),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		Text = "",
		PlaceholderText = placeholder,
		PlaceholderColor3 = COLORS.dim,
		TextColor3 = COLORS.text,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		ClearTextOnFocus = false,
	}, line)
	corner(box, 6)

	lycorisMaid:add(box:GetPropertyChangedSignal("Text"):Connect(function()
		Gui.profileName = box.Text
	end))
end

---A text box bound to a text setting.
---@param body Frame
---@param placeholder string
---@param key string
function Gui.input(body, placeholder, key)
	local line = row(body, 34)
	local box = create("TextBox", {
		Position = UDim2.fromOffset(14, 5),
		Size = UDim2.new(1, -28, 0, 24),
		BackgroundColor3 = COLORS.field,
		BorderSizePixel = 0,
		Text = Settings[key],
		PlaceholderText = placeholder,
		PlaceholderColor3 = COLORS.dim,
		TextColor3 = COLORS.text,
		Font = Enum.Font.Gotham,
		TextSize = 12,
		ClearTextOnFocus = false,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, line)
	corner(box, 6)

	Gui.bindRefresh(key, function()
		box.Text = Settings[key]
	end)

	lycorisMaid:add(box.FocusLost:Connect(function()
		Gui.set(key, box.Text)
	end))
end

---A row of small buttons.
---@param body Frame
---@param actions table
function Gui.actions(body, actions)
	local line = row(body, 34)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		HorizontalAlignment = Enum.HorizontalAlignment.Center,
		VerticalAlignment = Enum.VerticalAlignment.Center,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 6),
	}, line)

	for index, action in ipairs(actions) do
		local button = create("TextButton", {
			Size = UDim2.fromOffset(92, 24),
			BackgroundColor3 = COLORS.field,
			BorderSizePixel = 0,
			Text = action[1],
			TextColor3 = COLORS.text,
			Font = Enum.Font.Gotham,
			TextSize = 12,
			AutoButtonColor = false,
			LayoutOrder = index,
		}, line)
		corner(button, 6)
		lycorisMaid:add(button.MouseButton1Click:Connect(action[2]))
	end
end

---Show one tab's page and light up its button.
---@param name string
function Gui.setTab(name)
	for tabName, entry in pairs(Gui.tabs) do
		local active = tabName == name
		entry.page.Visible = active
		entry.tab.BackgroundColor3 = active and COLORS.accent or COLORS.field
		entry.tab.TextColor3 = active and COLORS.bg or COLORS.text
	end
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
		Size = UDim2.fromOffset(780, 430),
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

	-- Tabs run along the top, and each page lays its cards out side by side.
	local tabBar = create("Frame", { Position = UDim2.fromOffset(0, 40), Size = UDim2.new(1, 0, 0, 30), BackgroundTransparency = 1 }, Gui.window)
	create("UIPadding", { PaddingLeft = UDim.new(0, 12) }, tabBar)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		VerticalAlignment = Enum.VerticalAlignment.Center,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 6),
	}, tabBar)

	Gui.tabs = {}
	local function newPage(name, order)
		local page = create("ScrollingFrame", {
			Position = UDim2.fromOffset(0, 74),
			Size = UDim2.new(1, 0, 1, -74),
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			ScrollBarThickness = 2,
			ScrollBarImageColor3 = COLORS.dim,
			CanvasSize = UDim2.new(),
			AutomaticCanvasSize = Enum.AutomaticSize.Y,
			ScrollingDirection = Enum.ScrollingDirection.Y,
			Visible = false,
		}, Gui.window)
		create("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12), PaddingTop = UDim.new(0, 4), PaddingBottom = UDim.new(0, 12) }, page)
		create("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 10) }, page)

		local columns = {}
		for index = 1, 2 do
			local column = create("Frame", {
				Size = UDim2.new(0.5, -5, 0, 0),
				AutomaticSize = Enum.AutomaticSize.Y,
				BackgroundTransparency = 1,
				LayoutOrder = index,
			}, page)
			create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 10) }, column)
			columns[index] = column
		end

		local tab = create("TextButton", {
			Size = UDim2.fromOffset(84, 24),
			BackgroundColor3 = COLORS.field,
			BorderSizePixel = 0,
			Text = name,
			TextColor3 = COLORS.text,
			Font = Enum.Font.GothamBold,
			TextSize = 12,
			AutoButtonColor = false,
			LayoutOrder = order,
		}, tabBar)
		corner(tab, 6)
		lycorisMaid:add(tab.MouseButton1Click:Connect(function()
			Gui.setTab(name)
		end))

		Gui.tabs[name] = { page = page, tab = tab }
		return columns
	end

	local aimPage = newPage("Aim", 1)
	local targetPage = newPage("Target", 2)
	local triggerPage = newPage("Trigger", 3)
	local miscPage = newPage("Misc", 4)

	-- Aim: how it starts, which style, and only the settings of the style that is picked.
	local control = Gui.card(aimPage[1], "Activation", "How aim assist is turned on")
	Gui.toggle(control, "Aim assist", "enabled")
	Gui.keybind(control, "Activation key", "key")
	Gui.dropdown(control, "Key mode", "mode")
	Gui.toggle(control, "Touch button", "touchButton")

	local style = Gui.card(aimPage[1], "Aim style", "Pick one, its settings show on the right")
	Gui.modeToggle(style, "Legit", "aimMode", "Legit")
	Gui.modeToggle(style, "Standard", "aimMode", "Standard")
	Gui.dropdown(style, "Target part", "part")
	Gui.slider(style, "Prediction", "prediction", " ms")

	local standard = Gui.card(aimPage[2], "Standard", "A plain, smooth pull onto the target")
	Gui.slider(standard, "Smoothness", "smoothness", "%")

	local feel = Gui.card(aimPage[2], "Legit: feel", "How the pull builds and where it aims")
	Gui.slider(feel, "Assist accuracy", "strength", "%")
	Gui.slider(feel, "Lock-on time", "lockTime", " ms")
	Gui.slider(feel, "Aim drift", "drift", "%")
	Gui.slider(feel, "Vertical pull", "vertical", "%")
	Gui.slider(feel, "Close-range softening", "closeSoft", "%")

	local hold = Gui.card(aimPage[2], "Legit: control", "How it acts around your own aim")
	Gui.slider(hold, "Stickiness", "stickiness", "%")
	Gui.slider(hold, "Magnetism", "magnet", "%")
	Gui.slider(hold, "Flick landing", "flickLand", "%")
	Gui.slider(hold, "Flick release time", "flickHold", " ms")
	Gui.slider(hold, "Back off when I aim", "backoff", "%")
	Gui.toggle(hold, "Only assist while I move", "moveOnly")

	local function showMode()
		standard.Visible = Settings.aimMode == "Standard"
		feel.Visible = Settings.aimMode == "Legit"
		hold.Visible = Settings.aimMode == "Legit"
	end

	Gui.bindRefresh("aimMode", showMode)
	showMode()

	-- Target: who can be locked, and what the lock does.
	local targeting = Gui.card(targetPage[1], "Targeting", "Who can be locked")
	Gui.slider(targeting, "FOV radius", "fov", " px")
	Gui.toggle(targeting, "Show FOV circle", "showFov")
	Gui.dropdown(targeting, "Priority", "priority")
	Gui.toggle(targeting, "Team check", "teamCheck")
	Gui.toggle(targeting, "Wall check", "wallCheck")

	local lock = Gui.card(targetPage[2], "Lock", "What the lock does once it is on")
	Gui.toggle(lock, "Switch to closer target", "switchCloser")

	local buffers = Gui.card(targetPage[2], "Buffers", "Short memory for your inputs")
	Gui.slider(buffers, "Lock buffer", "bufferTime", " ms")
	Gui.slider(buffers, "Release buffer", "releaseBuffer", " ms")
	Gui.slider(buffers, "Lock grace", "lockGrace", " ms")

	-- Trigger: when it fires, and who it fires at.
	local triggerCard = Gui.card(triggerPage[1], "Triggerbot", "Clicks when the crosshair is on an enemy")
	Gui.toggle(triggerCard, "Triggerbot", "trigger")
	Gui.keybind(triggerCard, "Trigger key", "triggerKey")
	Gui.dropdown(triggerCard, "Key mode", "triggerMode")
	Gui.slider(triggerCard, "Reaction delay", "triggerDelay", " ms")

	local filter = Gui.card(triggerPage[2], "Filter", "Who it shoots")
	Gui.dropdown(filter, "Shoots", "triggerFilter")
	Gui.input(filter, "Whitelist: names separated by commas", "triggerList")
	Gui.actions(filter, {
		{ "Add locked", function()
			local target = Targeting.lock
			if not target then
				return Notify.show("Lock a player first")
			end

			local list = Settings.triggerList
			Gui.set("triggerList", list == "" and target.Name or (list .. ", " .. target.Name))
			Notify.show("Whitelisted " .. target.Name)
		end },
		{ "Clear list", function()
			Gui.set("triggerList", "")
		end },
	})
	Gui.keybind(filter, "Knife throw key", "knifeKey")

	local misc = Gui.card(miscPage[1], "General", "Display and safety")
	Gui.toggle(misc, "Debug HUD", "hud")
	Gui.toggle(misc, "Notifications", "toasts")
	Gui.toggle(misc, "Auto-load game profile", "autoProfile")
	label(row(misc, 24), { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -28, 1, 0), Text = "Menu: RightShift   Panic detach: End", TextColor3 = COLORS.dim, TextSize = 11 })

	local profiles = Gui.card(miscPage[2], "Profiles", "Save and load all settings")
	Gui.textbox(profiles, "Profile name")
	Gui.actions(profiles, {
		{ "Save", function()
			Profiles.save(Gui.profileName)
		end },
		{ "Load", function()
			Profiles.load(Gui.profileName)
		end },
		{ "Save for game", function()
			Profiles.save(tostring(game.PlaceId))
		end },
	})
	Gui.profileHint = label(row(profiles, 24), { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -28, 1, 0), Text = "", TextColor3 = COLORS.dim, TextSize = 11, TextTruncate = Enum.TextTruncate.AtEnd })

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
			Input.pending = Input.active
		else
			Input.active = true
			Input.pending = true
		end
	end))

	lycorisMaid:add(Gui.button.InputEnded:Connect(function(input)
		if isPointer(input) and Settings.mode == "Hold" then
			Input.active = false
		end
	end))

	Gui.setTab("Aim")

	-- Toasts stack in the bottom right corner.
	Gui.toasts = create("Frame", {
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -16, 1, -16),
		Size = UDim2.fromOffset(230, 300),
		BackgroundTransparency = 1,
	}, screen)
	create("UIListLayout", {
		HorizontalAlignment = Enum.HorizontalAlignment.Right,
		VerticalAlignment = Enum.VerticalAlignment.Bottom,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 6),
	}, Gui.toasts)

	-- Dragging follows the pointer wherever it goes.
	lycorisMaid:add(userInputService.InputChanged:Connect(function(input)
		if Gui.dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			Gui.dragging(input.Position)
		end
	end))
end

-- Notify.

---Show a short message in the corner. The same message is not repeated within a second.
---@param message string
function Notify.show(message)
	if not Settings.toasts or not Gui.toasts then
		return
	end

	local now = os.clock()
	if Notify.lastText == message and now - Notify.lastAt < 1 then
		return
	end

	Notify.lastText, Notify.lastAt = message, now
	Notify.order = Notify.order + 1

	local toast = create("Frame", { Size = UDim2.fromOffset(220, 30), BackgroundColor3 = COLORS.card, BorderSizePixel = 0, LayoutOrder = Notify.order }, Gui.toasts)
	corner(toast, 8)
	local stroke = create("UIStroke", { Color = COLORS.accent, Thickness = 1 }, toast)
	local text = label(toast, { Position = UDim2.fromOffset(12, 0), Size = UDim2.new(1, -24, 1, 0), Text = message, TextSize = 12 })

	task.delay(2.2, function()
		pcall(function()
			local info = TweenInfo.new(0.3)
			tweenService:Create(toast, info, { BackgroundTransparency = 1 }):Play()
			tweenService:Create(stroke, info, { Transparency = 1 }):Play()
			tweenService:Create(text, info, { TextTransparency = 1 }):Play()
			task.wait(0.35)
			toast:Destroy()
		end)
	end)
end

-- Trigger.

---Whether the triggerbot is on and its key is in effect.
---@return boolean
function Trigger.isActive()
	if not Settings.trigger then
		return false
	end

	return Settings.triggerMode == "Always" or Input.trigger
end

---The enemy under the crosshair, if any.
---@param origin Vector2
---@param camera Camera
---@return Player?
function Trigger.target(origin, camera)
	local ray = camera:ViewportPointToRay(origin.X, origin.Y)
	Trigger.params = Trigger.params or RaycastParams.new()
	Trigger.params.FilterType = Enum.RaycastFilterType.Exclude
	Trigger.params.FilterDescendantsInstances = { localPlayer.Character }

	local result = workspace:Raycast(ray.Origin, ray.Direction * 1000, Trigger.params)
	local model = result and result.Instance:FindFirstAncestorOfClass("Model")
	local player = model and playersService:GetPlayerFromCharacter(model)
	if not player or player == localPlayer then
		return nil
	end

	local humanoid = model:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return nil
	end

	if Settings.teamCheck and localPlayer.Team and player.Team == localPlayer.Team then
		return nil
	end

	return player
end

---The names on the whitelist, as a lowercase set. Rebuilt only when the text changes.
---@return table
function Trigger.names()
	if Trigger.listSource ~= Settings.triggerList then
		Trigger.listSource = Settings.triggerList
		Trigger.set = {}
		for name in Settings.triggerList:gmatch("[^,%s]+") do
			Trigger.set[name:lower()] = true
		end
	end

	return Trigger.set
end

---Whether a player is on the whitelist, by username or display name.
---@param player Player
---@return boolean
function Trigger.listed(player)
	local set = Trigger.names()
	return set[player.Name:lower()] == true or set[player.DisplayName:lower()] == true
end

---Whether a player carries a tool, held or in the backpack.
---@param player Player
---@param name string
---@return boolean
function Trigger.carries(player, name)
	local character = player.Character
	local backpack = player:FindFirstChildOfClass("Backpack")
	return (character and character:FindFirstChild(name) ~= nil) or (backpack and backpack:FindFirstChild(name) ~= nil) or false
end

---What the triggerbot does to the player under the crosshair: "click", "knife", or nil to leave them alone.
---MM2 auto reads the roles: with the gun out it only shoots a player carrying a knife or a second gun (a duel opponent),
---with the knife out it throws.
---@param player Player
---@return string?
function Trigger.decide(player)
	local filter = Settings.triggerFilter
	if filter == "Whitelist" then
		return Trigger.listed(player) and "click" or nil
	end

	if filter == "MM2 auto" then
		local character = localPlayer.Character
		if character and character:FindFirstChild("Knife") then
			return "knife"
		end

		-- Only a murderer carries a knife in a round, and only a duel opponent carries a second gun.
		if character and character:FindFirstChild("Gun") and (Trigger.carries(player, "Knife") or Trigger.carries(player, "Gun")) then
			return "click"
		end

		return nil
	end

	return "click"
end

---Press the knife key once. Executors differ on what the key functions take, so a few forms are tried.
function Trigger.throw()
	local code = Enum.KeyCode[Settings.knifeKey]
	local vk = #Settings.knifeKey == 1 and string.byte(Settings.knifeKey:upper()) or nil
	for _, tap in ipairs({ keytap, keyclick }) do
		if tap and (pcall(tap, code) or (vk and pcall(tap, vk))) then
			return
		end
	end

	if keypress and keyrelease then
		local ok = pcall(keypress, code)
		if not ok and vk then
			keypress(vk)
		end

		task.delay(0.03, function()
			if not pcall(keyrelease, code) and vk then
				pcall(keyrelease, vk)
			end
		end)
	end
end

---Click once the crosshair has stayed on an enemy for the reaction delay.
---@param now number
---@param origin Vector2
---@param camera Camera
function Trigger.update(now, origin, camera)
	if not Trigger.isActive() or (Gui.window and Gui.window.Visible) then
		Trigger.seenAt = nil
		return
	end

	local player = Trigger.target(origin, camera)
	local action = player and Trigger.decide(player)
	if not action then
		Trigger.seenAt = nil
		return
	end

	if not Trigger.seenAt then
		Trigger.seenAt = now
		Trigger.delay = Settings.triggerDelay / 1000 * (0.8 + math.random() * 0.4)
	end

	if now - Trigger.seenAt < Trigger.delay or now - Trigger.firedAt < FIRE_COOLDOWN then
		return
	end

	Trigger.firedAt = now
	if action == "knife" then
		Trigger.throw()
	elseif mouse1click then
		mouse1click()
	end
end

-- Hud.

---Create the line of text that shows what the script is doing.
function Hud.init()
	local text = Drawing.new("Text")
	text.Size = 14
	text.Outline = true
	text.Color = COLORS.text
	text.Transparency = 1
	text.Position = Vector2.new(14, 100)
	text.Visible = false
	Hud.text = lycorisMaid:add(text)
end

---Show the lock, its distance and health, the ping and the main settings.
---@param info table?
function Hud.update(info)
	local text = Hud.text
	text.Visible = Settings.hud
	if not Settings.hud then
		return
	end

	local target = info and string.format("%s  %d studs  %d hp", info.player.Name, info.studs, info.health) or "none"
	text.Text = string.format(
		"Target: %s  |  Ping: %d ms  |  Assist: %s %d%%  |  Trigger: %s",
		target,
		pingHalf * 2000,
		Settings.aimMode == "Legit" and "legit" or "standard",
		Settings.strength,
		Trigger.isActive() and "on" or "off"
	)
end

-- Profiles.

---The file a profile is saved in.
---@param name string
---@return string
function Profiles.path(name)
	return PROFILE_FOLDER .. "/" .. name .. ".json"
end

---Keep only letters, digits, dashes and underscores.
---@param name string?
---@return string
function Profiles.clean(name)
	return (tostring(name or ""):gsub("[^%w_%-]", ""))
end

---The names of every saved profile.
---@return table
function Profiles.names()
	local names = {}
	if not (listfiles and isfolder and isfolder(PROFILE_FOLDER)) then
		return names
	end

	local ok, files = pcall(listfiles, PROFILE_FOLDER)
	if not ok then
		return names
	end

	for _, file in ipairs(files) do
		local name = file:match("([^/\\]+)%.json$")
		if name then
			table.insert(names, name)
		end
	end

	return names
end

---Redraw the list of saved profiles.
function Profiles.refresh()
	if not Gui.profileHint then
		return
	end

	local names = Profiles.names()
	Gui.profileHint.Text = #names > 0 and ("Saved: " .. table.concat(names, ", ")) or "No saved profiles"
end

---Save the current settings under a name.
---@param name string?
function Profiles.save(name)
	name = Profiles.clean(name)
	if name == "" then
		return Notify.show("Type a profile name first")
	end

	if not writefile then
		return Notify.show("Saving is not supported here")
	end

	if makefolder and isfolder and not isfolder(PROFILE_FOLDER) then
		pcall(makefolder, PROFILE_FOLDER)
	end

	local ok = pcall(function()
		writefile(Profiles.path(name), httpService:JSONEncode(Settings))
	end)

	Notify.show(ok and ("Saved profile " .. name) or "Could not save profile")
	Profiles.refresh()
end

---Apply a saved profile to the live settings and the menu.
---@param name string?
function Profiles.load(name)
	name = Profiles.clean(name)
	local data = name ~= "" and Config.read(Profiles.path(name))
	if not data then
		return Notify.show("No profile named " .. name)
	end

	data.autoProfile = nil
	for key, value in pairs(data) do
		Gui.set(key, value)
	end

	Notify.show("Loaded profile " .. name)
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
	Trigger.update(now, origin, camera)

	-- The assist carries on for the release buffer after the key goes up, so a flick is finished instead of cut off.
	local active = Input.isActive()
	if active then
		Input.releasedAt = nil
	elseif Input.wasActive then
		Input.releasedAt = now
	end

	Input.wasActive = active
	local following = active or (Settings.enabled and Targeting.lock and Input.releasedAt and now - Input.releasedAt < Settings.releaseBuffer / 1000)

	local info
	if following then
		info = Targeting.update(now, origin, camera)
	else
		Targeting.release()
	end

	Hud.update(info)

	if not info then
		Camera.lastPlayer = nil
		Targeting.announced = nil
		return
	end

	if info.player ~= Targeting.announced then
		Targeting.announced = info.player
		Notify.show("Locked: " .. info.player.Name)
	end

	Camera.step(dt, Camera.predict(info.part, info.humanoid), info.part, info.player, now)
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
	if Settings.autoProfile then
		local data = Config.read(Profiles.path(tostring(game.PlaceId)))
		if data then
			data.autoProfile = nil
			for name, value in pairs(data) do
				Settings[name] = value
			end
		end
	end

	Fov.init()
	Hud.init()
	Gui.build()
	Profiles.refresh()

	lycorisMaid:add(userInputService.InputBegan:Connect(Input.began))
	lycorisMaid:add(userInputService.InputEnded:Connect(Input.ended))
	lycorisMaid:add(userInputService.InputChanged:Connect(Input.changed))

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
