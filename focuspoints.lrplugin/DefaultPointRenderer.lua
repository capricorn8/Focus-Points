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
  DefaultPointRenderer.lua

  Purpose of this module:
  The DefaultPointRenderer is responsible for creating the focus point icon and
  figuring out where to place it. This logic should be universally reuseable,
  but if it's not, this object can be replaced in the PointsRendererFactory.
------------------------------------------------------------------------------]]
local DefaultPointRenderer = {}

-- Imported LR SDK namespaces
local LrApplication    = import  'LrApplication'
local LrPrefs          = import  'LrPrefs'
local LrPathUtils      = import  'LrPathUtils'
local LrTasks          = import  'LrTasks'
local LrView           = import  'LrView'

-- Required Lua definitions
local a                = require 'affine'
local DefaultDelegates = require 'DefaultDelegates'
local ExifUtils        = require 'ExifUtils'
local FocusInfo        = require 'FocusInfo'
local FocusPointPrefs  = require 'FocusPointPrefs'
local GlobalDefs       = require 'GlobalDefs'
local Log              = require 'Log'
local MogrifyUtils     = require 'MogrifyUtils'
local PlatformUtils    = require 'PlatformUtils'
local Straighten       = require 'Straighten'
local Utils            = require 'Utils'

DefaultPointRenderer.imageSource = nil

local prefs = LrPrefs.prefsForPlugin( nil )

-- Forward references to local functions
local getShotOrientation, getUserRotationAndMirroring, prepareRendering, createPointView, createOverlayViews

--[[----------------------------------------------------------------------------
  Returns the viewer, decoded source for Focus Mask and optional Direct View fallback details.
  createPhotoView(table photo, int photoDisplayWidth, int photoDisplayHeight, table metadata)

  1. Populate focus points table using prepareRendering().
  2. Overlay control of focus point information onto the image
     (use Lightroom overlapping views for Direct View, or a disk image and
     ImageMagick for Preview Image and Focus Mask on supported platforms).

  Returns container to be passed to the dialog as part of the view hierarchy.
------------------------------------------------------------------------------]]
function DefaultPointRenderer.createPhotoView(photo, photoDisplayWidth, photoDisplayHeight, metadata, maskColor, maskRequest)

  local f = LrView.osFactory()
  local photoView, overlayViews, failure

  -- Retrieve autofocus points and prepare data for rendering
  local fpTable, markerSource = prepareRendering(photo, photoDisplayWidth, photoDisplayHeight, metadata)

  Log.logDebug("DefaultPointRenderer", "Create photo view: " .. photoDisplayWidth .. " x " .. photoDisplayHeight)

  local requested = prefs.displayMode
  local imageMagickAvailable, unavailableReason = PlatformUtils.getImageMagickAvailability()
  local useDiskImage = requested ~= FocusPointPrefs.displayModeDirect
    and imageMagickAvailable == true
  if MAC_ENV then
    local names = FocusPointPrefs.displayModeName
    local fallback = not useDiskImage and requested ~= FocusPointPrefs.displayModeDirect
    Log.logDebug("DefaultPointRenderer", string.format("Requested=%s effective=%s fallback=%s",
      tostring(names[requested] or requested), useDiskImage and names[requested] or "Direct",
      fallback and (unavailableReason or "ImageMagick availability pending") or "none"))
  end

  -- Preview and Mask modes use Lightroom's disk-image acquisition followed
  -- by the bundled ImageMagick renderer on both Windows and supported macOS.
  if useDiskImage then

    -- Create a temporary image file. The image is obtained either from Lightroom's preview system or
    -- via JPEG export (Preview fallback or Mask processing), then ImageMagick draws the focus point overlays onto that file.
    local fileName
    for attempt = 1, 2 do
      local acquired, source, errorText
      acquired, fileName, source, errorText = LrTasks.pcall(
        MogrifyUtils.createDiskImage, photo, photoDisplayWidth, photoDisplayHeight, maskColor, maskRequest)
      if not acquired then errorText, fileName = tostring(fileName), nil end
      DefaultPointRenderer.imageSource = source
      if MAC_ENV then
        Log.logDebug("DefaultPointRenderer", "Image source=" ..
          tostring(FocusPointPrefs.displayModeName[DefaultPointRenderer.imageSource]) ..
          (fileName and "" or ("; acquisition failed: " .. tostring(errorText))))
      end

      if fileName then
        local called, rendered, result = LrTasks.pcall(MogrifyUtils.drawFocusPoints, photo, fpTable)
        if not called or not rendered then
          failure = called and result or { stage = "render", reason = tostring(rendered) }
        end
      else
        local available, reason = PlatformUtils.getImageMagickAvailability()
        failure = { stage = "acquire", component = available == false, reason = reason or errorText }
      end
      if not (failure and maskRequest and maskRequest.borrowed and not maskRequest.stale
          and attempt == 1 and maskRequest.current()) then break end
      -- A damaged cached input must not force Direct fallback.
      Log.logWarn("ImageCache", "Cached render failed, retrying uncached")
      LrTasks.pcall(MogrifyUtils.cleanup)
      maskRequest, failure = nil, nil
    end
    if failure then
      local cleaned, cleanupError = LrTasks.pcall(MogrifyUtils.cleanup)
      if not cleaned then Log.logWarn("Mogrify", tostring(cleanupError)) end
      if maskRequest and maskRequest.stale then return nil, markerSource end
    else
      if MAC_ENV then
        Log.logDebug("DefaultPointRenderer", string.format("SDK picture value=%s viewport=%sx%s",
          fileName, tostring(photoDisplayWidth), tostring(photoDisplayHeight)))
      end
      photoView = f:view {
        f:picture {
--        width = photoDisplayWidth,
--        height = photoDisplayHeight,
          value = fileName,
        },
      }
      if MAC_ENV then Log.logDebug("DefaultPointRenderer", "SDK picture view constructed") end
    end
  elseif requested ~= FocusPointPrefs.displayModeDirect then
    failure = { stage = "availability", component = imageMagickAvailable == false,
      reason = unavailableReason }
  end

  if not useDiskImage or failure then
    -- Projection is mode-independent. Reuse the same decoded points and viewport.
    local function directView()
      DefaultPointRenderer.imageSource = FocusPointPrefs.displayModeDirect
      -- create base view, i.e. only the image
      local imageView = f:catalog_photo {
        width  = photoDisplayWidth  / FocusPointPrefs.uiScaleFactor,
        height = photoDisplayHeight / FocusPointPrefs.uiScaleFactor,
        photo  = photo,
      }

      assert(imageView, "Lightroom could not construct the photo view")

      -- Create a view that combines all focus point etc. markings
      overlayViews = createOverlayViews(fpTable, photoDisplayWidth, photoDisplayHeight)

      -- Create a table of the child views that make up the photo view
      local children = { place = "overlapping" }

      -- In MAC, the photo must be the first item in the overlay view order to be used as a background image
      if MAC_ENV then table.insert(children, imageView) end

      -- Insert the focus point overlays
      for _, v in ipairs(overlayViews) do
        table.insert(children, v)
      end

      -- On Windows, the photo must be the last item in the overlay view order to be used as a background image
      if WIN_ENV then table.insert(children, imageView) end

      -- Create the parent view
      return f:view(children)
    end
    local ok, view = LrTasks.pcall(directView)
    if not ok or not view then
      Log.logError("Display", "Unable to construct Direct View: " .. tostring(view))
      return nil, markerSource
    end
    photoView = view
    if failure then
      local logDecision = failure.stage == "availability" and Log.logInfo or Log.logWarn
      logDecision("Display", string.format(
        "Configured=%s effective=Direct automatic Direct View fallback stage=%s scope=%s executable=%s reason=%s",
        tostring(FocusPointPrefs.displayModeName[requested]), failure.stage,
        failure.component and "session" or "photo", PlatformUtils.componentPath("imagemagick"),
        tostring(failure.reason)))
    elseif imageMagickAvailable == false then
      Log.logInfo("Display", "Configured=Direct effective=Direct scope=session ImageMagick unavailable: "
        .. tostring(unavailableReason))
    end
  end

  -- This prevents the keyboard focus from being moved by unintentionally clicking on the photo
  photoView.mouse_down = function() return true  end

  return photoView, markerSource, failure
