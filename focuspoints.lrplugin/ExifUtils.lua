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
  ExifUtils.lua

  Purpose of this module:
  Helper functions to
  - Read metadata from file using ExifTool
  - Process and parse metadata

------------------------------------------------------------------------------]]
local ExifUtils = {}

-- Imported LR namespaces
local LrFileUtils       = import  'LrFileUtils'
local LrPathUtils       = import  'LrPathUtils'
local LrStringUtils     = import  'LrStringUtils'
local LrTasks           = import  'LrTasks'

-- Required Lua definitions
local DefaultDelegates  = require 'DefaultDelegates'
local Log               = require 'Log'
local Utils             = require 'Utils'

ExifUtils.metaKeyExifToolVersion = "ExifTool Version Number"
ExifUtils.metaValueNA            = "N/A"
ExifUtils.metaValueNone          = "(NONE)"

-- Local variables -------------------------------------------------------------
local PlatformUtils = require 'PlatformUtils'
local exiftoolConfigFile = LrPathUtils.child( _PLUGIN.path, "ExifTool.config" )

--[[----------------------------------------------------------------------------
  public string
  findValue(table metadata, string key)

  Returns the value of "key" within the metadata table,
  Returns nil if key was not found or value is "(none)" or "n/a".

  metadataTable - the metadata key/value table
  key - the tag name to be searched for
  Returns value of the tag
------------------------------------------------------------------------------]]
function ExifUtils.findValue(metadata, key)
  if key then
    for k, v in pairs(metadata) do
      -- search for exact match
      if (k == key) then
        -- even though we don't return them as a result, we'll log (none) and n/a entries
        Log.logDebug("ExifUtils", "Searching for " .. key .. " -> " .. v)
        if v and string.upper(v) ~= ExifUtils.metaValueNone
             and string.upper(v) ~= ExifUtils.metaValueNA then
          -- this is the only way out with a result!
          return v
        end
      end
    end
    Log.logDebug("ExifUtils", "Searching for " .. key .. " returned nothing")
  end
  return nil
end

--[[----------------------------------------------------------------------------
  public string
  findFirstMatchingValue(metadata, keys)

  Returns the first value of "keys" that could be found within the metadata table.
  Returns nil if no key was not found or value is "(none)" or "n/a".

  metadata - the metadata key/value table
  keys - the keys to be search for in order of importance
  return 1. value of the first key match, 2. which key was used
------------------------------------------------------------------------------]]
function ExifUtils.findFirstMatchingValue(metadata, keys)
  local exifValue
  for key, value in pairs(keys) do          -- value in the keys table is the current exif keyword to be searched
    exifValue = metadata[value]
    if exifValue and string.upper(exifValue) ~= ExifUtils.metaValueNone
                 and string.upper(exifValue) ~= ExifUtils.metaValueNA then
      Log.logDebug("ExifUtils", "Searching for " .. value .. " -> " .. exifValue)
      return exifValue, keys[key]
    end
  end
  Log.logDebug("ExifUtils", "Searching for { " .. table.concat(keys, " ") .. " } returned nothing")
  return nil
end

local function validPath(s)
  if not s or s == "" or s:find("[%z\r\n]") or s:find("^%s") or s:sub(1,3) == "\239\187\191" then return false end
  local i = 1
  while i <= #s do
    local a, b = s:byte(i, i+1)
    local n = a < 128 and 1 or a < 194 and 0 or a < 224 and 2 or a < 240 and 3 or a < 245 and 4 or 0
    if n == 0 or i+n-1 > #s then return false end
    for j = i+1, i+n-1 do
      if s:byte(j) < 128 or s:byte(j) > 191 then return false end
    end
    if (a == 224 and b < 160) or (a == 237 and b >= 160)
      or (a == 240 and b < 144) or (a == 244 and b >= 144) then return false end
    i = i+n
  end
  return true
end

-- Windows receives one literal UTF-8 path per argument file. Each request
-- owns the sibling of its UUID output file until ExifTool returns.
local function executeExifTool(cmd, output, path)
  if not WIN_ENV then return LrTasks.execute(cmd) end
  local arg, handle
  local ok, rc = LrTasks.pcall(function()
    assert(validPath(path), "Invalid UTF-8 or unsafe argument line")
    local target = output .. ".args"
    assert(not LrFileUtils.exists(target), "Argument filename collision")
    handle = assert(io.open(target, "wb"))
    arg = target
    assert(handle:write(path, "\n"))
    assert(handle:close())
    handle = nil
    assert(LrFileUtils.readFile(arg) == path .. "\n", "Argument byte mismatch")
    return LrTasks.execute(cmd)
  end)
  if handle then pcall(function() handle:close() end) end
  if arg then
    local removed, detail = LrTasks.pcall(function()
      if LrFileUtils.exists(arg) then assert(LrFileUtils.delete(arg)) end
      assert(not LrFileUtils.exists(arg), "Still present")
    end)
    if not removed then
      Log.logWarn("ExifUtils", "Unable to delete " .. arg .. " (" .. tostring(detail) .. ")")
    end
  end
  if not ok then
    Log.logError("ExifUtils", "ExifTool invocation failed: " .. tostring(rc))
    return -1
  end
  return rc
