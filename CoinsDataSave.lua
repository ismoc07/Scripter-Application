-- Discord: ismoc (764450277276385290) | Roblox: ismoc07

--[[
	CoinsDataSave — Script in ServerScriptService

	A self-contained coin collection and data persistence system.
	Everything lives in this one script: DataStore save/load logic,
	leaderstats setup, coin spawning, touch collection, and animation.

	Architecture overview:
	  - DataManager is built with a metatable so save/load are clean
	    instance methods rather than loose functions. Extending it to
	    save multiple currencies only requires changes inside that object.
	  - Coins are spawned programmatically using a CFrame-based grid
	    layout, so the demo place works with zero manual setup.
	  - Each coin is wrapped in a CoinHandler metatable that holds
	    per-coin state (collected flag, base position) and wires its
	    own Touched connection — no global state needed per coin.
	  - A single RunService.Heartbeat loop drives ALL coin animations
	    (Y-axis spin + sine-wave bob) so overhead stays flat regardless
	    of coin count, instead of one connection firing per coin.
	  - Touched debounce lives on the CoinHandler object itself via the
	    self.collected flag, preventing double-collect on the same touch.
	  - BindToClose guarantees saves complete on server shutdown, which
	    would otherwise race against PlayerRemoving.
--]]

local Players          = game:GetService("Players")
local DataStoreService = game:GetService("DataStoreService")
local RunService       = game:GetService("RunService")

-- Versioned key prefix lets us migrate the schema later without
-- corrupting existing player data (just bump DS_VERSION).
local DS_VERSION = "v1_"
local coinStore  = DataStoreService:GetDataStore("CoinStore")

-- Coin behaviour constants
local RESPAWN_TIME = 5      -- seconds before a collected coin reappears
local BOB_SPEED    = 2      -- radians/s for the vertical sine wave
local BOB_HEIGHT   = 0.4    -- studs of vertical travel above base position
local SPIN_SPEED   = 120    -- degrees/s rotation around Y axis
local COIN_TILT    = 15     -- static tilt in degrees for visual flair

-- Spawn layout: coins are placed in a grid pattern around the origin.
-- Changing GRID_SIZE or GRID_SPACING regenerates the whole layout.
local GRID_SIZE    = 4      -- N×N grid of coins
local GRID_SPACING = 10     -- studs between coins
local COIN_HEIGHT  = 2      -- studs above Y=0

------------------------------------------------------------------------
-- DATAMANAGER METATABLE
-- All DataStore interaction goes through this object.
-- Using __index lets us call dm:save(player) and dm:load(player)
-- cleanly; the metatable pattern also makes it straightforward to
-- add new saved fields (XP, gems, settings) without touching call sites.
------------------------------------------------------------------------
local DataManager = {}
DataManager.__index = DataManager

function DataManager.new()
	return setmetatable({}, DataManager)
end

-- Serialises the player's current coin count to DataStore.
-- pcall wraps SetAsync so a DataStore outage never crashes the server.
function DataManager:save(player)
	local coins = player.leaderstats and player.leaderstats:FindFirstChild("Coins")
	if not coins then return end

	local ok, err = pcall(function()
		coinStore:SetAsync(DS_VERSION .. player.UserId, coins.Value)
	end)

	if ok then
		print("[DataManager] Saved", player.Name, "→", coins.Value, "coins")
	else
		warn("[DataManager] Save failed for", player.Name, ":", err)
	end
end

-- Fetches saved data and applies it to the player's leaderstats.
-- If no entry exists (first ever join), the IntValue stays at 0.
function DataManager:load(player)
	local coins = player.leaderstats and player.leaderstats:FindFirstChild("Coins")
	if not coins then return end

	local ok, saved = pcall(function()
		return coinStore:GetAsync(DS_VERSION .. player.UserId)
	end)

	if ok and type(saved) == "number" then
		coins.Value = saved
		print("[DataManager] Loaded", player.Name, "→", saved, "coins")
	elseif not ok then
		warn("[DataManager] Load failed for", player.Name, ":", saved)
	end
end