end

--[[----------------------------------------------------------------------------
  public table
  createInfoView(table photo, table props, table metadata)

  Calls FocusInfo.createInfoView() to create the content of the information
  column view container. The purpose of having DefaultPointRenderer act as
  a gateway is to avoid cyclic dependencies between FocusInfo and
  DefaultPointRenderer.
------------------------------------------------------------------------------]]
function DefaultPointRenderer.createInfoView(photo, props, metadata)
  return FocusInfo.createInfoView(photo, props, metadata,
    DefaultPointRenderer.funcGetImageInfo,
    DefaultPointRenderer.funcGetShootingInfo,
    DefaultPointRenderer.funcGetFocusInfo)
end

--[[----------------------------------------------------------------------------
  public int originalWidth, int originalHeight, int cropWidth, int cropHeight
  getNormalizedDimensions(table photo)

  Retrieve the original, uninfluenced by any user rotation, and cropped dimensions
  of 'photo'.
  Returns:
  - originalWidth, originalHeight - original dimensions in unrotated position
  - cropWidth, cropHeight         -  cropped dimensions in unrotated position
------------------------------------------------------------------------------]]
function DefaultPointRenderer.getNormalizedDimensions(photo, metadata)
  local originalWidth, originalHeight = Utils.parseDimens(photo:getFormattedMetadata("dimensions"))
  local cropWidth, cropHeight = Utils.parseDimens(photo:getFormattedMetadata("croppedDimensions"))
  local userRotation = getUserRotationAndMirroring(photo, metadata)

  if userRotation == 90 or userRotation == -90 or originalWidth < originalHeight then
    -- When a photo is rotated in Lightroom, width and height are swapped, but crop coordinates remain
    -- in the original coordinate system. Normalize all dimensions so that subsequent calculations
    -- always use the unrotated image coordinate system.
    local tmp = originalHeight
    originalHeight = originalWidth
    originalWidth = tmp

    tmp = cropHeight
    cropHeight = cropWidth
    cropWidth = tmp
  end

  return originalWidth, originalHeight, cropWidth, cropHeight
end

-- The delegates that report only a pixel use this same rule at viewer
-- creation and at mask launch, even if the viewer preference just changed.
local function pixelFrame(cropWidth, cropHeight, size)
  local small = size == FocusPointPrefs.focusBoxSize[FocusPointPrefs.focusBoxSizeSmall]
  local kind = small and DefaultDelegates.POINTTYPE_AF_FOCUS_PIXEL
    or DefaultDelegates.POINTTYPE_AF_FOCUS_PIXEL_BOX
  local side = math.min(cropWidth, cropHeight) * size
  return kind, side, side
end

--[[----------------------------------------------------------------------------
  public table pointsTable
  createFocusFrame(int x, int y, int w, int h)

  x/y: center coordinates of the focus point
  w/h: dimensions of the frame centered on x/y

  Creates a visualization of a focus point at a given location (x, y).
  If width and height are specified, the focus point is created as a 'focus box'.
  Otherwise, it is created as a 'focus-pixel point'.
------------------------------------------------------------------------------]]
function DefaultPointRenderer.createFocusFrame(x, y, w, h)
  local pointType

  if not (w and h) then
    -- focus frame dimensions have not been given -> handle as focus-pixel point
    local cropWidth, cropHeight = Utils.parseDimens(GlobalDefs.currentPhoto:getFormattedMetadata("croppedDimensions"))
    pointType, w, h = pixelFrame(cropWidth, cropHeight, prefs.focusBoxSize)
  else
     pointType = DefaultDelegates.POINTTYPE_AF_FOCUS_BOX
  end

  return {
    pointTemplates = DefaultDelegates.pointTemplates,
    points = {
      {
        pointType = pointType,
        x = x,
        y = y,
        width  = w,
        height = h,
      }
    }
  }
