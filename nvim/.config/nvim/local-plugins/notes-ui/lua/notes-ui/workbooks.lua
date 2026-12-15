-- Workbooks: a notes directory that lives inside a repository.
--
-- The personal vault is one directory and it is always there. A workbook is
-- any other folder on disk — usually a clone you are reading — with its notes
-- written *inside it*, under `.notes/`.
--
-- Inside and not in the vault, because the notes are about that code: they
-- travel with the clone, they survive a `git pull`, and opening the repo six
-- months later brings its map back with it. Hidden and git-excluded, because
-- the repo belongs to someone else and your reading notes have no business in
-- their history.
--
-- The registry is only a list of roots, so deleting a clone loses nothing but
-- an entry: the notes were in the clone anyway.

local M = {}

local NOTES_SUBDIR = ".notes"

-- Symlinks make the same directory two strings (/tmp and /private/tmp on
-- macOS, /var and /private/var), and every prefix comparison here breaks when
-- the two sides disagree. Everything is resolved on the way in.
local function resolve(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(vim.fn.expand(path), ":p")):gsub("/$", "")
  return vim.uv.fs_realpath(path) or path
end

M.resolve = resolve

-- Overridable so the tests do not register a throwaway repo in the real
-- registry: everything here writes through this one path.
M.state_file = nil

local function state_path()
  return M.state_file or vim.fs.joinpath(vim.fn.stdpath("state"), "notes-ui", "workbooks.json")
end

local function read_json(path)
  local fd = io.open(path, "r")
  if not fd then
    return {}
  end
  local text = fd:read("*a")
  fd:close()
  local ok, decoded = pcall(vim.json.decode, text)
  return (ok and type(decoded) == "table") and decoded or {}
end

local function write_json(path, value)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = io.open(path, "w")
  if not fd then
    return false
  end
  fd:write(vim.json.encode(value))
  fd:close()
  return true
end

-- The repository a path belongs to, or nil. `.git` is a file in a worktree and
-- a directory in a normal clone, so only its presence is checked.
function M.git_root(path)
  local found = vim.fs.find(".git", { upward = true, path = path or vim.uv.cwd(), limit = 1 })[1]
  return found and vim.fs.dirname(found) or nil
end

function M.head(root)
  local function git(...)
    local out = vim.system({ "git", "-C", root, ... }, { text = true }):wait()
    return out.code == 0 and vim.trim(out.stdout) or nil
  end
  return git("rev-parse", "--short", "HEAD"), git("rev-parse", "--abbrev-ref", "HEAD")
end

-- `.git/info/exclude` and not `.gitignore`: the repo is not ours to edit, and
-- an exclude is local to this clone.
local function exclude(root)
  local info = vim.fs.joinpath(root, ".git", "info")
  if not vim.uv.fs_stat(info) then
    return -- a worktree or a bare clone: nothing to exclude into
  end
  local path = vim.fs.joinpath(info, "exclude")
  local fd = io.open(path, "r")
  local text = fd and fd:read("*a") or ""
  if fd then
    fd:close()
  end
  if text:find("^" .. NOTES_SUBDIR .. "/$") or text:find("\n" .. NOTES_SUBDIR .. "/") then
    return
  end
  local out = io.open(path, "a")
  if out then
    out:write(("%s# notes-ui\n%s/\n"):format(text:sub(-1) == "\n" and "" or "\n", NOTES_SUBDIR))
    out:close()
  end
end

-- Registered workbooks, newest first, with the ones whose folder is gone
-- dropped on the way out.
function M.list()
  local entries, kept = read_json(state_path()), {}
  for _, entry in ipairs(entries) do
    if type(entry) == "table" and entry.root and vim.uv.fs_stat(entry.root) then
      table.insert(kept, {
        root = entry.root,
        notes = vim.fs.joinpath(entry.root, NOTES_SUBDIR),
        label = entry.label or vim.fs.basename(entry.root),
      })
    end
  end
  if #kept ~= #entries then
    M.save(kept)
  end
  return kept
end

function M.save(entries)
  local slim = {}
  for _, entry in ipairs(entries) do
    table.insert(slim, { root = entry.root, label = entry.label })
  end
  write_json(state_path(), slim)
end

--- Register `root` as a workbook and create its notes directory.
--- @return table entry
function M.add(root)
  root = resolve(root)
  local entries = M.list()
  for i, entry in ipairs(entries) do
    if entry.root == root then
      -- Already registered: move it to the front so the picker shows what you
      -- actually use at the top.
      table.insert(entries, 1, table.remove(entries, i))
      M.save(entries)
      return entries[1]
    end
  end

  local entry = {
    root = root,
    notes = vim.fs.joinpath(root, NOTES_SUBDIR),
    label = vim.fs.basename(root),
  }
  vim.fn.mkdir(entry.notes, "p")
  if M.git_root(root) == root then
    exclude(root)
  end
  table.insert(entries, 1, entry)
  M.save(entries)
  return entry
end

function M.remove(root)
  root = resolve(root)
  local entries, kept = M.list(), {}
  for _, entry in ipairs(entries) do
    if entry.root ~= root then
      table.insert(kept, entry)
    end
  end
  M.save(kept)
  return #kept < #entries
end

--- The workbook a file belongs to, by walking up from it. Lets a capture
--- taken anywhere in a clone find the right notes directory on its own.
function M.owning(path)
  path = resolve(path)
  local best
  for _, entry in ipairs(M.list()) do
    if path:sub(1, #entry.root + 1) == entry.root .. "/" then
      -- Longest root wins: a workbook nested inside another is still the
      -- closer owner.
      if not best or #entry.root > #best.root then
        best = entry
      end
    end
  end
  return best
end

return M
