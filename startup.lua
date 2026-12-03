-- S.O.L.V.E. O.S. bootstrap.
-- Install: copy the "solve_os" folder to the computer as /solve_os and this file as /startup.lua
local ROOT = "/solve_os"
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local ok, err = pcall(function()
  local Kernel = require("solve.kernel.kernel")
  Kernel.start(require("solve.config"))
end)

if not ok then
  term.setBackgroundColor(colors.black)
  term.clear()
  term.setCursorPos(1, 1)
  term.setTextColor(colors.red)
  print("S.O.L.V.E. O.S. fatal error:")
  term.setTextColor(colors.white)
  print(tostring(err))
  print()
  print("Press any key to drop to CraftOS.")
  os.pullEvent("key")
  term.clear()
  term.setCursorPos(1, 1)
end
