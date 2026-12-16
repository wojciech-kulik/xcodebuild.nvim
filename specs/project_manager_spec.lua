---@diagnostic disable: duplicate-set-field

local assert = require("luassert")
local background = require("xcodebuild.project.background")
local projectManager = require("xcodebuild.project.manager")
local util = require("xcodebuild.util")
local cwd = vim.fn.getcwd()
local pickerReceivedItems = nil
local pickerShown = false
local projectRoot = cwd .. "/specs/tmp/XcodebuildNvimApp/"

local busted = require("plenary.busted")
local before_each = busted.before_each
local after_each = busted.after_each
local it = busted.it
local describe = busted.describe

---Project manager that waits until the project is updated.
local manager = setmetatable({}, {
  __index = function(_, name)
    return function(...)
      local result = projectManager[name](...)
      assert(background.wait(10000), "The project has not been updated on time")
      return result
    end
  end,
})

---@param filepath string
local function setFilePath(filepath)
  vim.fn.expand = function(param)
    if string.find(param, ":h:h") then
      return vim.fn.fnamemodify(filepath, ":h:h")
    elseif string.find(param, ":h") then
      return vim.fn.fnamemodify(filepath, ":h")
    elseif string.find(param, ":p") then
      return vim.fn.fnamemodify(filepath, ":p")
    else
      return filepath
    end
  end
end

---@type "pbxproj"|"xcproj"
local format = "pbxproj"

---Content of the test project converted to the JSON format.
---@type string[]|nil
local convertedProject = nil

---@param groupName string
---@return boolean
local function isGroupInPbxproj(groupName)
  local lines = vim.fn.readfile(projectRoot .. "XcodebuildNvimApp.xcodeproj/project.pbxproj")
  local expectedLines = {
    "path = " .. groupName .. ";",
    'sourceTree = "<group>";',
  }

  for i = 1, #lines do
    if
      string.find(lines[i], expectedLines[1], 1, true)
      and string.find(lines[i + 1], expectedLines[2], 1, true)
    then
      return true
    end
  end

  return false
end

---@param groupName string
---@return boolean
local function isGroupInXcproj(groupName)
  local projectFile = projectRoot .. "XcodebuildNvimApp.xcodeproj/project.xcproj"
  local json = vim.json.decode(vim.fn.system({ "plutil", "-convert", "json", "-o", "-", projectFile }))

  local function hasGroup(items)
    for _, item in ipairs(items or {}) do
      if item.kind == "group" and item.path == groupName or hasGroup(item.children) then
        return true
      end
    end
    return false
  end

  return hasGroup(json.files)
end

---@param groupName string
---@param expectedResult boolean|nil
local function assertGroupInProject(groupName, expectedResult)
  local isInProject = format == "xcproj" and isGroupInXcproj or isGroupInPbxproj

  if expectedResult == nil then
    expectedResult = true
  end
  assert.are.equal(expectedResult, isInProject(groupName))
end

---@param filepath string
---@param targets string[]|nil
local function assertFileInProject(filepath, targets)
  setFilePath(filepath)
  manager.show_current_file_targets()
  assert.are.same(targets or { "XcodebuildNvimApp" }, pickerReceivedItems)
end

local function mock()
  require("xcodebuild.helpers").validate_project = function()
    return true
  end

  util.shell("rm -rf specs/tmp")
  util.shell("mkdir specs/tmp")
  util.shell("cp -r specs/test_project/XcodebuildNvimApp specs/tmp/")

  if format == "xcproj" then
    local xcodeproj = projectRoot .. "XcodebuildNvimApp.xcodeproj"

    if not convertedProject then
      vim.fn.system({ "xcodebuild", "-project", xcodeproj, "-convert-project", "xcproj" })
      convertedProject = vim.fn.readfile(xcodeproj .. "/project.xcproj", "b")
    end

    vim.fn.delete(xcodeproj .. "/project.pbxproj")
    vim.fn.writefile(convertedProject, xcodeproj .. "/project.xcproj", "b")
  end

  require("xcodebuild.project.config").settings.xcodeproj = projectRoot .. "XcodebuildNvimApp.xcodeproj"
  require("xcodebuild.core.config").options.logs.notify = function(_, _) end
  require("xcodebuild.core.config").options.project_manager.guess_target = true
  require("xcodebuild.ui.pickers").setup()

  local mockPicker = function(_, list, callback, _)
    pickerReceivedItems = list
    pickerShown = true

    if callback then
      callback({ list[1] })
      vim.bo.filetype = "TelescopePrompt"
      vim.api.nvim_exec_autocmds("BufWinLeave", {})
    end
  end

  require("xcodebuild.ui.pickers").show = mockPicker
  require("xcodebuild.ui.pickers").show_multiselect = mockPicker

  pickerShown = false
  pickerReceivedItems = {}

  local originalVimCmd = vim.cmd
  vim.cmd = function(cmd)
    if not vim.startswith(cmd, "b") and not vim.startswith(cmd, "e") then
      originalVimCmd(cmd)
    end
  end

  vim.notify = function(_, _) end