end

--[[----------------------------------------------------------------------------
  public string
  getBinaryValue(table photo, string key)

  Retrieves the value for an EXIF tag in binary mode.
  Returns nil if key was not found or value is "(none)" or "n/a".

  This is useful for tags, where ExifTool produces a simplified or shortened output,
  e.g. AFPointSelected or FaceDetectArea for Olympus cameras.
  This is alst uses by 'Straighten Images', which requires only a single tag (RollAngle).

  Note: This function requires a separate call to ExifTool, which affects runtime performance.
------------------------------------------------------------------------------]]
function ExifUtils.getBinaryValue(photo, key)
  local path = photo:getRawMetadata("path")
  local output = Utils.getTempFileName()
  local singleQuoteWrap = '\'"\'"\''
  local cmd, result, rc

  if key then
    local exiftool = PlatformUtils.getExifToolPath()
    if not exiftool then return nil, -1 end
    -- Compose the command line string
    -- Unlike searching the ExifTool listing output, when asking for a specific key its name must have no blanks
    key = string.gsub(key, " ", "")
    if WIN_ENV then
      -- windows needs " around the entire command and then " around each path
      cmd = '""' .. exiftool .. '" -u -b -' .. key .. ' -charset filename=UTF8 -@ "' .. output .. '.args" > "' .. output .. '""'
    else
      exiftool = string.gsub(exiftool, "'", singleQuoteWrap)
      path = string.gsub(path, "'", singleQuoteWrap)
      cmd = "'" .. exiftool .. "' -u -b -" .. key .. " '" .. path .. "' > '" .. output .. "'"
    end

    Log.logDebug("ExifUtils", "ExifTool command: " .. cmd)

    -- Call ExifTool to output key's value in binary format
    rc = executeExifTool(cmd, output, path)
    if rc == 0 then
      -- Read redirected stdout from temp file to save output
      result = LrFileUtils.readFile(output)
      Log.logDebug("ExifUtils", "Binary mode (-b) value for " .. key .. " -> " .. result)
    else
      Log.logDebug("ExifUtils", "ExifTool command failed (rc=" .. rc ..") : " .. cmd)
    end

    -- Clean up: remove the temp file
    if LrFileUtils.exists(output) and not LrFileUtils.delete(output) then
      Log.logWarn("Utils", "Unable to delete ExifTool output file " .. output)
    end

    -- do not return "", "n/a" or "(none)" as a result
    if result and (result == "" or string.upper(result) == ExifUtils.metaValueNone or
                                   string.upper(result) == ExifUtils.metaValueNA)  then
      result = nil
    end
  end

  return result, rc
end

--[[----------------------------------------------------------------------------
  public string
  getMetadataFileName()

  Returns the name of the temporary file used to store the output of ExifTool.
------------------------------------------------------------------------------]]
function ExifUtils.getMetadataFileName()
  -- Kept for compatibility with callers that need the most recent metadata
  -- output file. Prefer the filename returned by readMetadata() when possible.
  return ExifUtils.lastMetadataFileName
end

--[[----------------------------------------------------------------------------
  public string
  filterInput(string str)

  TODO
------------------------------------------------------------------------------]]
function ExifUtils.filterInput(str)
  local result = string.gsub(str, "[^a-zA-Z0-9 ,\\./;'\\<>\\?:\\\"\\{\\}\\|!@#\\$%\\^\\&\\*\\(\\)_\\+\\=-\\[\\]~`]", "?");
  return result
end

--[[----------------------------------------------------------------------------
  public string cmd, string outputFileName
  getExifCmd(table targetPhoto, boolean includeGroupNames)

  Depending on the OS (WIN or MAC), the ExifTool command line is built to read
  metadata from the photo's image file and write the output to a text file.
  Returns the command line string and the name of the output file.
------------------------------------------------------------------------------]]
local function getExifCmd(targetPhoto, includeGroupNames, metadataFileName)
  local exiftool = PlatformUtils.getExifToolPath()
  if not exiftool then return nil, metadataFileName end
  local configPath = exiftoolConfigFile
  local path = targetPhoto:getRawMetadata("path")
  local singleQuoteWrap = '\'"\'"\''
  local focusPointOptions = '-a -u -sort --XMP-crs:all --XMP-crss:all'
  local metadataOptions   = '-a -u -sort -G1 --XMP-crs:all --XMP-crss:all'
  local options
  local cmd

  if includeGroupNames then
    options = metadataOptions
  else
    options = focusPointOptions
  end
  if WIN_ENV then
    cmd = string.format(
      '""%s" -config "%s" %s -charset filename=UTF8 -@ "%s.args" > "%s""',
      exiftool, configPath, options, metadataFileName, metadataFileName)
  else
    exiftool           = string.gsub(exiftool,           "'", singleQuoteWrap)
    configPath = string.gsub(configPath, "'", singleQuoteWrap)
    path               = string.gsub(path,               "'", singleQuoteWrap)
