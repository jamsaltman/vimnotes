-- Each desk card has a window view; cards pointing at one file share a Vim buffer.
local api, fn, uv = vim.api, vim.fn, vim.uv
local root = assert(uv.fs_realpath(uv.cwd()))
local views, files, stamps, drafts, newTopics = {}, {}, {}, {}, {}
local current, changing, timer, previewWidth
local markOrder, publishedBuffers = {}, {}
local group = api.nvim_create_augroup("VimnotesDesk", { clear = true })
Desk = {}

local function notify(event, payload)
  vim.rpcnotify(1, "desk", event, payload)
end

-- Internal buffer loads and nvim_buf_call can fire BufEnter for a temporary
-- window. Only a user-driven :edit or :buffer may rebind the active card.
local function internalChange(action, ...)
  local prior = changing
  changing = true
  local ok, result = pcall(action, ...)
  changing = prior
  if not ok then error(result, 0) end
  return result
end

local function inRoot(path)
  return path == root or vim.startswith(path, root:sub(-1) == "/" and root or root .. "/")
end

local function resolve(path)
  assert(type(path) == "string" and path ~= "" and not path:find("%z"), "Invalid note path")
  local absolute = vim.fs.normalize(path:sub(1, 1) == "/" and path or vim.fs.joinpath(root, path),
    { expand_env = false })
  local real = uv.fs_realpath(absolute)
  if not real then
    local parent = assert(uv.fs_realpath(vim.fs.dirname(absolute)), "Note directory does not exist")
    real = vim.fs.joinpath(parent, vim.fs.basename(absolute))
  end
  assert(inRoot(real) and real ~= root, "Note is outside the workspace")
  return real
end

local function relative(abs)
  return abs:sub(#root + (root == "/" and 1 or 2))
end

local function signature(path)
  local s = uv.fs_stat(path)
  if not s then return "missing" end
  return table.concat({s.dev, s.ino, s.size, s.mtime.sec, s.mtime.nsec}, ":")
end

local function ensureUnchanged(buf)
  local path = files[buf]
  if path and stamps[buf] ~= signature(path) then
    error("File changed on disk: " .. relative(path) .. ". Use :edit! to reload or :write! to keep your edits.", 0)
  end
end

local function slug(title)
  local name = fn.tolower(title):gsub("^%s*#+%s*", "")
  name = name:gsub("[%s%c%p]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  name = fn.strcharpart(name, 0, 60)
  while #name > 180 do name = fn.strcharpart(name, 0, fn.strchars(name) - 1) end
  return name ~= "" and name or "jot"
end

-- Create exclusively, including on case-insensitive volumes and when another app is writing.
local function createFile(title, content, exactName)
  local dir = vim.fs.joinpath(root, "notes")
  if not uv.fs_stat(dir) then
    local ok, err, code = uv.fs_mkdir(dir, 493)
    assert(ok or code == "EEXIST", err)
  end
  dir = assert(uv.fs_realpath(dir))
  assert(inRoot(dir), "notes directory is outside the workspace")
  local base = slug(title)
  local index = 1
  while true do
    local path = vim.fs.joinpath(dir, exactName or (base .. (index == 1 and "" or "-" .. index) .. ".md"))
    if fn.bufnr(path) < 0 then
      local fd, msg, code = uv.fs_open(path, "wx", 420)
      if fd then
        local ok, failure = pcall(function()
          local pos = 0
          while pos < #content do
            local count = assert(uv.fs_write(fd, content:sub(pos + 1), pos))
            assert(count > 0, "Incomplete write")
            pos = pos + count
          end
        end)
        local closed, closeErr = uv.fs_close(fd)
        if not ok or not closed then
          uv.fs_unlink(path)
          error(failure or closeErr)
        end
        return path
      end
      assert(code == "EEXIST", msg)
    end
    assert(not exactName, "A file with that name already exists.")
    index = index + 1
  end
end

local function noteTitle(buf)
  local first = api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
  first = first:gsub("^%s*#+%s*", "")
  local start = first:find("%S")
  -- A minimal capture followed by %s*$ backtracks quadratically on an
  -- interior run of spaces. Locate the two endpoints in single scans.
  return start and first:sub(start, first:match("^.*()%S")) or ""
end

-- The file is already on disk. A one-shot BufWriteCmd acknowledges that
-- write to Vim, retaining the buffer's undo tree and the exact file bytes.
-- Simply assigning the name leaves Vim reporting E13 on the next ordinary :w.
local function adoptFile(buf)
  ensureUnchanged(buf)
  local hook = api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf, once = true, callback = function() vim.bo[buf].modified = false end,
  })
  local ok, err = pcall(internalChange, api.nvim_buf_call, buf, function()
    vim.cmd("silent keepjumps keepalt write!")
  end)
  if not ok then
    pcall(api.nvim_del_autocmd, hook)
    error(err, 0)
  end
end

-- A draft has no real filename yet. Keep a complete local recovery copy until
-- the host has persisted the mapping from this view to its first Markdown file.
local recoveryRoot, draftIDs, priorSwap = nil, {}, {}
function Desk.enableRecovery(dir)
  recoveryRoot = dir
end

local function draftPath(id)
  if recoveryRoot and id and id:match("^[a-f0-9%-]+$") then
    return vim.fs.joinpath(recoveryRoot, id .. ".json")
  end
end

local function journal(id, record)
  local path = draftPath(id)
  if not path then return end
  if not record then uv.fs_unlink(path); return end
  local ok, err = pcall(function()
    fn.mkdir(recoveryRoot, "p", 448)
    local temp = path .. ".new"
    assert(fn.writefile({vim.json.encode(record)}, temp, "b") == 0, "Draft write failed")
    assert(uv.fs_rename(temp, path))
  end)
  if not ok then notify("error", {message="Draft recovery unavailable: " .. tostring(err)}) end
end

local function checkpoint(buf)
  local id = draftIDs[buf]
  if not draftPath(id) or not drafts[buf] or not api.nvim_buf_is_loaded(buf) then return end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  if #lines == 1 and lines[1] == "" then journal(id, nil)
  else journal(id, {lines=lines}) end
end

local function materialize(buf, exactName)
  if not drafts[buf] then return end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  local text = table.concat(lines, "\n") .. (vim.bo[buf].endofline and "\n" or "")
  local path = createFile(noteTitle(buf):gsub("^[-*+]%s+%[[ xX]%]%s+", ""), text, exactName)
  api.nvim_buf_set_name(buf, path)
  vim.bo[buf].buftype = ""
  api.nvim_del_autocmd(drafts[buf])
  drafts[buf] = nil
  files[buf], stamps[buf] = path, signature(path)
  vim.bo[buf].modified = false
  adoptFile(buf)
  journal(draftIDs[buf], {path=relative(path)})
  draftIDs[buf] = nil
  if priorSwap[buf] ~= nil then vim.bo[buf].swapfile = priorSwap[buf]; priorSwap[buf] = nil end
end

