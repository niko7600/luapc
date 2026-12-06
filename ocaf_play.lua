-- ocaf_play.lua -- OCAF animation player for OpenComputers: Rebooted (Lua 5.3).
--
-- Usage:  ocaf_play.lua path/to/file.ocaf [options]
--
-- The player streams the file: it reads the 32-byte header, the small global
-- palette, and one frame payload at a time.  It keeps only the previous frame
-- (W*H bytes) and the current frame (W*H bytes) in memory, then draws changed
-- horizontal runs with gpu.setBackground + gpu.set(x, y, string.rep(" ", n)).
-- There is no per-pixel table and no external dependency.
--
-- See OCAF_SPEC.md for the binary format.

local VERSION = "1.0.0"

local floor, min, max = math.floor, math.min, math.max
local sub, byte, rep, concat = string.sub, string.byte, string.rep, table.concat
local unpack_ = string.unpack

local MAGIC = "OCAF"
local HEADER_SIZE = 32
local INDEX_ENTRY_SIZE = 16
local READ_CHUNK = 4096
local MAX_PIXELS = 262144          -- hard decoder limit, ~256 KiB per frame
local MAX_FRAMES = 1000000
local MAX_INDEX_CACHE = 65536      -- cache the index only when it is small
local DEFAULT_MIN_DELAY_MS = 20

local OP_SKIP = 0x00
local OP_RUN = 0x01
local OP_SET = 0x02
local OP_COPY = 0x03

local HEADER_FLAG_LOOP = 1 << 0
local HEADER_FLAG_DELTA = 1 << 1
local HEADER_FLAG_FLATTENED = 1 << 2
local HEADER_FLAG_TRANSPARENCY = 1 << 3
local HEADER_FLAG_PER_FRAME_PALETTE = 1 << 4
local HEADER_FLAG_CRC32 = 1 << 5

local FRAME_TYPE_KEY = 0
local FRAME_TYPE_DELTA = 1

local INDEX_CHAR = {}
for i = 0, 255 do INDEX_CHAR[i] = string.char(i) end

local function ewrite(s)
  if io and io.stderr then io.stderr:write(s) else io.write(s) end
end

local function usage()
  return table.concat({
    "ocaf_play " .. VERSION .. " - OCAF player for OpenComputers: Rebooted",
    "",
    "Usage: ocaf_play.lua <file.ocaf> [options]",
    "",
    "Options:",
    "  --loop N         play N passes (0 = infinite; default: file header)",
    "  --once           play exactly one pass",
    "  --frames N       stop after N decoded frames (useful for tests)",
    "  --speed N        playback speed multiplier (default 1)",
    "  --fps N          fixed frame rate, overrides stored delays",
    "  --min-delay MS   minimum frame delay (default " .. DEFAULT_MIN_DELAY_MS .. ")",
    "  --no-clear       do not clear the screen before playback",
    "  --verbose        print file/frame information",
    "  --mem            print Lua heap statistics",
    "  -h, --help       show this help",
    "",
    "Keys: Q / Esc / Ctrl+C quit.",
  }, "\n")
end