--  cmd = "'".. exiftool .. "'" .. options .. "'" .. path .. "' > '" .. metadataFileName .. "'"
    cmd = string.format(
      "'%s' -config '%s' %s '%s' > '%s'",
      exiftool, configPath, options, path, metadataFileName)
  end

  Log.logDebug("ExifUtils", "ExifTool command: " .. cmd)
  return cmd, metadataFileName, path
end

--[[----------------------------------------------------------------------------
  public string
  readMetadata(table targetPhoto, boolean includeGroupNames)

  Use the ExifTool command to read the metadata from the image file and write the
  output to a text file.
  Returns the output as string or nil in case of error
------------------------------------------------------------------------------]]
function ExifUtils.readMetadata(targetPhoto, includeGroupNames)
  -- Each invocation needs its own output file: Lightroom may run multiple
  -- plugin tasks at once, and a shared file can be overwritten or deleted by
  -- another metadata read.
  local metadataFileName = Utils.getTempFileName()
  ExifUtils.lastMetadataFileName = metadataFileName
  local cmd, outputFileName, photoPath = getExifCmd(targetPhoto, includeGroupNames, metadataFileName)
  if not cmd then return nil, outputFileName end
  local rc = executeExifTool(cmd, outputFileName, photoPath)

  if rc ~= 0 then
    -- something went wrong
    local errorText = "FATAL error: unable to read photo metadata (ExifTool rc=" .. rc .. ")"
    Log.logError("ExifUtils", errorText)
    return nil, outputFileName
  else
    local fileInfo = LrFileUtils.readFile(outputFileName)
    return fileInfo, outputFileName
  end
end

-- FB-008. The viewer supplies a private MRU list. Only image-file tags
-- belong here, never catalog state or derived display information.
local metadataLimit = 16

local function fileStamp(path)
  local ok, attrs = LrTasks.pcall(LrFileUtils.fileAttributes, path)
  if ok and attrs and type(attrs.fileSize) == "number" and attrs.fileSize > 0
      and type(attrs.fileModificationDate) == "number" then
    return { size = attrs.fileSize, modified = attrs.fileModificationDate }
  end
end

local function unchanged(a, b)
  return a and b and a.size == b.size and a.modified == b.modified
end

-- Values are strings. Keep the cached table private even if a delegate
-- later starts annotating its input.
local function copyTags(tags)
  local copy = {}
  for key, value in pairs(tags) do copy[key] = value end
  return copy
end

local function lookupMetadata(cache, path, stamp)
  for i, entry in ipairs(cache) do
    if entry.path == path then
      table.remove(cache, i)
      if unchanged(stamp, entry.stamp) then
        table.insert(cache, 1, entry)
        Log.logInfo("MetadataCache", "hit " .. path)
        return copyTags(entry.tags)
      end
      Log.logInfo("MetadataCache", "invalidate " .. path)
      break
    end
  end
  Log.logInfo("MetadataCache", (stamp and "miss " or "bypass ") .. path)
end

