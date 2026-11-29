--!strict

-- shares the PlayerConfig singleton so the Player gateway exposes every player variable on one table
local PlayerPhysicsConfigs = require(script.Parent:WaitForChild("PlayerConfig"))

-- Horizontal movement speed in studs per second.
PlayerPhysicsConfigs.MoveSpeed = 16

-- Horizontal collision radius (length of each horizontal raycast).
PlayerPhysicsConfigs.PlayerCollisionRadius = 1.5

-- Number of horizontal rays fired evenly in all directions (360 degrees) around the player.
PlayerPhysicsConfigs.HorizontalRayCount = 20

-- Vertical offset from the player's position where horizontal rays originate.
PlayerPhysicsConfigs.HorizontalRayHeightOffset = 0

-- Nominal downward raycast distance from player position to the ground.
PlayerPhysicsConfigs.BottomRayDistance = 3

-- Nominal upward raycast distance from player position to the ceiling.
PlayerPhysicsConfigs.TopRayDistance = 2

-- Spring-like open range on the bottom raycast: obstacles or floor height increases
-- within this range are acceptable to step over smoothly instead of stopping the player.
PlayerPhysicsConfigs.BottomStepOpenRange = 1.25

-- Spring-like open range downward on the bottom raycast for smoothly settling onto slight dips.
PlayerPhysicsConfigs.BottomDropOpenRange = 1.0

-- Spring-like open range on the upper raycast: minor ceiling intrusions within this range
-- gently yield downward instead of hard-stopping the player when headroom allows.
PlayerPhysicsConfigs.TopStepOpenRange = 0.5

-- Spring stiffness controlling how quickly the player smoothly rises or settles within the open range.
PlayerPhysicsConfigs.StepSpringStiffness = 18

-- Small separation buffer kept between the player radius and hit walls when sliding.
PlayerPhysicsConfigs.SlideSkinWidth = 0.05

-- Maximum number of slide resolution passes per movement step (handles walls and corners).
PlayerPhysicsConfigs.MaxSlideIterations = 2

return PlayerPhysicsConfigs