end

--[[----------------------------------------------------------------------------
  public void
  cleanup()

  Remove any remnants left over from processing the current photo
------------------------------------------------------------------------------]]
function DefaultPointRenderer.cleanup()
  LrTasks.yield()
  -- Preview/Mask images are temporary on both platforms. Direct View leaves
  -- no Mogrify image behind, so the cleanup helper safely handles an empty path.
  MogrifyUtils.cleanup()
end

-- Only the viewer decodes camera metadata. Delegates can use the current
-- camera, FocusInfo, mapping files and (on Olympus) a binary ExifTool query.
local function decodePoints(photo, metadata)
  local status = FocusInfo
  status.missingMetadata = DefaultDelegates.cameraMake  == "unknown" and
                              DefaultDelegates.cameraModel == "unknown"

  if status.missingMetadata then
    -- the image file is probably an export w/o any metadata
    Log.logError("DefaultPointRenderer", "Image file does not contain camera specific metadata")
    return nil
  end

  status.cameraMakerSupported = DefaultPointRenderer.funcGetAfPoints ~= nil
  if not status.cameraMakerSupported then
    Log.logError("DefaultPointRenderer", "Camera maker is not supported")
    return nil
  end

  status.cameraModelSupported = DefaultPointRenderer.funcModelSupported(DefaultDelegates.cameraModel)
  if not status.cameraModelSupported then
    Log.logError("DefaultPointRenderer", "Camera model is not supported")
    return nil
  end

  status.makerNotesFound = DefaultPointRenderer.funcMakerNotesFound(photo, metadata)
  if not status.makerNotesFound then
    Log.logError("DefaultPointRenderer",
     "Makernotes section with AF information not found")
    Log.logWarn("DefaultPointRenderer", FocusInfo.msgImageFileNotOoc)
    return nil
  end

  status.manualFocusUsed = DefaultPointRenderer.funcManualFocusUsed(photo, metadata)

  local pointsTable = DefaultPointRenderer.funcGetAfPoints(photo, metadata)
  if not pointsTable then
    Log.logWarn("DefaultPointRenderer", "GetAfPoints: Nothing found to be visualized")
  end
  return pointsTable
end

-- Keep only the geometric Develop settings, never the full adjustment table.
local function geometrySettings(photo)
  local settings = photo:getDevelopSettings()
  local result = {}
  for _, key in ipairs({
    "CropLeft", "CropRight", "CropTop", "CropBottom", "CropAngle",
    "PerspectiveUpright", "PerspectiveVertical", "PerspectiveHorizontal",
    "PerspectiveRotate", "PerspectiveAspect", "PerspectiveScale",
    "PerspectiveX", "PerspectiveY", "CropConstrainToWarp",
    "LensProfileEnable", "LensProfileDistortionScale", "LensManualDistortionAmount",
  }) do result[key] = settings[key] end
  return result
end

local function sourceGeometry(photo, metadata)
  local w, h, cw, ch = DefaultPointRenderer.getNormalizedDimensions(photo, metadata)
  local rotation, mirror = getUserRotationAndMirroring(photo, metadata)
  return {
    originalWidth = w, originalHeight = h, cropWidth = cw, cropHeight = ch,
    rotation = rotation, mirror = mirror, apple = photo:getFormattedMetadata("cameraMake") == "Apple",
    exifRotation = getShotOrientation(photo, metadata), orientation = metadata.Orientation,
    develop = geometrySettings(photo),
  }
end

