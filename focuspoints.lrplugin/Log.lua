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
  Log.lua

  Purpose of this module:
  Add a logging facility to the plugin.
  Write FocusPoints.log in Lightroom Classic's log folder using Lua memory batches.
------------------------------------------------------------------------------]]
local Log = {}

-- Imported LR namespaces
local LrApplication    = import  'LrApplication'
local LrFileUtils      = import  'LrFileUtils'
local LrDate           = import  'LrDate'
local LrPathUtils      = import  'LrPathUtils'
local LrPrefs          = import  'LrPrefs'
local LrSystemInfo     = import  'LrSystemInfo'

-- Required Lua definitions
local GlobalDefs       = require 'GlobalDefs'
local KeyboardLayout   = require 'KeyboardLayout'

local logName   = "FocusPoints"
local newline = WIN_ENV and "\r\n" or "\n"

-- The SDK and the development toolkit can load Log.lua through different
-- require caches. Share one writer in the plugin's Lua environment.
_G.focusPointsLogWriter = _G.focusPointsLogWriter or {}
local writer = _G.focusPointsLogWriter
local batchLimit = 16 * 1024
writer.entries = writer.entries or {}
writer.bytes = writer.bytes or 0

-- File methods can return nil plus an error or raise an exception.
-- Avoid repeated failing I/O until the next reset. Never log recursively.
local function checkFileResult(ok, result, detail)
  if ok and result then return true end
  writer.failure = tostring((ok and detail or result) or "Log file unavailable")
  return false
end

function Log.getFailure()
  return writer.failure
end

local function openFile()
  local path = Log.getLogFileName()
  local folder = LrPathUtils.parent(path)
  if not LrFileUtils.exists(folder) then
    local ok, err = LrFileUtils.createAllDirectories(folder)
    if not ok then return nil, err end
  end
  return io.open(path, "ab")
end

-- Only synchronous file I/O occurs while the local handle is live.
-- Never replay a possibly partial batch after a write or close failure.
function Log.flush()
  if writer.bytes == 0 then return end
  local batch = table.concat(writer.entries)
  writer.entries, writer.bytes = {}, 0
  local ok, file, err = pcall(openFile)
  if not checkFileResult(ok, file, err) then return end
  local wrote, result, detail = pcall(file.write, file, batch)
  local closed, status, reason = pcall(file.close, file)
  if checkFileResult(wrote, result, detail) then
    checkFileResult(closed, status, reason)
  end
end

function Log.close()
  Log.flush()
end

