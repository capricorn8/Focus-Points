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
local DefaultPointRenderer = require 'DefaultPointRenderer'
local FocusPointPrefs = require 'FocusPointPrefs'
local FocusPointDialog = require 'FocusPointDialog'
local WindowSizeControl = require 'WindowSizeControl'
local PlatformUtils = require 'PlatformUtils'

-- Keep the manual sensitivity range and overlay opacity in sync with
-- FocusMaskLab's sensitivity.py and mask.py reference behavior.
local LAP_SENSITIVITY_MIN = 1
local LAP_SENSITIVITY_MAX = 10
local MASK_OPACITY_MIN_PERCENT = FocusPointPrefs.focusMaskOpacityMin
local MASK_OPACITY_MAX_PERCENT = FocusPointPrefs.focusMaskOpacityMax
local MASK_OPACITY_STEP_PERCENT = FocusPointPrefs.focusMaskOpacityStep
-- LrView sliders report value changes but expose no interaction-ended event.
-- Coalesce drag updates until the value has been idle for this interval.
local PROGRESS_DELAY = 0.30
local PROCESS_CAPTION = {
  export = "Exporting image…",
  resize = "Preparing image…",
  analyze = "Analyzing image sharpness…",
  render = "Generating focus mask…",
  composite = "Applying focus mask…",
  ["render-markers"] = "Drawing focus points…",
}
local SIZE_IDLE_DELAY = 0.75
local SENSITIVITY_IDLE_DELAY = 0.45
local OPACITY_IDLE_DELAY = 0.9
-- FocusMaskLab's default Combined weights. These are internal settings and
-- form part of the Combined response-map cache identity.
local COMBINED_LAPLACIAN_WEIGHT = 0.5
local COMBINED_TENENGRAD_WEIGHT = 0.5
local RETAINED_QUALITY_PREF = "focusMaskRetainedQuality"
local RETAINED_SENSITIVITY_PREF = "focusMaskRetainedSensitivity"
local RETAINED_SHOW_FOCUS_POINTS_PREF = "focusMaskRetainedShowFocusPoints"
local RETAINED_OPACITY_PREF = "focusMaskRetainedOpacity"

local NBSP = "\194\160"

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

-- One working color for the viewer and all mask windows opened from it.
-- Only the Plugin Manager edits the default. Persist overrides only when requested.
function FocusMask.newColorState(context, prefs)
  local state = LrBinding.makePropertyTable(context)
  local function defaultColor()
    return string.lower(colorFromPreference(prefs.focusMaskColor) or "Green")
  end
  local retained = prefs.focusMaskRetainDialogChanges and colorFromPreference(prefs.focusMaskRetainedColor)
  state.color = retained and string.lower(retained) or defaultColor()
  local function remember()
    if prefs.focusMaskRetainDialogChanges then
      if prefs.focusMaskRetainedColor ~= state.color then prefs.focusMaskRetainedColor = state.color end
    end
  end
  local function defaultChanged()
    if not prefs.focusMaskRetainDialogChanges or not prefs.focusMaskRetainedColor then
      state.color = defaultColor()
    end
  end
  state:addObserver("color", remember)
  prefs:addObserver("focusMaskColor", defaultChanged)
  prefs:addObserver("focusMaskRetainDialogChanges", remember)
  context:addCleanupHandler(function()
    prefs:removeObserver("focusMaskColor", defaultChanged)
    prefs:removeObserver("focusMaskRetainDialogChanges", remember)
  end)
  return state
end

local function configuredDialogDefaults(prefs)
  FocusPointPrefs.InitializePrefs(prefs)
  return {
    quality = qualityFromPreference(prefs.focusMaskQuality),
    sensitivity = prefs.focusMaskSensitivity,
    color = colorFromPreference(prefs.focusMaskColor) or "Green",
    opacity = prefs.focusMaskOpacity,
    showFocusPoints = prefs.focusMaskShowFocusPoints,
  }
end

local function initialDialogSettings(prefs, configuredDefaults)
  local settings = {
    quality = configuredDefaults.quality,
    sensitivity = configuredDefaults.sensitivity,
    opacity = configuredDefaults.opacity,
    showFocusPoints = configuredDefaults.showFocusPoints,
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

    if type(prefs[RETAINED_SHOW_FOCUS_POINTS_PREF]) == "boolean" then
      settings.showFocusPoints = prefs[RETAINED_SHOW_FOCUS_POINTS_PREF]
    end
    settings.opacity = FocusPointPrefs.validFocusMaskOpacity(prefs[RETAINED_OPACITY_PREF])
      or configuredDefaults.opacity
  end

  return settings
end

-- Publish the dialog-only settings together, without yielding or rewriting
-- unchanged preferences on each slider step. No session table escapes.
local function retainDialogSettings(prefs, settings)
  if not prefs.focusMaskRetainDialogChanges then return end
  local function store(key, value)
    if prefs[key] ~= value then prefs[key] = value end
  end
  store(RETAINED_QUALITY_PREF, settings.quality)
  store(RETAINED_SENSITIVITY_PREF, settings.sensitivity)
  store(RETAINED_SHOW_FOCUS_POINTS_PREF, settings.showFocusPoints)
  store(RETAINED_OPACITY_PREF, opacityPercentFromStep(settings.opacityStep))
end

local function createSession(photo)
  return {
    id = LrUUID.generateUUID(), photo = photo,
    tempPath = LrPathUtils.getStandardFilePath("temp"),
    resources = {}, activeWorkers = 0, closing = false,
    displayImages = {}, derivedImages = {}, analysisMaps = {}, masks = {}, composites = {},
    markerCompositeCache = {}, markerJobs = {},
    markerGeometryPrepared = false, markerGeometryReady = false,
    markerGeometryAvailable = false,
  }
end

-- M3.1: flush each checkpoint because a host exit bypasses normal log cleanup.
-- Enabled only for interactive updates in DEBUG/FULL sessions.
local function traceUpdate(session, event)
  if not session.traceUpdates then return end
  Log.logDebug("FocusMask", string.format("M3.1 %s workers=%d %s",
    session.id, session.activeWorkers, event))
  Log.flush()
end

local function requestClose(session)
  -- Also invalidates both debounce timers, which check closing before UI access.
  session.closing = true
  session.onProcess = nil
  traceUpdate(session, "closing")
  session.traceUpdates = false
end

-- Reserve ownership before posting so close cannot race a queued worker.
-- The floating window owns the context until blockTask returns.
local function runWorker(session, work, runInline)
  if session.closing then return end
  session.activeWorkers = session.activeWorkers + 1
  local function execute()
    local ok, err = LrTasks.pcall(function()
      if not session.closing then work() end
    end)
    session.activeWorkers = session.activeWorkers - 1
    if not ok then error(err) end
  end
  if runInline then return execute() end
  -- Observers can post work outside a yieldable Lightroom task.
  local protect = LrTasks.canYield() and LrTasks.pcall or pcall
  local posted, err = protect(LrTasks.startAsyncTask, execute)
  if not posted then
    session.activeWorkers = session.activeWorkers - 1
    error(err)
  end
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

local function readJpegDimensionsWithExifTool(fileName, session)
  local tempPath = session and session.tempPath or LrPathUtils.getStandardFilePath("temp")
  local outputFileName = LrPathUtils.child(tempPath,
    "focusmask-dimensions-" .. LrUUID.generateUUID() .. ".txt")
  if session then addSessionResource(session, outputFileName) end
  local exifTool, reason = PlatformUtils.getExifToolPath()
  if not exifTool then error(reason) end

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
    if session and session.closing then return end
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
  if session then removeSessionResource(session, outputFileName) end
  if not ok then error(width) end
  return width, height
end

--[[----------------------------------------------------------------------------
  private number width, number height
  readJpegDimensions(string fileName, table session)

  Read the JPEG frame dimensions from its Start Of Frame segment without
  loading the full-resolution image into memory.
------------------------------------------------------------------------------]]
local function readJpegDimensions(fileName, session)
  local file, openError = io.open(fileName, "rb")
  if not file then
    -- Lua 5.1's io.open may not accept UTF-8 paths on Windows. The plugin's
    -- bundled ExifTool is the path-safe fallback for JPEG dimensions.
    return readJpegDimensionsWithExifTool(fileName, session)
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
  exportPhoto(table photo, optional table session, optional number longEdge)

  Export one JPEG with explicit output sharpening. Only the integrated
  viewer supplies a long-edge limit. The standalone export stays full size.
  Returns fileName, width, height on success. The session owns the JPEG.
  Standalone callers without a session must call cleanup() after use.
  On failure, returns nil, nil, nil, errorText and removes any partial export.
------------------------------------------------------------------------------]]
function FocusMask.exportPhoto(photo, session, longEdge)
  if not photo then
    return nil, nil, nil, "A Lightroom photo object is required"
  end

  local exportFileName
  local function removePartialExport()
    if exportFileName then
      local cleaned, cleanupError = FocusMask.cleanup(exportFileName)
      if cleaned and session then removeSessionResource(session, exportFileName) end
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

    local tempPath = session and session.tempPath or LrPathUtils.getStandardFilePath("temp")
    local uniqueSuffix = LrUUID.generateUUID()
    local outputName = "focusmask-" .. uniqueSuffix .. ".jpg"
    exportFileName = LrPathUtils.child(tempPath, outputName)
    -- Claim the path before Lightroom can create a partial or late export.
    if session then addSessionResource(session, exportFileName) end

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
    if longEdge then
      exportSettings.LR_size_doConstrain = true
      exportSettings.LR_size_resizeType = "longEdge"
      exportSettings.LR_size_maxWidth = longEdge
      exportSettings.LR_size_maxHeight = longEdge
      exportSettings.LR_size_units = "pixels"
    end

    local exportSession = LrExportSession({
      photosToExport = { photo },
      exportSettings = exportSettings,
    })
    if session and session.closing then return end
    exportSession:doExportOnCurrentTask()
    if session and session.closing then return end

    if not LrFileUtils.exists(exportFileName) then
      error("Lightroom export did not create the expected JPEG: " .. exportFileName)
    end

    local imageWidth, imageHeight = readJpegDimensions(exportFileName, session)
    return imageWidth, imageHeight
  end)

  if not ok then
    local errorText = tostring(width) .. removePartialExport()
    return nil, nil, nil, errorText
  end

  return exportFileName, width, height
