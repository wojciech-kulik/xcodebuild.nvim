---@mod xcodebuild.project.formats.xcproj Project Format: xcproj (JSON)
---@brief [[
---This module is responsible for reading and updating Xcode projects
---that use the JSON format (`project.xcproj`).
---
---The project is updated using `xcrun xcodeproj`, which is a part of Xcode.
---
---Some operations are not available in this tool: renaming, moving, and changing
---target membership of files nested in synchronized folders. In these cases, the JSON
---is modified directly on a temporary copy, which is then validated and formatted
---by Xcode (`xcodebuild -convert-project`). The original file is replaced
---only if Xcode accepts the updated project.
---
---These commands are slow, so updates should be executed using |xcodebuild.project.background|
---to avoid blocking Neovim.
---@brief ]]

local util = require("xcodebuild.util")
local background = require("xcodebuild.project.background")
local notifications = require("xcodebuild.broadcasting.notifications")

---@class XcprojFormat: XcodeProjectFormat
local M = {}

---Item from the project navigator.
---@class XcprojNode
---@field item table decoded JSON object
---@field kind string file|group|folder|variant-group|version-group|root
---@field parent XcprojNode|nil
---@field path string|nil absolute path on disk, nil if unknown (ex. products)
---@field hasPath boolean false if the item doesn't represent anything on disk
---@field address string path in the project navigator, empty for the root

---@class XcprojDocument
---@field project string path to `.xcodeproj`
---@field rootDir string
---@field json table
---@field content string[] original content of the project file
---@field root XcprojNode
---@field nodes XcprojNode[] all items, parents always precede their children

-- Build phases that define target membership.
local membershipPhases = { ["compile-sources"] = true, ["resources"] = true, ["headers"] = true }

-- Names of build phases used by `xcrun xcodeproj target phase add`.
local phaseNames = { ["compile-sources"] = "sources", ["resources"] = "resources" }

-- Keys containing addresses of project items.
local referenceKeys = { file = true, project = true, product = true, ["products-group"] = true }

-- Build phases selected by Xcode based on the file extension.
-- All other files are added to resources.
local phaseByExtension = {}

for phase, extensions in pairs({
  ["headers"] = "h hh hpp hxx ipp pch",
  ["compile-sources"] = "swift m mm c cc cpp cxx d i l y s asm nasm metal iig inc tcc defs applescript"
    .. " intentdefinition mlmodel xcmappingmodel",
  ["none"] = "a dylib tbd entitlements modulemap r ts",
}) do
  for extension in extensions:gmatch("%S+") do
    phaseByExtension[extension] = phase
  end
end

local isToolAvailable = false

----------------
---- HELPERS ---
----------------

---Raises an error that will be presented to the user.
---@param message string
local function fail(message)
  error({ message = message }, 0)
end

---Runs {fn} and presents errors raised by `fail`.
---@param fn function
---@return any
local function with_errors(fn)
  local success, result = pcall(fn)
  if success then
    return result
  end

  if type(result) ~= "table" or not result.message then
    error(result, 0)
  end

  vim.notify("Could not process Xcode project file.\n" .. result.message, vim.log.levels.ERROR)

  return nil
end

---@param path string
---@return string
local function basename(path)
  return path:match("[^/]*$")
end

---@param path string
---@return string
local function dirname(path)
  local dir = path:match("^(.*)/[^/]*$")
  return dir == "" and "/" or dir
end

---Resolves "." and ".." components, removes redundant slashes.
---@param path string absolute path
---@return string
local function normalize(path)
  local components = {}

  for component in path:gmatch("[^/]+") do
    if component == ".." then
      table.remove(components)
    elseif component ~= "." then
      table.insert(components, component)
    end
  end

  return "/" .. table.concat(components, "/")
end

