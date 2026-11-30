require "import"
import "android.widget.*"
import "android.view.*"
import "android.content.*"
import "android.net.Uri"
import "android.os.Handler"
import "android.os.Looper"
import "android.media.MediaPlayer"
import "android.media.AudioManager"
import "android.media.RingtoneManager"
import "android.media.MediaScannerConnection"
import "android.provider.Settings"
import "java.io.File"
import "java.io.FileOutputStream"
import "java.io.BufferedReader"
import "java.io.InputStreamReader"
import "java.net.URL"
import "java.net.URLEncoder"
import "java.util.ArrayList"
import "java.lang.String"
import "java.lang.Byte"
import "java.lang.Thread"
import "java.lang.Runnable"
import "java.lang.reflect.Array"
import "org.json.JSONObject"

local RINGTONE_DIR = "/storage/emulated/0/Ringtones"
local NOTIF_DIR = "/storage/emulated/0/Notifications"
local ALARM_DIR = "/storage/emulated/0/Alarms"
local mainHandler = Handler(Looper.getMainLooper())

local currentPlayer, bgMusicPlayer, onlineVoicePlayer = nil, nil, nil
local isPrepared, isPaused, onlineMixActive = false, false, false
local maxDurationSec = 35
local lastSavedPath, lastSavedUri = nil, nil

local showMainMenu, showBrandSubMenu, openPlayer, showDownloadedMenu, openNameRingtoneStudio

local function speak(text)
  pcall(function() if service and service.speak then service.speak(tostring(text)) end end)
end

local function copyText(label, text)
  pcall(function()
    service.getSystemService(Context.CLIPBOARD_SERVICE).setPrimaryClip(ClipData.newPlainText(label, tostring(text)))
    speak(label .. " copied")
    Toast.makeText(service, label .. " copied", Toast.LENGTH_SHORT).show()
  end)
end

local function openUrl(urlStr)
  pcall(function()
    local u = tostring(urlStr)
    if not string.match(string.lower(u), "^https?://") then u = "https://" .. u end
    local intent = Intent(Intent.ACTION_VIEW, Uri.parse(u))
    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    service.startActivity(intent)
  end)
end

local function showInfoDialog(title, message, onOkFn)
  speak(title .. ". " .. message)
  local dlg = LuaDialog(service); dlg.setTitle(title)
  local scroll = ScrollView(service); local tv = TextView(service)
  tv.setText(tostring(message)); tv.setTextSize(15); tv.setPadding(40, 25, 40, 20); tv.setTextIsSelectable(true)
  scroll.addView(tv); dlg.setView(scroll)
  dlg.setPositiveButton("OK", DialogInterface.OnClickListener{ onClick = function() if onOkFn then onOkFn() end end })
  dlg.show()
end

local function urlEncode(str)
  local ok, res = pcall(function() return URLEncoder.encode(tostring(str), "UTF-8"):gsub("%+", "%%20") end)
  return (ok and res) or tostring(str)
end

local function encodePath(path)
  local parts = {}
  for part in string.gmatch(tostring(path), "[^/]+") do table.insert(parts, urlEncode(part)) end
  return table.concat(parts, "/")
end

local function javaDirectDownload(urlStr, savePath, onDone)
  Thread(Runnable{
    run = function()
      local code, bytesSaved, errMsg = -1, 0, ""
      local ok, err = pcall(function()
        local currentUrl, conn = urlStr, nil
        for hop = 1, 5 do
          conn = URL(currentUrl).openConnection()
          conn.setInstanceFollowRedirects(false); conn.setConnectTimeout(15000); conn.setReadTimeout(22000)
          conn.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36")
          code = conn.getResponseCode()
          if code == 301 or code == 302 or code == 307 or code == 308 then
            local loc = conn.getHeaderField("Location"); conn.disconnect()
            if loc and loc ~= "" then currentUrl = tostring(loc) else break end
          else break end
        end
        if code == 200 and conn then
          local parent = File(savePath).getParentFile(); if parent and not parent.exists() then parent.mkdirs() end
          local inp, out = conn.getInputStream(), FileOutputStream(File(savePath))
          local buf = Array.newInstance(Byte.TYPE or luajava.bindClass("java.lang.Byte").TYPE, 4096)
          while true do
            local n = inp.read(buf); if n <= 0 then break end
            out.write(buf, 0, n); bytesSaved = bytesSaved + n
          end
          out.flush(); out.close(); inp.close(); conn.disconnect()
        elseif conn then conn.disconnect() end
      end)
      if not ok then errMsg = tostring(err) end
      mainHandler.post(Runnable{ run = function() onDone(code, bytesSaved, errMsg) end })
    end
  }).start()
end

