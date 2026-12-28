---@mod xcodebuild.project.packages Packages Manager
---@tag xcodebuild.packages-manager
---@brief [[
---This module is responsible for managing Swift Package dependencies
---of the Xcode project.
---
---It allows you to:
--- - Add a remote or local package and link its products to targets.
--- - Remove a package.
--- - Link and unlink products of packages that are already in the project.
--- - Resolve packages.
--- - Update packages to the latest versions allowed by the project.
---
---Both project formats (`project.pbxproj` and `project.xcproj`) are updated using
---`xcrun xcodeproj pkg`, which is a part of Xcode. Older versions of Xcode
---don't provide this tool.
---
---The project is modified only after all selections are made. If the new package
---can't be resolved, the project is restored.
---
---Running operations can be cancelled using `:XcodebuildCancel`.
---
---Swift Package projects (`Package.swift`) are not supported.
---@brief ]]

local util = require("xcodebuild.util")
local helpers = require("xcodebuild.helpers")
local projectConfig = require("xcodebuild.project.config")
local background = require("xcodebuild.project.background")
local notifications = require("xcodebuild.broadcasting.notifications")
local pickers = require("xcodebuild.ui.pickers")
local xcode = require("xcodebuild.core.xcode")

---@class PackageLink
---@field product string
---@field target string
---@field isPlugin boolean

---@class PackageDependency
---@field name string package identity used by `xcrun xcodeproj pkg`
---@field kind string remote|local
---@field location string URL or path
---@field links PackageLink[]

---@class PackageProduct
---@field name string
---@field isPlugin boolean true if it's a build tool plugin

---@class PackageVersion
---@field version string version without prefix (ex. "1.2.0")
---@field ref string git reference (ex. "refs/tags/v1.2.0")

---@class PackageRefs
---@field versions PackageVersion[] from the newest, pre-releases at the end
---@field branches PackageVersion[]

---@class PackagePin
---@field identity string
---@field location string
---@field state {version: string|nil, branch: string|nil, revision: string|nil}

local M = {}

---Currently running job, used to cancel the operation.
---@type number|nil
M.currentJobId = nil

local PICKER_OPTIONS = { close_on_select = true }
local PLUGIN_SUFFIX = " (build tool plugin)"

-- Downloads only package manifests and saves the package description to `package.json`.
-- Parameters: directory, url, git reference.
local MANIFEST_SCRIPT = [[
set -e
mkdir -p "$1"
cd "$1"
git init --quiet
git remote add -- origin "$2"
git fetch --quiet --depth 1 --filter=blob:none origin "$3"
git checkout --quiet FETCH_HEAD -- ':(glob)Package*.swift'
xcrun swift package dump-package > package.json
]]

-- Saves the description of the local package to `package.json` without creating files in the package.
-- Parameters: directory, path to the package.
local LOCAL_MANIFEST_SCRIPT = [[
set -e
mkdir -p "$1"
xcrun swift package --package-path "$2" --scratch-path "$1/build" dump-package > "$1/package.json"
]]

local isToolAvailable = false
local isBusy = false

---Restores `Package.resolved` if Neovim is closed while updating packages.
---@type function|nil
local restoreOnExit = nil

----------------
--- PARSING ----
----------------

---Returns URL that can be compared with other URLs.
---@param url string
---@return string
local function normalize_url(url)
  local result = url:lower():gsub("/+$", ""):gsub("%.git$", "")
  return result
end

---Returns {path} relative to {directory}. Both paths must be absolute and normalized.
---@private
---@param directory string
---@param path string
---@return string
function M.get_relative_path(directory, path)
  local from = vim.split(directory, "/", { trimempty = true })
  local to = vim.split(path, "/", { trimempty = true })
  local common = 0

  while common < #from and common < #to and from[common + 1] == to[common + 1] do
    common = common + 1
  end

  local result = {}
  for _ = common + 1, #from do
    table.insert(result, "..")
  end
  vim.list_extend(result, to, common + 1)

  return #result > 0 and table.concat(result, "/") or "."
end

