-- Flint chat v3.1 for CC:Tweaked
-- * backend switch: Gemini API (USE_GEMINI = true) or local model (false)
-- * answers in Russian transliteration (Latin letters only)
-- * controls peripherals (incl. Create via CC:C Bridge) and redstone
-- * direct commands without the AI: /list /methods /call /rs_get /rs_set
-- * terminal + monitor output

-- BACKEND SWITCH: true = Gemini API key, false = local model
local USE_GEMINI = false

-- Gemini settings
local GEMINI_BASE  = "https://generativelanguage.googleapis.com/v1beta"
local GEMINI_MODEL = "gemini-3.5-flash-lite"  -- see aistudio.google.com for models/limits
local GEMINI_KEY   = "PASTE_YOUR_GEMINI_KEY_HERE"

-- Local model settings (any OpenAI-compatible server: /chat/completions)
local LOCAL_BASE  = "http://127.0.0.1:8787/v1"
local LOCAL_MODEL = "opencode/deepseek-v4.1-flash-free"
local LOCAL_KEY   = ""   -- leave empty if the local server needs no key

local MON_SCALE   = 1      -- monitor text scale (0.5 .. 5)
local MAX_HISTORY = 40
local MAX_STEPS   = 18
local MAX_CMDS    = 10
local MAX_TOKENS  = 2048   -- output cap (thinking models also spend it on thinking)
local ASK_BEFORE_WRITE = false  -- ask y/n before actions that change things
local DEBUG = false             -- hint when the model gives no commands (/debug toggles)

local SYSTEM_PROMPT = [==[
You are Соня, an assistant running INSIDE a Minecraft computer (CC:Tweaked). You are connected to this computer and you CAN control it. Never say that you cannot interact with the computer, redstone or devices: you do it by writing command lines.

LANGUAGE: answer in Russian written with Latin letters (transliteration), e.g. "Privet! Kak dela?". Never use Cyrillic, emoji or markdown. The user also writes in transliteration. Keep answers short (screen is about 50 columns).

HOW TO ACT: write a line that starts with "CMD:" followed by one of these commands:
CMD: list                                   (show connected devices)
CMD: methods <device>                       (show methods of a device)
CMD: call <device> <method> <json array>    (call a device method)
CMD: rs_get <side>                          (read redstone on this computer)
CMD: rs_set <side> <0-15>                   (set redstone output, 0 = off, 15 = on)
Sides: top, bottom, left, right, front, back.

RULES:
- When the user asks to do something with the computer, redstone or a device, answer ONLY with CMD lines (max 5), nothing else. The system executes them and replies with "RESULTS:". After that, explain the outcome briefly in transliteration.
- Device and method names are unknown in advance: use "list", then "methods <device>", then "call". Never invent names or results.
- "Turn on a signal" = rs_set <side> 15. "Turn off" = rs_set <side> 0. If no side is given, use back.
- For normal conversation do not write CMD.
]==]

local REMINDER = "\n\n[System note: you CAN control this computer. To act, answer with CMD: lines (list, methods, call, rs_get, rs_set). Otherwise reply in Russian transliteration, Latin letters only.]"

-- Example dialogue shown to the model before the real history (not stored).
local FEWSHOT = {
  { role = "user",      content = "Vklyuchi redstone signal na back" },
  { role = "assistant", content = "CMD: rs_set back 15" },
  { role = "user",      content = "RESULTS:\n[rs_set back 15]\nOK" },
  { role = "assistant", content = "Gotovo! Redstone signal na back vklyuchen (uroven 15)." },
  { role = "user",      content = "Chto podklyucheno k kompyuteru?" },
  { role = "assistant", content = "CMD: list" },
  { role = "user",      content = "RESULTS:\n[list]\nmonitor_0 = monitor" },
  { role = "assistant", content = "K kompyuteru podklyuchen odin monitor: monitor_0." },
}

local history = {}

