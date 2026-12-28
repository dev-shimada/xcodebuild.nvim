---@diagnostic disable: duplicate-set-field

local assert = require("luassert")
local busted = require("plenary.busted")
local before_each = busted.before_each
local after_each = busted.after_each
local it = busted.it
local describe = busted.describe

local background = require("xcodebuild.project.background")
local packages = require("xcodebuild.project.packages")
local pickers = require("xcodebuild.ui.pickers")
local projectConfig = require("xcodebuild.project.config")
local xcproj = require("xcodebuild.project.formats.xcproj")

local manifest = [[
// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "DemoKit",
  products: [
    .library(name: "DemoKit", targets: ["DemoKit"]),
    .executable(name: "demotool", targets: ["demotool"]),
    .plugin(name: "DemoBuild", targets: ["DemoBuild"]),
    .plugin(name: "DemoCommand", targets: ["DemoCommand"]),
  ],
  targets: [
    .target(name: "DemoKit"),
    .executableTarget(name: "demotool"),
    .plugin(name: "DemoBuild", capability: .buildTool()),
    .plugin(name: "DemoCommand", capability: .command(intent: .custom(verb: "x", description: "x"))),
  ]
)
]]

local original = {
  notify = vim.notify,
  input = vim.fn.input,
  confirm = vim.fn.confirm,
  jobstart = vim.fn.jobstart,
  show = pickers.show,
  show_multiselect = pickers.show_multiselect,
  settings = projectConfig.settings,
}

local PLUGIN = "DemoBuild (build tool plugin)"
local APP = "XcodebuildNvimApp"
local TESTS = "XcodebuildNvimAppTests"

local root, repository, url, project
local notifications, answers, shownItems

local function git(...)
  local output = vim.fn.system({
    "git",
    "-C",
    repository,
    "-c",
    "user.name=Test",
    "-c",
    "user.email=test@example.com",
    "-c",
    "commit.gpgsign=false",
    "-c",
    "tag.gpgsign=false",
    ...,
  })
  assert.are.equal(0, vim.v.shell_error, output)
end

local function write(path, content)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(vim.split(content, "\n"), path)
end

local function createPackage()
  repository = root .. "/remote/DemoKit"
  url = "file://" .. repository

  write(repository .. "/Package.swift", manifest)
  write(repository .. "/Sources/DemoKit/DemoKit.swift", "public let value = 1")
  write(repository .. "/Sources/demotool/main.swift", "print(1)")
  write(repository .. "/Plugins/DemoBuild/Plugin.swift", "import PackagePlugin")
  write(repository .. "/Plugins/DemoCommand/Plugin.swift", "import PackagePlugin")

  git("init", "--quiet", "--initial-branch", "main")
  git("add", ".")
  git("commit", "--quiet", "-m", "Initial")
  git("tag", "1.0.0")
end

local function projectFile()
  local json = project .. "/project.xcproj"
  return vim.fn.filereadable(json) == 1 and json or project .. "/project.pbxproj"
end

local function resolvedFile()
  return project .. "/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
end

local function resolvedVersion()
  return vim.json.decode(table.concat(vim.fn.readfile(resolvedFile()), "\n")).pins[1].state.version
end

local function links()
  local output = vim.fn.system({ "xcrun", "xcodeproj", "pkg", "list", "--project", project })
  assert.are.equal(0, vim.v.shell_error, output)

  local result = {}
  for _, package in ipairs(packages.parse_packages(output)) do
    result[package.name] = vim.tbl_map(function(link)
      return link.product .. " -> " .. link.target
    end, package.links)
  end
  return result
end

---Runs the action and waits for the notification containing {message}.
local function run(action, selections, message)
  answers = selections
  notifications = {}
  packages[action]()

  local received = vim.wait(60000, function()
    return table.concat(notifications, "\n"):find(message, 1, true) ~= nil
  end, 20)
  assert(received, "Expected: " .. message .. "\nReceived: " .. vim.inspect(notifications))
  assert(background.wait(10000))
  assert.are.same({}, answers)
end

---Selects items by title.
local function mockPickers()
  pickers.show = function(title, items, callback)
    shownItems[title] = items
    local answer = table.remove(answers, 1)
    for index, item in ipairs(items) do
      if item == answer then
        callback({ index = index, value = item }, index)
        return
      end
    end
    error("Not found: " .. vim.inspect(answer) .. " in " .. vim.inspect(items))
  end

  pickers.show_multiselect = function(title, items, callback)
    shownItems[title] = items
    callback(table.remove(answers, 1))
  end
end

