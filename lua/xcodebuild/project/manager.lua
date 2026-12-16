---@mod xcodebuild.project.manager Project Manager
---@tag xcodebuild.project-manager
---@brief [[
---This module is responsible for managing the project files and groups.
---
---The format of the project file is detected automatically:
--- - `project.pbxproj` is updated using `XcodeProjectCLI`,
--- - `project.xcproj` (JSON) is updated using `xcrun xcodeproj` provided by Xcode.
---
---In general, all functions that take paths as arguments, they don't
---change files on disk. These without arguments are interactive and
---perform changes on disk too.
---
---All actions send notifications to the user.
---
---Updating a project in the JSON format takes a while, so it's done in the background,
---and functions return before the project file is updated. Updates are executed one by one.
---Functions returning targets are synchronous and don't wait for pending updates.
---
---Additionally, the `Project Manager` will try predicting targets for newly created files based on their location.
---If you prefer to select targets manually, you can always disable it in the configuration using
---`project_manager.guess_target`.
---
---See: https://github.com/wojciech-kulik/XcodeProjectCLI
---@brief ]]

local util = require("xcodebuild.util")
local helpers = require("xcodebuild.helpers")
local projectConfig = require("xcodebuild.project.config")
local background = require("xcodebuild.project.background")
local formats = require("xcodebuild.project.formats")
local notifications = require("xcodebuild.broadcasting.notifications")
local pickers = require("xcodebuild.ui.pickers")
local config = require("xcodebuild.core.config").options.project_manager

local M = {}

---Searches for a `.xcodeproj` file in the given directory.
---
---Uses the `find` command to search for the first `.xcodeproj` file
---in the specified directory and returns its absolute path if found.
---
---@param dir string # The directory to search in.
---@return string|nil # The absolute path to the `.xcodeproj` file, or nil if not found.
local function findXcodeproj_file(dir)
  -- stylua: ignore
  local cmd = {
    "find",
    dir,
    "-maxdepth", "1",
    "-name", "*.xcodeproj",
    "-print",
    "-quit",
  }
  local result = util.shell(cmd)
  if result and #result > 0 and result[1] ~= "" then
    return result[1]
  else
    return nil
  end
end

---Traverses up the directory path to find a `.xcodeproj` file.
---
---Starting from the given path, this function moves up the directory
---hierarchy searching for a `.xcodeproj` file in each directory up to cwd, at which point it stops.
---Returns the absolute path to the `.xcodeproj` file if found.
---
---@param path string # The starting path to begin the search from.
---@return string|nil # The absolute path to the `.xcodeproj` file, or nil if not found.
local function find_xcodeproj_path(path)
  local dir = path
  local cwd = vim.fn.getcwd()

  while dir and dir ~= cwd and dir ~= "/" do
    local xcodeproj = findXcodeproj_file(dir)
    if xcodeproj then
      if xcodeproj == projectConfig.settings.xcodeproj then
        return nil
      end

      return xcodeproj
    end

    dir = vim.fn.fnamemodify(dir, ":h")
  end

  return nil
end

---Returns the project that should be used for the provided {paths}.
---
---It respects `project_for_path` and `find_xcodeproj` options.
---If no other project is found, it returns the configured one.
---@param paths string[]
---@return string
local function get_project(paths)
  local customProject = paths[1] and config.project_for_path(paths[1])
  if customProject then
    return customProject
  end

  if config.find_xcodeproj then
    for _, path in ipairs(paths) do
      local xcodeproj = find_xcodeproj_path(path)
      if xcodeproj then
        return xcodeproj
      end
    end
  end

  return projectConfig.settings.xcodeproj
end

---Runs the {action} from the module supporting the format of the project.
---The project is selected based on {paths}.
---@param paths string[]
---@param action string function name from `XcodeProjectFormat`
---@param ... any arguments passed to the {action} after the project path
---@return any
local function run(paths, action, ...)
  local project = get_project(paths)
  return formats.for_project(project)[action](project, ...)
end

---Works like `run`, but it waits for pending updates and doesn't block Neovim
---if the format of the project supports it.
---@param paths string[]
---@param action string function name from `XcodeProjectFormat`
---@param params any[] arguments passed to the {action} after the project path
---@param callback function|nil called with the result of the {action}
local function run_in_background(paths, action, params, callback)
  local project = get_project(paths)

  background.run(function()
    return formats.for_project(project)[action](project, params[1], params[2], params[3], params[4])
  end, callback)
end

---Returns a function that sends a notification.
---@param message string
---@return function
local function notify(message)
  return function()
    notifications.send(message)
  end