local function prepareDraft(buf, id)
  if draftPath(id) then
    -- Anonymous swap names depend on Neovim's buffer numbers, which change
    -- on relaunch. The local journal is keyed by the durable view ID.
    priorSwap[buf] = vim.bo[buf].swapfile
    vim.bo[buf].swapfile = false
    draftIDs[buf] = id
  end
  api.nvim_buf_set_name(buf, "vimnotes-draft://" .. id .. "-" .. tostring(buf))
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].filetype = "markdown"
  drafts[buf] = api.nvim_create_autocmd("BufWriteCmd", {
    group = group, buffer = buf, callback = function() materialize(buf) end,
  })
  local recovery = draftPath(id)
  if recovery and uv.fs_stat(recovery) then
    local record = vim.json.decode(table.concat(fn.readfile(recovery, "b"), ""))
    if record.lines then
      api.nvim_buf_set_lines(buf, 0, -1, false, record.lines)
      vim.bo[buf].modified = true
    end
  end
  return buf
end

local function save(buf)
  if drafts[buf] and vim.b[buf].vimnotes_task and api.nvim_buf_line_count(buf) == 1
      and api.nvim_buf_get_lines(buf, 0, 1, true)[1]:match("^%- %[%s%]%s*$") then
    api.nvim_buf_set_lines(buf, 0, 1, true, {""})
    vim.bo[buf].modified = false
    journal(draftIDs[buf], nil)
    return
  end
  if not api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modified then return end
  if drafts[buf] then
    materialize(buf)
  else
    ensureUnchanged(buf)
    internalChange(api.nvim_buf_call, buf, function() vim.cmd("silent keepalt write") end)
  end
end

local function mode()
  return api.nvim_get_mode().mode
end

local function remember()
  if current then
    current.view = fn.winsaveview()
    current.mode = mode()
  end
end

local function limitedLines(buf, startRow, endRow)
  local lines = api.nvim_buf_get_lines(buf, startRow, endRow, false)
  for i, line in ipairs(lines) do
    -- Bound RPC traffic for long pasted paragraphs, retaining complete UTF-8 codepoints.
    if #line > 1200 then lines[i] = fn.strcharpart(line, 0, 320) end
  end
  return lines
end