---Tests using Xcode tools and a local git repository.
---Each project format has its own spec file, so they can run in parallel.
---@param format "pbxproj"|"xcproj"
local function suite(format)
  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    root = vim.uv.fs_realpath(root)
    notifications, answers, shownItems = {}, {}, {}
    createPackage()

    vim.fn.system({ "cp", "-R", vim.fn.getcwd() .. "/specs/test_project/XcodebuildNvimApp", root .. "/app" })
    project = root .. "/app/XcodebuildNvimApp.xcodeproj"
    if format == "xcproj" then
      -- Don't leave files in the user's DerivedData.
      vim.fn.system({
        "xcodebuild",
        "-convert-project",
        "xcproj",
        "-project",
        project,
        "-IDECustomDerivedDataLocation=" .. root .. "/DerivedData",
      })
      assert.are.equal(1, vim.fn.filereadable(project .. "/project.xcproj"))
      vim.fn.delete(project .. "/project.pbxproj")
    end

    projectConfig.settings = {
      platform = "iOS Simulator",
      projectFile = project,
      xcodeproj = project,
      scheme = APP,
      destination = "id",
      bundleId = "com.example",
      appPath = "/app",
      productName = APP,
      workingDirectory = root .. "/app",
    }

    vim.notify = function(message)
      table.insert(notifications, message)
    end
    vim.fn.input = function()
      return url
    end
    vim.fn.confirm = function()
      return 1
    end
    -- Don't leave files in the user's DerivedData.
    vim.fn.jobstart = function(cmd, opts)
      if cmd[2] == "-resolvePackageDependencies" then
        cmd = vim.list_extend(vim.deepcopy(cmd), { "-derivedDataPath", root .. "/DerivedData" })
      end
      return original.jobstart(cmd, opts)
    end
    mockPickers()
  end)

  after_each(function()
    vim.notify = original.notify
    vim.fn.input = original.input
    vim.fn.confirm = original.confirm
    vim.fn.jobstart = original.jobstart
    pickers.show = original.show
    pickers.show_multiselect = original.show_multiselect
    projectConfig.settings = original.settings
    vim.fn.delete(root, "rf")
  end)

  local function addPackage(products, targets)
    run(
      "add_package",
      { "1.0.0", "Up to Next Major Version", products or { "DemoKit" }, targets or { APP } },
      "has been added"
    )
  end

  it("adds, links, unlinks, and removes the package", function()
    addPackage({ "DemoKit", PLUGIN }, { APP, TESTS })
    assert.are.same({ "DemoKit", PLUGIN }, shownItems["Select Product(s) of demokit"])
    assert.are.equal("1.0.0", resolvedVersion())
    local result = links().DemoKit
    table.sort(result)
    assert.are.same({
      "DemoBuild -> " .. APP,
      "DemoBuild -> " .. TESTS,
      "DemoKit -> " .. APP,
      "DemoKit -> " .. TESTS,
    }, result)

    run("add_package", {}, "is already added")

    local package = "DemoKit (" .. url .. ")"
    run("unlink_product", { "DemoKit → " .. APP }, "has been unlinked")
    run("unlink_product", { PLUGIN .. " → " .. TESTS }, "has been unlinked")
    result = links().DemoKit
    table.sort(result)
    assert.are.same({ "DemoBuild -> " .. APP, "DemoKit -> " .. TESTS }, result)

    run("link_product", { package, { "DemoKit" }, { APP, TESTS } }, "have been linked")
    run("link_product", { package, { "DemoKit" }, { APP, TESTS } }, "already linked")
    result = links().DemoKit
    table.sort(result)
    assert.are.same({ "DemoBuild -> " .. APP, "DemoKit -> " .. APP, "DemoKit -> " .. TESTS }, result)

    run("remove_package", { package }, "has been removed")
    assert.are.same({}, links())
    -- Removing also resolves packages
    assert(vim.wait(60000, function()
      return packages.currentJobId == nil
    end, 20))
  end)

  it("adds the package using a branch", function()
    run("add_package", { "branch: main", { "DemoKit" }, { APP } }, "has been added")
    assert.are.same({ DemoKit = { "DemoKit -> " .. APP } }, links())
  end)

  it("updates the package", function()
    addPackage()
    git("commit", "--quiet", "--allow-empty", "-m", "Next")
    git("tag", "v1.1.0")

    run("resolve_packages", {}, "have been resolved")
    assert.are.equal("1.0.0", resolvedVersion())

    run("update_packages", {}, "demokit: 1.0.0 → 1.1.0")
    assert.are.equal("1.1.0", resolvedVersion())
    run("update_packages", {}, "up to date")
  end)

  it("restores files if resolving fails", function()
    addPackage()
    local projectBefore = vim.fn.readblob(projectFile())
    local resolvedBefore = vim.fn.readblob(resolvedFile())

    vim.fn.rename(repository, repository .. "-moved")
    run("update_packages", {}, "Could not update packages")
    assert.are.equal(resolvedBefore, vim.fn.readblob(resolvedFile()))

    -- Versions are available, but the package depends on a missing one.
    repository = root .. "/remote/Broken"
    url = "file://" .. repository
    write(repository .. "/Sources/Broken/Broken.swift", "")
    write(
      repository .. "/Package.swift",
      ([[
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Broken", products: [.library(name: "Broken", targets: ["Broken"])],
  dependencies: [.package(url: "file://%s/remote/Missing", from: "1.0.0")],
  targets: [.target(name: "Broken")])
]]):format(root)
    )
    git("init", "--quiet", "--initial-branch", "main")
    git("add", ".")
    git("commit", "--quiet", "-m", "Initial")
    git("tag", "1.0.0")

    run("add_package", { "1.0.0", "Exact Version", { "Broken" }, { APP } }, "Could not add package")
    assert.are.equal(projectBefore, vim.fn.readblob(projectFile()))
    assert.are.equal(resolvedBefore, vim.fn.readblob(resolvedFile()))
  end)

  it("does not modify the project if linking fails", function()
    local before = vim.fn.readblob(projectFile())
    answers = { "1.0.0", "Exact Version", { "DemoKit" }, { "Nope" } }
    packages.add_package()

    assert(
      vim.wait(60000, function()
        return #notifications == 4
      end, 20),
      vim.inspect(notifications)
    )
    assert(notifications[4]:find("Nope", 1, true), notifications[4])
    assert.are.equal(before, vim.fn.readblob(projectFile()))
  end)

  it("adds, links, and removes the local package", function()
    -- The directory is different from the package name
    local directory = root .. "/local/Demo Kit"
    vim.fn.mkdir(vim.fs.dirname(directory), "p")
    vim.fn.rename(repository, directory)
    vim.fn.delete(directory .. "/.git", "rf")
    local function files()
      return vim.fn.sort(vim.fn.readdir(directory, function(name)
        -- xcodebuild creates this directory while resolving, like Xcode.
        return name ~= ".swiftpm" and 1 or 0
      end))
    end
    local filesBefore = files()

    url = directory .. "/"
    run("add_local_package", { { "DemoKit", PLUGIN }, { APP } }, "has been added")
    assert.are.same({ "DemoKit", PLUGIN }, shownItems["Select Product(s) of Demo Kit"])

    local output = vim.fn.system({ "xcrun", "xcodeproj", "pkg", "list", "--project", project })
    local package = packages.parse_packages(output)[1]
    assert.are.equal("local", package.kind)
    assert.are.equal("../local/Demo Kit", package.location)
    assert.are.equal(2, #package.links)

    run("add_local_package", {}, "is already added")

    local title = package.name .. " (" .. package.location .. ")"
    run("link_product", { title, { "DemoKit" }, { APP, TESTS } }, "have been linked")
    local result = links()[package.name]
    table.sort(result)
    assert.are.same({ "DemoBuild -> " .. APP, "DemoKit -> " .. APP, "DemoKit -> " .. TESTS }, result)

    assert.are.same(filesBefore, files())

    run("remove_package", { title }, "has been removed")
    assert.are.same({}, links())
    assert(vim.wait(60000, function()
      return packages.currentJobId == nil
    end, 20))
    assert.are.equal(1, vim.fn.filereadable(directory .. "/Package.swift"))
  end)

  it("does not modify the project if the local package is incorrect", function()
    local before = vim.fn.readblob(projectFile())
    url = root .. "/app"
    run("add_local_package", {}, "Could not find Package.swift")

    url = root .. "/Broken"
    write(url .. "/Sources/Broken/Broken.swift", "")
    write(
      url .. "/Package.swift",
      ([[
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Broken", products: [.library(name: "Broken", targets: ["Broken"])],
  dependencies: [.package(url: "file://%s/remote/Missing", from: "1.0.0")],
  targets: [.target(name: "Broken", dependencies: [.product(name: "Missing", package: "Missing")])])
]]):format(root)
    )
    run("add_local_package", { { "Broken" }, { APP } }, "Could not add package")
    assert.are.equal(before, vim.fn.readblob(projectFile()))
  end)

  it("reports an unknown repository", function()
    url = "file://" .. root .. "/nope"
    run("add_package", {}, "Could not load package versions")
    assert.are.same({}, links())
  end)
end

---@param format "pbxproj"|"xcproj"
return function(format)
  local isAvailable = xcproj.is_tool_available()
    and vim.fn.system({ "xcrun", "xcodeproj", "pkg", "--help" }):find("xcodeproj pkg", 1, true)

  if not isAvailable then
    print("Skipping packages tests: `xcrun xcodeproj pkg` is not available")
    return
  end

  describe("packages in " .. format, function()
    suite(format)
  end)
end