end

---Validates the project and checks if the tool required
---to update the project selected for {path} is installed.
---If not, sends an error notification.
---@param path string|nil
---@return boolean
local function validate(path)
  return helpers.validate_project({ requiresXcodeproj = true })
    and formats.for_project(get_project({ path })).ensure_tool()
end

---Gets targets and shows the picker to select them.
---
---If there is only one target and {opts.autoselect} is `true`, it calls the {callback}
---without showing the picker.
---
---Returns `true` if the picker has been shown, otherwise `false`.
---@param title string
---@param opts {autoselect: boolean, targets: string[]|nil}|nil
---@param callback function(target: string[])|nil
---@return boolean
local function run_select_targets(title, opts, callback)
  opts = opts or {}
  local targets = opts.targets or run({}, "list_targets")

  if opts.autoselect and #targets == 1 then
    util.call(callback, targets)
    return false
  end

  pickers.show_multiselect(title, targets, callback)
  return true
end

---Deletes the current buffer and loads {path}.
---@param path string
local function replace_file(path)
  vim.cmd("bd! | e " .. path)
end

---Creates a new file in the project and on disk.
---It asks for the file name and creates it in the current directory.
---It also asks the user to select targets.
function M.create_new_file()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local path = vim.fn.expand("%:p:h")
  local filename = vim.fn.input("File name: ", "")
  local extension = filename:match("%.([%w_]+)$") or ""

  if vim.trim(filename) == "" then
    return
  end

  if extension == "" then
    filename = filename .. ".swift"
  end

  local fullPath = path .. "/" .. filename
  vim.fn.system({ "touch", fullPath })
  vim.cmd("e " .. fullPath)

  M.add_current_file()
end

---Adds the file to the selected targets.
---The group from {filepath} must exist in the project.
---@param filepath string
---@param targets string[]
function M.add_file_to_targets(filepath, targets)
  if not validate(filepath) then
    return
  end

  run_in_background({ filepath }, "add_file", { filepath, targets, false, false })
end

---Returns all project targets.
---@return string[]|nil
function M.get_project_targets()
  if not validate() then
    return
  end

  return run({}, "list_targets")
end

---Shows the target picker for the {filename}.
---
---{closeCallback} is called when the picker is dismissed.
---{callback} is called when selection is confirmed.
---@param filename string
---@param targets string[]|nil
---@param callback function(targets: string[])
---@param closeCallback function|nil
local function show_target_picker(filename, targets, callback, closeCallback)
  -- Makes sure that the update started by {callback} is finished.
  local function notify_closed()
    background.run(function() end, closeCallback)
  end

  local autocmd = vim.api.nvim_create_autocmd("BufWinLeave", {
    group = vim.api.nvim_create_augroup("project-manager-add-file", { clear = true }),
    pattern = "*",
    once = true,
    callback = function()
      if
        vim.bo.filetype == "TelescopePrompt"
        or vim.bo.filetype == "fzf"
        or vim.bo.filetype == "snacks_picker_input"
      then
        notify_closed()
      end
    end,
  })

  local pickerShown = run_select_targets(
    "Select Target(s) for " .. filename,
    { autoselect = true, targets = targets },
    callback
  )

  -- The target has been selected automatically, so we can remove the autocmd.
  if not pickerShown then
    vim.api.nvim_del_autocmd(autocmd)
    notify_closed()
  end
end

---Adds the file to project.
---Asks the user to select the targets or tries to guess them.
---
---If {opts.createGroups} is `true`, all groups from {filepath} will be created if needed.
---
---Calls the {callback} after the file has been added to the targets or the user has canceled the action.
---@param filepath string
---@param callback function|nil
---@param opts { createGroups: boolean}|nil
function M.add_file(filepath, callback, opts)
  if not validate(filepath) then
    return
  end

  opts = opts or {}
  local filename = util.get_filename(filepath) or vim.fn.fnamemodify(filepath, ":t")

  ---@param targets string[]|nil
  local function addFileWithTargetPicker(targets)
    show_target_picker(filename, targets, function(selectedTargets)
      run_in_background(
        { filepath },
        "add_file",
        { filepath, selectedTargets, false, true },
        notify('"' .. filename .. '" has been added to target(s): ' .. table.concat(selectedTargets, ", "))
      )
    end, callback)
  end

  local function addFileWithGuessing()
    local params = { filepath, {}, true, opts.createGroups }

    run_in_background({ filepath }, "add_file", params, function(output)
      if #output == 0 or output[1] == "" then
        local targets = run({}, "list_targets")
        addFileWithTargetPicker(targets)
      else
        notifications.send('"' .. filename .. '" has been added to target(s): ' .. table.concat(output, ", "))
        util.call(callback)
      end
    end)
  end

  if config.guess_target then
    addFileWithGuessing()
  else
    addFileWithTargetPicker()
  end