----------------------------------------------------------------------
-- Cyrillic -> Latin safety net (the display is Latin-only)
----------------------------------------------------------------------
local LOWER = {
  "a","b","v","g","d","e","zh","z","i","y","k","l","m","n","o","p",
  "r","s","t","u","f","kh","ts","ch","sh","shch","","y","","e","yu","ya",
}

local function translit(s)
  s = s:gsub("\226\128[\147\148]", "-")
  s = s:gsub("\226\128\166", "...")
  s = s:gsub("\226\128[\152\153]", "'")
  s = s:gsub("\226\128[\156\157]", '"')
  s = s:gsub("\194[\171\187]", '"')
  s = s:gsub("[\208\209][\128-\191]", function(ch)
    local b1, b2 = ch:byte(1, 2)
    local cp = (b1 - 192) * 64 + (b2 - 128)
    if cp == 0x451 then return "yo" end
    if cp == 0x401 then return "Yo" end
    if cp >= 0x430 and cp <= 0x44F then return LOWER[cp - 0x42F] end
    if cp >= 0x410 and cp <= 0x42F then
      local t = LOWER[cp - 0x40F]
      return t:sub(1, 1):upper() .. t:sub(2)
    end
    return "?"
  end)
  return s
end

----------------------------------------------------------------------
-- Output: terminal + monitor
----------------------------------------------------------------------
local termDev = term.current()
local mon = peripheral.find("monitor")

if mon then
  pcall(mon.setTextScale, MON_SCALE)
  mon.setCursorBlink(false)
  mon.clear()
  mon.setCursorPos(1, 1)
end

local function newline(dev)
  local _, y = dev.getCursorPos()
  local _, h = dev.getSize()
  if y >= h then
    dev.scroll(1)
    dev.setCursorPos(1, h)
  else
    dev.setCursorPos(1, y + 1)
  end
end

local function splitLines(text)
  local lines = {}
  local start = 1
  while true do
    local nl = string.find(text, "\n", start, true)
    if not nl then
      table.insert(lines, string.sub(text, start))
      break
    end
    table.insert(lines, string.sub(text, start, nl - 1))
    start = nl + 1
  end
  return lines
end

local function wrapLine(line, width)
  local pieces = {}
  local cur = ""
  for w in line:gmatch("%S+") do
    while #w > width do
      if cur ~= "" then
        table.insert(pieces, cur)
        cur = ""
      end
      table.insert(pieces, string.sub(w, 1, width))
      w = string.sub(w, width + 1)
    end
    if w ~= "" then
      local cand = (cur == "") and w or (cur .. " " .. w)
      if #cand <= width then
        cur = cand
      else
        table.insert(pieces, cur)
        cur = w
      end
    end
  end
  if cur ~= "" then table.insert(pieces, cur) end
  if #pieces == 0 then table.insert(pieces, "") end
  return pieces
end

local function writeTo(dev, text)
  local width = dev.getSize()
  for _, raw in ipairs(splitLines(translit(text))) do
    local line = raw:gsub("\r", ""):gsub("\t", "  ")
    for _, piece in ipairs(wrapLine(line, width)) do
      dev.write(piece)
      newline(dev)
    end
  end
end

local function emit(text, monitorOnly)
  if not monitorOnly then writeTo(termDev, text) end
  if mon then writeTo(mon, text) end
end

local function clip(s, n)
  s = tostring(s)
  if #s <= n then return s end
  return s:sub(1, n) .. "...[cut]"
end