-- Snapshot the viewport at cell resolution. Hidden views use their last painted
-- rows when unchanged; after another view edits that file, project it anew.
local function projectedRows(buf, row, offset, width, limit, wrap)
  local result = {}
  local last = math.min(api.nvim_buf_line_count(buf), row + limit - 1)
  for n, text in ipairs(api.nvim_buf_get_lines(buf, row - 1, last, false)) do
    local skip = (n == 1 or not wrap) and offset or 0
    if not text:find("[^ -~]") then
      local p = math.min(skip, #text) + 1
      repeat
        result[#result + 1] = text:sub(p, p + width - 1)
        p = p + width
      until not wrap or p > #text or #result >= limit
    else
      local byte = skip == 0 and 1 or math.max(1, fn.virtcol2col(0, row + n - 1, skip + 1))
      local cell = fn.strdisplaywidth(text:sub(1, byte - 1))
      local line, used = {}, 0
      -- Vim's split at character boundaries keeps combining marks together.
      local boundary = math.min(#text + 1, byte + width * (limit - #result) * 16)
      while boundary > byte and (text:byte(boundary) or 0) >= 128 and text:byte(boundary) < 192 do
        boundary = boundary - 1
      end
      local portion = text:sub(byte, boundary - 1)
      for _, ch in ipairs(fn.split(portion, [[\zs]])) do
        local cells = fn.strdisplaywidth(ch, cell)
        local visible = math.max(0, cell + cells - math.max(cell, skip))
        if visible > 0 then
          if used + visible > width then
            result[#result + 1] = table.concat(line)
            if #result >= limit or not wrap then line = nil; break end
            used, line = 0, {}
          end
          line[#line + 1] = ch == "\t" and string.rep(" ", visible) or ch
          used = used + visible
        end
        cell = cell + cells
      end
      if line and #result < limit then result[#result + 1] = table.concat(line) end
    end
    if #result >= limit then break end
  end
  return result
end

-- Desk geometry stays fixed while the live editing window expands.
function Desk.setPreviewWidth(columns)
  previewWidth = math.max(1, math.min(256, math.floor(columns)))
end

-- Walk back from the caret by at most one card's height. The real winview
-- remains untouched, including its top line and partial wrap offset.
local function previewStart(buf, pos, top, line, offset, width, height, wrap)
  local text = api.nvim_buf_get_lines(buf, line - 1, line, false)[1] or ""
  local col = fn.strdisplaywidth(text:sub(1, pos.col or 0))
  if not wrap then
    return math.max(top, line - height + 1), math.max(offset, col - width + 1)
  end
  local row = line
  local firstWrap = math.floor(math.min(col, math.max(0, fn.strdisplaywidth(text) - 1)) / width)
  local budget = math.max(0, height - 2)
  while row > top and firstWrap < budget do
    budget = budget - firstWrap - 1
    row = row - 1
    text = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    firstWrap = math.max(0, math.ceil(fn.strdisplaywidth(text) / width) - 1)
  end
  local start = math.max(0, firstWrap - budget) * width
  if row == top then start = math.max(start, math.floor(offset / width) * width) end
  return row, start
end

local function visibleText(v, pos, top, line, count)
  local b = v.buf
  local previewWidth = v.previewWidth or previewWidth
  local active = v == current and b == api.nvim_get_current_buf()
  local actualWidth = active and api.nvim_win_get_width(0) or v.width or api.nvim_win_get_width(0)
  local actualHeight = active and api.nvim_win_get_height(0) or v.height or 16
  local compact = previewWidth and (actualWidth ~= previewWidth or actualHeight > 16)
  local width = previewWidth or math.min(256, actualWidth)
  local height = compact and 16 or math.min(16, actualHeight)
  local paint = active and not compact
  local tick = api.nvim_buf_get_changedtick(b)
  local offset = math.max(pos.skipcol or 0, pos.leftcol or 0)
  local cacheKey = table.concat({tick, top, offset, width, height, line, pos.col or 0, compact and 1 or 0}, ":")
  if v.cacheKey == cacheKey and (v.screenPainted or not paint) then
    return v.screen, v.rows, v.passage
  end
  local wrap = vim.wo.wrap
  local function project()
    local rows = count >= 16 and 16 or 0
    if rows == 0 then
      if paint then
        rows = math.min(16, api.nvim_win_text_height(0, {max_height=16}).all)
      else
        for _, text in ipairs(api.nvim_buf_get_lines(b, 0, -1, false)) do
          rows = rows + (wrap and math.max(1, math.ceil(fn.strdisplaywidth(text) / width)) or 1)
          if rows >= 16 then rows = 16; break end
        end
      end
    end
    local screen
    if paint then
      vim.cmd("redraw")
      local win = fn.getwininfo(api.nvim_get_current_win())[1]
      local visible = api.nvim_win_text_height(0, {start_row=top-1, start_vcol=offset, max_height=height}).all
      screen = {}
      for y = win.winrow, win.winrow + math.min(visible, height) - 1 do
        local cells = {}
        for x = win.wincol, win.wincol + width - 1 do cells[#cells + 1] = fn.screenstring(y, x) end
        screen[#screen + 1] = table.concat(cells):gsub("%s+$", "")
      end
    else
      local row, column = top, offset
      if previewWidth then row, column = previewStart(b, pos, top, line, offset, width, height, wrap) end
      screen = projectedRows(b, row, column, width, height, wrap)
    end
    local target = api.nvim_buf_get_lines(b, line - 1, line, false)[1] or ""
    local passage
    if fn.strdisplaywidth(target) > width then
      local col = fn.strdisplaywidth(target:sub(1, pos.col or 0))
      local start = math.max(0, (math.floor(col / width) - 1) * width)
      passage = projectedRows(b, line, start, width, 3, true)
    else
      passage = limitedLines(b, math.max(0, line - 2), math.min(count, line + 2))
    end
    return {screen, math.max(1, rows), passage}
  end
  local result = b == api.nvim_get_current_buf() and project() or internalChange(api.nvim_buf_call, b, project)
  v.width, v.height = actualWidth, actualHeight
  v.cacheKey, v.screenPainted, v.screen, v.rows, v.passage = cacheKey, paint, unpack(result)
  return v.screen, v.rows, v.passage
end

-- Vim owns mark positions, including movement on edits and undo. The desk
-- only remembers which letter was set most recently for its map preview.
local function readMarks(buf)
  local order = markOrder[buf] or ""
  if order == "" then return end
  local positions, live = {}, ""
  local last = api.nvim_buf_line_count(buf)
  for name in order:gmatch(".") do
    local point = api.nvim_buf_get_mark(buf, name)
    if point[1] > 0 and point[1] <= last then
      positions[name] = point
      live = live .. name
    end
  end
  if live ~= "" then return positions, live, live:sub(-1) end
end

local function restoreMarks(buf, saved)
  -- Multiple views can have saved copies of the same marks. Hydrate once,
  -- so reopening a second view cannot revive marks the user just deleted.
  if markOrder[buf] ~= nil then return end
  markOrder[buf] = ""
  if type(saved.marks) ~= "table" or saved.markFileStamp ~= stamps[buf] then return end
  local order = type(saved.markOrder) == "string" and saved.markOrder or ""
  if order == "" then
    order = "abcdefghijklmnopqrstuvwxyz"
    if type(saved.featuredMark) == "string" and saved.featuredMark:match("^[a-z]$") then
      order = order:gsub(saved.featuredMark, "") .. saved.featuredMark
    end
  end
  local restored, last = "", api.nvim_buf_line_count(buf)
  internalChange(function()
    for name in order:sub(1, 26):gmatch("[a-z]") do
      local p = saved.marks[name]
      if not restored:find(name, 1, true) and type(p) == "table" and type(p[1]) == "number" and
          p[1] >= 1 and p[1] <= last and p[1] % 1 == 0 and
          type(p[2]) == "number" and p[2] >= 0 and p[2] % 1 == 0 then
        local line = api.nvim_buf_get_lines(buf, p[1] - 1, p[1], true)[1]
        if p[2] <= #line and api.nvim_buf_set_mark(buf, name, p[1], p[2], {}) then
          restored = restored .. name
        end
      end
    end
  end)
  markOrder[buf] = restored
end

local function jumpToMarkedPassage(v)
  local positions, _, name = readMarks(v.buf)
  if name then
    api.nvim_win_set_cursor(0, positions[name])
    v.view = fn.winsaveview()
  end
end

local function snapshot(v)
  local b, pos = v.buf, v.view or {}
  local count = api.nvim_buf_line_count(b)
  local line = math.min(pos.lnum or 1, count)
  local top = math.min(pos.topline or 1, count)
  local screen, wrapped, excerpt = visibleText(v, pos, top, line, count)
  local marks, order, featured = readMarks(b)
  local markedLine
  if featured then
    local row = marks[featured][1]
    markedLine = fn.strcharpart(api.nvim_buf_get_lines(b, row-1, row, true)[1], 0, 320)
  end
  local title = noteTitle(b)
  if title == "" and files[b] then title = vim.fs.basename(files[b]):gsub("%.[^.]*$", "") end
  return {
    id = v.id, path = files[b] and relative(files[b]) or "", title = fn.strcharpart(title, 0, 160),
    line = line, column = pos.col or 0, topline = top, leftcol = pos.leftcol or 0,
    curswant = pos.curswant or 0, skipcol = pos.skipcol or 0, coladd = pos.coladd or 0, topfill = pos.topfill or 0,
    mode = v.mode or "n", modified = vim.bo[b].modified, totalLines = count,
    lines = limitedLines(b, top - 1, math.min(count, top + 17)),
    screenLines = screen, wrappedRows = wrapped, excerpt = excerpt,
    marks = marks, markOrder = order, featuredMark = featured, markedLine = markedLine,
    markFileStamp = marks and stamps[b] or nil,
  }
end

function Desk.snapshot()
  remember()
  return current and snapshot(current) or vim.empty_dict()
end

-- Cursor/scroll/mode belong to the active view. Notify sibling views only
-- when something they display or persist about the shared file actually changes.
local function publish(buf, linked, modified)
  if not api.nvim_buf_is_loaded(buf) then return end
  local tick = api.nvim_buf_get_changedtick(buf)
  if modified == nil then modified = vim.bo[buf].modified end
  local last = publishedBuffers[buf]
  if last and last.tick == tick and last.modified == modified and
      last.path == files[buf] and last.stamp == stamps[buf] then
    if current and current.buf == buf then notify("snapshot", snapshot(current)) end
    return
  end
  publishedBuffers[buf] = {tick=tick, modified=modified, path=files[buf], stamp=stamps[buf]}
  for _, v in pairs(linked or views) do
    if v.buf == buf then notify("snapshot", snapshot(v)) end
  end
end

local function scheduleSnapshot()
  if changing or timer or not current then return end
  timer = true
  vim.defer_fn(function()
    timer = nil
    if current and not changing then remember(); publish(current.buf) end
  end, 40)
end

api.nvim_create_autocmd("MarkSet", {group=group, pattern="[a-z]", callback=function(event)
  if changing then return end
  local buf, name = event.buf, event.data.name
  if not name:match("^[a-z]$") then return end
  local order = (markOrder[buf] or ""):gsub(name, "")
  markOrder[buf] = event.data.line > 0 and order .. name or order
  publishedBuffers[buf] = nil
  if current and current.buf == buf then scheduleSnapshot()
  else vim.schedule(function() publish(buf) end) end
end})
api.nvim_create_autocmd("BufWipeout", {group=group, callback=function(event)
  markOrder[event.buf], publishedBuffers[event.buf] = nil, nil
end})

local function refresh(buf)
  local path = files[buf]
  if not path or stamps[buf] == signature(path) then return end
  if vim.bo[buf].modified then ensureUnchanged(buf) end
  assert(fn.filereadable(path) == 1, "Note is missing on disk: " .. relative(path))
  local before = {}
  for name, point in pairs(readMarks(buf) or {}) do
    before[name] = api.nvim_buf_get_lines(buf, point[1] - 1, point[1], true)[1]
  end
  internalChange(api.nvim_buf_call, buf, function() vim.cmd("silent keepjumps keepalt edit!") end)
  -- An external replacement can leave Vim marks at identical coordinates in
  -- entirely different text. Only keep the now-reloaded passages we recognize.
  for name, point in pairs(readMarks(buf) or {}) do
    if api.nvim_buf_get_lines(buf, point[1] - 1, point[1], true)[1] ~= before[name] then
      api.nvim_buf_del_mark(buf, name)
      markOrder[buf] = (markOrder[buf] or ""):gsub(name, "")
    end
  end
  stamps[buf] = signature(path)
  publish(buf)
end

function Desk.checktime()
  if changing then return end
  changing = true
  remember()
  local ok, err = pcall(function()
    for buf in pairs(files) do
      if api.nvim_buf_is_loaded(buf) then refresh(buf) end
    end
    if current then fn.winrestview(current.view) end
  end)
  changing = false
  if not ok then notify("error", {message=tostring(err)}) end
  scheduleSnapshot()
end

local function savedView(s)
  return {
    lnum = s.line or 1, col = s.column or 0, topline = s.topline or 1, leftcol = s.leftcol or 0,
    curswant = s.curswant or s.column or 0, skipcol = s.skipcol or 0, coladd = s.coladd or 0, topfill = s.topfill or 0,
  }
end

-- Keep an existing editor or recovery file authoritative. Opening an inactive
-- card calls bufload() too; it cannot ask a question in the live note's grid.
local openingBuffer, swapConflict
api.nvim_create_autocmd("SwapExists", {group=group, callback=function(event)
  if openingBuffer == event.buf then
    swapConflict = true
    vim.v.swapchoice = "q"
  end
end})

local function loadNote(path)
  local absolute = resolve(path)
  assert(fn.filereadable(absolute) == 1, "Cannot read " .. path)
  local buf = fn.bufadd(absolute)
  if not api.nvim_buf_is_loaded(buf) then
    openingBuffer, swapConflict = buf, false
    -- A long swap warning can fill a two-line card and enter the pager before
    -- bufload returns. Only this synchronous, host-driven load suppresses paging.
    local more = vim.o.more
    vim.o.more = false
    local ok, err = pcall(fn.bufload, buf)
    vim.o.more = more
    local conflict = swapConflict or (not ok and tostring(err):find("E325:", 1, true))
    openingBuffer, swapConflict = nil, false
    if conflict then
      -- E325 may leave a half-loaded buffer (and a second swap file). Release
      -- just that attempted load; retrying must run Neovim's swap check again.
      vim.cmd("redraw!")
      if api.nvim_buf_is_valid(buf) and not vim.bo[buf].modified then
        internalChange(api.nvim_buf_delete, buf, {force=false})
      end
      error("Cannot open " .. path .. ": a Vim swap file exists. Close the other editor or recover the file in Vim, then retry.", 0)
    end
    if not ok then error(err, 0) end
  end
  vim.bo[buf].buflisted = true
  if not files[buf] then files[buf], stamps[buf] = absolute, signature(absolute) end
  return buf
end

-- Warm a restored card after the active editor is writable. bufload() reads
-- it without displaying it or disturbing the current window's view or mode.
function Desk.restore(id, path, restore, columns)
  local v = views[id]
  if v and api.nvim_buf_is_loaded(v.buf) then return snapshot(v) end
  if path == "" then return vim.empty_dict() end
  local buf = internalChange(loadNote, path)
  local s = type(restore) == "table" and restore or {}
  restoreMarks(buf, s)
  v = {id=id, buf=buf, view=savedView(s), mode=s.mode or "n", previewWidth=columns}
  views[id] = v
  return snapshot(v)
end

-- Cancel the outer input loop. Executing Normal commands synchronously here
-- would only exit a nested loop and could insert the next physical key.
local settleSequence, pendingSettle = 0, nil
function Desk.settleFocus(sequence)
  local pending = pendingSettle
  if not pending or sequence ~= pending.sequence then return end
  pendingSettle = nil
  if current == pending.card and api.nvim_get_current_buf() == current.buf then
    fn.winrestview(pending.view)
    remember()
    scheduleSnapshot()
  end
end

local function enterNormal(view)
  local keys = "<C-\\><C-N>"
  if view then
    -- Leaving Insert can move the cursor left *after* Desk.focus returns.
    -- Restore the target passage in the same input batch, before user keys.
    settleSequence = settleSequence + 1
    pendingSettle = {sequence=settleSequence, card=current, view=view}
    keys = keys .. "<Cmd>lua Desk.settleFocus(" .. settleSequence .. ")<CR>"
  end
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "in", false)
end

function Desk.pointerNormal()
  if current and mode() ~= "n" then enterNormal() end
end

function Desk.previewColumns(id, columns)
  local v = views[id]
  if not v then return end
  v.previewWidth = columns
  if api.nvim_buf_is_loaded(v.buf) then notify("snapshot", snapshot(v)) end
end

local sourceNS = api.nvim_create_namespace("vimnotes.jot-source")
local sources = {}

local function sourceQuote(buf, row)
  local text = api.nvim_buf_get_lines(buf, row-1, row, false)[1] or ""
  return fn.strcharpart(text, 0, 256)
end

-- An extmark follows edits in the live buffer. The short quote is the
-- fallback for reopening the source in a new Neovim process.
local function captureSource(jot, source)
  local buf = source.buf
  local row, col = source.view.lnum, source.view.col
  local line = api.nvim_buf_get_lines(buf, row-1, row, false)[1] or ""
  col = math.min(col, #line)
  local mark = api.nvim_buf_set_extmark(buf, sourceNS, row-1, col, { right_gravity=true })
  sources[jot] = {buf=buf, mark=mark}
  notify("source", {jot=jot, id=source.id, path=files[buf] and relative(files[buf]) or "",
    row=row, column=col, quote=sourceQuote(buf, row)})
end

local function resolveSource(buf, target)
  local reference = sources[target.jotID]
  if reference and reference.buf == buf then
    local pos = api.nvim_buf_get_extmark_by_id(buf, sourceNS, reference.mark, {})
    if #pos == 2 then return pos[1]+1, pos[2] end
  end
  local quote = target.quote
  if quote and quote:find("%S") and sourceQuote(buf, target.row) ~= quote then
    local bestRow, distance
    local count = api.nvim_buf_line_count(buf)
    for start = 0, count-1, 256 do
      for index, text in ipairs(api.nvim_buf_get_lines(buf, start, math.min(start+256, count), false)) do
        if vim.startswith(text, quote) then
          local diff = math.abs(start+index-target.row)
          if not distance or diff < distance then bestRow, distance = start+index, diff end
        end
      end
    end
    if bestRow then return bestRow, target.column end
  end
  return target.row, target.column
end

local function forgetSource(id)
  local source = sources[id]
  if source and api.nvim_buf_is_valid(source.buf) then
    api.nvim_buf_del_extmark(source.buf, sourceNS, source.mark)
  end
  sources[id] = nil
end

local function seek(v, target)
  if not target or not target.row then return end
  local requestedRow, requestedCol = target.row, target.column
  if target.jotID then requestedRow, requestedCol = resolveSource(v.buf, target) end
  local row = math.min(math.max(1, requestedRow), api.nvim_buf_line_count(v.buf))
  local line = api.nvim_buf_get_lines(v.buf, row-1, row, true)[1] or ""
  local col = math.max(0, math.min(#line, requestedCol or 0))
  while col > 0 and (line:byte(col+1) or 0) >= 128 and (line:byte(col+1) or 0) < 192 do
    col = col - 1
  end
  api.nvim_win_set_cursor(0, {row, col})
  vim.cmd("normal! zz")
  v.view = fn.winsaveview()
  v.initialViewport = v.view
end

local function focus(id, path, restore, insert, normalFocus, jumpToMark, columns, target)
  local v = views[id]
  if v and columns then v.previewWidth = columns end
  local activeMode = mode()
  assert(normalFocus or activeMode == "n" or activeMode == "i",
    "Finish the current Vim command with Esc before switching notes")
  if current and current == v and api.nvim_buf_is_loaded(v.buf) then
    remember()
    if jumpToMark then jumpToMarkedPassage(v) end
    seek(v, target)
    if normalFocus and activeMode ~= "n" then
      current.mode = "n"
      enterNormal(current.view)
    end
    return snapshot(v)
  end
  if current then
    remember()
    if insert and path == "" and not v then
      -- A failed write in the source note must not swallow a fresh capture.
      -- Keep that buffer modified and let the user resolve its conflict.
      local saved, err = pcall(save, current.buf)
      if not saved then
        vim.schedule(function() notify("error", {message="Source note still unsaved. " .. tostring(err)}) end)
      end
    else
      save(current.buf)
    end
    publish(current.buf)
    if target and target.jot and not v then captureSource(id, current) end
  end

  if not v or not api.nvim_buf_is_loaded(v.buf) then
    -- :bdelete / :bwipeout unload the buffer while the card stays on the desk.
    if v and files[v.buf] then path = relative(files[v.buf]) end
    local b, newTopic
    if path and path ~= "" then
      b = loadNote(path)
      newTopic = newTopics[files[b]]
      newTopics[files[b]] = nil
    else
      b = prepareDraft(api.nvim_create_buf(true, false), id)
    end
    local s = type(restore) == "table" and restore or {}
    restoreMarks(b, s)
    if newTopic then s = {line=2, column=0, mode="i"} end
    if target and target.task and drafts[b] then
      api.nvim_buf_set_lines(b, 0, -1, true, {"- [ ] "})
      vim.b[b].vimnotes_task = true
      vim.bo[b].modified = false
      s = {line=1, column=6, mode="i"}
    end
    v = {id = id, buf = b, previewWidth = columns, view = v and v.view or savedView(s),
      mode = v and v.mode or (insert and "i" or s.mode or "n")}
    views[id] = v
  end

  if not vim.bo[v.buf].modified then refresh(v.buf) end
  if normalFocus then v.mode = "n" end
  local wantsInsert = v.mode:sub(1, 1) == "i"
  api.nvim_win_set_buf(0, v.buf)
  fn.winrestview(v.view)
  if jumpToMark then jumpToMarkedPassage(v) end
  seek(v, target)
  if wantsInsert then
    local lineText = api.nvim_get_current_line()
    if (v.view.col or 0) >= #lineText then vim.cmd("startinsert!") else vim.cmd.startinsert() end
  end
  current = v
  v.initialViewport = v.view
  if not wantsInsert and activeMode ~= "n" then enterNormal(v.view) end
  return snapshot(v)
end

-- Neovim applies the destination view once before the host has resized its
-- grid. Reapply the scroll position at the final size, before type-ahead.
function Desk.didResizeView(id)
  local v = current
  if not v or v.id ~= id or not v.initialViewport then return end
  local view = v.initialViewport
  v.initialViewport = nil
  if api.nvim_get_current_buf() ~= v.buf then return end
  -- Fast input can overtake a queued Lua call. Do not snap a cursor that
  -- has already moved back to the previous viewport.
  local now = fn.winsaveview()
  if now.lnum == view.lnum and now.col == view.col then fn.winrestview(view) end
  scheduleSnapshot()
end

function Desk.focus(...)
  changing = true
  local ok, result = pcall(focus, ...)
  changing = false
  if not ok then error(result, 0) end
  scheduleSnapshot()
  return result
end

-- The host calls this after the replacement view is focused, or after flushing
-- the last view. An unnamed empty jot should disappear with its last card.
function Desk.forget(id)
  forgetSource(id)
  local v = views[id]
  if not v then return end
  if current == v then current = nil end
  views[id] = nil
  if drafts[v.buf] then
    for _, other in pairs(views) do
      if other.buf == v.buf then return end
    end
    if api.nvim_buf_is_valid(v.buf) then
      internalChange(api.nvim_buf_delete, v.buf, {force = false})
    end
    drafts[v.buf] = nil
    draftIDs[v.buf] = nil
  end
  journal(id, nil)
end

function Desk.flush()
  remember()
  -- Group once. Calling publish(buf) after every save would scan the entire
  -- desk once per file, even when closing an unchanged workspace.
  local visited = {}
  for _, v in pairs(views) do
    visited[v.buf] = visited[v.buf] or {}
    table.insert(visited[v.buf], v)
  end
  -- Asking &modified of each hidden buffer in isolation makes Neovim
  -- enter its context repeatedly. Get the dirty set in a single native pass.
  local saved = {}
  for _, info in ipairs(fn.getbufinfo({bufmodified=1})) do
    local buf = info.bufnr
    if visited[buf] or files[buf] or drafts[buf] then
      save(buf)
      if visited[buf] then publish(buf, visited[buf]) end
      saved[buf] = true
    end
  end
  for buf, linked in pairs(visited) do
    if not saved[buf] then publish(buf, linked, false) end
  end
  return current and snapshot(current) or vim.empty_dict()
end

local function encodePath(path)
  return (path:gsub("[^%w%-%._~/]", function(c) return ("%%%02X"):format(c:byte()) end))
end

local function relativeLink(fromFile, toFile)
  local from, to = vim.split(vim.fs.dirname(fromFile), "/", {plain=true}),
                   vim.split(toFile, "/", {plain=true})
  local k = 1
  while k <= #from and from[k] == to[k] do k = k + 1 end
  local result = {}
  for _ = k, #from do result[#result + 1] = ".." end
  for i = k, #to do result[#result + 1] = to[i] end
  return encodePath(table.concat(result, "/"))
end

local function isFenced(row, buffer)
  local fence, length
  for start = 0, row - 2, 256 do
    for _, line in ipairs(api.nvim_buf_get_lines(buffer or 0, start, math.min(start + 256, row - 1), false)) do
      local marker, tail = line:match("^ ? ? ?([`~]+)(.*)$")
      if marker and #marker >= 3 and marker == marker:sub(1,1):rep(#marker) then
        if not fence then
          if marker:sub(1,1) ~= "`" or not tail:find("`",1,true) then fence, length = marker:sub(1,1), #marker end
        elseif marker:sub(1,1) == fence and #marker >= length and tail:match("^%s*$") then
          fence = nil
        end
      end
    end
  end
  return fence ~= nil
end

-- Index actions operate on the same buffers as editing. The host supplies the
-- original line as a guard against a stale search result or a concurrent edit.
function Desk.liveEdits()
  local result, seen = {}, {}
  for id, v in pairs(views) do
    local b = v.buf
    if not seen[b] and api.nvim_buf_is_loaded(b) and (drafts[b] or vim.bo[b].modified) then
      seen[b] = true
      table.insert(result, {id=id, path=files[b] and relative(files[b]) or "",
        lines=api.nvim_buf_get_lines(b, 0, -1, true)})
    end
  end
  return result
end

local function checkbox(line)
  local prefix, flag, tail = line:match("^(%s*[-*+]%s+%[)([ xX])(%]%s.*)$")
  if not flag then return end
  return prefix .. (flag == " " and "x" or " ") .. tail
end

function Desk.toggleTask(id, path, row, expected)
  local v = views[id]
  local b = v and v.buf
  if b and api.nvim_buf_is_loaded(b) then
    assert((files[b] and relative(files[b]) or "") == path, "Note changed. Search again.")
  else
    assert(path:lower():match("%.md$") or path:lower():match("%.markdown$"), "Choose a Markdown file.")
    b = internalChange(loadNote, path)
  end
  assert(vim.bo[b].modifiable and not vim.bo[b].readonly, "The task is read-only.")
  ensureUnchanged(b)
  local text = api.nvim_buf_get_lines(b, row-1, row, false)[1]
  assert(text and text == expected and not isFenced(row, b), "This task has changed. Refresh the index.")
  local replacement = assert(checkbox(text), "This line is no longer a task.")
  local column = text:find("%[") -- byte index of the character inside the box, zero-based
  local changed = vim.bo[b].modified
  api.nvim_buf_set_text(b, row-1, column, row-1, column+1, {replacement:sub(column+1, column+1)})
  local ok, err = pcall(save, b)
  if not ok then
    api.nvim_buf_set_text(b, row-1, column, row-1, column+1, {text:sub(column+1, column+1)})
    vim.bo[b].modified = changed
    error(err, 0)
  end
  if current and current.buf == b then remember() end
  publish(b)
  return replacement
end

local function toggleLineTask()
  if not current or isFenced(fn.line(".")) then return end
  local text = api.nvim_get_current_line()
  local replacement = checkbox(text)
  if not replacement then
    local indent, body = text:match("^(%s*)(.*)$")
    replacement = indent .. "- [ ] " .. body:gsub("^[-*+]%s+", "")
  end
  api.nvim_set_current_line(replacement)
  if text:match("^%s*$") then vim.cmd("startinsert!") end
end

function Desk.daily(day)
  assert(day:match("^%d%d%d%d%-%d%d%-%d%d$"), "Invalid date")
  local dir = vim.fs.joinpath(root, "daily")
  if not uv.fs_stat(dir) then
    local ok, err, code = uv.fs_mkdir(dir, 493)
    assert(ok or code == "EEXIST", err)
  end
  dir = assert(uv.fs_realpath(dir))
  assert(inRoot(dir), "Daily folder is outside this workspace")
  local file = vim.fs.joinpath(dir, day .. ".md")
  local fd, err, code = uv.fs_open(file, "wx", 420)
  if fd then
    assert(uv.fs_close(fd))
  elseif code ~= "EEXIST" then error(err, 0) end
  local resolved = resolve(file)
  assert(fn.filereadable(resolved) == 1, "Cannot open today's note.")
  return {path=relative(resolved), created=fd ~= nil}
end

vim.keymap.set("n", "<Space>x", toggleLineTask)
vim.keymap.set("n", "<Space>t", function() notify("task", vim.empty_dict()) end)
vim.keymap.set("n", "<Space>/", function() notify("search", vim.empty_dict()) end)
vim.keymap.set("n", "<Space>d", function() notify("daily", vim.empty_dict()) end)

local function enterHeading(title, link)
  local buf = current.buf
  if drafts[buf] then materialize(buf) end
  local parent = files[buf]
  assert(parent, "The active note has no workspace path")
  if link then
    local path = link:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    assert(not path:match("^[%a][%w+.-]*:") and path:sub(1,1) ~= "/", "Expected a relative note link")
    local target = resolve(vim.fs.joinpath(vim.fs.dirname(parent), path))
    assert(fn.filereadable(target) == 1, "Linked note is missing: " .. path)
    notify("open", {path = relative(target), origin = current.id})
    return
  end
  ensureUnchanged(buf)
  local target = createFile(title, "# " .. title .. "\n\n")
  local label = title:gsub("([%[%]\\])", "\\%1")
  api.nvim_set_current_line("# [" .. label .. "](" .. relativeLink(parent, target) .. ")")
  newTopics[target] = true
  notify("open", {path = relative(target), origin = current.id, created = true})
end

vim.keymap.set("n", "<CR>", function()
  local line = api.nvim_get_current_line()
  local title = line:match("^#%s+(.+)")
  if not current or not title or isFenced(fn.line(".")) then
    vim.cmd("normal! " .. (vim.v.count > 0 and vim.v.count or "") .. "\r")
    return
  end
  local link = title:match("^%[.*%]%((.-)%)%s*$")
  local ok, err = pcall(enterHeading, vim.trim(title), link)
  if not ok then notify("error", {message=tostring(err)}) end
end, {silent=true})

for _, key in ipairs({"h", "j", "k", "l"}) do
  local function navigate() notify("navigate", {direction=key}) end
  vim.keymap.set("n", "<C-W>" .. key, navigate)
  vim.keymap.set("n", "<Space>" .. key, navigate)
  vim.keymap.set("n", "<Space>" .. key:upper(), function() notify("move", {direction=key}) end)
end
vim.keymap.set("n", "<Space>n", function() notify("newPage", vim.empty_dict()) end)
vim.keymap.set("n", "<Space>f", function() notify("maximize", vim.empty_dict()) end)
vim.keymap.set("n", "<Space>.", function() notify("alternate", vim.empty_dict()) end)
vim.keymap.set("n", "<Space><Space>", function() notify("overview", vim.empty_dict()) end)

api.nvim_create_autocmd({"TextChanged","TextChangedI","TextChangedP","CursorMoved","CursorMovedI",
  "WinScrolled","VimResized","WinResized","ModeChanged","BufModifiedSet"}, {group=group, callback=scheduleSnapshot})
-- A Vim :edit or buffer switch replaces the document in the current card.
-- Record the old buffer as well, so :wall/desk shutdown can save hidden edits.
api.nvim_create_autocmd("BufEnter", {group=group, callback=function(args)
  if changing or not current or args.buf == current.buf then return end
  local buf, name = args.buf, api.nvim_buf_get_name(args.buf)
  if drafts[buf] then
    current.buf = buf
  elseif vim.bo[buf].buftype == "" then
    if name == "" then
      prepareDraft(buf, current.id .. "-" .. tostring(buf))
    else
      local ok, path = pcall(resolve, name)
      if not ok then
        local old = current.buf
        vim.schedule(function()
          if api.nvim_get_current_buf() == buf then api.nvim_win_set_buf(0, old) end
          notify("error", {message=tostring(path)})
        end)
        return
      end
      if not files[buf] then files[buf], stamps[buf] = path, signature(path) end
    end
    current.buf = buf
  end
  scheduleSnapshot()
end})

local idleWrite = assert(uv.new_timer())
api.nvim_create_autocmd({"TextChanged","TextChangedI","TextChangedP","InsertLeave"}, {
  group=group, callback=function(args)
    local buf = args.buf
    if changing or not current or current.buf ~= buf then return end
    if drafts[buf] and vim.b[buf].vimnotes_task and api.nvim_buf_line_count(buf) == 1
        and api.nvim_get_current_line():match("^%- %[%s%]%s*$") then
      journal(draftIDs[buf], nil)
      return
    end
    if drafts[buf] then checkpoint(buf) end
    idleWrite:start(1500, 0, vim.schedule_wrap(function()
      if changing or not api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modified then return end
      local ok, err = pcall(save, buf)
      if not ok then notify("error", {message=tostring(err)}) end
    end))
  end,
})

-- The host shows a nonblocking conflict message. Neovim's hit-enter prompt
-- would suspend outstanding RPC requests while the app tries to save.
api.nvim_create_autocmd("FileChangedShell", {group=group, callback=function(args)
  if files[args.buf] then
    vim.v.fcs_choice = ""
    notify("error", {message="File changed on disk: " .. relative(files[args.buf]) .. ". Use :edit! to reload or :write! to keep your edits."})
  end
end})

api.nvim_create_autocmd("BufFilePost", {group=group, callback=function(args)
  if not files[args.buf] then return end
  local name = api.nvim_buf_get_name(args.buf)
  local ok, path = pcall(resolve, name)
  if ok then
    files[args.buf], stamps[args.buf] = path, signature(path)
    publish(args.buf)
  else
    notify("error", {message=tostring(path)})
  end
end})

api.nvim_create_autocmd({"BufReadPost","BufWritePost"}, {group=group, callback=function(args)
  if files[args.buf] then stamps[args.buf] = signature(files[args.buf]) end
  scheduleSnapshot()
end})
api.nvim_create_autocmd("BufWritePre", {group=group, callback=function(args)
  if files[args.buf] and vim.v.cmdbang == 0 then ensureUnchanged(args.buf) end
end})
-- At the outermost editor window, a Vim window corresponds to a desk card.
-- Keep Neovim alive until AppKit has saved the layout and completed the close.
local function discardEdits(buf)
  if drafts[buf] then journal(draftIDs[buf], nil) end
  if not api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modified then return end
  if files[buf] and fn.filereadable(files[buf]) == 1 then
    internalChange(api.nvim_buf_call, buf, function() vim.cmd("silent keepalt edit!") end)
  else
    api.nvim_buf_set_lines(buf, 0, -1, false, {""})
    vim.bo[buf].modified = false
  end
  publish(buf)
end

local function closeView(all, discard)
  if discard then
    local ok, err = pcall(internalChange, function()
      remember()
      if all then
        for _, buf in ipairs(api.nvim_list_bufs()) do
          if files[buf] or drafts[buf] then discardEdits(buf) end
        end
      elseif current then
        -- Another card owns the same live edits. Closing this view leaves the
        -- shared text intact, mirroring :q! with two Vim windows on one buffer.
        local shared = false
        for _, v in pairs(views) do
          if v ~= current and v.buf == current.buf then shared = true; break end
        end
        if not shared then discardEdits(current.buf) end
      end
      if current then fn.winrestview(current.view) end
    end)
    if not ok then notify("error", {message=tostring(err)}); return end
  end
  if all then notify("quit", vim.empty_dict())
  elseif current then notify("closeNote", {id=current.id}) end
end

local noteClose = {quit=true, close=true, wq=true, exit=true, xit=true}
local deskClose = {qall=true, wqall=true, xall=true}
vim.keymap.set("c", "<CR>", function()
  local text = fn.getcmdline()
  if fn.getcmdtype() ~= ":" or not text:match("^%s*%a+!?%s*$") then return "<CR>" end
  local ok, cmd = pcall(api.nvim_parse_cmd, text, {})
  if not ok then return "<CR>" end
  local all = deskClose[cmd.cmd] == true
  if all or (noteClose[cmd.cmd] and #api.nvim_list_wins() == 1) then
    local discard = cmd.bang and (cmd.cmd == "quit" or cmd.cmd == "qall" or cmd.cmd == "close")
    vim.schedule(function() closeView(all, discard) end)
    return "<C-C>"
  end
  return "<CR>"
end, {expr=true})
for _, key in ipairs({"ZZ", "ZQ"}) do
  vim.keymap.set("n", key, function()
    if #api.nvim_list_wins() == 1 then closeView(false, key == "ZQ")
    elseif key == "ZZ" then vim.cmd.xit()
    else vim.cmd("quit!") end
  end)
end

vim.opt.hidden = true
vim.opt.autoread = true
vim.opt.laststatus = 0
vim.opt.showtabline = 0
vim.opt.showmode = false
vim.opt.showcmd = false
vim.opt.ruler = false
vim.opt.cmdheight = 0
vim.opt.signcolumn = "no"
vim.opt.fillchars = {eob=" "}
vim.opt.scrolloff = 0
vim.opt.undofile = true
vim.opt.modeline = false
vim.opt.shortmess:append("I")
vim.cmd("filetype on")

function Desk.appearance(dark)
  vim.o.background = dark and "dark" or "light"
  local fg, bg = dark and "#F0F0ED" or "#262A31", dark and "#171A1E" or "#FFFEFA"
  local accent = dark and "#FFC078" or "#3C5D80"
  api.nvim_set_hl(0, "Normal", {fg=fg, bg=bg, sp=accent})
  api.nvim_set_hl(0, "EndOfBuffer", {fg=bg, bg=bg})
  api.nvim_set_hl(0, "Title", {fg=fg, bold=true})
  api.nvim_set_hl(0, "Underlined", {fg=accent, underline=true, sp=accent})
  local path = {fg=dark and "#A4A39B" or "#626B75"}
  api.nvim_set_hl(0, "@markup.link.markdown_inline", path)
  api.nvim_set_hl(0, "@markup.link.url.markdown_inline", path)
  api.nvim_set_hl(0, "@markup.link.label.markdown_inline", {fg=accent, underline=true, sp=accent})
  api.nvim_set_hl(0, "Visual", {bg=dark and "#454037" or "#D9E5F4"})
  api.nvim_set_hl(0, "Search", {fg=fg, bg=dark and "#615039" or "#E7DDBF"})
  api.nvim_set_hl(0, "CurSearch", {fg=dark and "#251F15" or "#FFFEFA", bg=accent})
end
Desk.appearance(true)

-- Native file actions target the same buffer that the user selected in the sheet.
local function actionBuffer(id)
  assert(current and current.id == id and current.buf == api.nvim_get_current_buf(), "Select the note again.")
  assert(mode() == "n" or mode() == "i", "Press Esc to finish the current Vim command first.")
  local b = current.buf
  local path = files[b]
  if path then
    local entry = uv.fs_lstat(path)
    assert(entry and entry.type == "file" and resolve(path) == path,
      "The original file has moved or been replaced. Reopen it before managing it.")
    ensureUnchanged(b)
  else
    assert(drafts[b], "Select a workspace Markdown note.")
  end
  return b, path
end

local function markdownFilename(input)
  assert(type(input) == "string", "Enter a filename.")
  local name = vim.trim(input)
  assert(name ~= "" and name:sub(1, 1) ~= "." and not name:find("[/\\:%c]"),
    "Choose a visible filename in this folder, without path separators.")
  local lower = name:lower()
  if not lower:match("%.md$") and not lower:match("%.markdown$") then name = name .. ".md" end
  assert(#name <= 255, "That filename is too long.")
  return name
end

-- macOS provides a same-volume atomic move which refuses an existing destination.
-- A preflight existence check followed by fs_rename would overwrite a racing writer.
local function moveExclusive(source, destination)
  local ffi = require("ffi")
  ffi.cdef("int renamex_np(const char *from, const char *to, unsigned int flags);")
  if ffi.C.renamex_np(source, destination, 4 --[[RENAME_EXCL]]) ~= 0 then
    local errno = ffi.errno()
    if errno == 17 then error("A file with that name already exists.", 0) end
    error("Could not rename " .. vim.fs.basename(source) .. " (system error " .. errno .. ").", 0)
  end
end

-- Only consider standalone links in the form written by enterHeading.
-- Other Markdown and notes outside the current desk belong to the author.
local function topicEdits(old, dest)
  local visited, edits = {}, {}
  for _, v in pairs(views) do
    local b, parent = v.buf, files[v.buf]
    if parent and parent ~= old and not visited[b] and api.nvim_buf_is_loaded(b) then
      visited[b] = true
      local from, to = relativeLink(parent, old), relativeLink(parent, dest)
      local changes = {}
      for row, line in ipairs(api.nvim_buf_get_lines(b, 0, -1, false)) do
        local start, path, stop = line:match("^# %[.*%]%(()(.-)()%)%s*$")
        if path == from and not isFenced(row, b) then
          changes[#changes+1] = {row=row-1, start=start-1, stop=stop-1}
        end
      end
      if #changes > 0 then
        ensureUnchanged(b)
        assert(not vim.bo[b].modified and vim.bo[b].modifiable and not vim.bo[b].readonly,
          "Save edits in " .. relative(parent) .. " before updating its links.")
        edits[#edits+1] = {buf=b, changes=changes, path=to}
      end
    end
  end
  return edits
end

local function applyTopicEdits(edits)
  for _, edit in ipairs(edits) do
    local b = edit.buf
    ensureUnchanged(b)
    for _, range in ipairs(edit.changes) do
      api.nvim_buf_set_text(b, range.row, range.start, range.row, range.stop, {edit.path})
    end
    save(b)
    publish(b)
  end
end

function Desk.rename(id, input, updateTopics)
  local b, old = actionBuffer(id)
  local name = markdownFilename(input)
  local edits
  remember()
  if not old then
    materialize(b, name)
  else
    local dest = vim.fs.joinpath(vim.fs.dirname(old), name)
    if old ~= dest then
      for _, buf in ipairs(api.nvim_list_bufs()) do
        assert(buf == b or not api.nvim_buf_is_loaded(buf) or api.nvim_buf_get_name(buf) ~= dest,
          "Another open buffer already uses that name.")
      end
      if updateTopics then edits = topicEdits(old, dest) end
      save(b)
      moveExclusive(old, dest)
      local ok, err = pcall(api.nvim_buf_set_name, b, dest)
      if not ok then
        local restored = pcall(moveExclusive, dest, old)
        if not restored then error("The file is now at " .. relative(dest) .. ". Reopen it to continue.", 0) end
        error(err, 0)
      end
      -- A previously unloaded view may retain a different buffer handle.
      for buf, path in pairs(files) do
        if path == old then files[buf], stamps[buf] = dest, signature(dest) end
      end
      files[b], stamps[b] = dest, signature(dest)
      adoptFile(b)
    end
  end
  publish(b)
  local result = snapshot(current)
  result.previousPath = old and relative(old) or ""
  if edits then
    local ok, err = pcall(applyTopicEdits, edits)
    if not ok then result.linkWarning = "Renamed the file. Some links need attention: " .. tostring(err) end
  end
  return result
end

function Desk.prepareTrash(id)
  local b = actionBuffer(id)
  save(b)
  local path = files[b]
  if not path then return {path = ""} end
  ensureUnchanged(b)
  local s = assert(uv.fs_stat(path))
  return {path = relative(path), device=s.dev, inode=s.ino, size=s.size, sec=s.mtime.sec, nsec=s.mtime.nsec}
end

-- Called only after Finder has moved the file (or for an empty unnamed draft).
-- Forget each view and the underlying buffers before another flush/idle save.
function Desk.didTrash(id, path)
  assert(current and current.id == id, "The selected note changed.")
  local b = current.buf
  local old = files[b]
  assert((old and relative(old) or "") == path, "The selected file changed.")
  local removed, buffers = {}, {[b] = true}
  if old then
    for buf, file in pairs(files) do if file == old then buffers[buf] = true end end
  end
  internalChange(function()
    for buf in pairs(buffers) do
      if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, {force=true}) end
    end
  end)
  for viewID, v in pairs(views) do
    if buffers[v.buf] then
      forgetSource(viewID)
      journal(viewID, nil)
      removed[#removed + 1] = viewID
      views[viewID] = nil
    end
  end
  for buf in pairs(buffers) do
    drafts[buf], files[buf], stamps[buf] = nil, nil, nil
  end
  if old then newTopics[old] = nil end
  current = nil
  return removed
end
