--[[
  Copyright © 2026 Karsten Gieselmann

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
  FocusMask.lua

  Purpose of this module:
  Export a Lightroom photo once, derive/display analysis qualities, run the
  session-scoped sharpness response and mask pipeline, and clean session files.
------------------------------------------------------------------------------]]
local FocusMask = {}

-- Imported Lightroom SDK namespaces
local LrExportSession = import 'LrExportSession'
local LrBinding       = import 'LrBinding'
local LrColor         = import 'LrColor'
local LrFileUtils     = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'
local LrPathUtils     = import 'LrPathUtils'
local LrTasks         = import 'LrTasks'
local LrUUID          = import 'LrUUID'
local LrDialogs       = import 'LrDialogs'
local LrView          = import 'LrView'
local LrSystemInfo    = import 'LrSystemInfo'
local LrPrefs         = import 'LrPrefs'

local Log = require 'Log'
local ExifUtils = require 'ExifUtils'
local DefaultDelegates = require 'DefaultDelegates'
local DefaultPointRenderer = require 'DefaultPointRenderer'
local PointsRendererFactory = require 'PointsRendererFactory'
local FocusPointPrefs = require 'FocusPointPrefs'

-- Keep the manual sensitivity range and overlay opacity in sync with
-- FocusMaskLab's sensitivity.py and mask.py reference behavior.
local LAP_SENSITIVITY_MIN = 1
local LAP_SENSITIVITY_MAX = 10
local MASK_OPACITY_MIN_PERCENT = 10
local MASK_OPACITY_MAX_PERCENT = 100
local MASK_OPACITY_STEP_PERCENT = 5
local MASK_OPACITY_DEFAULT_PERCENT = 40
-- LrView sliders report value changes but expose no interaction-ended event.
-- Coalesce drag updates until the value has been idle for this interval.
local SENSITIVITY_IDLE_DELAY = 0.45
local OPACITY_IDLE_DELAY = 0.9
-- FocusMaskLab's default Combined weights. These are internal settings and
-- form part of the Combined response-map cache identity.
local COMBINED_LAPLACIAN_WEIGHT = 0.5
local COMBINED_TENENGRAD_WEIGHT = 0.5
local OVERLAY_COLOR_NAMES = { "Green", "Red", "Yellow", "Cyan", "Magenta", "White" }
local RETAINED_QUALITY_PREF = "focusMaskRetainedQuality"
local RETAINED_SENSITIVITY_PREF = "focusMaskRetainedSensitivity"
local RETAINED_COLOR_PREF = "focusMaskRetainedColor"
local RETAINED_SHOW_FOCUS_POINTS_PREF = "focusMaskRetainedShowFocusPoints"
local RETAINED_OPACITY_PREF = "focusMaskRetainedOpacity"

local function opacityPercentFromStep(step)
  return MASK_OPACITY_MIN_PERCENT + step * MASK_OPACITY_STEP_PERCENT
end

local function opacityStepFromPercent(percent)
  return (percent - MASK_OPACITY_MIN_PERCENT) / MASK_OPACITY_STEP_PERCENT
end

local function qualityFromPreference(value)
  if value == FocusPointPrefs.focusMaskQualityHigh then return "High" end
  if value == FocusPointPrefs.focusMaskQualityMax then return "Max" end
  return "Normal"
end

local function qualityPreferenceFromIdentifier(value)
  if value == "High" then return FocusPointPrefs.focusMaskQualityHigh end
  if value == "Max" then return FocusPointPrefs.focusMaskQualityMax end
  if value == "Normal" then return FocusPointPrefs.focusMaskQualityStandard end
  return nil
end

local function colorFromPreference(value)
  local colorNames = {
    green = "Green", red = "Red", yellow = "Yellow",
    cyan = "Cyan", magenta = "Magenta", white = "White",
  }
  return colorNames[string.lower(tostring(value or ""))]
end

local function clearRetainedSettings(prefs)
  prefs[RETAINED_QUALITY_PREF] = nil
  prefs[RETAINED_SENSITIVITY_PREF] = nil
  prefs[RETAINED_COLOR_PREF] = nil
  prefs[RETAINED_SHOW_FOCUS_POINTS_PREF] = nil
  prefs[RETAINED_OPACITY_PREF] = nil
end

-- Discard remembered values as soon as retention is switched off, so turning
-- it back on later cannot resurrect values from an earlier retained session.
local retentionPrefs = LrPrefs.prefsForPlugin(nil)
local retentionObserverOwner = {}
retentionPrefs:addObserver("focusMaskRetainDialogChanges", retentionObserverOwner,
  function(_, prefs, _, enabled)
    if not enabled then clearRetainedSettings(prefs) end
  end)

local function configuredDialogDefaults(prefs)
  FocusPointPrefs.InitializePrefs(prefs)
  return {
    quality = qualityFromPreference(prefs.focusMaskQuality),
    sensitivity = prefs.focusMaskSensitivity,
    color = colorFromPreference(prefs.focusMaskColor) or "Green",
    opacity = MASK_OPACITY_DEFAULT_PERCENT,
  }
end

local function initialDialogSettings(prefs, configuredDefaults)
  local settings = {
    quality = configuredDefaults.quality,
    sensitivity = configuredDefaults.sensitivity,
    color = configuredDefaults.color,
    showFocusPoints = false,
    opacity = MASK_OPACITY_DEFAULT_PERCENT,
  }

  if prefs.focusMaskRetainDialogChanges then
    local retainedQuality = prefs[RETAINED_QUALITY_PREF]
    if qualityPreferenceFromIdentifier(retainedQuality) then
      settings.quality = retainedQuality
    end

    local retainedSensitivity = tonumber(prefs[RETAINED_SENSITIVITY_PREF])
    if retainedSensitivity and retainedSensitivity >= LAP_SENSITIVITY_MIN
        and retainedSensitivity <= LAP_SENSITIVITY_MAX
        and retainedSensitivity == math.floor(retainedSensitivity) then
      settings.sensitivity = retainedSensitivity
    end

    settings.color = colorFromPreference(prefs[RETAINED_COLOR_PREF])
      or settings.color
    if type(prefs[RETAINED_SHOW_FOCUS_POINTS_PREF]) == "boolean" then
      settings.showFocusPoints = prefs[RETAINED_SHOW_FOCUS_POINTS_PREF]
    end
    local retainedOpacity = tonumber(prefs[RETAINED_OPACITY_PREF])
    if retainedOpacity and retainedOpacity >= MASK_OPACITY_MIN_PERCENT
        and retainedOpacity <= MASK_OPACITY_MAX_PERCENT
        and (retainedOpacity - MASK_OPACITY_MIN_PERCENT)
          % MASK_OPACITY_STEP_PERCENT == 0 then
      settings.opacity = retainedOpacity
    end
  else
    -- Turning retention off discards values retained by an earlier session.
    clearRetainedSettings(prefs)
  end

  return settings
end

local function retainDialogSettings(prefs, properties)
  if not prefs.focusMaskRetainDialogChanges then
    clearRetainedSettings(prefs)
    return
  end

  local qualityValue = qualityPreferenceFromIdentifier(properties.quality)
  local sensitivity = tonumber(properties.sensitivity)
  local colorValue = colorFromPreference(properties.color)
  if qualityValue then prefs[RETAINED_QUALITY_PREF] = properties.quality end
  if sensitivity and sensitivity >= LAP_SENSITIVITY_MIN
      and sensitivity <= LAP_SENSITIVITY_MAX
      and sensitivity == math.floor(sensitivity) then
    prefs[RETAINED_SENSITIVITY_PREF] = sensitivity
  end
  if colorValue then prefs[RETAINED_COLOR_PREF] = string.lower(colorValue) end
  prefs[RETAINED_SHOW_FOCUS_POINTS_PREF] = properties.showFocusPoints == true
  local opacityStep = tonumber(properties.opacityStep)
  if opacityStep and opacityStep >= 0 and opacityStep <= 18
      and opacityStep == math.floor(opacityStep) then
    prefs[RETAINED_OPACITY_PREF] = opacityPercentFromStep(opacityStep)
  end
end