end

---Adds the current file to the selected targets.
---Ask the user to select the targets.
---All groups will be added to the project if they are not already there.
function M.add_current_file()
  M.add_file(vim.fn.expand("%:p"), nil, { createGroups = true })
end

---Moves the file to the new path in the project.
---The group from {newFilePath} must exist in the project.
---@param oldFilePath string
---@param newFilePath string
function M.move_or_rename_file(oldFilePath, newFilePath)
  if not validate(oldFilePath) then
    return
  end

  local oldDir = vim.fn.fnamemodify(oldFilePath, ":h")
  local newDir = vim.fn.fnamemodify(newFilePath, ":h")

  if oldDir ~= newDir then
    run_in_background(
      { oldFilePath, newFilePath },
      "move_file",
      { oldFilePath, newFilePath },
      notify("File has been moved")
    )
  else
    run_in_background(
      { oldFilePath, newFilePath },
      "rename_file",
      { oldFilePath, newFilePath },
      notify("File has been renamed")
    )
  end
end

---Renames the file in the project.
---@param oldFilePath string
---@param newFilePath string
function M.rename_file(oldFilePath, newFilePath)
  if not validate(oldFilePath) then
    return
  end

  run_in_background(
    { oldFilePath, newFilePath },
    "rename_file",
    { oldFilePath, newFilePath },
    notify("File has been renamed")
  )
end

---Renames the current file in the project and on disk.
---Asks the user for the new file name.
function M.rename_current_file()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local oldFilePath = vim.fn.expand("%:p")
  local filename = vim.fn.expand("%:t")
  local newFilename = vim.fn.input("New file name: ", filename)

  if vim.trim(newFilename) == "" or newFilename == filename then
    return
  end

  local newFilePath = vim.fn.expand("%:p:h") .. "/" .. newFilename
  run_in_background(
    { oldFilePath, newFilePath },
    "rename_file",
    { oldFilePath, newFilePath },
    notify("File has been renamed")
  )
  vim.fn.rename(oldFilePath, newFilePath)
  replace_file(newFilePath)
end

---Deletes the file from the project.
---@param filepath string
function M.delete_file(filepath)
  if not validate(filepath) then
    return
  end

  run_in_background({ filepath }, "delete_file", { filepath }, notify("File has been deleted"))
end

---Deletes the current file from the project and disk.
---Asks the user for confirmation.
function M.delete_current_file()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local filepath = vim.fn.expand("%:p")
  local input = vim.fn.input("Delete " .. filepath .. "? (y/n) ", "")
  vim.cmd("echom ''")

  if input == "y" then
    run_in_background({ filepath }, "delete_file", { filepath }, notify("File has been deleted"))
    vim.fn.delete(filepath)
    vim.cmd("bd!")
  end
end

---Creates a new group in the project and on disk.
---Asks the user for the group name.
function M.create_new_group()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local path = vim.fn.expand("%:p:h")
  local groupName = vim.fn.input("Group name: ", "")

  if vim.trim(groupName) == "" then
    return
  end

  local groupPath = path .. "/" .. groupName
  vim.fn.system({ "mkdir", "-p", groupPath })

  run_in_background({ groupPath }, "add_group", { groupPath }, notify("Group has been added"))
end

---Adds the group to the project.
---@param path string
function M.add_group(path)
  if not validate(path) then
    return
  end

  run_in_background({ path }, "add_group", { path }, notify("Group has been added"))
end

---Adds the current group to the project.
function M.add_current_group()
  M.add_group(vim.fn.expand("%:p:h"))
end

---Renames the group in the project.
---@param oldGroupPath string
---@param newGroupPath string
function M.rename_group(oldGroupPath, newGroupPath)
  if not validate(oldGroupPath) then
    return
  end

  run_in_background(
    { oldGroupPath, newGroupPath },
    "rename_group",
    { oldGroupPath, newGroupPath },
    notify("Group has been renamed")
  )
end

