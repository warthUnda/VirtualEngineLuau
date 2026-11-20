local RendererConfigs = {}

RendererConfigs.Width = 35
RendererConfigs.Height = 35

-- shadows
RendererConfigs.ShadowsEnabled = true
RendererConfigs.ShadowBrightness = 0.45 -- 1 = no darkening, 0 = pitch black
RendererConfigs.ShadowBias = 0.02 -- studs, pushes the shadow ray off the surface
RendererConfigs.MinLightHeight = 0.15 -- if the sun's Y is below this, use the feedback direction
RendererConfigs.FallbackLightDirection = Vector3.new(0.4, 1, 0.3) -- points towards the light

return RendererConfigs