local function readJpegDimensionsWithExifTool(fileName)
  local tempPath = LrPathUtils.getStandardFilePath("temp")
  local outputFileName = LrPathUtils.child(tempPath,
    "focusmask-dimensions-" .. LrUUID.generateUUID() .. ".txt")
  local exifTool = LrPathUtils.child(_PLUGIN.path, "bin")
  if WIN_ENV then
    exifTool = LrPathUtils.child(exifTool, "exiftool.exe")
  else
    exifTool = LrPathUtils.child(exifTool, "exiftool")
    exifTool = LrPathUtils.child(exifTool, "exiftool")
  end

  local command
  if WIN_ENV then
    command = string.format(
      '""%s" -s3 -ImageWidth -ImageHeight "%s" > "%s""',
      exifTool, fileName, outputFileName)
  else
    local function quoteShell(value)
      return "'" .. string.gsub(value, "'", "'\\''") .. "'"
    end
    command = string.format("%s -s3 -ImageWidth -ImageHeight %s > %s",
      quoteShell(exifTool), quoteShell(fileName), quoteShell(outputFileName))
  end

  local ok, width, height = LrTasks.pcall(function()
    local resultCode = LrTasks.execute(command)
    if resultCode ~= 0 then
      error("ExifTool could not read JPEG dimensions (exit code " ..
        tostring(resultCode) .. ")")
    end
    local output = LrFileUtils.readFile(outputFileName)
    if not output then error("Unable to read ExifTool dimension output") end
    local widthText, heightText = string.match(output, "^(%d+)[\r\n]+(%d+)")
    local imageWidth, imageHeight = tonumber(widthText), tonumber(heightText)
    if not imageWidth or not imageHeight or imageWidth < 1 or imageHeight < 1 then
      error("ExifTool returned invalid JPEG dimensions")
    end
    return imageWidth, imageHeight
  end)

  local deleted, deleteError = true, nil
  if LrFileUtils.exists(outputFileName) then
    deleted, deleteError = LrFileUtils.delete(outputFileName)
    if not deleted and not LrFileUtils.exists(outputFileName) then deleted = true end
  end
  if not deleted then
    error("Unable to remove temporary dimension output: " .. tostring(deleteError))
  end
  if not ok then error(width) end
  return width, height
end

--[[----------------------------------------------------------------------------
  private number width, number height
  readJpegDimensions(string fileName)

  Read the JPEG frame dimensions from its Start Of Frame segment without
  loading the full-resolution image into memory.
------------------------------------------------------------------------------]]
local function readJpegDimensions(fileName)
  local file, openError = io.open(fileName, "rb")
  if not file then
    -- Lua 5.1's io.open may not accept UTF-8 paths on Windows. The plugin's
    -- bundled ExifTool is the path-safe fallback already used by ExifUtils.
    return readJpegDimensionsWithExifTool(fileName)
  end

  local function readByte()
    local value = file:read(1)
    if not value then return nil end
    return string.byte(value)
  end

  local function readWord()
    local high, low = readByte(), readByte()
    if not high or not low then return nil end
    return high * 256 + low
  end

  local ok, width, height = pcall(function()
    local soi1, soi2 = readByte(), readByte()
    if soi1 ~= 0xFF or soi2 ~= 0xD8 then
      error("Exported file does not have a JPEG SOI marker")
    end

    while true do
      local prefix = readByte()
      while prefix and prefix ~= 0xFF do
        prefix = readByte()
      end
      if not prefix then error("JPEG ended before a frame header was found") end

      local marker = readByte()
      while marker == 0xFF do
        marker = readByte()
      end
      if not marker then error("Incomplete JPEG marker") end

      -- Standalone markers have no length field.
      if marker ~= 0xD8 and marker ~= 0xD9
          and not (marker >= 0xD0 and marker <= 0xD7)
          and marker ~= 0x01 then
        local segmentLength = readWord()
        if not segmentLength or segmentLength < 2 then
          error("Invalid JPEG segment length")
        end

        -- All SOF markers contain the rendered pixel dimensions, except the
        -- non-frame markers DHT (C4), JPG (C8), and DAC (CC).
        if marker >= 0xC0 and marker <= 0xCF
            and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
          local precision = readByte()
          local imageHeight, imageWidth = readWord(), readWord()
          if not precision or not imageHeight or not imageWidth
              or imageWidth < 1 or imageHeight < 1 then
            error("Invalid JPEG frame dimensions")
          end
          return imageWidth, imageHeight
        end

        if marker == 0xDA then
          error("JPEG scan began before a frame header was found")
        end

        local remaining = segmentLength - 2
        if remaining > 0 then
          file:seek("cur", remaining)
        end
      end
    end
  end)

  file:close()
  if not ok then error(width) end
  return width, height
end

--[[----------------------------------------------------------------------------
  public boolean success, string errorText
  cleanup(string fileName)

  Delete a successful export after the caller has finished using it. Cleanup is
  idempotent; exportPhoto also uses it for all failure paths.
------------------------------------------------------------------------------]]
function FocusMask.cleanup(fileName)
  if not fileName or not LrFileUtils.exists(fileName) then
    return true
  end

  local deleted, errorText = LrFileUtils.delete(fileName)
  if deleted or not LrFileUtils.exists(fileName) then
    return true
  end
  return false, errorText or ("Unable to delete temporary export: " .. fileName)
end

--[[----------------------------------------------------------------------------
  public string fileName, number width, number height, string errorText
  exportPhoto(table photo)

  Export one photo as an unresized JPEG with explicit output sharpening.
  Returns fileName, width, height on success. The caller must pass fileName to
  cleanup() once it has finished using the image. On failure, returns nil,
  nil, nil, errorText and removes any partial export.
------------------------------------------------------------------------------]]
function FocusMask.exportPhoto(photo)
  if not photo then
    return nil, nil, nil, "A Lightroom photo object is required"
  end

  local exportFileName
  local function removePartialExport()
    if exportFileName then
      local cleaned, cleanupError = FocusMask.cleanup(exportFileName)
      if not cleaned then
        return " Temporary file cleanup failed: " .. tostring(cleanupError)
      end
    end
    return ""
  end

  local ok, width, height = LrTasks.pcall(function()
    local originalPath = photo:getRawMetadata("path")
    if not originalPath then
      error("Unable to get the source photo path")
    end

    local tempPath = LrPathUtils.getStandardFilePath("temp")
    local uniqueSuffix = LrUUID.generateUUID()
    local outputName = "focusmask-" .. uniqueSuffix .. ".jpg"
    exportFileName = LrPathUtils.child(tempPath, outputName)

    local exportSettings = {
      LR_collisionHandling            = "overwrite",
      LR_export_destinationType       = "specificFolder",
      LR_export_destinationPathPrefix = tempPath,
      LR_export_useSubfolder          = false,
      LR_format                       = "JPEG",
      LR_jpeg_quality                 = 1.0,
      LR_minimizeEmbeddedMetadata     = true,
      LR_outputSharpeningOn           = true,
      LR_outputSharpeningMedia        = "screen",
      LR_outputSharpeningLevel        = 2,
      LR_size_doConstrain             = false,
      LR_renamingTokensOn             = true,
      LR_tokens                       = "focusmask-" .. uniqueSuffix,
      LR_extensionCase                = "lowercase",
    }

    local exportSession = LrExportSession({
      photosToExport = { photo },
      exportSettings = exportSettings,
    })
    exportSession:doExportOnCurrentTask()

    if not LrFileUtils.exists(exportFileName) then
      error("Lightroom export did not create the expected JPEG: " .. exportFileName)
    end

    local imageWidth, imageHeight = readJpegDimensions(exportFileName)
    return imageWidth, imageHeight
  end)

  if not ok then
    local errorText = tostring(width) .. removePartialExport()
    return nil, nil, nil, errorText
  end

  return exportFileName, width, height
end

