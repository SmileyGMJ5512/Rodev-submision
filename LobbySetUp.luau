-- Discord: smiley55122 | Roblox: smiley55122

--[[
	LobbySetUp.luau
	Handles the character-selection lobby: a scriptable "look around" camera
	sway while the player browses, per-cell preview rendering into a
	ViewportFrame, and the final "confirm" flow that swaps the player's
	Character for the chosen fighter model and teleports them into the match.

	Structure:
	  1. Services / GUI references
	  2. Lobby camera sway (mouse-look while browsing)
	  3. CharacterAnimator - a small metatable-based class that owns an
	     Animator and knows how to play an intro-then-idle sequence or set
	     up movement-state animations. Both the ViewportFrame preview and
	     the live world clone reuse the same class instead of duplicating
	     animation-loading logic twice, which was the original bug source.
	  4. Character-cell selection logic (click -> clone into preview + world)
	  5. Confirm/teleport flow
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")

local player = Players.LocalPlayer
local camera = workspace.CurrentCamera
local mouse = player:GetMouse()

local characterCells = script.Parent.MainContainer.CharacterGridFrame:GetChildren()
local previewFrame = script.Parent.MainContainer.SelectedCharacterPreviewFrame
local nameLabel = previewFrame:WaitForChild("SelectedNameLabel")
local selectedViewport = previewFrame:WaitForChild("SelectedViewport")
local selectedWorldModel = selectedViewport:WaitForChild("WorldModel")
local readyButton = script.Parent.MainContainer:WaitForChild("ConfirmButton")
local screenGui = script.Parent.Parent -- ScreenGui ancestor, reused for the teleport loading screen

--============================================================
-- 2. LOBBY CAMERA SWAY
-- While the player is choosing a fighter we don't want a normal
-- Humanoid-follow camera (they have no Character yet), so the camera is
-- switched to Scriptable and locked to a fixed "JoinCam" part. Mouse
-- movement is mapped onto a small rotational offset around that fixed
-- CFrame, capped with math.clamp so the sway can never spin the camera
-- past a subtle look-around effect.
--============================================================

camera.CameraType = Enum.CameraType.Scriptable
camera.CFrame = workspace:WaitForChild("JoinCam").CFrame

local defaultCFrame = camera.CFrame
local sensitivity = 0.002
local maxAngle = 5

local swayConnection -- kept so resetCamera() can cleanly disconnect it later

local function updateSway()
	local center = Vector2.new(camera.ViewportSize.X / 2, camera.ViewportSize.Y / 2)
	local offsetX = math.clamp((mouse.X - center.X) * sensitivity, -maxAngle, maxAngle)
	local offsetY = math.clamp((mouse.Y - center.Y) * sensitivity, -maxAngle, maxAngle)

	-- CFrame.Angles composed onto the fixed base CFrame (rather than
	-- mutating camera.CFrame directly with deltas) so floating-point drift
	-- never accumulates - every frame recomputes sway from the same origin.
	local sway = CFrame.Angles(math.rad(-offsetY), math.rad(offsetX), 0)
	camera.CFrame = defaultCFrame * sway
end

swayConnection = RunService.RenderStepped:Connect(updateSway)

--============================================================
-- 3. CHARACTER ANIMATOR (metatable-based class)
-- Both the preview clone (inside the ViewportFrame) and the world clone
-- (standing in the lobby) need identical animation handling: make sure an
-- Animator exists, load an intro clip that hands off to a looped idle clip
-- when it finishes. Wrapping that in a class means the logic is written
-- once and instantiated per-clone, instead of two near-duplicate free
-- functions drifting out of sync as the script grows.
--============================================================

local CharacterAnimator = {}
CharacterAnimator.__index = CharacterAnimator

function CharacterAnimator.new(humanoid: Humanoid)
	local self = setmetatable({}, CharacterAnimator)
	self.Humanoid = humanoid

	local animator = humanoid:FindFirstChildOfClass("Animator")
	if not animator then
		animator = Instance.new("Animator")
		animator.Parent = humanoid
	end
	self.Animator = animator
	self.LoadedTracks = {} -- name -> {AnimationTrack, ...}, cached so we never reload the same clip twice

	return self
end

-- Loads (and caches) an AnimationTrack for a given rbxassetid so repeated
-- calls with the same id don't hit LoadAnimation, and therefore the asset
-- cache, more than once per Animator.
function CharacterAnimator:LoadTrack(id: string): AnimationTrack
	local cached = self.LoadedTracks[id]
	if cached then
		return cached
	end

	local animation = Instance.new("Animation")
	animation.AnimationId = id
	local track = self.Animator:LoadAnimation(animation)
	self.LoadedTracks[id] = track
	return track
end

-- Reads IntroAnimId / IdleAnimId value objects off a fighter model's
-- Humanoid (if present) and converts them into rbxassetid:// strings.
function CharacterAnimator.GetConfiguredAnimIds(model: Model): (string?, string?)
	local humanoid = model:FindFirstChildWhichIsA("Humanoid")
	if not humanoid then
		return nil, nil
	end

	local introValue = humanoid:FindFirstChild("IntroAnimId")
	local idleValue = humanoid:FindFirstChild("IdleAnimId")
	local introId = (introValue and introValue.Value ~= "") and ("rbxassetid://" .. introValue.Value) or nil
	local idleId = (idleValue and idleValue.Value ~= "") and ("rbxassetid://" .. idleValue.Value) or nil
	return introId, idleId
end

-- Plays a one-shot intro clip, then automatically starts a looped idle
-- clip once the intro's Stopped signal fires. Using Stopped rather than a
-- fixed wait/delay means the idle handoff lines up exactly with the
-- intro's real length regardless of animation priority or network delay.
function CharacterAnimator:PlayIntroThenIdle(introId: string?, idleId: string?)
	if not introId or not idleId then
		return
	end

	local introTrack = self:LoadTrack(introId)
	local idleTrack = self:LoadTrack(idleId)

	introTrack:Play()
	introTrack.Stopped:Once(function()
		idleTrack.Looped = true
		idleTrack:Play()
	end)
end

-- Wires up the four core Humanoid movement states (idle/walk/jump/fall) to
-- a fixed animation table. Only one state group plays at a time, so
-- StopAll() is called before starting the new state's tracks - this avoids
-- animations blending/fighting each other when the player rapidly changes
-- state (e.g. jumping while already walking).
function CharacterAnimator:SetupMovementAnimations()
	local movementIds = {
		idle = { "rbxassetid://180435571", "rbxassetid://180435792" },
		walk = { "rbxassetid://180426354" },
		jump = { "rbxassetid://125750702" },
		fall = { "rbxassetid://180436148" },
	}

	local movementTracks = {}
	for state, ids in pairs(movementIds) do
		movementTracks[state] = {}
		for _, id in ipairs(ids) do
			table.insert(movementTracks[state], self:LoadTrack(id))
		end
	end

	local function stopAll()
		for _, tracks in pairs(movementTracks) do
			for _, track in ipairs(tracks) do
				track:Stop()
			end
		end
	end

	local function playState(state: string, looped: boolean)
		stopAll()
		for _, track in ipairs(movementTracks[state]) do
			track.Looped = looped
			track:Play()
		end
	end

	self.Humanoid.Running:Connect(function(speed)
		playState(speed > 0 and "walk" or "idle", true)
	end)
	self.Humanoid.Jumping:Connect(function()
		playState("jump", false)
	end)
	self.Humanoid.FreeFalling:Connect(function()
		playState("fall", false)
	end)

	playState("idle", true)
end

--============================================================
-- Shared helpers
--============================================================

local personPlace = workspace:WaitForChild("PersonPlace")
local currentWorldClone: Model? = nil
local selectedFighterName: string? = nil

-- Restores normal gameplay camera behaviour once a fighter has been
-- confirmed. Disconnecting the sway loop first prevents it from fighting
-- the engine's own Humanoid-follow camera on the next frame.
local function resetCamera()
	if swayConnection then
		swayConnection:Disconnect()
		swayConnection = nil
	end

	camera.CameraType = Enum.CameraType.Custom

	if player.Character then
		local humanoid = player.Character:WaitForChild("Humanoid")
		camera.CameraSubject = humanoid
	end

	player.PlayerGui.CharacterSelectionGui.Enabled = false
end

-- Raycasts straight down from a candidate spawn CFrame to confirm there is
-- actually solid ground beneath it before we commit a clone's position.
-- PersonPlace is expected to sit on the lobby floor, but this guards
-- against the part being moved/misconfigured and silently dropping the
-- clone through the world.
local groundCheckParams = RaycastParams.new()
groundCheckParams.FilterType = Enum.RaycastFilterType.Exclude
groundCheckParams.FilterDescendantsInstances = { currentWorldClone }

local function findGroundedCFrame(basePosition: Vector3): CFrame
	local rayOrigin = basePosition + Vector3.new(0, 5, 0)
	local result = workspace:Raycast(rayOrigin, Vector3.new(0, -20, 0), groundCheckParams)
	local groundY = result and result.Position.Y or basePosition.Y
	return CFrame.new(Vector3.new(basePosition.X, groundY, basePosition.Z))
end

--============================================================
-- 4. CHARACTER CELL SELECTION
-- Clicking a grid cell clones that fighter's model twice: once into the
-- ViewportFrame's isolated WorldModel (for the preview render, never
-- visible in the main 3D world) and once into the real workspace (so it
-- stands in the lobby as a visual confirmation of the pick). Both clones
-- get their own CharacterAnimator instance since Animators are per-Humanoid.
--============================================================

local previewCam = Instance.new("Camera")
previewCam.Parent = selectedViewport
selectedViewport.CurrentCamera = previewCam

local function ensureHumanoid(model: Model): Humanoid
	local humanoid = model:FindFirstChildWhichIsA("Humanoid")
	if not humanoid then
		humanoid = Instance.new("Humanoid")
		humanoid.Parent = model
	end
	return humanoid
end

for _, cell in ipairs(characterCells) do
	if not cell:IsA("TextButton") then
		continue
	end

	cell.MouseButton1Click:Connect(function()
		nameLabel.Text = cell.Name
		selectedFighterName = cell.Name

		-- Clear the previous preview and world clone before building the new one.
		for _, obj in ipairs(selectedWorldModel:GetChildren()) do
			obj:Destroy()
		end
		if currentWorldClone then
			currentWorldClone:Destroy()
			currentWorldClone = nil
		end

		local viewport = cell:FindFirstChild("ViewportFrame")
		local sourceWorldModel = viewport and viewport:FindFirstChild("WorldModel")
		if not sourceWorldModel then
			return
		end

		for _, model in ipairs(sourceWorldModel:GetChildren()) do
			local introId, idleId = CharacterAnimator.GetConfiguredAnimIds(model)

			-- Preview clone: rendered only inside the ViewportFrame's isolated WorldModel.
			local previewClone = model:Clone()
			previewClone.Parent = selectedWorldModel
			local previewAnimator = CharacterAnimator.new(ensureHumanoid(previewClone))

			local primary = previewClone.PrimaryPart or previewClone:FindFirstChildWhichIsA("BasePart")
			if primary then
				local offset = Vector3.new(0, 2, 5)
				previewCam.CFrame = CFrame.new(primary.Position + offset, primary.Position)
			end
			previewAnimator:PlayIntroThenIdle(introId, idleId)

			-- World clone: stands visibly in the lobby, grounded via raycast.
			currentWorldClone = model:Clone()
			currentWorldClone.Parent = workspace
			if currentWorldClone.PrimaryPart then
				currentWorldClone:SetPrimaryPartCFrame(findGroundedCFrame(personPlace.Position))
			end
			local worldAnimator = CharacterAnimator.new(ensureHumanoid(currentWorldClone))
			worldAnimator:PlayIntroThenIdle(introId, idleId)
		end
	end)
end

--============================================================
-- 5. CONFIRM / TELEPORT FLOW
-- Swaps the player's real Character for the chosen fighter template,
-- restores normal camera control, sets up movement animations for actual
-- gameplay, and hands off to TeleportService. SetTeleportGui is called
-- before Enabled is set true because TeleportService snapshots whatever
-- GUI is currently marked as the teleport screen at call time - setting
-- Enabled first would show a blank frame for a tick before the snapshot.
--============================================================

readyButton.MouseButton1Click:Connect(function()
	if not selectedFighterName then
		warn("No fighter selected!")
		return
	end

	local fightersFolder = ReplicatedStorage:WaitForChild("Fighters")
	local template = fightersFolder:FindFirstChild(selectedFighterName)
	if not template then
		warn("No fighter template found for", selectedFighterName)
		return
	end

	if player.Character then
		player.Character:Destroy()
	end

	local newCharacter = template:Clone()
	newCharacter.Name = player.Name
	newCharacter.Parent = workspace
	player.Character = newCharacter

	if newCharacter.PrimaryPart then
		newCharacter:SetPrimaryPartCFrame(findGroundedCFrame(personPlace.Position))
	end

	local humanoid = ensureHumanoid(newCharacter)
	local introId, idleId = CharacterAnimator.GetConfiguredAnimIds(newCharacter)
	local animator = CharacterAnimator.new(humanoid)
	animator:PlayIntroThenIdle(introId, idleId)
	animator:SetupMovementAnimations()

	resetCamera()

	TeleportService:SetTeleportGui(screenGui)
	screenGui.Enabled = true

	local destinationPlaceId = 136178974656056
	TeleportService:Teleport(destinationPlaceId, player)
end)
