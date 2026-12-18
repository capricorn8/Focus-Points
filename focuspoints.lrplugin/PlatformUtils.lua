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
  PlatformUtils.lua

  Centralized platform and feature-availability checks. macOS system queries
  are run only from an asynchronous Lightroom task and their results are cached
  for the lifetime of this loaded module.
------------------------------------------------------------------------------]]
local PlatformUtils = {}

local LrFileUtils = import 'LrFileUtils'
local LrPathUtils = import 'LrPathUtils'
local LrTasks = import 'LrTasks'
local LrUUID = import 'LrUUID'

local GlobalDefs = require 'GlobalDefs'
local Log = require 'Log'

local SYSCTL_PATH = '/usr/sbin/sysctl'
local SW_VERS_PATH = '/usr/bin/sw_vers'
local initialized = false
local initializing = false
local platformInfo
local focusMaskAvailability
local imageMagickAvailability

-- Save only the one-time probes and decisions. A viewer log can be reset
-- after the preferences panel has already populated the module caches.
local probeDetails = {}
local function recordProbe(message)
  if MAC_ENV then
    probeDetails[#probeDetails + 1] = message
    Log.logDebug('Platform', message)
  end
end

local function componentExists(path)
  local exists = LrFileUtils.exists(path)
  recordProbe("Component path=" .. path .. " exists=" .. tostring(exists))
  return exists
end

-- This source revision selects one layout. Never probe the other layout.
local activeLayout = 1
local processorPaths = {
  windows = 'FocusMaskProcessor/windows-x86_64/FocusMaskProcessor.exe',
  macos = 'FocusMaskProcessor/macos-arm64/FocusMaskProcessor',
}
local layouts = {
  [1] = {
    exiftool = { windows = 'exiftool.exe', macos = 'exiftool/exiftool' },
    imagemagick = { windows = 'ImageMagick/magick.exe', macos = 'ImageMagick/macos-arm64/bin/magick' },
    processor = processorPaths,
  },
  [2] = {
    exiftool = { windows = 'ExifTool/windows-x86_64/exiftool.exe', macos = 'ExifTool/macos-perl/exiftool' },
    imagemagick = { windows = 'ImageMagick/windows-x86_64/bin/magick.exe', macos = 'ImageMagick/macos-arm64/bin/magick' },
    processor = processorPaths,
  },
}

function PlatformUtils.componentPath(component, layout)
  local paths = assert(layouts[layout or activeLayout], 'Unsupported component layout')
  local host = WIN_ENV and 'windows' or MAC_ENV and 'macos'
  local relative = assert(paths[component] and paths[component][host], 'Unsupported host or component')
  local path = LrPathUtils.child(_PLUGIN.path, 'bin')
  for part in relative:gmatch('[^/]+') do path = LrPathUtils.child(path, part) end
  return path
end

-- Perl is independent of native ARM64 availability, including on Intel Macs.
function PlatformUtils.getExifToolPath()
  local path = PlatformUtils.componentPath('exiftool')
  if LrFileUtils.exists(path) == 'file' then return path end
  local reason = 'Bundled ExifTool is missing: ' .. path
  Log.logError('Platform', reason)
  return nil, reason
end

local function trim(value)
  return (string.gsub(value or '', '^%s*(.-)%s*$', '%1'))
end

local function shellQuote(value)
  return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

local function queryMacCommand(command)
  local tempPath = LrPathUtils.getStandardFilePath('temp')
  local outputPath = LrPathUtils.child(tempPath,
    'focuspoints-platform-' .. LrUUID.generateUUID() .. '.txt')
  local commandLine = command .. ' > ' .. shellQuote(outputPath) .. ' 2>&1'
  local executeOk, resultCode = LrTasks.pcall(LrTasks.execute, commandLine)
  local output = LrFileUtils.readFile(outputPath)
  recordProbe(string.format("Query %s executeOk=%s result=%s raw=%q",
    command, tostring(executeOk), tostring(resultCode), tostring(output)))
  local cleanupOk, cleanupResult = true, true
  if LrFileUtils.exists(outputPath) then
    cleanupOk, cleanupResult = pcall(LrFileUtils.delete, outputPath)
  end
  if not cleanupOk or not cleanupResult then
    Log.logWarn('Platform', 'Unable to remove temporary platform-query output: ' ..
      outputPath)
  end

  if not executeOk then
    return nil, 'Lightroom could not run ' .. command .. ': ' .. tostring(resultCode)
  end
  if resultCode ~= 0 then
    return nil, command .. ' failed (exit code ' .. tostring(resultCode) .. '): ' ..
      trim(output)
  end
  if not output or trim(output) == '' then
    return nil, command .. ' returned no output'
  end
  return trim(output)
end

local function evaluateMacCompatibility(armCapability, versionText, queryError)
  if not armCapability then
    return false, 'Unable to determine platform compatibility.', {
      armCapability = nil,
      macOSVersion = versionText,
      queryError = queryError,
    }
  end
  if armCapability == '0' then
    return false, 'Requires an Apple Silicon Mac.', {
      armCapability = armCapability,
      macOSVersion = versionText,
    }
  end
  if armCapability ~= '1' then
    return false, 'Unable to determine platform compatibility.', {
      armCapability = armCapability,
      macOSVersion = versionText,
      queryError = queryError,
    }
  end

  local major, minor = string.match(versionText or '', '^%s*(%d+)%.(%d+)')
  major, minor = tonumber(major), tonumber(minor)
  if not major then
    return false, 'Unable to determine platform compatibility.', {
      armCapability = armCapability,
      macOSVersion = versionText,
      queryError = queryError,
    }
  end
  if major < 14 then
    return false, 'Requires macOS 14 or later.', {
      armCapability = armCapability,
      macOSVersion = versionText,
    }
  end
  return true, nil, {
    armCapability = armCapability,
    macOSVersion = versionText,
  }
end

local function detectMacPlatform()
  local armCapability, armError = queryMacCommand(
    SYSCTL_PATH .. ' -n hw.optional.arm64')
  local versionText, versionError = queryMacCommand(
    SW_VERS_PATH .. ' -productVersion')
  local queryError
  if not armCapability then queryError = armError end
  if not versionText then
    queryError = queryError and (queryError .. '; ' .. versionError) or versionError
  end

  local compatible, reason, details = evaluateMacCompatibility(
    armCapability, versionText, queryError)
  details.platform = 'macOS'
  details.compatible = compatible
  details.reason = reason
  return details
end

local function logPlatformInfo(info)
  if info.platform == 'Windows' then
    Log.logInfo('Platform', 'Detected Windows; platform compatibility: supported.')
  elseif info.platform == 'macOS' then
    Log.logInfo('Platform', string.format(
      'Detected macOS; Apple Silicon capability=%s, version=%s, platform compatibility=%s%s',
      tostring(info.armCapability or 'unknown'),
      tostring(info.macOSVersion or 'unknown'),
      info.compatible and 'supported' or 'unsupported',
      info.reason and (': ' .. info.reason) or ''))
    if info.queryError then
      Log.logWarn('Platform', 'macOS compatibility query detail: ' .. info.queryError)
    end
  else
    Log.logWarn('Platform', 'Unable to determine a supported operating system.')
  end
end

-- Called immediately after the viewer resets its log. Do not execute shell
-- commands or recheck files here, since these are the original probe results.
function PlatformUtils.logCachedAvailability()
  if not MAC_ENV or not initialized then return end
  Log.logDebug('Platform', 'Restoring cached platform diagnostics after log reset')
  for _, message in ipairs(probeDetails) do
    Log.logDebug('Platform', 'Cached: ' .. message)
  end
  logPlatformInfo(platformInfo)
  local function report(name, cache, source)
    if not cache then return end
    local decision = cache[1] and ('available (' .. source .. ')')
      or ('unavailable (' .. tostring(cache[2]) .. ')')
    Log.logInfo('Platform', name .. ' availability: ' .. decision .. ' [cached]')
  end
  report('ImageMagick', imageMagickAvailability, 'bundled executable')
  local processor = focusMaskAvailability and focusMaskAvailability[3]
  report('Focus Mask', focusMaskAvailability,
    processor and processor.kind == 'python' and 'Python fallback' or 'bundled processor')
end

-- macOS detection must be called from an LrTasks asynchronous task. Windows is
-- resolved synchronously and never invokes the macOS system commands.
function PlatformUtils.initialize()
  if MAC_ENV then
    Log.logDebug('Platform', 'initialize: ' .. (initialized and 'cache hit'
      or initializing and 'waiting for detection' or 'cache miss'))
  end
  if initialized then return platformInfo end
  -- Windows needs no external platform query. Resolve it synchronously so
  -- settings/UI callers never depend on an initialization task having run.
  if WIN_ENV then
    platformInfo = { platform = 'Windows', compatible = true }
    initialized = true
    logPlatformInfo(platformInfo)
    return platformInfo
  end
  if initializing then
    while initializing do LrTasks.yield() end
    return platformInfo
  end

  initializing = true
  local detectOk, detectedInfo = LrTasks.pcall(function()
    if WIN_ENV then
      return { platform = 'Windows', compatible = true }
    elseif MAC_ENV then
      return detectMacPlatform()
    end
    return {
      platform = 'unknown',
      compatible = false,
      reason = 'Unable to determine platform compatibility.',
    }
  end)
  if detectOk then
    platformInfo = detectedInfo
  else
    platformInfo = {
      platform = MAC_ENV and 'macOS' or 'unknown',
      compatible = false,
      reason = 'Unable to determine platform compatibility.',
      queryError = tostring(detectedInfo),
    }
  end
  initialized = true
  initializing = false
  logPlatformInfo(platformInfo)
  return platformInfo
end

function PlatformUtils.getPlatformInfo()
  if WIN_ENV and not initialized then
    PlatformUtils.initialize()
  end
  if not initialized then
    return nil, 'Platform compatibility has not been determined yet.'
  end
  return platformInfo
end

-- Returns availability, explanation, and the processor command description.
-- The command description is consumed by FocusMask.lua so its launch choice
-- cannot disagree with the UI availability check.
function PlatformUtils.getFocusMaskAvailability()
  if MAC_ENV then
    Log.logDebug('Platform', 'Focus Mask: ' .. (not initialized and 'platform pending'
      or focusMaskAvailability and 'cache hit' or 'cache miss'))
  end
  if WIN_ENV and not initialized then
    PlatformUtils.initialize()
  end
  if not initialized then
    return nil, 'Platform compatibility has not been determined yet.'
  end
  if focusMaskAvailability then
    return focusMaskAvailability[1], focusMaskAvailability[2], focusMaskAvailability[3]
  end
  if not platformInfo.compatible then
    focusMaskAvailability = { false, platformInfo.reason or
      'Unable to determine platform compatibility.' }
    Log.logInfo('Platform', 'Focus Mask availability: unavailable (' ..
      tostring(focusMaskAvailability[2]) .. ')')
    return focusMaskAvailability[1], focusMaskAvailability[2]
  end

  local bundledProcessor = PlatformUtils.componentPath('processor')
  local scriptPath = LrPathUtils.child(_PLUGIN.path, 'FocusMaskResize.py')

  if componentExists(bundledProcessor) then
    focusMaskAvailability = { true, nil,
      { kind = 'bundled', path = bundledProcessor } }
    Log.logInfo('Platform', 'Focus Mask availability: available (bundled processor).')
    return focusMaskAvailability[1], focusMaskAvailability[2], focusMaskAvailability[3]
  end

  -- GlobalDefs.DEBUG is true only for the .lrdevplugin suffix.
  local allowPythonFallback = GlobalDefs.DEBUG
  if allowPythonFallback and componentExists(scriptPath) then
    focusMaskAvailability = { true, nil, { kind = 'python', path = scriptPath } }
    Log.logInfo('Platform', 'Focus Mask availability: available (Python fallback).')
    return focusMaskAvailability[1], focusMaskAvailability[2], focusMaskAvailability[3]
  end

  focusMaskAvailability = { false, 'Focus Mask processor is missing: ' .. bundledProcessor }
  Log.logInfo('Platform', 'Focus Mask availability: unavailable (' ..
    focusMaskAvailability[2] .. ')')
  return focusMaskAvailability[1], focusMaskAvailability[2]
end

-- Operational failures affect only this module lifetime, never preferences.
function PlatformUtils.disableImageMagick(reason)
  imageMagickAvailability = { false, reason }
  Log.logWarn('Platform', 'ImageMagick disabled until reload: ' .. reason)
end

-- Preview Image and Export Image share this check. It deliberately has its
-- own component result/cache so missing ImageMagick never affects Focus Mask.
-- Returns availability, explanation, and the bundled executable path.
function PlatformUtils.getImageMagickAvailability()
  if MAC_ENV then
    Log.logDebug('Platform', 'ImageMagick: ' .. (not initialized and 'platform pending'
      or imageMagickAvailability and 'cache hit' or 'cache miss'))
  end
  if WIN_ENV and not initialized then
    PlatformUtils.initialize()
  end
  if not initialized then
    return nil, 'Platform compatibility has not been determined yet.'
  end
  if imageMagickAvailability then
    return imageMagickAvailability[1], imageMagickAvailability[2],
      imageMagickAvailability[3]
  end
  if not platformInfo.compatible then
    imageMagickAvailability = { false, platformInfo.reason or
      'Unable to determine platform compatibility.' }
    Log.logInfo('Platform', 'ImageMagick availability: unavailable (' ..
      tostring(imageMagickAvailability[2]) .. ')')
    return imageMagickAvailability[1], imageMagickAvailability[2]
  end

  local executable = PlatformUtils.componentPath('imagemagick')

  if componentExists(executable) == "file" then
    imageMagickAvailability = { true, nil, executable }
    Log.logInfo('Platform', 'ImageMagick availability: available (bundled executable).')
    return imageMagickAvailability[1], imageMagickAvailability[2],
      imageMagickAvailability[3]
  end

  imageMagickAvailability = { false, 'Bundled ImageMagick is missing: ' .. executable }
  Log.logInfo('Platform', 'ImageMagick availability: unavailable (' ..
    imageMagickAvailability[2] .. ')')
  return imageMagickAvailability[1], imageMagickAvailability[2]
end

-- Pure policy function kept public for lightweight validation and future
-- callers; it does not execute system commands.
function PlatformUtils.evaluateMacCompatibility(armCapability, versionText, queryError)
  return evaluateMacCompatibility(armCapability, versionText, queryError)
end

return PlatformUtils
