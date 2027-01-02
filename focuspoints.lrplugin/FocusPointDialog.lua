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
  FocusPointDialog.lua

  Purpose of this module:
  Entry point for 'Show Focus Point' menu command.
  Main control of data processing and user dialog.
------------------------------------------------------------------------------]]
local FocusPointDialog = {}

-- Imported LR namespaces
local LrPrefs          = import  'LrPrefs'
local LrView           = import  'LrView'

-- Required Lua definitions
local FocusPointPrefs  = require 'FocusPointPrefs'
local GlobalDefs       = require 'GlobalDefs'
local Log              = require 'Log'
local Utils            = require 'Utils'

GlobalDefs.currentPhoto = nil

local previewWidth, previewHeight

--[[----------------------------------------------------------------------------
  public int width, int height
  calculatePhotoViewDimens(table photo)

  Calculates the dimensions of the view element for the current photo. This involves:
  - Cropped dimensions of the image
  - LR application window size (the plugin window cannot go bigger)
  - Scaling factor corresponding to user-defined plugin windows size XS..4XL
  - On Windows: Display scaling factor (Auto or user-defined)
------------------------------------------------------------------------------]]
function FocusPointDialog.calculatePhotoViewDimens(photo)
  local prefs = LrPrefs.prefsForPlugin( nil )

  -- Retrieve photo dimensions
  local dimens = photo:getFormattedMetadata("croppedDimensions")
  local w, h = Utils.parseDimens(dimens)
  Log.logInfo("FocusPointDialog", string.format(
    "Image: %s (%s x %s)", photo:getFormattedMetadata('fileName'), w, h))
  Log.logDebug("FocusPointDialog", string.format(
    "Image path: %s ", photo:getRawMetadata("path")))

  -- Take user-defined plugin window size into account
  local windowScale   = FocusPointPrefs.getPluginWindowScale()
  local display       = FocusPointPrefs.getPluginWindowDisplay(prefs.pluginWindowDisplay)
  local aspect = prefs.secondScreenMode and prefs.photoViewAspectRatio or 0
  local scale = WIN_ENV and FocusPointPrefs.getDisplayScaleFactor() or 1
  local width, height
  width, height, previewWidth, previewHeight = FocusPointDialog.fitPhoto(
    w, h, display.width, display.height, windowScale, scale, aspect)
  return width, height
end

-- Pure sizing calculation. Focus Mask must never change the Viewer's preview panel.
function FocusPointDialog.fitPhoto(w, h, screenW, screenH, fraction, scale, aspect)
  local contentWidth  = screenW * fraction * scale
  local contentHeight = screenH * fraction * scale
  local panelWidth, panelHeight

  -- Now do the math how the photo fits into the width/height limits
  local photoWidth = 0
  local photoHeight = 0
  if (w > h) then
    photoWidth = math.min(  (w), contentWidth)
    photoHeight = h/w * photoWidth
    if photoHeight > contentHeight then
        photoHeight = math.min(h, contentHeight)
        photoWidth = w/h * photoHeight
    end
  else
    photoHeight = math.min(h, contentHeight)
    photoWidth = w/h * photoHeight
    if photoWidth > contentWidth then
        photoWidth = math.min(w, contentWidth)
        photoHeight = h/w * photoWidth
    end
  end

  if aspect ~= 0 then
    -- Store preview panel dimensions for later view creation
    panelHeight = contentHeight
    panelWidth  = contentHeight * aspect
    -- Adjust dimensions of previewPanel if it doesn't fit display dimensions
    if panelWidth > contentWidth then
      panelWidth  = contentWidth
      panelHeight = contentWidth / aspect
    end

    -- Adjust dimensions of photo if it does not fit preview panel
    if photoWidth > panelWidth then
      photoHeight = photoHeight * panelWidth/photoWidth
      photoWidth  = panelWidth
    elseif photoHeight > panelHeight then
      photoWidth  = photoWidth * panelHeight/photoHeight
      photoHeight = panelHeight
    end
  end

  return math.floor(photoWidth), math.floor(photoHeight), panelWidth, panelHeight
