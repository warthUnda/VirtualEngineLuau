--!strict
--!native
--!optimize 2

-- Services --
const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage
const RunService = game:GetService("RunService") :: RunService
const ServerScriptService = game:GetService("ServerScriptService") :: ServerScriptService

if not RunService:IsStudio() then
	return
end

-- Static References --
const ConfigsFolder = ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configs")
const EcsConfigs = require(ConfigsFolder:WaitForChild("EcsConfigs"))
if (EcsConfigs :: any).RunAutomatedTests == false then
	return
end

const TestsFolder = ServerScriptService:WaitForChild("Server"):WaitForChild("Tests")
const SpecsFolder = TestsFolder:WaitForChild("Specs")

-- Libraries --
const TestHarness = require(TestsFolder:WaitForChild("TestHarness"))

-- Functions --
task.spawn(function()
	task.wait(1)

	print("\n========================================================")
	print("        VIRTUALENGINE SERVER TEST SUITE RUNNER          ")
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
	print(string.format(" [Server] TOTAL SUITES RUN: %d", #SpecInstances))
	print(string.format(" [Server] PASSED TESTS:    %d", TotalPassed))
	print(string.format(" [Server] FAILED TESTS:    %d", TotalFailed))
	print(string.format(" [Server] TIME ELAPSED:    %.2f ms", TotalDurationMs))
	print("========================================================\n")

	if TotalFailed > 0 then
		warn(string.format("[TestRunner] %d test(s) failed in the server test suite!", TotalFailed))
	else
		print("[TestRunner] All server test suites completed successfully!")
	end
end)
