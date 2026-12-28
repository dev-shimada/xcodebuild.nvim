local assert = require("luassert")
local busted = require("plenary.busted")
local it = busted.it
local describe = busted.describe

local packages = require("xcodebuild.project.packages")

describe("parsing", function()
  it("reads packages and links", function()
    local result = packages.parse_packages([[
swift-collections  [remote]  https://github.com/apple/swift-collections
  Requirement: up to next major version from 1.1.0
  Linked products:
    Collections -> My App
    Lint -> My App  [build tool plugin]
Local  [local]  ../Local
  Requirement: (unversioned)
  Linked products: (none)
Unbound dependencies:
    Other -> My App
]])

    assert.are.same({
      {
        name = "swift-collections",
        kind = "remote",
        location = "https://github.com/apple/swift-collections",
        links = {
          { product = "Collections", target = "My App", isPlugin = false },
          { product = "Lint", target = "My App", isPlugin = true },
        },
      },
      { name = "Local", kind = "local", location = "../Local", links = {} },
    }, result)
    assert.are.same({}, packages.parse_packages("(no package dependencies)\n"))
  end)

  it("reads native targets", function()
    assert.are.same(
      { "My App", "Kit" },
      packages.parse_targets([[
Name    Kind       Product Type
My App  native     application
Kit     native     framework
Lint    aggregate  -
]])
    )
  end)

  it("sorts versions and ignores other tags", function()
    local lines = {}
    for _, ref in ipairs({
      "refs/heads/main",
      "refs/heads/feature/test",
      "refs/tags/1.9.0",
      "refs/tags/v1.10.0",
      "refs/tags/v1.10.0^{}",
      "refs/tags/2.0.0-beta.1",
      "refs/tags/1.2",
      "refs/tags/nightly-1.0.0",
    }) do
      table.insert(lines, "83672aa025da881d663380510946b1e2009558c0\t" .. ref)
    end

    assert.are.same({
      versions = {
        { version = "1.10.0", ref = "refs/tags/v1.10.0" },
        { version = "1.9.0", ref = "refs/tags/1.9.0" },
        { version = "1.2.0", ref = "refs/tags/1.2" },
        { version = "2.0.0-beta.1", ref = "refs/tags/2.0.0-beta.1" },
      },
      branches = {
        { version = "main", ref = "refs/heads/main" },
        { version = "feature/test", ref = "refs/heads/feature/test" },
      },
    }, packages.parse_refs("warning: redirecting\n" .. table.concat(lines, "\n")))
  end)

  it("returns a relative path", function()
    local function relative(path)
      return packages.get_relative_path("/Users/me/App", path)
    end

    assert.are.equal("Packages/My Kit", relative("/Users/me/App/Packages/My Kit"))
    assert.are.equal("../AppKit", relative("/Users/me/AppKit"))
    assert.are.equal("../../../Volumes/Kit", relative("/Volumes/Kit"))
    assert.are.equal("..", relative("/Users/me"))
    assert.are.equal(".", relative("/Users/me/App"))
  end)

  it("describes updated pins", function()
    local before = {
      { identity = "same", state = { version = "1.0.0", revision = "1111111111" } },
      { identity = "updated", state = { version = "1.0.0", revision = "1111111111" } },
      { identity = "branch", state = { branch = "main", revision = "1111111111" } },
    }
    local after = {
      { identity = "same", state = { version = "1.0.0", revision = "1111111111" } },
      { identity = "updated", state = { version = "1.1.0", revision = "2222222222" } },
      { identity = "branch", state = { branch = "main", revision = "2222222222" } },
      { identity = "new", state = { version = "3.0.0", revision = "3333333333" } },
    }

    assert.are.same({
      "updated: 1.0.0 → 1.1.0",
      "branch: main@1111111 → main@2222222",
      "new: none → 3.0.0",
    }, packages.get_changes(before, after))
  end)
end)