local function calculateImageArea(sourceWidth, sourceHeight)
  -- Use the display hosting Lightroom, not the physical primary display by
  -- assumption. SDK 5 has no modal maximize or client-area query, so reserve
  -- the native frame/title and compact footer when sizing the image view.
  local displays = LrSystemInfo.displayInfo()
  local display
  if type(displays) == "table" then
    for _, candidate in ipairs(displays) do
      if candidate.hasAppMain then
        display = candidate
        break
      end
    end
    display = display or displays[1]
  end

  local scale = 1
  if WIN_ENV then
    local FocusPointPrefs = require 'FocusPointPrefs'
    scale = FocusPointPrefs.getDisplayScaleFactor() or 1
  end

  local screenWidth, screenHeight
  if display then
    screenWidth = display.width * scale
    screenHeight = display.height * scale
  else
    -- Fallback for hosts that do not return display records.
    screenWidth, screenHeight = LrSystemInfo.appWindowSize()
    if type(screenWidth) == "number" then screenWidth = screenWidth * scale end
    if type(screenHeight) == "number" then screenHeight = screenHeight * scale end
  end
  if type(screenWidth) ~= "number" or type(screenHeight) ~= "number"
      or screenWidth < 1 or screenHeight < 1 then
    error("Lightroom could not report usable display dimensions")
  end

  local maxDialogWidth = math.floor(screenWidth * 0.95)
  local maxDialogHeight = math.floor(screenHeight * 0.95)
  -- The viewport fills the modal after native framing and its footer.
  local horizontalChrome = 32
  local verticalChrome = 88
  local maxImageWidth = maxDialogWidth - horizontalChrome
  if maxImageWidth < 1 or maxDialogHeight - verticalChrome < 1 then
    error("The available display is too small for the Focus Mask dialog")
  end

  local function fitImage(chromeHeight)
    local maxImageHeight = maxDialogHeight - chromeHeight
    local imageScale = math.min(
      maxImageWidth / sourceWidth,
      maxImageHeight / sourceHeight,
      1)
    return math.max(1, math.floor(sourceWidth * imageScale)),
           math.max(1, math.floor(sourceHeight * imageScale))
  end

  local imageWidth, imageHeight = fitImage(verticalChrome)
  if imageWidth < 1000 then
    -- Narrow portrait and smaller displays use a second compact footer line.
    verticalChrome = 120
    imageWidth, imageHeight = fitImage(verticalChrome)
  end
  -- Keep enough width for the two compact control rows and the native Close
  -- action on very narrow portrait windows or small source images.
  local minimumDialogWidthForControls = 620
  local dialogTargetWidth = math.min(maxDialogWidth,
    math.max(imageWidth + horizontalChrome, minimumDialogWidthForControls))
  local dialogTargetHeight = imageHeight + verticalChrome
  local viewportWidth = dialogTargetWidth - horizontalChrome
  Log.logInfo("FocusMask", string.format(
    "Dialog sizing display=%dx%d limit95=%dx%d target=%dx%d viewport=%dx%d source=%dx%d source_aspect=%.4f target_aspect=%.4f",
    screenWidth, screenHeight, maxDialogWidth, maxDialogHeight,
    dialogTargetWidth, dialogTargetHeight, viewportWidth, imageHeight,
    sourceWidth, sourceHeight, sourceWidth / sourceHeight,
    dialogTargetWidth / dialogTargetHeight))
  return viewportWidth, imageHeight
end

local function fitWithin(imageWidth, imageHeight, maxWidth, maxHeight)
  local scale = math.min(maxWidth / imageWidth, maxHeight / imageHeight, 1)
  return math.max(1, math.floor(imageWidth * scale)),
         math.max(1, math.floor(imageHeight * scale))
end

local function qualityDimensions(session, quality)
  if quality == "Max" then
    return session.sourceWidth, session.sourceHeight
  end

  if quality == "High" then
    return math.min(session.normalWidth * 2, session.sourceWidth),
           math.min(session.normalHeight * 2, session.sourceHeight)
  end

  local normalScale = math.min(
    session.imageAreaWidth / session.sourceWidth,
    session.imageAreaHeight / session.sourceHeight,
    1)
  return math.max(1, math.floor(session.sourceWidth * normalScale)),
         math.max(1, math.floor(session.sourceHeight * normalScale))
end