-- Locked Voice Engine (Untouched)
local function fetchDirectOnlineVoice(phrase, voiceObj, savePath, onDone)
  Thread(Runnable{
    run = function()
      local logs, success = {}, false
      local function writeStream(conn)
        local parent = File(savePath).getParentFile(); if parent and not parent.exists() then parent.mkdirs() end
        local inp, out = conn.getInputStream(), FileOutputStream(File(savePath))
        local buf = Array.newInstance(Byte.TYPE or luajava.bindClass("java.lang.Byte").TYPE, 4096)
        local total = 0
        while true do
          local n = inp.read(buf); if n <= 0 then break end
          out.write(buf, 0, n); total = total + n
        end
        out.flush(); out.close(); inp.close(); return total
      end

      local ok, err = pcall(function()
        local conn = URL("https://streamlabs.com/polly/speak").openConnection()
        conn.setConnectTimeout(15000); conn.setReadTimeout(20000)
        conn.setRequestMethod("POST"); conn.setDoOutput(true)
        conn.setRequestProperty("Content-Type", "application/json")
        conn.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36")
        conn.setRequestProperty("Referer", "https://streamlabs.com/")
        local p = JSONObject()
        p.put("voice", tostring(voiceObj.mp3Voice))
        p.put("text", tostring(phrase))
        local out = conn.getOutputStream()
        out.write(String(p.toString()).getBytes("UTF-8"))
        out.flush(); out.close()
        local code = conn.getResponseCode()
        if code == 200 then
          local r = BufferedReader(InputStreamReader(conn.getInputStream(), "UTF-8"))
          local sb, l = {}, r.readLine()
          while l ~= nil do table.insert(sb, tostring(l)); l = r.readLine() end
          r.close(); conn.disconnect()
          local sUrl = tostring(JSONObject(table.concat(sb, "")).optString("speak_url", ""))
          if sUrl ~= "" and sUrl ~= "null" then
            local dc = URL(sUrl).openConnection()
            dc.setConnectTimeout(15000); dc.setReadTimeout(20000)
            if dc.getResponseCode() == 200 and writeStream(dc) > 800 then
              success = true
            else
              table.insert(logs, "Audio download failed")
            end
            dc.disconnect()
          else
            table.insert(logs, "No audio URL returned")
          end
        else
          table.insert(logs, "Voice Server HTTP " .. tostring(code))
          conn.disconnect()
        end
      end)
      if not ok then table.insert(logs, tostring(err)) end

      mainHandler.post(Runnable{ run = function() onDone(success, table.concat(logs, "\n")) end })
    end
  }).start()
end

-- Fetches Real Indian, Pakistani, Saraiki, Punjabi Songs & Ringtones
local function fetchSongsAndRingtones(query, limit, onDone)
  local url = "https://itunes.apple.com/search?term=" .. urlEncode(query) .. "&media=music&limit=" .. tostring(limit or 50)
  Http.get(url, function(code, content)
    local list = {}
    if code == 200 and content then
      local ok, json = pcall(function() return JSONObject(content) end)
      local results = (ok and json) and json.optJSONArray("results") or nil
      if results then
        for i = 0, results.length() - 1 do
          local item = results.optJSONObject(i)
          local previewUrl = item and tostring(item.optString("previewUrl", "")) or ""
          if previewUrl ~= "" then
            local tName = tostring(item.optString("trackName", "Song Tone"))
            local artist = tostring(item.optString("artistName", ""))
            local title = (artist ~= "" and not string.find(string.lower(tName), string.lower(artist), 1, true)) and (tName .. " - " .. artist) or tName
            table.insert(list, { title = title, ext = ".m4a", url = previewUrl })
          end
        end
      end
    end
    onDone(list, code)
  end)
end

local function stopOnlineMix(silent)
  onlineMixActive = false
  for _, p in ipairs({ onlineVoicePlayer, bgMusicPlayer }) do
    if p then pcall(function() if p.isPlaying() then p.stop() end; p.reset(); p.release() end) end
  end
  onlineVoicePlayer, bgMusicPlayer = nil, nil
  if not silent then speak("Preview stopped") end
end

local function stopAudio(silent)
  stopOnlineMix(true)
  local mp = currentPlayer
  currentPlayer, isPrepared, isPaused = nil, false, false
  if mp then
    pcall(function() if mp.isPlaying() then mp.stop() end; mp.reset(); mp.release() end)
    if not silent then speak("Player stopped") end
  elseif not silent then speak("No tone is playing") end
end

local function togglePauseAudio()
  if not currentPlayer or not isPrepared then speak("No tone is playing"); return end
  pcall(function()
    if currentPlayer.isPlaying() then currentPlayer.pause(); isPaused = true; speak("Paused")
    elseif isPaused then currentPlayer.start(); isPaused = false; speak("Resumed") end
  end)
end

local function playAudio(source, title)
  stopAudio(true)
  speak("Loading " .. tostring(title))
  pcall(function()
    local mp = MediaPlayer()
    currentPlayer, isPrepared, isPaused = mp, false, false
    mp.setAudioStreamType(AudioManager.STREAM_MUSIC)
    mp.setDataSource(source)
    mp.setVolume(1.0, 1.0)
    mp.setOnPreparedListener(MediaPlayer.OnPreparedListener{
      onPrepared = function(m) if currentPlayer == m then isPrepared = true; m.start(); speak("Playing " .. tostring(title)) end end
    })
    mp.setOnCompletionListener(MediaPlayer.OnCompletionListener{ onCompletion = function(m) if currentPlayer == m then stopAudio(true); speak("Tone finished") end end })
    mp.setOnErrorListener(MediaPlayer.OnErrorListener{ onError = function() stopAudio(true); speak("Playback error"); return true end })
    mp.prepareAsync()
  end)
end