----------------------------------------------------------------------
-- HTTP (Gemini)
----------------------------------------------------------------------
-- Returns data on success; nil, httpCode on failure (429 is silent so the
-- caller can retry).
local function post(url, obj, headers)
  local okJson, payload = pcall(textutils.serializeJSON, obj)
  if not okJson then
    emit("JSON error: " .. tostring(payload))
    return nil
  end

  local ok, res, err, failed = pcall(http.post, url, payload, headers)
  if not ok then
    emit("POST crash: " .. tostring(res))
    return nil
  end

  local resp = res or failed
  if not resp then
    emit("POST error: " .. tostring(err))
    return nil
  end

  local code = "?"
  local okc, c = pcall(function() return resp.getResponseCode() end)
  if okc then code = c end

  local body = ""
  local okb, b = pcall(function() return resp.readAll() end)
  if okb then body = b or "" end
  pcall(function() resp.close() end)

  if not res or code ~= 200 then
    if code == 429 then return nil, 429 end
    emit("HTTP " .. tostring(code) .. ": " .. clip(body, 400))
    return nil, code
  end

  local ok2, data = pcall(textutils.unserializeJSON, body)
  if not ok2 or type(data) ~= "table" then
    emit("JSON parse error: " .. clip(body, 200))
    return nil
  end
  return data
end

