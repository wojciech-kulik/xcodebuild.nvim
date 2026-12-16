---@mod xcodebuild.project.formats.pbxproj Project Format: pbxproj
---@brief [[
---This module is responsible for reading and updating Xcode projects
---that use the classic format (`project.pbxproj`).
---
---It uses the `XcodeProjectCLI` tool to update the Xcode project file.
---
---See: https://github.com/wojciech-kulik/XcodeProjectCLI
---@brief ]]

local util = require("xcodebuild.util")
local notifications = require("xcodebuild.broadcasting.notifications")

---@type XcodeProjectFormat
---@diagnostic disable-next-line: missing-fields
local M = {}

---Runs the `xcp` tool with the provided action and parameters.
---
---If the output starts with "Warning:", it sends a warning notification and
---returns an empty table.
---
---In case of error, it sends an error notification and returns an empty table.
---@param action string
---@param project string
---@param params string[]|nil
---@return string[]
local function run(action, project, params)
  local allParams = ""

  params = util.filter(params or {}, function(param)
    return param ~= ""
  end)

  if action ~= "list-targets" then
    table.insert(params, "--project-only")
  end

  table.insert(params, 1, project)

  for _, param in ipairs(params) do
    allParams = allParams .. " '" .. param .. "'"
  end

  local errorFile = "/tmp/xcodebuild_project_manager"
  local output = util.shell("xcp " .. action .. allParams .. " 2> " .. errorFile)

  if output[#output] == "" then
    table.remove(output, #output)
  end

  if output[1] and vim.startswith(output[1], "Warning:") then
    vim.notify(table.concat(output, "\n"):sub(9), vim.log.levels.WARN)
    return {}
  end

  if output[1] and vim.startswith(output[1], "Error:") then
    vim.notify(table.concat(output, "\n"):sub(7), vim.log.levels.ERROR)
    return {}
  end

  local stderr_file = io.open(errorFile, "r")
  if stderr_file then
    if stderr_file:read("*all") ~= "" then
      vim.notify(
        "Could not update Xcode project file.\n"
          .. "To see more details please check /tmp/xcodebuild_project_manager.\n"
          .. "If you are trying to add files to SPM packages, you may want to filter them out in the config using: project_manager.should_update_project.\n"
          .. "If the error is unexpected, please open an issue on GitHub.",
        vim.log.levels.ERROR
      )
      util.shell("echo '\nCommand:\nxcp " .. action .. allParams .. "' >> " .. errorFile)
      return {}
    end
  end

  return output
end

function M.ensure_tool()
  if vim.fn.executable("xcp") == 0 then
    notifications.send_error(
      "xcp tool not found. Please run `brew install xcp`.\n\n"
        .. "If you want to suppress this message, disable integration with your file tree plugin in the config."
    )
    return false
  end

  local minRequiredVersion = "0.9.3"
  local currentVersion = util.shell({ "xcp", "--version" })[1]

  if util.compare_versions(currentVersion, minRequiredVersion) == -1 then
    notifications.send_error(
      "xcp tool version is outdated. Please run `brew upgrade xcp` to update to the latest version."
    )
    return false
  end

  return true
end

function M.list_targets(project)
  return run("list-targets", project)
end

function M.list_targets_for_file(project, filepath)
  return run("list-targets", project, { "--file", filepath })
end

function M.guess_targets_for_group(project, groupPath)
  return run("list-targets", project, { "--group", groupPath })
end

function M.add_file(project, filepath, targets, guessTarget, createGroups)
  return run("add-file", project, {
    "--file",
    filepath,
    not guessTarget and "--targets" or "",
    not guessTarget and table.concat(targets, ",") or "",
    guessTarget and "--guess-target" or "",
    createGroups and "--create-groups" or "",
    "--print-targets",
  })
end

function M.update_file_targets(project, filepath, targets)
  run("set-target", project, { "--file", filepath, "--targets", table.concat(targets, ",") })
end

function M.delete_file(project, filepath)
  run("delete-file", project, { "--file", filepath })
end

function M.rename_file(project, oldPath, newPath)
  run("rename-file", project, { "--file", oldPath, "--name", vim.fn.fnamemodify(newPath, ":t") })
end

function M.move_file(project, oldPath, newPath)
  run("move-file", project, { "--file", oldPath, "--dest", newPath })
end

function M.add_group(project, path)
  run("add-group", project, { "--group", path, "--create-groups" })
end

function M.rename_group(project, oldPath, newPath)
  run("rename-group", project, { "--group", oldPath, "--name", vim.fn.fnamemodify(newPath, ":t") })
end

function M.move_group(project, oldPath, newPath)
  local oldName = vim.fn.fnamemodify(oldPath, ":t")
  local newName = vim.fn.fnamemodify(newPath, ":t")
  local destDir = vim.fn.fnamemodify(newPath, ":h")

  run("move-group", project, { "--group", oldPath, "--dest", destDir })

  if oldName ~= newName then
    run("rename-group", project, { "--group", destDir .. "/" .. oldName, "--name", newName })
  end
end

function M.delete_group(project, path)
  run("delete-group", project, { "--group", path })
end

return M
