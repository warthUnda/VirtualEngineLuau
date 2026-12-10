--!strict
--!optimize 2

--[=[
	@class ClientGameplaySpec
	TestEZ specification for client gameplay orchestration: spawning 5 OOP
	`EnemyGameObject` instances with `rbxassetid://110227447457956`,
	updating line-of-sight combat with the `Player` OOP object, and
	raycast-damaging enemies from player aim.
]=]

return function()
	const SpecEnv = getfenv() :: {
		describe: (string, () -> ()) -> (),
		it: (string, () -> ()) -> (),
		expect: (any) -> any,
	}
	const describe = SpecEnv.describe
	const it = SpecEnv.it
	const expect = SpecEnv.expect

	-- Services --
	const Players = game:GetService("Players") :: Players
	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
	const PlayerScripts = (Players.LocalPlayer :: Player):WaitForChild("PlayerScripts")
	const ClientGameplayFolder = PlayerScripts:WaitForChild("ClientGameplay")

	-- Libraries --
	const PlayerModule = require(SubSystemsFolder:WaitForChild("Player"))
	const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
	const EnemyGameplay = require(ClientGameplayFolder:WaitForChild("Enemies"))

	describe("Client EnemyGameplay Orchestrator", function()
		it("spawns 5 OOP EnemyGameObject instances using rbxassetid://110227447457956", function()
			const Linker = OopLinker.new(nil, true)
			const Controller = EnemyGameplay.New()
			const Enemies = Controller:SpawnEnemies(Linker, Vector3.new(0, 5, 0), nil)

			expect(#Enemies).to.equal(5)
			for _, Enemy in ipairs(Enemies) do
				expect(Enemy:IsA("EnemyGameObject")).to.equal(true)
				expect(Enemy:IsA("GameObject")).to.equal(true)
				expect(Enemy:GetTextureUrl()).to.equal("rbxassetid://110227447457956")
				expect(Enemy.OopId).to.be.ok()
			end

			Controller:ClearEnemies()
			Linker:Destroy()
		end)

		it("raycast-damages targeted EnemyGameObject using the Player OOP object", function()
			const Linker = OopLinker.new(nil, true)
			const Controller = EnemyGameplay.New()
			const PlayerObj = PlayerModule.new(true)
			PlayerObj:Initialize(Vector3.new(0, 5, 0))

			const Enemies = Controller:SpawnEnemies(Linker, Vector3.new(0, 5, 0), nil)
			const TargetEnemy = Enemies[1]
			const AimDir = (TargetEnemy:GetPosition() - PlayerObj:GetEyePosition()).Unit
			const InitialHealth = TargetEnemy.Health

			const HitEnemy = Controller:HandlePlayerAttack(PlayerObj, AimDir, nil)
			expect(HitEnemy).to.equal(TargetEnemy)
			expect(TargetEnemy.Health < InitialHealth).to.equal(true)

			Controller:ClearEnemies()
			PlayerObj:Shutdown()
			Linker:Destroy()
		end)
	end)
end
