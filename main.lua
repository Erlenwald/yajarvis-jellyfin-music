-- YaJarvis handles speech, mixing and output. Artwork URLs never include a token.
local source, name = "jellyfin-music", "Jellyfin"
local device, base, session, pending
local queue, history, liked, previous = {}, {}, {}, {}
local current, generation, paused, offset, position, failure, mode
local max_tracks = 1000
local artist_index, refresh_at = nil, 0
local covers = {}
local thumb_limit, jpeg_limit = 2 * 1024 * 1024, 12 * 1024
local cover_size = "maxWidth=320&maxHeight=320&quality=85"
local thumb_size = "maxWidth=64&maxHeight=64&quality=75"

local function new_thumbnails(catalog)
  return {catalog=catalog or {albums={}, urls={}}, slots={}, jobs={}, index=1, bytes=0}
end
local thumbnails, thumb_requests = new_thumbnails(), 0

local function str(v)
  return type(v) == "string" and v or ""
end

local function decode(body)
  local ok, result = pcall(jarvis.json.decode, body)
  if not ok or type(result) ~= "table" then error("Неверный ответ Jellyfin.", 0) end
  return result
end

local function array(t)
  return #t > 0 and t or decode("[]")
end

local function id(v)
  if not str(v):match("^[%x%-]+$") or #v:gsub("%-", "") ~= 32 then
    error("Неверный идентификатор Jellyfin.", 0)
  end
  return v
end

