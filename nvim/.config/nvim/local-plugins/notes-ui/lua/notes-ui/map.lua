-- The map of a repository: a note you annotate, not a report you read.
--
-- Everything generated here is a *skeleton*. The plugin's job is to pick the
-- rows worth having an opinion about and leave the opinion to you; a generated
-- summary nobody annotated is worth nothing and ages badly.
--
-- Three cheap signals, in the order they are useful on an unfamiliar codebase:
--
--   1. Entry points — where execution starts. Found by name.
--   2. Mass — which directories hold the code. Says what the repo *is*.
--   3. Churn — what git has touched most. On a codebase you did not write,
--      the top-churn files are almost always the ones that matter, and it is
--      the one signal you cannot get by looking at the tree.
--
-- Every row is `path:line`, which the jump in the panel understands, so the
-- map doubles as the index you navigate the repo from.

local M = {}

-- Enough to recognise an entry point in the languages worth recognising. A
-- missed one costs a row you add by hand; a wrong one costs confusion.
local ENTRY_POINTS = {
  "main.py",
  "__main__.py",
  "app.py",
  "cli.py",
  "manage.py",
  "setup.py",
  "main.go",
  "main.rs",
  "lib.rs",
  "index.js",
  "index.ts",
  "main.ts",
  "main.c",
  "main.cpp",
  "Makefile",
  "justfile",
  "train.py",
  "eval.py",
  "distill.py",
}

local COMMITS = 2000 -- how far back the churn count looks

-- Vendored code is still code, and it still shows up in `git ls-files`, but it
-- is not what you cloned the repo to understand. It is pushed to the bottom
-- rather than hidden: sometimes the dependency *is* the answer.
local VENDORED = { "lib/", "libs/", "vendor/", "third_party/", "thirdparty/", "deps/", "external/",
  "node_modules/", ".venv/", "venv/", "site-packages/", "submodules/", "examples/", "tests/", "test/" }