--[[----------------------------------------------------------------------------
  public table
  readMetadataAsTable(table targetPhoto, optional table cache)

  Transforms the output of readMetadata() and returns a key/value table
------------------------------------------------------------------------------]]
function ExifUtils.readMetadataAsTable(targetPhoto, cache)
  local path = cache and targetPhoto:getRawMetadata("path")
  local stamp = path and fileStamp(path)
  if path then
    local hit = lookupMetadata(cache, path, stamp)
    if hit then return hit end
  end

  local metadata, outputFileName = ExifUtils.readMetadata(targetPhoto, false)
  if metadata == nil then
    ExifUtils.cleanup(outputFileName)
    return nil
  end

  local parsedTable = {}
  local numEntries = 0

  for keyword, value in string.gmatch(metadata, "([^\:]+)\:([^\r\n]*)\r?\n") do
    keyword = LrStringUtils.trimWhitespace(keyword)
    value = LrStringUtils.trimWhitespace(value)
    parsedTable[keyword] = value
    numEntries = numEntries + 1
    Log.logFull("ExifUtils", "Parsed '" .. keyword .. "' = '" .. value .. "'")
  end

  Log.logInfo("ExifUtils", string.format(
    "Running ExifTool version %s to read metadata from image file: %s tags found",
    ExifUtils.findValue(parsedTable, ExifUtils.metaKeyExifToolVersion), numEntries)
  )

  ExifUtils.cleanup(outputFileName)
  -- ExifTool yields. Admit only complete, successful output for a stable file.
  if stamp and metadata:sub(-1) == "\n" and parsedTable[ExifUtils.metaKeyExifToolVersion]
      and parsedTable["File Name"] and parsedTable["File Size"]
      and not parsedTable.Error and not parsedTable.Warning
      and targetPhoto:getRawMetadata("path") == path and unchanged(stamp, fileStamp(path)) then
    table.insert(cache, 1, { path = path, stamp = stamp, tags = copyTags(parsedTable) })
    if #cache > metadataLimit then
      Log.logInfo("MetadataCache", "evict " .. table.remove(cache).path)
    end
  end
  return parsedTable
end

--[[----------------------------------------------------------------------------
  public void
  cleanup()

  Delete the temporary file (metadata output file created by ExifTool)
------------------------------------------------------------------------------]]
function ExifUtils.cleanup(fileName)
  if not fileName then return end
  if LrFileUtils.exists(fileName) then
    local _, errorMsg = LrFileUtils.delete(fileName)
    if errorMsg ~= nil then
      Log.logWarn("ExifUtils",
        string.format("Error deleting metadata temp file %s: %s", fileName, errorMsg))
    end
  end
end

--[[----------------------------------------------------------------------------
  public boolean
  decodeXmpMWGRegions(table pointsTable, table metadata)

  Decodes a region scheme according to XMP MWG specification.
  Tags are expected in metadata table
  Returns whether regions have been found.
  Areas to be visualized are returned in pointsTable.
------------------------------------------------------------------------------]]
function ExifUtils.decodeXmpMWGRegions(pointsTable, metadata)

  local focusDetected = false

  -- Region detection
  local regionTypeStr = ExifUtils.findValue(metadata, "Region Type")
  if regionTypeStr then
    -- Region scheme present, decode individual tags
    local regionType          = Utils.split(regionTypeStr, ", ")
    local regionAreaX         = Utils.split(ExifUtils.findValue(metadata, "Region Area X"), ", ")
    local regionAreaY         = Utils.split(ExifUtils.findValue(metadata, "Region Area Y"), ", ")
    local regionAreaW         = Utils.split(ExifUtils.findValue(metadata, "Region Area W"), ", ")
    local regionAreaH         = Utils.split(ExifUtils.findValue(metadata, "Region Area H"), ", ")
    local regionAppliedToDimW = ExifUtils.findValue(metadata, "Region Applied To Dimensions W")
    local regionAppliedToDimH = ExifUtils.findValue(metadata, "Region Applied To Dimensions H")

    if regionType and
       regionAreaX and regionAreaY and regionAreaW and regionAreaH and
       regionAppliedToDimW and regionAppliedToDimH then

      for i=1, #regionType, 1 do
        -- Scale the normalized region coordinates
        local x = regionAreaX[i] * regionAppliedToDimW
        local y = regionAreaY[i] * regionAppliedToDimH
        local w = regionAreaW[i] * regionAppliedToDimW
        local h = regionAreaH[i] * regionAppliedToDimH
        Log.logInfo("XMP-mwg-Regions",
         string.format("'%s' region detected at [x:%s, y:%s, w:%s, h:%s]",
            regionType[i], math.floor(x), math.floor(y), math.floor(w), math.floor(h)))
        -- Determine the region type and handle accordingly
        local pointType
        if (string.lower(regionType[i]) == "face") or (string.lower(regionType[i]) == "pet") then
          pointType = DefaultDelegates.POINTTYPE_FACE
          -- make detection frame slightly bigger to avoid complete overlap with focus frame
          w = w * 1.04
          h = h * 1.04
        elseif string.lower(regionType[i]) == "focus" then
          pointType = DefaultDelegates.POINTTYPE_AF_FOCUS_BOX
          focusDetected = true
        else
          Log.logError("XMP-mwg-Regions",
            string.format("Unexpteced region type '%s' encountered.", regionType[i]))
        end
        -- Add region frame to focus point table
        if pointType then
          table.insert(pointsTable.points, {
            pointType = pointType,
            x = x,
            y = y,
            width = w,
            height = h
          })
        end
      end
    else
      Log.logError("XMP-mwg-Regions",
        string.format("Inconsistent region scheme definitions encountered"))
    end
  end
  return focusDetected
end

return ExifUtils