end

-------------------------------------------------------------------------
-------------------------------------------------------------------------

local function suite()
  before_each(function()
    mock()
  end)

  after_each(function()
    util.shell("rm -rf specs/tmp")
  end)

  ----------------
  --- TARGETS ----
  ----------------

  describe("get_project_targets", function()
    it("THEN returns all targets", function()
      local targets = manager.get_project_targets()
      assert.are.same(targets, {
        "EmptyTarget",
        "Helpers",
        "XcodebuildNvimApp",
        "XcodebuildNvimAppTests",
        "XcodebuildNvimAppUITests",
      })
    end)
  end)

  describe("update_current_file_targets", function()
    before_each(function()
      setFilePath(projectRoot .. "XcodebuildNvimApp/Modules/Main/MainViewModel.swift")
      require("xcodebuild.ui.pickers").show_multiselect = function(_, items, callback, _)
        pickerReceivedItems = items
        if callback then
          callback({ "XcodebuildNvimApp", "XcodebuildNvimAppTests" })
        end
      end
      manager.update_current_file_targets()
    end)

    it("THEN updates xcodeproj", function()
      assertFileInProject(
        projectRoot .. "XcodebuildNvimApp/Modules/Main/MainViewModel.swift",
        { "XcodebuildNvimApp", "XcodebuildNvimAppTests" }
      )
    end)
  end)

  describe("show_current_file_targets", function()
    before_each(function()
      setFilePath(projectRoot .. "XcodebuildNvimApp/Modules/Main/MainViewModel.swift")
      manager.show_current_file_targets()
    end)

    it("THEN shows current file targets", function()
      assert.are.same({ "XcodebuildNvimApp" }, pickerReceivedItems)
    end)
  end)

  describe("guess_target", function()
    describe("WHEN the group contains Swift files", function()
      local targets

      before_each(function()
        targets = manager.guess_target(projectRoot .. "XcodebuildNvimApp/Modules/Main")
      end)

      it("THEN returns a target", function()
        assert.are_same({ "XcodebuildNvimApp" }, targets)
      end)
    end)

    describe("WHEN the group does not contain Swift files", function()
      local targets

      before_each(function()
        setFilePath(projectRoot .. "XcodebuildNvimApp/Modules/Main/ContentView.swift")
        manager.add_file_to_targets(
          projectRoot .. "XcodebuildNvimApp/Modules/Main/ContentView.swift",
          { "XcodebuildNvimApp", "XcodebuildNvimAppTests" }
        )
      end)

      describe("WHEN the first path component does not match any target", function()
        before_each(function()
          manager.add_group(projectRoot .. "XcodebuildNvimAppNEW/Modules/Main/SomeNewGroup/SomeNewGroup2")
          targets = manager.guess_target(
            projectRoot .. "XcodebuildNvimAppNEW/Modules/Main/SomeNewGroup/SomeNewGroup2"
          )
        end)

        it("THEN returns empty list", function()
          assert.are_same(0, #targets)
        end)
      end)

      describe("WHEN the first path component matches a target", function()
        before_each(function()
          manager.add_group(projectRoot .. "XcodebuildNvimApp/Modules/Main/SomeNewGroup/SomeNewGroup2")
          targets =
            manager.guess_target(projectRoot .. "XcodebuildNvimApp/Modules/Main/SomeNewGroup/SomeNewGroup2")
        end)

        it("THEN returns target based on the first relative path component", function()
          assert.are_same({ "XcodebuildNvimApp" }, targets)
        end)
      end)
    end)

    describe("WHEN the group does not contain Swift files", function()
      local targets

      before_each(function()
        setFilePath(projectRoot .. "XcodebuildNvimApp/XcodebuildNvimApp.swift")
        manager.add_file_to_targets(
          projectRoot .. "XcodebuildNvimApp/XcodebuildNvimApp.swift",
          { "XcodebuildNvimApp", "XcodebuildNvimAppTests" }
        )
        targets = manager.guess_target(projectRoot .. "XcodebuildNvimApp/Preview Content")
      end)

      it("THEN returns targets for a file from the parent group", function()
        assert.are_same({ "XcodebuildNvimApp", "XcodebuildNvimAppTests" }, targets)
      end)
    end)

    describe("WHEN the group is target root without Swift files", function()
      local targets

      before_each(function()
        targets = manager.guess_target(projectRoot .. "Helpers")
      end)

      it("THEN returns target for a file in a nested group", function()
        assert.are_same({ "Helpers" }, targets)
      end)
    end)

    describe("WHEN the group is project root", function()
      local targets

      before_each(function()
        targets = manager.guess_target(projectRoot)
      end)

      it("THEN returns empty list", function()
        assert.are_equal(0, #targets)
      end)
    end)

    describe("WHEN the target has no Swift files", function()
      local targets

      before_each(function()
        targets = manager.guess_target(projectRoot .. "EmptyTarget")
      end)

      it("THEN returns target based on folder name", function()
        assert.are_same({ "EmptyTarget" }, targets)
      end)
    end)
  end)

  ----------------
  ----- FILES ----
  ----------------

  -- New file operations with guessing target

  describe("add_file", function()
    describe("WHEN guessing target is enabled", function()
      describe("AND group does not exist", function()
        local newFilePath = projectRoot .. "Helpers/Modules/NewModule/new_file2.swift"
        local callbackCalled = false

        before_each(function()
          manager.add_file(newFilePath, function()
            callbackCalled = true
          end, { createGroups = true })
        end)

        it("THEN the target is correctly guessed and added", function()
          assert.is_false(pickerShown)
          assert.is_true(callbackCalled)
          assertFileInProject(newFilePath, { "Helpers" })
          assertGroupInProject("NewModule")
        end)
      end)

      describe("AND guessing is not possible", function()
        local newFilePath = projectRoot .. "XYZ/NewModule/new_file2.swift"
        local callbackCalled = false

        before_each(function()
          manager.add_file(newFilePath, function()
            callbackCalled = true
          end, { createGroups = true })
        end)

        it("THEN the target is set based on picker selection", function()
          assert.is_true(callbackCalled)
          assert.is_true(pickerShown)
          assert.are_same({
            "EmptyTarget",
            "Helpers",
            "XcodebuildNvimApp",
            "XcodebuildNvimAppTests",
            "XcodebuildNvimAppUITests",
          }, pickerReceivedItems)
          assertFileInProject(newFilePath, { "EmptyTarget" })
          assertGroupInProject("NewModule")
        end)
      end)
    end)

    describe("WHEN only one target is returned", function()
      local newFilePath = projectRoot .. "Helpers/NewModule/new_file2.swift"
      local callbackCalled = false
      local originalShell = util.shell

      before_each(function()
        local counter = 0
        local output = {
          "0.9.3",
          "",
          "Helpers",
        }

        if format == "xcproj" then
          local xcproj = require("xcodebuild.project.formats.xcproj")
          local originalListTargets = xcproj.list_targets
          local originalAddFile = xcproj.add_file
          xcproj.list_targets = function()
            xcproj.list_targets = originalListTargets
            return { "Helpers" }
          end
          xcproj.add_file = function()
            xcproj.add_file = originalAddFile
            return {}
          end
          manager.add_file(newFilePath, function()
            callbackCalled = true
          end, { createGroups = true })
          return
        end

        util.shell = function(...)
          counter = counter + 1
          if counter <= 3 then
            return { output[counter] or "" }
          elseif counter == 4 then
            util.shell = originalShell
            return originalShell(...)
          end
        end
        manager.add_file(newFilePath, function()
          callbackCalled = true
        end, { createGroups = true })
      end)

      it("THEN the target is set automatically", function()
        assert.is_false(pickerShown)
        assert.is_true(callbackCalled)
        assertFileInProject(newFilePath, { "Helpers" })
        assertGroupInProject("NewModule")
      end)
    end)

    describe("WHEN guessing target is disabled", function()
      local newFilePath = projectRoot .. "Helpers/Modules/NewModule/new_file2.swift"
      local callbackCalled = false

      before_each(function()
        require("xcodebuild.core.config").options.project_manager.guess_target = false
        setFilePath(newFilePath)
        manager.add_file(newFilePath, function()
          callbackCalled = true
        end, { createGroups = true })
      end)

      it("THEN the target is set based on picker selection", function()
        assert.is_true(pickerShown)
        assert.is_true(callbackCalled)
        assert.are_same({
          "EmptyTarget",
          "Helpers",
          "XcodebuildNvimApp",
          "XcodebuildNvimAppTests",
          "XcodebuildNvimAppUITests",
        }, pickerReceivedItems)
        assertFileInProject(newFilePath, { "EmptyTarget" })
        assertGroupInProject("NewModule")
      end)
    end)
  end)

  -- New file operations without guessing target

  describe("WHEN file does not exist", function()
    local newFilePath = projectRoot .. "XcodebuildNvimApp/Modules/NewModule/new_file.swift"

    describe("add_file_to_targets", function()
      before_each(function()
        setFilePath(newFilePath)
        manager.add_current_group()
        manager.add_file_to_targets(newFilePath, { "XcodebuildNvimApp", "XcodebuildNvimAppTests", "Helpers" })
      end)

      it("THEN adds file to targets", function()
        assertFileInProject(newFilePath, { "Helpers", "XcodebuildNvimApp", "XcodebuildNvimAppTests" })
      end)
    end)

    describe("create_new_file", function()
      before_each(function()
        vim.fn.input = function(_, _)
          return "new_file.swift"
        end

        local newFileGroupPath = vim.fn.fnamemodify(newFilePath, ":h")
        util.shell("mkdir -p '" .. newFileGroupPath .. "'")
        manager.create_new_file()
      end)

      it("THEN creates a new file on disk", function()
        assert.is_true(util.file_exists(newFilePath))
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(newFilePath)
      end)
    end)

    describe("add_file", function()
      before_each(function()
        manager.add_file(newFilePath, nil, { createGroups = true })
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(newFilePath)
      end)
    end)

    describe("add_file with nested dirs", function()
      local nestedFilePath = projectRoot .. "XcodebuildNvimApp/SomeDir/Nested/NewModule/File.swift"
      before_each(function()
        manager.add_file(nestedFilePath, nil, { createGroups = true })
      end)

      it("THEN creates intermediate groups", function()
        assertGroupInProject("SomeDir")
        assertGroupInProject("Nested")
        assertGroupInProject("NewModule")
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(nestedFilePath)
      end)
    end)

    describe("add_current_file", function()
      before_each(function()
        setFilePath(newFilePath)
        manager.add_current_file()
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(newFilePath)
      end)
    end)
  end)

  -- Existing file operations

  describe("WHEN file exists in project", function()
    local filepath = projectRoot .. "XcodebuildNvimApp/Modules/Main/MainViewModel.swift"

    describe("move_or_rename_file", function()
      local movedGroupPath = projectRoot .. "XcodebuildNvimApp/Modules/MovedModule"
      local movedFilePath = projectRoot .. "XcodebuildNvimApp/Modules/MovedModule/moved_file.swift"

      before_each(function()
        manager.add_file_to_targets(filepath, { "XcodebuildNvimApp", "Helpers" })
        manager.add_group(movedGroupPath)
        manager.move_or_rename_file(filepath, movedFilePath)
      end)

      it("THEN updates xcodeproj and keeps original targets", function()
        assertFileInProject(movedFilePath, { "Helpers", "XcodebuildNvimApp" })
      end)
    end)

    describe("rename_file", function()
      local changedFilePath = vim.fn.fnamemodify(filepath, ":h") .. "/HomeViewModel_changed.swift"

      before_each(function()
        manager.add_file_to_targets(filepath, { "Helpers", "XcodebuildNvimApp" })
        manager.rename_file(filepath, changedFilePath)
      end)

      it("THEN updates xcodeproj and keeps original targets", function()
        assertFileInProject(changedFilePath, { "Helpers", "XcodebuildNvimApp" })
      end)
    end)

    describe("rename_current_file", function()
      local changedFilePath = vim.fn.fnamemodify(filepath, ":h") .. "/HomeViewModel_changed.swift"

      before_each(function()
        vim.fn.input = function(_, _)
          return "HomeViewModel_changed.swift"
        end
        setFilePath(filepath)
        manager.add_file_to_targets(filepath, { "Helpers", "XcodebuildNvimApp" })
        manager.rename_current_file()
      end)

      it("THEN moves file on disk", function()
        assert.is_true(util.file_exists(changedFilePath))
        assert.is_false(util.file_exists(filepath))
      end)

      it("THEN updates xcodeproj and keeps original targets", function()
        assertFileInProject(changedFilePath, { "Helpers", "XcodebuildNvimApp" })
      end)
    end)

    describe("delete_file", function()
      before_each(function()
        manager.delete_file(filepath)
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(filepath, {})
      end)
    end)

    describe("delete_current_file", function()
      before_each(function()
        vim.fn.input = function(_, _)
          return "y"
        end
        setFilePath(filepath)
        manager.delete_current_file()
      end)

      it("THEN deletes file from disk", function()
        assert.is_false(util.file_exists(filepath))
      end)

      it("THEN updates xcodeproj", function()
        assertFileInProject(filepath, {})
      end)
    end)
  end)

  ----------------
  ---- GROUPS ----
  ----------------

  -- New group operations

  describe("WHEN group does not exist", function()
    local newGroupPath = projectRoot .. "XcodebuildNvimApp/Modules/NewModule"

    describe("create_new_group", function()
      before_each(function()
        vim.fn.input = function(_, _)
          return "NewModule"
        end
        setFilePath(projectRoot .. "XcodebuildNvimApp/Modules/something.swift")
        manager.create_new_group()
      end)

      it("THEN creates a new group on disk", function()
        assert.is_true(util.dir_exists(newGroupPath))
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("NewModule")
      end)
    end)

    describe("add_group", function()
      before_each(function()
        manager.add_group(newGroupPath)
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("NewModule")
      end)
    end)
  end)

  -- Existing group operations

  describe("WHEN group exists", function()
    local groupPath = projectRoot .. "XcodebuildNvimApp/Modules/Main"

    describe("rename_current_group", function()
      local changedGroupPath = projectRoot .. "XcodebuildNvimApp/Modules/MainChanged"

      before_each(function()
        vim.fn.input = function(_, _)
          return "MainChanged"
        end
        setFilePath(groupPath .. "/something.swift")
        manager.rename_current_group()
      end)

      it("THEN renames group on disk", function()
        assert.is_true(util.dir_exists(changedGroupPath))
        assert.is_false(util.dir_exists(groupPath))
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("MainChanged")
        assertGroupInProject("Main", false)
      end)
    end)

    describe("move_or_rename_group WHEN path is not changed", function()
      local changedGroupPath = projectRoot .. "XcodebuildNvimApp/Modules/MainChanged"

      before_each(function()
        manager.move_or_rename_group(groupPath, changedGroupPath)
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("MainChanged")
        assertGroupInProject("Main", false)
      end)
    end)

    describe("move_or_rename_group WHEN path is changed", function()
      local changedGroupPath = projectRoot .. "XcodebuildNvimApp/NewPath/Modules/MainChanged"

      before_each(function()
        manager.add_group(vim.fn.fnamemodify(changedGroupPath, ":h"))
        manager.move_or_rename_group(groupPath, changedGroupPath)
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("NewPath")
        assertGroupInProject("Modules")
        assertGroupInProject("MainChanged")
      end)
    end)

    describe("delete_group", function()
      before_each(function()
        manager.delete_group(groupPath)
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("Main", false)
      end)
    end)

    describe("delete_current_group", function()
      before_each(function()
        vim.fn.input = function(_, _)
          return "y"
        end
        setFilePath(groupPath .. "/something.swift")
        manager.delete_current_group()
      end)

      it("THEN deletes group from disk", function()
        assert.is_false(util.dir_exists(groupPath))
      end)

      it("THEN updates xcodeproj", function()
        assertGroupInProject("Main", false)
      end)
    end)
  end)
end

describe("ensure", function()
  before_each(function()
    format = "pbxproj"
  end)

  suite()
end)

-- JSON format is supported only by the latest Xcode.
if require("xcodebuild.project.formats.xcproj").is_tool_available() then
  describe("ensure xcproj", function()
    before_each(function()
      format = "xcproj"
    end)

    suite()
  end)
else
  print("Skipping xcproj tests: `xcrun xcodeproj` is not available")
end