local dm = DataManager.new()

------------------------------------------------------------------------
-- PLAYER LIFECYCLE
------------------------------------------------------------------------
Players.PlayerAdded:Connect(function(player)
	-- leaderstats must exist before :load() runs so the IntValue is findable
	local leaderstats = Instance.new("Folder")
	leaderstats.Name   = "leaderstats"
	leaderstats.Parent = player

	local coins = Instance.new("IntValue")
	coins.Name   = "Coins"
	coins.Value  = 0
	coins.Parent = leaderstats

	dm:load(player)
end)

Players.PlayerRemoving:Connect(function(player)
	dm:save(player)
end)

-- BindToClose: on server shutdown the process would exit before
-- PlayerRemoving fires for every player, causing data loss.
-- This callback blocks exit until all saves complete (up to 30 s).
game:BindToClose(function()
	for _, player in ipairs(Players:GetPlayers()) do
		dm:save(player)
	end
end)

------------------------------------------------------------------------
-- COIN SPAWNING
-- Coins are built in code so the place works with no manual setup.
-- They're parented to a "Coins" folder in Workspace for organisation.
-- CFrame positions them in a centred N×N grid on the baseplate.
------------------------------------------------------------------------
local coinsFolder = Instance.new("Folder")
coinsFolder.Name  = "Coins"
coinsFolder.Parent = workspace

-- Returns the world CFrame for grid cell (row, col), centred on origin.
-- The offset calculation shifts the grid left/back by half its total span
-- so the grid is centred at Vector3.new(0, COIN_HEIGHT, 0).
local function gridCFrame(row, col)
	local halfSpan = ((GRID_SIZE - 1) * GRID_SPACING) / 2
	local x = (col - 1) * GRID_SPACING - halfSpan
	local z = (row - 1) * GRID_SPACING - halfSpan
	return CFrame.new(x, COIN_HEIGHT, z)
end

-- Builds a single coin Part with a consistent visual style.
local function makeCoinPart(cf)
	local part = Instance.new("Part")
	part.Name         = "Coin"
	part.Shape        = Enum.PartType.Cylinder
	part.Size         = Vector3.new(0.3, 1.5, 1.5)
	part.BrickColor   = BrickColor.new("Bright yellow")
	part.Material     = Enum.Material.SmoothPlastic
	part.CFrame       = cf  -- cylinder stands upright by default; spin handles orientation
	part.Anchored     = true   -- anchored; animation moves CFrame directly
	part.CanCollide   = false  -- players walk through; Touched still fires
	part.CastShadow   = false
	part.Parent       = coinsFolder
	return part
end

------------------------------------------------------------------------
-- COINHANDLER METATABLE
-- Wrapping each coin in an object keeps per-coin state (collected flag,
-- baseY for the bob animation, timeOffset for staggered phase) cleanly
-- separated from global state. Adding new coin behaviours means adding
-- a method here, not scattering logic across the script.
------------------------------------------------------------------------
local CoinHandler = {}
CoinHandler.__index = CoinHandler

function CoinHandler.new(part)
	local self       = setmetatable({}, CoinHandler)
	self.part        = part
	self.collected   = false
	self.baseX       = part.Position.X
	self.baseY       = part.Position.Y
	self.baseZ       = part.Position.Z
	-- Random phase offset so coins don't all bob in lockstep;
	-- uses the full 2π range to distribute phases evenly.
	self.timeOffset  = math.random() * math.pi * 2
	self:_connectTouch()
	return self
end

-- Wires the Touched callback for this specific coin.
-- Prefixed with _ to signal it's internal; only called once from .new().
function CoinHandler:_connectTouch()
	self.part.Touched:Connect(function(hit)
		if self.collected then return end  -- debounce: ignore if mid-respawn

		local char   = hit.Parent
		local player = Players:GetPlayerFromCharacter(char)
		if not player then return end

		local coins = player.leaderstats and player.leaderstats:FindFirstChild("Coins")
		if not coins then return end

		-- Set collected BEFORE yielding so a second Touched on the same
		-- frame can't slip through before Transparency is applied.
		self.collected        = true
		coins.Value          += 1
		self.part.Transparency = 1

		task.delay(RESPAWN_TIME, function()
			self.part.Transparency = 0
			self.collected         = false
		end)
	end)
