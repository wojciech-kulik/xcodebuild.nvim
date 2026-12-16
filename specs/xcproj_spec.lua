---@diagnostic disable: duplicate-set-field

local assert = require("luassert")
local busted = require("plenary.busted")
local before_each = busted.before_each
local after_each = busted.after_each
local it = busted.it
local describe = busted.describe

local formats = require("xcodebuild.project.formats")
local background = require("xcodebuild.project.background")
local projectManager = require("xcodebuild.project.manager")
local xcproj = require("xcodebuild.project.formats.xcproj")

local cwd = vim.fn.getcwd()
local root
local project
local notifications
local originalNotify = vim.notify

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

-- JSON5 on purpose: comments, trailing commas, and unquoted keys.
local demoProject = [[
// comment
{
  "default-configuration": "Release",
  "configurations": [
    { "name": "Debug", "file": "Config/Debug.xcconfig" },
    { "name": "Release", "file": { "anchor": "Sync", "relative-path": "Configs/Release.xcconfig" } },
  ],
  "localizations": { "development": "en", "supported": [ "Base" ] },
  files: [
    {
      "kind": "folder",
      "path": "Sync",
      "target-membership": [ "App" ],
      "membership-exceptions": [
        { "target": "App", "exclusions": [ "Nested/Excluded.swift" ] },
        { "target": "Kit", "inclusions": [ "Nested/Shared.swift" ] },
      ],
    },
    {
      "kind": "group",
      "path": "Sources",
      "children": [
        { "path": "Main.swift", "target-membership": [ "App/compile-sources" ] },
        { "path": "../External/Away.swift", "target-membership": [ "App/compile-sources" ] },
        { "path": "Api.h", "target-membership": [ { "build-phase": "Kit/headers", "header-role": "public" } ] },
        { "kind": "variant-group", "name": "Texts.strings", "target-membership": [ "App/resources" ], "children": [ { "path": "en.lproj/Texts.strings" } ] },
      ],
    },
    { "kind": "group", "path": "Config", "children": [ { "path": "Debug.xcconfig" } ] },
    { "kind": "group", "path": "Empty" },
    {
      "kind": "group",
      "path": "Build",
      "children": [
        {
          "kind": "group",
          "name": "Products",
          "children": [ { "path": "<PRODUCTS>/App.app", "id": "16A6460830D3111900C47627", "type": "wrapper.application", "index": false } ],
        },
      ],
    },
    { "kind": "group", "name": "Virtual", "children": [ { "kind": "group", "path": "Other" , "name": "Custom Name" } ] },
  ],
  "products-group": "Build/Products",
  "targets": [
    { "name": "App", "id": "16A6460730D3111900C47627", "product": "Build/Products/App.app", "product-type": "application", "build-phases": [ "compile-sources", "resources" ] },
    { "name": "Kit", "id": "16B834E130D3111900907B66", "product-type": "framework", "build-phases": [ "headers", "compile-sources" ] },
    { "name": "Lint", "id": "16BB71B330D311BA002A4547", "kind": "aggregate" },
  ],
}
]]

local function projectFile()
  return project .. "/project.xcproj"
end

local function readJson()
  local output = vim.fn.system({ "plutil", "-convert", "json", "-o", "-", projectFile() })
  assert.are.equal(0, vim.v.shell_error)
  return vim.json.decode(output)
end

---@param address string[]
---@param items table[]|nil
local function findItem(address, items)
  items = items or readJson().files

  for _, item in ipairs(items) do
    if (item.name or item.path) == address[1] then
      if #address == 1 then
        return item
      end
      return findItem(vim.list_slice(address, 2), item.children or {})
    end
  end
end

local function assertNoErrors()
  assert.are.same({}, notifications)

  -- Xcode must be able to open the updated project.
  local output = vim.fn.system({ "xcrun", "xcodeproj", "target", "list", "--project", project })
  assert.are.equal(0, vim.v.shell_error, output)
end

local function setUp()
  root = vim.fn.tempname()
  notifications = {}
  vim.fn.mkdir(root, "p")
  root = vim.uv.fs_realpath(root)
  vim.notify = function(message)
    table.insert(notifications, message)
  end
end

