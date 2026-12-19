-- Run from repository root with Lua 5.1. No Lightroom or real external processes.
local root = 'focuspoints.lrplugin/'
local function source(name)
  local f = assert(io.open(root .. name .. '.lua', 'rb'))
  local text = f:read('*a')
  f:close()
  return text
end

local function check(win, layout, dev, native, intel)
  WIN_ENV, MAC_ENV = win, not win
  _PLUGIN = {path = dev and 'A Test.lrdevplugin' or 'A Test.lrplugin'}
  local files, commands, reply = {}, {}, ''
  local noop = function() end
  local args, closed
  local libs = {
    LrFileUtils = {exists=function(path) return files[path] end,
      readFile=function(path)
        if path == 'tmp/out.args' then assert(closed) return args end
        return reply
      end,
      delete=function(path) assert(path == 'tmp/out.args') files[path] = nil return true end},
    LrPathUtils = {child=function(p,n) return p .. '/' .. n end, getStandardFilePath=function() return 'tmp' end},
    LrUUID = {generateUUID=function() return 'uuid' end},
    LrTasks = {pcall=pcall, execute=function(cmd)
      commands[#commands+1] = cmd
      reply = cmd:find('sysctl') and (intel and '0' or '1') or cmd:find('sw_vers') and '14.4' or '800\n600'
      return 0
    end},
  }
  import = function(name) return libs[name] or {} end
  local modules = {GlobalDefs={DEBUG=dev},Log={logError=noop,logInfo=noop,logDebug=noop,logWarn=noop},
                   Utils={getTempFileName=function() return 'tmp/out' end}}
  require = function(name) return modules[name] or {} end
  local code, replacements = source('PlatformUtils'):gsub('local activeLayout = 1','local activeLayout = '..layout)
  assert(replacements == 1)
  local p = assert(loadstring(code))()
  modules.PlatformUtils = p
  local bin = _PLUGIN.path .. '/bin/'
  local ex = bin .. (win and (layout==1 and 'exiftool.exe' or 'ExifTool/windows-x86_64/exiftool.exe')
                      or (layout==1 and 'exiftool/exiftool' or 'ExifTool/macos-perl/exiftool'))
  local im = bin .. (win and (layout==1 and 'ImageMagick/magick.exe' or 'ImageMagick/windows-x86_64/bin/magick.exe')
                      or 'ImageMagick/macos-arm64/bin/magick')
  local proc = bin .. 'FocusMaskProcessor/' .. (win and 'windows-x86_64/FocusMaskProcessor.exe' or 'macos-arm64/FocusMaskProcessor')
  assert(not pcall(p.componentPath,'processor',99))
  files[p.componentPath('exiftool',3-layout)] = 'file'
  assert(not p.getExifToolPath())
  files[ex] = 'file'
  files[_PLUGIN.path..'/FocusMaskResize.py'] = 'file'
  if native then files[im],files[proc] = 'file','file' end
  assert(p.getExifToolPath()==ex and #commands==0)
  p.initialize()
  assert(p.getExifToolPath()==ex)
  local available, reason, choice = p.getFocusMaskAvailability()
  assert(available == (not intel and (native or dev)), tostring(reason))
  if available then
    if native then assert(choice.kind=='bundled' and choice.path==proc)
    else assert(choice.kind=='python') end
  elseif not intel then assert(reason:find(proc,1,true)) end
  local ok, why, path = p.getImageMagickAvailability()
  assert(ok == (native and not intel), tostring(why))
  if ok then assert(path==im) end
  local loader = assert(loadstring(source('ExifUtils')))
  local function openArgs(path, mode)
    assert(win and path == 'tmp/out.args' and mode == 'wb' and not files[path])
    files[path], closed = 'file', false
    return {
      write=function(_, ...) args = table.concat({...}) return true end,
      close=function() closed = true return true end,
    }
  end
  setfenv(loader, setmetatable({io={open=openArgs}}, {__index=_G}))
  local e = loader()
  local photo = {getRawMetadata=function() return 'a b.jpg' end}
  e.readMetadata(photo,true)
  if win then assert(closed and args == 'a b.jpg\n' and not files['tmp/out.args']) end
  assert(commands[#commands]:find(ex,1,true) and commands[#commands]:find('ExifTool.config',1,true))
  e.getBinaryValue(photo,'RollAngle')
  assert(not files['tmp/out.args'])
  assert(commands[#commands]:find(ex,1,true) and commands[#commands]:find('-b -RollAngle',1,true))
  local mask = source('FocusMask')
  local body = mask:sub(assert(mask:find('local function readJpegDimensionsWithExifTool',1,true)),
                        mask:find('local function readJpegDimensions(fileName',1,true)-1)
  PlatformUtils,LrTasks,LrFileUtils,LrPathUtils,LrUUID = p,libs.LrTasks,libs.LrFileUtils,libs.LrPathUtils,libs.LrUUID
  local dimensions = assert(loadstring(body..'\nreturn readJpegDimensionsWithExifTool'))()
  local width,height = dimensions('a b.jpg')
  assert(width==800 and height==600 and commands[#commands]:find(ex,1,true))
  files[ex] = nil
  local count = #commands
  assert(not e.readMetadata(photo,false) and not e.getBinaryValue(photo,'RollAngle'))
  assert(not pcall(dimensions,'a b.jpg') and #commands==count)
end
for layout=1,2 do
  for _,dev in ipairs({true,false}) do
    for _,native in ipairs({true,false}) do
      check(true,layout,dev,native,false)
      check(false,layout,dev,native,false)
      check(false,layout,dev,native,true)
    end
  end
end
print('24 runtime scenarios passed using mocked SDK calls')