local function parseArgs(argv)
  local o = {
    loop = nil,
    once = false,
    speed = 1,
    fps = nil,
    minDelay = DEFAULT_MIN_DELAY_MS,
    clear = true,
    verbose = false,
    mem = false,
    maxFrames = nil,
    path = nil,
  }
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
    elseif a == "--once" then
      o.once = true
    elseif a == "--loop" then
      i = i + 1
      o.loop = tonumber(argv[i])
      if not o.loop or o.loop < 0 then return nil, "invalid --loop value" end
    elseif a == "--frames" then
      i = i + 1
      o.maxFrames = tonumber(argv[i])
      if not o.maxFrames or o.maxFrames < 1 then return nil, "invalid --frames value" end
    elseif a == "--speed" then
      i = i + 1
      o.speed = tonumber(argv[i])
      if not o.speed or o.speed <= 0 then return nil, "invalid --speed value" end
    elseif a == "--fps" then
      i = i + 1
      o.fps = tonumber(argv[i])
      if not o.fps or o.fps <= 0 then return nil, "invalid --fps value" end
    elseif a == "--min-delay" then
      i = i + 1
      o.minDelay = tonumber(argv[i])
      if not o.minDelay or o.minDelay < 0 then return nil, "invalid --min-delay value" end
    elseif a == "--no-clear" then
      o.clear = false
    elseif a == "--verbose" then
      o.verbose = true
    elseif a == "--mem" then
      o.mem = true
    elseif a == "--" then
      i = i + 1
      if i <= #argv and not o.path then o.path = argv[i] end
    elseif sub(a, 1, 1) == "-" then
      return nil, "unknown option: " .. a
    elseif not o.path then
      o.path = a
    else
      return nil, "unexpected argument: " .. a
    end
    i = i + 1
  end
  if not o.path then return nil, "no .ocaf file specified" end
  return o
end

-- ---------------------------------------------------------------------------
-- Component discovery
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Byte helpers
-- ---------------------------------------------------------------------------

local function u8(s, p)
  return byte(s, p)
end

local function u16(s, p)
  local v = unpack_("<I2", s, p)
  return v
end

local function u32(s, p)
  local v = unpack_("<I4", s, p)
  return v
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

-- ---------------------------------------------------------------------------
-- Header / palette / index
-- ---------------------------------------------------------------------------

local function parseHeader(raw)
  if type(raw) ~= "string" or #raw < HEADER_SIZE then
    return nil, "file is shorter than the OCAF header"
  end
  if sub(raw, 1, 4) ~= MAGIC then
    return nil, "bad OCAF magic (expected OCAF)"
  end
  local major = u8(raw, 5)
  local minor = u8(raw, 6)
  local flags = u16(raw, 7)
  local width = u16(raw, 9)
  local height = u16(raw, 11)
  local colorCount = u16(raw, 13)
  local paletteFormat = u8(raw, 15)
  local indexBits = u8(raw, 16)
  local frameCount = u32(raw, 17)
  local loopCount = u16(raw, 21)
  local defaultDelay = u16(raw, 23)
  local indexOffset = u32(raw, 25)
  local reserved0 = u32(raw, 29)

  if major ~= 1 then
    return nil, "unsupported OCAF major version " .. tostring(major)
  end
  if minor ~= 0 then
    return nil, "unsupported OCAF minor version " .. tostring(minor)
  end
  if paletteFormat ~= 0 then
    return nil, "unsupported palette format " .. tostring(paletteFormat)
  end
  if indexBits ~= 8 then
    return nil, "unsupported index width " .. tostring(indexBits)
  end
  if width < 1 or height < 1 then
    return nil, "invalid dimensions"
  end
  local pixels = width * height
  if pixels > MAX_PIXELS then
    return nil, ("frame too large for this player: %dx%d (%d pixels, limit %d)")
      :format(width, height, pixels, MAX_PIXELS)
  end
  if colorCount < 1 or colorCount > 256 then
    return nil, "invalid palette size " .. tostring(colorCount)
  end
  if frameCount < 1 or frameCount > MAX_FRAMES then
    return nil, "invalid frame count " .. tostring(frameCount)
  end
  if reserved0 ~= 0 then
    return nil, "reserved header field is non-zero"
  end
  if (flags & HEADER_FLAG_PER_FRAME_PALETTE) ~= 0 then
    return nil, "per-frame palettes are not supported in OCAF v1"
  end
  if (flags & HEADER_FLAG_CRC32) ~= 0 then
    return nil, "CRC32 is not supported in OCAF v1"
  end
  if (flags & HEADER_FLAG_FLATTENED) == 0 then
    return nil, "OCAF v1 requires flattened frames"
  end
  if (flags & ~0x3F) ~= 0 then
    return nil, "unknown header flags"
  end
  if indexOffset < HEADER_SIZE + colorCount * 2 then
    return nil, "index offset overlaps header or palette"
  end

  return {
    major = major,
    minor = minor,
    flags = flags,
    width = width,
    height = height,
    pixels = pixels,
    colorCount = colorCount,
    frameCount = frameCount,
    loopCount = loopCount,
    defaultDelay = defaultDelay,
    indexOffset = indexOffset,
    paletteFormat = paletteFormat,
    indexBits = indexBits,
  }