end

local CONTROL_BAR_PADDING_Y = 12

local clock = import("LrDate").currentTime
local maxSize = FocusPointPrefs.focusMaskSizeMax

local function resolveDisplay(session, index, aspect)
  local display = FocusPointPrefs.getPluginWindowDisplay(index or 0, true)
  local scale = 1
  if WIN_ENV then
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

  session.referenceWidth = display and display.width or screenWidth / scale
  session.referenceHeight = display and display.height or screenHeight / scale
  session.referenceScale, session.panelAspect = scale, aspect
  Log.logDebug("FocusMask", string.format("%s reference=%d display=%dx%d",
    session.id, index or 0, screenWidth, screenHeight))
end

-- Fixed 4XL reference, independent of the selected window and its controls.
local function setAnalysisSize(session)
  local fraction = FocusPointPrefs.focusMaskSize(maxSize).scale
  local w, h = FocusPointDialog.fitPhoto(session.sourceWidth, session.sourceHeight,
    session.referenceWidth, session.referenceHeight, fraction, session.referenceScale, session.panelAspect)
  session.normalWidth = math.max(1, math.min(w, session.sourceWidth))
  session.normalHeight = math.max(1, math.min(h, session.sourceHeight))
end

local function fitWithin(imageWidth, imageHeight, maxWidth, maxHeight)
  local scale = math.min(maxWidth / imageWidth, maxHeight / imageHeight, 1)
  return math.max(1, math.floor(imageWidth * scale)),
         math.max(1, math.floor(imageHeight * scale))
end

local function setPictureSize(target, index)
  local w, h = target.predictedWidth, target.predictedHeight
  local pw, ph = FocusPointDialog.fitPhoto(w, h, target.referenceWidth, target.referenceHeight,
    FocusPointPrefs.focusMaskSize(index).scale, target.referenceScale, target.panelAspect)
  target.pictureWidth, target.pictureHeight = math.max(1, pw), math.max(1, ph)
  target.imageAreaWidth = math.max(588, target.pictureWidth)
  target.imageAreaHeight = target.pictureHeight
end

local function setDisplaySize(target)
  -- Avoid fitting the already rounded Viewer dimensions a second time.
  local w, h = target.sourceWidth, target.sourceHeight
  local pw, ph = target.pictureWidth, target.pictureHeight
  -- An exported crop can differ from the predicted aspect. Bound both axes
  -- by Standard, the smallest analysis available throughout the session.
  if pw > target.normalWidth or ph > target.normalHeight then
    target.displayWidth, target.displayHeight = fitWithin(w, h,
      math.min(pw, target.normalWidth), math.min(ph, target.normalHeight))
  elseif math.abs(w / h / target.predictedAspect - 1) < 1e-9 then
    target.displayWidth, target.displayHeight = pw, ph
  else
    target.displayWidth, target.displayHeight = fitWithin(w, h, pw, ph)
  end
end

local function qualityDimensions(session, quality)
  if quality == "Max" then
    return session.sourceWidth, session.sourceHeight
  end

  if quality == "High" then
    return math.min(session.normalWidth * 2, session.sourceWidth),
           math.min(session.normalHeight * 2, session.sourceHeight)
  end

  return session.normalWidth, session.normalHeight
end