local function suite()
  before_each(function()
    setUp()
    project = root .. "/Demo App.xcodeproj"
    vim.fn.mkdir(project, "p")
    vim.fn.writefile(vim.split(demoProject, "\n"), projectFile())
  end)

  after_each(function()
    vim.notify = originalNotify
    vim.fn.delete(root, "rf")
  end)

  describe("targets", function()
    it("lists only native targets", function()
      assert.are.same({ "App", "Kit" }, xcproj.list_targets(project))
    end)

    it("includes header and localized files", function()
      assert.are.same({ "Kit" }, xcproj.list_targets_for_file(project, root .. "/Sources/Api.h"))
      assert.are.same(
        { "App" },
        xcproj.list_targets_for_file(project, root .. "/Sources/en.lproj/Texts.strings")
      )
    end)

    it("resolves paths outside the group", function()
      assert.are.same({ "App" }, xcproj.list_targets_for_file(project, root .. "/External/Away.swift"))
    end)

    it("reports unknown files", function()
      assert.are.same({}, xcproj.list_targets_for_file(project, root .. "/Sources/Nope.swift"))
      assert.are.equal(1, #notifications)
    end)

    it("updates localized files", function()
      xcproj.update_file_targets(project, root .. "/Sources/en.lproj/Texts.strings", { "Kit" })

      assertNoErrors()
      assert.are.same({ "Kit/resources" }, findItem({ "Sources", "Texts.strings" })["target-membership"])
    end)

    it("uses headers phase only if it is available", function()
      xcproj.add_file(project, root .. "/Sources/New.h", { "App", "Kit" }, false, false)

      assertNoErrors()
      local membership = findItem({ "Sources", "New.h" })["target-membership"]
      table.sort(membership)
      assert.are.same({ "App/compile-sources", "Kit/headers" }, membership)
    end)

    it("does not change the project if the target does not exist", function()
      local before = vim.fn.readfile(projectFile())
      xcproj.update_file_targets(project, root .. "/Sources/Main.swift", { "Nope" })

      assert.are.equal(1, #notifications)
      assert.are.same(before, vim.fn.readfile(projectFile()))
    end)
  end)

  describe("synchronized folders", function()
    it("lists targets including exceptions", function()
      local function targets(path)
        return xcproj.list_targets_for_file(project, root .. "/Sync/" .. path)
      end

      assert.are.same({ "App" }, targets("Any/File.swift"))
      assert.are.same({}, targets("Nested/Excluded.swift"))
      assert.are.same({ "App", "Kit" }, targets("Nested/Shared.swift"))
    end)

    it("does not modify the project when a file or group is added", function()
      local before = vim.fn.readfile(projectFile())
      local targets = xcproj.add_file(project, root .. "/Sync/New/File.swift", {}, true, true)
      xcproj.add_group(project, root .. "/Sync/New")

      assert.are.same({ "App" }, targets)
      assert.are.same({}, notifications)
      assert.are.same(before, vim.fn.readfile(projectFile()))
    end)

    it("updates targets of nested files", function()
      local path = root .. "/Sync/Nested/File.swift"
      xcproj.update_file_targets(project, path, { "Kit" })
      assertNoErrors()
      assert.are.same({ "Kit" }, xcproj.list_targets_for_file(project, path))

      xcproj.update_file_targets(project, path, { "App" })
      assertNoErrors()
      assert.are.same({ "App" }, xcproj.list_targets_for_file(project, path))
      assert.are.same({
        { target = "App", exclusions = { "Nested/Excluded.swift" } },
        { target = "Kit", inclusions = { "Nested/Shared.swift" } },
      }, findItem({ "Sync" })["membership-exceptions"])
    end)

    it("updates exceptions and references when a directory is renamed", function()
      xcproj.rename_group(project, root .. "/Sync/Nested", root .. "/Sync/Renamed")
      xcproj.rename_group(project, root .. "/Sync/Configs", root .. "/Sync/Settings")

      assertNoErrors()
      assert.are.same({
        { target = "App", exclusions = { "Renamed/Excluded.swift" } },
        { target = "Kit", inclusions = { "Renamed/Shared.swift" } },
      }, findItem({ "Sync" })["membership-exceptions"])
      assert.are.same(
        { anchor = "Sync", ["relative-path"] = "Settings/Release.xcconfig" },
        readJson().configurations[2].file
      )
    end)

    it("removes exceptions when a directory is deleted", function()
      xcproj.delete_group(project, root .. "/Sync/Nested")

      assertNoErrors()
      assert.is_nil(findItem({ "Sync" })["membership-exceptions"])
    end)

    it("updates references when the folder is renamed", function()
      xcproj.rename_group(project, root .. "/Sync", root .. "/Synced")

      assertNoErrors()
      assert.are.equal("Synced", readJson().configurations[2].file.anchor)
      assert.are.same({}, xcproj.list_targets_for_file(project, root .. "/Synced/Nested/Excluded.swift"))
    end)

    it("keeps targets when a file is moved from and to the folder", function()
      xcproj.move_file(project, root .. "/Sources/Api.h", root .. "/Sync/Api.h")
      assertNoErrors()
      assert.is_nil(findItem({ "Sources", "Api.h" }))
      assert.are.same({ "Kit" }, xcproj.list_targets_for_file(project, root .. "/Sync/Api.h"))

      xcproj.move_file(project, root .. "/Sync/Api.h", root .. "/Sources/Api.h")
      assertNoErrors()
      assert.are.same({ "Kit/headers" }, findItem({ "Sources", "Api.h" })["target-membership"])
    end)
  end)

  describe("moving items", function()
    it("updates references to the moved file", function()
      xcproj.move_file(project, root .. "/Config/Debug.xcconfig", root .. "/New/Dir/Dev.xcconfig")

      assertNoErrors()
      assert.are.equal("New/Dir/Dev.xcconfig", readJson().configurations[1].file)
      assert.is_nil(findItem({ "Config", "Debug.xcconfig" }))
    end)

    it("updates references to files in the renamed group", function()
      xcproj.rename_group(project, root .. "/Config", root .. "/Settings")

      assertNoErrors()
      assert.are.equal("Settings/Debug.xcconfig", readJson().configurations[1].file)
    end)

    it("updates references to products", function()
      xcproj.rename_group(project, root .. "/Build", root .. "/Output")

      assertNoErrors()
      assert.are.equal("Output/Products", readJson()["products-group"])
      assert.are.equal("Output/Products/App.app", readJson().targets[1].product)
    end)

    it("preserves file attributes", function()
      xcproj.move_file(project, root .. "/Sources/Api.h", root .. "/Empty/PublicApi.h")

      assertNoErrors()
      assert.are.same(
        { { ["build-phase"] = "Kit/headers", ["header-role"] = "public" } },
        findItem({ "Empty", "PublicApi.h" })["target-membership"]
      )
    end)

    it("preserves location of files from outside the moved group", function()
      xcproj.move_group(project, root .. "/Sources", root .. "/Very/Nested/Sources")

      assertNoErrors()
      assert.are.same({ "App" }, xcproj.list_targets_for_file(project, root .. "/External/Away.swift"))
      assert.are.same(
        { "App" },
        xcproj.list_targets_for_file(project, root .. "/Very/Nested/Sources/Main.swift")
      )
    end)

    it("supports groups with a custom name", function()
      xcproj.add_file(project, root .. "/Other/File.swift", { "App" }, false, false)
      xcproj.rename_group(project, root .. "/Other", root .. "/Renamed")

      assertNoErrors()
      assert.is_not_nil(findItem({ "Virtual", "Renamed", "File.swift" }))
    end)

    it("moves items to the project root", function()
      xcproj.move_file(project, root .. "/Sources/Main.swift", root .. "/Main.swift")

      assertNoErrors()
      assert.are.same({ "App/compile-sources" }, findItem({ "Main.swift" })["target-membership"])
    end)

    it("does not overwrite existing items", function()
      local before = vim.fn.readfile(projectFile())
      xcproj.move_file(project, root .. "/Sources/Main.swift", root .. "/Sources/Api.h")
      xcproj.move_group(project, root .. "/Sources", root .. "/Sources/Nested")

      assert.are.equal(2, #notifications)
      assert.are.same(before, vim.fn.readfile(projectFile()))
    end)
  end)

  describe("errors", function()
    it("does not change the project if Xcode rejects it", function()
      local invalid = demoProject:gsub("Config/Debug.xcconfig", "Nope/Debug.xcconfig")
      vim.fn.writefile(vim.split(invalid, "\n"), projectFile())
      local before = vim.fn.readfile(projectFile())

      xcproj.rename_file(project, root .. "/Sources/Main.swift", root .. "/Sources/Renamed.swift")

      assert.are.equal(1, #notifications)
      assert.is_not_nil(notifications[1]:find("Nope/Debug.xcconfig", 1, true))
      assert.are.same(before, vim.fn.readfile(projectFile()))
    end)

    it("reports files outside the project", function()
      xcproj.add_file(project, "/Elsewhere/File.swift", { "App" }, false, true)
      assert.are.equal(1, #notifications)
    end)
  end)
end

---@return string[] # content of the project file
local function setUpSampleProject()
  setUp()
  project = root .. "/JsonApp.xcodeproj"
  vim.fn.mkdir(project, "p")

  local content = vim.fn.readfile(cwd .. "/specs/test_project/JsonApp/JsonApp.xcodeproj/project.xcproj", "b")
  vim.fn.writefile(content, projectFile(), "b")
  return content
end

local function sampleSuite()
  local original

  before_each(function()
    original = setUpSampleProject()
  end)

  after_each(function()
    vim.notify = originalNotify
    vim.fn.delete(root, "rf")
  end)

  it("changes only affected lines", function()
    local group = root .. "/JsonApp/Application"
    xcproj.rename_group(project, group, root .. "/JsonApp/Renamed")

    local updated = vim.fn.readfile(projectFile(), "b")
    local changes = 0
    assert.are.equal(#original, #updated)
    for i, line in ipairs(original) do
      changes = changes + (line ~= updated[i] and 1 or 0)
    end
    assert.are.equal(1, changes)
    assertNoErrors()
  end)

  it("moves Core Data models and keeps their versions", function()
    local model = findItem({ "JsonApp", "Models", "Database.xcdatamodeld" })
    local newPath = root .. "/JsonApp/Storage/Database.xcdatamodeld"
    xcproj.move_group(project, root .. "/JsonApp/Models/Database.xcdatamodeld", newPath)

    assertNoErrors()
    assert.is_nil(findItem({ "JsonApp", "Models", "Database.xcdatamodeld" }))
    assert.are.same(model, findItem({ "JsonApp", "Storage", "Database.xcdatamodeld" }))
    assert.are.same({ "JsonApp" }, xcproj.list_targets_for_file(project, newPath))
  end)

  it("restores the original content after reverting changes", function()
    local group = root .. "/JsonApp/NewGroup"
    xcproj.add_file(project, group .. "/New+File.swift", { "JsonApp", "JsonAppTests" }, false, true)
    assert.are.same(
      { "JsonApp", "JsonAppTests" },
      xcproj.list_targets_for_file(project, group .. "/New+File.swift")
    )

    xcproj.delete_group(project, group)
    assertNoErrors()
    assert.are.same(original, vim.fn.readfile(projectFile(), "b"))
  end)
end

---Runs the same scenarios as `project_manager_spec.lua`, but using the native JSON project.
local function managerSuite()
  local helpers = require("xcodebuild.helpers")
  local pickers = require("xcodebuild.ui.pickers")
  local options = require("xcodebuild.core.config").options
  local settings = require("xcodebuild.project.config").settings

  local allTargets = { "JsonApp", "JsonAppHelper", "JsonAppKit", "JsonAppTests" }
  local original = {
    validate_project = helpers.validate_project,
    show = pickers.show,
    show_multiselect = pickers.show_multiselect,
    notify = options.logs.notify,
    guess_target = options.project_manager.guess_target,
    xcodeproj = settings.xcodeproj,
    input = vim.fn.input,
  }

  ---Lists presented by pickers.
  local pickerItems
  ---Targets selected in the picker. The first one by default.
  local selectedTargets

  local home = "/JsonApp/Features/Home"
  local homeView = home .. "/HomeView.swift"

  ---Creates and opens the file.
  local function open(path)
    vim.fn.mkdir(vim.fn.fnamemodify(root .. path, ":h"), "p")
    vim.fn.writefile({ "// " .. path }, root .. path)
    vim.cmd("silent edit " .. vim.fn.fnameescape(root .. path))
  end

  local function answer(text)
    vim.fn.input = function()
      return text
    end
  end

  local function exists(path)
    return vim.uv.fs_stat(root .. path) ~= nil
  end

  local function currentFile()
    return vim.fn.expand("%:p"):sub(#root + 1)
  end

  local function membership(...)
    local item = findItem({ ... })
    assert.is_not_nil(item)
    local result = vim.deepcopy(item["target-membership"] or {})
    table.sort(result)
    return result
  end

  local function readProject()
    return vim.fn.readfile(projectFile(), "b")
  end

  before_each(function()
    setUpSampleProject()
    pickerItems = {}
    selectedTargets = nil

    helpers.validate_project = function()
      return true
    end
    settings.xcodeproj = project
    options.logs.notify = function() end
    options.project_manager.guess_target = true

    pickers.show = function(_, items)
      table.insert(pickerItems, items)
    end
    pickers.show_multiselect = function(_, items, callback)
      table.insert(pickerItems, items)
      callback(selectedTargets or { items[1] })
      vim.bo.filetype = "TelescopePrompt"
      vim.api.nvim_exec_autocmds("BufWinLeave", {})
    end
  end)

  after_each(function()
    vim.cmd("silent! %bwipeout!")
    helpers.validate_project = original.validate_project
    pickers.show = original.show
    pickers.show_multiselect = original.show_multiselect
    options.logs.notify = original.notify
    options.project_manager.guess_target = original.guess_target
    settings.xcodeproj = original.xcodeproj
    vim.fn.input = original.input
    vim.notify = originalNotify
    vim.fn.delete(root, "rf")
  end)

  describe("targets", function()
    it("returns all project targets", function()
      assert.are.same(allTargets, manager.get_project_targets())
    end)

    it("shows targets of the current file", function()
      open("/JsonApp/Application/Constants.swift")
      manager.show_current_file_targets()

      assert.are.same({ { "JsonApp", "JsonAppHelper" } }, pickerItems)
    end)

    it("updates targets of the current file", function()
      open(homeView)
      selectedTargets = { "JsonAppHelper", "JsonAppTests" }
      manager.update_current_file_targets()

      assertNoErrors()
      assert.are.same({ allTargets }, pickerItems)
      assert.are.same(
        { "JsonAppHelper/compile-sources", "JsonAppTests/compile-sources" },
        membership("JsonApp", "Features", "Home", "HomeView.swift")
      )
    end)

    it("updates targets of the current file in the synchronized folder", function()
      open("/JsonAppKit/Nested/Shared.swift")
      selectedTargets = { "JsonApp", "JsonAppKit" }
      manager.update_current_file_targets()

      assertNoErrors()
      assert.are.same({ "JsonApp", "JsonAppKit" }, manager.get_current_file_targets())
    end)
  end)

  describe("guess_target", function()
    local function guess(path)
      return manager.guess_target(root .. path)
    end

    it("uses Swift files from the group", function()
      assert.are.same({ "JsonApp" }, guess(home))
      assert.are.same({ "JsonAppTests" }, guess("/JsonAppTests/Mocks"))
    end)

    it("uses Swift files from the parent group", function()
      manager.add_group(root .. home .. "/Empty")
      manager.add_file_to_targets(root .. homeView, { "JsonAppHelper", "JsonAppTests" })
      manager.delete_file(root .. home .. "/HomeViewModel.swift")

      assertNoErrors()
      assert.are.same({ "JsonAppHelper", "JsonAppTests" }, guess(home .. "/Empty"))
    end)

    it("uses the top-level directory if there are no Swift files", function()
      assert.are.same({ "JsonApp" }, guess("/JsonApp/Resources"))

      manager.delete_file(root .. "/JsonAppHelper/main.swift")
      assertNoErrors()
      assert.are.same({ "JsonAppHelper" }, guess("/JsonAppHelper"))
    end)

    it("uses targets of the synchronized folder", function()
      assert.are.same({ "JsonAppKit" }, guess("/JsonAppKit"))
      assert.are.same({ "JsonAppKit" }, guess("/JsonAppKit/Some/Nested"))
    end)

    it("returns empty list if the top-level directory does not match any target", function()
      manager.add_group(root .. "/Other/Nested/Deep")

      assertNoErrors()
      assert.are.same({}, guess("/Other/Nested/Deep"))
      assert.are.same({}, guess("/Configs"))
    end)

    it("returns empty list for the project root", function()
      assert.are.same({}, guess(""))
    end)
  end)

  describe("adding files", function()
    local callbackCount

    local function add(path)
      callbackCount = 0
      manager.add_file(root .. path, function()
        callbackCount = callbackCount + 1
      end, { createGroups = true })
    end

    it("guesses the target and creates missing groups", function()
      add("/JsonAppHelper/Some/Nested/New.swift")

      assertNoErrors()
      assert.are.same({}, pickerItems)
      assert.are.equal(1, callbackCount)
      assert.are.equal("group", findItem({ "JsonAppHelper", "Some" }).kind)
      assert.are.equal("group", findItem({ "JsonAppHelper", "Some", "Nested" }).kind)
      assert.are.same(
        { "JsonAppHelper/compile-sources" },
        membership("JsonAppHelper", "Some", "Nested", "New.swift")
      )
    end)

    it("adds resources to the resources phase", function()
      add("/JsonApp/Resources/sounds.json")

      assertNoErrors()
      assert.are.same({ "JsonApp/resources" }, membership("JsonApp", "Resources", "sounds.json"))
    end)

    it("shows the picker if the target cannot be guessed", function()
      selectedTargets = { "JsonAppKit" }
      add("/Other/Nested/New.swift")

      assert.are.same({ allTargets }, pickerItems)
      assert.are.equal(1, callbackCount)
      assert.are.same({ "JsonAppKit/compile-sources" }, membership("Other", "Nested", "New.swift"))
    end)

    it("shows the picker if guessing is disabled", function()
      options.project_manager.guess_target = false
      add("/JsonAppHelper/New.swift")

      assertNoErrors()
      assert.are.same({ allTargets }, pickerItems)
      assert.are.equal(1, callbackCount)
      assert.are.same({ "JsonApp/compile-sources" }, membership("JsonAppHelper", "New.swift"))
    end)

    it("selects the target automatically if there is only one", function()
      vim.fn.writefile({
        "{",
        '  "default-configuration": "Debug",',
        '  "configurations": [ { "name": "Debug" } ],',
        '  "localizations": { "development": "en", "supported": [ "Base" ] },',
        '  "files": [ { "kind": "group", "name": "Products" } ],',
        '  "targets": [',
        '    { "name": "Single", "id": "BB0000000000000000000001", "product-type": "framework", "build-phases": [ "compile-sources" ] },',
        "  ],",
        "}",
      }, projectFile())
      add("/Other/New.swift")

      assert.are.same({}, pickerItems)
      assert.are.equal(1, callbackCount)
      assert.are.same({ "Single/compile-sources" }, membership("Other", "New.swift"))
    end)

    it("does not change the project if the file is in the synchronized folder", function()
      local before = readProject()
      add("/JsonAppKit/Some/New.swift")

      assertNoErrors()
      assert.are.same({}, pickerItems)
      assert.are.equal(1, callbackCount)
      assert.are.same(before, readProject())
      assert.are.same(
        { "JsonAppKit" },
        xcproj.list_targets_for_file(project, root .. "/JsonAppKit/Some/New.swift")
      )
    end)

    it("adds the file to selected targets", function()
      open("/JsonApp/NewModule/New.swift")
      manager.add_current_group()
      manager.add_file_to_targets(root .. "/JsonApp/NewModule/New.swift", { "JsonAppTests", "JsonApp" })

      assertNoErrors()
      assert.are.same({ "JsonApp", "JsonAppTests" }, manager.get_current_file_targets())
    end)

    it("does not add the file to selected targets if the group does not exist", function()
      local before = readProject()
      manager.add_file_to_targets(root .. "/JsonApp/NewModule/New.swift", { "JsonApp" })

      assert.are.equal(1, #notifications)
      assert.are.same(before, readProject())
    end)

    it("adds the current file", function()
      open("/JsonApp/NewModule/New.swift")
      manager.add_current_file()

      assertNoErrors()
      assert.are.same({ "JsonApp/compile-sources" }, membership("JsonApp", "NewModule", "New.swift"))
    end)

    it("creates a new file", function()
      open(homeView)
      answer("New File")
      manager.create_new_file()

      assertNoErrors()
      assert.is_true(exists(home .. "/New File.swift"))
      assert.are.equal(home .. "/New File.swift", currentFile())
      assert.are.same(
        { "JsonApp/compile-sources" },
        membership("JsonApp", "Features", "Home", "New File.swift")
      )
    end)
  end)

  describe("changing files", function()
    local constants = "/JsonApp/Application/Constants.swift"
    local constantsMembership = { "JsonApp/compile-sources", "JsonAppHelper/compile-sources" }

    it("moves the file and keeps its targets", function()
      manager.add_group(root .. "/JsonApp/Moved")
      manager.move_or_rename_file(root .. constants, root .. "/JsonApp/Moved/Values.swift")

      assertNoErrors()
      assert.is_nil(findItem({ "JsonApp", "Application", "Constants.swift" }))
      assert.are.same(constantsMembership, membership("JsonApp", "Moved", "Values.swift"))
    end)

    it("renames the file and keeps its targets", function()
      local rename = { manager.rename_file, manager.move_or_rename_file }
      local names = { "Constants.swift", "Values.swift", "Defaults.swift" }

      for i, action in ipairs(rename) do
        action(root .. "/JsonApp/Application/" .. names[i], root .. "/JsonApp/Application/" .. names[i + 1])

        assertNoErrors()
        assert.is_nil(findItem({ "JsonApp", "Application", names[i] }))
        assert.are.same(constantsMembership, membership("JsonApp", "Application", names[i + 1]))
      end
    end)

    it("renames the current file", function()
      open(constants)
      answer("Values.swift")
      manager.rename_current_file()

      assertNoErrors()
      assert.is_false(exists(constants))
      assert.is_true(exists("/JsonApp/Application/Values.swift"))
      assert.are.equal("/JsonApp/Application/Values.swift", currentFile())
      assert.is_nil(findItem({ "JsonApp", "Application", "Constants.swift" }))
      assert.are.same(constantsMembership, membership("JsonApp", "Application", "Values.swift"))
    end)

    it("renames the current file in the synchronized folder", function()
      open("/JsonAppKit/Examples/Example.swift")
      answer("Demo.swift")
      manager.rename_current_file()

      assertNoErrors()
      assert.is_true(exists("/JsonAppKit/Examples/Demo.swift"))
      assert.are.same(
        { { target = "JsonAppKit", exclusions = { "Examples/Demo.swift" } } },
        findItem({ "JsonAppKit" })["membership-exceptions"]
      )
    end)

    it("deletes the file", function()
      manager.delete_file(root .. homeView)

      assertNoErrors()
      assert.is_nil(findItem({ "JsonApp", "Features", "Home", "HomeView.swift" }))
      assert.is_not_nil(findItem({ "JsonApp", "Features", "Home", "HomeViewModel.swift" }))
    end)

    it("deletes the current file", function()
      open(homeView)
      answer("y")
      manager.delete_current_file()

      assertNoErrors()
      assert.is_false(exists(homeView))
      assert.is_nil(findItem({ "JsonApp", "Features", "Home", "HomeView.swift" }))
    end)

    it("does not delete the current file without confirmation", function()
      local before = readProject()
      open(homeView)
      answer("n")
      manager.delete_current_file()

      assert.is_true(exists(homeView))
      assert.are.same(before, readProject())
    end)
  end)

  describe("groups", function()
    it("creates a new group", function()
      open("/JsonApp/Features/Feature.swift")
      answer("NewModule")
      manager.create_new_group()

      assertNoErrors()
      assert.is_true(exists("/JsonApp/Features/NewModule"))
      assert.are.equal("group", findItem({ "JsonApp", "Features", "NewModule" }).kind)
    end)

    it("adds the group with missing parents", function()
      manager.add_group(root .. "/JsonApp/Some/Nested")

      assertNoErrors()
      assert.are.equal("group", findItem({ "JsonApp", "Some", "Nested" }).kind)
    end)

    it("renames the group", function()
      local group = findItem({ "JsonApp", "Features", "Home" })
      manager.move_or_rename_group(root .. home, root .. "/JsonApp/Features/Start")

      assertNoErrors()
      assert.is_nil(findItem({ "JsonApp", "Features", "Home" }))
      assert.are.same(group.children, findItem({ "JsonApp", "Features", "Start" }).children)
    end)

    it("renames the current group", function()
      open(homeView)
      answer("Start")
      manager.rename_current_group()

      assertNoErrors()
      assert.is_false(exists(home))
      assert.is_true(exists("/JsonApp/Features/Start/HomeView.swift"))
      assert.are.equal("/JsonApp/Features/Start/HomeView.swift", currentFile())
      assert.is_nil(findItem({ "JsonApp", "Features", "Home" }))
      assert.are.same(
        { "JsonApp/compile-sources" },
        membership("JsonApp", "Features", "Start", "HomeView.swift")
      )
    end)

    it("moves the group", function()
      local group = findItem({ "JsonApp", "Features", "Home" })
      manager.add_group(root .. "/JsonApp/Screens/Main")
      manager.move_or_rename_group(root .. home, root .. "/JsonApp/Screens/Main/Start")

      assertNoErrors()
      assert.is_nil(findItem({ "JsonApp", "Features", "Home" }))
      assert.are.same(group.children, findItem({ "JsonApp", "Screens", "Main", "Start" }).children)
    end)

    it("deletes the group", function()
      manager.delete_group(root .. home)

      assertNoErrors()
      assert.is_nil(findItem({ "JsonApp", "Features", "Home" }))
      assert.is_not_nil(findItem({ "JsonApp", "Features", "Settings" }))
    end)

    it("deletes the current group", function()
      open(homeView)
      answer("y")
      manager.delete_current_group()

      assertNoErrors()
      assert.is_false(exists(home))
      assert.is_nil(findItem({ "JsonApp", "Features", "Home" }))
    end)
  end)

  describe("background updates", function()
    local messages

    before_each(function()
      messages = {}
      options.logs.notify = function(message)
        table.insert(messages, message)
      end
    end)

    local function waitForUpdates()
      assert.is_true(background.wait(30000))
    end

    it("do not block Neovim", function()
      local before = readProject()
      local maxDelay = 0
      local lastTick = vim.uv.hrtime()
      local timer = vim.uv.new_timer()

      local function measure()
        local now = vim.uv.hrtime()
        maxDelay = math.max(maxDelay, (now - lastTick) / 1e6)
        lastTick = now
      end
      timer:start(0, 5, vim.schedule_wrap(measure))

      projectManager.add_file(root .. "/JsonAppHelper/Nested/New.swift", nil, { createGroups = true })
      projectManager.move_or_rename_group(root .. home, root .. "/JsonApp/Features/Start")

      assert.is_true(background.is_busy())
      assert.are.same(before, readProject())
      assert.are.same({}, messages)

      waitForUpdates()
      measure()
      timer:close()

      assertNoErrors()
      assert.is_true(maxDelay < 250, "Neovim was blocked for " .. maxDelay .. " ms")
    end)

    it("are executed in order", function()
      local feature = root .. "/JsonApp/Features/New"
      projectManager.add_group(feature)
      projectManager.add_file_to_targets(feature .. "/A.swift", { "JsonApp", "JsonAppTests" })
      projectManager.rename_file(feature .. "/A.swift", feature .. "/B.swift")
      projectManager.rename_group(feature, feature .. "er")
      projectManager.delete_file(root .. homeView)
      waitForUpdates()

      assertNoErrors()
      assert.are.same(
        { "JsonApp/compile-sources", "JsonAppTests/compile-sources" },
        membership("JsonApp", "Features", "Newer", "B.swift")
      )
      assert.is_nil(findItem({ "JsonApp", "Features", "Home", "HomeView.swift" }))
      assert.are.same({
        "Group has been added",
        "File has been renamed",
        "Group has been renamed",
        "File has been deleted",
      }, messages)
    end)

    it("change files on disk and the current buffer immediately", function()
      open(homeView)
      answer("Start.swift")
      projectManager.rename_current_file()

      assert.is_true(background.is_busy())
      assert.is_true(exists(home .. "/Start.swift"))
      assert.are.equal(home .. "/Start.swift", currentFile())
      waitForUpdates()
      assertNoErrors()
    end)

    it("continue after a failure", function()
      local group = root .. "/JsonApp/New"
      projectManager.rename_file(root .. "/Nope.swift", root .. "/Nope2.swift")
      background.run(function()
        background.system({ "true" })
      end, function()
        error("callback error")
      end)
      projectManager.add_group(group)
      pcall(waitForUpdates)
      waitForUpdates()

      assert.are.equal(1, #notifications)
      assert.is_not_nil(findItem({ "JsonApp", "New" }))
      pcall(vim.wait, 50)
    end)

    it("do not overwrite changes made by other programs", function()
      projectManager.rename_file(root .. homeView, root .. home .. "/Start.swift")
      vim.fn.system({ "sed", "-i", "", "s/Example/Changed/", projectFile() })
      local changed = readProject()
      waitForUpdates()

      assert.are.equal(1, #notifications)
      assert.is_not_nil(notifications[1]:find("changed by another program", 1, true))
      assert.are.same(changed, readProject())
    end)

    it("are finished before Neovim closes", function()
      local script = root .. "/quit.lua"
      vim.fn.writefile({
        'require("xcodebuild.helpers").validate_project = function() return true end',
        'require("xcodebuild.core.config").options.logs.notify = function() end',
        ('require("xcodebuild.project.config").settings.xcodeproj = %q'):format(project),
        'local manager = require("xcodebuild.project.manager")',
        ("manager.add_group(%q)"):format(root .. "/JsonApp/First"),
        ("manager.add_group(%q)"):format(root .. "/JsonApp/Second/Nested"),
        'vim.cmd("qa!")',
      }, script)

      -- stylua: ignore
      vim.fn.system({
        vim.v.progpath, "--headless", "--clean",
        "--cmd", "set runtimepath+=" .. cwd,
        "-c", "luafile " .. script,
      })

      assertNoErrors()
      assert.is_not_nil(findItem({ "JsonApp", "First" }))
      assert.is_not_nil(findItem({ "JsonApp", "Second", "Nested" }))
    end)
  end)
end

describe("formats", function()
  it("detects the project format", function()
    local testProjects = cwd .. "/specs/test_project/"

    assert.are.equal(xcproj, formats.for_project(testProjects .. "JsonApp/JsonApp.xcodeproj"))
    assert.are.equal(
      require("xcodebuild.project.formats.pbxproj"),
      formats.for_project(testProjects .. "XcodebuildNvimApp/XcodebuildNvimApp.xcodeproj")
    )
  end)
end)

-- JSON format is supported only by the latest Xcode.
if xcproj.is_tool_available() then
  describe("xcproj", suite)
  describe("xcproj sample project", sampleSuite)
  describe("xcproj project manager", managerSuite)
else
  print("Skipping xcproj tests: `xcrun xcodeproj` is not available")
end