local function askGemini()
  local contents = {}
  local function add(role, text)
    table.insert(contents, {
      role = (role == "assistant") and "model" or "user",
      parts = { { text = text } },
    })
  end

  for _, m in ipairs(FEWSHOT) do add(m.role, m.content) end
  for i, m in ipairs(history) do
    local content = m.content
    if i == #history and m.role == "user" then
      content = content .. REMINDER -- only in the request, not in stored history
    end
    add(m.role, content)
  end

  local url = GEMINI_BASE .. "/models/" .. GEMINI_MODEL .. ":generateContent"
  local headers = {
    ["Content-Type"]   = "application/json",
    ["x-goog-api-key"] = GEMINI_KEY,
  }
  local body = {
    systemInstruction = { parts = { { text = SYSTEM_PROMPT } } },
    contents = contents,
    generationConfig = { maxOutputTokens = MAX_TOKENS, temperature = 0.4 },
  }

  local data, code
  for attempt = 1, 3 do
    data, code = post(url, body, headers)
    if data or code ~= 429 then break end
    if attempt < 3 then
      emit("Rate limit, waiting 10s...")
      sleep(10)
    end
  end
  if not data then
    if code == 429 then emit("Rate limit exceeded (free quota). Try again later.") end
    return nil
  end

  local cand = data.candidates and data.candidates[1]
  local parts = cand and cand.content and cand.content.parts
  local out = {}
  if parts then
    for _, p in ipairs(parts) do
      if type(p.text) == "string" and not p.thought then
        out[#out + 1] = p.text
      end
    end
  end
  local reply = table.concat(out)
  if reply == "" then
    local why = (cand and cand.finishReason)
        or (data.promptFeedback and data.promptFeedback.blockReason)
        or "unknown"
    emit("Empty reply (" .. tostring(why) .. ").")
    return nil
  end
  return translit(reply)
end

-- Local model: any OpenAI-compatible server (/chat/completions)
local function askLocal()
  local messages = { { role = "system", content = SYSTEM_PROMPT } }
  for _, m in ipairs(FEWSHOT) do table.insert(messages, m) end
  for i, m in ipairs(history) do
    local content = m.content
    if i == #history and m.role == "user" then
      content = content .. REMINDER -- only in the request, not in stored history
    end
    table.insert(messages, { role = m.role, content = content })
  end

  local headers = { ["Content-Type"] = "application/json" }
  if LOCAL_KEY ~= "" then headers["Authorization"] = "Bearer " .. LOCAL_KEY end

  local data = post(LOCAL_BASE .. "/chat/completions", {
    model = LOCAL_MODEL,
    messages = messages,
    stream = false,
  }, headers)
  if not data then return nil end

  local msg = data.choices and data.choices[1] and data.choices[1].message
  local reply = msg and msg.content
  if type(reply) ~= "string" or reply == "" then
    emit("Empty reply.")
    return nil
  end
  return translit(reply)
end

-- One request to whichever backend is selected by USE_GEMINI.
local function ask()
  if USE_GEMINI then return askGemini() end
  return askLocal()
end

----------------------------------------------------------------------
-- Device commands
----------------------------------------------------------------------
local function isReadOnly(method)
  local m = method:lower()
  return m:match("^get") or m:match("^is") or m:match("^has")
      or m:match("^can") or m:match("^list") or m:match("^read")
end

local function confirm(desc, trusted)
  if trusted or not ASK_BEFORE_WRITE then return true end
  emit("Allow: " .. desc .. " ?", true)
  termDev.write("Allow " .. clip(desc, 30) .. "? (y/n) ")
  local a = read()
  return type(a) == "string" and a:lower():sub(1, 1) == "y"
end

local SIDE_ALIAS = { up = "top", down = "bottom", rear = "back", forward = "front" }

local function normSide(side)
  if not side then return nil end
  side = side:lower()
  side = SIDE_ALIAS[side] or side
  for _, s in ipairs(redstone.getSides()) do
    if s == side then return s end
  end
  return nil
end

-- trusted = true when the user typed the command themselves (no y/n prompt)
local function runCommand(line, trusted)
  local cmd, rest = line:match("^(%S+)%s*(.*)$")
  if not cmd then return "ERROR: empty command" end
  cmd = cmd:lower()

  if cmd == "list" then
    local out = {}
    for _, n in ipairs(peripheral.getNames()) do
      out[#out + 1] = n .. " = " .. tostring(peripheral.getType(n) or "?")
    end
    if #out == 0 then return "(no peripherals)" end
    return table.concat(out, "\n")

  elseif cmd == "methods" then
    local name = rest:match("^(%S+)")
    if not name then return "ERROR: usage: methods <device>" end
    if not peripheral.isPresent(name) then return "ERROR: no such device: " .. name end
    return table.concat(peripheral.getMethods(name) or {}, ", ")

  elseif cmd == "call" then
    local name, method, argStr = rest:match("^(%S+)%s+(%S+)%s*(.*)$")
    if not name then return "ERROR: usage: call <device> <method> <json array>" end
    if not peripheral.isPresent(name) then return "ERROR: no such device: " .. name end
    local args = {}
    if argStr ~= "" then
      local parsed = textutils.unserializeJSON(argStr)
      if type(parsed) ~= "table" then return "ERROR: arguments must be a JSON array" end
      args = parsed
    end
    if not isReadOnly(method) then
      if not confirm(name .. "." .. method .. " " .. argStr, trusted) then
        return "DENIED by user"
      end
    end
    local res = { pcall(peripheral.call, name, method, unpack(args)) }
    if not res[1] then return "ERROR: " .. tostring(res[2]) end
    local values = { unpack(res, 2) }
    if #values == 0 then return "OK (no return value)" end
    local okS, s = pcall(textutils.serializeJSON, values)
    return okS and s or tostring(values[1])

  elseif cmd == "rs_get" then
    local side = normSide(rest:match("^(%S+)"))
    if not side then
      return "ERROR: side must be one of: " .. table.concat(redstone.getSides(), ", ")
    end
    return "input=" .. redstone.getAnalogInput(side)
        .. " output=" .. redstone.getAnalogOutput(side)

  elseif cmd == "rs_set" then
    local sideArg, lvlArg = rest:match("^(%S+)%s+(%d+)")
    local side = normSide(sideArg)
    local lvl = tonumber(lvlArg)
    if not side then
      return "ERROR: side must be one of: " .. table.concat(redstone.getSides(), ", ")
    end
    if not lvl or lvl < 0 or lvl > 15 then
      return "ERROR: usage: rs_set <side> <0-15>"
    end
    if not confirm("redstone " .. side .. " = " .. lvl, trusted) then
      return "DENIED by user"
    end
    redstone.setAnalogOutput(side, lvl)
    return "OK (" .. side .. " = " .. lvl .. ")"
  end

  return "ERROR: unknown command: " .. cmd
end

----------------------------------------------------------------------
-- Parsing the model reply (tolerant: code fences, bold, bullets, mid-line)
----------------------------------------------------------------------
local KNOWN = { list = true, methods = true, call = true, rs_get = true, rs_set = true }
local BARE  = { rs_get = true, rs_set = true } -- accepted even without "CMD:"

local function extract(reply)
  local cmds, text = {}, {}
  for _, l in ipairs(splitLines(reply)) do
    if not l:match("^%s*```") then
      local clean = l:gsub("[`*]", "")
      local before, c = clean:match("^(.-)[Cc][Mm][Dd]%s*:%s*(.-)%s*$")
      local first = c and c:match("^(%S+)")
      if first and KNOWN[first:lower()] then
        cmds[#cmds + 1] = c
        if before:match("%S") then text[#text + 1] = before end
      else
        local bare = clean:match("^%s*[%-%>]*%s*(%S+)")
        if bare and BARE[bare:lower()] then
          cmds[#cmds + 1] = (clean:gsub("^%s*[%-%>]*%s*", ""))
        else
          text[#text + 1] = clean
        end
      end
    end
  end
  local t = table.concat(text, "\n")
  t = t:gsub("^%s+", ""):gsub("%s+$", "")
  return cmds, t
end

----------------------------------------------------------------------
-- Conversation
----------------------------------------------------------------------
local function trimHistory()
  while #history > MAX_HISTORY do table.remove(history, 1) end
  while history[1] and history[1].role ~= "user" do table.remove(history, 1) end
end

local function think(prompt)
  local startLen = #history
  table.insert(history, { role = "user", content = prompt })

  for _ = 1, MAX_STEPS do
    local reply = ask()
    if not reply then
      while #history > startLen do table.remove(history) end
      return nil
    end
    table.insert(history, { role = "assistant", content = reply })

    local cmds, text = extract(reply)
    if text ~= "" then emit("AI: " .. text) end
    if #cmds == 0 then
      if DEBUG then emit("[debug] model sent no CMD lines") end
      trimHistory()
      return true
    end

    local results = {}
    for i, c in ipairs(cmds) do
      if i > MAX_CMDS then break end
      if DEBUG then emit("> " .. c) end
      local r = runCommand(c, false)
      if DEBUG then emit("< " .. clip(r, 300)) end
      results[#results + 1] = "[" .. c .. "]\n" .. clip(r, 1500)
    end
    table.insert(history, { role = "user", content = "RESULTS:\n" .. table.concat(results, "\n") })
  end

  emit("Step limit reached.")
  trimHistory()
  return true
end

local HELP = "Direct commands (no AI): /list, /methods <dev>, /call <dev> <method> [json], /rs_get <side>, /rs_set <side> <0-15>, /debug"

local function main()
  if type(http) ~= "table" or type(http.post) ~= "function" then
    emit("HTTP API is disabled.")
    return
  end
  if USE_GEMINI and (GEMINI_KEY == "PASTE_YOUR_GEMINI_KEY_HERE" or GEMINI_KEY == "") then
    emit("Set GEMINI_KEY at the top of the file, or set USE_GEMINI = false.")
    return
  end
  emit("Backend: " .. (USE_GEMINI and ("Gemini " .. GEMINI_MODEL) or ("local " .. LOCAL_MODEL)))
  emit("Empty line = exit. /help = direct commands.")
  emit("Monitor: " .. (mon and "yes" or "no"))
  while true do
    termDev.write("You: ")
    local prompt = read()
    if type(prompt) ~= "string" or prompt == "" or prompt == "exit" then
      break
    end
    prompt = translit(prompt)
    emit("You: " .. prompt, true)

    if prompt:sub(1, 1) == "/" then
      local c = prompt:sub(2)
      if c == "debug" then
        DEBUG = not DEBUG
        emit("debug = " .. tostring(DEBUG))
      elseif c == "" or c == "help" then
        emit(HELP)
      else
        emit(runCommand(c, true))
      end
    else
      emit("...")
      if not think(prompt) then
        emit("Error: no response.")
      end
    end
  end
  emit("Bye.")
end

main()
