--!strict

--[[
	HandControllerServer
	─────────────────────────────────────────────────────────────────────────
	Where:  ServerScriptService (Script)
	Pairs:  HandControllerClient (LocalScript in StarterPlayerScripts)
	Rig:    R6 only

	What it does
	  • Arms are aimed from a normalised aim vector sent by the client (the
	    camera's look direction on PC, the aim stick on touch). A hand only
	    reaches while its button is held. The server owns the maths, clamps
	    every value, and only touches the shoulder joints when something changed.
	  • Human Fall Flat style climbing. Hands hang from fixed geometry (and from
	    very heavy objects) with enough force to carry the body. Jumping while
	    hanging pulls you up and over a ledge (mantle), or hops you up the wall
	    when there is no ledge in reach. Letting go with one hand, reaching
	    higher and grabbing again climbs too. Standing players can be grabbed
	    and carried (co-op).
	  • Movable sticky grips: AlignPosition + AlignOrientation hold whatever the
	    hand touched, keep the pose it was grabbed in (no snapping), follow the
	    arm while it keeps moving, and break if stretched too far. Heavy loads
	    make the arm sluggish.
	  • R6 ragdolls with per-joint swing/twist limits, no limb self-collision,
	    jump-to-get-up, upright recovery, death ragdoll, and a safety timeout so
	    nothing stays ragdolled forever (NPCs included).
	  • Wobbly walk driven by real velocity, written at a throttled rate.
	  • Per-player rate limiting and strict argument validation on every remote.

	Attributes you can set
	  Grabbable    (bool, on a part or any ancestor)
	               false = never grabbable, true = grabbable even if CanCollide is off
	  Climbable    (bool, on a part or any ancestor)
	               false = cannot be hung from or climbed, true = climbable even
	               if it is movable (movable objects >= ClimbMinMass are climbable)
	  HF_NoRagdoll (bool, on a character Model)
	               true  = cannot be ragdolled or grabbed
	Attributes this script sets on characters (replicated, used by the client UI)
	  HF_Ragdolled, HF_GripRight, HF_GripLeft, HF_ClimbState (NONE / HANG / LEDGE)
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

---------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------

local CONFIG = {
	RemoteName = "ArmControlEvent",

	-- Arm aiming
	ArmUpdateRate = 30, -- server joint updates per second
	ArmSmoothing = 14, -- higher = snappier arms
	ArmPitchRange = math.rad(80), -- aim up/down: elevation either side of horizontal (match the client)
	ArmYawRange = math.rad(100), -- aim left/right: horizontal sweep (match the client)
	ArmOutwardRoll = math.rad(8), -- slight splay so the arms don't clip together
	ArmLoadMass = 25, -- holding more than this slows the arm
	ArmMinLoadScale = 0.2, -- slowest an arm can get under load (fraction of normal)

	-- Grabbing
	GrabRadius = 1.6,
	GrabCooldown = 0.15,
	GrabMinArmWeight = 0.5, -- arm must be at least this raised to grab
	GrabLockoutAfterRelease = 0.75, -- seconds auto-grab is paused after UNGRAB
	GrabPlayers = true,
	GrabLiveCharacters = true, -- standing players/NPCs can be held (co-op carrying) without being ragdolled
	RagdollOnGrab = false, -- true = anyone you grab is knocked limp first
	ShoveOnGrab = true, -- only used when RagdollOnGrab is on

	-- Climbing: hold on to fixed geometry (ledges, walls, scaffolding)
	GrabAnchored = true,
	ClimbStrength = 2.4, -- hand force as a multiple of body weight (>1 lets you pull yourself up)
	ClimbResponsiveness = 25,
	ClimbMaxVelocity = 40,
	ClimbBreakDistance = 6, -- the hold lets go if the hand gets dragged this far off
	ClimbMinHandY = -0.55, -- hands aimed steeper downward than this can't grab fixed geometry
	ClimbMinMass = 400, -- movable objects at least this heavy are climbable surfaces too
	ClimbHopSpeed = 26, -- jump while hanging with no ledge in reach: hop up the wall
	ClimbHopCooldown = 0.45,
	ClimbHopRegrabDelay = 0.18, -- the hands can't re-grab for this long after a hop

	-- Ledge mantle: jump while hanging at a ledge to pull up and over it
	LedgeMinAboveHand = -0.4, -- ledge top height relative to the holding hand (studs)
	LedgeMaxAboveHand = 3.4,
	LedgeInset = 1.0, -- how far into the wall the top surface is probed
	LedgeHeadroom = 5.5, -- clear height needed above the spot you end up standing on
	MantleSpeed = 20, -- rise speed (studs/s)
	MantleForwardSpeed = 14, -- speed onto the ledge (studs/s)
	MantleForce = 8, -- pull-up strength as a multiple of body weight
	MantleTimeout = 1.8, -- give up (and let go of the constraint) after this long

	-- Grip strength. Force and torque are limited by the load's mass, so a
	-- light object can never be accelerated violently.
	GripResponsiveness = 30,
	GripMaxVelocity = 45,
	GripMaxAngularVelocity = 12,
	GripMaxAccel = 450, -- studs/s^2 the hand can accelerate a load by (gravity is ~196)
	GripAngularAccel = 25, -- rad/s^2 for rotating a load
	GripMaxForce = 60000,
	GripMaxTorque = 60000,
	GripBreakDistance = 9, -- grip snaps if hand and object drift this far apart
	GripPanicSpeed = 160, -- a load (or holder) flung sideways/upward faster than this is let go and slowed
	HeldNoCollideTime = 0.75, -- body/held-object collisions stay off this long after letting go...
	HeldNoCollideMax = 3, -- ...and at most this long if they are still overlapping
	HeldNoCollideParts = 10, -- max parts of one held assembly that get collision-free treatment

	-- Ragdoll
	FallSpeed = 55, -- downward studs/s that triggers a fall ragdoll
	RagdollImmunity = 2, -- seconds of fall-immunity after getting up
	MinRagdollTime = 1.0, -- earliest a ragdoll can end
	RecoveryDelay = 2.0, -- seconds of lying still before auto-recovery
	MaxRagdollTime = 15, -- hard cap so nobody stays down forever
	SettleSpeed = 6, -- below this speed counts as "lying still"
	GroundRayLength = 3.5,
	RagdollOnDeath = true,

	-- Wobbly walking
	WobbleEnabled = true,
	WobbleRate = 30, -- updates per second
	WobbleFrequency = 9, -- radians/s at normal walking speed
	WobbleSway = math.rad(5),
	WobbleTwist = math.rad(4),
	WobbleNod = math.rad(2.5),
	WobbleLean = math.rad(8), -- forward lean into movement
	WobbleBounce = 0.06,
	WobbleSettleRate = 8,

	-- Abuse protection (token bucket per player)
	RateCapacity = 60,
	RateRefill = 45,
}

local SLOW_STEP = 0.1 -- grip validation + ragdoll recovery tick
local SNAP_EPSILON = 0.0015
local HALF_PI = math.pi / 2

---------------------------------------------------------------------
-- TYPES
---------------------------------------------------------------------

type ArmDef = {
	name: string,
	shoulder: string,
	side: number,
	mode: string,
	gripAttribute: string,
}

type Grip = {
	armAttachment: Attachment,
	targetAttachment: Attachment,
	position: AlignPosition,
	orientation: AlignOrientation?,
	target: BasePart,
	victim: Model?,
	mass: number,
	static: boolean,
	noCollide: { Instance },
	heldParts: { BasePart },
	ownedRoot: BasePart?,
}

type PendingCollision = {
	instances: { Instance },
	heldParts: { BasePart },
	body: Model,
	expires: number,
	deadline: number,
}

type Arm = {
	def: ArmDef,
	part: BasePart,
	shoulder: Motor6D,
	restC0: CFrame,
	weight: number,
	curX: number,
	curY: number,
	grip: Grip?,
	lastGrabAttempt: number,
}

type Rig = {
	character: Model,
	humanoid: Humanoid,
	root: BasePart,
	torso: BasePart,
	rootJoint: Motor6D?,
	rootBaseC0: CFrame,
	arms: { Arm },
}

type Ledge = {
	normal: Vector3, -- horizontal, points away from the wall
	standPoint: Vector3, -- a spot on top of the ledge
}

type Mantle = {
	phase: number, -- 1 = rise along the wall, 2 = move onto the ledge
	startedAt: number,
	goal: Attachment,
	rootAttachment: Attachment,
	position: AlignPosition,
	orientation: AlignOrientation,
	riseY: number,
	finalPosition: Vector3,
	facing: Vector3,
}

type PlayerState = {
	player: Player,
	rig: Rig?,
	generation: number,
	aimX: number,
	aimY: number,
	mode: string,
	raised: boolean,
	active: boolean,
	autoGrab: boolean,
	lastAimAt: number,
	noGrabUntil: number,
	tokens: number,
	tokenStamp: number,
	wobblePhase: number,
	wobbleClock: number,
	wobbleIdle: number,
	wobbleSettled: boolean,
	mantle: Mantle?,
	climbState: string,
	lastHop: number,
}

type RagdollData = {
	startedAt: number,
	permanent: boolean,
	settledSince: number?,
	motors: { Motor6D },
	created: { Instance },
	collisions: { [BasePart]: boolean },
	rootCanCollide: boolean,
	platformStand: boolean,
	autoRotate: boolean,
	requiresNeck: boolean,
}

type JointLimit = {
	swing: number,
	twist: number,
}

local ARM_DEFS: { ArmDef } = {
	{ name = "Right Arm", shoulder = "Right Shoulder", side = 1, mode = "RIGHT", gripAttribute = "HF_GripRight" },
	{ name = "Left Arm", shoulder = "Left Shoulder", side = -1, mode = "LEFT", gripAttribute = "HF_GripLeft" },
}

-- Degrees. Swing = cone around the limb, twist = rotation about the limb.
local JOINT_LIMITS: { [string]: JointLimit } = {
	["Neck"] = { swing = 40, twist = 35 },
	["Right Shoulder"] = { swing = 110, twist = 80 },
	["Left Shoulder"] = { swing = 110, twist = 80 },
	["Right Hip"] = { swing = 75, twist = 35 },
	["Left Hip"] = { swing = 75, twist = 35 },
}
local DEFAULT_LIMIT: JointLimit = { swing = 60, twist = 45 }

-- BallSocketConstraint twists about the attachment's X axis. R6 joint frames
-- don't have X along the limb, so each joint gets a fixed rotation that puts
-- X along the limb (down for arms and legs, up for the head).
local LIMB_AXIS: { [string]: CFrame } = {
	["Neck"] = CFrame.Angles(0, math.rad(-90), 0),
	["Right Shoulder"] = CFrame.Angles(0, 0, math.rad(-90)),
	["Left Shoulder"] = CFrame.Angles(0, 0, math.rad(-90)),
	["Right Hip"] = CFrame.Angles(0, 0, math.rad(-90)),
	["Left Hip"] = CFrame.Angles(0, 0, math.rad(-90)),
}

---------------------------------------------------------------------
-- STATE
---------------------------------------------------------------------

local rng = Random.new()

local states: { [Player]: PlayerState } = {}
local ragdolls: { [Model]: RagdollData } = {}
local heldCounts: { [Model]: number } = {}
local ownedRoots: { [BasePart]: number } = {}
local pendingCollisions: { PendingCollision } = {}
local recoveredAt: { [Model]: number } = setmetatable({}, { __mode = "k" }) :: any

local function getRemote(): RemoteEvent
	local existing = ReplicatedStorage:FindFirstChild(CONFIG.RemoteName)
	if existing and existing:IsA("RemoteEvent") then
		return existing
	end
	if existing then
		existing:Destroy()
	end
	local created = Instance.new("RemoteEvent")
	created.Name = CONFIG.RemoteName
	created.Parent = ReplicatedStorage
	return created
end

local remote = getRemote()

---------------------------------------------------------------------
-- SMALL HELPERS
---------------------------------------------------------------------

local function getStateForCharacter(character: Model): PlayerState?
	local player = Players:GetPlayerFromCharacter(character)
	if player then
		return states[player]
	end
	return nil
end

local function findHumanoidModel(instance: Instance): (Model?, Humanoid?)
	local current: Instance? = instance.Parent
	while current and current ~= Workspace do
		if current:IsA("Model") then
			local humanoid = current:FindFirstChildOfClass("Humanoid")
			if humanoid then
				return current, humanoid
			end
		end
		current = current.Parent
	end
	return nil, nil
end

local function isRagdollable(model: Model, humanoid: Humanoid): boolean
	if humanoid.RigType ~= Enum.HumanoidRigType.R6 or humanoid.Health <= 0 then
		return false
	end
	if model:GetAttribute("HF_NoRagdoll") == true then
		return false
	end
	return model:FindFirstChild("Torso") ~= nil and model:FindFirstChild("HumanoidRootPart") ~= nil
end

local function readBoolAttribute(part: BasePart, name: string): boolean?
	local current: Instance? = part
	while current and current ~= Workspace do
		local value = current:GetAttribute(name)
		if typeof(value) == "boolean" then
			return value
		end
		current = current.Parent
	end
	return nil
end

local function readGrabbable(part: BasePart): boolean?
	return readBoolAttribute(part, "Grabbable")
end

local function closestPointOnPart(part: BasePart, point: Vector3): Vector3
	local cframe = part.CFrame
	local half = part.Size * 0.5
	local relative = cframe:PointToObjectSpace(point)
	local clamped = Vector3.new(
		math.clamp(relative.X, -half.X, half.X),
		math.clamp(relative.Y, -half.Y, half.Y),
		math.clamp(relative.Z, -half.Z, half.Z)
	)
	return cframe:PointToWorldSpace(clamped)
end

local function handPosition(arm: BasePart): Vector3
	return (arm.CFrame * CFrame.new(0, -arm.Size.Y * 0.5, 0)).Position
end

local function consumeToken(state: PlayerState, time: number): boolean
	local elapsed = time - state.tokenStamp
	state.tokenStamp = time
	state.tokens = math.min(CONFIG.RateCapacity, state.tokens + elapsed * CONFIG.RateRefill)
	if state.tokens < 1 then
		return false
	end
	state.tokens -= 1
	return true
end

local function isSelected(state: PlayerState, arm: Arm): boolean
	return state.raised and (state.mode == "BOTH" or state.mode == arm.def.mode)
end

---------------------------------------------------------------------
-- RIG
---------------------------------------------------------------------

local function buildRig(character: Model): Rig?
	local humanoidInstance = character:WaitForChild("Humanoid", 5)
	if not humanoidInstance or not humanoidInstance:IsA("Humanoid") then
		return nil
	end
	local humanoid = humanoidInstance :: Humanoid
	if humanoid.RigType ~= Enum.HumanoidRigType.R6 then
		return nil
	end

	local rootInstance = character:WaitForChild("HumanoidRootPart", 5)
	local torsoInstance = character:WaitForChild("Torso", 5)
	if not rootInstance or not rootInstance:IsA("BasePart") then
		return nil
	end
	if not torsoInstance or not torsoInstance:IsA("BasePart") then
		return nil
	end
	local root = rootInstance :: BasePart
	local torso = torsoInstance :: BasePart

	local arms: { Arm } = {}
	for _, def in ipairs(ARM_DEFS) do
		local partInstance = character:WaitForChild(def.name, 5)
		local shoulderInstance = torso:WaitForChild(def.shoulder, 5)
		if not partInstance or not partInstance:IsA("BasePart") then
			return nil
		end
		if not shoulderInstance or not shoulderInstance:IsA("Motor6D") then
			return nil
		end
		local shoulder = shoulderInstance :: Motor6D
		table.insert(arms, {
			def = def,
			part = partInstance :: BasePart,
			shoulder = shoulder,
			restC0 = shoulder.C0,
			weight = 0,
			curX = 0,
			curY = 0,
			grip = nil,
			lastGrabAttempt = 0,
		})
	end

	local rootJointInstance = root:FindFirstChild("RootJoint")
	local rootJoint: Motor6D? = nil
	if rootJointInstance and rootJointInstance:IsA("Motor6D") then
		rootJoint = rootJointInstance :: Motor6D
	end

	return {
		character = character,
		humanoid = humanoid,
		root = root,
		torso = torso,
		rootJoint = rootJoint,
		rootBaseC0 = if rootJoint then rootJoint.C0 else CFrame.identity,
		arms = arms,
	}
end

---------------------------------------------------------------------
-- GRIPS
---------------------------------------------------------------------

local BODY_PART_NAMES = { "Head", "Torso", "Left Arm", "Right Arm", "Left Leg", "Right Leg", "HumanoidRootPart" }

local function bodyPartsOf(model: Model): { BasePart }
	local parts: { BasePart } = {}
	for _, name in ipairs(BODY_PART_NAMES) do
		local part = model:FindFirstChild(name)
		if part and part:IsA("BasePart") then
			table.insert(parts, part)
		end
	end
	return parts
end

local function releaseOwnership(root: BasePart)
	local remaining = (ownedRoots[root] or 1) - 1
	if remaining > 0 then
		ownedRoots[root] = remaining
		return
	end
	ownedRoots[root] = nil
	pcall(function()
		root:SetNetworkOwnershipAuto()
	end)
end

local function releaseArm(rig: Rig, arm: Arm)
	local grip = arm.grip
	if not grip then
		return
	end
	arm.grip = nil

	grip.position:Destroy()
	local orientation = grip.orientation
	if orientation then
		orientation:Destroy()
	end
	grip.armAttachment:Destroy()
	grip.targetAttachment:Destroy()

	-- Keep the "no collision" pairs alive for a moment so an object that is
	-- still overlapping the body isn't shoved out violently on release.
	if #grip.noCollide > 0 then
		local time = os.clock()
		table.insert(pendingCollisions, {
			instances = grip.noCollide,
			heldParts = grip.heldParts,
			body = rig.character,
			expires = time + CONFIG.HeldNoCollideTime,
			deadline = time + CONFIG.HeldNoCollideMax,
		})
	end

	local ownedRoot = grip.ownedRoot
	if ownedRoot then
		releaseOwnership(ownedRoot)
	end

	local victim = grip.victim
	if victim then
		local remaining = (heldCounts[victim] or 1) - 1
		heldCounts[victim] = if remaining > 0 then remaining else nil
	end

	if rig.character.Parent then
		rig.character:SetAttribute(arm.def.gripAttribute, false)
	end
end

local function releaseAllGrips(rig: Rig)
	for _, arm in ipairs(rig.arms) do
		releaseArm(rig, arm)
	end
end

local function loadMassOf(target: BasePart, victim: Model?): number
	if victim then
		local total = 0
		for _, descendant in ipairs(victim:GetDescendants()) do
			if descendant:IsA("BasePart") then
				total += descendant.Mass
			end
		end
		return total
	end
	return target.AssemblyMass
end

local function collectHeldParts(target: BasePart, victim: Model?, handPos: Vector3): { BasePart }
	if victim then
		local parts = bodyPartsOf(victim)
		if #parts > 0 then
			return parts
		end
	end

	local connected = target:GetConnectedParts(true)
	if #connected == 0 then
		return { target }
	end
	if #connected > CONFIG.HeldNoCollideParts then
		table.sort(connected, function(a: BasePart, b: BasePart)
			return (a.Position - handPos).Magnitude < (b.Position - handPos).Magnitude
		end)
		local trimmed: { BasePart } = {}
		for index = 1, CONFIG.HeldNoCollideParts do
			trimmed[index] = connected[index]
		end
		return trimmed
	end
	return connected
end

local function createNoCollisions(rig: Rig, heldParts: { BasePart }): { Instance }
	local created: { Instance } = {}
	local mine = bodyPartsOf(rig.character)
	for _, held in ipairs(heldParts) do
		for _, body in ipairs(mine) do
			local constraint = Instance.new("NoCollisionConstraint")
			constraint.Name = "HF_HeldNoCollide"
			constraint.Part0 = held
			constraint.Part1 = body
			constraint.Parent = rig.torso
			table.insert(created, constraint)
		end
	end
	return created
end

local function createGrip(rig: Rig, arm: Arm, target: BasePart, victim: Model?, handPos: Vector3)
	-- Both attachments start at the exact same world frame (position AND
	-- orientation), so the object is held in the pose it was grabbed in and
	-- nothing snaps on contact.
	local armAttachment = Instance.new("Attachment")
	armAttachment.Name = "HF_GripArmAttachment"
	armAttachment.CFrame = CFrame.new(arm.part.CFrame:PointToObjectSpace(handPos))
	armAttachment.Parent = arm.part

	local worldFrame = arm.part.CFrame * armAttachment.CFrame
	local targetAttachment = Instance.new("Attachment")
	targetAttachment.Name = "HF_GripTargetAttachment"
	targetAttachment.CFrame = target.CFrame:ToObjectSpace(worldFrame)
	targetAttachment.Parent = target

	local mass = loadMassOf(target, victim)
	local extent = if victim then 5 else math.max(target.Size.Magnitude, 1)
	local force = math.clamp(mass * CONFIG.GripMaxAccel, 50, CONFIG.GripMaxForce)
	local torque = math.clamp(mass * extent * extent * CONFIG.GripAngularAccel, 50, CONFIG.GripMaxTorque)

	-- The held object must never collide with the holder's body. The hand drags
	-- it through the body, and the collision response launches both of them.
	-- These are created before the grip constraints so there is no first-frame fight.
	local heldParts = collectHeldParts(target, victim, handPos)
	local noCollide = createNoCollisions(rig, heldParts)

	local alignPosition = Instance.new("AlignPosition")
	alignPosition.Name = "HF_GripPosition"
	alignPosition.Attachment0 = targetAttachment
	alignPosition.Attachment1 = armAttachment
	alignPosition.ApplyAtCenterOfMass = false
	alignPosition.RigidityEnabled = false
	alignPosition.Responsiveness = CONFIG.GripResponsiveness
	alignPosition.MaxForce = force
	alignPosition.MaxVelocity = CONFIG.GripMaxVelocity
	alignPosition.Parent = target

	local alignOrientation = Instance.new("AlignOrientation")
	alignOrientation.Name = "HF_GripOrientation"
	alignOrientation.Attachment0 = targetAttachment
	alignOrientation.Attachment1 = armAttachment
	alignOrientation.RigidityEnabled = false
	alignOrientation.Responsiveness = CONFIG.GripResponsiveness
	alignOrientation.MaxTorque = torque
	alignOrientation.MaxAngularVelocity = CONFIG.GripMaxAngularVelocity
	alignOrientation.Parent = target

	-- Let the holder's client simulate the object as well, so the hand and the
	-- object aren't being solved by two different network owners.
	local ownedRoot: BasePart? = nil
	if not victim then
		local assemblyRoot = target.AssemblyRootPart
		if assemblyRoot then
			local count = (ownedRoots[assemblyRoot] or 0) + 1
			ownedRoots[assemblyRoot] = count
			ownedRoot = assemblyRoot
			local owner = Players:GetPlayerFromCharacter(rig.character)
			if owner and count == 1 then
				pcall(function()
					assemblyRoot:SetNetworkOwner(owner)
				end)
			end
		end
	end

	arm.grip = {
		armAttachment = armAttachment,
		targetAttachment = targetAttachment,
		position = alignPosition,
		orientation = alignOrientation,
		target = target,
		victim = victim,
		mass = mass,
		static = false,
		noCollide = noCollide,
		heldParts = heldParts,
		ownedRoot = ownedRoot,
	}

	if victim then
		heldCounts[victim] = (heldCounts[victim] or 0) + 1
	end
	rig.character:SetAttribute(arm.def.gripAttribute, true)
end

-- Holding fixed geometry: the hand is pulled to the anchor point with enough
-- force to carry the whole body, so moving the arms (or jumping) while holding
-- on is what lets you climb.
local function createStaticGrip(rig: Rig, arm: Arm, target: BasePart, handPos: Vector3)
	local armAttachment = Instance.new("Attachment")
	armAttachment.Name = "HF_GripArmAttachment"
	armAttachment.CFrame = CFrame.new(arm.part.CFrame:PointToObjectSpace(handPos))
	armAttachment.Parent = arm.part

	-- Anchor on the surface itself so the hand sticks to the wall instead of
	-- hovering wherever it happened to be when it got close.
	local surfacePoint = closestPointOnPart(target, handPos)
	local anchorAttachment = Instance.new("Attachment")
	anchorAttachment.Name = "HF_GripAnchorAttachment"
	anchorAttachment.CFrame = CFrame.new(target.CFrame:PointToObjectSpace(surfacePoint))
	anchorAttachment.Parent = target

	local bodyMass = math.max(rig.root.AssemblyMass, 1)
	local strength = bodyMass * Workspace.Gravity * CONFIG.ClimbStrength

	local alignPosition = Instance.new("AlignPosition")
	alignPosition.Name = "HF_GripPosition"
	alignPosition.Attachment0 = armAttachment
	alignPosition.Attachment1 = anchorAttachment
	alignPosition.ApplyAtCenterOfMass = false
	alignPosition.RigidityEnabled = false
	alignPosition.Responsiveness = CONFIG.ClimbResponsiveness
	alignPosition.MaxForce = strength
	alignPosition.MaxVelocity = CONFIG.ClimbMaxVelocity
	alignPosition.Parent = arm.part

	arm.grip = {
		armAttachment = armAttachment,
		targetAttachment = anchorAttachment,
		position = alignPosition,
		orientation = nil,
		target = target,
		victim = nil,
		mass = bodyMass,
		static = true,
		noCollide = {},
		heldParts = {},
		ownedRoot = nil,
	}

	rig.character:SetAttribute(arm.def.gripAttribute, true)
end

-- Horizontal or upward speed only: a long fall is allowed to be fast.
local function flungSpeed(velocity: Vector3): number
	return math.max(Vector3.new(velocity.X, 0, velocity.Z).Magnitude, velocity.Y)
end

local function calmPart(part: BasePart)
	local velocity = part.AssemblyLinearVelocity
	local planar = Vector3.new(velocity.X, 0, velocity.Z)
	if planar.Magnitude > 50 then
		planar = planar.Unit * 50
	end
	part.AssemblyLinearVelocity = Vector3.new(planar.X, math.clamp(velocity.Y, -150, 50), planar.Z)
	part.AssemblyAngularVelocity = part.AssemblyAngularVelocity * 0.1
end

local function validateGrips(rig: Rig)
	for _, arm in ipairs(rig.arms) do
		local grip = arm.grip
		if not grip then
			continue
		end

		local target = grip.target
		local assemblyRoot = target.AssemblyRootPart
		local anchored = assemblyRoot ~= nil and assemblyRoot.Anchored
		local limit = if grip.static then CONFIG.ClimbBreakDistance else CONFIG.GripBreakDistance

		local broken = not target:IsDescendantOf(Workspace)
			or not arm.part:IsDescendantOf(Workspace)
			or not grip.position.Parent
			or assemblyRoot == nil
			or (anchored and not grip.static)
			or (grip.armAttachment.WorldPosition - grip.targetAttachment.WorldPosition).Magnitude > limit

		-- Safety net: if anything still goes wrong and the pair starts flying,
		-- let go and take the speed off both of them.
		local runaway = flungSpeed(target.AssemblyLinearVelocity) > CONFIG.GripPanicSpeed
			or flungSpeed(rig.root.AssemblyLinearVelocity) > CONFIG.GripPanicSpeed

		if broken or runaway then
			releaseArm(rig, arm)
			if runaway then
				calmPart(target)
				calmPart(rig.root)
			end
		end
	end
end

local function overlapsBody(heldParts: { BasePart }, body: Model): boolean
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = heldParts
	for _, part in ipairs(bodyPartsOf(body)) do
		if #Workspace:GetPartsInPart(part, params) > 0 then
			return true
		end
	end
	return false
end

local function updatePendingCollisions(time: number)
	for index = #pendingCollisions, 1, -1 do
		local entry = pendingCollisions[index]
		local finished = false
		if not entry.body.Parent or time >= entry.deadline then
			finished = true
		elseif time >= entry.expires then
			finished = not overlapsBody(entry.heldParts, entry.body)
		end

		if finished then
			for _, instance in ipairs(entry.instances) do
				instance:Destroy()
			end
			table.remove(pendingCollisions, index)
		end
	end
end

---------------------------------------------------------------------
-- CLIMBING (hang, hop up walls, mantle over ledges)
---------------------------------------------------------------------

local function isHanging(rig: Rig): boolean
	for _, arm in ipairs(rig.arms) do
		local grip = arm.grip
		if grip and grip.static then
			return true
		end
	end
	return false
end

local function standHeightOf(rig: Rig): number
	local leg = rig.character:FindFirstChild("Left Leg")
	local legHeight = if leg and leg:IsA("BasePart") then leg.Size.Y else 2
	return rig.humanoid.HipHeight + legHeight + rig.root.Size.Y * 0.5
end

-- Looks for somewhere to stand just above the hand that is holding on:
-- the wall's outward normal, a top surface within reach, a floor to stand on
-- and room for a body.
local function findLedgeFor(rig: Rig, arm: Arm): Ledge?
	local grip = arm.grip
	if not grip or not grip.static then
		return nil
	end

	local target = grip.target
	local anchor = grip.targetAttachment.WorldPosition
	local rootPosition = rig.root.Position

	-- Direction from the body towards the wall.
	local toWall = Vector3.new(anchor.X - rootPosition.X, 0, anchor.Z - rootPosition.Z)
	if toWall.Magnitude < 0.05 then
		local look = rig.root.CFrame.LookVector
		toWall = Vector3.new(look.X, 0, look.Z)
	end
	if toWall.Magnitude < 0.05 then
		return nil
	end
	local wallDirection = toWall.Unit

	-- Wall normal, measured on the very part being held.
	local onlyTarget = RaycastParams.new()
	onlyTarget.FilterType = Enum.RaycastFilterType.Include
	onlyTarget.FilterDescendantsInstances = { target }
	local wallHit = Workspace:Raycast(anchor - wallDirection * 2.5, wallDirection * 5, onlyTarget)

	local normal = -wallDirection
	local surface = anchor
	if wallHit and math.abs(wallHit.Normal.Y) < 0.5 then
		normal = Vector3.new(wallHit.Normal.X, 0, wallHit.Normal.Z).Unit
		surface = wallHit.Position
	end

	local world = RaycastParams.new()
	world.FilterType = Enum.RaycastFilterType.Exclude
	world.FilterDescendantsInstances = { rig.character }
	world.RespectCanCollide = true

	-- Cast straight down just inside the wall to find the top surface.
	local probe = surface - normal * CONFIG.LedgeInset
	local startHeight = anchor.Y + CONFIG.LedgeMaxAboveHand + 0.8
	local length = CONFIG.LedgeMaxAboveHand - CONFIG.LedgeMinAboveHand + 1.1
	local top = Workspace:Raycast(Vector3.new(probe.X, startHeight, probe.Z), Vector3.new(0, -length, 0), world)
	if not top or top.Normal.Y < 0.7 then
		return nil
	end
	local above = top.Position.Y - anchor.Y
	if above < CONFIG.LedgeMinAboveHand or above > CONFIG.LedgeMaxAboveHand then
		return nil
	end

	-- Somewhere to stand, a little further onto the ledge, with room for a body.
	local standXZ = probe - normal * 0.6
	local floor = Workspace:Raycast(
		Vector3.new(standXZ.X, top.Position.Y + 1, standXZ.Z),
		Vector3.new(0, -2, 0),
		world
	)
	if not floor or math.abs(floor.Position.Y - top.Position.Y) > 0.6 then
		return nil
	end
	local blocked = Workspace:Raycast(
		floor.Position + Vector3.new(0, 0.2, 0),
		Vector3.new(0, CONFIG.LedgeHeadroom, 0),
		world
	)
	if blocked then
		return nil
	end

	return { normal = normal, standPoint = floor.Position }
end

local function findAnyLedge(rig: Rig): Ledge?
	for _, arm in ipairs(rig.arms) do
		local ledge = findLedgeFor(rig, arm)
		if ledge then
			return ledge
		end
	end
	return nil
end

local function setGoal(goal: Attachment, position: Vector3, facing: Vector3)
	local worldFrame = CFrame.lookAt(position, position + facing)
	local ok = pcall(function()
		(goal :: any).WorldCFrame = worldFrame
	end)
	if ok then
		return
	end
	-- Fall back to the Terrain-relative frame (Terrain sits at the origin).
	local okRelative, relative = pcall(function()
		return Workspace.Terrain.CFrame:ToObjectSpace(worldFrame)
	end)
	goal.CFrame = if okRelative then relative else worldFrame
end

local function cancelMantle(state: PlayerState)
	local mantle = state.mantle
	if not mantle then
		return
	end
	state.mantle = nil
	mantle.position:Destroy()
	mantle.orientation:Destroy()
	mantle.rootAttachment:Destroy()
	mantle.goal:Destroy()
end

-- The pull-up is one smooth, strong constraint: first up the wall until the
-- feet clear the ledge, then onto it. The hands let go first so the grips
-- don't fight the pull.
local function startMantle(state: PlayerState, rig: Rig, ledge: Ledge, time: number)
	if state.mantle then
		return
	end

	releaseAllGrips(rig)
	state.noGrabUntil = time + CONFIG.MantleTimeout

	local root = rig.root
	local mass = math.max(root.AssemblyMass, 1)
	local facing = -ledge.normal
	local standHeight = standHeightOf(rig)
	local riseY = ledge.standPoint.Y + standHeight + 0.35
	local finalPosition =
		Vector3.new(ledge.standPoint.X, ledge.standPoint.Y + standHeight + 0.1, ledge.standPoint.Z)

	local goal = Instance.new("Attachment")
	goal.Name = "HF_MantleGoal"
	goal.Parent = Workspace.Terrain
	setGoal(goal, Vector3.new(root.Position.X, riseY, root.Position.Z), facing)

	local rootAttachment = Instance.new("Attachment")
	rootAttachment.Name = "HF_MantleRoot"
	rootAttachment.Parent = root

	local alignPosition = Instance.new("AlignPosition")
	alignPosition.Name = "HF_MantlePosition"
	alignPosition.Attachment0 = rootAttachment
	alignPosition.Attachment1 = goal
	alignPosition.ApplyAtCenterOfMass = false
	alignPosition.RigidityEnabled = false
	alignPosition.Responsiveness = 35
	alignPosition.MaxForce = mass * Workspace.Gravity * CONFIG.MantleForce
	alignPosition.MaxVelocity = CONFIG.MantleSpeed
	alignPosition.Parent = root

	local alignOrientation = Instance.new("AlignOrientation")
	alignOrientation.Name = "HF_MantleOrientation"
	alignOrientation.Attachment0 = rootAttachment
	alignOrientation.Attachment1 = goal
	alignOrientation.RigidityEnabled = false
	alignOrientation.Responsiveness = 20
	alignOrientation.MaxTorque = mass * 600
	alignOrientation.MaxAngularVelocity = 8
	alignOrientation.Parent = root

	state.mantle = {
		phase = 1,
		startedAt = time,
		goal = goal,
		rootAttachment = rootAttachment,
		position = alignPosition,
		orientation = alignOrientation,
		riseY = riseY,
		finalPosition = finalPosition,
		facing = facing,
	}
end

local function updateMantle(state: PlayerState, rig: Rig, time: number)
	local mantle = state.mantle
	if not mantle then
		return
	end

	local root = rig.root
	if
		rig.humanoid.Health <= 0
		or not root:IsDescendantOf(Workspace)
		or time - mantle.startedAt > CONFIG.MantleTimeout
	then
		cancelMantle(state)
		return
	end

	if mantle.phase == 1 then
		if root.Position.Y >= mantle.riseY - 0.4 then
			mantle.phase = 2
			mantle.position.MaxVelocity = CONFIG.MantleForwardSpeed
			setGoal(mantle.goal, mantle.finalPosition, mantle.facing)
		end
	else
		local offset = root.Position - mantle.finalPosition
		if Vector3.new(offset.X, 0, offset.Z).Magnitude < 0.6 then
			cancelMantle(state)
			state.noGrabUntil = time + 0.4
			root.AssemblyLinearVelocity = Vector3.zero
		end
	end
end

-- Mirrors the climbing state to the client (HF_ClimbState) so it can show
-- the right prompt: NONE, HANG (holding on) or LEDGE (can pull up right now).
local function updateClimbState(state: PlayerState, rig: Rig)
	local value = "NONE"
	if not state.mantle and isHanging(rig) then
		value = if findAnyLedge(rig) ~= nil then "LEDGE" else "HANG"
	end
	if value ~= state.climbState then
		state.climbState = value
		rig.character:SetAttribute("HF_ClimbState", value)
	end
end

-- Jump / climb button while holding on to something.
local function handleClimb(state: PlayerState, rig: Rig, time: number)
	if state.mantle or ragdolls[rig.character] or not isHanging(rig) then
		return
	end

	local ledge = findAnyLedge(rig)
	if ledge then
		startMantle(state, rig, ledge, time)
		return
	end

	-- No ledge in reach: let go, hop, and the hands catch the wall again a
	-- little higher up.
	if time - state.lastHop < CONFIG.ClimbHopCooldown then
		return
	end
	state.lastHop = time
	releaseAllGrips(rig)
	state.noGrabUntil = time + CONFIG.ClimbHopRegrabDelay
	remote:FireClient(state.player, "Impulse", Vector3.new(0, CONFIG.ClimbHopSpeed, 0))
end

---------------------------------------------------------------------
-- RAGDOLL
---------------------------------------------------------------------

local function resetWobble(state: PlayerState, rig: Rig)
	local joint = rig.rootJoint
	if joint then
		joint.C0 = rig.rootBaseC0
	end
	state.wobbleIdle = 0
	state.wobbleSettled = true
end

local function ragdollCharacter(character: Model, permanent: boolean): boolean
	local existing = ragdolls[character]
	if existing then
		if permanent then
			existing.permanent = true
		end
		return true
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local rootInstance = character:FindFirstChild("HumanoidRootPart")
	local torsoInstance = character:FindFirstChild("Torso")
	if not humanoid or humanoid.RigType ~= Enum.HumanoidRigType.R6 then
		return false
	end
	if not rootInstance or not rootInstance:IsA("BasePart") then
		return false
	end
	if not torsoInstance or not torsoInstance:IsA("BasePart") then
		return false
	end
	if humanoid.Health <= 0 and not permanent then
		return false
	end
	local root = rootInstance :: BasePart

	local data: RagdollData = {
		startedAt = os.clock(),
		permanent = permanent,
		settledSince = nil,
		motors = {},
		created = {},
		collisions = {},
		rootCanCollide = root.CanCollide,
		platformStand = humanoid.PlatformStand,
		autoRotate = humanoid.AutoRotate,
		requiresNeck = humanoid.RequiresNeck,
	}
	ragdolls[character] = data

	-- A ragdolled player can't hold anything, and the wobble offset must be
	-- cleared before joint frames are copied into the constraints.
	local ownerState = getStateForCharacter(character)
	local ownerRig = if ownerState then ownerState.rig else nil
	if ownerState and ownerRig and ownerRig.character == character then
		releaseAllGrips(ownerRig)
		cancelMantle(ownerState)
		resetWobble(ownerState, ownerRig)
	end

	local function makeCollidable(part: BasePart)
		if data.collisions[part] == nil then
			data.collisions[part] = part.CanCollide
		end
		part.CanCollide = true
	end

	for _, descendant in ipairs(character:GetDescendants()) do
		if not descendant:IsA("Motor6D") then
			continue
		end
		local motor = descendant :: Motor6D
		local part0 = motor.Part0
		local part1 = motor.Part1

		-- The root joint (HumanoidRootPart <-> Torso) stays intact so the
		-- body tumbles as one rigid core and the camera keeps following it.
		if not part0 or not part1 or part0 == root then
			continue
		end

		local axis = LIMB_AXIS[motor.Name] or CFrame.identity
		local limit = JOINT_LIMITS[motor.Name] or DEFAULT_LIMIT

		local a0 = Instance.new("Attachment")
		a0.Name = "HF_RagdollA0"
		a0.CFrame = motor.C0 * axis
		a0.Parent = part0

		local a1 = Instance.new("Attachment")
		a1.Name = "HF_RagdollA1"
		a1.CFrame = motor.C1 * axis
		a1.Parent = part1

		local socket = Instance.new("BallSocketConstraint")
		socket.Name = "HF_RagdollSocket"
		socket.Attachment0 = a0
		socket.Attachment1 = a1
		socket.LimitsEnabled = true
		socket.UpperAngle = limit.swing
		socket.TwistLimitsEnabled = true
		socket.TwistLowerAngle = -limit.twist
		socket.TwistUpperAngle = limit.twist
		socket.Parent = part0

		-- Neighbouring limbs must not fight each other.
		local noCollide = Instance.new("NoCollisionConstraint")
		noCollide.Name = "HF_RagdollNoCollide"
		noCollide.Part0 = part0
		noCollide.Part1 = part1
		noCollide.Parent = part0

		table.insert(data.created, a0)
		table.insert(data.created, a1)
		table.insert(data.created, socket)
		table.insert(data.created, noCollide)
		table.insert(data.motors, motor)

		makeCollidable(part0)
		makeCollidable(part1)
		motor.Enabled = false
	end

	root.CanCollide = false

	humanoid.RequiresNeck = false
	humanoid.AutoRotate = false
	humanoid.PlatformStand = true
	pcall(function()
		humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	end)

	character:SetAttribute("HF_Ragdolled", true)
	return true
end

local function computeStandingCFrame(character: Model, humanoid: Humanoid, root: BasePart, torso: BasePart): CFrame
	local torsoFrame = torso.CFrame
	local look = torsoFrame.LookVector
	local up = torsoFrame.UpVector

	local facing: Vector3
	if look.Y > 0.6 then
		-- Lying on the back: sit up towards the feet.
		facing = Vector3.new(-up.X, 0, -up.Z)
	elseif look.Y < -0.6 then
		-- Lying face down: push up towards the head.
		facing = Vector3.new(up.X, 0, up.Z)
	else
		facing = Vector3.new(look.X, 0, look.Z)
	end
	if facing.Magnitude < 0.01 then
		facing = Vector3.new(look.X, 0, look.Z)
	end
	if facing.Magnitude < 0.01 then
		facing = Vector3.new(0, 0, -1)
	end
	facing = facing.Unit

	local position = torsoFrame.Position
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { character }
	params.RespectCanCollide = true

	local leg = character:FindFirstChild("Left Leg")
	local legHeight = if leg and leg:IsA("BasePart") then leg.Size.Y else 2
	local standHeight = humanoid.HipHeight + legHeight + root.Size.Y * 0.5

	local y = position.Y
	local hit = Workspace:Raycast(position + Vector3.new(0, 1.5, 0), Vector3.new(0, -10, 0), params)
	if hit then
		y = hit.Position.Y + standHeight + 0.15
	end

	local standingPosition = Vector3.new(position.X, y, position.Z)
	return CFrame.lookAt(standingPosition, standingPosition + facing)
end

local function recoverCharacter(character: Model)
	local data = ragdolls[character]
	if not data then
		return
	end
	ragdolls[character] = nil

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local rootInstance = character:FindFirstChild("HumanoidRootPart")
	local torsoInstance = character:FindFirstChild("Torso")
	local alive = humanoid ~= nil and humanoid.Health > 0

	-- Stand the body upright *before* the joints snap the limbs back, so the
	-- character never pops into a twisted pose.
	if
		alive
		and humanoid
		and rootInstance
		and rootInstance:IsA("BasePart")
		and torsoInstance
		and torsoInstance:IsA("BasePart")
	then
		local standing = computeStandingCFrame(character, humanoid, rootInstance, torsoInstance)
		for _, descendant in ipairs(character:GetDescendants()) do
			if descendant:IsA("BasePart") then
				descendant.AssemblyLinearVelocity = Vector3.zero
				descendant.AssemblyAngularVelocity = Vector3.zero
			end
		end
		rootInstance.CFrame = standing
	end

	for _, instance in ipairs(data.created) do
		instance:Destroy()
	end
	for _, motor in ipairs(data.motors) do
		if motor.Parent then
			motor.Enabled = true
		end
	end
	for part, canCollide in pairs(data.collisions) do
		if part.Parent then
			part.CanCollide = canCollide
		end
	end
	if rootInstance and rootInstance:IsA("BasePart") then
		rootInstance.CanCollide = data.rootCanCollide
	end

	if humanoid then
		humanoid.RequiresNeck = data.requiresNeck
		humanoid.AutoRotate = data.autoRotate
		humanoid.PlatformStand = data.platformStand
		if humanoid.Health > 0 then
			pcall(function()
				humanoid:ChangeState(Enum.HumanoidStateType.GettingUp)
			end)
		end
	end

	character:SetAttribute("HF_Ragdolled", false)
	recoveredAt[character] = os.clock()
end

local function isGrounded(character: Model, torso: BasePart): boolean
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { character }
	params.RespectCanCollide = true
	return Workspace:Raycast(torso.Position, Vector3.new(0, -CONFIG.GroundRayLength, 0), params) ~= nil
end

local function shoveCharacter(victim: Model, from: Vector3)
	local torsoInstance = victim:FindFirstChild("Torso")
	if not torsoInstance or not torsoInstance:IsA("BasePart") then
		return
	end
	local torso = torsoInstance :: BasePart

	local away = torso.Position - from
	local direction = if away.Magnitude > 0.01 then away.Unit else Vector3.new(0, 0, -1)
	local velocityChange = direction * rng:NextNumber(8, 18)
		+ Vector3.new(rng:NextNumber(-4, 4), rng:NextNumber(4, 12), rng:NextNumber(-4, 4))

	-- A client-owned character has to be pushed by its owner, otherwise the
	-- server's impulse can be overwritten by that client's physics.
	local victimPlayer = Players:GetPlayerFromCharacter(victim)
	if victimPlayer then
		remote:FireClient(victimPlayer, "Impulse", velocityChange)
	else
		torso:ApplyImpulse(velocityChange * torso.AssemblyMass)
	end
end

local function requestGetUp(character: Model): boolean
	local data = ragdolls[character]
	if not data or data.permanent then
		return false
	end
	if os.clock() - data.startedAt < CONFIG.MinRagdollTime then
		return false
	end
	if (heldCounts[character] or 0) > 0 then
		return false
	end
	local torso = character:FindFirstChild("Torso")
	if not torso or not torso:IsA("BasePart") or not isGrounded(character, torso) then
		return false
	end
	recoverCharacter(character)
	return true
end

local function updateRagdolls(time: number)
	for character, data in pairs(ragdolls) do
		if not character.Parent then
			ragdolls[character] = nil
			continue
		end
		if data.permanent then
			continue
		end

		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health <= 0 then
			data.permanent = true
			continue
		end

		local torso = character:FindFirstChild("Torso")
		if not torso or not torso:IsA("BasePart") then
			recoverCharacter(character)
			continue
		end

		-- Never drop somebody who is still being held.
		if (heldCounts[character] or 0) > 0 then
			data.settledSince = nil
			continue
		end

		local elapsed = time - data.startedAt
		local settled = isGrounded(character, torso) and torso.AssemblyLinearVelocity.Magnitude < CONFIG.SettleSpeed

		if settled then
			local since = data.settledSince
			if since == nil then
				data.settledSince = time
			elseif time - since >= CONFIG.RecoveryDelay and elapsed >= CONFIG.MinRagdollTime then
				recoverCharacter(character)
				continue
			end
		else
			data.settledSince = nil
		end

		if elapsed >= CONFIG.MaxRagdollTime then
			recoverCharacter(character)
		end
	end
end

local function checkFall(rig: Rig, time: number)
	local character = rig.character
	if ragdolls[character] or isHanging(rig) then
		return
	end
	if time - (recoveredAt[character] or 0) < CONFIG.RagdollImmunity then
		return
	end

	local humanoidState = rig.humanoid:GetState()
	local falling = humanoidState == Enum.HumanoidStateType.Freefall
		or humanoidState == Enum.HumanoidStateType.FallingDown

	if falling and rig.root.AssemblyLinearVelocity.Y < -CONFIG.FallSpeed then
		ragdollCharacter(character, false)
	end
end

---------------------------------------------------------------------
-- ARM AIMING
---------------------------------------------------------------------

local function computeC0(arm: Arm): CFrame
	local rest = arm.restC0
	if arm.weight <= 0 then
		return rest
	end

	-- Stick up/down raises the arm, stick left/right sweeps it sideways.
	-- Applied in torso space on top of the joint's own rest rotation, so it
	-- works for both shoulders.
	local orientation = CFrame.Angles(0, -arm.curX * CONFIG.ArmYawRange, 0)
		* CFrame.Angles(HALF_PI + arm.curY * CONFIG.ArmPitchRange, 0, 0)
		* CFrame.Angles(0, 0, arm.def.side * CONFIG.ArmOutwardRoll)

	local aimed = CFrame.new(rest.Position) * orientation * rest.Rotation
	return rest:Lerp(aimed, arm.weight)
end

local function approach(current: number, target: number, alpha: number): (number, boolean)
	local difference = target - current
	if difference == 0 then
		return current, false
	end
	if math.abs(difference) < SNAP_EPSILON then
		return target, true
	end
	return current + difference * alpha, true
end

local function stepArm(state: PlayerState, arm: Arm, dt: number)
	local targetWeight = if isSelected(state, arm) then 1 else 0

	-- Heavy loads make the arm move more slowly.
	local loadScale = 1
	local grip = arm.grip
	if grip and not grip.static then
		loadScale = math.clamp(CONFIG.ArmLoadMass / math.max(grip.mass, 0.01), CONFIG.ArmMinLoadScale, 1)
	end
	local alpha = 1 - math.exp(-CONFIG.ArmSmoothing * loadScale * dt)

	local newX, movedX = approach(arm.curX, state.aimX, alpha)
	local newY, movedY = approach(arm.curY, state.aimY, alpha)
	local newWeight, movedWeight = approach(arm.weight, targetWeight, alpha)
	arm.curX, arm.curY, arm.weight = newX, newY, newWeight

	-- Only write the joint when it would visibly change.
	if movedWeight or ((movedX or movedY) and arm.weight > 0) then
		arm.shoulder.C0 = computeC0(arm)
	end
end

---------------------------------------------------------------------
-- GRABBING
---------------------------------------------------------------------

local function findGrabTarget(rig: Rig, arm: Arm, handPos: Vector3): (BasePart?, boolean)
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { rig.character }
	params.MaxParts = 40

	-- Fixed geometry can only be grabbed when the hand isn't pointing at the
	-- floor, otherwise holding the button while walking would glue you to the ground.
	local handDirection = -arm.part.CFrame.UpVector
	local canClimb = CONFIG.GrabAnchored and handDirection.Y > CONFIG.ClimbMinHandY

	local best: BasePart? = nil
	local bestStatic = false
	local bestDistance = CONFIG.GrabRadius

	for _, part in ipairs(Workspace:GetPartBoundsInRadius(handPos, CONFIG.GrabRadius, params)) do
		local assemblyRoot = part.AssemblyRootPart
		if not assemblyRoot then
			continue
		end

		-- Fixed geometry and very heavy objects are surfaces to hang from and
		-- climb. Everything else is carried.
		local climbFlag = readBoolAttribute(part, "Climbable")
		local isStatic = false
		if assemblyRoot.Anchored then
			if climbFlag == false then
				continue
			end
			isStatic = true
		elseif climbFlag == true or (climbFlag == nil and assemblyRoot.AssemblyMass >= CONFIG.ClimbMinMass) then
			isStatic = true
		end
		if isStatic and not canClimb then
			if assemblyRoot.Anchored then
				continue
			end
			isStatic = false -- hand pointing down: carry the heavy thing instead
		end

		local explicit = readGrabbable(part)
		if explicit == false then
			continue
		end

		local model, humanoid = findHumanoidModel(part)
		local isCharacterPart = false
		if model and humanoid then
			isCharacterPart = true
			if isStatic then
				continue
			end
			if not CONFIG.GrabPlayers and Players:GetPlayerFromCharacter(model) then
				continue
			end
			if not ragdolls[model] and not CONFIG.GrabLiveCharacters then
				if not (CONFIG.RagdollOnGrab and isRagdollable(model, humanoid)) then
					continue
				end
			end
		end

		if not isCharacterPart and explicit ~= true and not part.CanCollide then
			continue
		end

		local distance = (closestPointOnPart(part, handPos) - handPos).Magnitude
		if distance < bestDistance then
			best = part
			bestStatic = isStatic
			bestDistance = distance
		end
	end

	return best, bestStatic
end

local function tryGrab(rig: Rig, arm: Arm, time: number)
	if arm.grip or time - arm.lastGrabAttempt < CONFIG.GrabCooldown then
		return
	end
	arm.lastGrabAttempt = time

	local hand = handPosition(arm.part)
	local target, isStatic = findGrabTarget(rig, arm, hand)
	if not target then
		return
	end

	if isStatic then
		createStaticGrip(rig, arm, target, hand)
		return
	end

	local victim: Model? = nil
	local victimModel, victimHumanoid = findHumanoidModel(target)
	if victimModel and victimHumanoid then
		victim = victimModel
		if CONFIG.RagdollOnGrab and not ragdolls[victimModel] and isRagdollable(victimModel, victimHumanoid) then
			if ragdollCharacter(victimModel, false) and CONFIG.ShoveOnGrab then
				shoveCharacter(victimModel, arm.part.Position)
			end
		end
	end

	createGrip(rig, arm, target, victim, hand)
end

local function autoGrab(state: PlayerState, rig: Rig, time: number)
	if not state.autoGrab or not state.active or time < state.noGrabUntil then
		return
	end
	if time - state.lastAimAt > 1 then
		return -- client went quiet, don't keep grabbing on stale input
	end

	for _, arm in ipairs(rig.arms) do
		if arm.grip == nil and arm.weight >= CONFIG.GrabMinArmWeight and isSelected(state, arm) then
			tryGrab(rig, arm, time)
		end
	end
end

---------------------------------------------------------------------
-- WOBBLY WALKING
---------------------------------------------------------------------

local WOBBLE_STEP = 1 / CONFIG.WobbleRate

local function updateWobble(state: PlayerState, rig: Rig, dt: number)
	local joint = rig.rootJoint
	if not CONFIG.WobbleEnabled or not joint then
		return
	end

	state.wobbleClock += dt
	if state.wobbleClock < WOBBLE_STEP then
		return
	end
	local step = state.wobbleClock
	state.wobbleClock = 0

	local humanoid = rig.humanoid
	local velocity = rig.root.AssemblyLinearVelocity
	local planar = Vector3.new(velocity.X, 0, velocity.Z)
	local speed = planar.Magnitude

	local walking = humanoid.MoveDirection.Magnitude > 0.05
		and humanoid.FloorMaterial ~= Enum.Material.Air
		and speed > 1.5

	if walking then
		local reference = math.max(humanoid.WalkSpeed, 1)
		local intensity = math.clamp(speed / reference, 0, 1.25)

		state.wobblePhase += step * CONFIG.WobbleFrequency * math.clamp(speed / 16, 0.5, 1.5)
		state.wobbleIdle = 0
		state.wobbleSettled = false
		local phase = state.wobblePhase

		-- The offsets are applied in HumanoidRootPart space (left-multiplied),
		-- because the R6 root joint's own frame is rotated.
		local sway = math.sin(phase) * CONFIG.WobbleSway * intensity
		local twist = -math.sin(phase) * CONFIG.WobbleTwist * intensity
		local nod = math.cos(phase * 2) * CONFIG.WobbleNod * intensity
		local bounce = math.abs(math.sin(phase)) * CONFIG.WobbleBounce * intensity

		-- Lean into the direction of travel (forward is -Z, so forward = negative pitch).
		local localVelocity = rig.root.CFrame:VectorToObjectSpace(planar)
		local lean = math.clamp(localVelocity.Z / reference, -1, 1) * CONFIG.WobbleLean

		joint.C0 = CFrame.new(0, bounce, 0) * CFrame.Angles(nod + lean, twist, sway) * rig.rootBaseC0
	elseif not state.wobbleSettled then
		state.wobbleIdle += step
		if state.wobbleIdle >= 0.6 then
			joint.C0 = rig.rootBaseC0
			state.wobbleSettled = true
		else
			local alpha = 1 - math.exp(-CONFIG.WobbleSettleRate * step)
			joint.C0 = joint.C0:Lerp(rig.rootBaseC0, alpha)
		end
	end
end

---------------------------------------------------------------------
-- REMOTES
---------------------------------------------------------------------

local function handleAim(state: PlayerState, rig: Rig, ...: any)
	local x, y, mode, active, raised, autoGrabEnabled = ...

	if typeof(x) ~= "number" or typeof(y) ~= "number" or typeof(mode) ~= "string" then
		return
	end
	if x ~= x or y ~= y then
		return -- NaN
	end
	if mode ~= "BOTH" and mode ~= "RIGHT" and mode ~= "LEFT" then
		return
	end

	local clampedX = math.clamp(x, -1, 1)
	local clampedY = math.clamp(y, -1, 1)

	local wasRaised = state.raised
	local modeChanged = mode ~= state.mode

	state.aimX = clampedX
	state.aimY = clampedY
	state.mode = mode
	state.active = active == true
	state.raised = raised == true
	state.autoGrab = autoGrabEnabled ~= false
	state.lastAimAt = os.clock()

	-- Lowering the arms, or switching an arm out of use, lets go of its load.
	if modeChanged or (wasRaised and not state.raised) then
		for _, arm in ipairs(rig.arms) do
			if not isSelected(state, arm) then
				releaseArm(rig, arm)
			end
		end
	end
end

remote.OnServerEvent:Connect(function(player: Player, action: any, ...: any)
	local state = states[player]
	if not state or typeof(action) ~= "string" then
		return
	end

	local time = os.clock()
	if not consumeToken(state, time) then
		return
	end

	local rig = state.rig
	if not rig or not rig.character.Parent or rig.humanoid.Health <= 0 then
		return
	end

	if action == "Aim" then
		handleAim(state, rig, ...)
	elseif action == "Release" then
		releaseAllGrips(rig)
		state.noGrabUntil = time + CONFIG.GrabLockoutAfterRelease
	elseif action == "GetUp" then
		requestGetUp(rig.character)
	elseif action == "Climb" then
		handleClimb(state, rig, time)
	end
end)

---------------------------------------------------------------------
-- MAIN LOOP
---------------------------------------------------------------------

local ARM_STEP = 1 / CONFIG.ArmUpdateRate
local armClock = 0
local slowClock = 0

RunService.Heartbeat:Connect(function(dt: number)
	local time = os.clock()

	armClock += dt
	local stepArmsNow = armClock >= ARM_STEP
	local armDt = armClock
	if stepArmsNow then
		armClock = 0
	end

	slowClock += dt
	local slowTick = slowClock >= SLOW_STEP
	if slowTick then
		slowClock = 0
	end

	for _, state in pairs(states) do
		local rig = state.rig
		if not rig or not rig.character.Parent then
			continue
		end

		if rig.humanoid.Health > 0 and not ragdolls[rig.character] then
			if stepArmsNow then
				for _, arm in ipairs(rig.arms) do
					stepArm(state, arm, armDt)
				end
			end
			if state.mantle then
				updateMantle(state, rig, time)
			else
				autoGrab(state, rig, time)
				updateWobble(state, rig, dt)
				checkFall(rig, time)
			end
		end

		if slowTick then
			validateGrips(rig)
			updateClimbState(state, rig)
		end
	end

	if slowTick then
		updateRagdolls(time)
		updatePendingCollisions(time)
	end
end)

---------------------------------------------------------------------
-- PLAYER LIFECYCLE
---------------------------------------------------------------------

local function createState(player: Player): PlayerState
	return {
		player = player,
		rig = nil,
		generation = 0,
		aimX = 0,
		aimY = 0,
		mode = "BOTH",
		raised = false,
		active = false,
		autoGrab = true,
		lastAimAt = 0,
		noGrabUntil = 0,
		tokens = CONFIG.RateCapacity,
		tokenStamp = os.clock(),
		wobblePhase = 0,
		wobbleClock = 0,
		wobbleIdle = 0,
		wobbleSettled = true,
		mantle = nil,
		climbState = "NONE",
		lastHop = 0,
	}
end

local function setupCharacter(state: PlayerState, character: Model)
	state.generation += 1
	local generation = state.generation

	state.rig = nil
	state.aimX, state.aimY = 0, 0
	state.mode = "BOTH"
	state.raised = false
	state.active = false
	state.autoGrab = true
	state.noGrabUntil = 0
	state.wobblePhase = 0
	state.wobbleIdle = 0
	state.wobbleSettled = true
	cancelMantle(state)
	state.climbState = "NONE"
	state.lastHop = 0

	local builtRig = buildRig(character)
	if not builtRig or state.generation ~= generation then
		return
	end
	local rig: Rig = builtRig
	state.rig = rig

	-- Take over death handling so the body ragdolls instead of falling apart.
	if CONFIG.RagdollOnDeath then
		rig.humanoid.BreakJointsOnDeath = false
	end

	rig.humanoid.Died:Connect(function()
		cancelMantle(state)
		releaseAllGrips(rig)
		if CONFIG.RagdollOnDeath then
			ragdollCharacter(character, true)
		end
	end)
end

local function teardownCharacter(state: PlayerState, character: Model)
	cancelMantle(state)
	local rig = state.rig
	if rig and rig.character == character then
		releaseAllGrips(rig)
		state.rig = nil
	end
	ragdolls[character] = nil
	heldCounts[character] = nil
end

local function setupPlayer(player: Player)
	local state = createState(player)
	states[player] = state

	player.CharacterAdded:Connect(function(character)
		setupCharacter(state, character)
	end)

	player.CharacterRemoving:Connect(function(character)
		teardownCharacter(state, character)
	end)

	local existing = player.Character
	if existing then
		task.spawn(setupCharacter, state, existing)
	end
end

Players.PlayerAdded:Connect(setupPlayer)
for _, player in ipairs(Players:GetPlayers()) do
	setupPlayer(player)
end

Players.PlayerRemoving:Connect(function(player)
	local state = states[player]
	if state then
		cancelMantle(state)
		local rig = state.rig
		if rig then
			releaseAllGrips(rig)
			ragdolls[rig.character] = nil
			heldCounts[rig.character] = nil
		end
	end
	states[player] = nil
end)
