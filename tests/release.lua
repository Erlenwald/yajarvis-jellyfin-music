-- Driven by tests/release.py. Load each provider in a separate environment.
local old, candidate = arg[1], arg[2]
local base = "http://example.test/base"
local jf, ym = "jellyfin-music", "yandex-music"
local active, generation, now, log = nil, 0, 1700000000000, {}
local plugins, ticks, streams, images = {}, {}, {}, {}
local function guid(i) return string.format("%032x",i) end
local function ok(body) return {ok=true,status=200,body=body} end
local function host(id, store, settings, fetch)
  return {
    settings=settings,fetch=fetch,now=function() return now end,random=math.random,
    status=function() end,log=function() end,norm=function(v) return v:lower() end,
    md5=function() return "test" end,urlencode=function(s) return s end,
    json={encode=function(v) return v.Secret end,decode=function(v) return v=="[]" and {} or v end},
    store={get=function(k) return store[k] end,set=function(k,v) store[k]=v end},
    timers={every=function(_,cb) ticks[id]=cb end},
    audio={
      stop=function()
        if active==id then active=nil end
        streams[id]={}
      end,
      play=function(url)
        assert(not active or active==id,"two sources playing")
        generation=generation+1
        active=id
        streams[id]={generation=generation,playing=true,pos=0,url=url}
        return {ok=true,generation=generation}
      end,
      state=function() return streams[id] or {} end
    }
  }
end
local function load_plugin(path,api)
  local env=setmetatable({jarvis=api},{__index=_G})
  local plugin=assert(loadfile(path,"t",env))()
  plugin.init()
  return plugin
end
local function yandex(url)
  if url:match("/tracks$") then return ok({{id="123",title="Test",durationMs=90000}}) end
  if url:match("/similar$") then return ok({similar={}}) end
  if url:match("/download%-info$") then
    return ok({{codec="mp3",bitrateInKbps=192,downloadInfoUrl="https://invalid.test/info"}})
  end
  if url=="https://invalid.test/info?format=json" then
    return ok("<host>invalid.test</host><path>/sample</path><ts>1</ts><s>dummy</s>")
  end
  error("Unexpected Yandex API call")
end
local login, pairing, version = {}, true, old
local function jellyfin(url,opts)
  local path=url:sub(#base+1):match("^[^?]+")
  local auth=opts.headers.Authorization
  assert(auth:find('Version="'..version..'"',1,true))
  if pairing then
    if path=="/QuickConnect/Initiate" then return ok({Secret="mock",Code="123456"}) end
    if path=="/QuickConnect/Connect" then return ok({Authenticated=true}) end
    if path=="/Users/AuthenticateWithQuickConnect" then
      assert(opts.body=="mock")
      pairing=false
      return ok({AccessToken="fixture",User={Id=guid(20)}})
    end
  end
  assert(path=="/Items" and auth:find('Token="fixture"',1,true))
  assert(auth:find('DeviceId="'..login.device..'"',1,true))
  assert(url:find("userId="..guid(20),1,true))
  local rows={}
  for i=1,3 do
    rows[i]={Type="Audio",Id=guid(i),Name="Track "..i,Artists={"Test"},
             RunTimeTicks=1800000000,ImageTags={Primary="image"}}
  end
  return ok({Items=rows,TotalRecordCount=3})
end
local settings={server=base,artist_commands=false}
local legacy=load_plugin(old..".lua",host(jf,login,settings,jellyfin))
legacy.panel_action{action="pair"}
legacy.panel_action{action="check"}
local device, account = login.device,login.login
assert(account and device and not pairing)
if old=="0.2.0" then
  assert(legacy.music{op="play_liked"}.state.playing)
  assert(legacy.music{op="next"}.state.cur.ID==guid(2))
  streams[jf].pos=70
  assert(legacy.music{op="pause"}.state.paused)
  assert(io.read()=="legacy snapshot")
  local rebooted=load_plugin(old..".lua",host(jf,login,settings,jellyfin))
  assert(not rebooted.music{op="snapshot"}.state.active and login.playback.ms==70000)
  print("idle") io.flush()
end
version=candidate
if old=="0.1.6" then settings.server=nil end -- server from a personal build
local api=host(jf,login,settings,jellyfin)
api.fetch_async=function(url,_,done)
  assert(url:find("/Images/",1,true))
  images[#images+1]=done
end
local plugin=load_plugin("new.lua",api)
plugins[jf]=plugin
assert(login.device==device and login.login==account and not active)
assert(plugin.panel_action{action="check"}.message:find("подключён"))
if old=="0.2.0" then
  assert(io.read()=="candidate snapshot")
  local preview=plugin.music{op="snapshot"}
  assert(preview.state.active and preview.state.paused and not active)
  assert(preview.value.pos==70 and preview.value.track.ID==guid(2))
  print("paused") io.flush()
  assert(io.read()=="candidate resume")
  assert(plugin.music{op="resume"}.state.playing and active==jf)
  assert(streams[jf].url:find("startTimeTicks=700000000",1,true))
  print("playing") io.flush()
  plugin.panel_action{action="forget-queue"}
  images={}
else
  assert(not plugin.music{op="state"}.state.active and not login.playback)
end
local accounts={{id="fake",token="fixture",uid=1,verified=true,has_plus=true}}
plugins[ym]=load_plugin("yandex.lua",host(ym,{accounts=accounts},{},yandex))
for line in io.lines() do
  local id,op=line:match("^(%S+) (%S+)$")
  log[#log+1]=line
  local result=plugins[id].music{op=op,args={id=op=="play_id" and "123" or nil}}
  assert(not result.error,result.error)
  if op=="stop" then
    assert(not result.state.active and not active)
  else
    assert(active==id and result.state.active)
    if op=="resume_saved" then
      assert(result.state.cur.ID==guid(2) and result.state.pos==70)
      assert(streams[id].url:find("startTimeTicks=700000000",1,true))
    end
    streams[id].pos=op=="next" and 70 or 1
    now=now+500
    ticks[id]()
    assert(plugins[id].music{op="state"}.state.playing)
    assert(not plugins[id==ym and jf or ym].music{op="state"}.state.active)
    if op=="next" then
      assert(#images>=2 and result.state.cur.ID==guid(2))
      images[1]({ok=true,body_base64="/9j/LATE"})
      assert(not plugin.music{op="state"}.state.cover:find("LATE"))
    elseif id==ym and login.playback and login.playback.order then
      assert(login.playback.state=="stopped" and login.playback.ms==70000)
      images[2]({ok=true,body_base64="/9j/LATE"})
      assert(plugin.command("включи свет")==nil and active==ym)
    end
  end
  print(active or "idle")
  io.flush()
end
assert(#log==9 and not active and login.login==account and login.device==device)
io.stderr:write(old.." -> "..candidate.." OK, "..table.concat(log,", ").."\n")
