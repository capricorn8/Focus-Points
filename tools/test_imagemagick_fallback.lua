-- Run with Lua 5.1 from the repository root. SDK calls are mocked.
-- All image and script I/O is confined to disposable test files.
local function source(name)
  local f = assert(io.open('focuspoints.lrplugin/' .. name .. '.lua','rb'))
  local text = f:read('*a')
  f:close()
  return text
end
local function read(path)
  local f = io.open(path,'rb')
  if not f then return end
  local data = f:read('*a')
  f:close()
  return data
end
local function write(path,data)
  local f = assert(io.open(path,'wb'))
  assert(f:write(data))
  assert(f:close())
end
local function noop() end
local function loadModule(name) return assert(loadstring(source(name), name))() end
local function replaceUpvalue(fn, name, value)
  for i=1,100 do
    local key = debug.getupvalue(fn,i)
    if key==name then debug.setupvalue(fn,i,value) return end
    if not key then break end
  end
  error('Missing upvalue '..name)
end

local function between(text,start,stop)
  local a=assert(text:find(start,1,true))
  return text:sub(a,assert(text:find(stop,a, true))-1)
end
local viewer=source('FocusPoint')
local info=source('FocusInfo')
assert(info:find('pluginStatus(props.imageMagickStatus)',1,true))
local statusCode=between(info,'local function pluginStatus(status)','\nend\n')..'\nend\n'
local update=between(viewer,'props.imageMagickStatus = imageMagickUnavailable','infoView = rendererTable.createInfoView')
local label=between(viewer,'local photoFallbackStatus =','local imageMagickUnavailable =')
local selectStatus=assert(loadstring(label..[[
  local props,imageMagickUnavailable,failure=...
]]..update..'return props.imageMagickStatus'))
-- Structurally representative JPEG headers. Pixel decoding is outside the mock.
local scan = {}
for i=0,254 do scan[#scan+1]=string.char(i) end
local jpeg = '\255\216\255\192\0\11\8\1\144\2\88\1\1\17\0\255\218\0\8\1\1\0\0\63\0'
  .. string.rep(table.concat(scan),60)..'\255\217'
local changed = jpeg:sub(1,7500)..'X'..jpeg:sub(7502)
local total=0
local function scenario(win,mode,fault)
  local base = os.tmpname()
  os.remove(base)
  local image,script = base..'-fpoints.jpg',base..'.txt'
  local function owned(path) return path==image or path==script or path==base..'-thumb.jpg' end
  WIN_ENV,MAC_ENV=win,not win
  _PLUGIN={path='plugin.lrplugin',resourceId=function(_,p) return 'resource/'..p end}
  local prefs={displayMode=mode,previewTimeout=1,loggingLevel='INFO'}
  local names={displayModeDirect=3,displayModePreview=1,displayModeExport=2,displayModeFallback=4,
    displayModeName={'Preview','Export','Direct','Export fallback'}}
  local calls,bezel,acquisitions,preparations=0,0,0,0
  local current=fault
  local photo={localIdentifier=101,getRawMetadata=function() return 'a.jpg' end}
  function photo:requestJpegThumbnail(_,_,callback)
    acquisitions=acquisitions+1
    callback(jpeg)
    return {}
  end
  local logs={}
  local function log(_,message) logs[#logs+1]=message end
  local factory={
    row=function(_,v) return v end, view=function(_,v) return v end,
    picture=function(_,v) return v end,
    catalog_photo=function(_,v)
      if current=='direct-error' then error('direct failed') end
      return v
    end}
  local query
  local libs={
    LrPrefs={prefsForPlugin=function() return prefs end},
    LrView={osFactory=function() return factory end},
    LrDate={currentTime=os.clock},
    LrDialogs={showBezel=function() bezel=bezel+1 end},
    LrPathUtils={child=function(p,n) return p==base and base..n:sub(2) or p..'/'..n end,
      getStandardFilePath=function() return base end,leafName=function() return 'a.jpg' end,
      removeExtension=function() return 'a' end},
    LrUUID={generateUUID=function() return 'test' end},
    LrFileUtils={
      exists=function(p)
        if p:find('plugin.lrplugin/bin/',1,true)==1 then
          if current=='missing' and p:find('ImageMagick',1,true) then return nil end
          return 'file'
        end
        return owned(p) and read(p) and 'file' or nil
      end,
      delete=function(p) assert(owned(p)) return os.remove(p) end,
      readFile=function(p) if owned(p) then return read(p) end return query end},
    LrExportSession=function()
      return {doExportOnCurrentTask=function()
        acquisitions=acquisitions+1
        if current=='acquire' then error('export unavailable') end
        write(image,jpeg)
      end}
    end,
    LrTasks={pcall=pcall,yield=noop,execute=function(cmd)
      if cmd:find('sysctl') then query='1' return 0 end
      if cmd:find('sw_vers') then query='14.2' return 0 end
      calls=calls+1
      assert(cmd:find('-script',1,true) and not cmd:find('-version',1,true))
      local text=assert(read(script))
      assert(text:find('-resize 600x400',1,true) and text:find('-quality 85',1,true))
      assert(text:find('-draw',1,true) and text:find(image,1,true))
      assert(read(image)==jpeg)
      if current=='exception' then error('unknown shell exception') end
      if current=='loader' then return -1073741515 end
      if current=='entry' then return 0xC0000139 end
      if current=='format' then return 0xC000007B end
      if current=='exit' or current=='direct-error' then return 1 end
      if current=='unknown' then return 9009 end
      if current=='gone' then os.remove(image)
      elseif current=='empty' then write(image,'')
      elseif current=='invalid' then write(image,'\255\216garbage\255\217')
      elseif current=='truncated' then write(image,changed:sub(1,-5))
      elseif current~='unchanged' then write(image,changed) end
      return 0
    end}}
  import=function(n) return libs[n] or {} end
  local modules={FocusPointPrefs=names,GlobalDefs={DEBUG=false},Utils={getTempFileName=function()
    if current=='script' then return base..'/unavailable/script.txt' end
    return script
  end},Log={logError=log,logWarn=log,logInfo=log,logDebug=noop,flush=noop}}
  require=function(n) return modules[n] or {} end
  local function reload()
    modules.PlatformUtils=loadModule('PlatformUtils')
    modules.PlatformUtils.initialize()
    modules.MogrifyUtils=loadModule('MogrifyUtils')
    local renderer=loadModule('DefaultPointRenderer')
    replaceUpvalue(renderer.createPhotoView,'prepareRendering',function(p,width,height)
      preparations=preparations+1
      assert(p==photo and width==600 and height==400)
      local src={photo=p,decoded='same'}
      if current=='none' then return nil,src end
      local points={}
      for i=1,3 do
        points[i]={points={center={x=10*i,y=20*i}},rotation=0,userMirroring=0,
          template={center={fileTemplate='assets/imgs/center/red/center.png',anchorX=2,anchorY=3}}}
      end
      return points,src
    end)
    return renderer
  end
  local renderer=reload()
  local props={}
  local function show(expect)
    local prior=preparations
    local view,src,failure=renderer.createPhotoView(photo,600,400,{})
    assert(preparations==prior+1 and src.photo==photo and src.decoded=='same')
    assert(prefs.displayMode==mode)
    if expect=='fatal' then assert(not view) return end
    assert(view)
    local unavailable=modules.PlatformUtils.getImageMagickAvailability()==false
    local status=selectStatus(props,unavailable,failure)
    assert(bezel==0)
    if expect=='direct' then
      assert(status==(unavailable and 'ImageMagick unavailable' or 'Direct View fallback'))
      local trace=table.concat(logs,'\n')
      assert(trace:find('Configured='..names.displayModeName[mode]..' effective=Direct automatic Direct View fallback',1,true))
      assert(trace:find(unavailable and 'scope=session' or 'scope=photo',1,true))
      if win and fault=='loader' then assert(trace:find('Visual C++ x64 Redistributable',1,true)) end
    else
      assert(status==nil)
    end
    if expect=='direct' then
      assert(failure and renderer.imageSource==3 and view.place=='overlapping' and #view==4)
      assert(view[win and 4 or 1].photo==photo and not read(image))
      for i=1,3 do
        local marker=view[win and i or i+1]
        assert(marker.margin_left==10*i-2 and marker.margin_top==20*i-3)
      end
    else
      assert(not failure and renderer.imageSource==mode and view[1].value==image)
      assert(read(image)==((current=='none' or current=='unchanged') and jpeg or changed))
    end
    modules.MogrifyUtils.cleanup()
    assert(not read(image) and not read(script))
  end
  if fault=='ok' or fault=='none' or fault=='unchanged' then
    show('disk')
    assert(calls==(fault=='none' and 0 or 1) and bezel==0)
  elseif fault=='direct-error' then
    show('fatal')
    assert(calls==1 and bezel==0)
  else
    local wide=fault=='missing' or (win and (fault=='loader' or fault=='entry' or fault=='format'))
    local launches=(fault=='missing' or fault=='script' or fault=='acquire') and 0 or 1
    show('direct')
    assert(calls==launches and bezel==0)
    show('direct')
    assert(bezel==0 and calls==(wide and launches or 2*launches))
    assert(modules.PlatformUtils.getExifToolPath() and modules.PlatformUtils.getFocusMaskAvailability())
    assert(modules.PlatformUtils.getImageMagickAvailability()==not wide)
    current='ok'
    photo.localIdentifier=102
    if wide then
      local count=acquisitions
      show('direct')
      assert(acquisitions==count and bezel==0)
      prefs.displayMode=3
      local view,_,failure=renderer.createPhotoView(photo,600,400,{})
      assert(view and not failure and selectStatus(props,true,failure)=='ImageMagick unavailable')
      assert(logs[#logs]:find('Configured=Direct effective=Direct scope=session',1,true))
      prefs.displayMode=mode
      renderer=reload()
    elseif fault=='exit' then
      local count=calls
      prefs.displayMode=3
      local view,_,failure=renderer.createPhotoView(photo,600,400,{})
      assert(view and not failure and renderer.imageSource==3 and calls==count)
      assert(selectStatus(props,false,failure)==nil and bezel==0)
      prefs.displayMode=mode
    end
    show('disk')
    assert(bezel==0)
  end
  total=total+1
end
for _,win in ipairs({true,false}) do
  for _,mode in ipairs({1,2}) do
    for _,fault in ipairs({'ok','none','missing','script','exception','exit','unknown','loader',
                            'entry','format','gone','empty','invalid','truncated','unchanged','direct-error'}) do
      local ok,err=pcall(scenario,win,mode,fault)
      assert(ok,tostring(win)..' '..mode..' '..fault..' '..tostring(err))
    end
  end
  scenario(win,2,'acquire')
end
print(total..' rendering scenarios passed')

-- Exercise the real normalization and selector functions without launching the viewer.
local controls=between(viewer,'local lastDisplayMode = prefs.displayMode','-- Bind both launch controls')
  ..between(viewer,'local function displayModeSelector()', 'local function navigationControls()')
local normalize=between(source('FocusPointPrefs'),'function FocusPointPrefs.NormalizeDisplayMode','\nend\n')..'\nend\n'
local modeTest=assert(loadstring([[
  local win,available=...
  local MAC_ENV=not win
  local prefs={displayMode=2}
  local FocusPointPrefs={displayModeDirect=3,displayModePreview=1,displayModeExport=2}
  local PlatformUtils={getImageMagickAvailability=function() return available,'unavailable' end}
  local imageMagickAvailable=available
  local props={addObserver=function(self,key,fn) self.trigger=fn end}
  local count=0
  local function closeDialog() count=count+1 end
  local factory=setmetatable({},{__index=function() return function(_,options) return options end end})
  local LrView={osFactory=function() return factory end,bind=function(x) return x end}
  local Log={logWarn=function() end}
]]..normalize..controls..[[
  assert(FocusPointPrefs.NormalizeDisplayMode(prefs)==available)
  assert(prefs.displayMode==2)
  fallbackMode,lastDisplayMode=3,3
  local group=displayModeSelector()
  assert(group[3].bind_to_object==props and props.displayMode==3 and prefs.displayMode==2)
  assert(group[5].enabled==available and group[7].enabled==available)
  props.trigger(props,'displayMode',3) -- delayed initialization must not persist fallback
  assert(prefs.displayMode==2 and count==0)
  props.trigger(props,'displayMode',2)
  assert(count==(available and 1 or 0) and prefs.displayMode==2)
  activeModeSelector=nil
  props.trigger(props,'displayMode',1)
  assert(prefs.displayMode==2)
]]))
for _,win in ipairs({true,false}) do
  modeTest(win,true)
  modeTest(win,false)
end
print('4 mode and observer scenarios passed')

-- Exercise the existing status row, priority and actual Check log callback.
local check=assert(loadstring([[
  local selectStatus=...
  local props,prefs={}, {loggingLevel='AUTO'}
  local actions={}
  local Log={flush=function() actions[#actions+1]='flush' end,
    getLogFileName=function() return 'viewer.log' end,fileExists=function() return true end}
  local Utils={openFileInApp=function(path) actions[#actions+1]=path end}
  local LrColor=function(c) return c end
  local factory=setmetatable({},{__index=function() return function(_,v) return v end end})
  local LrView={osFactory=function() return factory end}
  local LrPrefs={prefsForPlugin=function() return prefs end}
  local FocusInfo={emptyRow=function() return {} end}
]]..statusCode..[[
  local function show(unavailable,failure,title,color)
    local warnings,errors=Log.warningsEncountered,Log.errorsEncountered
    local group=pluginStatus(selectStatus(props,unavailable,failure))[1]
    assert(Log.warningsEncountered==warnings and Log.errorsEncountered==errors)
    if not title then assert(not group) return end
    local row=group[1]
    assert(row[1].title==title and row[1].text_color==color)
    if prefs.loggingLevel=='NONE' then assert(#row==1 and group[2][1].title:find('Turn on logging')) return end
    assert(#row==3 and row[3].title=='Check log')
    actions={}
    row[3].action()
    assert(table.concat(actions,',')=='flush,viewer.log')
  end
  show(false,nil)
  for _,errors in ipairs({false,true}) do
    Log.warningsEncountered,Log.errorsEncountered=true,errors
    show(false,{},'Direct View fallback','red')
    show(false,{},'Direct View fallback','red')
    show(false,nil,errors and 'Errors encountered' or 'Warnings encountered',errors and 'red' or 'orange')
    show(true,{},'ImageMagick unavailable','red')
    show(true,nil,'ImageMagick unavailable','red')
  end
  prefs.loggingLevel='NONE'
  show(true,nil,'ImageMagick unavailable','red')
  Log.errorsEncountered,Log.warningsEncountered=nil,nil
  prefs.loggingLevel='DEBUG'
  show(false,nil,'Logging information collected')
]]))
check(selectStatus)
local reset=between(viewer,'if props.imageMagickStatus ~= photoFallbackStatus','-- Start timer')
local auto=between(viewer,'if not exitPlugin and prefs.loggingLevel == "AUTO"','until exitPlugin')
local lifecycle=assert(loadstring(label..[[
  local props={imageMagickStatus=...}
  local prefs={loggingLevel='AUTO'}
  local count=0
  local function clear() count=count+1 end
  local Log={initialize=clear,resetErrorsWarnings=clear}
  local PlatformUtils={logCachedAvailability=function() end}
  local function logAppInfo() end
]]..auto..reset..'return count'))
assert(lifecycle('Direct View fallback')==0 and lifecycle(nil)==2)
print('Status priority, lifetime, log preservation and Check log passed')
