---@mod xcodebuild.project.formats Project Formats
---@brief [[
---This module detects the format of the Xcode project file and returns
---the module that is able to read and update it.
---
---Supported formats:
--- - `project.pbxproj` - classic format, managed by `xcp`.
--- - `project.xcproj` - JSON format, managed by `xcrun xcodeproj`.
---@brief ]]

---All paths are absolute. Functions only update the project file, they don't change files on disk.
---Errors are presented to the user, functions returning targets return then an empty table.
---@class XcodeProjectFormat
---@field ensure_tool fun(): boolean checks if the required tool is installed, if not sends an error
---@field list_targets fun(project: string): string[]
---@field list_targets_for_file fun(project: string, filepath: string): string[]
---@field guess_targets_for_group fun(project: string, groupPath: string): string[]
---@field add_file fun(project: string, filepath: string, targets: string[], guessTarget: boolean, createGroups: boolean|nil): string[]
---@field update_file_targets fun(project: string, filepath: string, targets: string[])
---@field delete_file fun(project: string, filepath: string)
---@field rename_file fun(project: string, oldPath: string, newPath: string)
---@field move_file fun(project: string, oldPath: string, newPath: string)
---@field add_group fun(project: string, path: string)
---@field rename_group fun(project: string, oldPath: string, newPath: string)
---@field move_group fun(project: string, oldPath: string, newPath: string)
---@field delete_group fun(project: string, path: string)

local util = require("xcodebuild.util")

local M = {}

---Returns the module supporting the format used by {project}.
---@param project string path to `.xcodeproj`
---@return XcodeProjectFormat
function M.for_project(project)
  if util.file_exists(project .. "/project.xcproj") then
    return require("xcodebuild.project.formats.xcproj")
  end

  return require("xcodebuild.project.formats.pbxproj")
end

return M