---Parses the output of `xcrun xcodeproj pkg list`.
---@private
---@param output string
---@return PackageDependency[]
function M.parse_packages(output)
  local packages = {}
  local current = nil

  for _, line in ipairs(vim.split(output, "\n", { plain = true })) do
    if line:match("^%S") then
      local name, kind, location = line:match("^(.-)  %[(%w+)%]  (.+)$")
      current = name and { name = name, kind = kind, location = location, links = {} } or nil

      if current then
        table.insert(packages, current)
      end
    elseif current then
      local product, target = line:match("^    (%S.-) %-> (.+)$")

      if product then
        local targetName, note = target:match("^(.-)  %[(.-)%]$")
        table.insert(current.links, {
          product = product,
          target = targetName or target,
          isPlugin = note == "build tool plugin",
        })
      end
    end
  end

  return packages
end

---Parses the output of `xcrun xcodeproj target list`.
---Returns only native targets.
---@private
---@param output string
---@return string[]
function M.parse_targets(output)
  local targets = {}

  for _, line in ipairs(vim.split(output, "\n", { plain = true })) do
    local name = line:match("^(%S.-)%s%s+native%s%s")
    if name then
      table.insert(targets, name)
    end
  end

  return targets
end

---Parses the output of `git ls-remote`.
---@private
---@param output string
---@return PackageRefs
function M.parse_refs(output)
  local stable, prereleases, branches = {}, {}, {}
  local knownVersions = {}

  for _, line in ipairs(vim.split(output, "\n", { plain = true })) do
    local ref = line:match("^%x+\t(refs/.+)$") or ""
    local tag = ref:match("^refs/tags/(.+)$")
    local branch = ref:match("^refs/heads/(.+)$")

    if branch then
      table.insert(branches, { version = branch, ref = ref })
    elseif tag then
      local version = tag:gsub("^v", "")
      if version:match("^%d+%.%d+$") then
        version = version .. ".0"
      end

      -- Annotated tags are listed twice, the second one ends with "^{}" and it's not a valid version.
      local parsed = version:match("^%d+%.%d+%.%d+[%w%.%+%-]*$")
        and vim.version.parse(version, { strict = true })
      if parsed and not knownVersions[version] then
        knownVersions[version] = true
        table.insert(
          parsed.prerelease and prereleases or stable,
          { version = version, ref = ref, parsed = parsed }
        )
      end
    end
  end

  local versions = {}
  for _, list in ipairs({ stable, prereleases }) do
    table.sort(list, function(lhs, rhs)
      return vim.version.gt(lhs.parsed, rhs.parsed)
    end)

    for _, item in ipairs(list) do
      table.insert(versions, { version = item.version, ref = item.ref })
    end
  end

  return { versions = versions, branches = branches }
end

---Parses the output of `swift package dump-package`.
---Returns only products that can be used by targets: libraries and build tool plugins.
---@private
---@param json string
---@return PackageProduct[]
function M.parse_products(json)
  local success, manifest = pcall(vim.json.decode, json)
  if not success or type(manifest) ~= "table" then
    return {}
  end

  local buildToolPlugins = {}
  for _, target in ipairs(manifest.targets or {}) do
    local capability = target.pluginCapability
    buildToolPlugins[target.name] = type(capability) == "table" and capability.buildTool ~= nil
  end

  local products = {}
  for _, product in ipairs(manifest.products or {}) do
    if product.type.library ~= nil then
      table.insert(products, { name = product.name, isPlugin = false })
    elseif product.type.plugin ~= nil and buildToolPlugins[product.targets[1]] then
      table.insert(products, { name = product.name, isPlugin = true })
    end
  end

  return products
end

----------------
---- FILES -----
----------------