end

------------------------------------------------------------------------
-- POPULATE COIN LIST
-- Build the grid and wrap each part in a CoinHandler.
------------------------------------------------------------------------
local coinHandlers = {}

for row = 1, GRID_SIZE do
	for col = 1, GRID_SIZE do
		local part    = makeCoinPart(gridCFrame(row, col))
		local handler = CoinHandler.new(part)
		table.insert(coinHandlers, handler)
	end
end

------------------------------------------------------------------------
-- SHARED ANIMATION LOOP
-- One Heartbeat connection animates every coin in one pass.
-- Having a single connection instead of one per coin means N coins add
-- N iterations to one loop — not N separate connections on the signal.
--
-- Bob: math.sin produces a smooth oscillation; adding timeOffset staggers
-- each coin's phase so adjacent coins move independently.
-- Spin: incrementing the Y rotation by (SPIN_SPEED * dt) each frame
-- gives frame-rate-independent rotation in degrees/s.
-- CFrame.Angles expects radians, so we convert with math.rad().
------------------------------------------------------------------------
-- Each handler gets its own accumulated spin angle (radians).
-- Tracking it separately instead of reading it back from the CFrame
-- keeps spin and bob fully independent with no drift.
for _, h in ipairs(coinHandlers) do h.angle = 0 end

local elapsed   = 0
local SPIN_RPS  = math.rad(80)  -- 80 deg/s: visible but not frantic

RunService.Heartbeat:Connect(function(dt)
	elapsed += dt

	for _, handler in ipairs(coinHandlers) do
		if handler.collected then continue end
		local part = handler.part
		if not part or not part.Parent then continue end

		-- Accumulate spin angle each frame independently of CFrame
		handler.angle += SPIN_RPS * dt

		-- Bob: sine wave on Y around stored base height
		local bobY = handler.baseY
			+ math.sin(elapsed * BOB_SPEED + handler.timeOffset) * BOB_HEIGHT

		-- Compose: fixed XZ + bobbed Y + spin on Y axis.
		-- Cylinder is upright by default; rotating on Y spins the flat face
		-- like a coin standing on its edge — exactly the right look.
		part.CFrame = CFrame.new(handler.baseX, bobY, handler.baseZ)
			* CFrame.Angles(0, handler.angle, 0)
	end
end)

------------------------------------------------------------------------
-- IN-WORLD LEADERBOARD
-- A SurfaceGui on a Part in the workspace shows the top coin holders
-- in real time. It updates whenever any player's Coins value changes.
-- Built entirely server-side so all players see the same board.
------------------------------------------------------------------------
local BOARD_UPDATE_INTERVAL = 3  -- seconds between leaderboard refreshes
local MAX_ENTRIES           = 5  -- how many players to display

-- Build the physical board Part
local boardPart = Instance.new("Part")
boardPart.Name      = "LeaderboardPart"
boardPart.Size      = Vector3.new(6, 4, 0.3)
boardPart.Anchored  = true
boardPart.CFrame    = CFrame.new(0, 4, -20)  -- placed behind spawn area
boardPart.BrickColor = BrickColor.new("Dark stone grey")
boardPart.Parent    = workspace

-- SurfaceGui renders UI on the front face of the part
local surfGui = Instance.new("SurfaceGui")
surfGui.Face        = Enum.NormalId.Front
surfGui.CanvasSize  = Vector2.new(300, 200)
surfGui.Parent      = boardPart

local titleLabel = Instance.new("TextLabel", surfGui)
titleLabel.Size            = UDim2.new(1, 0, 0.2, 0)
titleLabel.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
titleLabel.TextColor3      = Color3.fromRGB(255, 200, 50)
titleLabel.Font            = Enum.Font.GothamBold
titleLabel.TextScaled      = true
titleLabel.Text            = "🏆 TOP COINS"