local function addSessionResource(session, fileName)
  session.resources[#session.resources + 1] = fileName
end

local function removeSessionResource(session, fileName)
  for index = #session.resources, 1, -1 do
    if session.resources[index] == fileName then
      table.remove(session.resources, index)
    end
  end
end

local function cleanupSession(session)
  local errors = {}
  for index = #session.resources, 1, -1 do
    local fileName = session.resources[index]
    local callOk, cleaned, cleanupError =
      LrTasks.pcall(FocusMask.cleanup, fileName)
    if not callOk then
      errors[#errors + 1] = tostring(cleaned)
    elseif not cleaned then
      errors[#errors + 1] = tostring(cleanupError or
        ("Unable to remove temporary file: " .. fileName))
    else
      table.remove(session.resources, index)
    end
  end
  return #errors == 0, table.concat(errors, "\n")
end

local function shellQuote(value)
  if WIN_ENV then
    return '"' .. string.gsub(value, '"', '""') .. '"'
  end
  return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

local function runOpenCvProcessor(session, arguments, expectedOutput, operation)
  local scriptPath = LrPathUtils.child(_PLUGIN.path, "FocusMaskResize.py")
  local processorRoot = LrPathUtils.child(_PLUGIN.path, "bin")
  processorRoot = LrPathUtils.child(processorRoot, "FocusMaskProcessor")
  local bundledProcessor
  if WIN_ENV then
    bundledProcessor = LrPathUtils.child(processorRoot, "windows-x86_64")
    bundledProcessor = LrPathUtils.child(bundledProcessor,
      "FocusMaskProcessor.exe")
  else
    local architecture
    if type(LrSystemInfo.architecture) == "function" then
      local architectureOk, architectureValue = pcall(LrSystemInfo.architecture)
      if architectureOk then architecture = architectureValue end
    end
    if architecture ~= "arm64" then
      error("Focus Mask is unavailable on this Mac. This build supports " ..
        "Apple Silicon (arm64) only; detected architecture: " ..
        tostring(architecture or "unknown") .. ".")
    end
    bundledProcessor = LrPathUtils.child(processorRoot, "macos-arm64")
    bundledProcessor = LrPathUtils.child(bundledProcessor,
      "FocusMaskProcessor")
  end
  local stderrPath = LrPathUtils.child(session.tempPath,
    "focusmask-processor-error-" .. LrUUID.generateUUID() .. ".txt")
  local stdoutPath = LrPathUtils.child(session.tempPath,
    "focusmask-processor-output-" .. LrUUID.generateUUID() .. ".txt")
  addSessionResource(session, stderrPath)
  addSessionResource(session, stdoutPath)

  local function quotedArguments()
    local values = {}
    for index, value in ipairs(arguments) do
      values[index] = (type(value) == "number") and tostring(value) or shellQuote(value)
    end
    return table.concat(values, " ")
  end

  local command
  if LrFileUtils.exists(bundledProcessor) then
    if WIN_ENV then
      command = string.format('""%s" %s 1> "%s" 2> "%s""',
        bundledProcessor, quotedArguments(), stdoutPath, stderrPath)
    else
      command = string.format("%s %s 1> %s 2> %s",
        shellQuote(bundledProcessor), quotedArguments(), shellQuote(stdoutPath),
        shellQuote(stderrPath))
    end
  elseif WIN_ENV then
    command = string.format(
      '""python" "%s" %s 1> "%s" 2> "%s""',
      scriptPath, quotedArguments(), stdoutPath, stderrPath)
  else
    command = string.format("%s %s %s 1> %s 2> %s",
      shellQuote("python3"), shellQuote(scriptPath), quotedArguments(),
      shellQuote(stdoutPath), shellQuote(stderrPath))
  end

  local executeOk, resultCode = LrTasks.pcall(LrTasks.execute, command)
  local errorOutput = LrFileUtils.readFile(stderrPath)
  local standardOutput = LrFileUtils.readFile(stdoutPath)
  local stderrCleaned, stderrError = FocusMask.cleanup(stderrPath)
  local stdoutCleaned, stdoutError = FocusMask.cleanup(stdoutPath)
  if stderrCleaned then
    removeSessionResource(session, stderrPath)
  end
  if stdoutCleaned then removeSessionResource(session, stdoutPath) end

  if not stderrCleaned then
    error("Unable to clean processor error output: " .. tostring(stderrError))
  end
  if not stdoutCleaned then
    error("Unable to clean processor output: " .. tostring(stdoutError))
  end
  if not executeOk then
    error(tostring(resultCode))
  end
  if resultCode ~= 0 then
    local detail = errorOutput and string.gsub(errorOutput, "%s+$", "") or ""
    error("OpenCV " .. operation .. " failed (exit code " .. tostring(resultCode) .. ")" ..
      (detail ~= "" and (":\n" .. detail) or
        ". Check that Python and OpenCV are available."))
  end
  if type(expectedOutput) == "table" then
    for _, fileName in ipairs(expectedOutput) do
      if not LrFileUtils.exists(fileName) then
        error("OpenCV " .. operation .. " did not create an expected output")
      end
    end
  elseif expectedOutput and not LrFileUtils.exists(expectedOutput) then
    error("OpenCV " .. operation .. " did not create its expected output")
  end
  return standardOutput or ""
end

local function runOpenCvResize(session, outputPath, width, height)
  return runOpenCvProcessor(session,
    { "resize", session.sourcePath, outputPath, width, height },
    outputPath, "resize")
end

local RENDERER_FUNCTION_FIELDS = {
  "funcModelSupported", "funcMakerNotesFound", "funcManualFocusUsed",
  "funcGetAfPoints", "funcGetImageInfo", "funcGetShootingInfo",
  "funcGetFocusInfo",
}

local JSON_ARRAY_FIELDS = { markers = true, primitives = true }

local function jsonString(value)
  local escapes = {
    ["\\"] = "\\\\", ["\""] = "\\\"", ["\b"] = "\\b",
    ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
  }
  return "\"" .. string.gsub(value, '[%z\1-\31\\"]', function(character)
    return escapes[character] or string.format("\\u%04x", string.byte(character))
  end) .. "\""
end

local function encodeJson(value, fieldName)
  local valueType = type(value)
  if value == nil then return "null" end
  if valueType == "boolean" then return value and "true" or "false" end
  if valueType == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      error("Cannot encode a non-finite number in AF marker geometry")
    end
    return string.format("%.17g", value)
  end
  if valueType == "string" then return jsonString(value) end
  if valueType ~= "table" then
    error("Unsupported value in AF marker geometry: " .. valueType)
  end

  local isArray = JSON_ARRAY_FIELDS[fieldName] == true
  local count, maximumIndex = 0, 0
  for key in pairs(value) do
    count = count + 1
    if type(key) == "number" and key >= 1 and key == math.floor(key) then
      maximumIndex = math.max(maximumIndex, key)
    else
      isArray = false
    end
  end
  if count > 0 and maximumIndex ~= count then isArray = false end

  local parts = {}
  if isArray then
    for index = 1, maximumIndex do
      parts[#parts + 1] = encodeJson(value[index])
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end

  for key, child in pairs(value) do
    if type(key) ~= "string" then
      error("AF marker geometry object keys must be strings")
    end
    parts[#parts + 1] = jsonString(key) .. ":" .. encodeJson(child, key)
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function prepareMarkerGeometry(session, photo)
  while session.markerGeometryLoading do LrTasks.sleep(0.05) end
  if session.markerGeometry then return session.markerGeometry end
  session.markerGeometryLoading = true

  -- The renderer factory stores its camera selection in module-level state.
  -- Save and restore that state so Focus Mask does not leave a different
  -- delegate selected for the parent Focus-Points dialog.
  local previousMake = DefaultDelegates.cameraMake
  local previousModel = DefaultDelegates.cameraModel
  local previousFunctions = {}
  for _, field in ipairs(RENDERER_FUNCTION_FIELDS) do
    previousFunctions[field] = DefaultPointRenderer[field]
  end

  local callOk, geometry, geometryError = LrTasks.pcall(function()
    local metadata = ExifUtils.readMetadataAsTable(photo)
    if type(metadata) ~= "table" then
      error("AF metadata could not be read from the catalog photo")
    end
    PointsRendererFactory.createRenderer(photo)
    return DefaultPointRenderer.getPreparedMarkerGeometry(photo,
      session.displayWidth, session.displayHeight, metadata)
  end)

  DefaultDelegates.cameraMake = previousMake
  DefaultDelegates.cameraModel = previousModel
  for _, field in ipairs(RENDERER_FUNCTION_FIELDS) do
    DefaultPointRenderer[field] = previousFunctions[field]
  end
  session.markerGeometryLoading = false

  if not callOk then error(tostring(geometry)) end
  if not geometry then error(tostring(geometryError or
    "AF marker geometry could not be prepared")) end

  session.markerGeometry = geometry
  session.markerGeometryPrepared = true
  session.markerAlignmentWarning = geometry.status
    and geometry.status.focusPointsMisaligned
  return geometry
end

local function geometryHasVisibleMarkers(geometry)
  for _, marker in ipairs(geometry.markers or {}) do
    if marker.included ~= false then
      if geometry.markerStyle == "solid-rectangles"
          and (marker.rectangleVisible or marker.centerVisible) then
        return true
      end
    end
    if geometry.markerStyle ~= "solid-rectangles"
        and marker.included ~= false and marker.visible ~= false then
      for _, primitive in ipairs(marker.primitives or {}) do
        if primitive.included ~= false and primitive.visible ~= false then
          return true
        end
      end
    end
  end
  return false
end

local function cleanupTrackedResource(session, fileName)
  local callOk, cleaned, cleanupError = LrTasks.pcall(FocusMask.cleanup, fileName)
  if callOk and cleaned then
    removeSessionResource(session, fileName)
    return true
  end
  Log.logWarn("FocusMask", "Unable to clean temporary marker file " ..
    tostring(fileName) .. ": " .. tostring(callOk and cleanupError or cleaned))
  return false
end

local function renderMarkerComposite(session, baseImagePath, width, height)
  local geometry = session.markerGeometry
  if not geometry then error("AF marker geometry has not been prepared") end
  if not geometryHasVisibleMarkers(geometry) then
    error("No visible AF markers are available for this photograph")
  end

  local descriptorPath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-marker-job-" .. LrUUID.generateUUID() .. ".json")
  local overlayPath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-marker-overlay-" .. LrUUID.generateUUID() .. ".png")
  local compositePath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-marker-composite-" .. LrUUID.generateUUID() .. ".png")
  addSessionResource(session, descriptorPath)
  addSessionResource(session, overlayPath)
  addSessionResource(session, compositePath)

  local ok, renderError = LrTasks.pcall(function()
    local descriptor = {
      sourceImagePath = baseImagePath,
      outputImagePath = compositePath,
      overlayImagePath = overlayPath,
      outputWidth = width,
      outputHeight = height,
      geometry = geometry,
    }
    local json = encodeJson(descriptor)
    local descriptorFile, openError = io.open(descriptorPath, "wb")
    if not descriptorFile then
      error("Unable to write AF marker descriptor: " .. tostring(openError))
    end
    local writeOk, writeError = descriptorFile:write(json)
    local closeOk, closeError = descriptorFile:close()
    if not writeOk or closeOk == nil or not LrFileUtils.exists(descriptorPath) then
      error("Unable to write AF marker descriptor: " ..
        tostring(writeError or closeError or "file was not created"))
    end
    runOpenCvProcessor(session, { "render-markers", descriptorPath },
      { compositePath, overlayPath }, "AF marker rendering")
  end)

  cleanupTrackedResource(session, descriptorPath)
  if not ok then
    cleanupTrackedResource(session, compositePath)
    cleanupTrackedResource(session, overlayPath)
    error(tostring(renderError))
  end
  return compositePath, overlayPath
end

local function getQualityImage(session, quality)
  local width, height = qualityDimensions(session, quality)
  if quality == "Max"
      or (width == session.sourceWidth and height == session.sourceHeight) then
    return session.sourcePath, width, height
  end

  local cacheKey = tostring(width) .. "x" .. tostring(height)
  local cachedPath = session.derivedImages[cacheKey]
  if cachedPath and LrFileUtils.exists(cachedPath) then
    return cachedPath, width, height
  end

  local outputPath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-" .. cacheKey .. ".png")
  addSessionResource(session, outputPath)

  local resizeOk, resizeError = LrTasks.pcall(
    runOpenCvResize, session, outputPath, width, height)
  if not resizeOk then
    local cleanupOk, cleaned = LrTasks.pcall(FocusMask.cleanup, outputPath)
    if cleanupOk and cleaned then removeSessionResource(session, outputPath) end
    error(tostring(resizeError))
  end

  session.derivedImages[cacheKey] = outputPath
  return outputPath, width, height
end

local function processorMetrics(output)
  local metrics = {}
  for key, value in string.gmatch(output or "", "([%w_]+)=([^\r\n]+)") do
    metrics[key] = value
  end
  return metrics
end

local function qualityKey(width, height)
  return tostring(width) .. "x" .. tostring(height)
end

local function responseCacheKey(session, method, width, height)
  local methodKey = string.lower(method)
  if method == "Combined" then
    methodKey = methodKey .. "-lap" .. tostring(COMBINED_LAPLACIAN_WEIGHT)
      .. "-ten" .. tostring(COMBINED_TENENGRAD_WEIGHT)
  elseif method == "Multi-scale Tenengrad" then
    methodKey = methodKey .. "-src" .. tostring(session.sourceExportId)
      .. "-fine0.45-coarse1.4-alpha0.5-k3-p99.5-v1"
  end
  return methodKey .. "-" .. qualityKey(width, height)
end

local function analyzeQuality(session, quality, method, imagePath, width, height)
  local key = responseCacheKey(session, method, width, height)
  local cachedPath = session.analysisMaps[key]
  if cachedPath and LrFileUtils.exists(cachedPath) then return cachedPath end

  local responsePath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-response-" .. key .. ".npy")
  addSessionResource(session, responsePath)
  local ok, output = LrTasks.pcall(runOpenCvProcessor, session,
    { "analyze", imagePath, responsePath, quality, method,
      COMBINED_LAPLACIAN_WEIGHT, COMBINED_TENENGRAD_WEIGHT },
    responsePath, method .. " analysis")
  if not ok then
    local cleanupOk, cleaned = LrTasks.pcall(FocusMask.cleanup, responsePath)
    if cleanupOk and cleaned then removeSessionResource(session, responsePath) end
    error(tostring(output))
  end
  session.analysisMaps[key] = responsePath
  local metrics = processorMetrics(output)
  Log.logInfo("FocusMask", string.format(
    "Analysis method=%s quality=%s dimensions=%dx%d image_load=%ss preprocessing=%ss laplacian=%ss tenengrad=%ss combined=%ss multi_fine=%ss multi_coarse=%ss multi_normalization=%ss multi_response=%ss fine_p995=%s fine_mean=%s fine_max=%s coarse_p995=%s coarse_mean=%s coarse_max=%s subtraction_coefficient=%s final_mean=%s final_max=%s final_p995=%s response_save=%ss analysis_total=%ss",
    method, quality, width, height, metrics.image_load_seconds or "n/a",
    metrics.preprocessing_seconds or "n/a", metrics.laplacian_seconds or "n/a",
    metrics.tenengrad_seconds or "n/a",
    metrics.combined_response_seconds or "n/a",
    metrics.multiscale_fine_seconds or "n/a",
    metrics.multiscale_coarse_seconds or "n/a",
    metrics.multiscale_normalization_seconds or "n/a",
    metrics.multiscale_response_seconds or "n/a",
    metrics.fine_response_p995 or "n/a",
    metrics.fine_normalized_mean or "n/a",
    metrics.fine_normalized_max or "n/a",
    metrics.coarse_response_p995 or "n/a",
    metrics.coarse_normalized_mean or "n/a",
    metrics.coarse_normalized_max or "n/a",
    metrics.subtraction_coefficient or "n/a",
    metrics.final_response_mean or "n/a",
    metrics.final_response_max or "n/a",
    metrics.final_response_p995 or "n/a",
    metrics.response_save_seconds or "n/a",
    metrics.analysis_total_seconds or "n/a"))
  return responsePath
end

local function generateMask(session, quality, method, responsePath,
    width, height, sensitivity)
  local key = responseCacheKey(session, method, width, height) .. "-s" .. tostring(sensitivity)
  local cachedPath = session.masks[key]
  if cachedPath and LrFileUtils.exists(cachedPath) then return cachedPath end

  local maskPath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-mask-" .. key .. ".png")
  addSessionResource(session, maskPath)
  local ok, output = LrTasks.pcall(runOpenCvProcessor, session,
    -- Store the opacity-independent mask alpha. User opacity is applied only
    -- by composite_variants, so this mask remains reusable across values.
    { "render", responsePath, maskPath, quality, method, sensitivity, 1.0 },
    maskPath, "mask generation")
  if not ok then
    local cleanupOk, cleaned = LrTasks.pcall(FocusMask.cleanup, maskPath)
    if cleanupOk and cleaned then removeSessionResource(session, maskPath) end
    error(tostring(output))
  end
  session.masks[key] = maskPath
  local metrics = processorMetrics(output)
  Log.logInfo(string.format(
    "Mask method=%s quality=%s dimensions=%dx%d sensitivity=%d response_p995=%s noise_floor=%s peak=%s threshold=%s coverage=%s response_load=%ss mask_generation=%ss png_output=%ss",
    method, quality, width, height, sensitivity, metrics.response_p995 or "n/a",
    metrics.noise_floor or "n/a", metrics.peak or "n/a",
    metrics.threshold or "n/a", metrics.coverage or "n/a",
    metrics.response_map_load_seconds or "n/a",
    metrics.mask_generation_seconds or "n/a", metrics.png_output_seconds or "n/a"))
  return maskPath
end

local function generateComposite(session, quality, method, imagePath, alphaPath,
    width, height, sensitivity, opacityPercent)
  local key = responseCacheKey(session, method, width, height) .. "-s"
    .. tostring(sensitivity) .. "-o" .. tostring(opacityPercent)
  local cachedPath = session.composites[key]
  if cachedPath then
    local cacheValid = true
    for _, colorName in ipairs(OVERLAY_COLOR_NAMES) do
      if not cachedPath[colorName] or not LrFileUtils.exists(cachedPath[colorName]) then
        cacheValid = false
        break
      end
    end
    if cacheValid then return cachedPath end
  end

  -- Generate all palette variants together so later color changes only switch
  -- the displayed path and never reload an image or invoke the processor.
  local compositePaths, outputPaths = {}, {}
  local arguments = { "composite", imagePath, alphaPath, quality,
    opacityPercent / 100 }
  for _, colorName in ipairs(OVERLAY_COLOR_NAMES) do
    local colorKey = string.lower(colorName)
    local outputPath = LrPathUtils.child(session.tempPath,
      "focusmask-" .. session.id .. "-composite-" .. key .. "-" .. colorKey .. ".png")
    compositePaths[colorName] = outputPath
    outputPaths[#outputPaths + 1] = outputPath
    arguments[#arguments + 1] = outputPath
    addSessionResource(session, outputPath)
  end

  local ok, output = LrTasks.pcall(runOpenCvProcessor, session,
    arguments, outputPaths, "color compositing")
  if not ok then
    for _, outputPath in pairs(compositePaths) do
      local cleanupOk, cleaned = LrTasks.pcall(FocusMask.cleanup, outputPath)
      if cleanupOk and cleaned then removeSessionResource(session, outputPath) end
    end
    error(tostring(output))
  end
  session.composites[key] = compositePaths
  local metrics = processorMetrics(output)
  Log.logInfo(string.format(
    "Composite variants method=%s quality=%s dimensions=%dx%d sensitivity=%d opacity=%d%% colors=%d image_load=%ss compositing=%ss png_output_total=%ss",
    method, quality, width, height, sensitivity,
    opacityPercent,
    #OVERLAY_COLOR_NAMES,
    metrics.image_load_seconds or "n/a", metrics.compositing_seconds or "n/a",
    metrics.png_output_seconds or "n/a"))
  return compositePaths
end

local function getQualityMask(session, quality, method, sensitivity, opacityPercent)
  local imagePath, width, height = getQualityImage(session, quality)
  local responsePath = analyzeQuality(session, quality, method,
    imagePath, width, height)
  local maskPath = generateMask(session, quality, method, responsePath,
    width, height, sensitivity)
  local compositePaths = generateComposite(session, quality, method,
    imagePath, maskPath, width, height, sensitivity, opacityPercent)
  return imagePath, width, height, maskPath, compositePaths
end

local function formatDimensions(width, height)
  return string.format("%d x %d pixels", width, height)
end

--[[----------------------------------------------------------------------------
  public boolean success, string errorText
  showDialog(table photo)

  Export one full-resolution source, show Standard/High/Max views derived from
  that source, and clean every session file after the modal closes.
------------------------------------------------------------------------------]]
function FocusMask.showDialog(photo)
  if not photo then
    return false, "A Lightroom photo object is required"
  end

  local session
  local dialogOk, dialogError = LrTasks.pcall(function()
    local pluginPrefs = LrPrefs.prefsForPlugin(nil)
    local configuredDefaults = configuredDialogDefaults(pluginPrefs)
    local dialogSettings = initialDialogSettings(pluginPrefs, configuredDefaults)
    local sourcePath, sourceWidth, sourceHeight, exportError =
      FocusMask.exportPhoto(photo)
    if not sourcePath then
      error(exportError or "Unable to export the photograph")
    end

    session = { resources = { sourcePath }, activeWorkers = 0, closing = false }
    session.id = LrUUID.generateUUID()
    session.tempPath = LrPathUtils.getStandardFilePath("temp")
    session.sourcePath = sourcePath
    session.photo = photo
    session.sourceExportId = LrPathUtils.removeExtension(LrPathUtils.leafName(sourcePath))
    session.sourceWidth = sourceWidth
    session.sourceHeight = sourceHeight
    session.imageAreaWidth, session.imageAreaHeight = calculateImageArea(
      sourceWidth, sourceHeight)
    session.derivedImages = {}
    session.analysisMaps = {}
    session.masks = {}
    session.composites = {}
    session.markerCompositeCache = {}
    session.markerJobs = {}
    session.markerGeometryPrepared = false
    session.markerGeometryReady = false
    session.markerGeometryAvailable = false
    session.displayWidth, session.displayHeight = fitWithin(
      sourceWidth, sourceHeight, session.imageAreaWidth, session.imageAreaHeight)
    session.normalWidth, session.normalHeight = qualityDimensions(session, "Normal")

    local initialQuality = dialogSettings.quality
    local initialPath, initialWidth, initialHeight
    local initialStatus = ""
    local initialOk, firstPath, firstWidth, firstHeight = LrTasks.pcall(
      getQualityImage, session, initialQuality)
    if initialOk then
      initialPath, initialWidth, initialHeight =
        firstPath, firstWidth, firstHeight
    else
      initialQuality = "Max"
      initialPath, initialWidth, initialHeight =
        session.sourcePath, sourceWidth, sourceHeight
      initialStatus = "Standard could not be generated: " .. tostring(firstPath)
    end

    LrFunctionContext.callWithContext("FocusMask", function(context)
      local properties = LrBinding.makePropertyTable(context)
      properties.quality = initialQuality
      properties.qualityEnabled = false
      properties.method = "Laplacian"
      properties.methodEnabled = false
      properties.color = dialogSettings.color
      properties.colorEnabled = false
      properties.opacityStep = opacityStepFromPercent(dialogSettings.opacity)
      properties.opacityEnabled = false
      properties.sensitivity = dialogSettings.sensitivity
      properties.sensitivityEnabled = false
      properties.showMask = true
      properties.showFocusPoints = dialogSettings.showFocusPoints
      properties.showFocusPointsEnabled = false
      properties.resetEnabled = false
      properties.showFocusPointsTooltip =
        "No usable AF information is available for this photo."
      -- Keep valid paths until the first mask and composite have been built.
      properties.maskPath = initialPath
      properties.compositePath = initialPath
      properties.compositePaths = nil
      properties.busy = true
      properties.imagePath = initialPath
      properties.displayPath = initialPath
      properties.dimensionsText = formatDimensions(initialWidth, initialHeight)
      properties.selectionInfoText = "Laplacian | " .. properties.dimensionsText
      properties.statusText = initialStatus ~= "" and initialStatus or
        "Analyzing Laplacian and generating mask..."

      local displayedQuality = initialQuality
      local displayedMethod = properties.method
      local displayedSensitivity = properties.sensitivity
      local displayedOpacity = dialogSettings.opacity
      local displayedWidth = initialWidth
      local displayedHeight = initialHeight
      local changing = false
      local resetting = false
      local sensitivityChangeToken = 0

      session.markerStatusText = ""

      local function getBaseImagePath()
        if properties.showMask and properties.compositePaths then
          local maskComposite = properties.compositePaths[properties.color]
          if maskComposite then return maskComposite end
        end
        return properties.imagePath
      end

      local function refreshDisplayedImage()
        local baseImagePath = getBaseImagePath()
        if not baseImagePath then return end

        if not properties.showFocusPoints then
          properties.displayPath = baseImagePath
          return
        end

        if not session.markerGeometryReady or not session.markerGeometryAvailable then
          properties.displayPath = baseImagePath
          return
        end

        local cachedPath = session.markerCompositeCache[baseImagePath]
        if cachedPath and LrFileUtils.exists(cachedPath) then
          properties.displayPath = cachedPath
          return
        end

        -- Show the current unmarked image while metadata or marker rendering
        -- runs. The previous quality's composite is never left on screen.
        properties.displayPath = baseImagePath
        if session.markerJobs[baseImagePath] then return end

        session.markerJobs[baseImagePath] = true
        session.activeWorkers = session.activeWorkers + 1
        local jobWidth, jobHeight = displayedWidth, displayedHeight
        LrTasks.startAsyncTask(function()
          local workerOk, compositePath, overlayPath = LrTasks.pcall(
            renderMarkerComposite, session, baseImagePath, jobWidth, jobHeight)
          session.markerJobs[baseImagePath] = nil

          local updateOk, updateError = LrTasks.pcall(function()
            if not session.closing then
              if workerOk then
                session.markerCompositeCache[baseImagePath] = compositePath
                session.markerOverlayCache = session.markerOverlayCache or {}
                session.markerOverlayCache[baseImagePath] = overlayPath
                if properties.showFocusPoints
                    and getBaseImagePath() == baseImagePath then
                  properties.displayPath = compositePath
                end
                session.markerStatusText = session.markerAlignmentWarning
                  and "Focus points may not align with Upright/perspective transforms."
                  or ""
                properties.statusText = session.markerStatusText
              else
                if properties.showFocusPoints
                    and getBaseImagePath() == baseImagePath then
                  properties.showFocusPoints = false
                  properties.displayPath = baseImagePath
                  properties.statusText = tostring(compositePath)
                  Log.logWarn("FocusMask", properties.statusText)
                end
              end
            end
          end)
          if not updateOk then
            Log.logError("FocusMask", "Unable to refresh AF marker display: " ..
              tostring(updateError))
          end
          session.activeWorkers = session.activeWorkers - 1
        end)
      end

      local function updateEnabled(enabled)
        properties.qualityEnabled = enabled
        properties.methodEnabled = enabled
        properties.colorEnabled = enabled
        properties.opacityEnabled = enabled
        properties.sensitivityEnabled = enabled
        properties.resetEnabled = enabled
        properties.busy = not enabled
      end

      local function startUpdate(requestedQuality, requestedMethod, requestedSensitivity)
        if session.closing then return end
        if changing then
          properties.quality = displayedQuality
          properties.method = displayedMethod
          properties.sensitivity = displayedSensitivity
          return
        end
        if requestedQuality == displayedQuality and requestedMethod == displayedMethod
            and requestedSensitivity == displayedSensitivity then return end

        changing = true
        updateEnabled(false)
        properties.statusText = "Analyzing " .. requestedMethod .. "..."
        session.activeWorkers = session.activeWorkers + 1
        LrTasks.startAsyncTask(function()
          local workerOk, resultPath, resultWidth, resultHeight, resultMask,
              resultComposites =
            LrTasks.pcall(getQualityMask, session, requestedQuality, requestedMethod,
              requestedSensitivity, opacityPercentFromStep(properties.opacityStep))
          local updateOk, updateError = LrTasks.pcall(function()
            if not session.closing then
              if workerOk then
                displayedQuality = requestedQuality
                displayedMethod = requestedMethod
                displayedSensitivity = requestedSensitivity
                displayedOpacity = opacityPercentFromStep(properties.opacityStep)
                properties.imagePath = resultPath
                properties.maskPath = resultMask
                properties.compositePaths = resultComposites
                properties.compositePath = resultComposites[properties.color]
                displayedWidth, displayedHeight = resultWidth, resultHeight
                properties.dimensionsText =
                  formatDimensions(resultWidth, resultHeight)
                properties.selectionInfoText = requestedMethod .. " | "
                  .. properties.dimensionsText
                properties.statusText = session.markerStatusText or ""
                refreshDisplayedImage()
              else
                properties.quality = displayedQuality
                properties.method = displayedMethod
                properties.sensitivity = displayedSensitivity
                properties.opacityStep = opacityStepFromPercent(displayedOpacity)
                properties.statusText = requestedMethod .. " update failed: "
                  .. tostring(resultPath)
                Log.logWarn("FocusMask", properties.statusText)
              end
              updateEnabled(true)
            end
          end)
          if not updateOk then
            Log.logError("FocusMask", "Unable to update quality view: " ..
              tostring(updateError))
          end

          changing = false
          session.activeWorkers = session.activeWorkers - 1
        end)
      end

      local function scheduleSensitivityUpdate()
        sensitivityChangeToken = sensitivityChangeToken + 1
        local token = sensitivityChangeToken
        LrTasks.startAsyncTask(function()
          LrTasks.sleep(SENSITIVITY_IDLE_DELAY)
          if session.closing or resetting or token ~= sensitivityChangeToken then
            return
          end
          startUpdate(properties.quality, properties.method,
            properties.sensitivity)
        end)
      end

      local opacityChangeToken = 0
      local function scheduleOpacityUpdate()
        opacityChangeToken = opacityChangeToken + 1
        local token = opacityChangeToken
        LrTasks.startAsyncTask(function()
          LrTasks.sleep(OPACITY_IDLE_DELAY)
          if session.closing or resetting or token ~= opacityChangeToken then
            return
          end
          while changing and not session.closing
              and token == opacityChangeToken do
            LrTasks.sleep(0.1)
          end
          if session.closing or resetting or token ~= opacityChangeToken then return end
          local requestedOpacity = opacityPercentFromStep(properties.opacityStep)
          if requestedOpacity == displayedOpacity then return end

          changing = true
          updateEnabled(false)
          properties.statusText = "Compositing Focus Mask..."
          session.activeWorkers = session.activeWorkers + 1
          LrTasks.startAsyncTask(function()
            local workerOk, compositePaths = LrTasks.pcall(generateComposite,
              session, displayedQuality, displayedMethod, properties.imagePath,
              properties.maskPath, displayedWidth, displayedHeight,
              displayedSensitivity, requestedOpacity)
            local updateOk, updateError = LrTasks.pcall(function()
              if not session.closing then
                if workerOk then
                  displayedOpacity = requestedOpacity
                  properties.compositePaths = compositePaths
                  properties.compositePath = compositePaths[properties.color]
                  properties.statusText = session.markerStatusText or ""
                  refreshDisplayedImage()
                else
                  properties.opacityStep = opacityStepFromPercent(displayedOpacity)
                  properties.statusText = "Opacity update failed: " ..
                    tostring(compositePaths)
                  Log.logWarn("FocusMask", properties.statusText)
                end
                updateEnabled(true)
              end
              changing = false
            end)
            if not updateOk then
              changing = false
              Log.logError("FocusMask", "Unable to update mask opacity: " ..
                tostring(updateError))
            end
            session.activeWorkers = session.activeWorkers - 1
          end)
        end)
      end

      properties:addObserver("quality", function()
        if resetting then return end
        sensitivityChangeToken = sensitivityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
      end)
      properties:addObserver("method", function()
        if resetting then return end
        sensitivityChangeToken = sensitivityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
      end)
      properties:addObserver("sensitivity", function()
        if resetting then return end
        local sensitivity = tonumber(properties.sensitivity)
        if not sensitivity or sensitivity < LAP_SENSITIVITY_MIN
            or sensitivity > LAP_SENSITIVITY_MAX
            or sensitivity ~= math.floor(sensitivity) then
          properties.sensitivity = displayedSensitivity
          return
        end
        scheduleSensitivityUpdate()
      end)
      properties:addObserver("showMask", function()
        if resetting then return end
        properties.compositePath = properties.compositePaths
          and properties.compositePaths[properties.color] or nil
        refreshDisplayedImage()
      end)
      properties:addObserver("showFocusPoints", function()
        if resetting then return end
        refreshDisplayedImage()
      end)
      properties:addObserver("color", function()
        if resetting then return end
        -- All colored composites for this mask are already cached on disk.
        -- Selecting another color only switches the displayed image path.
        if properties.compositePaths then
          properties.compositePath = properties.compositePaths[properties.color]
        end
        refreshDisplayedImage()
      end)
      properties:addObserver("opacityStep", function()
        if resetting then return end
        local step = tonumber(properties.opacityStep)
        if not step or step < 0 or step > 18 or step ~= math.floor(step) then
          properties.opacityStep = opacityStepFromPercent(displayedOpacity)
          return
        end
        scheduleOpacityUpdate()
      end)

      local function resetToDefault()
        if resetting or not properties.resetEnabled or session.closing then return end
        clearRetainedSettings(pluginPrefs)
        resetting = true
        properties.quality = configuredDefaults.quality
        properties.sensitivity = configuredDefaults.sensitivity
        properties.opacityStep = opacityStepFromPercent(
          MASK_OPACITY_DEFAULT_PERCENT)
        properties.color = configuredDefaults.color
        properties.showMask = true
        properties.showFocusPoints = false
        resetting = false

        properties.compositePath = properties.compositePaths
          and properties.compositePaths[properties.color] or nil
        refreshDisplayedImage()
        opacityChangeToken = opacityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
        scheduleOpacityUpdate()
      end

      -- Prepare the catalog photo's AF geometry independently from the image
      -- analysis. The checkbox remains disabled until availability is known.
      session.activeWorkers = session.activeWorkers + 1
      LrTasks.startAsyncTask(function()
        local geometryOk, geometryOrError = LrTasks.pcall(
          prepareMarkerGeometry, session, photo)
        local updateOk, updateError = LrTasks.pcall(function()
          if not session.closing then
            session.markerGeometryReady = true
            if geometryOk and geometryHasVisibleMarkers(geometryOrError) then
              session.markerGeometryAvailable = true
              properties.showFocusPointsEnabled = true
              properties.showFocusPointsTooltip =
                "Show the same AF focus points and detected areas displayed in the Focus Points Viewer."
              session.markerStatusText = session.markerAlignmentWarning
                and "Focus points may not align with Upright/perspective transforms."
                or ""
            elseif geometryOk then
              session.markerGeometryAvailable = false
              properties.showFocusPointsEnabled = false
              session.markerStatusText = "No visible AF markers are available for this photograph."
            else
              session.markerGeometryAvailable = false
              properties.showFocusPointsEnabled = false
              session.markerStatusText = "Focus points unavailable: " ..
                tostring(geometryOrError)
              Log.logWarn("FocusMask", session.markerStatusText)
            end
            properties.statusText = session.markerStatusText
            refreshDisplayedImage()
          end
        end)
        if not updateOk then
          Log.logError("FocusMask", "Unable to update AF marker availability: " ..
            tostring(updateError))
        end
        session.activeWorkers = session.activeWorkers - 1
      end)

      -- Initial processing begins after the modal's controls are constructed.
      session.activeWorkers = session.activeWorkers + 1
      LrTasks.startAsyncTask(function()
        local workerOk, resultPath, resultWidth, resultHeight, resultMask,
            resultComposites =
          LrTasks.pcall(getQualityMask, session, initialQuality,
            displayedMethod, displayedSensitivity, displayedOpacity)
        local updateOk, updateError = LrTasks.pcall(function()
          if not session.closing then
            if workerOk then
              properties.imagePath = resultPath
              properties.maskPath = resultMask
              properties.compositePaths = resultComposites
              properties.compositePath = resultComposites[properties.color]
              displayedWidth, displayedHeight = resultWidth, resultHeight
              properties.dimensionsText = formatDimensions(resultWidth, resultHeight)
              properties.selectionInfoText = displayedMethod .. " | "
                .. properties.dimensionsText
              properties.statusText = session.markerStatusText or ""
              refreshDisplayedImage()
            else
              properties.statusText = "Sharpness analysis failed: " .. tostring(resultPath)
              Log.logWarn("FocusMask", properties.statusText)
            end
            updateEnabled(true)
          end
        end)
        if not updateOk then
          Log.logError("FocusMask", "Unable to update initial mask: " .. tostring(updateError))
        end
        session.activeWorkers = session.activeWorkers - 1
      end)

      local f = LrView.osFactory()
      local imageView = f:picture {
        bind_to_object = properties,
        width = session.displayWidth,
        height = session.displayHeight,
        value = LrView.bind { key = "displayPath", object = properties },
        place_horizontal = 0.5,
        place_vertical = 0.5,
      }

      local methodControl = f:row {
        fill_horizontal = 0,
        margin = 0,
        spacing = 4,
        f:static_text { title = "Method:", fill_horizontal = 0 },
        f:popup_menu {
          fill_horizontal = 0,
          bind_to_object = properties,
          value = LrView.bind { key = "method", object = properties },
          enabled = LrView.bind { key = "methodEnabled", object = properties },
          items = {
            { title = "Laplacian", value = "Laplacian" },
            { title = "Tenengrad", value = "Tenengrad" },
            { title = "Multi-scale Tenengrad", value = "Multi-scale Tenengrad" },
            { title = "Combined", value = "Combined" },
          },
          width = 190,
        },
      }
      local qualityControl = f:row {
        fill_horizontal = 0,
        margin = 0,
        spacing = 4,
        f:static_text {
          title = "Quality:",
          tooltip = "Select the resolution used to generate the Focus Mask. Higher quality provides more detail but requires more processing time.",
          fill_horizontal = 0,
        },
        f:popup_menu {
          fill_horizontal = 0,
          bind_to_object = properties,
          tooltip = "Select the resolution used to generate the Focus Mask. Higher quality provides more detail but requires more processing time.",
          value = LrView.bind { key = "quality", object = properties },
          enabled = LrView.bind { key = "qualityEnabled", object = properties },
          items = {
            { title = "Standard", value = "Normal" },
            { title = "High", value = "High" },
            { title = "Max", value = "Max" },
          },
        },
      }
      local sensitivityControl = f:row {
        fill_horizontal = 0,
        margin = 0,
        spacing = 4,
        f:static_text {
          title = "Sensitivity:",
          tooltip = "Adjust how much image detail is highlighted. Higher values include more areas; lower values highlight only stronger sharpness responses.",
          fill_horizontal = 0,
        },
        f:slider {
          fill_horizontal = 0,
          bind_to_object = properties,
          tooltip = "Adjust how much image detail is highlighted. Higher values include more areas; lower values highlight only stronger sharpness responses.",
          value = LrView.bind { key = "sensitivity", object = properties },
          min = LAP_SENSITIVITY_MIN,
          max = LAP_SENSITIVITY_MAX,
          integral = true,
          width = 100,
          enabled = LrView.bind {
            key = "sensitivityEnabled", object = properties,
          },
        },
        f:static_text {
          bind_to_object = properties,
          title = LrView.bind {
            key = "sensitivity",
            object = properties,
            transform = function(value) return tostring(value) end,
          },
          tooltip = "Adjust how much image detail is highlighted. Higher values include more areas; lower values highlight only stronger sharpness responses.",
          width = 22,
          alignment = "center",
          fill_horizontal = 0,
        },
      }
      local showMaskControl = f:checkbox {
        title = "Show Mask",
        tooltip = "Show or hide the Focus Mask overlay.",
        fill_horizontal = 0,
        bind_to_object = properties,
        value = LrView.bind { key = "showMask", object = properties },
      }
      local showFocusPointsControl = f:checkbox {
        title = "Show Focus Points",
        tooltip = LrView.bind {
          key = "showFocusPointsTooltip", object = properties,
        },
        fill_horizontal = 0,
        bind_to_object = properties,
        value = LrView.bind { key = "showFocusPoints", object = properties },
        enabled = LrView.bind {
          key = "showFocusPointsEnabled", object = properties,
        },
      }
      local colorControl = f:row {
        fill_horizontal = 0,
        margin = 0,
        spacing = 4,
        f:static_text {
          title = "Color:",
          tooltip = "Select the color used for the Focus Mask overlay.",
          fill_horizontal = 0,
        },
        f:popup_menu {
          fill_horizontal = 0,
          bind_to_object = properties,
          tooltip = "Select the color used for the Focus Mask overlay.",
          value = LrView.bind { key = "color", object = properties },
          enabled = LrView.bind { key = "colorEnabled", object = properties },
          items = {
            { title = "Green", value = "Green" },
            { title = "Red", value = "Red" },
            { title = "Yellow", value = "Yellow" },
            { title = "Cyan", value = "Cyan" },
            { title = "Magenta", value = "Magenta" },
            { title = "White", value = "White" },
          },
        },
      }
      local opacityControl = f:row {
        fill_horizontal = 0,
        margin = 0,
        spacing = 4,
        f:static_text {
          title = "Opacity:",
          tooltip = "Adjust the transparency of the Focus Mask overlay.",
          fill_horizontal = 0,
        },
        f:slider {
          fill_horizontal = 0,
          bind_to_object = properties,
          tooltip = "Adjust the transparency of the Focus Mask overlay.",
          value = LrView.bind { key = "opacityStep", object = properties },
          min = 0,
          max = (MASK_OPACITY_MAX_PERCENT - MASK_OPACITY_MIN_PERCENT)
            / MASK_OPACITY_STEP_PERCENT,
          integral = true,
          width = 100,
          enabled = LrView.bind { key = "opacityEnabled", object = properties },
        },
        f:static_text {
          bind_to_object = properties,
          title = LrView.bind {
            key = "opacityStep",
            object = properties,
            transform = function(step)
              return tostring(opacityPercentFromStep(step)) .. "%"
            end,
          },
          tooltip = "Adjust the transparency of the Focus Mask overlay.",
          width = 36,
          alignment = "center",
          fill_horizontal = 0,
        },
      }
      local selectionInfo = f:static_text {
        bind_to_object = properties,
        title = LrView.bind { key = "selectionInfoText", object = properties },
        width = 190,
        fill_horizontal = 0,
        truncation = "middle",
      }
      local statusInfo = f:static_text {
        bind_to_object = properties,
        title = LrView.bind { key = "statusText", object = properties },
--      width = 200,
        fill_horizontal = 0,
        truncation = "tail",
        text_color = LrColor("red"),
      }
      local resetButton = f:push_button {
        title = "Reset to Default",
        enabled = LrView.bind { key = "resetEnabled", object = properties },
        action = resetToDefault,
      }
      local controlBar
      local controlSpacing = 8
      local groupSpacing = 20
      controlBar = f:row {
        fill_horizontal = 1,
        margin = 0,
        spacing = 0,
        -- Method remains constructed above so the control can be restored
        -- without rebuilding it, but is intentionally hidden for now.
        qualityControl,
        f:spacer { width = controlSpacing },
        sensitivityControl,
        f:spacer { width = groupSpacing },
        showMaskControl,
        f:spacer { width = controlSpacing },
        colorControl,
        f:spacer { width = controlSpacing },
        opacityControl,
        f:spacer { width = groupSpacing },
        showFocusPointsControl,
        f:spacer { width = groupSpacing },
        resetButton,
        f:spacer { width = controlSpacing },
        statusInfo,
      }

      local imageArea = f:view {
        width = session.imageAreaWidth,
        height = session.imageAreaHeight,
        imageView,
      }
      LrDialogs.presentModalDialog {
        title = "Focus Mask",
        resizable = false,
        contents = f:column {
          imageArea,
        },
        accessoryView = controlBar,
        actionVerb = "Close",
        cancelVerb = "< exclude >",
      }
      retainDialogSettings(pluginPrefs, properties)
    end)

  end)

  if session then
    session.closing = true
    while session.activeWorkers > 0 do LrTasks.sleep(0.05) end
  end

  local cleanupOk, cleanupError = true, nil
  if session then
    cleanupOk, cleanupError = cleanupSession(session)
  end

  local errorText
  if not dialogOk then errorText = tostring(dialogError) end
  if not cleanupOk then
    errorText = (errorText and (errorText .. "\n") or "")
      .. "Temporary-file cleanup error: " .. tostring(cleanupError)
  end
  if errorText then
    Log.logError("FocusMask", errorText)
    LrDialogs.message("Focus Mask", errorText)
    return false, errorText
  end
  return true
end

return FocusMask
