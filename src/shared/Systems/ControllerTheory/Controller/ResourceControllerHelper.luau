--!strict
--!native
--!optimize 2

--[=[
	@class ResourceControllerHelper
	Channel state allocation, score preset resets, and effective frame-time resolution.
]=]

const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

const ControllerTheoryConfig =
	require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs"):WaitForChild("ControllerTheoryConfig"))
const ControllerTheoryMath = require(script.Parent.Parent:WaitForChild("Core"):WaitForChild("ControllerTheoryMath"))

const INITIAL_SCORE = ControllerTheoryConfig.ControllerInitialScore :: number
const BASE_HOLD_FRAMES = ControllerTheoryConfig.ControllerBaseCeilingHoldFrames :: number

local ResourceControllerHelper = {}

function ResourceControllerHelper.CreateChannelState(): ControllerTheoryMath.ChannelState
	return {
		RawScore = INITIAL_SCORE,
		Score = INITIAL_SCORE,
		PreviousError = 0,
		CeilingScore = INITIAL_SCORE,
		CeilingUnitCost = 0,
		StableFrames = 0,
		HoldTargetFrames = BASE_HOLD_FRAMES,
		ProbingCeiling = false,
		GetLoadFraction = nil,
		ScoreFromLoadFraction = nil,
	}
end

local function resetChannelState(Channel: ControllerTheoryMath.ChannelState, TargetScore: number)
	Channel.RawScore = TargetScore
	Channel.Score = TargetScore
	Channel.PreviousError = 0
	Channel.CeilingScore = TargetScore
	Channel.CeilingUnitCost = 0
	Channel.StableFrames = 0
	Channel.HoldTargetFrames = BASE_HOLD_FRAMES
	Channel.ProbingCeiling = false
end

function ResourceControllerHelper.ResolveEffectiveFrameTime(
	SchedulerDeltaTime: number,
	ActiveWorkSpan: number,
	TargetFrameTime: number
): number
	if SchedulerDeltaTime > TargetFrameTime * 1.08 then
		return math.max(SchedulerDeltaTime, ActiveWorkSpan)
	end
	return ActiveWorkSpan
end

function ResourceControllerHelper.ApplyScorePreset(SingletonState: any, TargetScore: number)
	SingletonState.Scores.Renderer = TargetScore
	SingletonState.Scores.Atmosphere = TargetScore
	SingletonState.RawScores.Renderer = TargetScore
	SingletonState.RawScores.Atmosphere = TargetScore
	SingletonState.CeilingScores.Renderer = TargetScore
	SingletonState.CeilingScores.Atmosphere = TargetScore
	SingletonState.Feedback.RendererFrameTime = 0
	SingletonState.Feedback.AtmosphereFrameTime = 0
	SingletonState.PreviousErrors.Renderer = 0
	SingletonState.PreviousErrors.Atmosphere = 0
	resetChannelState(SingletonState.RendererChannel, TargetScore)
	resetChannelState(SingletonState.AtmosphereChannel, TargetScore)
end

function ResourceControllerHelper.SyncServerHeartbeat(
	IsClient: boolean,
	CurrentConnection: RBXScriptConnection?,
	SingletonState: any,
	StepControllerFn: (number) -> ()
): RBXScriptConnection?
	if IsClient then
		return CurrentConnection
	end
	if SingletonState.Enabled and SingletonState.Initialized then
		if CurrentConnection then
			return CurrentConnection
		end
		return RunService.Heartbeat:Connect(function(DeltaTime: number)
			if not SingletonState.Enabled then
				return
			end
			const Work = math.max(SingletonState.Feedback.AtmosphereFrameTime, 0.0005) :: number
			const EffectiveDt = ResourceControllerHelper.ResolveEffectiveFrameTime(
				DeltaTime,
				Work,
				SingletonState.TargetFrameTime
			)
			SingletonState.WhereInFrame = EffectiveDt
			StepControllerFn(EffectiveDt)
			SingletonState.FrameStartClock = os.clock()
			SingletonState.WhereInFrame = 0
		end)
	end
	if CurrentConnection then
		CurrentConnection:Disconnect()
	end
	return nil
end

return ResourceControllerHelper
