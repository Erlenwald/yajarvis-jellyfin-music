-- Contract tests for main.lua. With --live the first scenario also sends
-- its reports through tests/playback_matrix.py to an isolated Jellyfin.
local live = ... == "--live"
local base = "http://example.test/base"
local login = {server=base, token="test-token", user=string.rep("a",32)}
local item = live and assert(io.read()) or string.rep("1",32)
local other = live and assert(io.read()) or string.rep("2",32)
local now, generation, audio, tick, pending = 1700000000000, 0, {}
local function row(id)
  return {Type="Audio",Id=id,Name="Song",RunTimeTicks=1800000000}
end
local function fetch_async(url, opts, done)
  local path = url:match("^http://example%.test/base(/Sessions/Playing.*)$")
  local body = opts.body
  assert(not pending and path and opts.method=="POST" and opts.timeout_ms>2000)
  assert(opts.headers.Authorization:find('Token="test-token"',1,true))
  assert(opts.headers["Content-Type"]=="application/json")
  pending = {path=path,body=body,done=done}
  if live then
    -- This payload is flat, with only GUIDs, "Transcode", booleans and ticks.
    local parts = {}
    for k,v in pairs(body) do
      local value = type(v)=="string" and string.format("%q",v) or tostring(v)
      parts[#parts+1] = string.format('"%s":%s',k,value)
    end
    print(path.." {"..table.concat(parts,",").."}")
    io.flush()
  end
end
local function identity(v) return v end
local saved
jarvis = {
  settings={server=base,artist_commands=false},
  store={get=function(k)
           if k=="login" then return login elseif k=="playback" then return saved end
           return "matrix-speaker"
         end,
         set=function(k,v) if k=="login" then login=v else assert(k=="playback") saved=v end end},
  timers={every=function(_,cb) tick=cb end},
  now=function() return now end, random=math.random, status=function() end,
  urlencode=identity, norm=identity, json={encode=identity,decode=function(v) return v=="[]" and {} or v end},
  fetch_async=fetch_async,
  fetch=function(url)
    if url==base.."/Sessions/Logout" then return {ok=true,status=204} end
    if url:find("ids=",1,true) then
      local ids = other..","..item
      if live then
        print("GET "..url:sub(#base+1))
        io.flush()
        ids = assert(io.read())
      end
      local rows={}
      for key in ids:gmatch("%x+") do rows[#rows+1]=row(key) end
      return {ok=true,status=200,body={Items=rows,TotalRecordCount=#rows}}
    end
    local id = url:match("/Items/(%x+)%?")
    assert(id or url:find("/Items?",1,true))
    return {ok=true,status=200,body=id and row(id) or {Items={row(item)},TotalRecordCount=1}}
  end,
  audio={
    play=function(url)
      generation=generation+1
      audio={generation=generation,pos=0,stream=assert(url:match("playSessionId=(%x+)"))}
      return {ok=true,generation=generation}
    end,
    stop=function() audio={} end,
    state=function() return audio end
  }
}
local plugin=dofile("main.lua")
local function music(op,args)
  local result=plugin.music{op=op,args=args}
  assert(not result.error,result.error)
  return result.state
end
local function move(seconds,ms)
  now, audio.pos = now+(ms or 500), seconds
  tick()
end
local function enable(on)
  jarvis.settings.report_playback=on
  plugin.configure()
end
local function ack(path,stream,seconds,flag,id,status)
  local request=assert(pending,"Missing "..path)
  pending=nil
  local body=request.body
  assert(request.path=="/Sessions/Playing"..path and body.PlaySessionId==stream)
  assert(body.ItemId==(id or item) and body.MediaSourceId==body.ItemId)
  assert(body.PositionTicks==seconds*10000000)
  if path=="/Stopped" then
    assert(body.Failed==flag and body.IsPaused==nil)
  else
    assert(body.IsPaused==flag and body.CanSeek and body.PlayMethod=="Transcode")
  end
  if live then assert(io.read()=="ok") end
  request.done({ok=status==nil,status=status or 204})
  return request.done
end
local function play()
  music("play_id",{id=item})
  return audio.stream
end
plugin.init()
play()
move(2)
music("stop")
assert(not pending)
enable(true)
music("search",{id=item})
local first=play()
music("enqueue",{id=other})
move(0)
assert(not pending)
move(0.5)
assert(saved.reported and saved.ms==500)
-- The start request is still in flight. A pause must return immediately.
assert(music("pause").paused)
if live then print("paused") io.flush() end
local late=ack("",first,0.5,false)
ack("/Progress",first,0.5,true)
now=now+30000
tick()
assert(not pending)
music("seek",{abs=true,delta=70})
ack("/Progress",first,70,true)
plugin=dofile("main.lua")
plugin.init()
assert(music("state").paused and music("state").pos==70 and not pending)
assert(music("resume").pos==70)
local second=audio.stream
assert(second~=first)
move(0.5)
ack("/Progress",second,70.5,false)
move(15,14500)
assert(not pending)
move(15.5)
ack("/Progress",second,85.5,false)
music("seek",{abs=true,delta=0})
local third=audio.stream
assert(third~=second)
ack("/Progress",third,0,false)
move(3)
music("stop")
ack("/Stopped",third,3,false)
assert(not pending)
plugin=dofile("main.lua")
plugin.init()
assert(music("state").paused and music("state").pos==3 and not pending)
local resumed=music("resume_saved")
assert(resumed.pos==3 and resumed.cur.ID==item and not pending)
assert(plugin.music{op="snapshot"}.value.next[1].ID==other)
move(1)
local reopened=audio.stream
ack("/Progress",reopened,4,false)
music("stop")
ack("/Stopped",reopened,4,false)
if live then return end

-- A seek offset is not evidence that the first sample was played.
play()
music("seek",{abs=true,delta=16})
move(0)
audio.buffering=true
move(0.5)
assert(not pending)
music("pause")
music("resume")
audio.error="stream failed"
tick()
assert(not pending and not music("state").active)

-- Coalesce while blocked, then stop the old item before starting the next.
first=play()
move(1)
music("pause")
music("seek",{delta=4})
music("seek",{delta=5})
local duplicate=ack("",first,1,false,nil,0)
music("resume")
second=audio.stream
music("enqueue",{id=other})
move(2)
music("next")
move(1)
late({ok=false,status=401})
duplicate({ok=true})
ack("/Progress",first,10,true)
ack("/Stopped",second,12,false)
ack("",audio.stream,1,false,other,401)
assert(music("state").playing and login)
audio.error="stream failed"
third=audio.stream
tick()
ack("/Stopped",third,1,true,other)
assert(not music("state").active)

-- Natural repeat is a new listen, including when the item ID is unchanged.
first=play()
music("repeat",{mode="one"})
move(1)
ack("",first,1,false)
audio.ended=true
move(180)
ack("/Stopped",first,180,false)
move(1)
second=audio.stream
assert(second~=first)
ack("",second,1,false)
audio={generation=generation+1,pos=55}
tick()
assert(audio.pos==55 and not music("state").active)
ack("/Stopped",second,1,false)

-- Opting out drains only the already submitted listen and keeps playing.
first=play()
move(1)
move(16,15000)
play()
move(2)
enable(false)
ack("",first,1,false)
ack("/Stopped",first,16,false)
enable(true)
move(20,18000)
assert(not pending and music("state").playing)
first=play()
move(2)
enable(false)
ack("",first,2,false)
ack("/Stopped",first,2,false)
assert(music("state").playing)

-- Older hosts and local dispatch failures must not block audio or resume.
enable(true)
for _,transport in ipairs({false,function() error("queue full") end}) do
  jarvis.fetch_async=transport or nil
  play()
  move(1)
  music("pause")
  music("resume")
  move(2)
  assert(music("state").pos==3 and not pending)
  music("stop")
end
jarvis.fetch_async=fetch_async
-- Limit the backlog, retaining the current stream after many rapid skips.
local streams={}
for i=1,12 do
  streams[i]=play()
  move(1)
end
for _,i in ipairs({1,6,7,8,9,10,11,12}) do
  ack("",streams[i],1,false)
  if i~=12 then ack("/Stopped",streams[i],1,false) end
end
music("repeat",{mode="off"})
audio.ended=true
move(180)
ack("/Stopped",streams[12],180,false)
assert(not pending and not music("state").active)

-- A server change may only finish the old listen using its old credentials.
first=play()
move(1)
jarvis.settings.server="http://other.test"
plugin.configure()
ack("",first,1,false)
ack("/Stopped",first,1,false)
assert(not login and not pending)
login={server=base, token="test-token", user=string.rep("b",32)}
jarvis.settings.server=base
plugin.configure()
first=play()
move(1)
music("pause")
plugin.panel_action{action="logout"}
ack("",first,1,false,nil,401)
assert(not login and not pending and not music("state").active)
print("Playback reporting tests OK")
