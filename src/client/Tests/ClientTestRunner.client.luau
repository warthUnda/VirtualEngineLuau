--!strict
--!native
--!optimize 2

-- Services --
const Players = game:GetService("Players") :: Players
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService

if not RunService:IsStudio() then
	return
end

-- Static References --
const ConfigsFolder = ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs")
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
if (EcsConfigs :: any).RunAutomatedTests == false then
	return
end

const LocalPlayer = Players.LocalPlayer :: Player
const PlayerScripts = LocalPlayer:WaitForChild("PlayerScripts")
const TestsFolder = PlayerScripts:WaitForChild("Client"):WaitForChild("Tests")
const SpecsFolder = TestsFolder:FindFirstChild("Specs") or TestsFolder:WaitForChild("Specs", 3)
if not SpecsFolder then
	return
end

-- Libraries --
const TestHarness = require(script.Parent:WaitForChild("TestHarness"))

-- Functions --
task.spawn(function()
	task.wait(1.5)

	print("\n========================================================")
	print("        VIRTUALENGINE CLIENT TEST SUITE RUNNER          ")
	print("========================================================\n")

	local TotalPassed = 0 :: number
	local TotalFailed = 0 :: number
	const OverallStartTime = os.clock() :: number

	const SpecInstances = SpecsFolder:GetChildren() :: { Instance }
	table.sort(SpecInstances, function(A: Instance, B: Instance): boolean
		return A.Name < B.Name
	end)

	for _, ChildInstance: Instance in ipairs(SpecInstances) do
		if ChildInstance:IsA("ModuleScript") and ChildInstance.Name:match("%.spec$") then
			const SuiteName = ChildInstance.Name:gsub("%.spec$", "")
			const Passed: number, Failed: number = TestHarness.RunSpec(SuiteName, ChildInstance)
			TotalPassed += Passed
			TotalFailed += Failed
		end
	end

	const TotalDurationMs = (os.clock() - OverallStartTime) * 1000 :: number

	print("\n========================================================")
	print(string.format(" [Client] TOTAL SUITES RUN: %d", #SpecInstances))
	print(string.format(" [Client] PASSED TESTS:    %d", TotalPassed))
	print(string.format(" [Client] FAILED TESTS:    %d", TotalFailed))
	print(string.format(" [Client] TIME ELAPSED:    %.2f ms", TotalDurationMs))
	print("========================================================\n")

	if TotalFailed > 0 then
		warn(string.format("[ClientTestRunner] %d test(s) failed in client suite!", TotalFailed))
	else
		print("[ClientTestRunner] All client test suites completed successfully!")
	end
end)