end

--[[----------------------------------------------------------------------------
  public table
  createDialog(_photo, photoView, infoView, kbdShortcutInput, controlPanel)

  Builds the content of the Focus Points dialog from two side-by-side columns:

    +----------------------------------------------+---------------------------+
    | [kbd input]                   [window size]  |          [display mode]   |  header
    |                                              |                           |
    |                  [ photo ]                   |  info panels              |  body
    |                                              |                           |
    +----------------------------------------------+---------------------------+

  The two header rows are independent of each other: they sit in different
  columns, so LrView does not give them a common height or a common centre line.
  ----------------------------------------------------------------------------]]
function FocusPointDialog.createDialog(photoView, infoView, kbdShortcutInput, windowSizeControl, displayModeSelector, photoWidth)
  local prefs = LrPrefs.prefsForPlugin( nil )
  local f = LrView.osFactory()
  local uiFactor = FocusPointPrefs.uiScaleFactor

  -- Height of the explicit gap between each column's header row and its body.
  -- The column's default spacing is added above and below this spacer as well,
  -- so the visible gap is larger than 'dist'.
  local headerHeight = 24   -- at least as tall as the tallest header control
  local leftGap      = 8    -- gap below the left header
  local rightGap     = 8    -- gap below the right header, tune by eye

  return f:view {
    -- Main split: photo area on the left, information sidebar on the right
    f:row {

      -- Left column: header controls and photo
      f:column {
        -- Stretch to the full height of the main row, even if the sidebar is
        -- taller than the photo (small window sizes). This gives the flexible
        -- spacers below some room to distribute.
        fill_vertical = 1,

        -- Left header: shortcut input at the left, window size at the right
        f:row {
          height = headerHeight,
          f:spacer {},
          f:column { place_vertical = 0.5, kbdShortcutInput },
          f:spacer { fill_horizontal = 1 },
          f:column { place_vertical = 0.5, windowSizeControl },
        },

        -- Fixed gap below the header
        f:spacer { height = leftGap / FocusPointPrefs.uiScaleFactor },

        -- Flexible space above the photo row. Together with its counterpart
        -- below, it centres the photo vertically in the space under the header.
        f:spacer { fill_vertical = 1 },

        -- Photo row
        f:row {
          -- Reserves the preview area width, so that the column does not shrink
          -- to the width of a narrow (portrait) photo
          -- respect LR UI scaling
          width = previewWidth and previewWidth / uiFactor,
          -- Equal flexible spacers left and right centre the photo horizontally
          f:spacer { fill_horizontal = 1 },
          f:column {
            -- Reserves the preview area height, so that wide (landscape) photos
            -- do not make the dialog lower
            -- respect LR UI scaling
            height = previewHeight and previewHeight / uiFactor,
            -- Equal flexible spacers above and below centre the photo
            -- vertically within the preview area
            f:spacer { fill_vertical = 1 },
            photoView,
            f:spacer { fill_vertical = 1 },
          },
          f:spacer { fill_horizontal = 1 },
        },

        -- Flexible space below the photo row (counterpart of the one above)
        f:spacer { fill_vertical = 1 },
      },

      -- Right column: display mode selector and information panels
      f:column {
        -- Right header
        f:row {
          height = headerHeight,
          f:spacer { fill_horizontal = 1 },
          f:column { place_vertical = 0.5, displayModeSelector },
        },

        -- Stretch to the full height of the main row. There is no flexible spacer
        -- in this column, so its content stays at the top.
        fill_vertical = 1,

        -- Same fixed gap as on the left, so the info panels start close to the
        -- top edge of a photo that fills the preview height
        f:spacer { height = rightGap },
        infoView
      },
    },
  }
end

return FocusPointDialog