local function vendored(rel)
  for _, prefix in ipairs(VENDORED) do
    if rel:sub(1, #prefix) == prefix or rel:find("/" .. prefix, 1, true) then
      return true
    end
  end
  return false
end

local function git(root, ...)
  local out = vim.system({ "git", "-C", root, ... }, { text = true }):wait()
  if out.code ~= 0 then
    return nil
  end
  return out.stdout or ""
end

-- Tracked files, or every file under the root when there is no git. The list
-- is the basis of both the mass table and the entry points, so it is read
-- once.
local function files_of(root)
  local tracked = git(root, "ls-files")
  if tracked then
    return vim.split(vim.trim(tracked), "\n", { trimempty = true })
  end

  local found = {}
  for name, kind in vim.fs.dir(root, { depth = 6 }) do
    if kind == "file" and not name:match("^%.git/") and not name:match("/%.git/") then
      table.insert(found, name)
    end
  end
  return found
end

local function human(bytes)
  if bytes >= 1024 * 1024 then
    return ("%.1f MB"):format(bytes / 1024 / 1024)
  end
  return ("%d KB"):format(math.max(1, math.floor(bytes / 1024 + 0.5)))
end

-- Files and bytes per directory. Bytes and not lines on purpose: `fs_stat` is
-- one call per file, counting lines is a read of the whole repo, and the two
-- rank the directories the same way.
--
-- `base` ("" or "some/dir/") is the level to group at: everything under it is
-- grouped by its next segment, everything else by its own top segment. Files
-- sitting at the root land in ".".
local function mass(root, files, base)
  local dirs, order, total = {}, {}, 0
  for _, rel in ipairs(files) do
    local key
    if base ~= "" and rel:sub(1, #base) == base then
      key = base .. (rel:sub(#base + 1):match("^([^/]+)/") or "")
      if key == base then
        key = base:gsub("/$", "")
      end
    else
      key = rel:match("^([^/]+)/") or "."
    end
    if not dirs[key] then
      dirs[key] = { files = 0, bytes = 0 }
      table.insert(order, key)
    end
    local stat = vim.uv.fs_stat(vim.fs.joinpath(root, rel))
    local size = stat and stat.size or 0
    dirs[key].files = dirs[key].files + 1
    dirs[key].bytes = dirs[key].bytes + size
    total = total + size
  end
  table.sort(order, function(a, b)
    local va, vb = vendored(a .. "/"), vendored(b .. "/")
    if va ~= vb then
      return vb -- the repo's own code first, vendored code after it
    end
    return dirs[a].bytes > dirs[b].bytes
  end)
  return dirs, order, total
end

-- A monorepo or a vendored clone puts everything under one directory, and
-- "qmk_firmware: 67 MB" says nothing at all. When one entry holds most of the
-- repo, the table is rebuilt one level inside it; its siblings stay, so
-- nothing disappears from the picture.
local DOMINANT = 0.6

local function levelled_mass(root, files)
  local dirs, order, total = mass(root, files, "")
  local top = order[1]
  if top and top ~= "." and total > 0 and dirs[top].bytes / total >= DOMINANT then
    local deeper, deeper_order = mass(root, files, top .. "/")
    if #deeper_order > #order then
      return deeper, deeper_order, top
    end
  end
  return dirs, order, nil
end

-- How many of the last COMMITS commits touched each file. Deleted and renamed
-- paths are dropped: a row that does not open is noise in a map.
local function churn(root, limit)
  local log = git(root, "log", "--format=", "--name-only", "-n", tostring(COMMITS))
  if not log then
    return {}
  end

  local counts, seen = {}, {}
  for line in log:gmatch("[^\n]+") do
    counts[line] = (counts[line] or 0) + 1
    seen[line] = true
  end

  local ranked = {}
  for path, n in pairs(counts) do
    if n > 1 and not vendored(path) and vim.uv.fs_stat(vim.fs.joinpath(root, path)) then
      table.insert(ranked, { path = path, n = n })
    end
  end
  table.sort(ranked, function(a, b)
    if a.n == b.n then
      return a.path < b.path
    end
    return a.n > b.n
  end)
  return vim.list_slice(ranked, 1, math.min(#ranked, limit or 15))
end

--- The body of the map note for `root`, as a list of lines.
--- @param root string absolute path of the repository
--- @param opts table|nil { churn = <rows>, label = <repo name> }
function M.render(root, opts)
  opts = opts or {}
  local label = opts.label or vim.fs.basename(root)
  local files = files_of(root)
  local dirs, order, base = levelled_mass(root, files)

  local head, branch
  local ok_git = git(root, "rev-parse", "--git-dir") ~= nil
  if ok_git then
    head = vim.trim(git(root, "rev-parse", "--short", "HEAD") or "")
    branch = vim.trim(git(root, "rev-parse", "--abbrev-ref", "HEAD") or "")
  end

  local lines = { "# Map of " .. label, "" }

  local provenance = ("%d files"):format(#files)
  if head ~= nil and head ~= "" then
    provenance = ("`%s` on `%s` · %s"):format(head, branch, provenance)
  end
  table.insert(lines, provenance)
  table.insert(lines, "")
  table.insert(lines, "Every row below is a place, not an answer. Write what it does next to it;")
  table.insert(lines, "delete the rows that turn out not to matter.")
  table.insert(lines, "")

  -- 1. Entry points.
  local wanted = {}
  for _, name in ipairs(ENTRY_POINTS) do
    wanted[name] = true
  end
  local entries = {}
  for _, rel in ipairs(files) do
    if wanted[vim.fs.basename(rel)] then
      table.insert(entries, rel)
    end
  end
  table.sort(entries, function(a, b)
    -- The repo's own entry points first, then the shallowest: a root-level
    -- main.py says more than one buried in lib/chibios/testrt/.
    local va, vb = vendored(a), vendored(b)
    if va ~= vb then
      return vb
    end
    local da, db = select(2, a:gsub("/", "")), select(2, b:gsub("/", ""))
    if da == db then
      return a < b
    end
    return da < db
  end)

  table.insert(lines, "## Entry points")
  table.insert(lines, "")
  if #entries == 0 then
    table.insert(lines, "None found by name. Add them as you find them.")
  end
  for _, rel in ipairs(vim.list_slice(entries, 1, math.min(#entries, 12))) do
    table.insert(lines, ("- `%s:1` — "):format(rel))
  end
  table.insert(lines, "")

  -- 2. Mass.
  table.insert(lines, "## Where the code is")
  table.insert(lines, "")
  if base then
    table.insert(lines, ("Nearly everything lives under `%s`, so the table is one level inside it."):format(base))
    table.insert(lines, "")
  end
  table.insert(lines, "| Directory | Files | Size |")
  table.insert(lines, "|---|---:|---:|")
  for _, top in ipairs(vim.list_slice(order, 1, math.min(#order, 12))) do
    table.insert(lines, ("| `%s` | %d | %s |"):format(top, dirs[top].files, human(dirs[top].bytes)))
  end
  table.insert(lines, "")

  -- 3. Churn.
  local hot = churn(root, opts.churn)
  if #hot > 0 then
    table.insert(lines, "## What changes most")
    table.insert(lines, "")
    table.insert(lines, ("Touched by the last %d commits. On a codebase you did not write, these are"):format(COMMITS))
    table.insert(lines, "usually where the work actually happens.")
    table.insert(lines, "")
    for _, row in ipairs(hot) do
      table.insert(lines, ("- `%s:1` — (%d) "):format(row.path, row.n))
    end
    table.insert(lines, "")
  end

  table.insert(lines, "## What I understood")
  table.insert(lines, "")
  table.insert(lines, "")

  return lines
end

return M