---@param path string
---@return string|nil
local function read_content(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end

  local content = file:read("*a")
  file:close()
  return content
end

---Writes {content} to the file. If it's nil, the file is deleted.
---@param path string
---@param content string|nil
local function write_content(path, content)
  if not content then
    vim.fn.delete(path)
    return
  end

  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end

---@param project string
---@return string
local function get_project_filepath(project)
  local jsonProject = project .. "/project.xcproj"
  return util.file_exists(jsonProject) and jsonProject or project .. "/project.pbxproj"
end

---@param project string
---@return string
local function get_project_directory(project)
  return vim.fs.dirname(vim.uv.fs_realpath(project) or project)
end

---Returns the absolute path to the local package.
---@param project string
---@param package PackageDependency
---@return string|nil # nil if it doesn't exist
local function get_local_package_path(project, package)
  local isAbsolute = vim.startswith(package.location, "/")
  local path = isAbsolute and package.location or get_project_directory(project) .. "/" .. package.location
  return vim.uv.fs_realpath(path)
end

---Returns the workspace or project used by `xcodebuild`.
---The configuration is validated before any operation starts.
---@return string
local function get_project_file()
  local settings = projectConfig.settings
  return settings.projectFile or settings.xcodeproj --[[@as string]]
end

---@return string
local function get_resolved_filepath()
  local projectFile = get_project_file()
  local workspace = util.has_suffix(projectFile, ".xcworkspace") and projectFile
    or projectFile .. "/project.xcworkspace"

  return workspace .. "/xcshareddata/swiftpm/Package.resolved"
end

---Returns packages from `Package.resolved`.
---@return PackagePin[]
local function get_pins()
  local success, resolved = pcall(vim.json.decode, read_content(get_resolved_filepath()) or "")
  return success and type(resolved) == "table" and resolved.pins or {}
end

----------------
--- COMMANDS ---
----------------

---Runs the command asynchronously.
---@param cmd string[]
---@param callback fun(output: string, exitCode: number)
local function run_command(cmd, callback)
  local output = {}
  local function on_output(_, data)
    table.insert(output, table.concat(data, "\n"))
  end

  M.currentJobId = vim.fn.jobstart(cmd, {
    -- Fail instead of waiting for credentials.
    env = { GIT_TERMINAL_PROMPT = "0" },
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = on_output,
    on_stderr = on_output,
    on_exit = function(_, exitCode)
      M.currentJobId = nil
      callback(vim.trim(table.concat(output)), exitCode)
    end,
  })
end

---Runs `xcrun xcodeproj` command. It must be called from a background task.
---Throws an error if the command fails.
---@param project string
---@param command string[]
---@param argument string|nil positional argument
---@return string # output
local function run_xcodeproj(project, command, argument)
  local cmd = { "xcrun", "xcodeproj" }
  vim.list_extend(cmd, command)
  vim.list_extend(cmd, { "--project", project })

  if argument then
    vim.list_extend(cmd, { "--", argument })
  end

  local output, exitCode = background.system(cmd)
  if exitCode ~= 0 then
    error(vim.trim(output):gsub("^Error: ", ""), 0)
  end

  return output
end

---Runs the {task} in the background and calls the {callback} with its result.
---If it fails, the project file is restored and the error is presented.
---@param project string
---@param task function
---@param callback function|nil
---@param onError function|nil
local function run_task(project, task, callback, onError)
  background.run(function()
    local projectFilepath = get_project_filepath(project)
    local before = read_content(projectFilepath)
    local success, result = pcall(task)

    if not success and before and read_content(projectFilepath) ~= before then
      write_content(projectFilepath, before)
    end

    return { success = success, value = result }
  end, function(result)
    if result.success then
      util.call(callback, result.value)
    else
      notifications.send_error(tostring(result.value))
      util.call(onError)
    end
  end)
end

---@param project string
---@return PackageDependency[]
local function list_packages(project)
  return M.parse_packages(run_xcodeproj(project, { "pkg", "list" }))
end

---Loads packages and targets from the project.
---@param project string
---@param callback fun(packages: PackageDependency[], targets: string[])
local function load_project(project, callback)
  run_task(project, function()
    return {
      packages = list_packages(project),
      targets = M.parse_targets(run_xcodeproj(project, { "target", "list" })),
    }
  end, function(result)
    callback(result.packages, result.targets)
  end)
end

---Links products to targets. It must be called from a background task.
---@param project string
---@param packageName string
---@param links PackageLink[]
local function link_products(project, packageName, links)
  for _, link in ipairs(links) do
    local command = link.isPlugin and "link-plugin" or "link"
    run_xcodeproj(
      project,
      { "pkg", command, "--package", packageName, "--target", link.target },
      link.product
    )
  end
end

---Loads available versions and branches of the package.
---@param url string
---@param callback fun(refs: PackageRefs)
local function fetch_refs(url, callback)
  run_command({ "git", "ls-remote", "--tags", "--heads", "--", url }, function(output, exitCode)
    if exitCode ~= 0 then
      notifications.send_error("Could not load package versions.\n" .. output)
      return
    end

    callback(M.parse_refs(output))
  end)
end

---Runs the {script} that saves the package description and loads products from it.
---@param script string
---@param arguments string[]
---@param callback fun(products: PackageProduct[])
local function load_products(script, arguments, callback)
  local directory = vim.fn.tempname()
  local cmd = vim.list_extend({ "sh", "-c", script, "sh", directory }, arguments)

  run_command(cmd, function(output, exitCode)
    local json = read_content(directory .. "/package.json")
    vim.fn.delete(directory, "rf")

    if exitCode ~= 0 then
      notifications.send_error("Could not load package products.\n" .. output)
      return
    end

    local products = M.parse_products(json or "")
    if #products == 0 then
      notifications.send_error("The package doesn't provide any library or build tool plugin.")
      return
    end

    callback(products)
  end)
end

---Loads products of the remote package without modifying the project.
---@param url string
---@param ref string git reference or revision
---@param callback fun(products: PackageProduct[])
local function fetch_products(url, ref, callback)
  load_products(MANIFEST_SCRIPT, { url, ref }, callback)
end

---Loads products of the local package without modifying the project.
---@param path string
---@param callback fun(products: PackageProduct[])
local function load_local_products(path, callback)
  load_products(LOCAL_MANIFEST_SCRIPT, { path }, callback)
end

---Runs `xcodebuild -resolvePackageDependencies`.
---@param packagesDir string|nil custom directory for downloaded packages
---@param callback fun(success: boolean, message: string)
local function resolve(packagesDir, callback)
  local settings = projectConfig.settings

  M.currentJobId = xcode.resolve_packages({
    projectFile = get_project_file(),
    scheme = settings.scheme,
    workingDirectory = settings.workingDirectory,
    packagesDir = packagesDir,
  }, function(success, output)
    M.currentJobId = nil

    local message = output:match("xcodebuild: error: (.*)") or output
    callback(success, vim.trim(message))
  end)
end

----------------
---- PICKERS ---
----------------

---@param title string
---@param products PackageProduct[]
---@param callback fun(products: PackageProduct[])
local function select_products(title, products, callback)
  local titles = {}
  local productsMap = {}

  for _, product in ipairs(products) do
    local name = product.name .. (product.isPlugin and PLUGIN_SUFFIX or "")
    table.insert(titles, name)
    productsMap[name] = product
  end

  pickers.show_multiselect(title, titles, function(selected)
    if #selected > 0 then
      callback(util.select(selected, function(name)
        return productsMap[name]
      end))
    end
  end)
end

---Asks for products and targets, and returns the list of links to create.
---@param packageName string
---@param products PackageProduct[]
---@param targets string[]
---@param callback fun(links: PackageLink[])
local function select_links(packageName, products, targets, callback)
  select_products("Select Product(s) of " .. packageName, products, function(selectedProducts)
    pickers.show_multiselect("Select Target(s)", targets, function(selectedTargets)
      local links = {}

      for _, product in ipairs(selectedProducts) do
        for _, target in ipairs(selectedTargets) do
          table.insert(links, { product = product.name, target = target, isPlugin = product.isPlugin })
        end
      end

      if #links > 0 then
        callback(links)
      end
    end)
  end)
end

---Asks for a version or branch and returns parameters for `pkg add`.
---@param refs PackageRefs
---@param callback fun(ref: string, requirement: string[])
local function select_requirement(refs, callback)
  local titles = {}
  local items = {}

  for _, version in ipairs(refs.versions) do
    table.insert(titles, version.version)
    table.insert(items, version)
  end

  for _, branch in ipairs(refs.branches) do
    table.insert(titles, "branch: " .. branch.version)
    table.insert(items, branch)
  end

  pickers.show("Select Version", titles, function(_, index)
    local item = items[index]

    if index > #refs.versions then
      callback(item.ref, { "--branch", item.version })
      return
    end

    local options = { "--from", "--up-to-next-minor", "--exact" }
    pickers.show("Select Dependency Rule For " .. item.version, {
      "Up to Next Major Version",
      "Up to Next Minor Version",
      "Exact Version",
    }, function(_, ruleIndex)
      callback(item.ref, { options[ruleIndex], item.version })
    end, PICKER_OPTIONS)
  end, PICKER_OPTIONS)
end

---@param title string
---@param packages PackageDependency[]
---@param callback fun(package: PackageDependency)
local function select_package(title, packages, callback)
  if #packages == 0 then
    notifications.send_warning("There are no packages to select")
    return
  end

  local titles = util.select(packages, function(package)
    return package.name .. " (" .. package.location .. ")"
  end)

  pickers.show(title, titles, function(_, index)
    callback(packages[index])
  end, PICKER_OPTIONS)
end

----------------
---- HELPERS ---
----------------

---Checks if the selected Xcode supports managing packages.
---@return boolean
local function validate_tool()
  if not isToolAvailable then
    -- `xcodeproj` returns 0 also for unknown commands when `--help` is used.
    isToolAvailable = require("xcodebuild.project.formats.xcproj").is_tool_available()
      and vim.fn.system({ "xcrun", "xcodeproj", "pkg", "--help" }):find("xcodeproj pkg", 1, true) ~= nil
  end

  if not isToolAvailable then
    notifications.send_error(
      "Managing packages requires `xcrun xcodeproj pkg` tool.\n"
        .. "Please install the latest Xcode and select it using `xcode-select`."
    )
  end

  return isToolAvailable
end

---Checks if there is no other operation in progress.
---@return boolean
local function validate_not_busy()
  if isBusy then
    notifications.send_warning("Another package operation is in progress")
  end

  return not isBusy
end

---Validates the project and returns the path to `.xcodeproj`.
---@return string|nil
local function get_project()
  if not helpers.validate_project({ requiresXcodeproj = true }) or not validate_not_busy() then
    return nil
  end

  return validate_tool() and projectConfig.settings.xcodeproj or nil
end

---Restores the project after adding the package.
---If the project has been changed in the meantime, only the package is removed.
---@param project string
---@param packageName string
---@param before string
---@param after string
---@param callback function
local function revert_package(project, packageName, before, after, callback)
  run_task(project, function()
    local projectFilepath = get_project_filepath(project)

    if read_content(projectFilepath) == after then
      write_content(projectFilepath, before)
    else
      run_xcodeproj(project, { "pkg", "remove" }, packageName)
    end
  end, callback, callback)
end

---Adds the package, links products, and resolves packages.
---@param project string
---@param command string[] command adding the package
---@param location string URL or path relative to the project directory
---@param links PackageLink[]
local function apply_new_package(project, command, location, links)
  if not validate_not_busy() then
    return
  end

  isBusy = true
  notifications.send("Adding package...")

  run_task(project, function()
    local projectFilepath = get_project_filepath(project)
    local before = read_content(projectFilepath)

    run_xcodeproj(project, command, location)

    local package = util.find(list_packages(project), function(package)
      return normalize_url(package.location) == normalize_url(location)
    end)
    if not package then
      error("Could not find the added package in the project", 0)
    end

    link_products(project, package.name, links)

    return { name = package.name, before = before, after = read_content(projectFilepath) }
  end, function(result)
    notifications.send("Resolving packages...")

    resolve(nil, function(success, message)
      if success then
        isBusy = false
        notifications.send("Package " .. result.name .. " has been added")
        return
      end

      revert_package(project, result.name, result.before, result.after, function()
        isBusy = false
        notifications.send_error("Could not add package " .. result.name .. ".\n" .. message)
      end)
    end)
  end, function()
    isBusy = false
  end)
end

---Returns the list of changes between two lists of pins.
---@private
---@param before PackagePin[]
---@param after PackagePin[]
---@return string[]
function M.get_changes(before, after)
  local function describe(pin)
    local state = pin.state or {}
    local revision = (state.revision or ""):sub(1, 7)
    return state.version or (state.branch and state.branch .. "@" .. revision) or revision
  end

  local previous = {}
  for _, pin in ipairs(before) do
    previous[pin.identity] = describe(pin)
  end

  local changes = {}
  for _, pin in ipairs(after) do
    local current = describe(pin)
    if previous[pin.identity] ~= current then
      table.insert(changes, pin.identity .. ": " .. (previous[pin.identity] or "none") .. " → " .. current)
    end
  end

  return changes
end

----------------
----- API ------
----------------

---Adds a remote package to the project.
---It asks the user for URL, version, products, and targets.
function M.add_package()
  local project = get_project()
  if not project then
    return
  end

  local url = vim.trim(vim.fn.input("Package URL: ", ""))
  if url == "" then
    return
  end

  load_project(project, function(packages, targets)
    local existingPackage = util.find(packages, function(package)
      return normalize_url(package.location) == normalize_url(url)
    end)

    if existingPackage then
      notifications.send_error(existingPackage.name .. " is already added to the project")
      return
    end

    notifications.send("Loading package versions...")
    fetch_refs(url, function(refs)
      if #refs.versions == 0 and #refs.branches == 0 then
        notifications.send_error("The package doesn't have any versions or branches")
        return
      end

      select_requirement(refs, function(ref, requirement)
        notifications.send("Loading package products...")

        fetch_products(url, ref, function(products)
          select_links(vim.fs.basename(normalize_url(url)), products, targets, function(links)
            apply_new_package(project, vim.list_extend({ "pkg", "add" }, requirement), url, links)
          end)
        end)
      end)
    end)
  end)
end

---Adds a local package to the project.
---It asks the user for the package directory, products, and targets.
function M.add_local_package()
  local project = get_project()
  if not project then
    return
  end

  local projectDirectory = get_project_directory(project)
  local input = vim.trim(vim.fn.input("Package Directory: ", projectDirectory .. "/", "dir"))
  if input == "" then
    return
  end

  local path = vim.uv.fs_realpath(vim.fs.normalize(input))
  if not path or not util.file_exists(path .. "/Package.swift") then
    notifications.send_error("Could not find Package.swift in " .. input)
    return
  end

  load_project(project, function(packages, targets)
    local existingPackage = util.find(packages, function(package)
      return package.kind == "local" and get_local_package_path(project, package) == path
    end)

    if existingPackage then
      notifications.send_error(existingPackage.name .. " is already added to the project")
      return
    end

    notifications.send("Loading package products...")
    load_local_products(path, function(products)
      select_links(vim.fs.basename(path), products, targets, function(links)
        local location = M.get_relative_path(projectDirectory, path)
        apply_new_package(project, { "pkg", "add-local" }, location, links)
      end)
    end)
  end)
end

---Removes the package from the project, including all links to its products.
---It asks the user to select the package and confirm the action.
function M.remove_package()
  local project = get_project()
  if not project then
    return
  end

  load_project(project, function(packages)
    select_package("Remove Package", packages, function(package)
      local message = "Are you sure you want to remove " .. package.name .. " from all targets?"
      if vim.fn.confirm(message, "&Yes\n&No", 2) ~= 1 or not validate_not_busy() then
        return
      end

      isBusy = true
      run_task(project, function()
        run_xcodeproj(project, { "pkg", "remove" }, package.name)
      end, function()
        notifications.send("Package " .. package.name .. " has been removed")

        -- Updates Package.resolved
        resolve(nil, function(success, output)
          isBusy = false
          if not success then
            notifications.send_warning("The package has been removed, but resolving failed.\n" .. output)
          end
        end)
      end, function()
        isBusy = false
      end)
    end)
  end)
end

---Links products of the package that is already in the project.
---It asks the user to select the package, products, and targets.
function M.link_product()
  local project = get_project()
  if not project then
    return
  end

  load_project(project, function(packages, targets)
    select_package("Select Package", packages, function(package)
      local function select_and_link(products)
        select_links(package.name, products, targets, function(links)
          local newLinks = util.filter(links, function(link)
            return not util.find(package.links, function(existing)
              return existing.product == link.product
                and existing.target == link.target
                and existing.isPlugin == link.isPlugin
            end)
          end)

          if #newLinks == 0 then
            notifications.send("Selected products are already linked")
            return
          end

          run_task(project, function()
            link_products(project, package.name, newLinks)
          end, function()
            notifications.send("Products of " .. package.name .. " have been linked")
          end)
        end)
      end

      if package.kind == "local" then
        local path = get_local_package_path(project, package)
        if not path then
          notifications.send_error("Could not find the package at " .. package.location)
          return
        end

        notifications.send("Loading package products...")
        load_local_products(path, select_and_link)
        return
      end

      local pin = util.find(get_pins(), function(pin)
        return pin.identity == package.name:lower()
          or normalize_url(pin.location) == normalize_url(package.location)
      end)

      if not pin or not pin.state.revision then
        notifications.send_error(
          "Package " .. package.name .. " is not resolved. Please resolve packages first."
        )
        return
      end

      notifications.send("Loading package products...")
      fetch_products(package.location, pin.state.revision, select_and_link)
    end)
  end)
end

---Unlinks the product from the target. The package stays in the project.
---It asks the user to select the product.
function M.unlink_product()
  local project = get_project()
  if not project then
    return
  end

  load_project(project, function(packages)
    local titles = {}
    local items = {}

    for _, package in ipairs(packages) do
      for _, link in ipairs(package.links) do
        table.insert(
          titles,
          link.product .. (link.isPlugin and PLUGIN_SUFFIX or "") .. " → " .. link.target
        )
        table.insert(items, { package = package, link = link })
      end
    end

    if #items == 0 then
      notifications.send_warning("There are no linked products")
      return
    end

    pickers.show("Unlink Product", titles, function(_, index)
      local link = items[index].link
      local command = link.isPlugin and "unlink-plugin" or "unlink"

      run_task(project, function()
        run_xcodeproj(
          project,
          { "pkg", command, "--package", items[index].package.name, "--target", link.target },
          link.product
        )
      end, function()
        notifications.send(link.product .. " has been unlinked from " .. link.target)
      end)
    end, PICKER_OPTIONS)
  end)
end

---Resolves packages using versions from `Package.resolved`.
function M.resolve_packages()
  if not helpers.validate_project({ requiresXcodeproj = true }) or not validate_not_busy() then
    return
  end

  isBusy = true
  notifications.send("Resolving packages...")

  resolve(nil, function(success, message)
    isBusy = false

    if success then
      notifications.send("Packages have been resolved")
    else
      notifications.send_error("Could not resolve packages.\n" .. message)
    end
  end)
end

---Updates packages to the latest versions allowed by the project.
---
---`xcodebuild` can't update packages, it always prefers already downloaded versions.
---To avoid modifying DerivedData, new versions are resolved in a temporary directory
---without `Package.resolved`. Then, packages are resolved again using the new file.
function M.update_packages()
  if not helpers.validate_project({ requiresXcodeproj = true }) or not validate_not_busy() then
    return
  end

  local resolvedFilepath = get_resolved_filepath()
  local before = read_content(resolvedFilepath)
  local pinsBefore = get_pins()
  local directory = vim.fn.tempname()

  local function restore()
    write_content(resolvedFilepath, before)
  end

  local function finish(success, message)
    isBusy = false
    restoreOnExit = nil
    vim.fn.delete(directory, "rf")

    if not success then
      restore()
      notifications.send_error("Could not update packages.\n" .. message)
      return
    end

    local changes = M.get_changes(pinsBefore, get_pins())
    notifications.send(
      #changes == 0 and "Packages are up to date" or "Updated packages:\n" .. table.concat(changes, "\n")
    )
  end

  isBusy = true
  restoreOnExit = restore
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("xcodebuild-project-packages", { clear = true }),
    callback = function()
      util.call(restoreOnExit)
    end,
  })

  notifications.send("Updating packages...")
  vim.fn.delete(resolvedFilepath)

  resolve(directory, function(success, message)
    if success then
      resolve(nil, finish)
    else
      finish(false, message)
    end
  end)
end

---Shows the picker with all available actions.
function M.show_packages_manager()
  if not helpers.validate_project({ requiresXcodeproj = true }) then
    return
  end

  local titles = {
    "Add Package",
    "Add Local Package",
    "Remove Package",
    "Link Product to Target",
    "Unlink Product from Target",
    "Resolve Packages",
    "Update Packages",
  }
  local actions = {
    M.add_package,
    M.add_local_package,
    M.remove_package,
    M.link_product,
    M.unlink_product,
    M.resolve_packages,
    M.update_packages,
  }

  pickers.show("Packages Manager", titles, function(_, index)
    actions[index]()
  end, PICKER_OPTIONS)
end

return M
