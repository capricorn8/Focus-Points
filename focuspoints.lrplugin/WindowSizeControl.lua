--[[
  Original work © Whizzbang Inc
  Ongoing maintenance and modifications © 2026 Karsten Gieselmann

  Licensed under the Apache License, Version 2.0 (the "License");
  you may not use this file except in compliance with the License.
  You may obtain a copy of the License at

     http://www.apache.org/licenses/LICENSE-2.0

  Unless required by applicable law or agreed to in writing, software
  distributed under the License is distributed on an "AS IS" BASIS,
  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
  See the License for the specific language governing permissions and
  limitations under the License.
--]]

--[[----------------------------------------------------------------------------
  WindowSizeControl.lua

  Purpose of this module:
  Provide a control to customize the size of a dialog window.
  Shared by Focus Points main dialog and Focus Mask dialog
------------------------------------------------------------------------------]]

local WindowSizeControl = {}

local LrView = import 'LrView'

local FocusPointPrefs = require 'FocusPointPrefs'

local SLIDER_WIDTH = 150

-- The Viewer also uses the slider as its dialog-specific refresh handle.
function WindowSizeControl.create(props, key, options)
  local f = LrView.osFactory()

  local function step(title, delta, tooltip)
    return f:push_button {
      title = title, width = 26, place_vertical = 0.5, font = "<system/small>",
      enabled = options.buttonsEnabled,
      tooltip = tooltip,
      action = function()
        if options.onStep then return options.onStep(delta) end
        props[key] = math.max(options.min, math.min(options.max, props[key] + delta))
      end,
    }
  end

  local slider = f:slider {
    bind_to_object = props, value = LrView.bind { key = key, object = props },
    min = options.min, max = options.max, integral = true, width = SLIDER_WIDTH, place_vertical = 0.5,
    enabled = options.sliderEnabled,
    tooltip = options.sliderTooltip,
  }

  local row = f:row {
    margin = 0, spacing = 4, place_vertical = 0.5,
    f:static_text {
      title = "Window Size:",
      tooltip = "Customize the size of this window",
      font = options.font,
      place_vertical = 0.5
    },

    step("-", -1, options.minusButtonTooltip),
    f:column {
        place_vertical = 0.5,
        margin_top = WIN_ENV and 5 * FocusPointPrefs.uiScaleFactor or 0,
        slider,
    },
    step("+", 1, options.plusButtonTooltip),

    f:static_text {
      title = options.label, width = 36, place_vertical = 0.5, font = "<system/small>",
    },
  }

  return row, slider
end

return WindowSizeControl
