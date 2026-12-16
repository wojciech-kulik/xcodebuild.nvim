---@mod xcodebuild.project.background Background Tasks
---@brief [[
---This module runs updates of the Xcode project without blocking Neovim.
---
---Tasks are executed one by one, because each of them modifies the same project file.
---A task that doesn't call |xcodebuild.project.background.system| finishes immediately
---if there are no other pending tasks.
---
---Neovim waits for pending tasks before closing.
---@brief ]]

local util = require("xcodebuild.util")

local M = {}

-- Limits how long closing Neovim could be blocked.
local exitTimeout = 30000

---@type {task: function, callback: function|nil}[]
local queue = {}

---Currently running task.
---@type thread|nil
local current = nil

---@type function|nil
local currentCallback = nil

local isAutocmdCreated = false

---Presents the error without interrupting remaining tasks.
---@param message string
local function report_error(message)
  vim.schedule(function()
    error(message, 0)
  end)
end

---@param ... any values passed to the task
local function resume(...)
  local thread = current
  ---@cast thread thread

  local success, result = coroutine.resume(thread, ...)
  if coroutine.status(thread) ~= "dead" then
    return
  end

  local callback = currentCallback
  current = nil
  currentCallback = nil

  if success then
    xpcall(util.call, function(message)
      report_error(debug.traceback(message))
    end, callback, result)
  else
    report_error(debug.traceback(thread, tostring(result)))
  end
end

local function run_pending()
  while not current and #queue > 0 do
    local item = table.remove(queue, 1)
    current = coroutine.create(item.task)
    currentCallback = item.callback
    resume()
  end
end

---Checks if there are any running or pending tasks.
---@return boolean
function M.is_busy()
  return current ~= nil or #queue > 0
end

---Blocks until all tasks are finished.
---@param timeout number in milliseconds
---@return boolean # false if the timeout has been reached or the user interrupted waiting
function M.wait(timeout)
  return not M.is_busy() or vim.wait(timeout, function()
    return not M.is_busy()
  end, 10)
end

local function wait_before_exit()
  if isAutocmdCreated then
    return
  end

  isAutocmdCreated = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("xcodebuild-project-background", { clear = true }),
    callback = function()
      while M.is_busy() and M.wait(exitTimeout) do
        -- Finished tasks could schedule other tasks.
        vim.wait(20)
      end
    end,
  })
end

---Adds the {task} to the queue and starts it if there are no other tasks.
---@param task function
---@param callback function|nil called with the result of the {task}, before starting the next one
function M.run(task, callback)
  table.insert(queue, { task = task, callback = callback })
  run_pending()
end

---Runs the command and returns its output (stdout and stderr) and exit code.
---
---Neovim is not blocked if the function is called from a task.
---Otherwise, the command is executed synchronously.
---@param cmd string[]
---@return string output
---@return number exitCode
function M.system(cmd)
  if not current or coroutine.running() ~= current then
    return vim.fn.system(cmd), vim.v.shell_error
  end

  local output = {}
  local function on_output(_, data)
    table.insert(output, table.concat(data, "\n"))
  end

  wait_before_exit()
  vim.fn.jobstart(cmd, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = on_output,
    on_stderr = on_output,
    on_exit = function(_, exitCode)
      resume(table.concat(output), exitCode)
      run_pending()
    end,
  })

  return coroutine.yield()
end

return M
