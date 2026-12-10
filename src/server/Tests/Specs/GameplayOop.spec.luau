--!strict
--!native
--!optimize 2

--[=[
	@class GameplayOopSpec
	TestEZ specification for shared `Player` OOP simulation/health/damage, `EnemyGameObject`
	inheritance, texture URL binding (`rbxassetid://110227447457956`), BVH
	line-of-sight rotation, and bidirectional raycast damage.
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
	const ReplicatedStorage = game:GetService("ReplicatedStorage") :: ReplicatedStorage

	-- Static References --
	const SharedFolder = ReplicatedStorage:WaitForChild("Shared")
	const SubSystemsFolder = SharedFolder:WaitForChild("SubSystems")
	const SystemsFolder = SharedFolder:WaitForChild("Systems")
	const SharedGameplayFolder = ReplicatedStorage:WaitForChild("SharedGameplay")

	-- Libraries --
	const PlayerModule = require(SubSystemsFolder:WaitForChild("Player"))
	const EnemyGameObject = require(SubSystemsFolder:WaitForChild("GameObject"):WaitForChild("EnemyGameObject"))
	const OopLinker = require(SubSystemsFolder:WaitForChild("OopLinker"))
	const BVH = require(SystemsFolder:WaitForChild("Bvh"))
	const EnemyConfigs = require(SharedGameplayFolder:WaitForChild("Configs"):WaitForChild("EnemyConfigs"))
	const TextureTable =
		require(SystemsFolder:WaitForChild("Render"):WaitForChild("Texture"):WaitForChild("TextureTable"))

	-- Functions --
	describe("Player OOP Simulation, Health & Damage", function()
		it("initializes health, steps physics headlessly on server, takes clamped damage, and respawns", function()
			const PlayerObj = PlayerModule.new(true)
			PlayerObj:Initialize(Vector3.new(0, 4, 0))

			expect(PlayerObj:GetMaxHealth() > 0).to.equal(true)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth())
			expect(PlayerObj:IsAlive()).to.equal(true)
			expect((PlayerObj:GetPosition() - Vector3.new(0, 4, 0)).Magnitude).to.be.near(0, 1e-4)

			const FloorA = BVH.NewTriangle(Vector3.new(-20, 0, -20), Vector3.new(20, 0, -20), Vector3.new(20, 0, 20))
			const FloorB = BVH.NewTriangle(Vector3.new(-20, 0, -20), Vector3.new(20, 0, 20), Vector3.new(-20, 0, 20))
			const FloorBvh = BVH.Build({ FloorA, FloorB })
			PlayerObj:Step(0.05, FloorBvh, nil, Vector3.new(0, 0, -1), false)
			expect(PlayerObj:GetPosition().Z < 0).to.equal(true)

			local ObservedHealth = -1 :: number
			const Conn = PlayerObj.HealthChanged:Connect(function(NewHealth: number)
				ObservedHealth = NewHealth
			end)

			const Dealt = PlayerObj:TakeDamage(25)
			expect(Dealt).to.equal(25)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth() - 25)
			expect(ObservedHealth).to.equal(PlayerObj:GetHealth())

			expect(PlayerObj:TakeDamage(-10)).to.equal(0)
			expect(PlayerObj:TakeDamage(0 / 0)).to.equal(0)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth() - 25)

			PlayerObj:TakeDamage(9999)
			expect(PlayerObj:GetHealth()).to.equal(0)
			expect(PlayerObj:IsAlive()).to.equal(false)

			PlayerObj:Respawn(Vector3.new(5, 12, -3))
			expect(PlayerObj:IsAlive()).to.equal(true)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth())
			expect((PlayerObj:GetPosition() - Vector3.new(5, 12, -3)).Magnitude).to.be.near(0, 1e-4)

			Conn:Disconnect()
			PlayerObj:Shutdown()
		end)
	end)

	describe("EnemyGameObject Inheritance, Texture & Line-of-Sight Combat", function()
		it("inherits from SpriteGameObject and GameObject and binds texture rbxassetid://110227447457956", function()
			const Linker = OopLinker.new(nil, true)
			const Enemy = EnemyGameObject.new({
				Position = Vector3.new(0, 5, -15),
				TextureUrl = EnemyConfigs.EnemyTextureUrl,
			})
			const OopId = Linker:AddStandaloneOopObject(Enemy)

			expect(OopId).to.be.ok()
			expect(Enemy:IsA("EnemyGameObject")).to.equal(true)
			expect(Enemy:IsA("SpriteGameObject")).to.equal(true)
			expect(Enemy:IsA("GameObject")).to.equal(true)
			expect(Enemy:GetTextureUrl()).to.equal("rbxassetid://110227447457956")
			expect(Enemy:GetTextureId() > 0).to.equal(true)

			const FakeBuffer = buffer.create(64 * 64 * 4)
			TextureTable.CachedBuffers[Enemy:GetTextureId()] = FakeBuffer
			expect(Enemy:GetTextureBuffer()).to.equal(FakeBuffer)
			expect(Enemy:IsRenderable()).to.equal(true)

			TextureTable.CachedBuffers[Enemy:GetTextureId()] = nil
			Enemy:Destroy()
			Linker:Destroy()
		end)

		it("rotates toward player and damages Player OOP object only when line of sight is unobstructed", function()
			const PlayerObj = PlayerModule.new(true)
			PlayerObj:Initialize(Vector3.new(0, 5, 0))

			const WallA = BVH.NewTriangle(Vector3.new(-10, 0, -10), Vector3.new(10, 0, -10), Vector3.new(10, 15, -10))
			const WallB = BVH.NewTriangle(Vector3.new(-10, 0, -10), Vector3.new(10, 15, -10), Vector3.new(-10, 15, -10))
			const WallBvh = BVH.Build({ WallA, WallB })

			const BlockedEnemy = EnemyGameObject.new({
				Position = Vector3.new(0, 5, -20),
				Direction = Vector3.new(1, 0, 0),
				AttackCooldown = 0.5,
			})
			BlockedEnemy.AttackCooldownTimer = 0
			BlockedEnemy:UpdateWithPlayer(0.016, PlayerObj, WallBvh)

			expect(BlockedEnemy.CanSeePlayer).to.equal(false)
			expect(BlockedEnemy:GetDirection():Dot(Vector3.new(1, 0, 0))).to.be.near(1, 1e-3)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth())

			const OpenEnemy = EnemyGameObject.new({
				Position = Vector3.new(20, 5, 0),
				Direction = Vector3.new(0, 0, -1),
				AttackCooldown = 0.5,
			})
			expect(OpenEnemy.Damage).to.equal(5)
			OpenEnemy.AttackCooldownTimer = 0
			OpenEnemy:UpdateWithPlayer(0.016, PlayerObj, WallBvh)

			expect(OpenEnemy.CanSeePlayer).to.equal(true)
			expect(OpenEnemy:GetDirection():Dot(Vector3.new(-1, 0, 0))).to.be.near(1, 1e-3)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth() - 5)

			OpenEnemy:UpdateWithPlayer(0.016, PlayerObj, WallBvh)
			expect(PlayerObj:GetHealth()).to.equal(PlayerObj:GetMaxHealth() - 5)

			BlockedEnemy:Destroy()
			OpenEnemy:Destroy()
			PlayerObj:Shutdown()
		end)

		it("supports raycast hits into EnemyGameObject and hides on death", function()
			const Enemy = EnemyGameObject.new({
				Position = Vector3.new(0, 5, -15),
				Size = Vector3.new(5, 5, 1),
				MaxHealth = 40,
			})

			const HitDist = Enemy:IntersectRay(Vector3.new(0, 5, 0), Vector3.new(0, 0, -1), 100)
			expect(HitDist).to.be.ok()
			expect(HitDist).to.be.near(12.5, 1.6)

			const MissDist = Enemy:IntersectRay(Vector3.new(0, 5, 0), Vector3.new(1, 0, 0), 100)
			expect(MissDist).to.equal(nil)

			Enemy:TakeDamage(20)
			expect(Enemy.Health).to.equal(20)
			expect(Enemy.Alive).to.equal(true)
			expect(Enemy.Visible).to.equal(true)

			Enemy:TakeDamage(25)
			expect(Enemy.Health).to.equal(0)
			expect(Enemy.Alive).to.equal(false)
			expect(Enemy.Visible).to.equal(false)
			expect(Enemy:IntersectRay(Vector3.new(0, 5, 0), Vector3.new(0, 0, -1), 100)).to.equal(nil)
		end)
	end)
end