local function writeEntry(level, message)
  local timestamp = LrDate.timeToUserFormat(LrDate.currentTime(), "%m/%d/%Y %H:%M:%S")
  local severity = level == "FULL" and "DEBUG" or level
  local entry = timestamp .. " " .. severity .. "\t" .. message .. newline
  writer.entries[#writer.entries + 1] = entry
  writer.bytes = writer.bytes + #entry
  return true
end

Log.warningsEncountered = nil
Log.errorsEncountered   = nil

--[[----------------------------------------------------------------------------

  Logging functions. You are provided 5 levels of logging.
  Wisely choose the level of the message you want to report to prevent to much messages.

  Typical use cases:
  - logDebug: Informations diagnostically helpful to people (developers, IT, sysadmins, etc.)
  - logInfo:  Informations generally useful to log (service start/stop, configuration assumptions, etc)
  - logWarn:  Informations about an unexpected state that won't generate a problem
  - logError: An error which is fatal to the operation

  All these methods expects 2 parameters:
  - group:    a logical grouping string (limited to 20 chars and converted to upper case)
              to make it easier to find the messages you are looking for
  - message:  the message to be logged

  Examples:
  A call to logDebug("ExifUtils", "Searching for 'AF Point Used'") will result in the following log entry:
     EXIFUTILS | Searching for 'AF Point Used'
  A call to logWarn("FUJIDELEGATE", "Face recognition algorithm returned an unexcepted value")
  will result in the following log entry:
     FUJIDELEGATE | Face recognition algorithm returned an unexcepted value
------------------------------------------------------------------------------]]

--[[----------------------------------------------------------------------------
  private void
  doLog(int level, string group, string message)

  Writes a 'message' classified by 'level' and 'group' to the log file.
  Messages with a higher 'level' than that set for the 'Logging' user will be ignored.
  E.g. if the 'Logging' setting is ERROR, no WARN or INFO messages will be logged.
------------------------------------------------------------------------------]]
local function doLog(level, group, message)
  local levels = {
    NONE  = 0,
    ERROR = 1,
    WARN  = 2,
    INFO  = 3,
    AUTO  = 5,  -- AUTO includes ERROR, WARN and INFO entries
    DEBUG = 7,
    FULL  = 9
  }

  -- Looking for the prefs
  local prefs = LrPrefs.prefsForPlugin( nil )
  if prefs.loggingLevel == nil or levels[prefs.loggingLevel] == nil then
    prefs.loggingLevel = "AUTO"
  end

  local prefsLevel = levels[prefs.loggingLevel]
  local msgLevel = levels[level]

  if prefsLevel == 0 or msgLevel == nil or msgLevel > prefsLevel then
    -- Unknown message log level or level set in preferences higher
    -- No need to log this one, return
    return
  end

  local str = string.format("%20s | %s", string.upper(string.sub(group, 1, 20)), message)
  if writer.failure then return end
  if not checkFileResult(pcall(writeEntry, level, str)) then
    Log.close()
  elseif writer.bytes >= batchLimit or level == "WARN" or level == "ERROR" then
    Log.flush()
  end
end

--[[----------------------------------------------------------------------------
  public void
  logFull(string group, string message)

  Logs a FULL level message classified by 'group'
------------------------------------------------------------------------------]]
function Log.logFull(group, message)
  doLog("FULL", group, message)
end

--[[----------------------------------------------------------------------------
  public void
  logDebug(string group, string message)

  Logs a DEBUG level message classified by 'group'
------------------------------------------------------------------------------]]
function Log.logDebug(group, message)
  doLog("DEBUG", group, message)
end

--[[----------------------------------------------------------------------------
  public void
  logInfo(string group, string message)

  Logs a INFO level message classified by 'group'
------------------------------------------------------------------------------]]
function Log.logInfo(group, message)
  doLog("INFO", group, message)
end

--[[----------------------------------------------------------------------------
  public void
  logWarn(string group, string message)

  Logs a WARN level message classified by 'group'
------------------------------------------------------------------------------]]
function Log.logWarn(group, message)
  doLog("WARN", group, message)
  Log.warningsEncountered = true
end

--[[----------------------------------------------------------------------------
  public void
  logError(string group, string message)

  Logs a ERROR level message classified by 'group'
------------------------------------------------------------------------------]]
function Log.logError(group, message)
  doLog("ERROR", group, message)
  Log.errorsEncountered = true
end

--[[----------------------------------------------------------------------------
  public string
  getLogFileName()

  Retrieves the full path name of the plugin log file.
  The path is available even before the first qualifying message.

  LrC 14 logs interface note (Oct 2024):
  Keep the original SDK logfile locations for support and troubleshooting.
  The timestamps are no longer appended to the folders. The updated locations are:
  Win: C:\Users\<user>\AppData\Local\Adobe\Lightroom\Logs\LrClassicLogs\
  Mac: /Users/<user>/Library/Logs/Adobe/Lightroom/LrClassicLogs/
  Before LrC 14, plugin logfiles have been stored under Documents/LrClassicLogs
  on both WIN and MAC computers.
------------------------------------------------------------------------------]]
function Log.getLogFileName()
  local userHome = LrPathUtils.getStandardFilePath("home")
  local logFolder
  if (LrApplication.versionTable().major < 14) then
    if WIN_ENV then
      logFolder = "\\Documents\\LrClassicLogs\\"
    else
      logFolder = "/Documents/LrClassicLogs/"
    end
  else
    if WIN_ENV then
        logFolder = "\\AppData\\Local\\Adobe\\Lightroom\\Logs\\LrClassicLogs\\"
      else
        logFolder = "/Library/Logs/Adobe/Lightroom/LrClassicLogs/"
    end
  end
  Log.fileName = LrPathUtils.child(userHome, LrPathUtils.child(logFolder, logName .. ".log"))
  return Log.fileName
end

--[[----------------------------------------------------------------------------
  public boolean
  fileExists()

  Returns true if a log file exists.
------------------------------------------------------------------------------]]
function Log.fileExists()
  Log.flush()
  local ok, exists = pcall(LrFileUtils.exists, Log.getLogFileName())
  if not ok then
    writer.failure = tostring(exists)
    return false
  end
  return exists
end

--[[----------------------------------------------------------------------------
  public void
  delete()

  Delete/reset log file. Called during Log.initialize().
------------------------------------------------------------------------------]]
function Log.delete()
  Log.close()
  writer.failure = nil
  local path = Log.getLogFileName()
  if Log.fileExists() then
    local ok, deleted = pcall(LrFileUtils.delete, path)
    if not ok or not deleted then
      Log.logWarn("Utils", "Error deleting log file " .. path)
    end
  end
end

--[[----------------------------------------------------------------------------
  public void
  sysInfo()

  Output logfile header with system level information. Called during Log.initialize()
------------------------------------------------------------------------------]]
function Log.sysInfo()
  local prefs = LrPrefs.prefsForPlugin( nil )
  local osName = ""
  local function pluginMode()
    if prefs.secondScreenMode then
      return " in 'Second Screen' mode "
    else
      return ""
    end
  end

  if not WIN_ENV then
    osName = "macOS "
  end
  Log.logInfo("System", "'" .. (prefs.loggingLevel or "AUTO") .. "' logging to " .. Log.getLogFileName())
  Log.logInfo("System",
    string.format("Running plugin version %s%s in Lightroom Classic %s.%s on %s%s",
      GlobalDefs.pluginDetailedVersion, pluginMode(), LrApplication.versionTable().major, LrApplication.versionTable().minor,
      osName, LrSystemInfo.osVersion()))
  if prefs.keyboardLayout then
    Log.logInfo(
      "System",
      "Keyboard layout (user setting): '" .. KeyboardLayout.layoutById[prefs.keyboardLayout].label .. "'")
  end
end

--[[----------------------------------------------------------------------------
  public void
  resetErrorsWarnings()

  Reset indicator flags for errors/warnings encountered
------------------------------------------------------------------------------]]
function Log.resetErrorsWarnings()
  Log.warningsEncountered = nil
  Log.errorsEncountered   = nil
end

--[[----------------------------------------------------------------------------
  public void
  initialize()

  Initialize/reset log handling for processing of next image:
  - Delete previous log file
  - Reset indicator flags for errors/warnings encountered
  - Open new logfile and write system info header
------------------------------------------------------------------------------]]
function Log.initialize()
  Log.delete()
  Log.resetErrorsWarnings()
  Log.sysInfo()
end

return Log