-- Projection may yield once per point. All camera decisions have already
-- been made, and the mask path uses only its own inputs and status.
local function projectPoints(source, photoDisplayWidth, photoDisplayHeight,
    status, appearance, includeExcludedMarkers)
  local pointsTable = source.decoded
  if not pointsTable then return nil end
  local originalWidth, originalHeight = source.originalWidth, source.originalHeight
  local cropWidth, cropHeight = source.cropWidth, source.cropHeight
  local userRotation, userMirroring = source.rotation, source.mirror
  local exifRotation = source.exifRotation
  -- Workaround for some out-of-camera iPhone JPEGs:
  -- Portrait images may not contain usable orientation information in either Lightroom metadata or EXIF,
  -- so infer the rotation from the displayed image dimensions.
  if source.apple then
    if photoDisplayWidth < photoDisplayHeight and userRotation == 0 then
      userRotation = -90
    end
  end

  local developSettings = source.develop
  local cropRotation = developSettings["CropAngle"]
  local cropLeft = developSettings["CropLeft"]
  local cropTop = developSettings["CropTop"]

  Log.logDebug("DefaultPointRenderer", "originalDimensions: " .. originalWidth .. " x " .. originalHeight .. ", cropDimensions: " .. cropWidth .. " x " .. cropHeight .. ", displayDimensions: " .. photoDisplayWidth .. " x " .. photoDisplayHeight)
  Log.logDebug("DefaultPointRenderer", "exifRotation: " .. exifRotation .. "°, userRotation: " .. userRotation .. "°, userMirroring: " .. userMirroring)
  Log.logDebug("DefaultPointRenderer", "cropRotation: " .. cropRotation .. "°, cropLeft: " .. cropLeft .. ", cropTop: " .. cropTop)

  -- Build the transformation chain that maps coordinates from the original image space into the displayed image space
  local cropTransformation = a.rotate(math.rad(-cropRotation)) * a.trans(-cropLeft * originalWidth, -cropTop * originalHeight)
  local userRotationTransformation
  local userMirroringTransformation
  local displayScalingTransformation
  if userRotation == 90 then
    userRotationTransformation = a.trans(0, photoDisplayHeight) * a.rotate(math.rad(-userRotation))
    displayScalingTransformation = a.scale(photoDisplayHeight / cropWidth, photoDisplayWidth / cropHeight)
  elseif userRotation == -90 then
    userRotationTransformation = a.trans(photoDisplayWidth, 0) * a.rotate(math.rad(-userRotation))
    displayScalingTransformation = a.scale(photoDisplayHeight / cropWidth, photoDisplayWidth / cropHeight)
  elseif userRotation == 180 then
    userRotationTransformation = a.trans(photoDisplayWidth, photoDisplayHeight) * a.rotate(math.rad(-userRotation))
    displayScalingTransformation = a.scale(photoDisplayWidth / cropWidth, photoDisplayHeight / cropHeight)
  else
    userRotationTransformation = a.trans(0, 0)
    displayScalingTransformation = a.scale(photoDisplayWidth / cropWidth, photoDisplayHeight / cropHeight)
  end

  if userMirroring == -1 then
    userMirroringTransformation = a.trans(photoDisplayWidth, 0) * a.scale(-1, 1)
  else
    userMirroringTransformation = a.scale(1, 1)
  end

  -- Order: crop -> scale -> rotate -> mirror
  local resultingTransformation =
    userMirroringTransformation *
    userRotationTransformation *
    displayScalingTransformation *
    cropTransformation

  local inverseResultingTransformation = a.inverse(resultingTransformation)

  local fpTable = {  }

  if pointsTable then
    local focused, selected, inactive = 0, 0, 0
    local pointsToRender = pointsTable.points
    if appearance.inactiveAfPointColor == "invisible" and not includeExcludedMarkers then
      pointsToRender = {}
      for _, point in pairs(pointsTable.points) do
        if point.pointType ~= DefaultDelegates.POINTTYPE_AF_INACTIVE then
          table.insert(pointsToRender, point)
        end
      end
    end

    for _, point in pairs(pointsToRender) do
      local template = pointsTable.pointTemplates[point.pointType]
      if not template then
        Log.logError(
          "DefaultPointRenderer", "Point template '" .. point.pointType .. "'' could not be found")
        Log.logError(
         "DefaultPointRenderer", "Internal error:\nUnexpected point type " .. point.pointType)
        status.severeErrorEncountered = true
        return nil
      end

      -- Transform the focus point center into display coordinates
      local x, y = resultingTransformation(point.x, point.y)
      Log.logInfo("DefaultPointRenderer",
        string.format("Placing point of type %s at position [%s,%s] -> ([%s,%s] on display)",
          point.pointType, math.floor(point.x), math.floor(point.y), math.floor(x), math.floor(y)))

      local useSmallIcons = false
      local pointWidth = point.width
      local pointHeight = point.height

      -- Switch to the compact icon set when the rendered focus frame becomes too small for the normal corner graphics
      local x0, y0 = resultingTransformation(0, 0)
      local xHorizontal, yHorizontal = resultingTransformation(pointWidth, 0)
      local distHorizontal = math.sqrt((xHorizontal - x0)^2 + (yHorizontal - y0)^2)
      local xVertical, yVertical = resultingTransformation(0, pointHeight)
      local distVertical = math.sqrt((xVertical - x0)^2 + (yVertical - y0)^2)

      if template.bigToSmallTriggerDist and (distHorizontal < template.bigToSmallTriggerDist or distVertical < template.bigToSmallTriggerDist) then
        useSmallIcons = true
        Log.logFull("DefaultPointRenderer", "distHorizontal: " .. distHorizontal .. ", distVertical: " .. distVertical .. ", bigToSmallTriggerDist: " .. template.bigToSmallTriggerDist .. " -> useSmallIcons: TRUE")
      else
        Log.logFull("DefaultPointRenderer", "distHorizontal: " .. distHorizontal .. ", distVertical: " .. distVertical .. ", bigToSmallTriggerDist: " .. template.bigToSmallTriggerDist .. " -> useSmallIcons: FALSE")
      end

      -- Enforce a minimum visible frame size so that corner markers do not collapse into each other at high zoom-out levels.
      local pixX0, pixY0 = inverseResultingTransformation(0, 0)
      local pixX1, pixY1 = inverseResultingTransformation(template.minCornerDist, 0)
      local minCornerPhotoDist = math.sqrt((pixX1 - pixX0)^2 + (pixY1 - pixY0)^2)

      if distHorizontal < template.minCornerDist then
        pointWidth = minCornerPhotoDist
      end
      if distVertical < template.minCornerDist then
        pointHeight = minCornerPhotoDist
      end
      Log.logFull("DefaultPointRenderer", "distHorizontal: " .. distHorizontal .. ", distVertical: " .. distVertical .. ", minCornerDist: " .. template.minCornerDist .. ", minCornerPhotoDist: " .. minCornerPhotoDist)

      -- Top Left, 0°
      local tlX, tlY = resultingTransformation(point.x - pointWidth/2, point.y - pointHeight/2)
      -- Top Right, -90°
      local trX, trY = resultingTransformation(point.x + pointWidth/2, point.y - pointHeight/2)
       -- Bottom Right, -180°
      local brX, brY = resultingTransformation(point.x + pointWidth/2, point.y + pointHeight/2)
       -- Bottom Left, -270°
      local blX, blY = resultingTransformation(point.x - pointWidth/2, point.y + pointHeight/2)

      local points = {
        center = { x = x, y = y},
        tl  = { x = tlX, y = tlY },
        tr  = { x = trX, y = trY },
        bl  = { x = blX, y = blY },
        br  = { x = brX, y = brY },
      }
      table.insert(fpTable, {
        pointType = point.pointType,
        includedByVisibility = not (includeExcludedMarkers
          and appearance.inactiveAfPointColor == "invisible"
          and point.pointType == DefaultDelegates.POINTTYPE_AF_INACTIVE),
        sourceWidth = point.width,
        sourceHeight = point.height,
        points = points,
        rotation = cropRotation + userRotation,
        userMirroring = userMirroring,
        template = template,
        useSmallIcons = useSmallIcons,
      })

      -- Detect focus frames that extend beyond the visible image area
      if point.pointType:find("^af_focus") then
        focused = focused + 1
        -- only perform this check for focus points
        status.focusPointsInvisible =
        status.focusPointsInvisible or
          tlX<0 or blX<0 or tlY<0 or trY<0 or
          trX>photoDisplayWidth or brX >photoDisplayWidth or
          blY>photoDisplayHeight or brY>photoDisplayHeight
      elseif point.pointType == DefaultDelegates.POINTTYPE_AF_SELECTED then
        selected = selected + 1
      elseif point.pointType == DefaultDelegates.POINTTYPE_AF_INACTIVE then
        inactive = inactive + 1
      end

      -- To prevent UI freeze and keep plugin responsive
      LrTasks.yield()
    end

    Log.logInfo("DefaultPointRenderer", string.format(
      "Placed %d markers (in focus=%d, selected only=%d, inactive=%d, other=%d)",
      #fpTable, focused, selected, inactive, #fpTable - focused - selected - inactive))

    -- If the photo been transformed this will trigger a warning that focus points may be misaligned
    status.focusPointsMisaligned = Straighten.hasTransformSettings(source.develop)

  end

  return fpTable
end

function prepareRendering(photo, photoDisplayWidth, photoDisplayHeight, metadata)
  FocusInfo.initialize()
  local source = sourceGeometry(photo, metadata)
  source.photo = photo
  source.decoded = decodePoints(photo, metadata)
  -- Capture before viewer clipping changes the viewport-dependent flags.
  -- Early exits in decodePoints leave some viewer fields from the last photo.
  source.status = {
    missingMetadata = FocusInfo.missingMetadata,
    cameraMakerSupported = false, cameraModelSupported = false,
    makerNotesFound = false, manualFocusUsed = false,
    focusPointsInFocus = FocusInfo.focusPointsInFocus,
    focusPointsSelected = FocusInfo.focusPointsSelected,
    subjectOrFaceDetected = FocusInfo.subjectOrFaceDetected,
    severeErrorEncountered = FocusInfo.severeErrorEncountered,
    cropMode = FocusInfo.cropMode,
    focusPointsInvisible = false, focusPointsMisaligned = false,
  }
  local status = source.status
  if not status.missingMetadata then status.cameraMakerSupported = FocusInfo.cameraMakerSupported end
  if status.cameraMakerSupported then status.cameraModelSupported = FocusInfo.cameraModelSupported end
  if status.cameraModelSupported then status.makerNotesFound = FocusInfo.makerNotesFound end
  if status.makerNotesFound then status.manualFocusUsed = FocusInfo.manualFocusUsed end
  return projectPoints(source, photoDisplayWidth, photoDisplayHeight,
    FocusInfo, prefs, false), source
end

--[[----------------------------------------------------------------------------
  private string fileName, number assetRotation
  resolvePointAsset(string template, number rotation, int mirroring,
      int angleStep, string colorPreference)

  Apply the exact color and rotation asset selection used by createPointView.
------------------------------------------------------------------------------]]
local function resolvePointAsset(iconFileTemplate, rotation,
    horizontalMirroring, angleStep, colorPreference, appearance)
  local fileRotationStr
  if angleStep and angleStep ~= 0 then
    local closestAngle = (angleStep * math.floor(0.5 + rotation / angleStep)) % 360
    if horizontalMirroring == -1 then
      fileRotationStr = (630 - closestAngle) % 360
    else
      fileRotationStr = closestAngle
    end
  end

  local _, placeholderCount = string.gsub(iconFileTemplate, "%%s", "")
  local iconColor = colorPreference and (appearance or prefs)[colorPreference]
  local fileName
  if placeholderCount == 2 then
    fileName = string.format(iconFileTemplate, iconColor, fileRotationStr)
  elseif string.find(iconFileTemplate, "center") then
    fileName = string.format(iconFileTemplate, iconColor)
  else
    fileName = string.format(iconFileTemplate, fileRotationStr)
  end

  -- Center assets are rotationally symmetric and have no rotation in their
  -- filename. Corner assets are pre-rotated to this selected angle.
  local assetRotation = fileRotationStr
  if string.find(iconFileTemplate, "center") then assetRotation = 0 end
  return fileName, tonumber(assetRotation) or 0
end

-- Snapshot the small decoded input at click time. No catalog object, EXIF
-- table, renderer functions or viewer property table enters the projection.
local function copyFields(t)
  local copy = {}
  for k, v in pairs(t) do copy[k] = type(v) == "table" and copyFields(v) or v end
  return copy
end

function DefaultPointRenderer.captureMarkerInputs(photo, source)
  if not source or source.photo ~= photo then return nil end
  local input = {}
  for key, value in pairs(source) do
    if key ~= "photo" and key ~= "decoded" then
      input[key] = type(value) == "table" and copyFields(value) or value
    end
  end
  local appearance = { displayMode = prefs.displayMode, inactiveAfPointColor = prefs.inactiveAfPointColor }
  input.appearance = appearance
  if source.decoded then
    local points, templates = {}, {}
    for _, point in pairs(source.decoded.points) do
      local kind, width, height = point.pointType, point.width, point.height
      if kind == DefaultDelegates.POINTTYPE_AF_FOCUS_PIXEL
          or kind == DefaultDelegates.POINTTYPE_AF_FOCUS_PIXEL_BOX then
        kind, width, height = pixelFrame(input.cropWidth, input.cropHeight, prefs.focusBoxSize)
      end
      points[#points + 1] = { pointType = kind, x = point.x, y = point.y,
        width = width, height = height }
      if not templates[kind] then
        local original = source.decoded.pointTemplates[kind]
        if not original then return nil end
        local template = copyFields(original)
        templates[kind] = template
        if template.colorPreference then
          appearance[template.colorPreference] = prefs[template.colorPreference]
        end
      end
    end
    input.decoded = { points = points, pointTemplates = templates }
  end
  return input
end

-- Compare the captured photo only, never the catalog selection.
function DefaultPointRenderer.markerSourceMatches(photo, input, width, height)
  if width and height then
    -- Use display-oriented dimensions here, not the normalized camera axes.
    -- Allow pixel rounding on either edge of a cropped export.
    local w, h = Utils.parseDimens(photo:getFormattedMetadata("croppedDimensions"))
    if math.abs(w * height - h * width) > w + h then return false end
  end
  local current = sourceGeometry(photo, { Orientation = input.orientation })
  for key, value in pairs(current) do
    if key ~= "develop" and input[key] ~= value then return false end
  end
  for key, value in pairs(current.develop) do
    if input.develop[key] ~= value then return false end
  end
  for key, value in pairs(input.develop) do
    if current.develop[key] ~= value then return false end
  end
  return true
end

function DefaultPointRenderer.getPreparedMarkerGeometry(input, displayWidth, displayHeight)
  if not input then return nil, "No captured focus point data" end
  if type(displayWidth) ~= "number" or displayWidth <= 0
      or type(displayHeight) ~= "number" or displayHeight <= 0 then
    return nil, "Positive display dimensions are required"
  end
  local status = copyFields(input.status)
  local appearance = input.appearance
  local prepared = projectPoints(input, displayWidth, displayHeight, status, appearance, true)
  local geometry = {
    coordinateSpace = "display-viewport",
    displayWidth = displayWidth,
    displayHeight = displayHeight,
    markerStyle = appearance.displayMode == FocusPointPrefs.displayModeDirect
      and "corner-icons" or "solid-rectangles",
    status = status,
    inactivePointsVisible = appearance.inactiveAfPointColor ~= "invisible",
    markers = {},
  }
  if not prepared then return geometry end

  local function normalizedPoint(point)
    return {
      x = point.x,
      y = point.y,
      u = point.x / displayWidth,
      v = point.y / displayHeight,
    }
  end

  local markerRgb = {
    red = { r = 255, g = 0, b = 0 },
    green = { r = 0, g = 255, b = 0 }, -- ImageMagick green1 used by MogrifyUtils
    blue = { r = 0, g = 0, b = 255 },
    yellow = { r = 255, g = 255, b = 0 },
    white = { r = 255, g = 255, b = 255 },
    grey = { r = 190, g = 190, b = 190 },
    black = { r = 0, g = 0, b = 0 },
    orange = { r = 255, g = 165, b = 0 },
  }

  local function markerColorName(colorPreference, centerTemplate, cornerTemplate)
    local name = colorPreference and appearance[colorPreference]
    if name and name ~= "invisible" then return name end
    local template = cornerTemplate or centerTemplate
    if not template then return nil end
    return string.match(template.fileTemplate, "corner/([%a]+)/")
      or string.match(template.fileTemplate, "center/([%a]+)/")
  end

  local function rectangleIntersectsViewport(points)
    local minX = math.min(points.tl.x, points.tr.x, points.br.x, points.bl.x)
    local maxX = math.max(points.tl.x, points.tr.x, points.br.x, points.bl.x)
    local minY = math.min(points.tl.y, points.tr.y, points.br.y, points.bl.y)
    local maxY = math.max(points.tl.y, points.tr.y, points.br.y, points.bl.y)
    return maxX >= 0 and minX <= displayWidth
      and maxY >= 0 and minY <= displayHeight
  end

  for _, marker in ipairs(prepared) do
    local template = marker.template
    local centerTemplate = template.center
    local cornerTemplate = template.corner
    if marker.useSmallIcons then
      centerTemplate = template.center_small or centerTemplate
      cornerTemplate = template.corner_small or cornerTemplate
    end

    local p = marker.points
    local markerWidth = math.sqrt((p.tr.x - p.tl.x)^2 + (p.tr.y - p.tl.y)^2)
    local markerHeight = math.sqrt((p.bl.x - p.tl.x)^2 + (p.bl.y - p.tl.y)^2)
    local colorPreference = template.colorPreference
    local markerIncluded = marker.includedByVisibility
    local colorName = markerColorName(colorPreference, centerTemplate, cornerTemplate)
    local colorRgb = colorName and markerRgb[colorName] or nil
    local primitives = {}

    local function addPrimitive(primitiveType, point, rotation, assetTemplate,
        angleStep)
      if not assetTemplate then return end
      local insideViewport = point.x >= 0 and point.x <= displayWidth
        and point.y >= 0 and point.y <= displayHeight
      local included = markerIncluded and insideViewport
      local exclusionReason
      if not markerIncluded then
        exclusionReason = "inactive-points-hidden"
      elseif not insideViewport then
        exclusionReason = "outside-viewport"
      end
      local relativeAssetPath, assetRotation = resolvePointAsset(
        assetTemplate.fileTemplate, rotation, marker.userMirroring,
        angleStep, colorPreference, appearance)
      table.insert(primitives, {
        type = primitiveType,
        assetPath = LrPathUtils.child(_PLUGIN.path, relativeAssetPath),
        relativeAssetPath = relativeAssetPath,
        x = point.x,
        y = point.y,
        u = point.x / displayWidth,
        v = point.y / displayHeight,
        anchorX = assetTemplate.anchorX,
        anchorY = assetTemplate.anchorY,
        assetRotation = assetRotation,
        alreadyRotated = true,
        included = included,
        visible = included,
        exclusionReason = exclusionReason,
      })
    end

    if markerIncluded then
      if centerTemplate then
        addPrimitive("center", p.center, marker.rotation, centerTemplate,
          centerTemplate.angleStep)
      end
      if cornerTemplate then
        addPrimitive("topLeft", p.tl, marker.rotation, cornerTemplate,
          template.angleStep)
        addPrimitive("topRight", p.tr, marker.rotation - 90, cornerTemplate,
          template.angleStep)
        addPrimitive("bottomRight", p.br, marker.rotation - 180,
          cornerTemplate, template.angleStep)
        addPrimitive("bottomLeft", p.bl, marker.rotation - 270,
          cornerTemplate, template.angleStep)
      end
    end

    local anyPrimitiveVisible = false
    for _, primitive in ipairs(primitives) do
      if primitive.visible then anyPrimitiveVisible = true end
    end
    local markerExclusionReason
    if not markerIncluded then
      markerExclusionReason = "inactive-points-hidden"
    elseif not anyPrimitiveVisible then
      markerExclusionReason = "outside-viewport"
    end

    local descriptors = {
      markerType = marker.pointType,
      templateId = marker.pointType,
      shape = centerTemplate and cornerTemplate and "center-and-corners"
        or (centerTemplate and "center" or (cornerTemplate and "corners" or "none")),
      center = normalizedPoint(p.center),
      corners = {
        topLeft = normalizedPoint(p.tl),
        topRight = normalizedPoint(p.tr),
        bottomRight = normalizedPoint(p.br),
        bottomLeft = normalizedPoint(p.bl),
      },
      width = markerWidth,
      height = markerHeight,
      normalizedWidth = markerWidth / displayWidth,
      normalizedHeight = markerHeight / displayHeight,
      sourceWidth = marker.sourceWidth,
      sourceHeight = marker.sourceHeight,
      rotation = marker.rotation,
      mirroring = marker.userMirroring,
      useSmallIcons = marker.useSmallIcons,
      included = markerIncluded,
      visible = anyPrimitiveVisible,
      exclusionReason = markerExclusionReason,
      colorPreference = colorPreference,
      color = colorPreference and appearance[colorPreference] or nil,
      rectangleColorRgb = colorRgb,
      rectangleStrokeWidth = cornerTemplate
        and (string.find(cornerTemplate.fileTemplate, "fat", 1, true) and 3 or 2)
        or 2,
      rectangleVisible = markerIncluded and cornerTemplate ~= nil
        and rectangleIntersectsViewport(p),
      centerVisible = markerIncluded and centerTemplate ~= nil
        and p.center.x >= 0 and p.center.x <= displayWidth
        and p.center.y >= 0 and p.center.y <= displayHeight,
      centerRadius = 3,
      primitives = primitives,
    }

    if centerTemplate then
      descriptors.centerMarker = {
        fileTemplate = centerTemplate.fileTemplate,
        anchorX = centerTemplate.anchorX,
        anchorY = centerTemplate.anchorY,
        angleStep = centerTemplate.angleStep,
      }
    end
    if cornerTemplate then
      descriptors.cornerMarker = {
        fileTemplate = cornerTemplate.fileTemplate,
        anchorX = cornerTemplate.anchorX,
        anchorY = cornerTemplate.anchorY,
        angleStep = cornerTemplate.angleStep,
      }
    end
    table.insert(geometry.markers, descriptors)
  end

  return geometry
end

--[[----------------------------------------------------------------------------
  private table
  createOverlayViews(table fpTable, int photoDisplayWidth, int photoDisplayHeight)

  Create  overlay views for the points in fpTable
  - fpTable            - table with rendering information for the focus points
  - photoDisplayWidth,
    photoDisplayHeight - the width and height that the photo view is going to display as.

  Returns a table with overlay views
------------------------------------------------------------------------------]]
function createOverlayViews(fpTable, photoDisplayWidth, photoDisplayHeight)

  local viewsTable = {
    place = "overlapping"
  }

  if fpTable then

    for _, fpPoint in pairs(fpTable) do
      -- Add center marker if it is visible within the displayed image area
      if fpPoint.template.center then
        if fpPoint.points.center.x >= 0 and fpPoint.points.center.x <= photoDisplayWidth and fpPoint.points.center.y >= 0 and fpPoint.points.center.y <= photoDisplayHeight then
          local centerTemplate = fpPoint.template.center
          if fpPoint.useSmallIcons and fpPoint.template.center_small then
            centerTemplate = fpPoint.template.center_small
          end
          table.insert(viewsTable, createPointView(fpPoint.points.center.x, fpPoint.points.center.y, fpPoint.rotation, fpPoint.userMirroring, centerTemplate.fileTemplate, centerTemplate.anchorX, centerTemplate.anchorY, centerTemplate.angleStep, fpPoint.template.colorPreference))
        end
      end

      -- Add corner markers for the focus frame
      if fpPoint.template.corner then
        local cornerTemplate = fpPoint.template.corner
        if fpPoint.useSmallIcons and fpPoint.template.corner_small then
          cornerTemplate = fpPoint.template.corner_small
        end

        if fpPoint.points.tl.x >= 0 and fpPoint.points.tl.x <= photoDisplayWidth and fpPoint.points.tl.y >= 0 and fpPoint.points.tl.y <= photoDisplayHeight then
          table.insert(viewsTable, createPointView(fpPoint.points.tl.x, fpPoint.points.tl.y, fpPoint.rotation, fpPoint.userMirroring, cornerTemplate.fileTemplate, cornerTemplate.anchorX, cornerTemplate.anchorY, fpPoint.template.angleStep, fpPoint.template.colorPreference))
        end
        if fpPoint.points.tr.x >= 0 and fpPoint.points.tr.x <= photoDisplayWidth and fpPoint.points.tr.y >= 0 and fpPoint.points.tr.y <= photoDisplayHeight then
          table.insert(viewsTable, createPointView(fpPoint.points.tr.x, fpPoint.points.tr.y, fpPoint.rotation - 90, fpPoint.userMirroring, cornerTemplate.fileTemplate, cornerTemplate.anchorX, cornerTemplate.anchorY, fpPoint.template.angleStep, fpPoint.template.colorPreference))
        end
        if fpPoint.points.br.x >= 0 and fpPoint.points.br.x <= photoDisplayWidth and fpPoint.points.br.y >= 0 and fpPoint.points.br.y <= photoDisplayHeight then
          table.insert(viewsTable, createPointView(fpPoint.points.br.x, fpPoint.points.br.y, fpPoint.rotation - 180, fpPoint.userMirroring, cornerTemplate.fileTemplate, cornerTemplate.anchorX, cornerTemplate.anchorY, fpPoint.template.angleStep, fpPoint.template.colorPreference))
        end
        if fpPoint.points.bl.x >= 0 and fpPoint.points.bl.x <= photoDisplayWidth and fpPoint.points.bl.y >= 0 and fpPoint.points.bl.y <= photoDisplayHeight then
          table.insert(viewsTable, createPointView(fpPoint.points.bl.x, fpPoint.points.bl.y, fpPoint.rotation - 270, fpPoint.userMirroring, cornerTemplate.fileTemplate, cornerTemplate.anchorX, cornerTemplate.anchorY, fpPoint.template.angleStep, fpPoint.template.colorPreference))
        end
      end
    end
  end
  return viewsTable
end

--[[----------------------------------------------------------------------------
  private int rotation,
  getShotOrientation(table photo, table metadata)

  Figure out the orientation the photo was shot at by looking at the metadata.
  Returns the rotation in degrees in trigonometric sense.
------------------------------------------------------------------------------]]
function getShotOrientation(photo, metadata)
  local dimens = photo:getFormattedMetadata("dimensions")
  local orgPhotoW, orgPhotoH = Utils.parseDimens(dimens) -- original dimension before any cropping

  local metaOrientation = ExifUtils.findValue(metadata, "Orientation")
  if not metaOrientation then
    return 0
  end

  if string.match(metaOrientation, "90 CCW") and orgPhotoW < orgPhotoH then
    return 90     -- 90° CCW
  elseif string.match(metaOrientation, "270 CCW") and orgPhotoW < orgPhotoH then
    return -90    -- 270° CCW
  elseif string.match(metaOrientation, "90") and orgPhotoW < orgPhotoH then
    return -90    -- 90° CW
  elseif string.match(metaOrientation, "270") and orgPhotoW < orgPhotoH then
    return 90     -- 270° CCW
  end

  return 0
end

--[[----------------------------------------------------------------------------
  private int rotation, int mirroring
  getUserRotationAndMirroring(table photo)

  Return the rotation and horizontal mirroring that the user has applied
  to the photo in Lightroom.
  Returns:
  1. rotation in degrees in trigonometric sense
  2. horizontal mirroring (0 -> none, -1 -> yes)
------------------------------------------------------------------------------]]
function getUserRotationAndMirroring(photo, metadata)
  -- LR 5 throws an error even trying to access getRawMetadata("orientation")
  if (LrApplication.versionTable().major < 6) then
    return getShotOrientation(photo, metadata), 0
  end

  local userRotation = photo:getRawMetadata("orientation")
  if not userRotation then
    Log.logWarn("DefaultPointRenderer", "userRotation = nil, which is unexpected starting with LR6")

      -- Falling back by trying to find the information with exifs.
      -- This is not working when the user rotates or mirrors the image within lightroom
      return getShotOrientation(photo, metadata), 0
    elseif userRotation == "AB" then
      return 0, 0
    elseif userRotation == "BC" then
      return -90, 0
    elseif userRotation == "CD" then
      return 180, 0
    elseif userRotation == "DA" then
      return 90, 0

    -- Same with horizontal mirroring
    elseif userRotation == "BA" then
      return 0, -1
    elseif userRotation == "CB" then
      return -90, -1
    elseif userRotation == "DC" then
      return 180, -1
    elseif userRotation == "AD" then
      return 90, -1
  end

  Log.logWarn("DefaultPointRenderer", "We should never get there with an userRotation = " .. userRotation)
  return 0, 0
end

--[[----------------------------------------------------------------------------
  private table
  createPointView(int x, int y, int rotation, int horizontalMirroring,
                  string iconFileTemplate, int anchorX, int anchorY, int angleStep)

  Create a view containing a single marker icon positioned at the correct location,
  rotation and mirroring state.
  As Lightroom does not allow for rotating icons nor for drawing, we get the
  rotated/mirrored image from the corresponding file name template.
  The method replaces the first '%s' in the iconFileTemplate by the passed rotation
  rounded to angleStep steps and adds "-mirrored" to this if horizontalMirroring == -1.
  - x, y - the center of the icon to be drawn
  - rotation            - the rotation angle of the icon in degrees
  - horizontalMirroring - 0 or -1
  - iconFileTemplate    - the file path of the icon file to be used. %s will be
                          replaced by the rotation angle module angleStep
  - anchorX, anchorY    - the position in pixels of the anchor point in the image file
  - angleStep           - the angle stepping in degrees used for the icon files.
                          If angleStep = 10 and rotation = 26.7°, then "%s" will be replaced by "30"

  Returns a f:picture() view
------------------------------------------------------------------------------]]
function createPointView(x, y, rotation, horizontalMirroring, iconFileTemplate, anchorX, anchorY, angleStep, colorPreference)
  local fileName = resolvePointAsset(iconFileTemplate, rotation,
    horizontalMirroring, angleStep, colorPreference)

  Log.logDebug("createPointView", "fileName: " .. fileName)

  local f = LrView.osFactory()

  local view = f:row {
    f:picture {
      value = _PLUGIN:resourceId(fileName)
    },
      margin_left = (x - anchorX) / FocusPointPrefs.uiScaleFactor,
      margin_top  = (y - anchorY) / FocusPointPrefs.uiScaleFactor,
  }

  return view
end

return DefaultPointRenderer -- ok