---Returns {path} relative to {dir}, empty string if they are equal,
---and nil if {path} is not located in {dir}.
---@param path string
---@param dir string
---@return string|nil
local function relative_to(path, dir)
  if path == dir then
    return ""
  end

  local prefix = dir == "/" and "/" or dir .. "/"
  return vim.startswith(path, prefix) and path:sub(#prefix + 1) or nil
end

---Runs `xcrun xcodeproj` command.
---@param project string
---@param command string[]
---@param argument string|nil positional argument
local function run(project, command, argument)
  local cmd = { "xcrun", "xcodeproj" }
  vim.list_extend(cmd, command)
  vim.list_extend(cmd, { "--project", project })

  if argument then
    vim.list_extend(cmd, { "--", argument })
  end

  local output, exitCode = background.system(cmd)
  if exitCode ~= 0 then
    fail(vim.trim(output))
  end
end

----------------
--- DOCUMENT ---
----------------

---Returns the absolute path for the item.
---@param rawPath string|nil path from the project file
---@param parent XcprojNode
---@param rootDir string
---@return string|nil
local function resolve_path(rawPath, parent, rootDir)
  if not rawPath then
    return parent.path
  elseif vim.startswith(rawPath, "/") then
    return normalize(rawPath)
  elseif vim.startswith(rawPath, "<PROJECT>") then
    return normalize(rootDir .. "/" .. rawPath:sub(#"<PROJECT>" + 1))
  elseif rawPath:match("^<[%u_]+>") or not parent.path then
    return nil
  end

  return normalize(parent.path .. "/" .. rawPath)
end

---Reads the project file.
---@param project string
---@return XcprojDocument
local function load(project)
  project = normalize(vim.fn.fnamemodify(project, ":p"))
  local content = vim.fn.readfile(project .. "/project.xcproj", "b")

  -- The project file uses JSON5, so it must be converted to JSON first.
  local output =
    vim.fn.system({ "plutil", "-convert", "json", "-o", "-", "--", project .. "/project.xcproj" })
  if vim.v.shell_error ~= 0 then
    fail(vim.trim(output))
  end

  local rootDir = dirname(project)
  local json = vim.json.decode(output)
  local root = { item = json, kind = "root", path = rootDir, hasPath = true, address = "" }
  local nodes = {}

  local function add_nodes(items, parent)
    for _, item in ipairs(items or {}) do
      local node = {
        item = item,
        kind = item.kind or "file",
        parent = parent,
        path = resolve_path(item.path, parent, rootDir),
        hasPath = item.path ~= nil,
        address = parent.address .. "/" .. (item.name or basename(item.path or "")),
      }
      table.insert(nodes, node)
      add_nodes(item.children, node)
    end
  end

  add_nodes(json.files, root)

  return {
    project = project,
    rootDir = rootDir,
    json = json,
    content = content,
    root = root,
    nodes = nodes,
  }
end

---Validates and formats the updated JSON using Xcode.
---If it succeeds, replaces the original file.
---@param doc XcprojDocument
local function save(doc)
  local tempDir = vim.fn.tempname()
  local tempProject = tempDir .. "/" .. basename(doc.project)
  local tempFile = tempProject .. "/project.xcproj"

  vim.fn.mkdir(tempProject, "p")
  vim.fn.writefile({ vim.json.encode(doc.json) }, tempFile)

  local output, exitCode =
    background.system({ "xcodebuild", "-project", tempProject, "-convert-project", "xcproj" })
  local success = exitCode == 0
  local content = success and vim.fn.readfile(tempFile, "b")
  vim.fn.delete(tempDir, "rf")

  if not success then
    local reason = output:match("Reason: (.-)\n%s*These types of problems") or output
    fail("Xcode rejected the updated project:\n" .. vim.trim(reason))
  end

  local projectFile = doc.project .. "/project.xcproj"

  -- Xcode or git could update the project while the changes were being validated.
  if not vim.deep_equal(vim.fn.readfile(projectFile, "b"), doc.content) then
    fail("The project has been changed by another program. Please try again.")
  end

  if vim.fn.writefile(content, projectFile, "b") ~= 0 then
    fail("Could not write to " .. projectFile)
  end
end

---Finds the item located at {path}.
---@param doc XcprojDocument
---@param path string
---@return XcprojNode|nil
local function find_node(doc, path)
  for _, node in ipairs(doc.nodes) do
    if node.hasPath and node.path == path then
      return node
    end
  end
end

---Finds the regular group for the directory.
---@param doc XcprojDocument
---@param dir string
---@return XcprojNode|nil
local function find_group(doc, dir)
  if dir == doc.rootDir then
    return doc.root
  end

  for _, node in ipairs(doc.nodes) do
    if node.kind == "group" and node.hasPath and node.path == dir then
      return node
    end
  end
end

---Finds the synchronized folder containing {path}.
---Returns also {path} relative to this folder.
---@param doc XcprojDocument
---@param path string
---@return XcprojNode|nil
---@return string
local function find_folder(doc, path)
  for _, node in ipairs(doc.nodes) do
    local relativePath = node.kind == "folder" and node.path and relative_to(path, node.path)
    if relativePath then
      return node, relativePath
    end
  end

  return nil, ""
end

---Returns the address accepted by `xcrun xcodeproj`.
---@param node XcprojNode
---@return string
local function group_address(node)
  return node.address == "" and "/" or node.address
end

---Returns the name that identifies the file in its group for `xcrun xcodeproj`.
---@param node XcprojNode
---@return string
local function file_name(node)
  local isLocalized = node.parent and node.parent.kind == "variant-group"
  return node.item.name or (isLocalized and node.item.path or basename(node.item.path))
end

----------------
--- TARGETS ----
----------------

---Returns names of all native targets.
---@param doc XcprojDocument
---@return string[]
local function get_targets(doc)
  local result = {}

  for _, target in ipairs(doc.json.targets or {}) do
    if target["product-type"] then
      table.insert(result, target.name)
    end
  end

  table.sort(result)
  return result
end

---Returns build phases of the regular item that define target membership.
---@param doc XcprojDocument
---@param node XcprojNode
---@return {target: string, phase: string}[]
local function get_memberships(doc, node)
  -- Membership of localized files is defined by their group.
  local item = node.parent and node.parent.kind == "variant-group" and node.parent.item or node.item
  local targets = get_targets(doc)
  local result = {}

  for _, membership in ipairs(item["target-membership"] or {}) do
    local address = type(membership) == "table" and membership["build-phase"] or membership

    for _, target in ipairs(targets) do
      local phase = type(address) == "string" and relative_to(address, target)
      if phase and membershipPhases[phase] then
        table.insert(result, { target = target, phase = phase })
      end
    end
  end

  return result
end

---Returns 1-based index of the build phase.
---@param doc XcprojDocument
---@param targetName string
---@param phase string
---@return number|nil
---@return number # number of build phases
local function get_phase_index(doc, targetName, phase)
  for _, target in ipairs(doc.json.targets or {}) do
    if target.name == targetName then
      local phases = target["build-phases"] or {}

      for index, item in ipairs(phases) do
        if item == phase or type(item) == "table" and item.kind == phase then
          return index, #phases
        end
      end

      return nil, #phases
    end
  end

  return nil, 0
end

---Returns the build phase that processes files with the given extension.
---@param path string
---@return string # "none" if Xcode doesn't add these files to targets automatically
local function get_phase_for_file(path)
  local extension = path:match("%.([^./]+)$") or ""
  return phaseByExtension[extension:lower()] or "resources"
end

---Returns the exceptions of the synchronized folder for {target}.
---@param folder XcprojNode
---@param target string
---@return table<string, any>|nil
local function get_folder_exceptions(folder, target)
  for _, exception in ipairs(folder.item["membership-exceptions"] or {}) do
    if exception.target == target then
      return exception
    end
  end
end

---Returns targets for the file located in the synchronized folder.
---
---The file belongs to all targets assigned to the folder that have the matching
---build phase, unless it's listed in exceptions.
---@param doc XcprojDocument
---@param folder XcprojNode
---@param relativePath string
---@return string[]
local function get_folder_file_targets(doc, folder, relativePath)
  return util.filter(get_targets(doc), function(target)
    local exception = get_folder_exceptions(folder, target) or {}

    if vim.tbl_contains(folder.item["target-membership"] or {}, target) then
      return get_phase_index(doc, target, get_phase_for_file(relativePath)) ~= nil
        and not vim.tbl_contains(exception.exclusions or {}, relativePath)
    else
      return vim.tbl_contains(exception.inclusions or {}, relativePath)
    end
  end)
end

---Returns targets for the file, or nil if the file doesn't belong to the project.
---@param doc XcprojDocument
---@param path string
---@return string[]|nil
local function get_file_targets(doc, path)
  local node = find_node(doc, path)

  if node then
    local targets = {}
    for _, membership in ipairs(get_memberships(doc, node)) do
      if not vim.tbl_contains(targets, membership.target) then
        table.insert(targets, membership.target)
      end
    end

    table.sort(targets)
    return targets
  end

  local folder, relativePath = find_folder(doc, path)
  return folder and get_folder_file_targets(doc, folder, relativePath)
end

---Returns index of the build phase that should process the file.
---Adds the phase to the target if it's missing.
---@param doc XcprojDocument
---@param target string
---@param path string
---@return number
local function ensure_phase(doc, target, path)
  local phase = get_phase_for_file(path)

  if phase == "none" then
    phase = "resources"
  elseif phase == "headers" and not get_phase_index(doc, target, phase) then
    phase = "compile-sources"
  end

  local index, count = get_phase_index(doc, target, phase)
  if index then
    return index
  end

  run(doc.project, { "target", "phase", "add", "--target", target }, phaseNames[phase])
  return count + 1
end

---Removes exceptions that don't contain any files.
---@param folder XcprojNode
local function remove_empty_exceptions(folder)
  local exceptions = {}

  for _, exception in ipairs(folder.item["membership-exceptions"] or {}) do
    for key, value in pairs(exception) do
      if type(value) == "table" and next(value) == nil then
        exception[key] = nil
      end
    end

    -- The first key is the owner: `target` or `build-phase`.
    if vim.tbl_count(exception) > 1 then
      table.insert(exceptions, exception)
    end
  end

  folder.item["membership-exceptions"] = #exceptions > 0 and exceptions or nil
end

---Updates targets of the file located in the synchronized folder.
---@param doc XcprojDocument
---@param folder XcprojNode
---@param relativePath string
---@param targets string[]
---@return boolean # true if the document has been changed
local function set_folder_file_targets(doc, folder, relativePath, targets)
  local currentTargets = get_folder_file_targets(doc, folder, relativePath)
  local changed = false

  for _, target in ipairs(get_targets(doc)) do
    local isMember = vim.tbl_contains(currentTargets, target)

    if isMember ~= vim.tbl_contains(targets, target) then
      local isFolderMember = vim.tbl_contains(folder.item["target-membership"] or {}, target)
      local key = isFolderMember and "exclusions" or "inclusions"
      local exception = get_folder_exceptions(folder, target)

      if not exception then
        exception = { target = target }
        folder.item["membership-exceptions"] = folder.item["membership-exceptions"] or {}
        table.insert(folder.item["membership-exceptions"], exception)
      end

      if isMember == isFolderMember then
        exception[key] = exception[key] or {}
        table.insert(exception[key], relativePath)
      else
        exception[key] = util.filter(exception[key] or {}, function(path)
          return path ~= relativePath
        end)
      end

      changed = true
    end
  end

  remove_empty_exceptions(folder)
  return changed
end

---@param project string
---@param path string
---@param targets string[]
local function set_file_targets(project, path, targets)
  local doc = load(project)
  local allTargets = get_targets(doc)

  for _, target in ipairs(targets) do
    if not vim.tbl_contains(allTargets, target) then
      fail("Target not found in the project: " .. target)
    end
  end

  local node = find_node(doc, path)
  if not node then
    local folder, relativePath = find_folder(doc, path)
    if not folder then
      fail("File not found in the project: " .. path)
    elseif set_folder_file_targets(doc, folder, relativePath, targets) then
      save(doc)
    end
    return
  end

  local group = node.parent
  if group and group.kind == "variant-group" then
    node = group
    group = node.parent
  end

  ---@cast group XcprojNode

  local function update_membership(action, target, phaseIndex)
    local command = { "group", action, "--group", group_address(group), "--target", target }

    -- Localized files are always added to resources.
    if node.kind ~= "variant-group" then
      vim.list_extend(command, { "--phase", tostring(phaseIndex) })
    end

    run(doc.project, command, file_name(node))
  end

  local currentTargets = {}

  for _, membership in ipairs(get_memberships(doc, node)) do
    if vim.tbl_contains(targets, membership.target) then
      currentTargets[membership.target] = true
    else
      local phaseIndex = get_phase_index(doc, membership.target, membership.phase)
      update_membership("exclude", membership.target, phaseIndex)
    end
  end

  for _, target in ipairs(targets) do
    if not currentTargets[target] then
      update_membership("include", target, ensure_phase(doc, target, path))
    end
  end
end

---Guesses targets based on the first Swift file in the group.
---If there are no Swift files, it checks also the parent group.
---If nothing is found, it returns the target matching the top-level directory.
---@param doc XcprojDocument
---@param dir string
---@return string[]
local function guess_targets(doc, dir)
  local folder = find_folder(doc, dir)
  local group = find_group(doc, dir)

  if folder then
    local targets = get_folder_file_targets(doc, folder, "File.swift")
    if #targets > 0 then
      return targets
    end
  elseif not group or group == doc.root then
    fail("Group not found in the project: " .. dir)
    return {}
  end

  ---@return string[]|nil # nil if there are no Swift files
  local function find_targets(parent)
    local hasSwiftFiles = false

    for _, node in ipairs(doc.nodes) do
      if
        node.parent == parent
        and node.kind == "file"
        and node.path
        and vim.endswith(node.path, ".swift")
      then
        hasSwiftFiles = true

        local targets = get_file_targets(doc, node.path) or {}
        if #targets > 0 then
          return targets
        end
      end
    end

    return hasSwiftFiles and {} or nil
  end

  if group then
    local targets = find_targets(group)
    if not targets and group.parent ~= doc.root then
      targets = find_targets(group.parent)
    end

    if targets and #targets > 0 then
      return targets
    end
  end

  local topLevelDir = (relative_to(dir, doc.rootDir) or ""):match("^[^/]+")
  return vim.tbl_contains(get_targets(doc), topLevelDir) and { topLevelDir } or {}
end

----------------
---- UPDATES ---
----------------

---Returns the group for {dir}. Creates missing groups.
---@param project string
---@param dir string
---@return XcprojNode
local function ensure_group(project, dir)
  local doc = load(project)
  local missing = {}
  local existingDir = dir
  local group = find_group(doc, dir)

  while not group do
    if existingDir == "/" then
      fail(
        "The path is located outside the project directory: "
          .. dir
          .. "\nIf you are trying to add files to SPM packages, you may want to filter them out in the config using: project_manager.should_update_project."
      )
    end

    table.insert(missing, 1, basename(existingDir))
    existingDir = dirname(existingDir)
    group = find_group(doc, existingDir)
  end

  if #missing == 0 then
    return group
  end

  local parent = group.address
  for _, name in ipairs(missing) do
    local command = { "group", "add" }
    if parent ~= "" then
      vim.list_extend(command, { "--parent", parent })
    end

    run(doc.project, command, name)
    parent = parent .. "/" .. name
  end

  group = find_group(load(project), dir)
  if not group then
    fail("Could not create group: " .. dir)
  end

  ---@cast group XcprojNode
  return group
end

---Replaces paths of files in exceptions of the synchronized folder.
---Removes them if {newPath} is nil. Includes also nested files if {oldPath} is a directory.
---@param folder XcprojNode
---@param oldPath string relative to the folder
---@param newPath string|nil relative to the folder
---@return boolean # true if the document has been changed
local function replace_folder_exceptions(folder, oldPath, newPath)
  local changed = false

  local function update(path)
    local suffix = relative_to(path, oldPath)
    if not suffix then
      return path
    end

    changed = true
    return newPath and (suffix == "" and newPath or newPath .. "/" .. suffix)
  end

  for _, exception in ipairs(folder.item["membership-exceptions"] or {}) do
    for key, value in pairs(exception) do
      if type(value) == "table" then
        local result = {}

        -- Lists of paths (ex. `exclusions`) or dictionaries with paths as keys (ex. `attributes`).
        for itemKey, itemValue in pairs(value) do
          if type(itemKey) == "string" then
            local path = update(itemKey)
            if path then
              result[path] = itemValue
            end
          end
        end
        for _, itemValue in ipairs(value) do
          if type(itemValue) == "string" then
            itemValue = update(itemValue)
          end
          if itemValue ~= nil then
            table.insert(result, itemValue)
          end
        end

        exception[key] = result
      end
    end
  end

  remove_empty_exceptions(folder)
  return changed
end

---Updates references to project items, ex. `.xcconfig` files used by configurations.
---Xcode doesn't open projects with invalid references.
---@param doc XcprojDocument
---@param replace fun(address: string, relativePath: string|nil): string, string|nil
local function replace_references(doc, replace)
  local function visit(value)
    for key, child in pairs(value) do
      if referenceKeys[key] and type(child) == "string" then
        value[key] = replace(child)
      elseif key == "file" and type(child) == "table" and type(child.anchor) == "string" then
        child.anchor, child["relative-path"] = replace(child.anchor, child["relative-path"])
      elseif type(child) == "table" and key ~= "files" and key ~= "build-settings" then
        visit(child)
      end
    end
  end

  visit(doc.json)
end

---@param project string
---@param path string
local function delete_item(project, path)
  local doc = load(project)
  local node = find_node(doc, path)

  if node and node.kind == "file" then
    local command = { "group", "remove-file", "--force", "--group", group_address(node.parent) }
    run(doc.project, command, file_name(node))
  elseif node then
    run(doc.project, { "group", "remove", "--force" }, node.address)
  else
    local folder, relativePath = find_folder(doc, path)
    if not folder then
      fail("Item not found in the project: " .. path)
    elseif replace_folder_exceptions(folder, relativePath, nil) then
      save(doc)
    end
  end
end

---@param project string
---@param path string
---@param targets string[]
---@param guessTarget boolean
---@param createGroups boolean|nil
---@return string[]
local function add_file(project, path, targets, guessTarget, createGroups)
  local dir = dirname(path)
  local doc = load(project)

  if not find_folder(doc, path) and not find_node(doc, path) then
    if not createGroups and not find_group(doc, dir) then
      fail("Group not found in the project: " .. dir)
    end

    local group = ensure_group(project, dir)
    run(doc.project, { "group", "add-file", "--group", group_address(group) }, basename(path))
    doc = load(project)
  end

  if guessTarget then
    targets = find_folder(doc, path) and get_file_targets(doc, path) or guess_targets(doc, dir)

    if #targets == 0 then
      vim.notify("Could not guess any targets for the file: " .. path, vim.log.levels.WARN)
      return {}
    end
  end

  set_file_targets(project, path, targets)
  return targets
end

---Moves the item that is not stored in the project file,
---because it belongs to the synchronized folder.
---@param doc XcprojDocument
---@param oldPath string
---@param newPath string
---@param isGroup boolean
local function move_folder_item(doc, oldPath, newPath, isGroup)
  local oldFolder, oldRelativePath = find_folder(doc, oldPath)
  local newFolder, newRelativePath = find_folder(doc, newPath)

  if not oldFolder then
    fail("Item not found in the project: " .. oldPath)
    return
  end

  if oldFolder == newFolder then
    local exceptionsChanged = replace_folder_exceptions(oldFolder, oldRelativePath, newRelativePath)
    local referencesChanged = false

    replace_references(doc, function(address, relativePath)
      local suffix = address == oldFolder.address:sub(2)
        and relativePath
        and relative_to(relativePath, oldRelativePath)
      if not suffix then
        return address, relativePath
      end

      referencesChanged = true
      return address, suffix == "" and newRelativePath or newRelativePath .. "/" .. suffix
    end)

    if exceptionsChanged or referencesChanged then
      save(doc)
    end
    return
  end

  if isGroup and not newFolder then
    fail(
      "Moving a directory from the synchronized folder to a regular group is not supported.\n"
        .. "Please add files manually: "
        .. newPath
    )
  end

  local targets = get_folder_file_targets(doc, oldFolder, oldRelativePath)
  if replace_folder_exceptions(oldFolder, oldRelativePath, nil) then
    save(doc)
  end

  if not isGroup then
    add_file(doc.project, newPath, targets, false, true)
  end
end

---Updates paths of nested items that are located outside the moved group,
---so that they still point to the same location.
---@param doc XcprojDocument
---@param group XcprojNode
local function keep_external_paths(doc, group)
  for _, node in ipairs(doc.nodes) do
    local isNested = vim.startswith(node.address, group.address .. "/")
    local rawPath = node.item.path
    local isRelative = rawPath and not rawPath:match("^[/<]")

    if isNested and isRelative and node.path and not relative_to(node.path, group.path) then
      -- If its parent is also external, the path is still correct.
      if relative_to(node.parent.path, group.path) then
        local projectPath = relative_to(node.path, doc.rootDir)
        node.item.path = projectPath and "<PROJECT>/" .. projectPath or node.path
      end
    end
  end
end

---Moves or renames the file, group, or synchronized folder.
---@param project string
---@param oldPath string
---@param newPath string
---@param isGroup boolean
local function move_item(project, oldPath, newPath, isGroup)
  local doc = load(project)
  local node = find_node(doc, oldPath)

  if oldPath == newPath then
    return
  elseif not node then
    return move_folder_item(doc, oldPath, newPath, isGroup)
  elseif find_node(doc, newPath) then
    fail("Item already exists in the project: " .. newPath)
  elseif relative_to(newPath, oldPath) then
    fail("Item cannot be moved to its own subdirectory: " .. newPath)
  elseif find_folder(doc, newPath) then
    -- Synchronized folders include their content automatically.
    local targets = get_file_targets(doc, oldPath) or {}
    delete_item(project, oldPath)
    if node.kind == "file" then
      set_file_targets(project, newPath, targets)
    end
    return
  end

  local oldDir = dirname(oldPath)
  local newDir = dirname(newPath)
  local oldName = basename(oldPath)
  local newName = basename(newPath)

  if oldDir ~= newDir then
    ensure_group(project, newDir)
    doc = load(project)
    node = find_node(doc, oldPath)
  end

  ---@cast node XcprojNode
  local item = node.item
  local oldAddress = node.address:sub(2)
  local parent = node.parent

  if oldDir ~= newDir then
    parent = find_group(doc, newDir)
    ---@cast parent XcprojNode
    keep_external_paths(doc, node)

    local siblingsOwner = node.parent.item
    local siblingsKey = node.parent == doc.root and "files" or "children"
    siblingsOwner[siblingsKey] = util.filter(siblingsOwner[siblingsKey], function(child)
      return child ~= item
    end)

    local newSiblingsKey = parent == doc.root and "files" or "children"
    parent.item[newSiblingsKey] = parent.item[newSiblingsKey] or {}
    table.insert(parent.item[newSiblingsKey], item)
    item.path = newName
  else
    item.path = item.path:sub(1, -#oldName - 1) .. newName
  end

  if oldName ~= newName then
    item.name = nil

    -- The type was set for the old extension.
    if node.kind == "file" and oldName:match("%.[^.]+$") ~= newName:match("%.[^.]+$") then
      item.type = nil
    end
  end

  ---@cast parent XcprojNode
  local newAddress = (parent.address .. "/" .. (item.name or newName)):sub(2)
  replace_references(doc, function(address, relativePath)
    local suffix = relative_to(address, oldAddress)
    if suffix then
      address = suffix == "" and newAddress or newAddress .. "/" .. suffix
    end
    return address, relativePath
  end)

  save(doc)
end

----------------
----- API ------
----------------

---Checks if the selected Xcode provides the `xcodeproj` tool.
---
---`xcrun` falls back to `PATH`, where it could find the Ruby gem with the same name
---(installed with CocoaPods), so the tool must be located next to `xcodebuild`.
---@return boolean
function M.is_tool_available()
  if not isToolAvailable then
    local function find_dir(tool)
      local output = vim.fn.system({ "xcrun", "--find", tool })
      return vim.v.shell_error == 0 and dirname(vim.trim(output)) or nil
    end

    local toolDir = find_dir("xcodeproj")
    isToolAvailable = toolDir ~= nil and toolDir == find_dir("xcodebuild")
  end

  return isToolAvailable
end

function M.ensure_tool()
  local isAvailable = M.is_tool_available()

  if not isAvailable then
    notifications.send_error(
      "Your project uses the JSON format (project.xcproj), which requires `xcrun xcodeproj` tool.\n"
        .. "Please install the latest Xcode and select it using `xcode-select`."
    )
  end

  return isAvailable
end

function M.list_targets(project)
  return with_errors(function()
    return get_targets(load(project))
  end) or {}
end

function M.list_targets_for_file(project, filepath)
  return with_errors(function()
    return get_file_targets(load(project), normalize(filepath))
      or fail("File not found in the project: " .. filepath)
  end) or {}
end

function M.guess_targets_for_group(project, groupPath)
  return with_errors(function()
    return guess_targets(load(project), normalize(groupPath))
  end) or {}
end

function M.add_file(project, filepath, targets, guessTarget, createGroups)
  return with_errors(function()
    return add_file(project, normalize(filepath), targets, guessTarget, createGroups)
  end) or {}
end

function M.update_file_targets(project, filepath, targets)
  with_errors(function()
    set_file_targets(project, normalize(filepath), targets)
  end)
end

function M.delete_file(project, filepath)
  with_errors(function()
    delete_item(project, normalize(filepath))
  end)
end

function M.move_file(project, oldPath, newPath)
  with_errors(function()
    move_item(project, normalize(oldPath), normalize(newPath), false)
  end)
end

function M.add_group(project, path)
  with_errors(function()
    path = normalize(path)
    local doc = load(project)

    -- Synchronized folders include their content automatically.
    if find_folder(doc, path) then
      return
    elseif find_group(doc, path) then
      vim.notify("Group already exists in the project: " .. path, vim.log.levels.WARN)
      return
    end

    ensure_group(project, path)
  end)
end

function M.move_group(project, oldPath, newPath)
  with_errors(function()
    move_item(project, normalize(oldPath), normalize(newPath), true)
  end)
end

M.rename_file = M.move_file
M.rename_group = M.move_group
M.delete_group = M.delete_file

return M
