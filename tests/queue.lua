-- Restart main.lua with only the values supplied by the store API.
local base = "http://example.test/music"
local function guid(i) return string.format("%032x",i) end
local store = {login={server=base,user=guid(1100),token=string.rep("f",64)},device="test-device"}
local now, writes, reads, generation = 1700000000000, 0, 0, 0
local audio, tick, plugin, offline, full, missing, total = {}, nil, nil, false, false, {}, 4
local function row(key)
  return {Id=key,Type="Audio",Name=string.rep("Т",126).."я!".."🎵",
          Artists={string.rep("Ж",150)},RunTimeTicks=1800000000,ImageTags={Primary="image"}}
end
local function fetch(url)
  reads=reads+1
  if offline then error("offline") end
  if url==base.."/Sessions/Logout" then return {ok=true,status=204} end
  local rows, ids = {}, url:match("ids=([^&]+)")
  if ids then
    local seen={}
    for key in ids:gmatch("%x+") do
      if not missing[key] and not seen[key] then table.insert(rows,1,row(key)) end
      seen[key]=true
    end
    assert(#rows<=100)
  else
    local start = assert(tonumber(url:match("startIndex=(%d+)")))
    for i=start+1,math.min(start+100,total) do rows[#rows+1]=row(guid(i)) end
  end
  return {ok=true,status=200,body={Items=rows,TotalRecordCount=ids and #rows or total}}
end
local function copy(t)
  if type(t)~="table" then return t end
  local result={}
  for k,v in pairs(t) do result[k]=copy(v) end
  return result
end
jarvis={
  settings={server=base,artist_commands=false},status=function() end,
  store={get=function(k) return copy(store[k]) end,set=function(k,v)
    if full then error("quota") end
    store[k]=copy(v)
    writes=writes+1
  end},
  audio={stop=function() audio={} end,state=function() return audio end,
         play=function(url)
           generation=generation+1
           audio={generation=generation,pos=0,url=url}
           return {generation=generation,ok=true}
         end},
  now=function() return now end,random=math.random,timers={every=function(_,cb) tick=cb end},
  fetch=fetch,urlencode=function(s) return s end,norm=function(s) return s end,
  json={decode=function(v) return v=="[]" and {} or v end}
}
local function call(op,args,fail)
  local reply=plugin.music{op=op,args=args}
  if fail then assert(reply.error,op) else assert(not reply.error,reply.error) end
  return reply.value, reply.state
end
local function boot(expected)
  local old, n=generation, reads
  plugin=dofile("main.lua")
  plugin.init()
  tick()
  local view,remote=call("snapshot")
  for _,s in ipairs({view,remote,(call("state"))}) do
    assert(not s.playing)
    if expected then
      assert(s.active and s.paused, "YaJarvis refuses resume on an inactive player")
      assert(s.cur.ID==expected.order[expected.index] and s.pos==expected.ms/1000)
      assert(s.dur==180 and s.cur.Title==expected.recent[1].Title)
    else
      assert(not s.active and not s.paused)
    end
  end
  if expected then
    assert(view.track.ID==remote.cur.ID and view.repeat_mode==expected.mode)
    assert(view.queue==#expected.order-expected.index and not view.can_reorder)
  end
  assert(generation==old and reads==n)
end
local function move(seconds,ms)
  now, audio.pos = now+ms, seconds
  tick()
end

-- No fetch_async, both values of the reporting preference.
for _,enabled in ipairs({false,true}) do
  jarvis.settings.report_playback=enabled
  boot(store.playback)
  call("play_liked",{index=1})
  call("repeat",{mode="all"})
  call("queue_move",{index=1,to=0})
  assert(store.playback.order[3]==guid(4) and store.playback.index==2)
  local n=writes
  move(29.5,29500)
  assert(writes==n)
  move(30,500)
  assert(writes==n+1 and store.playback.ms==30000)
  move(30,30000)
  assert(writes==n+1)
  move(59,29000)
  boot(store.playback)
  call("resume")
  assert(call("state").pos==30)
  move(40,40000)
  call("pause")
  assert(store.playback.ms==70000 and store.playback.state=="paused")
  n=writes
  call("pause")
  call("seek",{abs=true,delta=70})
  call("snapshot")
  now=now+60000
  tick()
  assert(writes==n)
  boot(store.playback)
  assert(call("snapshot").history[1].ID==guid(2))
  offline=true
  call("resume_saved",nil,true)
  assert(call("state").paused and writes==n and store.playback.ms==70000)
  offline=false
  call("resume_saved")
  local s=call("snapshot")
  assert(s.pos==70 and s.cur.ID==guid(2) and s.next[1].ID==guid(4) and s.repeat_mode=="all")
  assert(audio.url:find("startTimeTicks=700000000",1,true))
  call("prev")
  assert(call("state").cur.ID==guid(1))
  call("next")
  move(12.25,12250)
  call("stop")
  assert(store.playback.ms==12250 and store.playback.state=="stopped")
  boot(store.playback)
  call("resume")
  assert(call("state").pos==12.25)
end

-- Server responses are reversed and deduplicated. A removed current
-- item must never transfer its old position to its successor.
call("enqueue",{id="liked",index=3})
call("pause")
boot(store.playback)
missing[guid(2)]=true
call("resume_saved")
local s=call("snapshot")
assert(s.cur.ID==guid(4) and s.pos==0 and s.next[1].ID==guid(3) and s.next[2].ID==guid(4))
call("queue_remove",{index=0})
assert(#store.playback.order==3)
call("queue_clear")
call("repeat",{mode="off"})
assert(#store.playback.order==2)
call("pause")
boot(store.playback)
missing[guid(4)]=true
call("resume_saved",nil,true)
assert(store.playback.state=="paused")
missing={}
call("resume_saved")
audio.ended=true
move(180,1000)
assert(not store.playback.order and store.playback.state=="finished")
boot()
call("resume_saved",nil,true)
assert(#call("snapshot").history>0)
call("play",{query="сохраненную очередь"},true)

-- Cold start without a panel snapshot: explicit play_music and the panel's
-- default play request must use the queue rather than create a random one.
for _,args in ipairs({{query="включи сохранённую очередь в jellyfin"},
                     {query="сохраненную очередь"},{query="продолжим"},
                     {query="музыка",autoplay=true}}) do
  call("play_liked",{index=1})
  move(70,70000)
  call("pause")
  local n=generation
  plugin=dofile("main.lua")
  plugin.init()
  assert(not plugin.command("продолжим") and not plugin.command("включи свет"))
  assert(not plugin.command("включи сохранённую очередь") and n==generation)
  local _,s=call("play",args)
  assert(s.playing and s.cur.ID==guid(2) and s.pos==70 and generation==n+1)
  assert(call("snapshot").next[1].ID==guid(3))
end
call("stop")
assert(not call("state").active)
boot(store.playback)
local n=generation
local listing=plugin.music{op="playlist_items",args={id="liked"}}
assert(not listing.error and not listing.state and #listing.value.tracks==4)
assert(call("pause").paused and generation==n and store.playback.ms==70000)
call("play_liked",{index=2})
assert(call("state").cur.ID==guid(3) and call("state").pos==0 and generation==n+1)
move(70,70000)
call("stop")
assert(not call("state").active and store.playback.ms==70000)
boot(store.playback)
plugin.panel_action{action="forget-queue"}
assert(not call("state").active and not store.playback.order)

-- The mock uses only plain JSON-safe strings. Measure the complete compact
-- store including the login, device and deliberately long UTF-8 titles.
local function json(v)
  if type(v)=="string" then
    assert(utf8.len(v) and not v:find('[%c"\\]'))
    return '"'..v..'"'
  end
  if type(v)~="table" then return tostring(v) end
  local parts={}
  if #v>0 then
    for i,x in ipairs(v) do parts[i]=json(x) end
    return "["..table.concat(parts,",").."]"
  end
  for k,x in pairs(v) do parts[#parts+1]=json(k)..":"..json(x) end
  return "{"..table.concat(parts,",").."}"
end
total=1000
call("play_liked",{shuffle=true})
for _=1,30 do call("next") end
call("pause")
local original=copy(store.playback)
local bytes=#json(store)
assert(bytes<=256*1024 and #original.order==1000 and #original.recent==30 and original.index==31)
local packed=json(original)
for _,key in ipairs({store.login.token,"/Audio/","/Images/","api_key","data:image","Art\""}) do
  assert(not packed:find(key,1,true))
end
boot(store.playback)
local old=reads
call("resume_saved")
assert(reads==old+10 and call("snapshot").queue==969)
assert(table.concat(original.order)==table.concat(store.playback.order))
assert(#call("snapshot").history==30)
for i,t in ipairs(call("snapshot").history) do assert(t.ID==original.recent[i].ID) end
print("Queue of 1000 tracks, 30 recent tracks and login: "..bytes.." bytes")

-- Storage failures do not interrupt playback. Retry on a later timer tick.
full=true
call("pause")
assert(call("state").paused and store.playback.state=="playing")
full=false
now=now+30000
tick()
assert(store.playback.state=="paused")
plugin.panel_action{action="forget-queue"}
assert(not store.playback.order and not call("state").active)
boot()
call("resume",nil,true)
for _,damage in ipairs({
  {index=9999},{order={guid(1),"bad"}},{version=999},{ms=-1},{mode="bad"},
  {user=guid(11)},{server="http://another.test"},{recent={{ID=guid(1)}}}
}) do
  store.playback=copy(original)
  for key,value in pairs(damage) do store.playback[key]=value end
  boot()
  assert(not store.playback and #call("snapshot").history==0)
  call("resume_saved",nil,true)
end
store.playback=original
local account=store.login.user
store.login.user=guid(1101)
boot()
assert(not store.playback and #call("snapshot").history==0)
call("resume",nil,true)
store.login.user, store.playback = account, original
boot(store.playback)
plugin.panel_action{action="logout"}
assert(not store.login and not store.playback and not call("state").active)
print("Queue persistence tests OK")