-- Only the owner drains workers. A worker can request closure but never waits
-- for itself. Failed deletions stay in the inventory for a subsequent retry.
local function cleanupSession(session)
  requestClose(session)
  while session.activeWorkers > 0 or session.cleaning do LrTasks.sleep(0.05) end
  session.cleaning = true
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
  session.cleaning = false
  Log.logDebug("FocusMask", string.format("%s cleanup remaining=%d processorCalls=%d",
    session.id, #session.resources, session.calls or 0))
  return #errors == 0, table.concat(errors, "\n")
end

local function shellQuote(value)
  if WIN_ENV then
    return '"' .. string.gsub(value, '"', '""') .. '"'
  end
  return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

local function runOpenCvProcessor(session, arguments, expectedOutput, operation)
  local available, unavailableReason, processor =
    PlatformUtils.getFocusMaskAvailability()
  if available ~= true then
    error(unavailableReason or "Unable to determine platform compatibility.")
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
  if processor.kind == "bundled" then
    if WIN_ENV then
      command = string.format('""%s" %s 1> "%s" 2> "%s""',
        processor.path, quotedArguments(), stdoutPath, stderrPath)
    else
      command = string.format("%s %s 1> %s 2> %s",
        shellQuote(processor.path), quotedArguments(), shellQuote(stdoutPath),
        shellQuote(stderrPath))
    end
  elseif WIN_ENV then
    command = string.format(
      '""python" "%s" %s 1> "%s" 2> "%s""',
      processor.path, quotedArguments(), stdoutPath, stderrPath)
  else
    command = string.format("%s %s %s 1> %s 2> %s",
      shellQuote("python3"), shellQuote(processor.path), quotedArguments(),
      shellQuote(stdoutPath), shellQuote(stderrPath))
  end

  if session.closing then error("Focus Mask session closed") end
  -- Only cache misses reach the external operation. Marker jobs have
  -- their own identity, since they can overlap an image update.
  if session.onProcess and arguments[1] ~= "render-markers" and operation ~= "display" then
    session.onProcess(PROCESS_CAPTION[arguments[1]])
  end
  local owner = session.owner or session
  owner.calls = (owner.calls or 0) + 1
  traceUpdate(session, "execute begin " .. arguments[1])
  local executeOk, resultCode = LrTasks.pcall(LrTasks.execute, command)
  traceUpdate(session, "execute returned " .. arguments[1] .. " result=" .. tostring(resultCode))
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

local function prepareMarkerGeometry(session)
  if session.closing then return end
  if session.markerGeometry then return session.markerGeometry end
  if session.markerSourceChanged then
    error("Cannot verify image alignment. Reopen Focus Mask to refresh focus points.", 0)
  end
  local geometry, geometryError = DefaultPointRenderer.getPreparedMarkerGeometry(
    session.markerInputs, session.displayWidth, session.displayHeight)
  if session.closing then return end
  if not geometry then error(geometryError or "AF marker geometry could not be prepared") end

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
  Log.logWarn("FocusMask", "Unable to clean temporary file " ..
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

local function processorDuration(value)
  return value and (value .. "s") or "n/a"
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
  Log.logDebug("FocusMask", string.format(
    "Analysis method=%s quality=%s dimensions=%dx%d image_load=%s preprocessing=%s laplacian=%s tenengrad=%s combined=%s multi_fine=%s multi_coarse=%s multi_normalization=%s multi_response=%s fine_p995=%s fine_mean=%s fine_max=%s coarse_p995=%s coarse_mean=%s coarse_max=%s subtraction_coefficient=%s final_mean=%s final_max=%s final_p995=%s response_save=%s analysis_total=%s",
    method, quality, width, height, processorDuration(metrics.image_load_seconds),
    processorDuration(metrics.preprocessing_seconds), processorDuration(metrics.laplacian_seconds),
    processorDuration(metrics.tenengrad_seconds),
    processorDuration(metrics.combined_response_seconds),
    processorDuration(metrics.multiscale_fine_seconds),
    processorDuration(metrics.multiscale_coarse_seconds),
    processorDuration(metrics.multiscale_normalization_seconds),
    processorDuration(metrics.multiscale_response_seconds),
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
    processorDuration(metrics.response_save_seconds),
    processorDuration(metrics.analysis_total_seconds)))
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
  Log.logDebug("FocusMask", string.format(
    "Mask method=%s quality=%s dimensions=%dx%d sensitivity=%d response_p995=%s noise_floor=%s peak=%s threshold=%s coverage=%s response_load=%s mask_generation=%s png_output=%s",
    method, quality, width, height, sensitivity, metrics.response_p995 or "n/a",
    metrics.noise_floor or "n/a", metrics.peak or "n/a",
    metrics.threshold or "n/a", metrics.coverage or "n/a",
    processorDuration(metrics.response_map_load_seconds),
    processorDuration(metrics.mask_generation_seconds), processorDuration(metrics.png_output_seconds)))
  return maskPath
end

-- Use the marker projection bounds for both display inputs. Processing
-- images and alpha maps remain immutable and keep their original cache keys.
local function displayAsset(session, path, width, height)
  local clock = import("LrDate").currentTime
  local start = clock()
  local w, h = session.displayWidth, session.displayHeight
  local result, state = path, "direct"
  if width ~= w or height ~= h then
    local displayKey = qualityKey(w, h) .. ":" .. path
    result = session.displayImages[displayKey]
    state = "hit"
    if not result or not LrFileUtils.exists(result) then
      state = "miss"
      result = LrPathUtils.child(session.tempPath,
        "focusmask-" .. session.id .. "-display-" .. LrUUID.generateUUID() .. ".png")
      addSessionResource(session, result)
      local ok, err = LrTasks.pcall(runOpenCvProcessor, session,
        { "resize", path, result, w, h }, result, "display")
      if not ok then
        cleanupTrackedResource(session, result)
        error(err)
      end
      session.displayImages[displayKey] = result
    end
  end
  Log.logDebug("FocusMask", string.format(
    "%s source=%dx%d analysis=%dx%d viewport=%dx%d supplied=%dx%d display=%s %.1fms",
    session.id, session.sourceWidth, session.sourceHeight, width, height,
    w, h, w, h, state, (clock() - start) * 1000))
  return result
end

local function generateComposite(session, quality, method, imagePath, alphaPath,
    width, height, sensitivity, opacityPercent, color, colorChange)
  local key = responseCacheKey(session, method, width, height) .. "-s"
    .. tostring(sensitivity) .. "-o" .. tostring(opacityPercent)
  key = key .. "-d" .. qualityKey(session.displayWidth, session.displayHeight)
  local compositePaths = session.composites[key] or {}
  session.composites[key] = compositePaths
  if compositePaths[color] and LrFileUtils.exists(compositePaths[color]) then
    return compositePaths
  end

  alphaPath = displayAsset(session, alphaPath, width, height)
  if session.closing then return end
  local outputPath = LrPathUtils.child(session.tempPath,
    "focusmask-" .. session.id .. "-composite-" .. LrUUID.generateUUID()
      .. "-" .. string.lower(color) .. ".png")
  addSessionResource(session, outputPath)
  local arguments = { "composite", imagePath, alphaPath, quality, opacityPercent / 100,
    color, outputPath }
  width, height = session.displayWidth, session.displayHeight
  local ok, output = LrTasks.pcall(runOpenCvProcessor, session,
    arguments, { outputPath }, colorChange and "display" or "color compositing")
  if not ok then
    cleanupTrackedResource(session, outputPath)
    error(tostring(output))
  end
  compositePaths[color] = outputPath
  local metrics = processorMetrics(output)
  Log.logDebug("FocusMask", string.format(
    "Composite variants method=%s quality=%s dimensions=%dx%d sensitivity=%d opacity=%d%% colors=1 image_load=%s compositing=%s png_output_total=%s",
    method, quality, width, height, sensitivity,
    opacityPercent,
    processorDuration(metrics.image_load_seconds), processorDuration(metrics.compositing_seconds),
    processorDuration(metrics.png_output_seconds)))
  return compositePaths
end

local function getQualityMask(session, quality, method, sensitivity, opacityPercent, color, stage)
  if session.closing then return end
  local imagePath, width, height = getQualityImage(session, quality)
  if session.closing then return end
  if stage and not stage(PROCESS_CAPTION["analyze"]) then return end
  local responsePath = analyzeQuality(session, quality, method,
    imagePath, width, height)
  if session.closing then return end
  if stage and not stage(PROCESS_CAPTION["render"]) then return end
  local maskPath = generateMask(session, quality, method, responsePath,
    width, height, sensitivity)
  if session.closing then return end
  if stage and not stage(PROCESS_CAPTION["composite"]) then return end
  imagePath = displayAsset(session, imagePath, width, height)
  if session.closing then return end
  local compositePaths = generateComposite(session, quality, method,
    imagePath, maskPath, width, height, sensitivity, opacityPercent, color)
  return imagePath, width, height, maskPath, compositePaths
end

-- Metadata checks must never prevent mask analysis. If the photograph
-- changed around export, keep the JPEG but withhold potentially stale AF.
local function checkMarkerSource(session, width, height)
  if not session.markerInputs or session.markerSourceChanged then return end
  local ok, matches = LrTasks.pcall(DefaultPointRenderer.markerSourceMatches,
    session.photo, session.markerInputs, width, height)
  session.markerSourceChanged = not ok or not matches
end

-- Formatted dimensions and the viewer rectangle already include Lightroom's
-- orientation. M2's normalized camera axes must not be rotated a second time.
local function metadata(photo, key)
  local ok, value = LrTasks.pcall(function() return photo:getFormattedMetadata(key) end)
  if ok and type(value) == "string" and value ~= "" then return value end
end

-- FB-007. The Viewer owns these files across dialog iterations. The per-render
-- session still owns all intermediates. List order is oldest to newest.
local maxPhotos, maxBytes = 16, 64 * 1024 * 1024

local function sameState(a, b)
  if type(a) ~= "table" then return a == b end
  if type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not sameState(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

local function snapshot(value, depth)
  local kind = type(value)
  if kind ~= "table" then
    assert(kind == "number" or kind == "string" or kind == "boolean", "Unsupported Develop value")
    return value
  end
  assert(depth < 64, "Invalid Develop nesting")
  local result = {}
  for k, v in pairs(value) do
    assert(type(k) == "string" or type(k) == "number", "Unsupported Develop key")
    result[k] = snapshot(v, depth + 1)
  end
  return result
end

local function photoState(photo)
  local path = assert(photo:getRawMetadata("path"))
  local file = assert(LrFileUtils.fileAttributes(path))
  local develop = photo:getDevelopSettings()
  assert(type(develop) == "table" and next(develop), "Missing Develop settings")
  return {
    id = assert(photo.localIdentifier), path = path, size = assert(file.fileSize),
    modified = assert(file.fileModificationDate), develop = develop,
    orientation = assert(photo:getRawMetadata("orientation")),
    crop = assert(metadata(photo, "croppedDimensions")),
    edited = assert(photo:getRawMetadata("lastEditTime")),
  }
end

local function retire(cache, entry, reason)
  entry.retired = true
  if entry.busy then return false end
  local ok, deleted = LrTasks.pcall(FocusMask.cleanup, entry.path)
  if not ok or not deleted then
    Log.logWarn("ImageCache", "Cleanup deferred: " .. entry.path)
    return false -- still occupies its slot and bytes
  end
  for i, item in ipairs(cache) do
    if item == entry then
      table.remove(cache, i)
      cache.bytes = cache.bytes - entry.bytes
      Log.logInfo("ImageCache", string.format("%s id=%s count=%d bytes=%d",
        reason, tostring(entry.state.id), #cache, cache.bytes))
      break
    end
  end
  return true
end

function FocusMask.newViewerCache(context)
  local cache = { bytes = 0 }
  context:addCleanupHandler(function()
    cache.closed, cache.current = true, nil
    for i = #cache, 1, -1 do retire(cache, cache[i], "close") end
  end)
  return cache
end

local function pngSize(path)
  if not LrFileUtils.exists(path) then return end
  local size = assert(LrFileUtils.fileAttributes(path)).fileSize
  if type(size) ~= "number" or not (size > 0) then return end
  local file = io.open(path, "rb")
  if not file then return end
  local header = file:read(8)
  file:close()
  if header == "\137PNG\r\n\26\n" then return size end
end

local function lookup(request, photo, timing, recipe)
  local cache = request.cache
  if cache.closed or not request.current() then
    request.stale = true
    return "superseded"
  end
  local state = photoState(photo)
  local reason = "new"
  for _, entry in ipairs(cache) do
    if entry.state.id == state.id then
      if entry.busy then return "busy" end
      if entry.retired or not sameState(entry.state, state) then
        retire(cache, entry, "invalid")
        reason = "invalid"
      elseif entry.recipe ~= recipe then
        reason = "variant"
      elseif pngSize(entry.path) ~= entry.bytes then
        retire(cache, entry, "missing")
        reason = "missing"
      else
        timing.width, timing.height = entry.width, entry.height
        timing.export, timing.analysis, timing.mask, timing.composite = 0, 0, 0, 0
        timing.request, timing.entry = request, entry
        entry.busy = true
        return "hit"
      end
      break
    end
  end
  timing.pending = { state = snapshot(state, 0), recipe = recipe }
  timing.request = request
  return reason
end

local function admit(cache, entry, timing)
  local bytes = pngSize(timing.png)
  if not bytes or bytes > maxBytes then return end
  for _, old in ipairs(cache) do
    if old.state.id == entry.state.id then
      if old.busy or not retire(cache, old, "replace") then return end
      break
    end
  end
  while #cache >= maxPhotos or cache.bytes + bytes > maxBytes do
    local victim
    for _, old in ipairs(cache) do
      if not old.busy then victim = old; break end
    end
    if not victim or not retire(cache, victim, "evict") then return end
  end
  if cache.closed then return end
  entry.path, entry.bytes = timing.png, bytes
  entry.width, entry.height = timing.width, timing.height
  cache[#cache + 1] = entry
  cache.bytes = cache.bytes + bytes
  timing.retained = true
  Log.logInfo("ImageCache", string.format("store id=%s count=%d bytes=%d",
    tostring(entry.state.id), #cache, cache.bytes))
end

-- Called after ImageMagick validation, or on abort. Never pass a borrowed
-- path to per-image cleanup, even when validation or eviction fails.
function FocusMask.finishIntegratedImage(timing, photo)
  local request, entry = timing.request, timing.entry
  if not request then return true end
  local cache = request.cache
  local ok, valid = LrTasks.pcall(function()
    if not photo or cache.closed or not request.current() then return false end
    local state = photoState(photo)
    return not cache.closed and request.current()
      and sameState((entry or timing.pending).state, state)
  end)
  if photo and ok and not valid then request.stale = true end
  if entry then
    entry.busy = false
    if not ok or not valid or entry.retired then
      retire(cache, entry, "discard")
      return false
    end
    for i, old in ipairs(cache) do
      if old == entry then table.remove(cache, i); cache[#cache + 1] = entry; break end
    end
  elseif ok and valid then
    local stored, err = LrTasks.pcall(admit, cache, timing.pending, timing)
    if not stored then Log.logWarn("ImageCache", "Could not cache rendered image: " .. tostring(err)) end
  elseif ok and photo then
    return false
  else
    Log.logDebug("ImageCache", "Uncached render: " .. tostring(valid))
  end
  return true
end


-- Integrated Focus Mask. Only the completed PNG passes to the viewer.
function FocusMask.createIntegratedImage(photo, timing, maskColor, request)
  local session = createSession(photo)
  local ok, result = LrTasks.pcall(function()
    local available, reason = PlatformUtils.getFocusMaskAvailability()
    if not available then error(reason or "Focus Mask processor unavailable") end
    local prefs = LrPrefs.prefsForPlugin(nil)
    local defaults = configuredDialogDefaults(prefs)
    local color = colorFromPreference(maskColor) or defaults.color
    resolveDisplay(session, prefs.focusMaskDisplay,
      prefs.secondScreenMode and prefs.photoViewAspectRatio or 0)
    local w, h = require("Utils").parseDimens(metadata(photo, "croppedDimensions") or "")
    if not w or not h or w < 1 or h < 1 then error("Invalid cropped dimensions") end
    session.sourceWidth, session.sourceHeight = w, h
    setAnalysisSize(session)

    local quality, method = "Normal", "Laplacian"
    if request then
      local recipe = table.concat({ quality, method,
        math.max(session.normalWidth, session.normalHeight), defaults.sensitivity,
        defaults.opacity, color }, "|")
      local started = clock()
      local checked, reason = LrTasks.pcall(lookup, request, photo, timing, recipe)
      if not checked then
        Log.logWarn("ImageCache", "Cache validation failed: " .. tostring(reason))
        for _, entry in ipairs(request.cache) do
          if not entry.busy and entry.state.id == photo.localIdentifier then
            retire(request.cache, entry, "unverified")
            break
          end
        end
      end
      Log.logInfo("ImageCache", string.format("%s id=%s reason=%s lookup=%.3fs",
        timing.entry and "hit" or "miss", tostring(photo.localIdentifier),
        checked and reason or "unverified", clock() - started))
      if request.stale then return nil end
      if timing.entry then
        return timing.entry.path
      end
    end

    -- Let Lightroom paint the bezel before the synchronous viewer export.
    local shown, reason = LrTasks.pcall(LrDialogs.showBezel, "Generating Focus Mask…", 5)
    if shown then
      LrTasks.yield()
    else
      Log.logWarn("FocusMask", "Unable to show bezel: " .. tostring(reason))
    end
    local start = clock()
    local path, width, height, err = FocusMask.exportPhoto(photo, session,
      math.max(session.normalWidth, session.normalHeight))
    timing.export = clock() - start
    if not path then error(err or "Focus Mask export failed") end
    if not width or not height or width < 1 or height < 1 then error("Invalid JPEG dimensions") end
    -- Use Lightroom's actual rounding for both analysis and compositing.
    session.displayWidth, session.displayHeight = width, height
    timing.width, timing.height = width, height
    start = clock()
    local response = analyzeQuality(session, quality, method, path, width, height)
    timing.analysis = clock() - start
    start = clock()
    local alpha = generateMask(session, quality, method, response, width, height, defaults.sensitivity)
    timing.mask = clock() - start
    start = clock()
    local composites = generateComposite(session, quality, method, path, alpha, width, height,
      defaults.sensitivity, defaults.opacity, color)
    timing.composite = clock() - start
    local png = assert(composites[color], "Missing Focus Mask composite")
    removeSessionResource(session, png)
    return png
  end)
  local cleaned, reason = cleanupSession(session)
  if not cleaned then Log.logWarn("FocusMask", "Session cleanup failed: " .. tostring(reason)) end
  if not ok then error("Focus Mask: " .. tostring(result)) end
  return result
end

local function predictViewport(session, viewerWidth, viewerHeight)
  local function dimensions(key)
    local w, h = (metadata(session.photo, key) or ""):match("(%d+)%s*x%s*(%d+)")
    if w and tonumber(w) > 0 and tonumber(h) > 0 then return tonumber(w), tonumber(h) end
  end
  local w, h = dimensions("croppedDimensions")
  local source = "croppedDimensions"
  if not w then
    local ow, oh = dimensions("dimensions")
    if viewerWidth and viewerHeight and viewerWidth > 0 and viewerHeight > 0 then
      -- Use the viewer aspect, without limiting quality to the viewer resolution.
      local scale = ow and math.min(ow / viewerWidth, oh / viewerHeight)
        or 10000 / math.max(viewerWidth, viewerHeight)
      w, h = math.max(1, math.floor(viewerWidth * scale + 0.5)),
             math.max(1, math.floor(viewerHeight * scale + 0.5))
      source = "viewer fallback"
    elseif ow then
      w, h, source = ow, oh, "original dimensions fallback"
    else
      w, h, source = 6000, 4000, "3:2 fallback"
    end
  end
  session.predictedWidth, session.predictedHeight = w, h
  session.predictedAspect = w / h
  setPictureSize(session, session.size)
  Log.logDebug("FocusMask", string.format(
    "%s predicted=%dx%d aspect=%.5f (%s) viewport=%dx%d", session.id,
    w, h, session.predictedAspect, source, session.imageAreaWidth, session.imageAreaHeight))
end

local function initializeSource(session)
  checkMarkerSource(session)
  if session.closing then return end
  local path, width, height, exportError = FocusMask.exportPhoto(session.photo, session)
  if session.closing then return end
  if not path then error(exportError or "Unable to export the photograph") end
  if not width or not height or width < 1 or height < 1 then
    error("Invalid exported JPEG dimensions")
  end
  checkMarkerSource(session, width, height)
  if session.closing then return end
  session.sourcePath = path
  session.sourceExportId = LrPathUtils.removeExtension(LrPathUtils.leafName(path))
  session.sourceWidth, session.sourceHeight = width, height
  local difference = math.abs(width / height / session.predictedAspect - 1)
  setAnalysisSize(session)
  setDisplaySize(session)
  Log.logDebug("FocusMask", string.format(
    "%s JPEG=%dx%d aspect=%.5f displayed=%dx%d%s", session.id, width, height,
    width / height, session.displayWidth, session.displayHeight,
    difference > 0.005 and " (aspect prediction differs by more than 0.5%)" or ""))
end

local function formatDimensions(width, height)
  return string.format("%d x %d pixels", width, height)
end

--[[----------------------------------------------------------------------------
  public boolean success, string errorText
  showDialog(table photo, table markerInputs, number viewerWidth, number viewerHeight)

  Export one full-resolution source, show Standard/High/Max views derived from
  that source, and clean every session file after the floating window closes.
------------------------------------------------------------------------------]]
function FocusMask.showDialog(photo, markerInputs, viewerWidth, viewerHeight, captureInfo, maskState)
  if not photo then
    return false, "A Lightroom photo object is required"
  end

  -- Keep the dialog callbacks below Lua 5.1's limit of 60 upvalues.
  local viewer = { width = viewerWidth, height = viewerHeight, capture = captureInfo,
    markers = markerInputs, maskState = maskState }
  local startedAt = clock()
  local session
  local dialogOk, dialogError = LrTasks.pcall(function()
    local pluginPrefs = LrPrefs.prefsForPlugin(nil)
    local configuredDefaults = configuredDialogDefaults(pluginPrefs)
    local dialogSettings = initialDialogSettings(pluginPrefs, configuredDefaults)
    LrFunctionContext.callWithContext("FocusMask", function(context)
      local maskState = viewer.maskState or FocusMask.newColorState(context, pluginPrefs)
      local captureInfo = viewer.capture
      session = createSession(photo)
      session.markerInputs = viewer.markers
      context:addCleanupHandler(function() requestClose(session) end)
      local initialQuality = dialogSettings.quality
      session.size = pluginPrefs.focusMaskWindowSize or maxSize
      if not FocusPointPrefs.focusMaskSize(session.size) or session.size > maxSize or session.size < 1 then
        session.size = maxSize
      end
      resolveDisplay(session, pluginPrefs.focusMaskDisplay,
        pluginPrefs.secondScreenMode and pluginPrefs.photoViewAspectRatio or 0)
      predictViewport(session, viewer.width, viewer.height)
      local name = metadata(photo, "fileName") or "Photograph"
      local copy = metadata(photo, "copyName")
      local photoLabel = name .. (copy and (" (" .. copy .. ")") or "")
      local title = "Focus Mask — " .. photoLabel .. (captureInfo and captureInfo.titleSuffix or "")
      local properties = LrBinding.makePropertyTable(context)
      properties.size = session.size
      properties.sizeLabel = FocusPointPrefs.focusMaskSize(session.size).name
      properties.quality = initialQuality
      properties.qualityEnabled = false
      properties.method = "Laplacian"
      properties.methodEnabled = false
      properties.color = colorFromPreference(maskState.color) or "Green"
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
      properties.ready = false
      properties.busy = true
      properties.loading = true
      properties.progressVisible = true
      properties.noticeVisible = false
      properties.noticeText = ""
      properties.caption = PROCESS_CAPTION.export
      properties.statusText = ""

      local displayedQuality = initialQuality
      local displayedMethod = properties.method
      local displayedSensitivity = properties.sensitivity
      local displayedOpacity = dialogSettings.opacity
      local displayedWidth, displayedHeight
      local changing = false
      local resetting = false
      local sensitivityChangeToken = 0
      local opacityChangeToken = 0

      -- The controls can roll back after a failed operation. Track their
      -- actual values separately from this window's last valid user choices.
      local observed, intended = {}, {}
      local function captureControls()
        for _, key in ipairs { "quality", "sensitivity", "opacityStep", "showFocusPoints" } do
          observed[key] = properties[key]
          intended[key] = properties[key]
        end
      end
      captureControls()

      local function restoreControl(key, value)
        observed[key] = value
        properties[key] = value
      end

      local function acceptAdjustment(key, value)
        if observed[key] == value then return end
        observed[key] = value
        intended[key] = value
        retainDialogSettings(pluginPrefs, intended)
      end

      session.markerStatusText = ""

      local function trace(event)
        traceUpdate(session, event)
      end

      -- The serialized image pipeline takes priority over an outstanding
      -- AF job for the old base image. Timers never own files or UI state.
      local imageJob, markerJob
      local waitingSensitivity, waitingOpacity
      local pendingNotice
      local function finishProgress()
        if properties.progressVisible then properties.progressVisible = false end
        if pendingNotice then
          properties.noticeVisible = true
          pendingNotice = nil
        end
      end

      local function syncProgress()
        if session.closing or properties.loading then return end
        -- Once the next request has debounced, keep an existing overlay
        -- steady but ignore late timers and stages from the outgoing work.
        if waitingSensitivity == sensitivityChangeToken or
            waitingOpacity == opacityChangeToken then return end
        local job = imageJob or markerJob
        if not job then
          finishProgress()
          return
        end
        if job.caption and (properties.progressVisible or job.elapsed) then
          if properties.noticeVisible then properties.noticeVisible = false end
          if properties.caption ~= job.caption then properties.caption = job.caption end
          if not properties.progressVisible then properties.progressVisible = true end
        end
      end

      local function beginStage(job, caption)
        if not job or session.closing then return end
        job.caption = caption
        if not job.started then
          job.started = true
          LrTasks.startAsyncTask(function()
            LrTasks.sleep(PROGRESS_DELAY)
            if session.closing then return end
            job.elapsed = true
            if (imageJob or markerJob) == job then syncProgress() end
          end)
        end
        if (imageJob or markerJob) == job then syncProgress() end
      end

      local function notice(message)
        if session.closing then return end
        properties.statusText = message
        properties.noticeText = message
        pendingNotice = properties.progressVisible
        if not pendingNotice then properties.noticeVisible = true end
      end

      local function display(path, initial)
        if session.closing then return end
        if initial and not WIN_ENV then properties.displayPath = path; return end
        trace("displayPath write")
        properties.displayPath = path
        trace("displayPath written")
      end

      local function getBaseImagePath()
        if properties.showMask and properties.compositePaths then
          local maskComposite = properties.compositePaths[properties.color]
          if maskComposite then return maskComposite end
        end
        return properties.imagePath
      end

      local alignmentReported = false
      local function displayMarked(path)
        display(path)
        if session.markerAlignmentWarning and not alignmentReported then
          alignmentReported = true
          notice(session.markerStatusText)
        end
      end

      local colorJobs = {}
      local function refreshDisplayedImage(initializeMarkers, continuation)
        if session.closing then return end
        local variants, color = properties.compositePaths, properties.color
        if properties.showMask and variants
            and (not variants[color] or not LrFileUtils.exists(variants[color])) then
          -- A palette belongs to one analysis, sensitivity and opacity.
          -- Only publish if this palette and color are still selected.
          markerJob = nil
          local pending = colorJobs[variants] or {}
          colorJobs[variants] = pending
          if pending[color] then return end
          pending[color] = true
          local q, method, w, h = displayedQuality, displayedMethod, displayedWidth, displayedHeight
          local image, mask = properties.imagePath, properties.maskPath
          local sensitivity, opacity = displayedSensitivity, displayedOpacity
          local function current()
            return not session.closing and properties.compositePaths == variants
              and properties.color == color and properties.showMask
          end
          local function clearPending()
            pending[color] = nil
            if not next(pending) then colorJobs[variants] = nil end
          end
          runWorker(session, function()
            if not current() then clearPending(); return end
            local ok, result = LrTasks.pcall(generateComposite, session, q, method,
              image, mask, w, h, sensitivity, opacity, color, true)
            clearPending()
            if not current() then return end
            if not ok then
              notice("Color update failed: " .. tostring(result))
              return
            end
            properties.compositePath = result[color]
            refreshDisplayedImage()
          end)
          syncProgress()
          return
        end
        local baseImagePath = getBaseImagePath()
        if not baseImagePath then return end

        local draw = properties.showFocusPoints and session.markerGeometryReady
          and session.markerGeometryAvailable
        local cachedPath = draw and session.markerCompositeCache[baseImagePath]
        if not draw or (cachedPath and LrFileUtils.exists(cachedPath)) then
          markerJob = nil
          if cachedPath then displayMarked(cachedPath) else display(baseImagePath) end
          syncProgress()
          return
        end

        -- Leave the current photograph on screen until the marked copy exists.
        local pending = session.markerJobs[baseImagePath]
        if pending then
          markerJob = pending
          syncProgress()
          return
        end

        -- Drawing requested markers completes the same timed image update.
        local job = continuation or {}
        session.markerJobs[baseImagePath] = job
        markerJob = job
        local jobWidth, jobHeight = session.displayWidth, session.displayHeight
        runWorker(session, function()
          if not initializeMarkers and not session.closing then
            beginStage(job, PROCESS_CAPTION["render-markers"])
          end
          local workerOk, compositePath, overlayPath = LrTasks.pcall(
            renderMarkerComposite, session, baseImagePath, jobWidth, jobHeight)
          session.markerJobs[baseImagePath] = nil

          local updateOk, updateError = LrTasks.pcall(function()
            if not session.closing then
              if workerOk then
                session.markerCompositeCache[baseImagePath] = compositePath
                session.markerOverlayCache = session.markerOverlayCache or {}
                session.markerOverlayCache[baseImagePath] = overlayPath
              end
              if markerJob == job and properties.showFocusPoints
                  and getBaseImagePath() == baseImagePath then
                if workerOk then
                  displayMarked(compositePath)
                else
                  restoreControl("showFocusPoints", false)
                  display(baseImagePath)
                  notice(tostring(compositePath))
                  Log.logWarn("FocusMask", properties.statusText)
                end
              end
            end
          end)
          if markerJob == job then
            markerJob = nil
            syncProgress()
          end
          if not updateOk then
            if initializeMarkers then error(updateError) end
            Log.logError("FocusMask", "Unable to refresh AF marker display: " ..
              tostring(updateError))
          end
        end, initializeMarkers)
      end

      -- The popup writes the shared working color directly. Keep only the processor's
      -- palette key here and reconcile edits made during an in-flight operation.
      local function syncColor()
        if session.closing or properties.busy or properties.loading or resetting then return end
        local color = colorFromPreference(maskState.color) or "Green"
        if color == properties.color then return end
        properties.color = color
        properties.compositePath = properties.compositePaths and properties.compositePaths[color] or nil
        refreshDisplayedImage()
      end
      maskState:addObserver("color", syncColor)
      context:addCleanupHandler(function() maskState:removeObserver("color", syncColor) end)

      local function updateEnabled(enabled)
        trace("controls enabled=" .. tostring(enabled) .. " begin")
        properties.qualityEnabled = enabled
        properties.methodEnabled = enabled
        properties.colorEnabled = enabled
        trace("slider states unchanged")
        properties.resetEnabled = enabled
        properties.busy = not enabled
        if enabled and properties.ready then syncColor() end
        trace("controls complete")
      end

      local function startUpdate(requestedQuality, requestedMethod, requestedSensitivity)
        if session.closing then return end
        if changing then
          restoreControl("quality", displayedQuality)
          properties.method = displayedMethod
          restoreControl("sensitivity", displayedSensitivity)
          return
        end
        if requestedQuality == displayedQuality and requestedMethod == displayedMethod
            and requestedSensitivity == displayedSensitivity then return end

        -- Sliders remain live. Record exactly what this worker will render.
        local requestedOpacity = opacityPercentFromStep(properties.opacityStep)
        local sensitivityToken, opacityToken = sensitivityChangeToken, opacityChangeToken
        changing = true
        updateEnabled(false)
        imageJob = {}
        properties.noticeVisible = false
        runWorker(session, function()
          trace("quality/sensitivity worker entered")
          local workerOk, resultPath, resultWidth, resultHeight, resultMask,
              resultComposites =
            LrTasks.pcall(getQualityMask, session, requestedQuality, requestedMethod,
              requestedSensitivity, requestedOpacity, properties.color)
          trace("quality/sensitivity result ok=" .. tostring(workerOk))
          local updateOk, updateError = LrTasks.pcall(function()
            if not session.closing then
              if workerOk then
                displayedQuality = requestedQuality
                displayedMethod = requestedMethod
                displayedSensitivity = requestedSensitivity
                displayedOpacity = requestedOpacity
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
                refreshDisplayedImage(false, imageJob)
              else
                resetting = true
                restoreControl("quality", displayedQuality)
                properties.method = displayedMethod
                if sensitivityToken == sensitivityChangeToken then
                  restoreControl("sensitivity", displayedSensitivity)
                end
                if opacityToken == opacityChangeToken then
                  restoreControl("opacityStep", opacityStepFromPercent(displayedOpacity))
                end
                resetting = false
                notice(requestedMethod .. " update failed: " .. tostring(resultPath))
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
          imageJob = nil
          syncProgress()
          trace("quality/sensitivity worker finished")
        end)
        trace("quality/sensitivity worker posted")
      end

      local function scheduleSensitivityUpdate()
        sensitivityChangeToken = sensitivityChangeToken + 1
        local token = sensitivityChangeToken
        if waitingSensitivity then waitingSensitivity = nil; syncProgress() end
        local label = "sensitivity #" .. token
        trace(label .. " posting timer")
        LrTasks.startAsyncTask(function()
          trace(label .. " sleep " .. SENSITIVITY_IDLE_DELAY)
          LrTasks.sleep(SENSITIVITY_IDLE_DELAY)
          trace(label .. " awake")
          if changing and token == sensitivityChangeToken then waitingSensitivity = token end
          -- Like opacity, wait for the active update without losing newer input.
          while changing and not session.closing and token == sensitivityChangeToken do
            LrTasks.sleep(0.1)
          end
          if session.closing or resetting or token ~= sensitivityChangeToken then
            trace(label .. " invalidated")
            return
          end
          waitingSensitivity = nil
          startUpdate(properties.quality, properties.method,
            properties.sensitivity)
          syncProgress()
          trace(label .. " timer complete")
        end)
        trace(label .. " posted")
      end

      local function scheduleOpacityUpdate()
        opacityChangeToken = opacityChangeToken + 1
        local token = opacityChangeToken
        if waitingOpacity then waitingOpacity = nil; syncProgress() end
        local label = "opacity #" .. token
        trace(label .. " posting timer")
        LrTasks.startAsyncTask(function()
          trace(label .. " sleep " .. OPACITY_IDLE_DELAY)
          LrTasks.sleep(OPACITY_IDLE_DELAY)
          trace(label .. " awake")
          if session.closing or resetting or token ~= opacityChangeToken then
            trace(label .. " invalidated")
            return
          end
          if changing then waitingOpacity = token end
          while changing and not session.closing
              and token == opacityChangeToken do
            LrTasks.sleep(0.1)
          end
          if session.closing or resetting or token ~= opacityChangeToken then return end
          local requestedOpacity = opacityPercentFromStep(properties.opacityStep)
          waitingOpacity = nil
          if requestedOpacity == displayedOpacity then syncProgress(); return end

          changing = true
          updateEnabled(false)
          imageJob = {}
          properties.noticeVisible = false
          runWorker(session, function()
            trace("opacity worker entered")
            local workerOk, compositePaths = LrTasks.pcall(generateComposite,
              session, displayedQuality, displayedMethod, properties.imagePath,
              properties.maskPath, displayedWidth, displayedHeight,
              displayedSensitivity, requestedOpacity, properties.color)
            trace("opacity result ok=" .. tostring(workerOk))
            local updateOk, updateError = LrTasks.pcall(function()
              if not session.closing then
                if workerOk then
                  displayedOpacity = requestedOpacity
                  properties.compositePaths = compositePaths
                  properties.compositePath = compositePaths[properties.color]
                  properties.statusText = session.markerStatusText or ""
                  refreshDisplayedImage(false, imageJob)
                else
                  if token == opacityChangeToken then
                    restoreControl("opacityStep", opacityStepFromPercent(displayedOpacity))
                  end
                  notice("Opacity update failed: " .. tostring(compositePaths))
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
            imageJob = nil
            syncProgress()
            trace("opacity worker finished")
          end)
          trace(label .. " worker posted, timer complete")
        end)
        trace(label .. " posted")
      end

      properties:addObserver("quality", function()
        if session.closing or properties.loading or resetting then return end
        if not changing and qualityPreferenceFromIdentifier(properties.quality) then
          acceptAdjustment("quality", properties.quality)
        end
        trace("quality observer " .. tostring(properties.quality))
        sensitivityChangeToken = sensitivityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
      end)
      properties:addObserver("method", function()
        if session.closing or properties.loading or resetting then return end
        sensitivityChangeToken = sensitivityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
      end)
      properties:addObserver("sensitivity", function()
        if session.closing or properties.loading or resetting then return end
        local sensitivity = tonumber(properties.sensitivity)
        trace("sensitivity observer " .. tostring(sensitivity))
        if not sensitivity or sensitivity < LAP_SENSITIVITY_MIN
            or sensitivity > LAP_SENSITIVITY_MAX
            or sensitivity ~= math.floor(sensitivity) then
          restoreControl("sensitivity", displayedSensitivity)
          return
        end
        acceptAdjustment("sensitivity", sensitivity)
        scheduleSensitivityUpdate()
      end)
      properties:addObserver("showMask", function()
        if session.closing or properties.loading or resetting then return end
        properties.compositePath = properties.compositePaths
          and properties.compositePaths[properties.color] or nil
        refreshDisplayedImage()
      end)
      properties:addObserver("showFocusPoints", function()
        if session.closing or properties.loading or resetting then return end
        if type(properties.showFocusPoints) == "boolean" then
          acceptAdjustment("showFocusPoints", properties.showFocusPoints)
        end
        refreshDisplayedImage()
      end)
      properties:addObserver("opacityStep", function()
        if session.closing or properties.loading or resetting then return end
        local step = tonumber(properties.opacityStep)
        trace("opacity observer step=" .. tostring(step))
        if not step or step < 0 or step > 18 or step ~= math.floor(step) then
          restoreControl("opacityStep", opacityStepFromPercent(displayedOpacity))
          return
        end
        acceptAdjustment("opacityStep", step)
        scheduleOpacityUpdate()
      end)

      local function resetToDefault()
        if session.closing or resetting or not properties.resetEnabled then return end
        resetting = true
        properties.quality = configuredDefaults.quality
        properties.sensitivity = configuredDefaults.sensitivity
        properties.opacityStep = opacityStepFromPercent(configuredDefaults.opacity)
        properties.color = colorFromPreference(pluginPrefs.focusMaskColor) or "Green"
        maskState.color = string.lower(properties.color)
        pluginPrefs.focusMaskRetainedColor = nil
        properties.showMask = true
        properties.showFocusPoints = FocusPointPrefs.focusMaskShowFocusPoints
        captureControls()
        resetting = false
        retainDialogSettings(pluginPrefs, intended)

        properties.compositePath = properties.compositePaths
          and properties.compositePaths[properties.color] or nil
        refreshDisplayedImage()
        opacityChangeToken = opacityChangeToken + 1
        startUpdate(properties.quality, properties.method, properties.sensitivity)
        scheduleOpacityUpdate()
      end

      local function preparePoints()
        local ok, geometry = LrTasks.pcall(prepareMarkerGeometry, session)
        if session.closing then return end
        session.markerGeometryReady = true
        session.markerGeometryAvailable = ok and geometryHasVisibleMarkers(geometry)
        if session.markerGeometryAvailable then
          session.markerStatusText = session.markerAlignmentWarning
            and "Focus points may not align with Upright/perspective transforms." or ""
          properties.showFocusPointsTooltip = session.markerAlignmentWarning
            and session.markerStatusText or "Show the same AF focus points and detected areas displayed in the Focus Points Viewer."
        else
          session.markerStatusText = ok and "No visible AF markers are available for this photograph."
            or ("Focus points unavailable: " .. tostring(geometry))
          properties.showFocusPointsTooltip = session.markerStatusText
          if not ok then Log.logWarn("FocusMask", session.markerStatusText) end
        end
        if not properties.loading then
          properties.showFocusPointsEnabled = session.markerGeometryAvailable
          if not properties.busy then properties.statusText = session.markerStatusText end
        end
      end

      -- Give Lightroom a paint opportunity at real stage boundaries. Closing
      -- during that yield cancels the next stage, never the active command.
      local function stage(caption)
        if session.closing then return false end
        properties.caption = caption
        LrTasks.yield()
        return not session.closing
      end

      local function initialize()
        LrTasks.yield()
        if session.closing then return end
        PlatformUtils.initialize()
        if session.closing then return end
        local available, reason = PlatformUtils.getFocusMaskAvailability()
        if not available then error(reason or "Focus Mask unavailable") end
        initializeSource(session)
        if session.closing then return end
        local w, h = qualityDimensions(session, initialQuality)
        if (w ~= session.sourceWidth or h ~= session.sourceHeight)
            and not stage(PROCESS_CAPTION["resize"]) then return end
        local ok, path, width, height = LrTasks.pcall(getQualityImage, session, initialQuality)
        if session.closing then return end
        if not ok then
          Log.logWarn("FocusMask", "Resize failed, using Max: " .. tostring(path))
          displayedQuality = "Max"
          restoreControl("quality", displayedQuality)
          path, width, height = session.sourcePath, session.sourceWidth, session.sourceHeight
        end
        displayedWidth, displayedHeight = width, height
        path = displayAsset(session, path, width, height)
        if session.closing then return end
        properties.imagePath = path
        display(path, true)
        if session.closing then return end
        properties.dimensionsText = formatDimensions(width, height)
        properties.selectionInfoText = displayedMethod .. " | " .. properties.dimensionsText

        -- Only requested markers are part of the initial result. Otherwise
        -- availability can finish independently, even after controls unlock.
        if not properties.showFocusPoints then
          runWorker(session, function()
            local prepared, err = LrTasks.pcall(preparePoints)
            if not prepared then
              Log.logWarn("FocusMask", "Unable to update AF availability: " .. tostring(err))
            end
          end)
        end
        properties.color = colorFromPreference(maskState.color) or "Green"
        local _, _, _, mask, composites = getQualityMask(session, displayedQuality,
          displayedMethod, displayedSensitivity, displayedOpacity, properties.color, stage)
        if session.closing then return end
        properties.maskPath = mask
        properties.compositePaths = composites
        properties.compositePath = composites[properties.color]
        display(properties.compositePath, true)
        if session.closing then return end
        properties.statusText = session.markerStatusText
        if properties.showFocusPoints then
          preparePoints()
          if session.closing then return end
          properties.statusText = session.markerStatusText
          if session.markerGeometryAvailable then
            if not stage(PROCESS_CAPTION["render-markers"]) then return end
            refreshDisplayedImage(true)
            if session.closing then return end
          end
        end
        session.onProcess = function(caption) beginStage(imageJob, caption) end
        finishProgress()
        properties.loading = false
        properties.ready = true
        properties.showFocusPointsEnabled = session.markerGeometryAvailable
        updateEnabled(true)
        -- Enable once. Disabling a focused slider in a floating window can
        -- interrupt Lightroom before the processing worker is even posted.
        properties.opacityEnabled = true
        properties.sensitivityEnabled = true
        Log.logInfo("FocusMask", string.format(
          "Mask ready for %s (%.2f seconds, quality=%s, sensitivity=%d, analysis=%dx%d)",
          photoLabel, clock() - startedAt,
          displayedQuality == "Normal" and "Standard" or displayedQuality,
          displayedSensitivity, displayedWidth, displayedHeight))
        Log.flush()
        session.traceUpdates = pluginPrefs.loggingLevel == "DEBUG" or pluginPrefs.loggingLevel == "FULL"
        trace("ready")
      end

      local function failed(err)
        if session.closing then return end
        local message = properties.caption:gsub("…$", "") .. " failed: " .. tostring(err)
        Log.logError("FocusMask", message)
        properties.progressVisible = false
        notice(message)
        properties.busy = false
        -- Keep the error and Close button available until dismissal.
      end

      -- The property table, analysis and worker ownership outlive individual views.
      -- A target shadows only display state. Shared files are always tracked by
      -- the owner, and cancellation remains visible across every processor yield.
      local function prepareSize(index)
        local target = setmetatable({ owner = session, markerGeometry = false,
          onProcess = false, size = index }, { __index = session })
        setPictureSize(target, index)
        setDisplaySize(target)
        local analysis = session.derivedImages[qualityKey(displayedWidth, displayedHeight)]
        if displayedWidth == session.sourceWidth and displayedHeight == session.sourceHeight then
          analysis = session.sourcePath
        end
        local mask = properties.maskPath
        assert(analysis and LrFileUtils.exists(analysis) and mask and LrFileUtils.exists(mask),
          "Analysis files unavailable. Reopen Focus Mask.")
        target.image = displayAsset(target, analysis, displayedWidth, displayedHeight)
        if session.closing then return end
        target.variants = generateComposite(target, displayedQuality, displayedMethod,
          target.image, mask, displayedWidth, displayedHeight, displayedSensitivity,
          displayedOpacity, properties.color)
        if session.closing then return end
        local base = properties.showMask and target.variants[properties.color] or target.image
        target.path = base
        if session.markerGeometryAvailable then
          prepareMarkerGeometry(target)
          if session.closing then return end
          if properties.showFocusPoints then
            local marked = session.markerCompositeCache[base]
            if not marked or not LrFileUtils.exists(marked) then
              marked = renderMarkerComposite(target, base, target.displayWidth, target.displayHeight)
              session.markerCompositeCache[base] = marked
            end
            target.path = marked
          end
        end
        assert(target.path and LrFileUtils.exists(target.path), "Missing resized image")
        return target
      end

      local function selectedSize()
        return math.max(1, math.min(maxSize, math.floor(properties.size + 0.5)))
      end

      local function settled()
        return properties.sensitivity == displayedSensitivity
          and opacityPercentFromStep(properties.opacityStep) == displayedOpacity
      end

      local function resize(dialog, index)
        local started, calls = clock(), session.calls
        changing = true
        updateEnabled(false)
        properties.showFocusPointsEnabled = false
        properties.ready = false
        imageJob = {}
        beginStage(imageJob, PROCESS_CAPTION.resize)
        runWorker(session, function()
          local ok, target = LrTasks.pcall(prepareSize, index)
          if session.closing or not dialog.alive then return end
          imageJob = nil
          changing = false
          syncProgress()
          updateEnabled(true)
          properties.ready = true
          properties.showFocusPointsEnabled = session.markerGeometryAvailable
          if selectedSize() ~= index or not settled() then
            syncColor()
            dialog.retry = true
            return
          end
          if not ok then
            syncColor()
            properties.size = session.size
            properties.sizeLabel = FocusPointPrefs.focusMaskSize(session.size).name
            notice("Window resize failed: " .. tostring(target))
            Log.logWarn("FocusMask", properties.statusText)
            return
          end
          dialog.target = target
          target.startedAt, target.closedAt, target.callsUsed = started, clock(), session.calls - calls
          dialog.handles.close()
        end)
      end

      -- Never disable the focused size slider or post tasks from its callback.
      -- One watcher per live dialog coalesces changes, including during preparation.
      local function watchSize(dialog)
        local wanted, deadline = session.size, nil
        while dialog.alive and not session.closing and not dialog.target do
          LrTasks.sleep(0.05)
          if session.closing or not dialog.alive or dialog.target then return end
          local current = selectedSize()
          local immediate = dialog.stepSize == current
          dialog.stepSize = nil
          if immediate or current ~= wanted or dialog.retry then
            dialog.retry = false
            wanted = current
            properties.sizeLabel = FocusPointPrefs.focusMaskSize(current).name
            deadline = immediate and 0 or clock() + SIZE_IDLE_DELAY
          end
          if deadline and clock() >= deadline and properties.ready and not changing
              and not resetting and session.activeWorkers == 0 and settled() then
            deadline = nil
            if wanted ~= session.size then resize(dialog, wanted) end
          end
        end
      end

      local function buildContents(dialog)
        local f = LrView.osFactory()
        local uiFactor = WIN_ENV and FocusPointPrefs.uiScaleFactor or 1.0
        local imageView = f:picture {
          width  = session.pictureWidth  / uiFactor, height = session.pictureHeight / uiFactor,
          value = LrView.bind { key = "displayPath", object = properties },
          place_horizontal = 0.5, place_vertical = 0.5,
        }
        -- Windows static_text paints an opaque native background. Keep the
        -- lettering and fill together in one RGB image for each stage.
        local progressImages = {}
        for operation, caption in pairs(PROCESS_CAPTION) do
          progressImages[caption] = _PLUGIN:resourceId(
            "assets/imgs/focusmask-progress-" .. operation .. ".png")
        end
        local progress = f:picture {
          value = LrView.bind {
            key = "caption", object = properties,
            transform = function(caption) return progressImages[caption] end,
          },
          visible = LrView.bind { key = "progressVisible", object = properties },
          -- The progress PNGs are drawn at twice the intended display size.
          width = 240, height = 38, frame_width = 0,
          fill_horizontal = 0, fill_vertical = 0,
          place_horizontal = 0.5, place_vertical = 0.5,
        }
        local errorNotice = f:static_text {
          title = LrView.bind { key = "noticeText", object = properties },
          tooltip = LrView.bind { key = "noticeText", object = properties },
          visible = LrView.bind { key = "noticeVisible", object = properties },
          width = math.min(540, session.imageAreaWidth), height = 60,
          alignment = "center", place_horizontal = 0.5, place_vertical = 0.5,
          text_color = LrColor(1, 0.25, 0.05),
          mouse_down = function()
            if not session.closing and properties.ready then properties.noticeVisible = false end
          end,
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
        local compact = session.imageAreaWidth / uiFactor < 1000
        local menuLabelWidth = compact and LrView.share("maskMenuLabel") or nil
        local menuWidth = compact and LrView.share("maskMenu") or nil
        local sliderLabelWidth = compact and LrView.share("maskSliderLabel") or nil
        local offsets = FocusPointPrefs.getControlOffsets()

        local qualityControl = f:row {
          place_vertical = 0.5,
          fill_horizontal = 0,
          margin = 0,
          spacing = 4,
          f:static_text {
            place_vertical = 0.5,
            title = "Quality:",
            width = menuLabelWidth,
            tooltip = "Select the resolution used to generate the Focus Mask.\nHigher quality provides more detail but requires more processing time.",
            fill_horizontal = 0,
          },
          f:column {
            place_vertical = 0.5,
            margin_top = offsets.menu,
            f:popup_menu {
              width = menuWidth,
              place_vertical = 0.5,
              fill_horizontal = 0,
              bind_to_object = properties,
              tooltip = "Select the resolution used to generate the Focus Mask.\nHigher quality provides more detail but requires more processing time.",
              value = LrView.bind { key = "quality", object = properties },
              enabled = LrView.bind { key = "qualityEnabled", object = properties },
              items = {
                { title = "Standard" .. NBSP .. NBSP, value = "Normal" },  -- prevent cut off when using a scale100 font on 4K monitors
                { title = "High", value = "High" },
                { title = "Max", value = "Max" },
              },
            },
          },
        }
        local sensitivityControl = f:row {
          place_vertical = 0.5,
          fill_horizontal = 0,
          margin = 0,
          spacing = 4,
          f:static_text {
            place_vertical = 0.5,
            title = "Sensitivity:",
            width = sliderLabelWidth,
            tooltip = "Adjust how much image detail is highlighted.\nHigher values include more areas; lower values highlight only stronger sharpness responses.",
            fill_horizontal = 0,
          },
          f:column {
            place_vertical = 0.5,
            margin_top = offsets.slider,
            f:slider {
              place_vertical = 0.5,
              fill_horizontal = 0,
              bind_to_object = properties,
              tooltip = "Adjust how much image detail is highlighted.\nHigher values include more areas; lower values highlight only stronger sharpness responses.",
              value = LrView.bind { key = "sensitivity", object = properties },
              min = LAP_SENSITIVITY_MIN,
              max = LAP_SENSITIVITY_MAX,
              integral = true,
              width = 100,
              enabled = LrView.bind {
                key = "sensitivityEnabled", object = properties,
              },
            },
          },
          f:static_text {
            place_vertical = 0.5,
            bind_to_object = properties,
            title = LrView.bind {
              key = "sensitivity",
              object = properties,
              transform = function(value) return tostring(value) end,
            },
            tooltip = "Adjust how much image detail is highlighted.\nHigher values include more areas; lower values highlight only stronger sharpness responses.",
            width = compact and 36 or 22,
            alignment = "center",
            fill_horizontal = 0,
          },
        }
        local showMaskControl = f:checkbox {
          place_vertical = 0.5,
          title = "Show Mask",
          tooltip = "Show or hide the Focus Mask overlay.",
          fill_horizontal = 0,
          bind_to_object = properties,
          value = LrView.bind { key = "showMask", object = properties },
          enabled = LrView.bind { key = "ready", object = properties },
        }
        local showFocusPointsControl = f:checkbox {
          place_vertical = 0.5,
          title = "Show Focus Points" .. NBSP,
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
          place_vertical = 0.5,
          fill_horizontal = 0,
          margin = 0,
          spacing = 4,
          f:static_text {
            place_vertical = 0.5,
            title = "Color:",
            width = menuLabelWidth,
            tooltip = "Select the color used for the Focus Mask overlay.",
            fill_horizontal = 0,
          },
          f:column {
            place_vertical = 0.5,
            margin_top = offsets.menu,
            f:popup_menu {
              width = menuWidth,
              place_vertical = 0.5,
              fill_horizontal = 0,
              bind_to_object = properties,
              tooltip = "Select the color used for the Focus Mask overlay.",
              value = LrView.bind { key = "color", object = maskState },
              enabled = LrView.bind { key = "colorEnabled", object = properties },
              items = FocusPointPrefs.maskColorItems(),
            },
          },
        }
        local opacityControl = f:row {
          place_vertical = 0.5,
          fill_horizontal = 0,
          margin = 0,
          spacing = 4,
          f:static_text {
            place_vertical = 0.5,
            title = "Opacity:",
            width = sliderLabelWidth,
            tooltip = "Adjust the opacity of the Focus Mask overlay.\nHigher values make the highlighted areas more pronounced.",
            fill_horizontal = 0,
          },
          f:column {
            place_vertical = 0.5,
            margin_top = offsets.slider,
            f:slider {
              place_vertical = 0.5,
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
          },
          f:static_text {
            place_vertical = 0.5,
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
        local resetButton = f:push_button {
          fill_horizontal = 0, place_vertical = 0.5,
          title = "Reset to Default",
          enabled = LrView.bind { key = "resetEnabled", object = properties },
          action = resetToDefault,
        }
        local closeButton = f:push_button {
          fill_horizontal = 0, place_vertical = 0.5,
          title = "    Close    ", -- Match the main floating viewer's native button sizing.
          action = function()
            if session.closing or not session.handles then return end
            requestClose(session)
            session.handles.close()
          end,
        }
        local sizeControl = WindowSizeControl.create(properties, "size", {
          min = 1, max = maxSize,
          label = LrView.bind { key = "sizeLabel", object = properties },
          buttonsEnabled = LrView.bind { key = "ready", object = properties },
          minusButtonTooltip = "Decrease window size",
          plusButtonTooltip  = "Increase window size",
          sliderTooltip = "Drag to select a window size. Analysis resolution stays the same.",
          sliderEnabled = LrView.bind { key = "sensitivityEnabled", object = properties },
          onStep = function(delta)
            if properties.ready and not session.closing then
              dialog.stepSize = math.max(1, math.min(maxSize, selectedSize() + delta))
              properties.size = dialog.stepSize
            end
          end,
        })
        local function gap() return f:spacer { width = 0, fill_horizontal = 1 } end
        local sideWidth = 128  -- at least as wide as the right control
        local header = f:row {
          margin_horizontal = 16, margin_vertical = 4, spacing = 8, fill_horizontal = 1,

          -- Match the right column so the size control stays centered.
          f:column {
            width = sideWidth,
            place_vertical = 0.5,
            f:picture {
              value = _PLUGIN:resourceId("assets/icons/camera.png"),
              width = 16, height = 16, frame_width = 0,
              tooltip = captureInfo and captureInfo.tooltip or "Capture Information",
              fill_horizontal = 0,
            },
          },

          f:spacer { fill_horizontal = 1 },
          f:column { place_vertical = 0.5, sizeControl },
          f:spacer { fill_horizontal = 1 },

          -- right side
          f:column {
            width = sideWidth,
            place_vertical = 0.5,
            f:row {
              fill_horizontal = 1,
              f:spacer { fill_horizontal = 1 },
              showFocusPointsControl,
            },
          },
        }
        local controlBar
        if not compact then
          controlBar = f:row {
            margin_horizontal = 16, margin_vertical = CONTROL_BAR_PADDING_Y,
            spacing = 16, fill_horizontal = 1,
            qualityControl, sensitivityControl, showMaskControl, colorControl,
            opacityControl, gap(), resetButton, closeButton,
          }
        else
          controlBar = f:column {
            margin_horizontal = 16, margin_vertical = 8, spacing = 8, fill_horizontal = 1,
            f:row { spacing = 8, fill_horizontal = 1,
              qualityControl, sensitivityControl, showMaskControl },
            f:row { spacing = 8, fill_horizontal = 1,
              colorControl, opacityControl, gap(), resetButton, closeButton },
          }
        end
        local imageArea = f:view {
          fill_horizontal = 0, fill_vertical = 0, place_horizontal = 0.5, place_vertical = 0.5,
          width  = session.imageAreaWidth  / uiFactor, height = session.imageAreaHeight / uiFactor,
          margin = 0, place = "overlapping",
          WIN_ENV and progress or imageView,
          errorNotice,
          WIN_ENV and imageView or progress,
        }
        return f:column {
          spacing = 0, header,
          f:column {
            spacing = 0, fill_horizontal = 1, fill_vertical = 1,
            f:spacer { fill_vertical = 1 },
            f:row { spacing = 0, fill_horizontal = 1, gap(), imageArea, gap() },
            f:spacer { fill_vertical = 1 },
          },
          controlBar,
        }
      end

      local replacement
      repeat
        local dialog = { alive = true }
        LrDialogs.presentFloatingDialog(_PLUGIN, {
          title = title, blockTask = true, resizable = false, save_frame = "FocusMaskFrame",
          contents = buildContents(dialog),
          onShow = function(handles)
            if session.closing or dialog.handles then return end
            dialog.handles, session.handles = handles, handles
            if replacement then
              local shown = clock()
              pluginPrefs.focusMaskWindowSize = session.size
              Log.logDebug("FocusMask", string.format(
                "%s size=%s display=%dx%d calls=%d prep_ms=%.1f close_show_ms=%.1f request_show_ms=%.1f mask=%s",
                session.id, properties.sizeLabel, session.displayWidth, session.displayHeight,
                replacement.callsUsed, (replacement.closedAt - replacement.startedAt) * 1000,
                (shown - replacement.closedAt) * 1000, (shown - replacement.startedAt) * 1000,
                LrPathUtils.leafName(properties.maskPath)))
            else
              local protect = LrTasks.canYield() and LrTasks.pcall or pcall
              local posted, postError = protect(runWorker, session, function()
                local ok, err = LrTasks.pcall(initialize)
                if not ok then failed(err) end
              end)
              if not posted then failed(postError) end
            end
            LrTasks.startAsyncTask(function() watchSize(dialog) end)
          end,
          windowWillClose = function()
            dialog.alive = false
            if not dialog.target then requestClose(session) end
            session.handles = nil
          end,
        })
        dialog.alive = false
        replacement = dialog.target
        if replacement and not session.closing then
          for _, key in ipairs { "size", "imageAreaWidth", "imageAreaHeight", "pictureWidth",
              "pictureHeight", "displayWidth", "displayHeight", "markerGeometry" } do
            session[key] = replacement[key]
          end
          properties.size = session.size
          properties.sizeLabel = FocusPointPrefs.focusMaskSize(session.size).name
          properties.imagePath = replacement.image
          properties.compositePaths = replacement.variants
          properties.compositePath = replacement.variants[properties.color]
          properties.displayPath = replacement.path
          syncColor()
        end
      until session.closing or not replacement
      requestClose(session)
    end)

  end)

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
    return false, errorText
  end
  return true
end

return FocusMask