end

local function readPalette(file, hdr)
  local ok = file:seek("set", HEADER_SIZE)
  if not ok then return nil, "cannot seek to palette" end
  local raw = file:read(hdr.colorCount * 2)
  if not raw or #raw < hdr.colorCount * 2 then
    return nil, "truncated palette"
  end
  local palette = {}
  for i = 0, hdr.colorCount - 1 do
    palette[i] = expand565(u16(raw, i * 2 + 1))
  end
  return palette
end

local function loadIndex(file, hdr, fileSize)
  local bytes = hdr.frameCount * INDEX_ENTRY_SIZE
  if bytes > MAX_INDEX_CACHE then
    return nil
  end
  local ok = file:seek("set", hdr.indexOffset)
  if not ok then return nil end
  local raw = file:read(bytes)
  if not raw or #raw < bytes then return nil end
  if fileSize and hdr.indexOffset + bytes > fileSize then return nil end
  return raw
end

local function readEntry(file, indexData, hdr, i, fileSize)
  local raw
  if indexData then
    local base = i * INDEX_ENTRY_SIZE
    raw = sub(indexData, base + 1, base + INDEX_ENTRY_SIZE)
  else
    local ok = file:seek("set", hdr.indexOffset + i * INDEX_ENTRY_SIZE)
    if not ok then return nil, "cannot seek to frame index" end
    raw = file:read(INDEX_ENTRY_SIZE)
  end
  if not raw or #raw < INDEX_ENTRY_SIZE then
    return nil, "truncated frame index"
  end
  local offset = u32(raw, 1)
  local length = u32(raw, 5)
  local delay = u16(raw, 9)
  local frameType = u8(raw, 11)
  local frameFlags = u8(raw, 12)
  local reserved = u32(raw, 13)

  if reserved ~= 0 then
    return nil, "reserved frame index field is non-zero"
  end
  if frameType ~= FRAME_TYPE_KEY and frameType ~= FRAME_TYPE_DELTA then
    return nil, "invalid frame type " .. tostring(frameType)
  end
  if i == 0 and frameType ~= FRAME_TYPE_KEY then
    return nil, "first frame must be a keyframe"
  end
  local cap = 4 * hdr.pixels + 1024
  if length < 1 or length > cap then
    return nil, ("frame %d payload length %d is outside the safe range 1..%d")
      :format(i, length, cap)
  end
  if offset < HEADER_SIZE + hdr.colorCount * 2 then
    return nil, "frame offset overlaps header/palette"
  end
  if fileSize and offset + length > fileSize then
    return nil, "frame payload extends past end of file"
  end
  return {
    offset = offset,
    length = length,
    delay = delay,
    frameType = frameType,
    frameFlags = frameFlags,
  }
end

local function readPayload(file, entry)
  local ok = file:seek("set", entry.offset)
  if not ok then return nil, "cannot seek to frame payload" end
  local parts, partN = {}, 0
  local remaining = entry.length
  while remaining > 0 do
    local want = remaining < READ_CHUNK and remaining or READ_CHUNK
    local chunk = file:read(want)
    if not chunk or #chunk == 0 then
      return nil, "truncated frame payload"
    end
    partN = partN + 1
    parts[partN] = chunk
    remaining = remaining - #chunk
  end
  return concat(parts)
