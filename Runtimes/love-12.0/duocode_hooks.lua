-- DuoCode hooks, run once per boot right after `require "love"` (see LoveRuntime12.mm).
-- Arguments: the love table, report(text, file, line) for script errors, warn(text), and
-- setGameMode(width, height, fills) to tell DuoCode the window size the game asked for.
--
-- 1. Error reporting: love.errorhandler / love.errhand are kept out of the love table and
--    served through __index, so whichever handler is current when an error happens (LÖVE's
--    default or the game's own) is wrapped and reported to DuoCode. Boot failures never reach
--    a handler; LÖVE only prints them as "Error: ...", so print is watched too.
-- 2. Shader compatibility: uniform initial values (`uniform float k = 1.0;`) are moved to
--    shader:send. DuoCode's LÖVE compiles shaders with desktop GLSL rules on iOS (see
--    scripts/build-love-ios.sh), but sending the values keeps them working either way.
-- 3. Window size: love.window.setMode/updateMode/setFullscreen report the size the game asked
--    for, so DuoCode can give a fixed-size game that window and scale it to fit the game pane.

-- 4. The Chat agent: screenshots and input from the app's Chat panel (see the end of this file);
--    agentReceive() gives its next command, agentSend(json) answers it.

local love, report, warn, setGameMode, agentReceive, agentSend = ...
local unpack = unpack or table.unpack

local function send(text)
  text = tostring(text)
  local file, line = text:match('([^%s:"]+%.lua):(%d+):')
  pcall(report, text, file, tonumber(line))
end

-- Error handlers -------------------------------------------------------------------

local handlers = {}
local wrappers = setmetatable({}, { __mode = 'k' })
local isWrapper = setmetatable({}, { __mode = 'k' })

local function wrapped(handler)
  if type(handler) ~= 'function' or isWrapper[handler] then return handler end
  local w = wrappers[handler]
  if not w then
    w = function(msg, ...)
      send(msg)
      -- While debugging, stop where the error happened (the stack is still intact here).
      local debugger = package.loaded['duocode.debugger']
      if debugger then pcall(debugger.onError, msg) end
      return handler(msg, ...)
    end
    wrappers[handler], isWrapper[w] = w, true
  end
  return w
end

local hooked = { errorhandler = true, errhand = true }
for k in pairs(hooked) do
  handlers[k] = rawget(love, k)
  rawset(love, k, nil)
end

-- Shader uniform initialisers ----------------------------------------------------------