---Renames the current group in the project and on disk.
---Asks the user for the new group name.
function M.rename_current_group()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local oldGroupPath = vim.fn.expand("%:p:h")
  local oldGroupName = vim.fn.expand("%:p:h:t")

  local newGroupName = vim.fn.input("New group name: ", oldGroupName)
  if vim.trim(newGroupName) == "" or oldGroupName == newGroupName then
    return
  end

  local newGroupPath = vim.fn.expand("%:p:h:h") .. "/" .. newGroupName
  run_in_background(
    { oldGroupPath, newGroupPath },
    "rename_group",
    { oldGroupPath, newGroupPath },
    notify("Group has been renamed")
  )
  vim.fn.rename(oldGroupPath, newGroupPath)

  local newFilepath = newGroupPath .. "/" .. vim.fn.expand("%:t")
  replace_file(newFilepath)
end

---Moves or renames the group in the project.
---If the parent path is different, it moves the group.
---If the parent path is the same, it renames the group.
---The parent group of {newGroupPath} must exist.
---@param oldGroupPath string
---@param newGroupPath string
function M.move_or_rename_group(oldGroupPath, newGroupPath)
  if not validate(oldGroupPath) then
    return
  end

  local oldDir = vim.fn.fnamemodify(oldGroupPath, ":h")
  local newDir = vim.fn.fnamemodify(newGroupPath, ":h")

  if oldDir ~= newDir then
    run_in_background(
      { oldGroupPath, newGroupPath },
      "move_group",
      { oldGroupPath, newGroupPath },
      notify("Group has been moved")
    )
  else
    run_in_background(
      { oldGroupPath, newGroupPath },
      "rename_group",
      { oldGroupPath, newGroupPath },
      notify("Group has been renamed")
    )
  end
end

---Deletes the group from the project.
function M.delete_group(groupPath)
  if not validate(groupPath) then
    return
  end

  run_in_background({ groupPath }, "delete_group", { groupPath }, notify("Group has been deleted"))
end

---Deletes the current group from the project and disk.
---Asks the user for confirmation.
function M.delete_current_group()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local groupPath = vim.fn.expand("%:p:h")
  local input = vim.fn.input("Delete " .. groupPath .. " with all files? (y/n) ", "")
  vim.cmd("echom ''")

  if input == "y" then
    run_in_background({ groupPath }, "delete_group", { groupPath }, notify("Group has been deleted"))
    vim.fn.system({ "rm", "-rf", groupPath })
    vim.cmd("bd!")
  end
end

---Updates the file targets in the project.
---Asks the user to select the targets.
function M.update_current_file_targets()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local filepath = vim.fn.expand("%:p")
  local filename = util.get_filename(filepath) or vim.fn.fnamemodify(filepath, ":t")

  run_select_targets("Select Target(s) for " .. filename, nil, function(targets)
    run_in_background(
      { filepath },
      "update_file_targets",
      { filepath, targets },
      notify("File targets have been updated")
    )
  end)
end

---Finds the first existing group in the project for the provided {groupPath}
---and tries to list targets for the first Swift file it encounters there or in subgroups.
---
---If it fails, it repeats the process one more time for the parent group.
---
---Note: This method could be inaccurate. However, it's good enough heuristic for most cases.
---If needed, you can always manually select the targets.
---@param groupPath string
---@return string[]|nil
function M.guess_target(groupPath)
  if not validate(groupPath) then
    return
  end

  return run({ groupPath }, "guess_targets_for_group", groupPath)
end

---Finds the targets for the current file.
---@return string[]
function M.get_current_file_targets()
  if not validate(vim.fn.expand("%:p")) then
    return {}
  end

  local filepath = vim.fn.expand("%:p")
  return run({ filepath }, "list_targets_for_file", filepath)
end

---Shows the targets for the current file.
function M.show_current_file_targets()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local filename = vim.fn.expand("%:t")
  local filepath = vim.fn.expand("%:p")

  run_in_background({ filepath }, "list_targets_for_file", { filepath }, function(targets)
    pickers.show("Target Membership of " .. filename, targets)
  end)
end

---Shows the action picker with all available actions.
function M.show_action_picker()
  if not validate(vim.fn.expand("%:p")) then
    return
  end

  local titles = {
    "Create new file",
    "Add current file",
    "Rename current file",
    "Delete current file",
    "Create new group",
    "Add current group",
    "Rename current group",
    "Delete current group",
    "Update current file target(s)",
    "Show current file target(s)",
  }

  local actions = {
    M.create_new_file,
    M.add_current_file,
    M.rename_current_file,
    M.delete_current_file,
    M.create_new_group,
    M.add_current_group,
    M.rename_current_group,
    M.delete_current_group,
    M.update_current_file_targets,
    M.show_current_file_targets,
  }

  pickers.show("Project Manager", titles, function(_, index)
    actions[index]()
  end, { close_on_select = true })
end

return M