end

-- ---------------------------------------------------------------------------
-- Frame decoder
-- ---------------------------------------------------------------------------

local function decodeFrame(payload, hdr, previous, isDelta)
  local nPixels = hdr.pixels
  local colorCount = hdr.colorCount
  local parts, outLen = {}, 0
  local p, plen = 1, #payload

  local function readU8()
    if p > plen then error("truncated frame", 0) end
    local b = byte(payload, p)
    p = p + 1
    return b
  end

  local function readVarint()
    local v, shift = 0, 0
    for _ = 1, 5 do
      local b = readU8()
      v = v | ((b & 0x7F) << shift)
      if b < 0x80 then
        if shift > 0 and b == 0 then error("non-minimal varint", 0) end
        if v > 0x7FFFFFFF then error("varint overflow", 0) end
        return v
      end
      shift = shift + 7
    end
    error("varint too long", 0)
  end

  local function emit(s)
    parts[#parts + 1] = s
    outLen = outLen + #s
    if outLen > nPixels then error("frame overflow", 0) end
  end

  local function tail(distance)
    local chunks, need, chunkN = {}, distance, 0
    for i = #parts, 1, -1 do
      local s = parts[i]
      local sl = #s
      if sl >= need then
        chunkN = chunkN + 1
        chunks[chunkN] = sub(s, sl - need + 1)
        need = 0
        break
      else
        chunkN = chunkN + 1
        chunks[chunkN] = s
        need = need - sl
      end
    end
    if need > 0 then return nil end
    local rev = {}
    for i = chunkN, 1, -1 do rev[#rev + 1] = chunks[i] end
    return concat(rev)
  end

  while outLen < nPixels do
    local op = readU8()
    if op == OP_SKIP then
      if not isDelta then error("SKIP in keyframe", 0) end
      local n = readVarint()
      if n < 1 or outLen + n > nPixels then error("bad SKIP length", 0) end
      emit(sub(previous, outLen + 1, outLen + n))
    elseif op == OP_RUN then
      local n = readVarint()
      local idx = readU8()
      if n < 1 or outLen + n > nPixels then error("bad RUN length", 0) end
      if idx >= colorCount then error("RUN index out of palette", 0) end
      emit(rep(INDEX_CHAR[idx], n))
    elseif op == OP_SET then
      local n = readVarint()
      if n < 1 or outLen + n > nPixels or p + n - 1 > plen then
        error("bad SET length", 0)
      end
      emit(sub(payload, p, p + n - 1))
      p = p + n
    elseif op == OP_COPY then
      local n = readVarint()
      local distance = readVarint()
      if n < 1 or outLen + n > nPixels then error("bad COPY length", 0) end
      if distance < 1 or distance > outLen then error("bad COPY distance", 0) end
      local pattern = tail(distance)
      if not pattern then error("bad COPY tail", 0) end
      local s
      if n <= distance then
        s = sub(pattern, 1, n)
      else
        s = pattern
        while #s < n do s = s .. s end
        s = sub(s, 1, n)
      end
      emit(s)
    else
      error(("unknown opcode 0x%02X"):format(op), 0)
    end
  end

  if p ~= plen + 1 then
    error("trailing bytes in frame payload", 0)
  end
  if outLen ~= nPixels then
    error("frame underflow", 0)
  end
  return concat(parts)
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------

local function makeSpaces()
  local cache = {}
  return function(n)
    local s = cache[n]
    if not s then
      s = rep(" ", n)
      cache[n] = s
    end
    return s
  end
end

local function drawFrame(gpu, buf, previous, hdr, palette, offsetX, offsetY, state, isDelta)
  local width, height = hdr.width, hdr.height
  local colorCount = hdr.colorCount
  local spaces = state.spaces
  local lastBg = state.lastBg
  local firstCol = offsetX + 1
  local firstRow = offsetY + 1
  local computer = state.computer

  -- Rebooted may return nil when the GPU call budget is temporarily exhausted.
  -- Retry those calls instead of silently drawing with a stale colour.
  local function call(fn, ...)
    local tries = 0
    while true do
      local ok, a, b = pcall(fn, ...)
      if not ok then return nil, tostring(a) end
      if a ~= nil then return true end
      if b ~= nil then return nil, tostring(b) end
      tries = tries + 1
      if tries > 10000 then return nil, "GPU is not responding" end
      if computer and computer.pullSignal then
        pcall(computer.pullSignal, 0.01)
      elseif os.sleep then
        os.sleep(0.01)
      end
    end
  end

  for y = 0, height - 1 do
    local base = y * width
    local minX, maxX
    -- Keyframes are redrawn in full: a forced keyframe usually means the frame
    -- changed a lot, and full rows group into far fewer runs than a pixel diff.
    -- Delta frames redraw only changed spans.
    if isDelta and previous then
      for x = 0, width - 1 do
        if byte(buf, base + x + 1) ~= byte(previous, base + x + 1) then
          if not minX then minX = x end
          maxX = x
        end
      end
    else
      minX, maxX = 0, width - 1
    end

    if minX then
      local x = minX
      while x <= maxX do
        local idx = byte(buf, base + x + 1)
        if idx >= colorCount then idx = 0 end
        local color = palette[idx] or 0
        local x2 = x + 1
        while x2 <= maxX and byte(buf, base + x2 + 1) == idx do
          x2 = x2 + 1
        end
        local n = x2 - x
        if color ~= lastBg then
          local _, err = call(gpu.setBackground, color)
          if err ~= nil then return nil, err end
          lastBg = color
        end
        local _, err = call(gpu.set, firstCol + x, firstRow + y, spaces(n))
        if err ~= nil then return nil, err end
        x = x2
      end
    end
  end

  state.lastBg = lastBg
  return true
end

local function clearScreen(gpu, w, h, spaces, computer)
  local function call(fn, ...)
    local tries = 0
    while true do
      local ok, a, b = pcall(fn, ...)
      if not ok then return nil, tostring(a) end
      if a ~= nil then return true end
      if b ~= nil then return nil, tostring(b) end
      tries = tries + 1
      if tries > 10000 then return nil, "GPU is not responding" end
      if computer and computer.pullSignal then
        pcall(computer.pullSignal, 0.01)
      elseif os.sleep then
        os.sleep(0.01)
      end
    end
  end

  local ok, err = call(gpu.setBackground, 0)
  if not ok then return nil, err end
  if gpu.fill then
    local pok, res = pcall(gpu.fill, 1, 1, w, h, " ")
    if pok and res ~= nil then return true end
  end
  local row = spaces(w)
  for y = 1, h do
    local sok, serr = call(gpu.set, 1, y, row)
    if not sok then return nil, serr end
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Timing / input
-- ---------------------------------------------------------------------------

local function now(computer)
  if computer and computer.uptime then
    local ok, t = pcall(computer.uptime)
    if ok and type(t) == "number" then return t end
  end
  return os.clock()
end

local function waitSeconds(computer, seconds)
  if seconds < 0 then seconds = 0 end
  if computer and computer.pullSignal then
    local ok, name, _, char, code = pcall(computer.pullSignal, seconds)
    if not ok then
      if os.sleep then os.sleep(seconds) end
      return false
    end
    if name == "interrupted" or name == "terminated" then return true end
    if name == "key_down" then
      if char == "q" or char == "Q" or char == "\27" or char == "\3" then return true end
      if code == 81 or code == 256 then return true end
    end
    return false
  end
  if os.sleep then os.sleep(seconds) end
  return false
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------

local function main(argv)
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

  local ok, sw, sh = pcall(gpu.getResolution)
  if not ok then return nil, tostring(sw) end
  if not sw or not sh then return nil, tostring(sh or "no screen bound to GPU") end

  local depth = nil
  local okd, d = pcall(gpu.maxDepth)
  if okd and type(d) == "number" then
    local okc, cur = pcall(gpu.getDepth)
    if okc and type(cur) == "number" and d > cur then
      pcall(gpu.setDepth, d)
    end
    local okn, nd = pcall(gpu.getDepth)
    if okn then depth = nd end
    local okr, nw, nh = pcall(gpu.getResolution)
    if okr and nw and nh then sw, sh = nw, nh end
  end

  local file, ferr = io.open(opts.path, "rb")
  if not file then return nil, "cannot open " .. opts.path .. ": " .. tostring(ferr) end

  local okp, result, rerr = pcall(function()
    local fileSize
    do
      local pos, serr = file:seek("end")
      if pos then
        fileSize = pos
        file:seek("set", 0)
      else
        file:seek("set", 0)
      end
    end

    local rawHeader = file:read(HEADER_SIZE)
    local hdr, herr = parseHeader(rawHeader)
    if not hdr then return nil, herr end
    if fileSize and (hdr.indexOffset + hdr.frameCount * INDEX_ENTRY_SIZE > fileSize) then
      return nil, "frame index extends past end of file"
    end

    local palette, perr2 = readPalette(file, hdr)
    if not palette then return nil, perr2 end

    local indexData = loadIndex(file, hdr, fileSize)
    local first, ferr2 = readEntry(file, indexData, hdr, 0, fileSize)
    if not first then return nil, ferr2 end

    if hdr.width > sw or hdr.height > sh then
      return nil, ("file is %dx%d but screen is %dx%d; reconvert with --width %d --height %d")
        :format(hdr.width, hdr.height, sw, sh, sw, sh)
    end
    local offsetX = (sw - hdr.width) // 2
    local offsetY = (sh - hdr.height) // 2

    local spaces = makeSpaces()
    if opts.clear then
      local cok, cerr = clearScreen(gpu, sw, sh, spaces, computer)
      if not cok then return nil, cerr end
    end

    local loop = opts.loop
    if opts.once then loop = 1 end
    if loop == nil then loop = hdr.loopCount end
    if loop < 0 then loop = 1 end

    local minDelay = opts.minDelay / 1000
    local speed = opts.speed
    local fps = opts.fps
    local fixedDelay = fps and (1 / fps) or nil

    local passes = 0
    local framesPlayed = 0
    local stopped = false
    local prev = nil
    local state = { spaces = spaces, lastBg = -1, computer = computer }
    if opts.clear then state.lastBg = 0 end

    local deadline = now(computer)
    local drawTotal, drawCount = 0, 0
    local drawMin, drawMax = math.huge, 0
    local peakKb = collectgarbage("count")
    local startKb = peakKb
    local waitTotal = 0

    local function sampleMemory()
      local kb = collectgarbage("count")
      if kb > peakKb then peakKb = kb end
    end

    while not stopped do
      for i = 0, hdr.frameCount - 1 do
        local entry, eerr = readEntry(file, indexData, hdr, i, fileSize)
        if not entry then return nil, eerr end

        local payload, perr3 = readPayload(file, entry)
        if not payload then return nil, perr3 end

        local isDelta = entry.frameType == FRAME_TYPE_DELTA
        if isDelta and not prev then return nil, "delta frame without a previous frame" end

        local dok, buf = pcall(decodeFrame, payload, hdr, prev, isDelta)
        if not dok then return nil, "frame " .. i .. ": " .. tostring(buf) end

        local t0 = os.clock()
        local drawOk, drawErr = drawFrame(
          gpu, buf, prev, hdr, palette, offsetX, offsetY, state, isDelta
        )
        local t1 = os.clock()
        if not drawOk then return nil, drawErr end

        local dt = t1 - t0
        drawTotal = drawTotal + dt
        drawCount = drawCount + 1
        if dt < drawMin then drawMin = dt end
        if dt > drawMax then drawMax = dt end
        if opts.verbose then
          ewrite(("ocaf_play: frame %d %s %d B %d ms\n"):format(
            i + 1,
            isDelta and "delta" or "key",
            entry.length,
            entry.delay
          ))
        end

        prev = buf
        framesPlayed = framesPlayed + 1
        sampleMemory()

        if opts.maxFrames and framesPlayed >= opts.maxFrames then
          stopped = true
          break
        end

        local delay = fixedDelay
          or ((entry.delay ~= 0 and entry.delay or hdr.defaultDelay) / 1000)
        if delay < minDelay then delay = minDelay end
        delay = delay / speed

        deadline = deadline + delay
        local t = now(computer)
        local waitTime = deadline - t
        if waitTime > 0 then
          waitTotal = waitTotal + waitTime
          if waitSeconds(computer, waitTime) then
            stopped = true
            break
          end
        else
          if t - deadline > 1.0 then deadline = t end
          if waitSeconds(computer, 0) then
            stopped = true
            break
          end
        end
      end

      if stopped then break end

      passes = passes + 1
      if loop ~= 0 and passes >= loop then break end
      if opts.maxFrames and framesPlayed >= opts.maxFrames then break end
    end

    -- A --frames stop on the last frame of a pass exits before the pass counter
    -- is incremented; recover the number of complete passes for the report.
    if framesPlayed > 0 then
      local full = framesPlayed // hdr.frameCount
      if full > passes then passes = full end
    end

    collectgarbage("collect")
    local liveKb = collectgarbage("count")
    local stats = {
      width = hdr.width,
      height = hdr.height,
      frames = hdr.frameCount,
      framesPlayed = framesPlayed,
      passes = passes,
      palette = hdr.colorCount,
      loop = loop,
      peakKb = peakKb,
      startKb = startKb,
      liveKb = liveKb,
      drawCount = drawCount,
      drawAvgMs = drawCount > 0 and (drawTotal * 1000 / drawCount) or 0,
      drawMinMs = drawCount > 0 and (drawMin * 1000) or 0,
      drawMaxMs = drawCount > 0 and (drawMax * 1000) or 0,
      waitSeconds = waitTotal,
      depth = depth,
      screenW = sw,
      screenH = sh,
    }

    if opts.verbose or opts.mem then
      ewrite(("ocaf_play: screen %dx%d depth %s\n"):format(
        sw, sh, depth and tostring(depth) or "?"
      ))
      ewrite(("ocaf_play: file %dx%d, %d frames, %d colours, loop %s\n"):format(
        hdr.width, hdr.height, hdr.frameCount, hdr.colorCount,
        loop == 0 and "infinite" or tostring(loop)
      ))
      ewrite(("ocaf_play: played %d frames in %d pass(es); draw avg %.2f ms, min %.2f, max %.2f\n")
        :format(framesPlayed, passes, stats.drawAvgMs, stats.drawMinMs, stats.drawMaxMs))
      ewrite(("ocaf_play: Lua heap start %.1f KB, peak %.1f KB, live %.1f KB\n")
        :format(startKb, peakKb, liveKb))
      if depth and depth < 16 then
        ewrite("ocaf_play: note: screen depth is below 16-bit; colours are quantized by the GPU\n")
      end
    end

    return true, stats
  end)

  file:close()
  if not okp then
    return nil, tostring(result)
  end
  return result, rerr
end

local M = {
  version = VERSION,
  run = main,
  parseHeader = parseHeader,
  decodeFrame = decodeFrame,
  expand565 = expand565,
  usage = usage,
}

if _G.__OCAF_NO_AUTORUN then return M end

local okr, err = main({ ... })
if not okr then
  ewrite("ocaf_play: " .. tostring(err) .. "\n")
  ewrite(usage() .. "\n")
end
return M
