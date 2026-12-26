local LrView = import 'LrView'
local WindowSizeControl = {}

-- The Viewer also uses the slider as its dialog-specific refresh handle.
function WindowSizeControl.create(props, key, options)
  local f = LrView.osFactory()
  local function step(title, delta)
    return f:push_button {
      title = title, width = 26, place_vertical = 0.5, font = "<system/small>",
      enabled = options.buttonsEnabled,
      action = function()
        if options.onStep then return options.onStep(delta) end
        props[key] = math.max(options.min, math.min(options.max, props[key] + delta))
      end,
    }
  end
  local slider = f:slider {
    bind_to_object = props, value = LrView.bind { key = key, object = props },
    min = options.min, max = options.max, integral = true, width = 176, place_vertical = 0.5,
    enabled = options.sliderEnabled,
    tooltip = options.tooltip or "Drag to select a window size.",
  }
  local row = f:row {
    margin = 0, spacing = 4, place_vertical = 0.5,
    f:static_text { title = "Window Size:", font = "<system/small>", place_vertical = 0.5 },
    step("-", -1), slider, step("+", 1),
    f:static_text {
      title = options.label, width = 36, place_vertical = 0.5, font = "<system/small>",
    },
  }
  return row, slider
end

return WindowSizeControl