--- Parses a GLSL literal initialiser into a value shader:send accepts, or nil.
local function parseDefault(gltype, expr)
  expr = expr:gsub('^%s+', ''):gsub('%s+$', '')
  if gltype == 'bool' then
    if expr == 'true' then return true elseif expr == 'false' then return false end
    return nil
  end
  if gltype == 'float' or gltype == 'int' or gltype == 'uint' then
    return tonumber((expr:gsub('[fFuU]$', '')))
  end
  local size = tonumber(gltype:match('^[biu]?vec([234])$'))
  if not size then return nil end
  local inner = expr:match('^[%w_]+%s*%((.*)%)$')
  if not inner then return nil end
  local parts = {}
  for p in inner:gmatch('[^,]+') do
    local v = p:gsub('%s', ''):gsub('[fFuU]$', '')
    if v == 'true' then v = 1 elseif v == 'false' then v = 0 else v = tonumber(v) end
    if not v then return nil end
    parts[#parts + 1] = v
  end
  if #parts == 1 then
    for i = 2, size do parts[i] = parts[1] end
  end
  if #parts ~= size then return nil end
  return parts
end

--- Removes `= value` from uniform/extern declarations. Records parsed values in `defaults`
--- and names it couldn't parse in `lost`. Returns the new code and how many were changed.
local function stripUniformInitialisers(code, defaults, lost)
  local count = 0
  local out = code:gsub('[^\n]+', function(line)
    local indent, keyword, decl, name, value, rest =
      line:match('^(%s*)(%a+)%s+([^=;]-)%s+([%a_][%w_]*)%s*=%s*([^;]+);(.*)$')
    if not keyword or (keyword ~= 'uniform' and keyword ~= 'extern') then return nil end
    local gltype = decl:match('([%w_]+)%s*$')
    local parsed = gltype and parseDefault(gltype, value)
    if parsed ~= nil then defaults[name] = parsed else lost[#lost + 1] = name end
    count = count + 1
    return indent .. keyword .. ' ' .. decl .. ' ' .. name .. ';' .. rest
  end)
  return out, count
end

local function isShaderCode(s)
  return s:find('[\n;{]') ~= nil
end

local function wrapNewShader(graphics)
  local newShader = rawget(graphics, 'newShader')
  if type(newShader) ~= 'function' then return end
  graphics.newShader = function(...)
    local n = select('#', ...)
    local args = { ... }
    local defaults, lost, changed = {}, {}, 0
    for i = 1, n do
      local a = args[i]
      if type(a) == 'string' then
        local code = a
        if not isShaderCode(code) and love.filesystem and love.filesystem.getInfo(code) then
          code = love.filesystem.read(code) or code
        end
        local stripped, count = stripUniformInitialisers(code, defaults, lost)
        if count > 0 then
          args[i] = stripped
          changed = changed + count
        end
      end
    end
    local shader = newShader(unpack(args, 1, n))
    if changed > 0 then
      local names = {}
      for name, value in pairs(defaults) do
        -- Unused uniforms are optimised out, and send errors for those; that's fine.
        pcall(shader.send, shader, name, value)
        names[#names + 1] = name
      end
      table.sort(names)
      -- Only worth mentioning when a value couldn't be carried over.
      if #lost > 0 then
        pcall(warn, ('Shader: couldn’t read the initial value of %s; it starts at zero.'):format(table.concat(lost, ', ')))
      end
    end
    return shader
  end
end

-- Window size ---------------------------------------------------------------------------

local mode = { width = 0, height = 0, resizable = false, fullscreen = false }

local function reportMode()
  if type(setGameMode) ~= 'function' then return end
  local fills = mode.resizable or mode.fullscreen or mode.width <= 0 or mode.height <= 0
  pcall(setGameMode, mode.width, mode.height, fills)
end

local function applyFlags(flags)
  if type(flags) ~= 'table' then return end
  if flags.resizable ~= nil then mode.resizable = flags.resizable and true or false end
  if flags.fullscreen ~= nil then mode.fullscreen = flags.fullscreen and true or false end
end

local function wrapWindow(window)
  local setMode, updateMode, setFullscreen = rawget(window, 'setMode'), rawget(window, 'updateMode'), rawget(window, 'setFullscreen')
  if type(setMode) == 'function' then
    window.setMode = function(width, height, flags, ...)
      local results = { setMode(width, height, flags, ...) }
      mode.width, mode.height = tonumber(width) or 0, tonumber(height) or 0
      mode.resizable, mode.fullscreen = false, false
      applyFlags(flags)
      reportMode()
      return unpack(results)
    end
  end
  if type(updateMode) == 'function' then
    window.updateMode = function(width, height, flags, ...)
      local results = { updateMode(width, height, flags, ...) }
      if type(width) == 'table' then
        applyFlags(width)
      else
        mode.width, mode.height = tonumber(width) or mode.width, tonumber(height) or mode.height
        applyFlags(flags)
      end
      reportMode()
      return unpack(results)
    end
  end
  if type(setFullscreen) == 'function' then
    window.setFullscreen = function(fullscreen, ...)
      local results = { setFullscreen(fullscreen, ...) }
      mode.fullscreen = fullscreen and true or false
      reportMode()
      return unpack(results)
    end
  end
end

-- The Chat agent ----------------------------------------------------------------------------
-- The agent looks at the game and plays it. Its commands come through the debugger's channel
-- marked "agent:" (DebugChannel.mm), each a Lua table ({ id = 3, op = "key", key = "space" }),
-- and are handled once a frame, after love.event.pump. Input reaches the game as events (through
-- love.handlers: keypressed, mousepressed, touchpressed, gamepadpressed, ...) and in the state it
-- polls (love.keyboard.isDown, love.mouse.getPosition, love.touch.getTouches, and a gamepad in
-- love.joystick.getJoysticks), for as long as the agent holds it. A command is answered (JSON
-- starting {"agent":) once it's done: a key held for a second, after that second.

local agent = {
  keys = {},      -- key name -> true while held
  buttons = {},   -- mouse button -> true while held
  touches = {},   -- touch id -> { x, y }
  pad = {},       -- gamepad button -> true while held
  axes = {},      -- gamepad axis -> value
  mouse = nil,    -- { x, y }: where the agent's pointer is, once it has used it
  tasks = {},     -- commands being done: { id, step(dt) -> done, result }
}

local function quote(s)
  return '"' .. (tostring(s):gsub('[%c"\\]', function(c)
    local map = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
    return map[c] or string.format('\\u%04x', c:byte())
  end)) .. '"'
end

-- A flat table as JSON for the host, "agent" first so the host can tell it from the debugger's.
local function reply(t)
  local out = { '{"agent":true' }
  for k, v in pairs(t) do
    local value = (type(v) == 'number' and tostring(v)) or (type(v) == 'boolean' and tostring(v)) or quote(v)
    out[#out + 1] = ',' .. quote(k) .. ':' .. value
  end
  out[#out + 1] = '}'
  if agentSend then agentSend(table.concat(out)) end
end
agent.reply = reply

-- An event, as the game gets it from LÖVE (love.handlers calls love.keypressed and the like).
local function handle(name, ...)
  local loveHandlers = rawget(love, 'handlers')
  local h = loveHandlers and loveHandlers[name]
  if h then h(...) end
end

-- The agent's gamepad, in love.joystick.getJoysticks once it has been used.
local padButtons = { 'a', 'b', 'x', 'y', 'back', 'guide', 'start', 'leftstick', 'rightstick', 'leftshoulder', 'rightshoulder', 'dpup', 'dpdown', 'dpleft', 'dpright' }
local padAxes = { 'leftx', 'lefty', 'rightx', 'righty', 'triggerleft', 'triggerright' }
local function anyOf(held, map, ...)
  local list = select('#', ...) == 1 and type((...)) == 'table' and (...) or { ... }
  for _, v in ipairs(list) do
    if held[map and map[v] or v] then return true end
  end
  return false
end
local pad = {}
function pad:isGamepad() return true end
function pad:isConnected() return true end
function pad:getName() return 'Mobile Studio Agent' end
function pad:getID() return 1000, 1000 end
function pad:getGUID() return 'mobile-studio-agent' end
function pad:getDeviceInfo() return 0, 0, 0 end
function pad:getGamepadType() return 'unknown' end
function pad:isGamepadDown(...) return anyOf(agent.pad, nil, ...) end
function pad:getGamepadAxis(axis) return agent.axes[axis] or 0 end
function pad:getButtonCount() return #padButtons end
function pad:getAxisCount() return #padAxes end
function pad:isDown(...) return anyOf(agent.pad, padButtons, ...) end
function pad:getAxis(i) return agent.axes[padAxes[i]] or 0 end
function pad:getAxes()
  local values = {}
  for i, a in ipairs(padAxes) do values[i] = agent.axes[a] or 0 end
  return unpack(values)
end
function pad:getHatCount() return 0 end
function pad:getHat() return 'c' end
function pad:isVibrationSupported() return false end
function pad:setVibration() return false end
function pad:getVibration() return 0, 0 end
function pad:type() return 'Joystick' end
function pad:typeOf(name) return name == 'Joystick' or name == 'Object' end
function pad:release() return false end
-- Anything else a game asks of a joystick does nothing rather than fail.
setmetatable(pad, { __index = function() return function() end end, __tostring = function() return 'Joystick: Mobile Studio Agent' end })
agent.gamepad = pad

local function usePad()
  if agent.padAdded then return end
  agent.padAdded = true
  handle('joystickadded', pad)
end

-- The pointer: a touch, which a phone also gives the game as the mouse (as SDL does).
local function pointer(kind, x, y, dx, dy)
  local id = 'mobile-studio-agent'
  if kind == 'press' then
    agent.touches[id] = { x = x, y = y }
    agent.mouse = { x = x, y = y }
    agent.buttons[1] = true
    handle('touchpressed', id, x, y, 0, 0, 1)
    handle('mousepressed', x, y, 1, true, 1)
  elseif kind == 'move' then
    if agent.touches[id] then
      agent.touches[id] = { x = x, y = y }
      handle('touchmoved', id, x, y, dx, dy, 1)
    end
    agent.mouse = { x = x, y = y }
    handle('mousemoved', x, y, dx, dy, agent.touches[id] ~= nil)
  elseif kind == 'release' then
    agent.touches[id] = nil
    agent.buttons[1] = nil
    agent.mouse = { x = x, y = y }
    handle('touchreleased', id, x, y, 0, 0, 1)
    handle('mousereleased', x, y, 1, true, 1)
  end
end

local function after(seconds, done)
  local t = 0
  return function(dt)
    t = t + dt
    if t >= seconds then
      if done then done() end
      return true
    end
  end
end
local function immediately(result) return function() return true, result end end
local function num(v, default) return tonumber(v) or default end

local ops = {}

-- A screenshot, as a PNG written to cmd.path, with the game's size (the coordinates input uses).
function ops.look(cmd)
  local result
  love.graphics.captureScreenshot(function(imageData)
    local ok, err = pcall(function()
      local file = assert(io.open(cmd.path, 'wb'))
      file:write(imageData:encode('png'):getString())
      file:close()
      local w, h = love.graphics.getDimensions()
      result = { file = cmd.path, width = w, height = h, pixelWidth = imageData:getWidth(), pixelHeight = imageData:getHeight() }
    end)
    if not ok then result = { failed = tostring(err) } end
  end)
  return function()
    if not result then return false end
    if result.failed then error(result.failed, 0) end
    return true, result
  end
end

-- key: press (down, held `seconds`, up), down or up.
function ops.key(cmd)
  local key, action = assert(cmd.key, 'no key'), cmd.action or 'press'
  local function down()
    if agent.keys[key] then return end
    agent.keys[key] = true
    handle('keypressed', key, key, false)
  end
  local function up()
    if not agent.keys[key] then return end
    agent.keys[key] = nil
    handle('keyreleased', key, key)
  end
  if action == 'down' then down() return immediately() end
  if action == 'up' then up() return immediately() end
  down()
  return after(num(cmd.seconds, 0.1), up)
end

-- text: typed text (love.textinput).
function ops.text(cmd)
  handle('textinput', tostring(cmd.text or ''))
  return immediately()
end

-- tap (press, held `seconds`, release), press, release or move, at x, y.
function ops.pointer(cmd)
  local x, y, action = num(cmd.x, 0), num(cmd.y, 0), cmd.action or 'tap'
  local from = agent.mouse or { x = x, y = y }
  if action == 'move' then pointer('move', x, y, x - from.x, y - from.y) return immediately() end
  if action == 'press' then pointer('press', x, y) return immediately() end
  if action == 'release' then pointer('release', x, y) return immediately() end
  pointer('press', x, y)
  return after(num(cmd.seconds, 0.08), function() pointer('release', x, y) end)
end

-- drag from x, y to toX, toY over `seconds`, pressed the whole way.
function ops.drag(cmd)
  local x, y, toX, toY = num(cmd.x, 0), num(cmd.y, 0), num(cmd.toX, 0), num(cmd.toY, 0)
  local seconds = math.max(0.05, num(cmd.seconds, 0.3))
  pointer('press', x, y)
  local t, lastX, lastY = 0, x, y
  return function(dt)
    t = math.min(seconds, t + dt)
    local nx, ny = x + (toX - x) * t / seconds, y + (toY - y) * t / seconds
    pointer('move', nx, ny, nx - lastX, ny - lastY)
    lastX, lastY = nx, ny
    if t >= seconds then
      pointer('release', toX, toY)
      return true
    end
  end
end

-- gamepad: a button's press (held `seconds`), down or up.
function ops.gamepad(cmd)
  local button, action = assert(cmd.button, 'no button'), cmd.action or 'press'
  usePad()
  local function down()
    if agent.pad[button] then return end
    agent.pad[button] = true
    handle('gamepadpressed', pad, button)
  end
  local function up()
    if not agent.pad[button] then return end
    agent.pad[button] = nil
    handle('gamepadreleased', pad, button)
  end
  if action == 'down' then down() return immediately() end
  if action == 'up' then up() return immediately() end
  down()
  return after(num(cmd.seconds, 0.1), up)
end

-- stick: left or right to x, y (-1 to 1), or a trigger (triggerleft, triggerright) to x (0 to 1);
-- held `seconds` then let go, or kept with seconds 0.
function ops.stick(cmd)
  usePad()
  local stick = cmd.stick or 'left'
  local set = {}
  if stick == 'left' or stick == 'right' then
    set[stick .. 'x'], set[stick .. 'y'] = num(cmd.x, 0), num(cmd.y, 0)
  else
    set[stick] = num(cmd.x, 1)
  end
  for axis, value in pairs(set) do
    agent.axes[axis] = value
    handle('gamepadaxis', pad, axis, value)
  end
  local seconds = num(cmd.seconds, 0.5)
  if seconds <= 0 then return immediately() end
  return after(seconds, function()
    for axis in pairs(set) do
      agent.axes[axis] = 0
      handle('gamepadaxis', pad, axis, 0)
    end
  end)
end

function ops.wait(cmd) return after(num(cmd.seconds, 0.5)) end

-- Lets go of everything the agent holds.
function ops.release()
  for key in pairs(agent.keys) do agent.keys[key] = nil handle('keyreleased', key, key) end
  for button in pairs(agent.pad) do agent.pad[button] = nil handle('gamepadreleased', pad, button) end
  for axis, value in pairs(agent.axes) do
    if value ~= 0 then agent.axes[axis] = 0 handle('gamepadaxis', pad, axis, 0) end
  end
  if agent.touches['mobile-studio-agent'] then
    local p = agent.touches['mobile-studio-agent']
    pointer('release', p.x, p.y)
  end
  return immediately()
end

local function start(text)
  -- A table and nothing else: the command runs with no globals (setfenv in LuaJIT, load's
  -- environment in newer Luas), so it can't call anything.
  local chunk
  if setfenv then
    chunk = (loadstring or load)('return ' .. text, 'agent')
    if chunk then setfenv(chunk, {}) end
  else
    chunk = load('return ' .. text, 'agent', 't', {})
  end
  local ok, cmd = pcall(chunk or error, 'the command couldn\'t be read')
  if not ok or type(cmd) ~= 'table' then return reply({ id = -1, ok = false, error = tostring(ok and 'not a table' or cmd) }) end
  local make = ops[cmd.op]
  if not make then return reply({ id = cmd.id, ok = false, error = 'there is no ' .. tostring(cmd.op) }) end
  local made, step = pcall(make, cmd)
  if not made then return reply({ id = cmd.id, ok = false, error = tostring(step) }) end
  agent.tasks[#agent.tasks + 1] = { id = cmd.id, step = step }
end

-- Once a frame: new commands, then a step of each one going on.
function agent.tick(dt)
  if dt == nil then
    local timer = rawget(love, 'timer')
    local t = timer and timer.getTime() or os.clock()
    dt = agent.last and (t - agent.last) or 0
    agent.last = t
  end
  while agentReceive do
    local text = agentReceive()
    if not text then break end
    start(text)
  end
  local going = {}
  for _, task in ipairs(agent.tasks) do
    local ok, done, result = pcall(task.step, dt)
    if not ok then
      reply({ id = task.id, ok = false, error = tostring(done) })
    elseif done then
      result = result or {}
      result.id, result.ok = task.id, true
      reply(result)
    else
      going[#going + 1] = task
    end
  end
  agent.tasks = going
end

-- The modules, wrapped as they load: the frame's tick after love.event.pump, and what the agent
-- holds in what the game polls.
local agentWrap = {}
function agentWrap.event(event)
  local pump = rawget(event, 'pump')
  if not pump then return end
  rawset(event, 'pump', function(...)
    pump(...)
    agent.tick()
  end)
end
function agentWrap.keyboard(keyboard)
  local isDown, isScancodeDown = rawget(keyboard, 'isDown'), rawget(keyboard, 'isScancodeDown')
  if isDown then rawset(keyboard, 'isDown', function(...) return anyOf(agent.keys, nil, ...) or isDown(...) end) end
  if isScancodeDown then rawset(keyboard, 'isScancodeDown', function(...) return anyOf(agent.keys, nil, ...) or isScancodeDown(...) end) end
end
function agentWrap.mouse(mouse)
  local isDown, getPosition, getX, getY = rawget(mouse, 'isDown'), rawget(mouse, 'getPosition'), rawget(mouse, 'getX'), rawget(mouse, 'getY')
  if isDown then rawset(mouse, 'isDown', function(...) return anyOf(agent.buttons, nil, ...) or isDown(...) end) end
  if getPosition then rawset(mouse, 'getPosition', function() if agent.mouse then return agent.mouse.x, agent.mouse.y end return getPosition() end) end
  if getX then rawset(mouse, 'getX', function() if agent.mouse then return agent.mouse.x end return getX() end) end
  if getY then rawset(mouse, 'getY', function() if agent.mouse then return agent.mouse.y end return getY() end) end
end
function agentWrap.touch(touch)
  local getTouches, getPosition, getPressure = rawget(touch, 'getTouches'), rawget(touch, 'getPosition'), rawget(touch, 'getPressure')
  if getTouches then
    rawset(touch, 'getTouches', function()
      local list = getTouches()
      for id in pairs(agent.touches) do list[#list + 1] = id end
      return list
    end)
  end
  if getPosition then rawset(touch, 'getPosition', function(id) local p = agent.touches[id] if p then return p.x, p.y end return getPosition(id) end) end
  if getPressure then rawset(touch, 'getPressure', function(id) if agent.touches[id] then return 1 end return getPressure(id) end) end
end
function agentWrap.joystick(joystick)
  local getJoysticks, getJoystickCount = rawget(joystick, 'getJoysticks'), rawget(joystick, 'getJoystickCount')
  if getJoysticks then
    rawset(joystick, 'getJoysticks', function()
      local list = getJoysticks()
      if agent.padAdded then list[#list + 1] = pad end
      return list
    end)
  end
  if getJoystickCount then rawset(joystick, 'getJoystickCount', function() return getJoystickCount() + (agent.padAdded and 1 or 0) end) end
end

-- love table metatable -------------------------------------------------------------------

setmetatable(love, {
  __index = function(_, k)
    if hooked[k] then return wrapped(handlers[k]) end
  end,
  __newindex = function(t, k, v)
    if hooked[k] then
      handlers[k] = v
      return
    end
    -- love.graphics is assigned when the module loads.
    if k == 'graphics' and type(v) == 'table' then wrapNewShader(v) end
    if k == 'window' and type(v) == 'table' then wrapWindow(v) end
    if agentWrap[k] and type(v) == 'table' then agentWrap[k](v) end
    rawset(t, k, v)
  end,
})

-- In case the module was already loaded before these hooks ran.
if type(rawget(love, 'graphics')) == 'table' then wrapNewShader(rawget(love, 'graphics')) end
if type(rawget(love, 'window')) == 'table' then wrapWindow(rawget(love, 'window')) end
for name, wrap in pairs(agentWrap) do
  if type(rawget(love, name)) == 'table' then wrap(rawget(love, name)) end
end

local hostPrint = print
print = function(...)
  local first = ...
  if select('#', ...) == 1 and type(first) == 'string' and first:sub(1, 7) == 'Error: ' then
    send(first:sub(8))
  end
  return hostPrint(...)
end

-- Exposed for tests.
return { stripUniformInitialisers = stripUniformInitialisers, parseDefault = parseDefault, agent = agent }