-- Container for the player rows
local rowContainer = Instance.new("Frame", surfGui)
rowContainer.Size            = UDim2.new(1, 0, 0.8, 0)
rowContainer.Position        = UDim2.new(0, 0, 0.2, 0)
rowContainer.BackgroundColor3 = Color3.fromRGB(20, 20, 20)

local rowLayout = Instance.new("UIListLayout", rowContainer)
rowLayout.FillDirection = Enum.FillDirection.Vertical
rowLayout.Padding       = UDim.new(0, 2)

-- Rebuilds the leaderboard rows with current player data.
-- Clears all existing rows and recreates them sorted by coin count.
local function refreshLeaderboard()
	-- Remove old rows (skip UIListLayout)
	for _, child in ipairs(rowContainer:GetChildren()) do
		if child:IsA("Frame") then child:Destroy() end
	end

	-- Collect all active players with their coin counts.
	-- Both checks use FindFirstChild so we never crash if leaderstats
	-- hasn't been created yet (early join) or is already gone (leaving).
	local entries = {}
	for _, plr in ipairs(Players:GetPlayers()) do
		local ls    = plr:FindFirstChild("leaderstats")
		local coins = ls and ls:FindFirstChild("Coins")
		if coins then
			table.insert(entries, { name = plr.Name, coins = coins.Value })
		end
	end

	-- Sort descending by coin count
	table.sort(entries, function(a, b) return a.coins > b.coins end)

	-- Build one row per entry, up to MAX_ENTRIES
	for i = 1, math.min(#entries, MAX_ENTRIES) do
		local entry = entries[i]

		local row = Instance.new("Frame", rowContainer)
		row.Size             = UDim2.new(1, 0, 0, 30)
		row.BackgroundColor3 = i % 2 == 0
			and Color3.fromRGB(28, 28, 28)
			or  Color3.fromRGB(35, 35, 35)

		local rankLabel = Instance.new("TextLabel", row)
		rankLabel.Size           = UDim2.new(0.15, 0, 1, 0)
		rankLabel.BackgroundTransparency = 1
		rankLabel.TextColor3     = Color3.fromRGB(180, 180, 180)
		rankLabel.Font           = Enum.Font.GothamBold
		rankLabel.TextScaled     = true
		rankLabel.Text           = "#" .. i

		local nameLabel = Instance.new("TextLabel", row)
		nameLabel.Size           = UDim2.new(0.6, 0, 1, 0)
		nameLabel.Position       = UDim2.new(0.15, 0, 0, 0)
		nameLabel.BackgroundTransparency = 1
		nameLabel.TextColor3     = Color3.fromRGB(220, 220, 220)
		nameLabel.Font           = Enum.Font.Gotham
		nameLabel.TextScaled     = true
		nameLabel.TextXAlignment = Enum.TextXAlignment.Left
		nameLabel.Text           = entry.name

		local coinsLabel = Instance.new("TextLabel", row)
		coinsLabel.Size          = UDim2.new(0.25, 0, 1, 0)
		coinsLabel.Position      = UDim2.new(0.75, 0, 0, 0)
		coinsLabel.BackgroundTransparency = 1
		coinsLabel.TextColor3    = Color3.fromRGB(255, 200, 50)
		coinsLabel.Font          = Enum.Font.GothamBold
		coinsLabel.TextScaled    = true
		coinsLabel.Text          = tostring(entry.coins)
	end
end

-- Refresh on a fixed interval rather than every coin pickup
-- to avoid rebuilding the UI dozens of times per second.
task.spawn(function()
	while true do
		refreshLeaderboard()
		task.wait(BOARD_UPDATE_INTERVAL)
	end
end)

-- Also refresh when a player joins or leaves.
-- On leave we defer by one frame so leaderstats is already cleaned up
-- before refreshLeaderboard tries to read it — avoids the "not a valid
-- member" error that fires when reading a property mid-removal.
Players.PlayerAdded:Connect(refreshLeaderboard)
Players.PlayerRemoving:Connect(function()
	task.defer(refreshLeaderboard)
end)
