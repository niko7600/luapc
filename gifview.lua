local VERSION = "1.0.0"

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max
local concat, rep, packstr, unpackstr = table.concat, string.rep, string.pack, string.unpack
local byte, sub = string.byte, string.sub

local HALF = "\xE2\x96\x80"
local SPACE = " "

local function ewrite(s)
  if io and io.stderr then io.stderr:write(s) else io.write(s) end
end

local function rgb565(r, g, b)
  local r5 = floor(r * 31 / 255 + 0.5)
  local g6 = floor(g * 63 / 255 + 0.5)
  local b5 = floor(b * 31 / 255 + 0.5)
  return (r5 << 11) | (g6 << 5) | b5
end

local function color565(c)
  return rgb565((c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF)
end

local function expand565(v)
  local r5 = (v >> 11) & 0x1F
  local g6 = (v >> 5) & 0x3F
  local b5 = v & 0x1F
  local r = floor(r5 * 255 / 31 + 0.5)
  local g = floor(g6 * 255 / 63 + 0.5)
  local b = floor(b5 * 255 / 31 + 0.5)
  return (r << 16) | (g << 8) | b
end

local function readFlagPart(v, pos, count)
  return (v >> pos) & ((1 << count) - 1)
end

local function toColorArray(s, count)
  local t = {}
  for i = 0, count - 1 do
    local r, g, b = byte(s, i * 3 + 1, i * 3 + 3)
    if not r then break end
    t[i] = r * 65536 + g * 256 + b
  end
  return t
end

local function decodeLZW(data, minCodeSize)
  if minCodeSize < 1 then minCodeSize = 1 end
  if minCodeSize > 8 then minCodeSize = 8 end
  local clear = 1 << minCodeSize
  local endc = clear + 1
  local prefix, suffix = {}, {}
  local nextCode, codeSize, prev

  local function reset()
    for i = 0, clear - 1 do
      prefix[i] = -1
      suffix[i] = i
    end
    nextCode = clear + 2
    codeSize = minCodeSize + 1
    prev = -1
  end
  reset()

  local bitpos, datalen = 0, #data
  local function readCode(n)
    if bitpos + n > datalen * 8 then return nil end
    local bytepos = (bitpos >> 3) + 1
    local shift = bitpos & 7
    local v, got = 0, 0
    while got < n do
      local b = byte(data, bytepos)
      if not b then return nil end
      local take = 8 - shift
      if take > n - got then take = n - got end
      v = v | (((b >> shift) & ((1 << take) - 1)) << got)
      got = got + take
      bitpos = bitpos + take
      bytepos = bytepos + 1
      shift = 0
    end
    return v
  end

  local chunks, chunkN = {}, 0
  local buf, bufN = {}, 0
  local tmp = {}

  local function flush()
    if bufN > 0 then
      chunkN = chunkN + 1
      chunks[chunkN] = string.char(table.unpack(buf, 1, bufN))
      bufN = 0
    end
  end

  local function pushByte(b)
    bufN = bufN + 1
    buf[bufN] = b
    if bufN >= 4096 then flush() end
  end

  while true do
    local code = readCode(codeSize)
    if not code then break end
    if code == clear then
      reset()
    elseif code == endc then
      break
    else
      local special = false
      if code == nextCode and prev >= 0 then
        special = true
      elseif code > nextCode then
        break
      end

      local n = 0
      local c = special and prev or code
      local firstByte
      while c >= clear do
        n = n + 1
        tmp[n] = suffix[c]
        c = prefix[c]
        if not c or c < 0 then break end
      end
      if not c or c < 0 then break end
      n = n + 1
      tmp[n] = suffix[c]
      firstByte = suffix[c]

      for i = n, 1, -1 do pushByte(tmp[i]) end
      if special then pushByte(firstByte) end

      if prev >= 0 and nextCode < 4096 then
        prefix[nextCode] = prev
        suffix[nextCode] = firstByte
        nextCode = nextCode + 1
        if nextCode == (1 << codeSize) and codeSize < 12 then
          codeSize = codeSize + 1
        end
      end
      prev = code
    end
  end
  flush()
  return concat(chunks)
end

local memoryGuard

local function readImage(stream, struct)
  local img = {}
  local s = stream:read(9)
  if not s or #s < 9 then return nil end
  img.x = byte(s, 1) + byte(s, 2) * 256
  img.y = byte(s, 3) + byte(s, 4) * 256
  img.width = byte(s, 5) + byte(s, 6) * 256
  img.height = byte(s, 7) + byte(s, 8) * 256

  local flags = byte(s, 9)
  img.interlaced = readFlagPart(flags, 6, 1) == 1
  if readFlagPart(flags, 7, 1) == 1 then
    img.colorsCount = 2 ^ (readFlagPart(flags, 0, 3) + 1)
    img.colors = toColorArray(stream:read(img.colorsCount * 3), img.colorsCount)
  end

  s = stream:read(1)
  if not s or #s < 1 then return nil end
  local lzwMin = byte(s, 1)

  local totalPixels = img.width * img.height
  if memoryGuard and not memoryGuard(totalPixels) then
    while true do
      local len = stream:read(1)
      if not len then break end
      len = byte(len, 1)
      if len == 0 then break end
      stream:seek("cur", len)
    end
    img.pixels = ""
    img.skipped = true
    return img
  end

  local parts, partN = {}, 0
  while true do
    local len = stream:read(1)
    if not len then break end
    len = byte(len, 1)
    if len == 0 then break end
    local chunk = stream:read(len)
    if not chunk then break end
    partN = partN + 1
    parts[partN] = chunk
  end

  img.pixels = decodeLZW(concat(parts), lzwMin)
  return img
end

local function readExtension(id, stream)
  local len, extType, ext
  if id == 0xF9 then
    len = byte(stream:read(1), 1)
    local s = stream:read(len)
    if not s or #s < 1 then return nil end
    local flags = byte(s, 1)
    ext = {}
    ext.dispMethod = readFlagPart(flags, 2, 3)
    ext.delay = (byte(s, 2) + byte(s, 3) * 256) * 0.01
    ext.inputFlag = readFlagPart(flags, 1, 1) == 1
    if readFlagPart(flags, 0, 1) == 1 then
      ext.transparentIndex = byte(s, 4)
    end
    extType = "graphics"
  elseif id == 0xFF then
    len = byte(stream:read(1), 1)
    local s = stream:read(len)
    if sub(s, 1, 11) == "NETSCAPE2.0" then
      len = byte(stream:read(1), 1)
      s = stream:read(len)
      ext = {}
      ext.iterations = byte(s, 2) + byte(s, 3) * 256
      ext.loop = ext.iterations == 0
      extType = "NETSCAPE2.0"
    end
  elseif id == 0x01 then
    len = byte(stream:read(1), 1)
    local s = stream:read(len)
    ext = {}
    ext.x = byte(s, 1) + byte(s, 2) * 256
    ext.y = byte(s, 3) + byte(s, 4) * 256
    ext.width = byte(s, 5) + byte(s, 6) * 256
    ext.height = byte(s, 7) + byte(s, 8) * 256
    ext.charWidth = byte(s, 9)
    ext.charHeight = byte(s, 10)
    ext.fgIndex = byte(s, 11)
    ext.bgIndex = byte(s, 12)
    local textParts, partInd = {}, 1
    repeat
      len = byte(stream:read(1), 1)
      if len > 0 then
        textParts[partInd] = stream:read(len)
        partInd = partInd + 1
      end
    until len == 0
    ext.text = concat(textParts, "")
    return "text", ext
  elseif id == 0xFE then
    local textParts, partInd = {}, 1
    repeat
      len = byte(stream:read(1), 1)
      if len > 0 then
        textParts[partInd] = stream:read(len)
        partInd = partInd + 1
      end
    until len == 0
    return "comment", concat(textParts, "")
  end
  repeat
    len = byte(stream:read(1), 1)
    if len > 0 then stream:seek("cur", len) end
  until len == 0
  return extType, ext
end

local function readBlock(id, stream, struct)
  if id == 0x21 then
    return readExtension(byte(stream:read(1), 1), stream)
  elseif id == 0x2C then
    return "image", readImage(stream, struct)
  end
end

local function readBase(stream, pos)
  if not pos then pos = 0 end
  stream:seek("set", pos)
  local s = stream:read(3)
  if s == "GIF" then
    stream:seek("cur", 3)
    local struct = {}
    s = stream:read(7)
    struct.width = byte(s, 1) + byte(s, 2) * 256
    struct.height = byte(s, 3) + byte(s, 4) * 256
    local flags = byte(s, 5)
    struct.colorBits = readFlagPart(flags, 4, 3) + 1
    struct.bgIndex = byte(s, 6)
    struct.aspectRatio = byte(s, 7)
    if struct.aspectRatio > 0 then struct.aspectRatio = (struct.aspectRatio + 15) / 64 end
    if readFlagPart(flags, 7, 1) == 1 then
      struct.colorsCount = 2 ^ (readFlagPart(flags, 0, 3) + 1)
      struct.colors = toColorArray(stream:read(struct.colorsCount * 3), struct.colorsCount)
    end
    return struct
  end
  return nil, "invalid GIF header"
end

local gif = {}
function gif.images(stream, pos)
  local struct, err = readBase(stream, pos)
  if not struct then return nil, err end
  struct.extensions = {}
  local id, bt, bv, imgExt
  return function()
    while true do
      id = stream:read(1)
      if not id then return nil end
      id = byte(id, 1)
      if id == 0x3B then return nil end
      bt, bv = readBlock(id, stream, struct)
      if bt then
        if bt == "graphics" then
          imgExt = bv
        elseif bt == "NETSCAPE2.0" then
          struct.extensions[bt] = bv
        else
          if bt == "image" then
            if bv and imgExt then
              bv.extension = imgExt
              imgExt = nil
            end
            if bv then return struct, bv end
          end
        end
      end
    end
  end
end

local function getComponent()
  local c
  if _G.component then
    c = _G.component
  else
    local ok, mod = pcall(require, "component")
    if ok then c = mod end
  end
  if not c then return nil, "component API not available" end
  local gpu = c.gpu
  if not gpu and c.getPrimary then
    local ok, val = pcall(c.getPrimary, "gpu")
    if ok then gpu = val end
  end
  if not gpu then return nil, "no GPU component found" end
  return gpu
end

local function getComputer()
  if _G.computer then return _G.computer end
  local ok, mod = pcall(require, "computer")
  if ok then return mod end
  return nil
end

local function parseColor(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("^#", ""):gsub("^0[xX]", "")
  if #s ~= 6 then return nil end
  return tonumber(s, 16)
end

local function usage()
  return table.concat({
    "gifview " .. VERSION .. " - GIF player for OpenComputers: Rebooted",
    "",
    "Usage: gifview <file.gif> [options]",
    "",
    "Options:",
    "  --fit            preserve aspect ratio, letterbox (default)",
    "  --stretch        fill the whole screen, ignore aspect",
    "  --crop           preserve aspect ratio, crop overflow",
    "  --scale N        integer nearest-neighbour scale factor",
    "  --no-half        one pixel per cell instead of two",
    "  --bg RRGGBB      background colour (default: GIF background)",
    "  --fps N          fixed frame rate",
    "  --speed N        playback speed multiplier",
    "  --loop N         loop N times (0 = forever)",
    "  --once           play one pass only",
    "  --frames N       stop after N decoded frames",
    "  --no-vram        draw directly to the screen",
    "  --verbose        print frame information",
    "  -h, --help       show this help",
    "",
    "Keys: Q / Esc / Ctrl+C quit."
  }, "\n")
end

local function parseArgs(argv)
  local o = {
    mode = "fit", half = true, speed = 1, useVram = true,
    verbose = false, scale = nil, bg = nil, fps = nil, loop = nil, once = false,
    maxFrames = nil
  }
  local path
  local i = 1
  while i <= #argv do
    local a = argv[i]
    local key, val = a:match("^(%-%-[%w%-]+)=(.*)$")
    if key then
      a = key
      argv[i] = key
      table.insert(argv, i + 1, val)
    end
    if a == "-h" or a == "--help" then
      return nil, usage(), true
    elseif a == "--fit" then o.mode = "fit"
    elseif a == "--stretch" then o.mode = "stretch"
    elseif a == "--crop" then o.mode = "crop"
    elseif a == "--no-half" then o.half = false
    elseif a == "--half" then o.half = true
    elseif a == "--scale" then
      i = i + 1
      o.scale = tonumber(argv[i])
      if not o.scale or o.scale <= 0 then return nil, "invalid --scale value" end
    elseif a == "--bg" then
      i = i + 1
      o.bg = parseColor(argv[i])
      if not o.bg then return nil, "invalid --bg value" end
    elseif a == "--fps" then
      i = i + 1
      o.fps = tonumber(argv[i])
      if not o.fps or o.fps <= 0 then return nil, "invalid --fps value" end
    elseif a == "--speed" then
      i = i + 1
      o.speed = tonumber(argv[i])
      if not o.speed or o.speed <= 0 then return nil, "invalid --speed value" end
    elseif a == "--loop" then
      i = i + 1
      o.loop = tonumber(argv[i])
      if not o.loop or o.loop < 0 then return nil, "invalid --loop value" end
    elseif a == "--once" then o.once = true
    elseif a == "--frames" then
      i = i + 1
      o.maxFrames = tonumber(argv[i])
      if not o.maxFrames or o.maxFrames < 1 then return nil, "invalid --frames value" end
    elseif a == "--no-vram" then o.useVram = false
    elseif a == "--verbose" then o.verbose = true
    elseif sub(a, 1, 1) == "-" then
      return nil, "unknown option: " .. a
    elseif not path then
      path = a
    else
      return nil, "unexpected argument: " .. a
    end
    i = i + 1
  end
  if not path then return nil, "no GIF file specified" end
  o.path = path
  return o
end

local function run(argv)
  argv = argv or {}
  if not packstr or not unpackstr then
    return nil, "this program requires Lua 5.3 or newer"
  end

  local opts, perr, isHelp = parseArgs(argv)
  if not opts then
    if isHelp then
      ewrite(usage() .. "\n")
      return true
    end
    return nil, perr
  end

  local gpu, gerr = getComponent()
  if not gpu then return nil, gerr end
  local computer = getComputer()

  if computer and computer.freeMemory then
    memoryGuard = function(pixels)
      local okm, free = pcall(computer.freeMemory)
      if not okm or type(free) ~= "number" then return true end
      return free > pixels * 4 + 131072
    end
  else
    memoryGuard = nil
  end

  local ok, w, h = pcall(gpu.getResolution)
  if not ok then return nil, tostring(w) end
  if not w then return nil, tostring(h or "no screen") end

  local function setActive(i)
    if gpu.setActiveBuffer then pcall(gpu.setActiveBuffer, i) end
  end

  local function readDepth()
    local o, d = pcall(gpu.getDepth)
    if o and type(d) == "number" then return d end
    return 1
  end

  setActive(0)
  local screenDepth = readDepth()
  local okMax, maxd = pcall(gpu.maxDepth)
  if okMax and type(maxd) == "number" and maxd > screenDepth then
    pcall(gpu.setDepth, maxd)
    screenDepth = readDepth()
  end

  local okRes, w2, h2 = pcall(gpu.getResolution)
  if okRes and w2 then w, h = w2, h2 end

  local screenPalette = {}
  if screenDepth >= 4 then
    for i = 0, 15 do
      local o, c = pcall(gpu.getPaletteColor, i)
      if o and type(c) == "number" then
        screenPalette[i] = c
      else
        local shade = floor(255 * (i + 1) / 17)
        screenPalette[i] = (shade << 16) | (shade << 8) | shade
      end
    end
  end

  local buf
  if opts.useVram and gpu.allocateBuffer and gpu.setActiveBuffer and gpu.bitblt then
    local o, b, be = pcall(gpu.allocateBuffer, w, h)
    if o and type(b) == "number" then
      buf = b
    elseif opts.verbose then
      ewrite("gifview: VRAM buffer unavailable: " .. tostring(be or b) .. "\n")
    end
  end

  if buf then
    setActive(buf)
    local oka, active = pcall(gpu.getActiveBuffer)
    if oka and active ~= buf then
      setActive(0)
      pcall(gpu.freeBuffer, buf)
      buf = nil
    end
  end

  if buf then
    local bufDepth = readDepth()
    if bufDepth >= 4 and screenDepth >= 4 then
      for i = 0, 15 do
        pcall(gpu.setPaletteColor, i, screenPalette[i])
      end
    end
  end

  local Wc, Hc = w, h
  local half = opts.half
  local Wp = Wc
  local Hp = half and (Hc * 2) or Hc

  local canvas = {}
  local dirtyMin, dirtyMax = {}, {}
  local bg565
  local initialized = false

  local fmtCache = {}
  local function pixelFmt(n)
    local v = fmtCache[n]
    if not v then
      v = "<" .. rep("I2", n)
      fmtCache[n] = v
    end
    return v
  end

  local function resetCanvas()
    local row = rep(packstr("<I2", bg565), Wp)
    for py = 1, Hp do canvas[py] = row end
    for cy = 1, Hc do dirtyMin[cy] = 1; dirtyMax[cy] = Wc end
  end

  local function markPixelRow(py, px0, px1)
    local cy = half and (py // 2 + 1) or (py + 1)
    local c0, c1 = px0 + 1, px1 + 1
    local mn, mx = dirtyMin[cy], dirtyMax[cy]
    if not mn then
      dirtyMin[cy], dirtyMax[cy] = c0, c1
    else
      if c0 < mn then dirtyMin[cy] = c0 end
      if c1 > mx then dirtyMax[cy] = c1 end
    end
  end

  local spaceCache, halfCache = {}, {}
  local function repeated(cache, s, n)
    local v = cache[n]
    if not v then v = rep(s, n); cache[n] = v end
    return v
  end

  local lastFg, lastBg = -1, -1
  local retries = 0

  local function osSleep(t)
    if os.sleep then os.sleep(t) end
  end

  local function yieldTick()
    if os.sleep then
      os.sleep(0)
    elseif computer and computer.pullSignal then
      pcall(computer.pullSignal, 0.05)
    end
  end

  local function tick()
    yieldTick()
    retries = retries + 1
    if retries > 100000 then error("GPU is not responding") end
  end

  local function callFg(c)
    if not buf then
      retries = 0
      while true do
        local a, b = gpu.setForeground(c)
        if a ~= nil or b ~= nil then return a, b end
        tick()
      end
    end
    return gpu.setForeground(c)
  end

  local function callBg(c)
    if not buf then
      retries = 0
      while true do
        local a, b = gpu.setBackground(c)
        if a ~= nil or b ~= nil then return a, b end
        tick()
      end
    end
    return gpu.setBackground(c)
  end

  local function callSet(x, y, s)
    if not buf then
      retries = 0
      while true do
        local a, b = gpu.set(x, y, s)
        if a ~= nil or b ~= nil then return a, b end
        tick()
      end
    end
    return gpu.set(x, y, s)
  end

  local function drawDirty()
    local bx0, by0, bx1, by1
    for cy = 1, Hc do
      local c0, c1 = dirtyMin[cy], dirtyMax[cy]
      if c0 then
        if not bx0 or c0 < bx0 then bx0 = c0 end
        if not bx1 or c1 > bx1 then bx1 = c1 end
        if not by0 then by0 = cy end
        by1 = cy
        local n = c1 - c0 + 1
        local f = pixelFmt(n)
        local topVals, botVals
        if half then
          local trow = canvas[(cy - 1) * 2 + 1]
          local brow = canvas[(cy - 1) * 2 + 2]
          topVals = { unpackstr(f, sub(trow, (c0 - 1) * 2 + 1, c1 * 2)) }
          botVals = { unpackstr(f, sub(brow, (c0 - 1) * 2 + 1, c1 * 2)) }
        else
          topVals = { unpackstr(f, sub(canvas[cy], (c0 - 1) * 2 + 1, c1 * 2)) }
          botVals = topVals
        end
        local x = c0
        local i = 1
        while x <= c1 do
          local t, b = topVals[i], botVals[i]
          local j = i + 1
          local run = x
          while run < c1 and topVals[j] == t and botVals[j] == b do
            run = run + 1
            j = j + 1
          end
          local len = run - x + 1
          if t == b then
            if lastBg ~= t then callBg(expand565(t)); lastBg = t end
            callSet(x, cy, repeated(spaceCache, SPACE, len))
          else
            if lastFg ~= t then callFg(expand565(t)); lastFg = t end
            if lastBg ~= b then callBg(expand565(b)); lastBg = b end
            callSet(x, cy, repeated(halfCache, HALF, len))
          end
          x = run + 1
          i = j
        end
        dirtyMin[cy], dirtyMax[cy] = nil, nil
      end
    end
    if bx0 then return bx0, by0, bx1, by1 end
    return nil
  end

  local function blit(x, y, w, h)
    if not buf then return true end
    local tries = 0
    while true do
      local o, res, msg = pcall(gpu.bitblt, 0, x, y, w, h, buf, x, y)
      if not o then return nil, tostring(res) end
      if res then return true end
      if msg ~= nil then return nil, tostring(msg) end
      tries = tries + 1
      if tries > 100000 then return nil, "bitblt is not completing" end
      yieldTick()
    end
  end

  local function now()
    if computer and computer.uptime then
      local o, t = pcall(computer.uptime)
      if o and type(t) == "number" then return t end
    end
    return os.clock()
  end

  local function waitEvent(seconds)
    if seconds < 0 then seconds = 0 end
    if computer and computer.pullSignal then
      local o, name, _, char, code = pcall(computer.pullSignal, seconds)
      if not o then
        osSleep(seconds)
        return nil
      end
      if name == "interrupted" or name == "terminated" then return true end
      if name == "key_down" then
        if char == "q" or char == "Q" or char == "\27" or char == "\3" then return true end
        if code == 81 or code == 256 then return true end
      end
      return nil
    end
    osSleep(seconds)
    return nil
  end

  local function applyDisposal(disp, saved, px0, px1, py0, py1)
    if not disp or not px0 then return end
    if disp == 2 then
      local seg = rep(packstr("<I2", bg565), px1 - px0 + 1)
      for py = py0, py1 do
        local row = canvas[py + 1]
        canvas[py + 1] = sub(row, 1, px0 * 2) .. seg .. sub(row, (px1 + 1) * 2 + 1)
        markPixelRow(py, px0, px1)
      end
    elseif disp == 3 and saved then
      for py = py0, py1 do
        local row = canvas[py + 1]
        canvas[py + 1] = sub(row, 1, px0 * 2) .. saved[py] .. sub(row, (px1 + 1) * 2 + 1)
        markPixelRow(py, px0, px1)
      end
    end
  end

  local palCache = setmetatable({}, { __mode = "k" })
  local defaultPal
  local function getPal565(pal)
    if not pal then
      if not defaultPal then
        defaultPal = {}
        for i = 0, 255 do defaultPal[i] = rgb565(i, i, i) end
      end
      return defaultPal
    end
    local cached = palCache[pal]
    if cached then return cached end
    local r = {}
    for i = 0, 255 do
      local c = pal[i]
      if not c then break end
      r[i] = color565(c)
    end
    palCache[pal] = r
    return r
  end

  local function interlaceOffsets(w0, h0)
    local offsets = {}
    local idx = 0
    local passes = { { 0, 8 }, { 4, 8 }, { 2, 4 }, { 1, 2 } }
    for p = 1, 4 do
      local start, step = passes[p][1], passes[p][2]
      local y = start
      while y < h0 do
        offsets[y] = idx * w0 + 1
        idx = idx + 1
        y = y + step
      end
    end
    return offsets
  end

  local function makeTransform(gifW, gifH)
    local sx, sy, ox, oy
    if opts.scale then
      local s = opts.scale
      sx, sy = s, s
      ox = (Wp - gifW * s) / 2
      oy = (Hp - gifH * s) / 2
    elseif opts.mode == "stretch" then
      sx, sy = Wp / gifW, Hp / gifH
      ox, oy = 0, 0
    elseif opts.mode == "crop" then
      local s = max(Wp / gifW, Hp / gifH)
      sx, sy = s, s
      ox = (Wp - gifW * s) / 2
      oy = (Hp - gifH * s) / 2
    else
      local s = min(Wp / gifW, Hp / gifH)
      sx, sy = s, s
      ox = (Wp - gifW * s) / 2
      oy = (Hp - gifH * s) / 2
    end
    return sx, sy, ox, oy
  end

  local function mapRange(s0, s1, scale, off, limit)
    local a = ceil(s0 * scale + off - 0.5)
    local b = ceil(s1 * scale + off - 0.5) - 1
    if a < 0 then a = 0 end
    if b > limit - 1 then b = limit - 1 end
    if a > b then return nil end
    return a, b
  end

  local function drawFrame(struct, img, scaleX, scaleY, offX, offY)
    local ext = img.extension or {}
    local gifW, gifH = struct.width, struct.height
    local fx, fy, fw, fh = img.x, img.y, img.width, img.height
    local fx0, fy0 = max(0, fx), max(0, fy)
    local fx1, fy1 = min(gifW, fx + fw), min(gifH, fy + fh)
    if fx1 <= fx0 or fy1 <= fy0 then return nil end

    local px0, px1 = mapRange(fx0, fx1, scaleX, offX, Wp)
    local py0, py1 = mapRange(fy0, fy1, scaleY, offY, Hp)
    if not px0 or not py0 then return nil end

    local pal565 = getPal565(img.colors or struct.colors)
    local trans = ext.transparentIndex
    local disp = ext.dispMethod

    local saved
    if disp == 3 then
      saved = {}
      for py = py0, py1 do
        saved[py] = sub(canvas[py + 1], px0 * 2 + 1, (px1 + 1) * 2)
      end
    end

    local pix = img.pixels or ""
    local offsets
    if img.interlaced then offsets = interlaceOffsets(fw, fh) end

    local count = px1 - px0 + 1
    local f = pixelFmt(count)
    local cols = {}
    for px = px0, px1 do
      local sx = floor((px + 0.5 - offX) / scaleX)
      if sx < fx0 then sx = fx0 elseif sx > fx1 - 1 then sx = fx1 - 1 end
      cols[px - px0 + 1] = sx - fx
    end

    local rowByte0 = px0 * 2 + 1
    local rowByte1 = (px1 + 1) * 2
    local lastGy, srcRow
    for py = py0, py1 do
      local gy = floor((py + 0.5 - offY) / scaleY)
      if gy < fy0 then gy = fy0 elseif gy > fy1 - 1 then gy = fy1 - 1 end
      if gy ~= lastGy then
        local localY = gy - fy
        local start
        if offsets then start = offsets[localY] else start = localY * fw + 1 end
        if start then
          srcRow = sub(pix, start, start + fw - 1)
        else
          srcRow = nil
        end
        lastGy = gy
      end
      if srcRow then
        local row = canvas[py + 1]
        local vals = { unpackstr(f, sub(row, rowByte0, rowByte1)) }
        local changed = false
        for t = 1, count do
          local idx = byte(srcRow, cols[t] + 1)
          if idx and idx ~= trans then
            local c = pal565[idx]
            if c == nil then c = 0 end
            if vals[t] ~= c then
              vals[t] = c
              changed = true
            end
          end
        end
        if changed then
          local packed = packstr(f, table.unpack(vals, 1, count))
          canvas[py + 1] = sub(row, 1, rowByte0 - 1) .. packed .. sub(row, rowByte1 + 1)
          markPixelRow(py, px0, px1)
        end
      end
    end
    return disp, saved, px0, px1, py0, py1
  end

  local function cleanup()
    if buf then
      pcall(gpu.setActiveBuffer, 0)
      pcall(gpu.freeBuffer, buf)
      buf = nil
    end
  end

  local function play()
    local file, ferr = io.open(opts.path, "rb")
    if not file then return nil, "cannot open " .. opts.path .. ": " .. tostring(ferr) end

    local okp, a, b = pcall(function()
      local maxPlays
      if opts.once then
        maxPlays = 1
      elseif opts.loop ~= nil then
        maxPlays = (opts.loop == 0) and math.huge or opts.loop
      end
      local nsIterations
      local pass = 0
      local totalFrames = 0

      while true do
        local iter, ierr = gif.images(file, 0)
        if not iter then return nil, ierr end
        local framesThisPass = 0

        while true do
          local struct, img = iter()
          if not struct then break end
          if not img then break end
          if img.skipped then
            return nil, ("frame %dx%d is too large for available memory"):format(img.width, img.height)
          end

          framesThisPass = framesThisPass + 1
          totalFrames = totalFrames + 1

          if not initialized then
            if opts.bg then
              bg565 = color565(opts.bg)
            elseif struct.colors and struct.bgIndex and struct.colors[struct.bgIndex] then
              bg565 = color565(struct.colors[struct.bgIndex])
            else
              bg565 = 0
            end
            resetCanvas()
            initialized = true
          end

          local ext = img.extension or {}
          local ns = struct.extensions and struct.extensions["NETSCAPE2.0"]
          if ns and nsIterations == nil then
            nsIterations = ns.iterations
            if maxPlays == nil then
              maxPlays = (nsIterations == 0) and math.huge or nsIterations
            end
          end

          local t0 = now()
          local sx, sy, ox, oy = makeTransform(struct.width, struct.height)
          local disp, saved, px0, px1, py0, py1 = drawFrame(struct, img, sx, sy, ox, oy)
          local bx, by, bx1, by1 = drawDirty()
          if bx then
            local okb, berr = blit(bx, by, bx1 - bx + 1, by1 - by + 1)
            if not okb then return nil, berr end
          end

          local delay
          if opts.fps then
            delay = 1 / opts.fps
          else
            delay = tonumber(ext.delay) or 0
          end
          delay = delay / opts.speed
          if delay < 0.01 then delay = 0.01 end

          if opts.verbose then
            ewrite(("gifview: pass %d frame %d delay %.3f\n"):format(pass + 1, framesThisPass, delay))
          end

          local elapsed = now() - t0
          local wait = delay - elapsed
          if wait < 0.01 then wait = 0.01 end
          local quit = waitEvent(wait)
          if quit then return true end

          if disp then
            applyDisposal(disp, saved, px0, px1, py0, py1)
          end

          if opts.maxFrames and totalFrames >= opts.maxFrames then return true end
        end

        if framesThisPass == 0 then return nil, "no frames found" end
        pass = pass + 1
        if maxPlays == nil then maxPlays = 1 end
        if pass >= maxPlays then break end
        resetCanvas()
      end
      return true
    end)

    file:close()
    if not okp then return nil, tostring(a) end
    return a, b
  end

  if opts.verbose then
    ewrite(("gifview: screen %dx%d depth %d vram %s pixel %dx%d\n"):format(
      Wc, Hc, screenDepth, buf and ("buffer #" .. tostring(buf)) or "off", Wp, Hp))
  end

  local okp, r1, r2 = pcall(play)
  cleanup()
  if not okp then return nil, tostring(r1) end
  if not r1 then return nil, r2 end
  return true
end

local M = { run = run, version = VERSION, gif = gif, decodeLZW = decodeLZW, rgb565 = rgb565, expand565 = expand565 }
if _G.__GIFVIEW_NO_AUTORUN then return M end
local okr, e = run({ ... })
if not okr then
  ewrite("gifview: " .. tostring(e) .. "\n")
  ewrite(usage() .. "\n")
end
return M