local function sanitizeFileName(name, ext)
  local clean = tostring(name or "ringtone"):gsub("[\\/:*?\"<>|\r\n]", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #clean == 0 then clean = "ringtone" end
  if #clean > 55 then clean = string.sub(clean, 1, 55) end
  if string.sub(string.lower(clean), -#ext) ~= string.lower(ext) then clean = clean .. ext end
  return clean
end

local function scanMediaFile(path, onScanned)
  pcall(function()
    local arr = Array.newInstance(String, 1); Array.set(arr, 0, path)
    MediaScannerConnection.scanFile(service, arr, nil, MediaScannerConnection.OnScanCompletedListener{
      onScanCompleted = function(p, uri)
        mainHandler.post(Runnable{ run = function() if onScanned then onScanned(uri) end end })
      end
    })
    local intent = Intent(Intent.ACTION_MEDIA_SCANNER_SCAN_FILE); intent.setData(Uri.fromFile(File(path)))
    service.sendBroadcast(intent)
  end)
  if onScanned then mainHandler.postDelayed(Runnable{ run = function() onScanned(Uri.fromFile(File(path))) end }, 800) end
end

local function setFileAsDefaultRingtone(filePath, uriHint, afterFn)
  if not filePath or filePath == "" or not File(filePath).exists() then
    showInfoDialog("Save First", "Pehle ringtone ko Save karein, phir Set Default dabayein.", afterFn)
    return
  end

  local ok, err = pcall(function()
    if Settings.System.canWrite and not Settings.System.canWrite(service) then
      local intent = Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS)
      intent.setData(Uri.parse("package:" .. tostring(service.getPackageName())))
      intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
      service.startActivity(intent)
      showInfoDialog("Permission Required", "Modify System Settings ki permission allow kar ke dobara Set Default dabayein.", afterFn)
      return
    end

    local targetUri = uriHint or Uri.fromFile(File(filePath))
    RingtoneManager.setActualDefaultRingtoneUri(service, RingtoneManager.TYPE_RINGTONE, targetUri)
    showInfoDialog(
      "Default Ringtone Set",
      "Aapki ringtone default phone ringtone set ho gayi hai.\n\nFile: " .. tostring(filePath) .. "\n\nOK dabayein aur home screen par jayein.",
      function()
        stopAudio(true)
        pcall(function()
          local homeIntent = Intent(Intent.ACTION_MAIN)
          homeIntent.addCategory(Intent.CATEGORY_HOME)
          homeIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
          service.startActivity(homeIntent)
        end)
      end
    )
  end)
  if not ok then
    showInfoDialog("Not Set", "Default ringtone set nahi ho saki.\nReason: " .. tostring(err), afterFn)
  end
end

local function promptSetDefaultAfterSave(filePath, scannedUri, afterFn)
  lastSavedPath, lastSavedUri = filePath, scannedUri
  speak("Saved in Ringtones folder. Do you want to set it as default ringtone?")
  local dlg = LuaDialog(service); dlg.setTitle("Saved Successfully")
  local tv = TextView(service)
  tv.setText("Ringtone save ho gayi hai:\n" .. tostring(filePath) .. "\n\nKya aap isay default ringtone set karna chahte hain?")
  tv.setPadding(40, 25, 40, 20); dlg.setView(tv)
  dlg.setPositiveButton("Set Default", DialogInterface.OnClickListener{
    onClick = function() setFileAsDefaultRingtone(filePath, scannedUri, afterFn) end
  })
  dlg.setNegativeButton("OK", DialogInterface.OnClickListener{
    onClick = function() speak("Saved in Ringtones folder"); if afterFn then afterFn() end end
  })
  dlg.show()
end

local function showListDialog(title, items, onSelect, backFn, isMain, headerLines)
  local dlg = LuaDialog(service)
  dlg.setTitle(title)
  local lv = ListView(service)

  if headerLines and #headerLines > 0 then
    local headerBox = LinearLayout(service)
    headerBox.setOrientation(LinearLayout.VERTICAL)
    headerBox.setPadding(36, 20, 36, 16)
    for idx, line in ipairs(headerLines) do
      local htv = TextView(service)
      htv.setText(tostring(line))
      htv.setTextSize(idx == 1 and 18 or 14)
      headerBox.addView(htv)
    end
    pcall(function() lv.addHeaderView(headerBox, nil, false) end)
  end

  local arr = ArrayList()
  for i = 1, #items do arr.add(tostring(items[i])) end
  lv.setAdapter(ArrayAdapter(service, android.R.layout.simple_list_item_1, arr))
  dlg.setView(lv)

  local headerOffset = (headerLines and #headerLines > 0) and 1 or 0
  lv.onItemClick = function(p, v, pos)
    local actualIdx = pos + 1 - headerOffset
    if actualIdx < 1 then return end
    dlg.dismiss()
    if onSelect then onSelect(actualIdx) end
  end

  if backFn then
    dlg.setNegativeButton("Go Back", DialogInterface.OnClickListener{ onClick = function() backFn() end })
  else
    dlg.setNegativeButton("Exit", DialogInterface.OnClickListener{ onClick = function() if isMain then stopAudio(true) end end })
  end

  if currentPlayer or onlineMixActive then
    dlg.setNeutralButton("Stop Player", DialogInterface.OnClickListener{
      onClick = function() stopAudio(false); showListDialog(title, items, onSelect, backFn, isMain, headerLines) end
    })
  end
  dlg.show()
end

local function downloadRingtone(track, targetDir, folderLabel, afterFn)
  local dir = File(targetDir); if not dir.exists() then dir.mkdirs() end
  local fileName = sanitizeFileName(track.title, track.ext or ".mp3")
  local savePath = targetDir .. "/" .. fileName
  speak("Saving " .. track.title)
  javaDirectDownload(track.url, savePath, function(code, bytes)
    local f = File(savePath)
    if code == 200 and f.exists() and bytes > 1000 then
      scanMediaFile(savePath, function(uri) promptSetDefaultAfterSave(savePath, uri, afterFn) end)
    else
      if f.exists() then f.delete() end
      showInfoDialog("Save Failed", "File save nahi ho saki. Code: " .. tostring(code), afterFn)
    end
  end)
end

local STUDIO_VOICES = {
  { label = "Zeina - Urdu and Arabic Sweet Female", mp3Voice = "Zeina" },
  { label = "Aditi - Hindi and Urdu Clear Female", mp3Voice = "Aditi" },
  { label = "Kajal - Hindi Studio Female", mp3Voice = "Kajal" },
  { label = "Raveena - Indian Soft Female", mp3Voice = "Raveena" },
  { label = "Nidhi - Hindi Sweet Female", mp3Voice = "Nidhi" },
  { label = "Salli - English Warm Female", mp3Voice = "Salli" },
  { label = "Joanna - English Studio Female", mp3Voice = "Joanna" },
  { label = "Amy - British Clear Female", mp3Voice = "Amy" },
  { label = "Emma - British Soft Female", mp3Voice = "Emma" },
  { label = "Matthew - Deep Male Voice", mp3Voice = "Matthew" },
  { label = "Joey - Young Clear Male", mp3Voice = "Joey" },
  { label = "Brian - British Studio Male", mp3Voice = "Brian" }
}

local STUDIO_LANGUAGES = {
  { label = "Urdu", defaultVoice = 1, defaultQuery = "pakistani urdu hit songs" },
  { label = "Hindi", defaultVoice = 2, defaultQuery = "bollywood hindi hit songs" },
  { label = "Saraiki", defaultVoice = 1, defaultQuery = "saraiki songs attaullah shafaullah" },
  { label = "Punjabi", defaultVoice = 2, defaultQuery = "punjabi hit songs" },
  { label = "English", defaultVoice = 6, defaultQuery = "iphone marimba ringtone" }
}

local SONG_AND_RINGTONE_CATS = {
  { label = "Saraiki Songs & Ringtones (Shafaullah, Attaullah, Folk)", query = "saraiki songs attaullah shafaullah" },
  { label = "Urdu Songs & Ringtones (Atif Aslam, Rahat, Coke Studio)", query = "pakistani urdu songs atif aslam rahat" },
  { label = "Hindi Songs & Ringtones (Arijit, Lata, Kishore, Bollywood)", query = "bollywood hindi hit songs arijit" },
  { label = "Punjabi Songs & Ringtones (Sidhu Moose Wala, Punjabi Beats)", query = "punjabi hit songs sidhu moose wala" },
  { label = "Ready-Made Instrumental & Flute Ringtones", query = "bollywood flute ringtone instrumental" },
  { label = "Islamic, Naat & Qawwali Ringtones", query = "islamic naat nusrat fateh ali khan" }
}

local TTS_VOLUMES = {
  { label = "High (100% Full Voice)", gain = 1.0, bgGain = 0.16 },
  { label = "Medium (75% Balanced Voice)", gain = 0.75, bgGain = 0.25 },
  { label = "Low (45% Soft Voice)", gain = 0.45, bgGain = 0.35 }
}

local REPEAT_OPTIONS = { 1, 3, 5, 7 }

openNameRingtoneStudio = function(backFn)
  local state = {
    name = "",
    templateIdx = 1,
    customPhrase = nil,
    repeatIdx = 2,
    voiceIdx = 1,
    ttsVolIdx = 1,
    langIdx = 1,
    voiceOnly = false,
    selectedTrack = { title = "Auto Song / Ringtone (Urdu, Hindi, Saraiki)", url = nil, ext = ".m4a" }
  }

  local templates = {
    { fmt = "%s, please pick up the call" },
    { fmt = "%s, Assalam o Alaikum, aapka phone baj raha hai, please call uthaiye" },
    { fmt = "%s ji, aapka phone baj raha hai" },
    { fmt = "%s, please pick up the phone" },
    { fmt = "%s, someone is calling you" },
    { fmt = "%s, aapko kisi ne call ki hai, phone uthaiye" }
  }

  local function getEffectiveName()
    return tostring(state.name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  end

  local function getActivePhrase()
    local n = getEffectiveName()
    local disp = (#n > 0) and n or "Friend"
    if state.customPhrase and state.customPhrase ~= "" then return state.customPhrase end
    return string.format(templates[state.templateIdx].fmt, disp)
  end

  local showStudioMenu

  local function ensureMusicReady(onReady)
    if state.voiceOnly or (state.selectedTrack and state.selectedTrack.url and state.selectedTrack.url ~= "") then
      onReady()
      return
    end
    local q = STUDIO_LANGUAGES[state.langIdx].defaultQuery or "pakistani urdu hit songs"
    fetchSongsAndRingtones(q, 15, function(list)
      if list and #list > 0 then
        state.selectedTrack = list[1]
      end
      onReady()
    end)
  end

  local function pickTrackFromServer(title, query)
    speak("Loading songs and ringtones for " .. title)
    fetchSongsAndRingtones(query, 50, function(list)
      if not list or #list == 0 then
        speak("No tracks found")
        showStudioMenu()
        return
      end
      local labels = {}
      for i, tr in ipairs(list) do table.insert(labels, i .. ". " .. tr.title) end
      showListDialog(title .. " (" .. #list .. " Tracks)", labels, function(idx)
        state.voiceOnly = false
        state.selectedTrack = list[idx]
        speak("Selected " .. list[idx].title)
        showStudioMenu()
      end, showStudioMenu, false)
    end)
  end

  local function generateInApp(isSave)
    local n = getEffectiveName()
    if #n == 0 then
      showInfoDialog("Enter Name First", "Pehle number 1 par apna naam likhein.", showStudioMenu)
      return
    end

    stopAudio(true)
    local phrase = getActivePhrase()
    local voiceObj = STUDIO_VOICES[state.voiceIdx]
    local volObj = TTS_VOLUMES[state.ttsVolIdx]
    local repeatMax = REPEAT_OPTIONS[state.repeatIdx]
    local cacheDir = service.getCacheDir().getAbsolutePath()
    local voiceSavePath = isSave and (RINGTONE_DIR .. "/" .. sanitizeFileName(n .. " Smart Ringtone", ".mp3")) or (cacheDir .. "/_inapp_voice.mp3")

    speak(isSave and "Saving your ringtone with music, please wait" or "Loading song music and voice, please wait")

    ensureMusicReady(function()
      fetchDirectOnlineVoice(phrase, voiceObj, voiceSavePath, function(ok, log)
        if not ok then
          showInfoDialog("Voice Server Error", log, showStudioMenu)
          return
        end

        if isSave then
          if not state.voiceOnly and state.selectedTrack and state.selectedTrack.url and state.selectedTrack.url ~= "" then
            local tonePath = RINGTONE_DIR .. "/" .. sanitizeFileName(n .. " Song - " .. state.selectedTrack.title, ".m4a")
            javaDirectDownload(state.selectedTrack.url, tonePath, function(mCode, mBytes)
              local primaryPath = (mCode == 200 and mBytes > 1000) and tonePath or voiceSavePath
              scanMediaFile(voiceSavePath)
              scanMediaFile(primaryPath, function(uri) promptSetDefaultAfterSave(primaryPath, uri, showStudioMenu) end)
            end)
          else
            scanMediaFile(voiceSavePath, function(uri) promptSetDefaultAfterSave(voiceSavePath, uri, showStudioMenu) end)
          end
          return
        end

        onlineMixActive = true
        local function startVoiceLoop()
          if not onlineMixActive then return end
          local count = 0
          local function loopVoice()
            if not onlineMixActive then return end
            count = count + 1
            if count > repeatMax then stopOnlineMix(true); speak("Preview finished"); return end
            pcall(function()
              if onlineVoicePlayer then pcall(function() onlineVoicePlayer.reset(); onlineVoicePlayer.release() end) end
              local vp = MediaPlayer()
              onlineVoicePlayer = vp
              vp.setAudioStreamType(AudioManager.STREAM_MUSIC)
              vp.setDataSource(voiceSavePath)
              vp.setVolume(volObj.gain, volObj.gain)
              vp.setOnPreparedListener(MediaPlayer.OnPreparedListener{
                onPrepared = function(m)
                  if onlineMixActive and onlineVoicePlayer == m then
                    if bgMusicPlayer then pcall(function() bgMusicPlayer.setVolume(volObj.bgGain, volObj.bgGain) end) end
                    m.start()
                  end
                end
              })
              vp.setOnCompletionListener(MediaPlayer.OnCompletionListener{
                onCompletion = function()
                  if onlineMixActive then
                    if bgMusicPlayer then pcall(function() bgMusicPlayer.setVolume(0.55, 0.55) end) end
                    mainHandler.postDelayed(Runnable{ run = function() if onlineMixActive then loopVoice() end end }, 1200)
                  end
                end
              })
              vp.prepareAsync()
            end)
          end
          loopVoice()
        end

        if not state.voiceOnly and state.selectedTrack and state.selectedTrack.url and state.selectedTrack.url ~= "" then
          local mOk = pcall(function()
            local mp = MediaPlayer()
            bgMusicPlayer = mp
            mp.setAudioStreamType(AudioManager.STREAM_MUSIC)
            mp.setDataSource(state.selectedTrack.url)
            mp.setVolume(0.55, 0.55)
            mp.setLooping(true)
            mp.setOnPreparedListener(MediaPlayer.OnPreparedListener{
              onPrepared = function(m) if onlineMixActive and bgMusicPlayer == m then m.start(); mainHandler.postDelayed(Runnable{ run = startVoiceLoop }, 600) end end
            })
            mp.setOnErrorListener(MediaPlayer.OnErrorListener{ onError = function() if onlineMixActive then startVoiceLoop() end; return true end })
            mp.prepareAsync()
          end)
          if not mOk then startVoiceLoop() end
        else
          startVoiceLoop()
        end
        showStudioMenu()
      end)
    end)
  end

  showStudioMenu = function()
    local v = STUDIO_VOICES[state.voiceIdx]
    local vol = TTS_VOLUMES[state.ttsVolIdx]
    local lang = STUDIO_LANGUAGES[state.langIdx]
    local rep = REPEAT_OPTIONS[state.repeatIdx]
    local nameDisp = (#getEffectiveName() > 0) and getEffectiveName() or "Empty (Tap to Enter Name)"

    local menu = {
      "1. Enter Name: " .. nameDisp,
      "2. Choose Message: " .. getActivePhrase(),
      "3. Repeat Name Count: " .. tostring(rep) .. " Times (1, 3, 5, 7)",
      "4. Select Voice: " .. v.label,
      "5. TTS Voice Volume: " .. vol.label,
      "6. Select Language: " .. lang.label,
      "7. Songs & Ringtones (Saraiki, Urdu, Hindi, Punjabi): " .. state.selectedTrack.title,
      "8. Generate and Play",
      "9. Save",
      "10. Set Default",
      "11. Go Back"
    }

    showListDialog("My Name Ringtone", menu, function(c)
      if c == 1 then
        local dlg = LuaDialog(service); dlg.setTitle("Enter Your Name")
        local edit = EditText(service); edit.setText(state.name); edit.setHint("Type your name here..."); edit.setSingleLine(true); dlg.setView(edit)
        dlg.setPositiveButton("OK", DialogInterface.OnClickListener{
          onClick = function()
            state.name = tostring(edit.getText()):gsub("^%s+", ""):gsub("%s+$", "")
            state.customPhrase = nil
            showStudioMenu()
          end
        })
        dlg.setNegativeButton("Go Back", DialogInterface.OnClickListener{ onClick = showStudioMenu }); dlg.show()
      elseif c == 2 then
        local items = {}
        local nDisp = (#getEffectiveName() > 0) and getEffectiveName() or "Name"
        for i, t in ipairs(templates) do table.insert(items, i .. ". " .. string.format(t.fmt, nDisp)) end
        table.insert(items, "Write Custom Message")
        showListDialog("Choose Message", items, function(idx)
          if idx <= #templates then state.templateIdx = idx; state.customPhrase = nil; showStudioMenu()
          else
            local dlg = LuaDialog(service); dlg.setTitle("Custom Message")
            local edit = EditText(service); edit.setText((#getEffectiveName() > 0) and (getEffectiveName() .. ", ") or ""); dlg.setView(edit)
            dlg.setPositiveButton("OK", DialogInterface.OnClickListener{
              onClick = function()
                local txt = tostring(edit.getText()):gsub("^%s+", ""):gsub("%s+$", "")
                if #txt > 0 then state.customPhrase = txt end
                showStudioMenu()
              end
            })
            dlg.show()
          end
        end, showStudioMenu, false)
      elseif c == 3 then
        showListDialog("Repeat Name Count", { "1 Time", "3 Times", "5 Times", "7 Times" }, function(idx)
          state.repeatIdx = idx; showStudioMenu()
        end, showStudioMenu, false)
      elseif c == 4 then
        local items = {}; for i, vo in ipairs(STUDIO_VOICES) do table.insert(items, i .. ". " .. vo.label) end
        showListDialog("Select Voice", items, function(idx) state.voiceIdx = idx; showStudioMenu() end, showStudioMenu, false)
      elseif c == 5 then
        local items = {}; for i, tv in ipairs(TTS_VOLUMES) do table.insert(items, i .. ". " .. tv.label) end
        showListDialog("TTS Voice Volume", items, function(idx) state.ttsVolIdx = idx; showStudioMenu() end, showStudioMenu, false)
      elseif c == 6 then
        local items = {}; for i, lg in ipairs(STUDIO_LANGUAGES) do table.insert(items, i .. ". " .. lg.label) end
        showListDialog("Select Language", items, function(idx)
          state.langIdx = idx
          state.voiceIdx = STUDIO_LANGUAGES[idx].defaultVoice
          if not state.voiceOnly then
            state.selectedTrack = { title = "Auto (" .. STUDIO_LANGUAGES[idx].label .. " Song / Ringtone)", url = nil, ext = ".m4a" }
          end
          showStudioMenu()
        end, showStudioMenu, false)
      elseif c == 7 then
        local items = {}
        for i, rc in ipairs(SONG_AND_RINGTONE_CATS) do table.insert(items, i .. ". " .. rc.label) end
        table.insert(items, "Search Any Song, Singer or Ringtone")
        table.insert(items, "No Music (Voice Only)")
        showListDialog("Select Song or Ringtone", items, function(idx)
          if idx <= #SONG_AND_RINGTONE_CATS then
            pickTrackFromServer(SONG_AND_RINGTONE_CATS[idx].label, SONG_AND_RINGTONE_CATS[idx].query)
          elseif idx == #SONG_AND_RINGTONE_CATS + 1 then
            local dlg = LuaDialog(service); dlg.setTitle("Search Song, Singer or Ringtone")
            local edit = EditText(service); edit.setHint("Shafaullah, Attaullah, Atif, Arijit, Pasoori..."); edit.setSingleLine(true); dlg.setView(edit)
            dlg.setPositiveButton("Search", DialogInterface.OnClickListener{
              onClick = function()
                local q = tostring(edit.getText()):gsub("^%s+", ""):gsub("%s+$", "")
                if #q > 0 then pickTrackFromServer("Results: " .. q, q) else showStudioMenu() end
              end
            })
            dlg.setNegativeButton("Go Back", DialogInterface.OnClickListener{ onClick = showStudioMenu }); dlg.show()
          else
            state.voiceOnly = true
            state.selectedTrack = { title = "No Music (Voice Only)", url = "", ext = ".mp3" }
            showStudioMenu()
          end
        end, showStudioMenu, false)
      elseif c == 8 then generateInApp(false)
      elseif c == 9 then generateInApp(true)
      elseif c == 10 then setFileAsDefaultRingtone(lastSavedPath, lastSavedUri, showStudioMenu)
      elseif c == 11 then stopAudio(true); if backFn then backFn() end end
    end, function() stopAudio(true); if backFn then backFn() end end, false)
  end

  showStudioMenu()
end

local function showAboutDialog(backFn)
  showInfoDialog(
    "About - Smart Ringtone",
    "Smart Ringtone\nVersion 1.0\nProject: Noman Khan\nDeveloped by: All Technology Update\n\nDescription:\nSmart Ringtone ek complete My Name Ringtone aur Mobile Ringtone studio hai jis mein Urdu, Hindi, Saraiki, Punjabi aur English voices ke saath Pakistani aur Indian songs, ringtones aur mobile brand tones sunne, save karne aur default phone ringtone set karne ki sahulat mojood hai.",
    backFn
  )
end

local function showFeedbackDialog(backFn)
  speak("Feedback contact 03145406759")
  local dlg = LuaDialog(service); dlg.setTitle("Feedback and Support")
  local tv = TextView(service)
  tv.setText("Smart Ringtone - Version 1.0\nDeveloped by: All Technology Update\n\nFeedback and Contact Number:\n03145406759")
  tv.setTextSize(16); tv.setPadding(40, 25, 40, 20); tv.setTextIsSelectable(true); dlg.setView(tv)
  dlg.setPositiveButton("Copy Number", DialogInterface.OnClickListener{
    onClick = function() copyText("Feedback Number", "03145406759"); if backFn then backFn() end end
  })
  dlg.setNegativeButton("Go Back", DialogInterface.OnClickListener{ onClick = function() if backFn then backFn() end end })
  dlg.show()
end

local function showSocialMediaMenu(backFn)
  local links = {
    { label = "1. WhatsApp Channel - All Technology Update", url = "https://whatsapp.com/channel/0029Vb8tKjlK0IBnVVzfv50a" },
    { label = "2. WhatsApp Community Group", url = "https://chat.whatsapp.com/JGz8fgOFXth9cTWh3IRF7s?s=cl&p=a&iam=2" },
    { label = "3. YouTube Channel (0786-e9u)", url = "https://www.youtube.com/@0786-e9u" },
    { label = "4. Telegram Channel (alltechnologyupdate)", url = "https://t.me/alltechnologyupdate" },
    { label = "5. Mobile Contact and Feedback: 03145406759", copyVal = "03145406759" }
  }
  local labels = {}; for _, item in ipairs(links) do table.insert(labels, item.label) end
  showListDialog("Social Media and Support", labels, function(idx)
    local sel = links[idx]
    if sel.url then speak("Opening " .. sel.label); openUrl(sel.url)
    elseif sel.copyVal then copyText("Contact Number", sel.copyVal) end
    showSocialMediaMenu(backFn)
  end, backFn, false)
end

openPlayer = function(tracks, index, backFn, isLocal, autoStart, preferredDir, preferredLabel)
  if not tracks or #tracks == 0 then if backFn then backFn() end return end
  if index < 1 then index = #tracks end
  if index > #tracks then index = 1 end
  local track = tracks[index]
  if autoStart then playAudio(track.url, track.title) end
  local pDir, pLab = preferredDir or RINGTONE_DIR, preferredLabel or "Ringtones"
  local header = "Player (" .. index .. "/" .. #tracks .. "): " .. track.title
  local opts = isLocal and { "Play / Replay", "Pause / Resume", "Stop", "Next", "Previous", "Set as Default Ringtone", "Delete File" }
    or { "Play / Replay", "Pause / Resume", "Stop", "Next", "Previous", "Save to " .. pLab, "Save to Ringtones", "Save to Notifications", "Save to Alarms" }
  local function doneDl() openPlayer(tracks, index, backFn, isLocal, false, preferredDir, preferredLabel) end
  showListDialog(header, opts, function(c)
    if c == 1 then openPlayer(tracks, index, backFn, isLocal, true, preferredDir, preferredLabel)
    elseif c == 2 then togglePauseAudio(); openPlayer(tracks, index, backFn, isLocal, false, preferredDir, preferredLabel)
    elseif c == 3 then stopAudio(false); openPlayer(tracks, index, backFn, isLocal, false, preferredDir, preferredLabel)
    elseif c == 4 then openPlayer(tracks, index + 1, backFn, isLocal, true, preferredDir, preferredLabel)
    elseif c == 5 then openPlayer(tracks, index - 1, backFn, isLocal, true, preferredDir, preferredLabel)
    elseif c == 6 then if isLocal then stopAudio(true); setFileAsDefaultRingtone(track.url, nil, doneDl) else downloadRingtone(track, pDir, pLab, doneDl) end
    elseif c == 7 then if isLocal then stopAudio(true); File(track.url).delete(); showDownloadedMenu(showMainMenu) else downloadRingtone(track, RINGTONE_DIR, "Ringtones", doneDl) end
    elseif c == 8 then downloadRingtone(track, NOTIF_DIR, "Notifications", doneDl)
    elseif c == 9 then downloadRingtone(track, ALARM_DIR, "Alarms", doneDl) end
  end, function() stopAudio(true); if backFn then backFn() end end, false)
end

local function loadArchiveList(title, query, fallback, limitSec, dir, label, backFn)
  speak("Loading " .. title)
  local url = "https://archive.org/advancedsearch.php?q=" .. urlEncode("(" .. query .. ") AND mediatype:audio") .. "&fl%5B%5D=identifier&fl%5B%5D=title&sort%5B%5D=downloads%20desc&rows=8&page=1&output=json"
  Http.get(url, function(code, content)
    if code ~= 200 or not content then
      if fallback then loadArchiveList(title, fallback, nil, limitSec, dir, label, backFn) else speak("No tones found"); backFn() end
      return
    end
    local ok, json = pcall(function() return JSONObject(content) end)
    local docs = (ok and json and json.optJSONObject("response")) and json.optJSONObject("response").optJSONArray("docs") or nil
    if not docs or docs.length() == 0 then
      if fallback then loadArchiveList(title, fallback, nil, limitSec, dir, label, backFn) else speak("No tones found"); backFn() end
      return
    end
    local ids = {}
    for i = 0, docs.length() - 1 do
      local id = tostring(docs.optJSONObject(i).optString("identifier", ""))
      if id ~= "" then table.insert(ids, id) end
    end
    local tracks, pending, done = {}, #ids, false
    for _, id in ipairs(ids) do
      Http.get("https://archive.org/metadata/" .. urlEncode(id) .. "/files", function(mc, mcont)
        if not done and mc == 200 and mcont then
          local mok, mj = pcall(function() return JSONObject(mcont) end)
          local arr = (mok and mj) and (mj.optJSONArray("result") or mj.optJSONArray("files")) or nil
          if arr then
            for i = 0, arr.length() - 1 do
              local f = arr.optJSONObject(i)
              local fn = tostring(f.optString("name", ""))
              local ln = string.lower(fn)
              local ext = string.match(ln, "(%.%w+)$")
              if (ext == ".mp3" or ext == ".m4a" or ext == ".ogg") and not string.find(ln, "_64kb", 1, true) then
                local secs = tonumber(tostring(f.optString("length", "")):match("^(%d+)"))
                if not secs or secs <= limitSec then
                  local t = (fn:match("([^/]+)$") or fn):gsub("%.%w+$", ""):gsub("[_%-]+", " ")
                  table.insert(tracks, { title = t, ext = ext, url = "https://archive.org/download/" .. urlEncode(id) .. "/" .. encodePath(fn) })
                  if #tracks >= 60 then break end
                end
              end
            end
          end
        end
        pending = pending - 1
        if pending <= 0 and not done then
          done = true
          if #tracks == 0 then speak("No tones found"); backFn(); return end
          local labels = {}; for i, tr in ipairs(tracks) do table.insert(labels, i .. ". " .. tr.title) end
          local function showL() showListDialog(title, labels, function(idx) openPlayer(tracks, idx, showL, false, true, dir, label) end, backFn, false) end
          showL()
        end
      end)
    end
  end)
end

showDownloadedMenu = function(backFn)
  local folders = { { path = RINGTONE_DIR, tag = "Ringtone" }, { path = NOTIF_DIR, tag = "SMS" }, { path = ALARM_DIR, tag = "Alarm" } }
  local saved, labels = {}, {}
  for _, fld in ipairs(folders) do
    local d = File(fld.path)
    if d.exists() then
      local fl = d.listFiles()
      if fl then
        for i = 0, #fl - 1 do
          local f = fl[i]
          if f and f.isFile() and string.match(string.lower(tostring(f.getName())), "%.(mp3|m4a|ogg|wav)$") then
            local n = tostring(f.getName())
            table.insert(saved, { title = n:gsub("%.%w+$", ""), url = tostring(f.getAbsolutePath()) })
            table.insert(labels, #saved .. ". [" .. fld.tag .. "] " .. n)
          end
        end
      end
    end
  end
  if #saved == 0 then speak("No saved tones"); if backFn then backFn() end return end
  local function showL() showListDialog("Saved Tones", labels, function(idx) openPlayer(saved, idx, showL, true, true) end, backFn, false) end
  showL()
end

local STOCK_FB = "\"stock ringtones\" OR \"android ringtones\""
local BRANDS = {
  { name = "Vivo", q = "vivo ringtones" }, { name = "Nokia", q = "nokia ringtones" },
  { name = "Small and Keypad Mobiles", q = "nokia 1100 OR nokia 3310 ringtones" },
  { name = "Samsung", q = "samsung galaxy ringtones" }, { name = "Huawei and Honor", q = "huawei emui ringtones" },
  { name = "OnePlus", q = "oneplus oxygenos ringtones" }, { name = "Poco, Redmi and Xiaomi", q = "xiaomi miui ringtones" },
  { name = "Realme and Oppo", q = "oppo coloros ringtones" }, { name = "Tecno and Infinix", q = "tecno OR infinix ringtones" },
  { name = "Lava, Micromax and Karbonn", q = "stock android ringtones" }, { name = "iPhone", q = "iphone ringtones" },
  { name = "Nothing and ASUS ROG", q = "nothing phone OR asus rog ringtones" }, { name = "Google Pixel and Moto", q = "pixel OR motorola ringtones" },
  { name = "Sony Xperia and Ericsson", q = "sony xperia OR sony ericsson ringtones" }, { name = "Windows Lumia", q = "lumia ringtones" },
  { name = "LG, HTC, BlackBerry and itel", q = "lg OR htc OR blackberry ringtones" }
}

showBrandSubMenu = function(b)
  local sub = { b.name .. " - Call Ringtones", b.name .. " - SMS Tones", b.name .. " - Alarm Tones" }
  showListDialog(b.name, sub, function(c)
    if c == 1 then loadArchiveList(b.name .. " Call", b.q, STOCK_FB, maxDurationSec, RINGTONE_DIR, "Ringtones", function() showBrandSubMenu(b) end)
    elseif c == 2 then loadArchiveList(b.name .. " SMS", b.q .. " sms notification", STOCK_FB, 15, NOTIF_DIR, "Notifications", function() showBrandSubMenu(b) end)
    elseif c == 3 then loadArchiveList(b.name .. " Alarm", b.q .. " alarm", STOCK_FB, maxDurationSec, ALARM_DIR, "Alarms", function() showBrandSubMenu(b) end) end
  end, showMainMenu, false)
end

showMainMenu = function()
  local menu = {
    "My Name Ringtone",
    "Songs & Ringtones (Saraiki, Urdu, Hindi, Punjabi)"
  }
  for _, b in ipairs(BRANDS) do table.insert(menu, b.name) end
  table.insert(menu, "My Saved Tones (Offline Player)")
  table.insert(menu, "About")
  table.insert(menu, "Feedback (03145406759)")
  table.insert(menu, "Social Media and Support")
  table.insert(menu, "Stop Playing Audio")

  local headerBanner = {
    "Smart Ringtone",
    "Version 1.0 - Developed by All Technology Update"
  }

  showListDialog("Smart Ringtone", menu, function(idx)
    if idx == 1 then openNameRingtoneStudio(showMainMenu)
    elseif idx == 2 then
      local items = {}; for i, rc in ipairs(SONG_AND_RINGTONE_CATS) do table.insert(items, i .. ". " .. rc.label) end
      showListDialog("Songs & Ringtones", items, function(ci)
        local rc = SONG_AND_RINGTONE_CATS[ci]
        speak("Loading " .. rc.label)
        fetchSongsAndRingtones(rc.query, 50, function(list)
          if not list or #list == 0 then speak("No tracks found"); showMainMenu(); return end
          local labels = {}; for i, t in ipairs(list) do table.insert(labels, i .. ". " .. t.title) end
          local function showL() showListDialog(rc.label, labels, function(ti) openPlayer(list, ti, showL, false, true, RINGTONE_DIR, "Ringtones") end, showMainMenu, false) end
          showL()
        end)
      end, showMainMenu, false)
    elseif idx <= #BRANDS + 2 then showBrandSubMenu(BRANDS[idx - 2])
    elseif idx == #BRANDS + 3 then showDownloadedMenu(showMainMenu)
    elseif idx == #BRANDS + 4 then showAboutDialog(showMainMenu)
    elseif idx == #BRANDS + 5 then showFeedbackDialog(showMainMenu)
    elseif idx == #BRANDS + 6 then showSocialMediaMenu(showMainMenu)
    elseif idx == #BRANDS + 7 then stopAudio(false); showMainMenu() end
  end, nil, true, headerBanner)
end

showMainMenu()
