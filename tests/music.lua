-- Standalone contract tests. From the project root run: lua tests/music.lua
local storage, tick, audio, generation = {}, nil, {}, 0
local confirmed, expired, disconnected = false, false, false
local function guid(i) return string.format("%032x",i) end
local function item(i)
  return {Type="Audio",Id=guid(i),Name="Track "..i,Artists={"Artist"},Album="Album",RunTimeTicks=600000000}
end
local function fetch(url, opts)
  if disconnected then error("untrusted detail") end
  local path = url:match("^http://example.test/base([^?]+)")
  local function ok(body) return {ok=true,status=200,body=body} end
  if path == "/QuickConnect/Initiate" then return ok{Code="123456",Secret="mocksecret"} end
  if path == "/QuickConnect/Connect" then return ok{Authenticated=confirmed} end
  if path == "/Users/AuthenticateWithQuickConnect" then
    assert(opts.body=="mocksecret")
    return ok{AccessToken="mocktoken",User={Id=guid(20)}}
  end
  assert(opts.headers.Authorization:find("mocktoken",1,true))
  if expired then return {ok=false,status=401} end
  if path == "/Sessions/Logout" then return ok{} end
  if path == "/Items/"..guid(1) then return ok(item(1)) end
  if path == "/Items" then
    if url:find("searchTerm=missing",1,true) then return ok{Items={}} end
    return ok{Items={item(1),item(2),item(3)},TotalRecordCount=3}
  end
  if path == "/Playlists/"..guid(5).."/Items" then
    local offset=tonumber(url:match("startIndex=(%d+)"))
    local result={}
    for i=offset+1,math.min(102,offset+100) do result[#result+1]=item(i) end
    return ok{Items=result,TotalRecordCount=102}
  end
  error("unexpected request")
end
local function safe(value)
  if type(value)=="table" then
    for _,v in pairs(value) do safe(v) end
  elseif type(value)=="string" then
    assert(not value:find("mocktoken") and not value:find("mocksecret") and not value:find("untrusted detail"))
  end
end
jarvis = {
  settings={server="http://example.test/base/"},
  fetch=fetch, urlencode=function(s) return (s:gsub(" ","%%20")) end,
  status=safe, now=function() return 1700000000000 end,
  norm=function(q) return q:lower() end, random=math.random,
  json={encode=function(v) return v.Secret end,decode=function(v) if v=="[]" then return {} end return v end},
  store={get=function(k) return storage[k] end,set=function(k,v) storage[k]=v end},
  timers={every=function(_,fn) tick=fn end},
  audio={
    stop=function() audio={} end,
    play=function(url,opts)
      assert(url:match("/stream%.mp3%?") and url:find("api_key=mocktoken",1,true))
      generation=generation+1
      audio={generation=generation,pos=0,url=url,duration=opts.duration}
      return {ok=true,generation=generation}
    end,
    state=function() return audio end
  }
}
local server=jarvis.settings.server
jarvis.settings.server=nil
local plugin=dofile("main.lua")
plugin.init()
tick()
local ok, err=pcall(plugin.panel_action, {action="pair"})
assert(not ok and err:find("адрес сервера"))
jarvis.settings.server=server
plugin.configure()
local function music(op,args,fail)
  local r=plugin.music{op=op,args=args}
  safe(r)
  if fail then assert(r.error,op) else assert(not r.error,r.error) end
  return r.value
end
local function panel(action)
  local r=plugin.panel_action{action=action}
  safe(r)
  return r.message
end
music("play",{query="track 1"},true)
assert(panel("pair"):find("123456"))
panel("check")
assert(not storage.login)
confirmed=true
panel("check")
assert(storage.login)
jarvis.settings.server=nil
plugin=dofile("main.lua")
plugin.init()
assert(panel("check"):find("подключён"))
jarvis.settings.server=server
assert(music("play",{query="Track 2 из джеллифин"}).ID==guid(2))
local now_playing = music("snapshot")
assert(now_playing.source == "jellyfin-music" and now_playing.source_name == "Jellyfin")
audio.pos=8
local first=audio.url
assert(music("pause").paused)
music("seek",{delta=2})
assert(music("state").paused)
music("resume")
assert(audio.url~=first and audio.url:find("startTimeTicks=100000000",1,true) and audio.duration==50)
audio.pos=5
assert(music("state").pos==15)
music("play",{query="трек missing"},true)
assert(music("state").cur.ID==guid(2))
music("play_liked",{index=0})
music("queue_move",{index=0,to=1,expected=guid(2),target=guid(1)},true)
music("queue_move",{index=0,to=1,expected=guid(2),target=guid(3)})
assert(music("snapshot").next[1].ID==guid(3))
audio.ended=true
tick()
assert(music("state").cur.ID==guid(3))
music("prev")
assert(music("state").cur.ID==guid(1))
music("queue_play",{index=1,expected=guid(2)})
assert(music("state").cur.ID==guid(2))
music("prev")
assert(music("state").cur.ID==guid(1))
music("repeat",{mode="one"})
audio.ended=true
tick()
assert(music("state").cur.ID==guid(1))
music("repeat",{mode="all"})
music("next")
music("next")
music("next")
assert(music("state").cur.ID==guid(1))
local pl="playlist:"..guid(5)
assert(#music("playlist_items",{id=pl}).items==102)
music("play_playlist",{id=pl,index=100})
assert(music("state").cur.ID==guid(101))
music("repeat",{mode="off"})
audio.ended=true
tick()
audio.ended=true
tick()
assert(not music("state").active)
music("play_id",{id=guid(1)})
audio.error="mocktoken"
tick()
assert(not music("state").active)

-- One artist, a self-titled album, and unrelated or ambiguous voice input.
local ambiguous, requests, incomplete = false, 0, false
jarvis.fetch=function(url, opts)
  requests=requests+1
  assert(not url:find("рисин",1,true) or url:find("searchTerm=",1,true))
  local function rows(items) return {ok=true,status=200,body={Items=items,TotalRecordCount=#items}} end
  if url:find("artistIds="..guid(6),1,true) then return rows{item(1),item(2),item(3)} end
  if url:find("parentId="..guid(7),1,true) then return rows{item(2)} end
  if url:find("searchTerm=",1,true) and not url:find("searchTerm=rising%%20alexandria") then
    return rows{}
  end
  if url:find("/Artists",1,true) then
    local options={{Id=guid(6),Name="Rising Alexandria"},{Id=guid(9),Name="свет"},
      {Id=guid(10),Name="Radio Noise"},{Id=guid(11),Name="Sky Light"},
      {Id=guid(12),Name="Northern Lights"},{Id=guid(13),Name="Northern Wind"}}
    if ambiguous then options[2]={Id=guid(8),Name="Risin Aleksandria"} end
    local result=rows(options)
    if incomplete then result.body.TotalRecordCount=320 end
    return result
  end
  if url:find("includeItemTypes=MusicAlbum",1,true) then
    return rows{{Id=guid(7),Name="Rising Alexandria"}}
  end
  return rows{}
end
local phrase="включи рисинг александрию"
local no_audio=generation
plugin.configure()
tick()
local calls=requests
for _,other in ipairs({"включи свет","включи свет на кухне","выключи рисинг александрию",
     "включи таймер","поставь будильник","включи рисинг александрию на ютубе",
     "поставь яндекс музыку","кто такие рисинг александрия","включи рис","включи risin",
     "включи радио","включи sky","включи northern","включи рисинг на кухне","стоп"}) do
  assert(plugin.command(other)==nil,other)
end
assert(requests==calls and generation==no_audio)
local test=plugin.panel_action{action="test-phrase",step="phrase",value=phrase}
assert(test.message:find("Rising Alexandria") and test.message:find("3") and generation==no_audio)
for _,cmd in ipairs({phrase,"включи рисин александрию","поставь группу Rising Alexandria",
                     "включи рисинг","включи рисин","включи Rising",
                     "включи рисинг александрию в Jellyfin",
                     "джарвис включи рисинг александрия из джеллифин"}) do
  local count, network=generation, requests
  assert(plugin.command(cmd).passthrough==true,cmd)
  assert(generation==count and network==requests and not music("state").active)
end
-- A partial transcript and the final one must not start two separate streams.
-- The host selects the player, then issues exactly one music operation.
local count = generation
assert(plugin.command("включи rising").passthrough and plugin.command(phrase).passthrough)
assert(generation==count)
assert(music("play",{query="рисинг"}).ID==guid(1))
assert(generation==count+1 and music("snapshot").queue==2)
assert(plugin.command(phrase).passthrough and generation==count+1)
music("stop")
incomplete=true
plugin.configure()
tick()
assert(plugin.command("включи rising")==nil and plugin.command(phrase).passthrough)
incomplete=false
plugin.configure()
tick()
jarvis.settings.artist_commands=false
assert(plugin.command(phrase)==nil and plugin.command("включи rising")==nil)
jarvis.settings.artist_commands=true
for _,q in ipairs({"рисин александрию", "включи рисин александрия", "группу рисинг александрию",
                   "Rising", "рисинг", "поставь музыку группы рисинг", "запусти песни группы Rising",
                   "рисинг александрия из джеллифин", "Rising Alexandria"}) do
  assert(#music("search",{query=q}).items==3,q)
  assert(music("play",{query=q}).ID==guid(1),q)
  assert(music("snapshot").queue==2)
end
assert(music("play",{query="альбом рисин александрию"}).ID==guid(2))
assert(music("snapshot").queue==0)
local before=generation
music("play",{query="чужая группа"},true)
music("play",{query="трек рисин александрия"},true)
ambiguous=true
plugin.configure()
tick()
assert(plugin.command(phrase)==nil)
assert(plugin.command("включи рисинг")==nil)
music("play",{query="рисинг"},true)
music("play",{query="рисин александрия"},true)
assert(before==generation)
music("stop")

-- A separate image on track one, inherited art on track two, none on three.
local album={Id=guid(20), Name="Album", ImageTags={Primary="album1"}}
local own, inherited, bare=item(1),item(2),item(3)
own.AlbumId, own.AlbumPrimaryImageTag, own.ImageTags=album.Id,"album1",{Primary="track1"}
inherited.AlbumId, inherited.AlbumPrimaryImageTag, inherited.ImageTags=album.Id,"album1",{}
local images, thumbs, sync_images={},{},0
local albums={album}
for i=2,9 do albums[i]={Id=guid(19+i),Name="Album "..i, ImageTags={Primary="album"..i}} end
local artist={Id=guid(35),Name="Artist",PrimaryImageTag="artist",SongCount=95,ChildCount=104,AlbumCount=9}
local playlist={Id=guid(36),Name="Playlist",ImageTags={Primary="playlist"},ChildCount=4}
local favorites, library_calls=23,0
album.RecursiveItemCount,album.ChildCount=12,2
albums[2].ChildCount=1
albums[3].ChildCount=0
albums[4].ChildCount=21
albums[5].ChildCount=111
albums[6].ChildCount=124
albums[7].ChildCount=-1
albums[8].ChildCount="many"
local panel_rows
local album_key="album:"..album.Id
jarvis.fetch_async=function(url,opts,done)
  assert(url:find("/Images/Primary",1,true) and not url:find("api_key",1,true))
  assert(opts.response_encoding=="base64" and opts.timeout_ms==1500)
  safe(url)
  if url:find("maxWidth=64&maxHeight=64",1,true) then
    thumbs[#thumbs+1]={url=url,done=done}
  else
    assert(url:find("maxWidth=320&maxHeight=320",1,true))
    images[#images+1]={url=url,done=done}
  end
end
jarvis.fetch=function(url,opts)
  library_calls=library_calls+1
  if url:find("/Images/Primary",1,true) then
    sync_images=sync_images+1
    error("blocking image request")
  end
  if url:find("isFavorite=true",1,true) and url:find("limit=0",1,true) then
    assert(url:find("enableImages=false",1,true) and url:find("includeItemTypes=Audio",1,true))
    assert(url:find("userId="..guid(20),1,true) and url:find("enableTotalRecordCount=true",1,true))
    if favorites==nil then return {ok=false,status=503} end
    return {ok=true,body={Items={},TotalRecordCount=favorites}}
  end
  assert(url:find("enableImages=true",1,true) and url:find("enableImageTypes=Primary",1,true))
  local rows={}
  if url:find("includeItemTypes=MusicAlbum",1,true) then
    assert(url:find("fields=RecursiveItemCount,ChildCount",1,true))
    rows=albums
  elseif url:find("includeItemTypes=Playlist",1,true) then
    assert(url:find("fields=ChildCount",1,true))
    rows={playlist}
  elseif url:find("/Artists",1,true) then
    if url:find("fields=ItemCounts",1,true) then rows={artist}
    else rows={{Id=artist.Id,Name=artist.Name}} end
  elseif url:find("includeItemTypes=Audio",1,true) or url:find("/Playlists/",1,true) then
    rows=panel_rows or {own,inherited,bare}
  end
  return {ok=true,body={Items=rows,TotalRecordCount=#rows}}
end
-- YaJarvis preloads the sidebar, then asks for the library on tab open.
-- Its CSP forbids direct HTTP images from another origin.
local catalog=music("library")
assert(library_calls==4 and catalog.liked and catalog.liked_count==23)
assert(catalog.artists[1].Count=="95 треков" and catalog.playlists[1].Count=="4 трека")
for i,label in ipairs({"12 треков","1 трек","0 треков","21 трек","111 треков","124 трека"}) do
  assert(catalog.albums[i].Count==label,label)
end
for i=7,9 do assert(catalog.albums[i].Count==nil) end
favorites,artist.SongCount=0,nil
local refreshed=music("library",{refresh=true})
assert(refreshed.liked_count==0 and not refreshed.artists[1].Count)
favorites=nil
local unavailable=music("library")
assert(unavailable.liked and not unavailable.liked_count and #unavailable.albums==9)
favorites,artist.SongCount=23,95
assert(#catalog.albums==9 and not catalog.albums[1].Thumb and #thumbs==3)
assert(thumbs[1].url:find("/base/Items/"..album.Id.."/Images/Primary",1,true))
music("library")
local cold=music("playlist_items",{id=album_key})
assert(cold.partial and #cold.tracks==3 and not cold.tracks[1].Art)
assert(#thumbs==3 and #images==0)
local found=music("search",{query="track"}).items
assert(found[1].Art:find("/Items/"..own.Id.."/Images/Primary",1,true))
local thumb=found[2].Art
assert(thumb:find("/base/Items/"..album.Id.."/Images/Primary",1,true) and not found[3].Art and #images==0)
music("play_liked")
audio.pos=37
local snap=music("snapshot")
assert(snap.pos==37 and snap.cover==found[1].Art and snap.track.Art==snap.cover)
assert(not snap.next[1].Art and not snap.history[1].Art)
assert(not music("state").cur.Art and music("state").cover==found[1].Art)
assert(#images==2 and images[1].url==snap.cover and images[2].url==thumb)

-- Both requests are pending. A skip must already expose the new clock and title.
music("next")
snap=music("snapshot")
assert(snap.track.Title=="Track 2" and snap.pos==0 and snap.cover==thumb)
local jpeg="data:image/jpeg;base64,/9j/"
for i=1,11 do
  assert(#thumbs==math.min(i+2,11))
  thumbs[i].done({ok=true,body_base64="/9j/"..string.format("%04d",i)})
end
catalog=music("library")
for i=1,9 do
  assert(catalog.albums[i].Thumb==jpeg..string.format("%04d",i))
end
assert(catalog.playlists[1].Thumb==jpeg.."0010" and catalog.artists[1].Thumb==jpeg.."0011")
-- All twelve rows reuse the selected album, even with a track-specific tag
-- or with no image metadata on the individual songs.
panel_rows={own,inherited,bare}
for i=4,12 do panel_rows[i]=item(i) end
local opened=music("playlist_items",{id=album_key})
assert(not opened.partial and opened.total==12 and #opened.tracks==12)
for i=1,12 do
  assert(opened.tracks[i].Art==catalog.albums[1].Thumb and opened.items[i].Art==opened.tracks[i].Art)
  assert(opened.tracks[i].ID==guid(i))
end
-- Mixed collections must match by album ID, even for identical album names.
local other=item(4)
other.AlbumId=albums[2].Id
panel_rows={own,other,bare}
for _,key in ipairs({"artist:"..artist.Id,"playlist:"..playlist.Id,"liked"}) do
  local mixed=music("playlist_tracks",{id=key})
  assert(mixed.tracks[1].Art==jpeg.."0001" and mixed.tracks[2].Art==jpeg.."0002")
  assert(not mixed.tracks[3].Art and not mixed.partial)
end
panel_rows=nil
assert(#thumbs==11 and sync_images==0)
images[2].done({ok=true,body_base64="/9j/BBBB"})
assert(music("snapshot").cover==jpeg.."BBBB" and #images==2)
audio.pos=21
music("prev")
images[1].done({ok=true,body_base64="/9j/OLD"})
snap=music("snapshot")
assert(#images==3 and snap.pos==0 and snap.track.Title=="Track 1" and snap.cover==found[1].Art)
images[3].done({ok=true,body_base64="/9j/AAAA"})
snap=music("snapshot")
assert(snap.cover==jpeg.."AAAA" and snap.track.Art==snap.cover and snap.cur.Art==found[1].Art)
assert(snap.next[1].Art==jpeg.."0001" and not snap.next[2].Art)
assert(snap.history[1].Art==jpeg.."0001" and snap.history[2].Art==jpeg.."0001")
assert(#thumbs==11 and #images==3)

-- Automatic advance uses the preloaded image, then clears it on a bare track.
audio.pos, audio.ended=60,true
tick()
snap=music("snapshot")
assert(snap.track.Title=="Track 2" and snap.pos==0 and snap.cover==jpeg.."BBBB" and #images==3)
music("next")
assert(not music("snapshot").cover and not music("snapshot").track.Art)
music("play_liked")
images[4].done({ok=false,status=0})
assert(music("snapshot").cover==found[1].Art and music("state").playing)
assert(music("snapshot").track.Art==found[1].Art and #images==5)
music("stop")
images[5].done({ok=true,body_base64="/9j/LATE"})
assert(not music("snapshot").cover)
-- Stopping playback keeps the library. A new image tag invalidates only its entry.
assert(music("library").albums[1].Thumb==jpeg.."0001")
album.ImageTags.Primary="changed"
albums[2].ImageTags={}
catalog=music("library")
assert(not catalog.albums[1].Thumb and not catalog.albums[2].Thumb and #thumbs==12)
assert(not music("playlist_items",{id=album_key}).tracks[1].Art)
assert(thumbs[12].url:find("tag=changed",1,true))
thumbs[12].done({ok=false,status=404})
assert(not music("library").albums[1].Thumb and #thumbs==12)
music("library",{refresh=true})
thumbs[13].done({ok=true,body_base64="/9j/"..string.rep("A",13000)})
assert(not music("library").albums[1].Thumb and #thumbs==13)
music("library",{refresh=true})
thumbs[14].done({ok=true,body_base64="/9j/GOOD"})
assert(music("library").albums[1].Thumb==jpeg.."GOOD")
assert(music("playlist_items",{id=album_key}).tracks[1].Art==jpeg.."GOOD")
-- Discard an old callback even if the same user and image URL return.
album.ImageTags.Primary="another"
music("library")
local media_fetch, async_fetch=jarvis.fetch, jarvis.fetch_async
jarvis.fetch=fetch
panel("logout")
panel("pair")
panel("check")
jarvis.fetch=media_fetch
jarvis.fetch_async=function() error("too many requests") end
assert(not music("library").albums[1].Thumb and #thumbs==15)
jarvis.fetch_async=async_fetch
assert(not music("library").albums[1].Thumb)
assert(#thumbs==17)
thumbs[15].done({ok=true,body_base64="/9j/LATE"})
assert(not music("library").albums[1].Thumb and not music("library").albums[3].Thumb)
assert(#thumbs==18)
jarvis.fetch_async=function() error("too many requests") end
music("play_liked")
assert(music("snapshot").cover==found[1].Art)
music("stop")
jarvis.fetch_async=nil
assert(music("library").albums[1].Thumb:find("http://example.test/base/Items/"..album.Id,1,true))
assert(music("playlist_items",{id=album_key}).tracks[1].Art==found[1].Art)
music("play_liked")
assert(music("snapshot").next[1].Art==thumb and music("snapshot").history[1].Art==found[1].Art)
music("next")
assert(music("snapshot").track.Art==thumb and sync_images==0)
music("stop")
jarvis.fetch=fetch
disconnected=true
music("search",{query="test"},true)
disconnected=false
expired=true
music("play_id",{id=guid(1)},true)
assert(not storage.login and not music("state").active)
expired=false
panel("pair")
panel("check")
panel("logout")
assert(not storage.login)

-- HTTPS image URLs already satisfy the panel's policy.
jarvis.settings.server="https://example.test/base"
storage.login={server=jarvis.settings.server,token="mocktoken",user=guid(20)}
jarvis.fetch, jarvis.fetch_async=media_fetch,async_fetch
plugin=dofile("main.lua")
plugin.init()
assert(music("library").albums[1].Thumb:find("https://example.test/base/Items/"..album.Id,1,true))
assert(music("playlist_items",{id=album_key}).tracks[1].Art:find("https://example.test/base/Items/"..own.Id,1,true))
music("play_liked")
assert(music("snapshot").next[1].Art:match("^https://") and music("snapshot").history[1].Art:match("^https://"))
music("stop")
assert(#thumbs==18 and sync_images==0)

-- A list can also be opened before the catalog, or have an unlisted album.
jarvis.settings.server=server
storage.login={server="http://example.test/base",token="mocktoken",user=guid(20)}
plugin=dofile("main.lua")
plugin.init()
panel_rows={inherited,inherited,bare}
local direct=music("playlist_items",{id=album_key})
assert(direct.partial and not direct.tracks[1].Art and #thumbs==19)
thumbs[19].done({ok=true,body_base64="/9j/COLD"})
direct=music("playlist_items",{id=album_key})
assert(not direct.partial and direct.tracks[1].Art==jpeg.."COLD" and direct.tracks[2].Art==jpeg.."COLD")
assert(not direct.tracks[3].Art and #thumbs==19)
panel_rows={own}
assert(music("playlist_items",{id="liked"}).partial and #thumbs==20)
thumbs[20].done({ok=false,status=404})
local broken=music("playlist_items",{id="liked"})
assert(not broken.partial and not broken.tracks[1].Art and #thumbs==20 and sync_images==0)

-- Playback by voice before the first library request. The core records
-- state.cur, then combines it with snapshot.history by ID and timestamp.
plugin=dofile("main.lua")
plugin.init()
local now=1700000000000
jarvis.now=function() return now end
local second=item(4)
second.AlbumId,second.AlbumPrimaryImageTag=albums[2].Id,"album2"
panel_rows={inherited,second,bare}
local reply=plugin.music{op="play_liked"}
assert(not reply.error and not reply.state.cur.Art and reply.state.cover==thumb)
local launched=reply.state.cur.Updated
now,audio.pos=now+500,0.5
snap=music("snapshot")
assert(#thumbs==22 and not snap.next[1].Art and not snap.history[1].Art)
assert(snap.history[1].Updated>launched and snap.pos==0.5)
assert(thumbs[21].url:find(second.AlbumId,1,true) and thumbs[22].url:find(album.Id,1,true))
music("queue_move",{index=0,to=1,expected=second.Id,target=bare.Id})
assert(music("snapshot").next[2].ID==second.Id and #thumbs==22)
thumbs[22].done({ok=true,body_base64="/9j/HIST"})
thumbs[21].done({ok=true,body_base64="/9j/NEXT"})
snap=music("snapshot")
assert(snap.queue==2 and not snap.next[1].Art and snap.next[2].Art==jpeg.."NEXT")
assert(snap.history[1].Art==jpeg.."HIST" and snap.track.Art==thumb)
music("queue_play",{index=1,expected=second.Id})
snap=music("snapshot")
assert(snap.history[2].Art==jpeg.."HIST" and snap.history[1].Art==jpeg.."NEXT")
assert(snap.track.Art:find("maxWidth=320",1,true) and not music("state").cur.Art)
music("stop")
assert(music("snapshot").history[2].Art==jpeg.."HIST" and #thumbs==22)

-- Same scale as a 95-track artist queue. No new JPEGs per snapshot.
panel_rows={}
for i=1,95 do
  local song=item(100+i)
  song.AlbumId,song.AlbumPrimaryImageTag=album.Id,"album1"
  panel_rows[i]=song
end
music("play_liked")
snap=music("snapshot")
assert(snap.queue==94 and #snap.next==50)
for i,t in ipairs(snap.next) do assert(t.ID==panel_rows[i+1].Id and t.Art==jpeg.."HIST") end
for i=1,30 do music("next") end
snap=music("snapshot")
assert(snap.queue==64 and #snap.history==30 and #thumbs==22 and sync_images==0)
for i,t in ipairs(snap.history) do assert(t.ID==panel_rows[32-i].Id and t.Art==jpeg.."HIST") end
print("Music contract tests OK")
dofile("tests/playback.lua")
dofile("tests/queue.lua")