local function query(params)
  local parts = {}
  for k, v in pairs(params) do
    parts[#parts+1] = k .. "=" .. jarvis.urlencode(tostring(v))
  end
  return "?" .. table.concat(parts, "&")
end

local function authorization(login)
  local auth = 'MediaBrowser Client="YaJarvis Music", Device="YaJarvis", DeviceId="' .. device .. '", Version="0.2.1"'
  if login then auth = auth .. ', Token="' .. login.token .. '"' end
  return auth
end

-- One outstanding POST per login. Each listen holds at most one unsent
-- position, even when the server is slower than the player controls.
local reports, listen, reported = {}, nil, false
local saved_playback, saved_pause, dirty, retry_write, next_save

local function deliver(outbox)
  local entry = outbox[1]
  if outbox.busy or not entry then return end
  local path, body
  if entry.start then
    path, body, entry.start = "", entry.start, nil
  elseif entry.stop then
    path, body = "/Stopped", entry.stop
    table.remove(outbox, 1)
  elseif entry.progress then
    path, body, entry.progress = "/Progress", entry.progress, nil
  else
    return
  end
  -- A timeout can mean the server already counted the start. Never replay it.
  -- A late result can only release its own slot, never change the player.
  outbox.busy = body
  local function done()
    if outbox.busy ~= body then return end
    outbox.busy = nil
    deliver(outbox)
  end
  local ok = pcall(function()
    jarvis.fetch_async(entry.login.server .. "/Sessions/Playing" .. path, {
      method="POST", timeout_ms=4500, body=jarvis.json.encode(body),
      headers={Authorization=authorization(entry.login), ["Content-Type"]="application/json"}
    }, done)
  end)
  if not ok then
    done()
  elseif path=="" and entry==listen then
    -- Preserve the fact that a start was submitted, even if the player
    -- restarts before the first periodic position checkpoint.
    reported, dirty = true, true
  end
end

local function report_position(event)
  if not listen or (event == "progress" and not listen.due) then return end
  local body = {ItemId=current.ID, MediaSourceId=current.ID, PlaySessionId=listen.stream,
                PositionTicks=math.floor(position * 10000000)}
  if event == "stop" or event == "error" then
    -- A stop supersedes any position still waiting for delivery.
    body.Failed = event == "error"
    if listen.due then listen.stop, listen.progress = body, nil end
    listen = nil
  else
    body.IsPaused, body.CanSeek, body.PlayMethod = paused, true, "Transcode"
    if event == "start" then
      -- Drop an unsent skip on overflow. Preserve the in-flight listen and
      -- always keep the track the listener finally settles on.
      if #reports >= 8 then table.remove(reports, 2) end
      if reported then listen.progress = body else listen.start = body end
      reports[#reports+1] = listen
    else
      listen.progress = body
    end
    listen.due = jarvis.now() + 15000
  end
  deliver(reports)
end

local function disable_reports()
  -- Discard starts that have not left the device. Only an already reported
  -- listen may still need a final stop, with its original server and account.
  for i=#reports,1,-1 do
    if reports[i].start then table.remove(reports, i) end
  end
  report_position("stop")
end

-- The host rewrites the entire encrypted store on every set. Keep a single
-- compact record and commit only after a transport/queue operation is complete.
local function write_playback()
  local ok = pcall(jarvis.store.set, "playback", saved_playback)
  retry_write = not ok
  if not ok then jarvis.status("Не удалось сохранить очередь Jellyfin на колонке.") end
  return ok
end

local function same_playback(a,b)
  if not a or a.state~=b.state or a.mode~=b.mode or a.index~=b.index or a.ms~=b.ms
    or a.reported~=b.reported or #a.recent~=#b.recent then return false end
  for i,t in ipairs(a.recent) do
    if b.recent[i].ID~=t.ID or b.recent[i].Updated~=t.Updated then return false end
  end
  if not a.order then return not b.order end
  if not b.order or #a.order~=#b.order then return false end
  for i,key in ipairs(a.order) do if b.order[i]~=key then return false end end
  return true
end

local function history_text(s)
  -- Bound even pathological tags without splitting UTF-8 characters.
  if #s <= 256 then return s end
  local cut = 257
  while cut>1 and s:byte(cut)>=128 and s:byte(cut)<192 do cut=cut-1 end
  return s:sub(1,cut-1)
end

local function checkpoint(state)
  dirty, next_save = false, jarvis.now()+30000
  if not session or not history[1] then return end
  local data = {version=1, server=base, user=session.user, recent={},
                state=state or (paused and "paused" or "playing")}
  for i,t in ipairs(history) do
    data.recent[i] = {ID=t.ID, Updated=t.Updated, Duration=t.Duration,
                      Title=history_text(t.Title), Author=history_text(t.Author)}
  end
  if data.state ~= "finished" then
    data.order, data.index, data.mode = {}, #previous+1, mode
    for i,t in ipairs(previous) do data.order[i] = t.ID end
    data.order[data.index] = current.ID
    for i,t in ipairs(queue) do data.order[data.index+i] = t.ID end
    data.ms = math.floor(position*1000)
    data.reported = reported
  end
  if same_playback(saved_playback,data) and not retry_write then return end
  saved_playback = data
  write_playback()
end

local function load_playback(data)
  assert(session and type(data)=="table" and data.version==1
         and data.server==base and data.user==session.user)
  assert(type(data.recent)=="table" and #data.recent>=1 and #data.recent<=30)
  local recent = {}
  for i,t in ipairs(data.recent) do
    assert(type(t)=="table" and type(t.Title)=="string" and type(t.Author)=="string"
           and #t.Title<=256 and #t.Author<=256 and type(t.Duration)=="number"
           and t.Duration>=0 and type(t.Updated)=="number" and t.Updated>=0)
    recent[i] = {ID=id(t.ID), Updated=t.Updated, Duration=t.Duration, Title=t.Title, Author=t.Author}
  end
  if data.state == "finished" then
    assert(data.order==nil)
  else
    assert(data.state=="paused" or data.state=="playing" or data.state=="stopped")
    assert(data.mode=="off" or data.mode=="one" or data.mode=="all")
    assert(type(data.order)=="table" and #data.order>=1 and #data.order<=max_tracks)
    assert(math.type(data.index)=="integer" and data.index>=1 and data.index<=#data.order)
    assert(math.type(data.ms)=="integer" and data.ms>=0 and type(data.reported)=="boolean")
    for i=1,#data.order do id(data.order[i]) end
    assert(data.order[data.index]==recent[1].ID)
  end
  history, saved_playback = recent, data
  -- YaJarvis routes voice controls only to an active player. Expose the
  -- validated local track as paused until the first explicit transport action.
  if data.order then saved_pause = data end
end

local function discard_playback()
  saved_playback, dirty, retry_write, next_save = nil, false, false, nil
  pcall(jarvis.store.set, "playback", nil)
end

local function reset(message, detached)
  report_position(message and "error" or "stop")
  saved_pause = nil
  if not detached then jarvis.audio.stop() end
  covers = {}
  current, generation, paused, offset, position = nil, nil, false, 0, 0
  queue, previous, failure = {}, {}, message or ""
end

local function clear_session(revoked)
  if revoked then
    -- Logout or HTTP 401 already invalidated this login. Cancel queued work.
    reports.busy, listen = nil, nil
  else
    disable_reports()
  end
  reports = {}
  reset()
  discard_playback()
  thumbnails = new_thumbnails()
  artist_index, refresh_at = nil, 0
  session, pending, history, liked, mode = nil, nil, {}, {}, "off"
  jarvis.store.set("login", nil)
  jarvis.status("Получите код для входа в Jellyfin")
end

local function request(path, params, method, body, anonymous, timeout)
  if not base then error("Сначала укажите адрес сервера Jellyfin в настройках.", 0) end
  if not anonymous then
    if not session then error("Подключите Jellyfin по коду в настройках плагина.", 0) end
    if params then params.userId = session.user end
  end
  local headers = { Authorization = authorization(not anonymous and session) }
  if body then headers["Content-Type"] = "application/json" end
  local url = base .. path .. (params and query(params) or "")
  local ok, r = pcall(jarvis.fetch, url, {
    method = method or "GET", headers = headers, timeout_ms = timeout or 4500,
    body = body and jarvis.json.encode(body) or nil
  })
  if not ok then error("Нет ответа Jellyfin. Проверьте адрес и сеть колонки.", 0) end
  if not r.ok then
    if r.status == 401 and not anonymous then
      clear_session(true)
      error("Сеанс Jellyfin истёк. Подключите колонку заново.", 0)
    end
    if r.status == 403 then error("Jellyfin запретил операцию. Проверьте права пользователя.", 0) end
    if r.status == 404 and anonymous then error("Проверьте Quick Connect в Jellyfin и получите новый код.", 0) end
    error("Ошибка Jellyfin, HTTP " .. tostring(r.status), 0)
  end
  if r.status == 204 or r.body == "" then return {} end
  return decode(r.body)
end

local function panel(req)
  if req.action == "logout" then
    local ok = not session or pcall(request, "/Sessions/Logout", nil, "POST")
    clear_session(ok)
    return {message = ok and "Колонка отключена." or "Вход удалён с колонки. Завершите сеанс также на сервере."}
  end
  if req.action == "pair" then
    if session then error("Сначала выйдите из текущего аккаунта Jellyfin.", 0) end
    local r = request("/QuickConnect/Initiate", nil, "POST", nil, true)
    if str(r.Secret) == "" or not str(r.Code):match("^%d+$") then error("Сервер не выдал код.", 0) end
    pending = {secret = r.Secret, expires = jarvis.now() + 180000}
    return {message = "Код " .. r.Code .. ". Введите его в профиле Jellyfin → Быстрое подключение. Затем нажмите «Завершить вход и проверить»."}
  end
  if req.action ~= "check" then error("Неизвестное действие.", 0) end
  if not session then
    if not pending or pending.expires <= jarvis.now() then error("Получите новый код Jellyfin.", 0) end
    local r = request("/QuickConnect/Connect", {secret=pending.secret}, "GET", nil, true)
    if r.Authenticated ~= true then return {message="Сначала подтвердите код в Jellyfin."} end
    local login = request("/Users/AuthenticateWithQuickConnect", nil, "POST", {Secret=pending.secret}, true)
    if not str(login.AccessToken):match("^[%w_%.%-]+$") or type(login.User) ~= "table" then
      error("Не удалось войти в Jellyfin.", 0)
    end
    session = {token=login.AccessToken, user=id(login.User.Id), server=base}
    jarvis.store.set("login", session)
    pending = nil
  end
  local r = request("/Items", {recursive=true, includeItemTypes="Audio", limit=1, enableImages=false})
  local message = "Jellyfin подключён. Доступно треков — " .. tostring(r.TotalRecordCount or 0) .. "."
  jarvis.status(message)
  return {message=message}
end

-- A track may have its own artwork or inherit it from its album.
local function artwork(v, small)
  local key = v.Id
  local tag = type(v.ImageTags) == "table" and v.ImageTags.Primary or nil
  if str(tag) == "" then tag = v.PrimaryImageTag end
  if str(tag) == "" then key, tag = v.AlbumId, v.AlbumPrimaryImageTag end
  if str(tag) == "" then key, tag = v.ParentPrimaryImageItemId, v.ParentPrimaryImageTag end
  if str(tag) == "" or not str(key):match("^[%x%-]+$") or #key:gsub("%-", "") ~= 32 then return end
  local size = small and thumb_size or cover_size
  return base .. "/Items/" .. key .. "/Images/Primary?format=Jpg&" .. size .. "&tag=" .. jarvis.urlencode(tag)
end

local function jpeg(r, limit)
  if type(r) ~= "table" or not r.ok then return end
  local data = str(r.body_base64)
  if #data <= limit and data:sub(1,4) == "/9j/" then
    return "data:image/jpeg;base64," .. data
  end
end

-- Never wait for a JPEG in a player request. Older hosts use the public URL.
local function warm_cover(url)
  if not url then return end
  local now = jarvis.now()
  local old = covers[url]
  if old and (old.data or now < old.retry) then return end
  local slot = {retry=now + 60000}
  covers[url] = slot
  pcall(jarvis.fetch_async, url, {
    method="GET", timeout_ms=1500, response_encoding="base64"
  }, function(r)
    if covers[url] == slot then slot.data = jpeg(r, 160 * 1024) end
  end)
end

local function warm_covers()
  if not current or not jarvis.fetch_async then return end
  local now, upcoming = current.Art, queue[1] and queue[1].Art
  for url in pairs(covers) do
    if url ~= now and url ~= upcoming then covers[url] = nil end
  end
  warm_cover(now)
  warm_cover(upcoming)
end

-- The panel blocks cross-origin HTTP images. Its initial library request
-- primes the cache before it asks for the collection shown in the player.
local function inline_art()
  return jarvis.fetch_async and base and base:match("^http://")
end

local function thumbnail(cache, url, refresh)
  if not url then return end
  if cache.slots[url] then return cache.slots[url] end
  local slot = thumbnails.slots[url] or {}
  cache.slots[url] = slot
  if slot.data then
    cache.bytes = cache.bytes + #slot.data
  elseif not slot.loading and (refresh or jarvis.now() >= (slot.retry or 0)) then
    cache.jobs[#cache.jobs+1] = url
  end
  return slot
end

local function load_thumbnails()
  local cache = thumbnails
  while thumb_requests < 3 and cache.jobs[cache.index] and cache.bytes + jpeg_limit <= thumb_limit do
    local url = cache.jobs[cache.index]
    local slot = cache.slots[url]
    cache.index = cache.index + 1
    slot.loading = true
    thumb_requests = thumb_requests + 1
    local ok = pcall(jarvis.fetch_async, url, {
      method="GET", timeout_ms=1500, response_encoding="base64"
    }, function(r)
      thumb_requests = thumb_requests - 1
      if thumbnails.slots[url] == slot then
        slot.loading = false
        local data = jpeg(r, jpeg_limit)
        if data and thumbnails.bytes + #data <= thumb_limit then
          slot.data = data
          thumbnails.bytes = thumbnails.bytes + #data
        else
          slot.retry = jarvis.now() + 60000
        end
      end
      load_thumbnails()
    end)
    if not ok then
      thumb_requests = thumb_requests - 1
      slot.loading = false
      -- A full host callback queue can recover on the next library request.
      cache.jobs = {}
      break
    end
  end
end

-- Playlist and queue snapshots can arrive interleaved. Retain the other
-- view's images and in-flight requests, but not every list ever opened.
local function use_row_cache(cache, view, other)
  cache[view] = {}
  for url in pairs(cache.slots) do cache[view][#cache[view]+1] = url end
  cache[other] = thumbnails[other]
  for _, url in ipairs(cache[other] or {}) do thumbnail(cache, url) end
  for _, url in ipairs(cache.catalog.urls) do thumbnail(cache, url) end
  thumbnails = cache
  load_thumbnails()
end

-- Only public track metadata goes to the panel, voice engine and queue.
local function track(v)
  local artist = type(v.Artists) == "table" and table.concat(v.Artists, ", ") or str(v.AlbumArtist)
  local key = id(v.Id)
  if type(v.UserData) == "table" then liked[key] = v.UserData.IsFavorite == true or nil end
  return {ID=key, Title=str(v.Name), Author=artist, Album=str(v.Album), Art=artwork(v),
          AlbumID=type(v.AlbumId)=="string" and v.AlbumId or nil,
          Duration=(tonumber(v.RunTimeTicks) or 0) / 10000000}
end

local function list(path, params, limit, convert)
  local result, total = {}, 0
  params.enableImages, params.enableUserData = true, true
  params.enableImageTypes, params.imageTypeLimit = "Primary", 1
  local start = 0
  repeat
    params.startIndex, params.limit = start, math.min(100, limit - start)
    local data = request(path, params)
    if type(data.Items) ~= "table" then error("Jellyfin не вернул список.", 0) end
    total = tonumber(data.TotalRecordCount) or #data.Items
    for _, v in ipairs(data.Items) do
      local item = convert(v)
      if item then result[#result+1] = item end
    end
    start = start + #data.Items
  until start >= total or start >= limit or #data.Items == 0
  return result, total
end

local function tracks(params, limit, path, convert)
  convert = convert or track
  if not path then params.recursive, params.includeItemTypes = true, "Audio" end
  return list(path or "/Items", params, limit or max_tracks, function(v)
    if v.Type == "Audio" then return convert(v) end
  end)
end

local function count_value(value)
  local n = math.tointeger(value)
  if n and n >= 0 then return n end
end

local function track_count(kind, v)
  -- Artist ChildCount can include albums and videos as well as songs.
  local n = count_value(v.SongCount)
  if kind == "album" then n = n or count_value(v.RecursiveItemCount) or count_value(v.ChildCount) end
  if kind == "playlist" then n = n or count_value(v.ChildCount) end
  if not n then return end
  local last, pair = n % 10, n % 100
  local word = "треков"
  if pair < 11 or pair > 14 then
    if last == 1 then word = "трек"
    elseif last >= 2 and last <= 4 then word = "трека" end
  end
  return n .. " " .. word
end

local function groups(kind, search, fields)
  local params = {searchTerm=search, sortBy="SortName", fields=fields}
  local path = kind == "artist" and "/Artists" or "/Items"
  if kind ~= "artist" then
    params.recursive = true
    params.includeItemTypes = kind == "album" and "MusicAlbum" or "Playlist"
  end
  return list(path, params, search and 30 or 300, function(v)
    if kind == "playlist" and v.MediaType == "Video" then return end
    return {ID=kind .. ":" .. id(v.Id), kind=kind, Title=str(v.Name), Author=str(v.AlbumArtist),
            Thumb=artwork(v, true), Count=fields and track_count(kind, v)}
  end)
end

local function library(refresh)
  local result = {playlists=array(groups("playlist", nil, "ChildCount")),
                  albums=array(groups("album", nil, "RecursiveItemCount,ChildCount")),
                  artists=array(groups("artist", nil, "ItemCounts")), liked=true}
  -- Ask for the total only. The local liked table contains just the tracks seen so far.
  local ok, favorites = pcall(request, "/Items", {recursive=true, includeItemTypes="Audio",
    isFavorite=true, limit=0, enableTotalRecordCount=true, enableImages=false, enableUserData=false})
  if ok then result.liked_count = count_value(favorites.TotalRecordCount)
  elseif not session then error(favorites, 0) end
  if not inline_art() then return result end
  local cache = new_thumbnails()
  for _, items in ipairs({result.albums, result.playlists, result.artists}) do
    for _, item in ipairs(items) do
      local catalog = cache.catalog
      if item.kind == "album" then catalog.albums[item.ID] = item.Thumb end
      catalog.urls[#catalog.urls+1] = item.Thumb
      local slot = thumbnail(cache, item.Thumb, refresh)
      item.Thumb = slot and slot.data
    end
  end
  thumbnails = cache
  load_thumbnails()
  return result
end

local function group_tracks(key, limit, convert)
  if key == "liked" then return tracks({isFavorite=true, sortBy="SortName"}, nil, nil, convert) end
  local kind, value = key:match("^(%a+):(.+)$")
  if kind == "artist" then return tracks({artistIds=id(value), sortBy="Album,ParentIndexNumber,IndexNumber"}, limit, nil, convert) end
  if kind == "album" then return tracks({parentId=id(value), sortBy="ParentIndexNumber,IndexNumber"}, limit, nil, convert) end
  if kind == "playlist" then return tracks({}, max_tracks, "/Playlists/" .. id(value) .. "/Items", convert) end
  error("Неизвестная подборка Jellyfin.", 0)
end

-- Render only panel rows here. Playback keeps its original 320px track URLs.
local function playlist_items(a)
  local key = str(a.id)
  if not inline_art() then
    local items, total = group_tracks(key)
    return {items=array(items), tracks=array(items), total=total}
  end
  local cache = new_thumbnails(thumbnails.catalog)
  local albums = cache.catalog.albums
  -- The host serializes both aliases, including repeated copies of the same JPEG.
  local remaining, waiting = thumb_limit, false
  local items, total = group_tracks(key, nil, function(v)
    local row = track(v)
    row.Art = nil
    local url = albums[key] or albums["album:" .. str(v.AlbumId)] or artwork(v, true)
    local slot = thumbnail(cache, url, a.refresh)
    if slot and slot.data and 2 * #slot.data <= remaining then
      row.Art = slot.data
      remaining = remaining - 2 * #slot.data
    elseif slot and slot.loading then
      waiting = true
    end
    return row
  end)
  -- Prioritize visible rows, keep the catalog, and drop the previous list's extras.
  waiting = waiting or #cache.jobs > 0
  use_row_cache(cache, "list", "recent")
  -- YaJarvis re-reads partial lists while the user keeps the tab open.
  return {items=array(items), tracks=array(items), total=total, partial=waiting and thumb_requests > 0}
end

local function clean(q)
  q = " " .. jarvis.norm(str(q)) .. " "
  for _, alias in ipairs({"джеллифин", "джелифин", "jellyfin music", "jellyfin"}) do
    for _, prep in ipairs({"из", "в", "через", "на", "с"}) do
      q = q:gsub(" " .. prep .. " " .. alias .. " ", " ")
    end
  end
  return q:match("^%s*(.-)%s*$")
end

local function exact(t, q)
  return jarvis.norm(t.Title) == q or jarvis.norm(t.Author .. " " .. t.Title) == q
      or jarvis.norm(t.Title .. " " .. t.Author) == q
end

local function best(items, q)
  for _, t in ipairs(items) do
    if exact(t, q) then return t end
  end
  return items[1]
end

-- Compare whole names across scripts only after a normal Jellyfin lookup.
-- Do not infer the requested artist from the size of the library.
local letters = {}
do
  local latin = {"a","b","v","g","d","e","zh","z","i","i","k","l","m","n","o","p",
                 "r","s","t","u","f","h","ts","ch","sh","sch","","i","","e","yu","ya"}
  for i, s in ipairs(latin) do letters[0x430+i-1] = s end
end

local function spoken_key(text)
  local words = {}
  for raw in text:gmatch("%S+") do
    -- «Александрию», «Александрия» and Alexandria share the same ending.
    local word = raw:gsub("ию$", "ia"):gsub("ия$", "ia")
    local parts = {}
    for _, code in utf8.codes(word) do
      parts[#parts+1] = letters[code] or utf8.char(code)
    end
    local value = table.concat(parts):gsub("x", "ks"):gsub("ing$", "in")
    words[#words+1] = value
  end
  return table.concat(words)
end

-- The fast command hook runs before smart-home routing. Index names locally
-- so that other commands (including room and device names) never leave here.
local function refresh_artists()
  if not session or jarvis.settings.artist_commands == false then return end
  refresh_at = jarvis.now() + 60000
  local index = {names={}, spoken={}, first={}}
  local function add(bucket, key, artist)
    local prev = bucket[key]
    if prev == nil then bucket[key] = artist
    elseif prev and prev.ID ~= artist.ID then bucket[key] = false end
  end
  local artists, total = groups("artist")
  for _, artist in ipairs(artists) do
    local title = jarvis.norm(artist.Title)
    add(index.names, title, artist)
    if title:find("[a-z]") then add(index.spoken, spoken_key(title), artist) end
    -- Only a complete first word, never an arbitrary substring. Count collisions
    -- across both scripts, including single-word names and pronunciation variants.
    if #artists == total then
      local first = title:match("^%S+")
      if first then
        local key = spoken_key(first)
        if #key >= 5 then add(index.first, key, artist) end
      end
    end
  end
  artist_index = index
  refresh_at = jarvis.now() + 600000
end

local reserved = {}
for token in ("свет лампу лампы люстру подсветку вытяжку розетку телевизор таймер будильник алису яндекс радио музыку ютуб youtube колонку пылесос вентилятор кондиционер обогреватель чайник компьютер телефон плейлист альбом трек песню"):gmatch("%S+") do
  reserved[token] = true
end

local function short_artist(q)
  if not artist_index or jarvis.settings.artist_commands == false or reserved[q] or q:find("%s") then return end
  local artist = artist_index.first[spoken_key(q)]
  if not artist then return artist end
  local first = jarvis.norm(artist.Title):match("^([a-z]+) ")
  if first and #first >= 5 and (q == first or q:find("[\208\209]")) then return artist end
end

local function command_artist(text)
  if not session or not artist_index or jarvis.settings.artist_commands == false then return end
  local verb, q = jarvis.norm(text):gsub("^джарвис ", ""):match("^(%S+) (.+)$")
  if verb ~= "включи" and verb ~= "поставь" and verb ~= "запусти" then return end
  q = clean(q):gsub("^пожалуйста ", ""):gsub(" пожалуйста$", "")
  local explicit = false
  for _, prefix in ipairs({"музыку группы ", "песни группы ", "группу ", "исполнителя ", "музыку "}) do
    if q:sub(1,#prefix) == prefix then
      q, explicit = q:sub(#prefix+1), true
      break
    end
  end
  if q == "" or #q > 300 then return end
  if not explicit then
    for word in q:gmatch("%S+") do
      if reserved[word] then return end
    end
  end
  local literal = artist_index.names[q]
  if literal ~= nil then return literal end
  if q:find("[\208\209]") then
    local key = spoken_key(q)
    if #key >= 5 and artist_index.spoken[key] ~= nil then return artist_index.spoken[key] end
  end
  return short_artist(q)
end

local function resolve_group(kind, q, explicit)
  local match = best(groups(kind, q), q)
  if match and exact(match, q) then return match end
  if kind ~= "playlist" and q:find("[\208\209]") then
    local key = spoken_key(q)
    if #key >= 5 then
      local candidate
      for _, item in ipairs(groups(kind)) do
        local title = jarvis.norm(item.Title)
        if title:find("[a-z]") and spoken_key(title) == key then
          if candidate and candidate.ID ~= item.ID then
            error("Нашёл несколько совпадений. Уточните название в Jellyfin.", 0)
          end
          candidate = item
        end
      end
      if candidate then return candidate end
    end
  end
  if kind == "artist" then
    local shortened = short_artist(q)
    if shortened ~= nil then return shortened end
  end
  if explicit then return match end
end

-- Jellyfin's audio search matches titles. Try both ends of a spoken
-- artist + title request and only accept a verified combined match.
local function search(q)
  if q == "" or #q > 600 then error("Укажите название для поиска.", 0) end
  local found = tracks({searchTerm=q}, 40)
  if #found > 0 then return found end
  local first, last = q:match("^(%S+) .*%s(%S+)$")
  if not first then first, last = q:match("^(%S+) (%S+)$") end
  if first then
    for _, word in ipairs({last, first}) do
      for _, item in ipairs(tracks({searchTerm=word},100)) do
        if exact(item, q) then return {item} end
      end
    end
  end
  return found
end

local function lookup(q, kind, limit)
  if q == "" or #q > 600 then error("Укажите название для поиска.", 0) end
  if kind and kind ~= "track" then
    local group = resolve_group(kind, q, true)
    if not group then return {} end
    return group_tracks(group.ID, limit)
  end
  local found = search(q)
  local chosen = best(found, q)
  if not kind and (not chosen or not exact(chosen,q)) then
    local artist = resolve_group("artist", q)
    if artist then return group_tracks(artist.ID, limit) end
    if not chosen then
      local album = resolve_group("album", q)
      if album then return group_tracks(album.ID, limit) end
    end
  end
  if limit then return found end
  return {chosen}
end

local function select_tracks(op, a)
  local key, q = str(a.id), clean(a.query)
  if op == "play_liked" or q == "избранное" or q == "любимые треки" then key = "liked" end
  if key ~= "" then
    if op == "play_album" and not key:find(":",1,true) then key = "album:" .. key end
    if key == "liked" or key:find(":",1,true) then return group_tracks(key) end
    local item = request("/Items/" .. id(key), {})
    if item.Type ~= "Audio" then error("Нужен музыкальный трек.", 0) end
    return {track(item)}
  end
  if op ~= "search" and (a.autoplay == true or q == "музыку" or q == "музыка" or q == "случайную музыку") then
    return tracks({sortBy="Random"}, 40)
  end
  local kind = op == "play_playlist" and "playlist" or op == "play_album" and "album" or nil
  q = q:gsub("^включи ", ""):gsub("^поставь ", ""):gsub("^запусти ", "")
       :gsub("^музыку группы ", "группу "):gsub("^песни группы ", "группу "):gsub("^музыку ", "")
  local prefix, rest = q:match("^(%S+) (.+)$")
  local explicit = ({["альбом"]="album", ["исполнителя"]="artist", ["группу"]="artist",
    ["исполнитель"]="artist", ["группа"]="artist", ["группы"]="artist",
    ["плейлист"]="playlist", ["трек"]="track", ["песню"]="track"})[prefix]
  if explicit then kind, q = explicit, rest end
  return lookup(q, kind, op == "search" and 40 or nil)
end

-- Seek on the server. Transcoded streams do not reliably support byte ranges.
local function start(t, at, continuing)
  if not session then error("Сначала подключите Jellyfin.", 0) end
  -- Reusing a transcode after pause can replay the old stream from zero.
  local stream = string.format("%016x%08x%08x", jarvis.now(), jarvis.random(1,2147483647), jarvis.random(1,2147483647))
  local url = base .. "/Audio/" .. id(t.ID) .. "/stream.mp3" .. query({
    playSessionId=stream,
    api_key=session.token, deviceId=device, audioCodec="mp3", audioBitRate=192000,
    audioChannels=2, allowAudioStreamCopy=false, startTimeTicks=math.floor(at*10000000)
  })
  local ok, r = pcall(jarvis.audio.play, url, {duration=math.max(0, t.Duration-at)})
  if not ok or not r.ok then error("Не удалось открыть аудиопоток Jellyfin.", 0) end
  if not continuing then report_position("stop") end
  saved_pause = nil
  current, generation, paused, offset, position, failure = t, r.generation, false, at, at, ""
  dirty = true
  if continuing then
    if listen then
      listen.stream = stream
      report_position("progress")
    end
  else
    reported = false
    if jarvis.settings.report_playback == true and jarvis.fetch_async then
      listen = {login=session, stream=stream}
    end
    for i, old in ipairs(history) do
      if old.ID == t.ID then table.remove(history, i) break end
    end
    t.Updated = jarvis.now()
    table.insert(history, 1, t)
    if #history > 30 then table.remove(history) end
  end
  return t
end

-- Ask only on an explicit resume. Jellyfin can reorder/deduplicate an IDs
-- query, so reconstruct the original order (including duplicates) locally.
local function restore()
  local data = saved_playback
  if not data or not data.order then error("Нет сохранённой очереди Jellyfin.",0) end
  local by_id, deadline = {}, jarvis.now()+8000
  for first=1,#data.order,100 do
    local remaining = deadline-jarvis.now()
    if remaining<1000 then error("Jellyfin не успел загрузить очередь. Попробуйте продолжить ещё раз.",0) end
    local keys = table.concat(data.order,",",first,math.min(first+99,#data.order))
    local result = request("/Items", {ids=keys, includeItemTypes="Audio", recursive=true,
      enableImages=true, enableImageTypes="Primary", imageTypeLimit=1, limit=100},
      "GET",nil,false,math.min(4500,remaining))
    if type(result.Items)~="table" or (tonumber(result.TotalRecordCount) or 0)>#result.Items then
      error("Jellyfin не вернул очередь целиком. Попробуйте продолжить ещё раз.",0)
    end
    for _,v in ipairs(result.Items) do
      if v.Type=="Audio" then by_id[id(v.Id)] = track(v) end
    end
  end
  local before, after, selected, at = {}, {}, nil, 0
  for i,key in ipairs(data.order) do
    local t = by_id[key]
    if t then
      if i<data.index then before[#before+1] = t
      elseif not selected then
        selected = t
        if i==data.index then at = data.ms/1000 end
      else after[#after+1] = t end
    end
  end
  if not selected then
    error("В сохранённой очереди Jellyfin не осталось доступных треков.",0)
  end
  if selected.Duration>0 then at = math.min(at,math.max(0,selected.Duration-1)) end
  start(selected,at)
  previous, queue, mode = before, after, data.mode
  reported = data.reported and selected.ID==data.order[data.index]
  return selected
end

local function advance(ended)
  if ended and mode == "one" then return start(current, 0) end
  if #queue == 0 and mode == "all" then
    if #previous == 0 then return start(current, 0) end
    local old = current
    start(previous[1],0)
    queue, previous = previous, {}
    table.remove(queue,1)
    queue[#queue+1] = old
    return current
  elseif #queue == 0 then
    checkpoint("finished")
    reset()
    return "Остановлено."
  end
  local old = current
  start(queue[1],0)
  previous[#previous+1] = old
  return table.remove(queue,1)
end

local function poll()
  if not current or paused then return end
  local s = jarvis.audio.state()
  if s.generation ~= generation then
    -- Another source owns the stream. Never stop its audio.
    checkpoint("stopped")
    reset(nil, true)
    return
  end
  -- The core merges earlier history (possibly with old HTTP links) by Updated.
  -- Timestamp the first actual progress, not just the request to start a stream.
  if position == 0 and (s.pos or 0) > 0 and current == history[1] and inline_art() then
    current.Updated = jarvis.now()
  end
  position = offset + (s.pos or 0)
  if str(s.error) ~= "" then
    checkpoint("stopped")
    reset("Ошибка потока Jellyfin. Проверьте подключение и разрешение на перекодирование.")
    jarvis.status(failure)
  else
    if listen and (s.pos or 0) > 0 and not s.buffering then
      if not listen.due then report_position("start")
      elseif not s.ended and jarvis.now() >= listen.due then report_position("progress") end
    end
    if s.ended and not pcall(advance, true) then
      checkpoint("stopped")
      reset("Не удалось продолжить очередь Jellyfin.")
    end
  end
end

local function flush_playback()
  local due = next_save and jarvis.now()>=next_save
  if current and (dirty or (due and not paused)) then
    checkpoint()
  elseif due and retry_write then
    next_save = jarvis.now()+30000
    write_playback()
  end
end

local function with_art(t, art)
  local row = {}
  for k,v in pairs(t) do row[k] = v end
  row.Art = art
  return row
end

local function state(for_panel)
  if saved_pause then
    local t = history[1]
    return {active=true, paused=true, playing=false, cur=t, pos=saved_pause.ms/1000,
            dur=t.Duration, ["repeat"]=saved_pause.mode=="one",
            status="На паузе "..t.Author.." — "..t.Title}
  end
  local status = failure ~= "" and failure or "Сейчас ничего не играет"
  if current then status = (paused and "На паузе " or "Играет ") .. current.Author .. " — " .. current.Title end
  -- YaJarvis saves cur.Art in its history file. Keep HTTP links and JPEGs out
  -- of that field so the merged history can use the live plugin thumbnails.
  local cover = not for_panel and inline_art() and current and current.Art or nil
  return {active=current~=nil, paused=paused, playing=current~=nil and not paused,
    cur=cover and with_art(current, nil) or current or {}, cover=cover,
    pos=position, dur=current and current.Duration or 0,
    ["repeat"]=mode=="one", status=status}
end

local function snapshot_lists()
  local cache = inline_art() and new_thumbnails(thumbnails.catalog)
  local function rows(items, limit)
    local result = {}
    for i=1,math.min(limit,#items) do
      local t = items[i]
      if cache then
        local url = cache.catalog.albums["album:" .. str(t.AlbumID)]
        if not url and t.Art then url = t.Art:gsub(cover_size, thumb_size, 1) end
        local slot = thumbnail(cache, url)
        result[i] = with_art(t, slot and slot.data)
      else
        result[i] = t
      end
    end
    return array(result)
  end
  local upcoming, recent = rows(queue, 50), rows(history, 30)
  if cache and #cache.jobs > 0 and thumbnails.bytes + jpeg_limit <= thumb_limit then
    -- A voice command may start playback before the panel requests the library.
    use_row_cache(cache, "recent", "list")
  end
  return upcoming, recent
end

local function snapshot()
  local ids = {}
  for key in pairs(liked) do ids[#ids+1] = key end
  local s = state(true)
  s.source, s.source_name, s.track = source, name, s.cur
  if current and current.Art then
    local slot = covers[current.Art]
    s.cover = slot and slot.data or current.Art
    s.track = with_art(current, s.cover)
  end
  s.album, s.error = current and current.Album or "", failure
  s.loading = current ~= nil and not paused and jarvis.audio.state().buffering == true
  s.next, s.history = snapshot_lists()
  s.queue = #queue
  s.liked, s.liked_ids, s.can_like = current and liked[current.ID] or false, array(ids), true
  s.can_reorder, s.repeat_mode = true, mode
  if saved_pause then
    s.queue = #saved_pause.order-saved_pause.index
    s.repeat_mode, s.can_reorder = saved_pause.mode, false
    s.liked = liked[s.cur.ID] == true
  end
  return s
end

local function play(op, a)
  local items = select_tracks(op, a)
  if #items == 0 then error("В подборке нет доступной музыки.", 0) end
  local index = (tonumber(a.index) or 0) + 1
  if not items[index] then error("Обновите список треков.", 0) end
  if a.shuffle == true then
    for i=#items,2,-1 do
      local j = jarvis.random(1,i)
      items[i], items[j] = items[j], items[i]
    end
  end
  local first = items[index]
  if op == "enqueue" or a.queue == true then
    if not current then error("Сначала включите музыку из Jellyfin.", 0) end
    if #queue + #previous + #items - index + 2 > max_tracks then error("Очередь заполнена.", 0) end
    for i=index,#items do queue[#queue+1] = items[i] end
    dirty = true
  else
    start(first, 0)
    previous, queue = {}, {}
    for i=1,index-1 do previous[i] = items[i] end
    for i=index+1,#items do queue[#queue+1] = items[i] end
  end
  return first
end

local function queue_edit(op, a)
  local function check(index, expected)
    local i = (tonumber(index) or -1) + 1
    if not queue[i] or (str(expected) ~= "" and expected ~= queue[i].ID) then
      error("Очередь изменилась. Обновите список.", 0)
    end
    return i
  end
  local index = check(a.index, a.expected)
  if op == "queue_move" then
    local to = check(a.to, a.target)
    if to==index then return true end
    table.insert(queue, to, table.remove(queue,index))
  elseif op == "queue_play" then
    local t = queue[index]
    local old = current
    start(t, 0)
    previous[#previous+1] = old
    return table.remove(queue,index)
  else
    table.remove(queue,index)
  end
  dirty = true
  return true
end

-- A named play request goes through the shared player even on a cold
-- start, before the core has requested the first snapshot from this plugin.
local function resume_request(op, a)
  if op=="resume" or op=="resume_saved" then return true end
  if op~="play" or a.queue==true or str(a.id)~="" then return false end
  if saved_pause and a.autoplay==true then return true end
  local q = clean(a.query):gsub("^джарвис ", ""):gsub("^включи ", ""):gsub("^запусти ", "")
  if saved_pause and (q=="продолжи" or q=="продолжим") then return true end
  return q=="сохраненную очередь" or q=="сохранённую очередь"
    or q=="продолжи музыку" or q=="продолжим музыку"
end

local function run(op, a)
  if op == "state" or op == "status" then return state() end
  if op == "snapshot" then return snapshot() end
  if op == "library" then return library(a.refresh) end
  if op == "playlist_items" or op == "playlist_tracks" then
    return playlist_items(a)
  end
  if op == "search" then
    return {items=array(select_tracks(op,a))}
  end
  if resume_request(op,a) then
    if not current then return restore() end
    if paused then return start(current, position, true) end
    return current
  end
  if op == "play" or op == "play_id" or op == "play_album" or op == "play_liked"
    or op == "play_playlist" or op == "enqueue" then return play(op,a) end
  if op == "stop" then
    if current then checkpoint("stopped") end
    reset()
    return state()
  end
  if op == "like" then
    local key = id(str(a.id) ~= "" and a.id or current and current.ID or saved_pause and history[1].ID)
    local enable = a.liked ~= false
    request("/UserFavoriteItems/" .. key, {}, enable and "POST" or "DELETE")
    liked[key] = enable or nil
    return enable
  end
  if saved_pause and op=="pause" then return state() end
  if not current then error("Сейчас в Jellyfin ничего не играет.", 0) end
  if op == "pause" then
    if not paused then
      jarvis.audio.stop()
      paused = true
      dirty = true
      report_position("progress")
    end
    return state()
  elseif op == "seek" then
    local at = math.max(0, (a.abs == true and 0 or position) + (tonumber(a.delta) or 0))
    if current.Duration > 0 then at = math.min(at, math.max(0,current.Duration-1)) end
    if paused then
      position = at
      dirty = true
      report_position("progress")
      return current
    end
    return start(current, at, true)
  elseif op == "next" then return advance(false)
  elseif op == "prev" then
    if #previous == 0 then return start(current,0) end
    local old = current
    start(previous[#previous], 0)
    table.insert(queue, 1, old)
    return table.remove(previous)
  elseif op == "repeat" then
    local new_mode = (a.mode == "all" and "all") or ((a.mode=="one" or a.on==true) and "one") or "off"
    if mode~=new_mode then mode, dirty = new_mode, true end
    return mode == "one"
  elseif op == "queue_clear" then
    if #queue>0 then queue, dirty = {}, true end
    return true
  elseif op == "queue_move" or op == "queue_play" or op == "queue_remove" or op == "unqueue" then
    return queue_edit(op,a)
  end
  error("Операция не поддерживается: " .. op, 0)
end

local function configure()
  if jarvis.settings.report_playback ~= true then disable_reports() end
  local saved = jarvis.store.get("login")
  -- Older packages could supply the server solely through a manifest default.
  local configured = jarvis.settings.server
  if configured == nil and type(saved) == "table" then configured = saved.server end
  local url = str(configured):gsub("/+$", "")
  refresh_at = 0
  if url == "" or not url:match("^https?://[^/]+") or url:find("[%s@?#\\]") then
    if base then clear_session() end
    base = nil
    jarvis.status("Укажите адрес сервера Jellyfin в настройках.")
    return
  end
  if base == url then return end
  if base then clear_session() end
  base, mode, history, liked = url, "off", {}, {}
  reset()
  if type(saved)=="table" and saved.server == base then session = saved end
  local ok, data = pcall(jarvis.store.get, "playback")
  if ok and data~=nil and not pcall(load_playback,data) then discard_playback() end
  jarvis.status(session and "Jellyfin подключён" or "Получите код для входа в Jellyfin")
end

local function command(text)
  -- Returning nil lets the smart-home shortcut forward a partial name to Alice.
  -- Starting audio here bypasses the player switch in YaJarvis 0.11.9 chat.
  -- Let the assistant call play_music, which stops the previous source first.
  if command_artist(text) then return {passthrough=true} end
  return nil
end

local function panel_action(req)
  if req.action == "forget-queue" then
    if current or saved_pause then reset() end
    mode = "off"
    checkpoint("finished")
    if retry_write then return {message="Не удалось удалить сохранённую очередь. Попробуйте ещё раз."} end
    return {message="Очередь и позиция Jellyfin удалены. История сохранена."}
  end
  if req.action ~= "test-phrase" then return panel(req) end
  if req.step ~= "phrase" then
    return {message="Проверка быстрой команды без запуска плеера.",
            prompt={step="phrase",type="text",label="Введите фразу, например «включи» и имя группы"}}
  end
  if not session then return {message="Сначала подключите Jellyfin."} end
  if jarvis.settings.artist_commands == false then return {message="Быстрые команды выключены."} end
  if not pcall(refresh_artists) then return {message="Не удалось обновить список исполнителей."} end
  local artist = command_artist(req.value)
  if not artist then return {message="Плагин пропустит эту фразу. Дальше её обработает Джарвис."} end
  local ok, items, total = pcall(group_tracks, artist.ID, 1)
  if not ok or #items == 0 then return {message="У исполнителя нет доступных треков. Проверьте Jellyfin."} end
  return {message="В Jellyfin найден исполнитель " .. artist.Title .. ". Треков — " .. total .. ". Команду получит ассистент. Для запуска выберите Jellyfin основным источником или назовите сервис."}
end

return {
  init=function()
    device = jarvis.store.get("device")
    if type(device) ~= "string" then
      device = "yajarvis-" .. jarvis.now() .. "-" .. jarvis.random(100000,999999)
      jarvis.store.set("device",device)
    end
    configure()
    jarvis.timers.every(500,function()
      poll()
      flush_playback()
      warm_covers()
      if session and jarvis.settings.artist_commands ~= false and jarvis.now() >= refresh_at then
        pcall(refresh_artists)
      end
    end)
  end,
  configure=configure,
  panel_action=panel_action,
  command=command,
  on_uninstall=function() if session then panel({action="logout"}) end end,
  music=function(req)
    poll()
    local ok, result = pcall(run, req.op, type(req.args)=="table" and req.args or {})
    flush_playback()
    warm_covers()
    -- Browsing an unselected provider must not displace another paused source.
    if saved_pause and (req.op=="library" or req.op=="search" or req.op=="playlist_items"
      or req.op=="playlist_tracks" or req.op=="like") then
      if ok then return {value=result} end
      return {error=tostring(result)}
    end
    if not ok then return {state=state(), error=tostring(result)} end
    return {state=state(), value=result}
  end
}
