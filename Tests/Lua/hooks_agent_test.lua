-- Tests the Chat agent's part of Runtimes/love-12.0/duocode_hooks.lua with a stand-in for LÖVE:
-- commands in, events and polled state out, replies when done.
-- usage: lua Tests/Lua/hooks_agent_test.lua   (from the repository root; Lua 5.1+ or LuaJIT)

local failures, checks = 0, 0
local function check(name, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print('FAIL ' .. name .. (detail and (': ' .. tostring(detail)) or ''))
  end
end

-- A clock the test moves.
local now = 0
local events = {}
local function log(name) return function(...) events[#events + 1] = { name, ... } end end
local inbox, replies = {}, {}

local love = {}
local hooks = assert(loadfile('Runtimes/love-12.0/duocode_hooks.lua'))
local exports = hooks(love, function() end, function() end, function() end,
  function() return table.remove(inbox, 1) end,
  function(json) replies[#replies + 1] = json end)

-- LÖVE's modules arrive after the hooks, as on the device.
love.timer = { getTime = function() return now end }
love.handlers = setmetatable({}, { __index = function(_, name) return log(name) end })
love.event = { pump = function() end }
love.keyboard = { isDown = function() return false end, isScancodeDown = function() return false end }
love.mouse = { isDown = function() return false end, getPosition = function() return 1, 2 end, getX = function() return 1 end, getY = function() return 2 end }
love.touch = { getTouches = function() return {} end, getPosition = function() return 0, 0 end, getPressure = function() return 0 end }
love.joystick = { getJoysticks = function() return {} end, getJoystickCount = function() return 0 end }

local function frame(dt)
  now = now + (dt or 1 / 60)
  love.event.pump()
end
local function send(cmd) inbox[#inbox + 1] = cmd end
local function lastReply() return replies[#replies] end
local function sawEvent(name, ...)
  for _, e in ipairs(events) do
    if e[1] == name then
      local same = true
      for i = 1, select('#', ...) do if e[i + 1] ~= select(i, ...) then same = false end end
      if same then return true end
    end
  end
  return false
end

check('the hooks expose the agent', exports and exports.agent)
frame()

-- A key pressed for half a second: an event, held in isDown, then released and answered.
send('{ id = 1, op = "key", key = "space", seconds = 0.5 }')
frame()
check('keypressed reaches the game', sawEvent('keypressed', 'space', 'space', false))
check('and the key is down for polling', love.keyboard.isDown('space') and love.keyboard.isDown('a', 'space') and not love.keyboard.isDown('a'))
check('isScancodeDown too', love.keyboard.isScancodeDown('space'))
check('no answer while it\'s held', #replies == 0)
for _ = 1, 40 do frame() end
check('released after its time', not love.keyboard.isDown('space') and sawEvent('keyreleased', 'space', 'space'))
check('then answered, as JSON starting {"agent":', lastReply() and lastReply():sub(1, 13) == '{"agent":true' and lastReply():find('"id":1') and lastReply():find('"ok":true'), lastReply())

-- A tap: a touch and the mouse it also is, at that point.
events = {}
send('{ id = 2, op = "pointer", x = 100, y = 50 }')
frame()
check('a tap presses a touch and the mouse', sawEvent('touchpressed', 'mobile-studio-agent', 100, 50) and sawEvent('mousepressed', 100, 50, 1, true, 1))
local x, y = love.mouse.getPosition()
check('the mouse is there for polling', x == 100 and y == 50 and love.mouse.isDown(1) and #love.touch.getTouches() == 1)
for _ = 1, 10 do frame() end
check('and lets go', sawEvent('touchreleased', 'mobile-studio-agent', 100, 50) and not love.mouse.isDown(1) and #love.touch.getTouches() == 0)

-- A drag moves the whole way, pressed.
events = {}
send('{ id = 3, op = "drag", x = 0, y = 0, toX = 100, toY = 0, seconds = 0.2 }')
for _ = 1, 20 do frame() end
local moves = 0
for _, e in ipairs(events) do if e[1] == 'touchmoved' then moves = moves + 1 end end
check('a drag moves over several frames', moves >= 5, moves)
check('and ends at the end', sawEvent('touchreleased', 'mobile-studio-agent', 100, 0) and lastReply():find('"id":3'))

-- A gamepad: added once, its button held, its stick pushed.
events = {}
send('{ id = 4, op = "gamepad", button = "a", seconds = 0.3 }')
frame()
local pads = love.joystick.getJoysticks()
check('the agent\'s gamepad joins the joysticks', #pads == 1 and pads[1]:isGamepad() and love.joystick.getJoystickCount() == 1)
check('and is announced', sawEvent('joystickadded', pads[1]))
check('its button is pressed and down', sawEvent('gamepadpressed', pads[1], 'a') and pads[1]:isGamepadDown('a') and pads[1]:isDown(1))
check('a method it doesn\'t have does nothing', pcall(function() return pads[1]:someNewMethod() end))
send('{ id = 5, op = "stick", stick = "left", x = 1, y = -0.5, seconds = 0.2 }')
frame()
check('the stick is pushed', pads[1]:getGamepadAxis('leftx') == 1 and pads[1]:getGamepadAxis('lefty') == -0.5 and sawEvent('gamepadaxis', pads[1], 'leftx', 1))
for _ = 1, 30 do frame() end
check('and let go after', pads[1]:getGamepadAxis('leftx') == 0 and not pads[1]:isGamepadDown('a'))

-- Text, waiting, and commands that can't be done.
send('{ id = 6, op = "text", text = "hi \\"there\\"" }')
frame()
check('text is typed', sawEvent('textinput', 'hi "there"'))
send('{ id = 7, op = "fly" }')
frame()
check('an unknown command is answered with an error', lastReply():find('"id":7') and lastReply():find('"ok":false'), lastReply())
send('os.exit(1)')
frame()
check('a command can\'t run code', lastReply():find('"ok":false'), lastReply())
send('{ id = 8, op = "key" }')
frame()
check('a key command without a key fails', lastReply():find('"id":8') and lastReply():find('no key'), lastReply())

-- Holding, then releasing everything.
send('{ id = 9, op = "key", key = "left", action = "down" }')
send('{ id = 10, op = "gamepad", button = "b", action = "down" }')
frame()
check('down holds', love.keyboard.isDown('left') and pads[1]:isGamepadDown('b'))
send('{ id = 11, op = "release" }')
frame()
check('release lets go of everything', not love.keyboard.isDown('left') and not pads[1]:isGamepadDown('b'))

-- A screenshot: the PNG written to the path given, with the game's size.
local written
love.graphics = {
  getDimensions = function() return 800, 600 end,
  captureScreenshot = function(callback)
    love.graphics.pending = function()
      callback({ encode = function() return { getString = function() return 'PNGDATA' end } end, getWidth = function() return 1600 end, getHeight = function() return 1200 end })
    end
  end,
}
local path = os.tmpname()
send(string.format('{ id = 12, op = "look", path = %q }', path))
frame()
check('the screenshot waits for the frame to be drawn', not lastReply():find('"id":12'))
love.graphics.pending()
frame()
local f = io.open(path, 'rb')
written = f and f:read('*a')
if f then f:close() end
os.remove(path)
check('then is written', written == 'PNGDATA')
local r = lastReply()
check('and answered with the game\'s size', r:find('"id":12') and r:find('"width":800') and r:find('"height":600') and r:find('"pixelWidth":1600'), r)

print(string.format('%d checks, %d failed', checks, failures))
io.stdout:flush()
os.exit(failures == 0 and 0 or 1, true)
