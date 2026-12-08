-- shoji inside Neovim: a live page (WebKit, scripts running) in an editor window.
--
-- `shoji --embed` renders the page off-screen and sends frames here; they go to the
-- terminal through nvim_ui_send and show through unicode placeholders, so the page
-- scrolls, splits and moves with its window like text. The protocol is in
-- docs/neovim.md; this file is the editor side of it and changes with it.
--
--   vim.opt.runtimepath:append("<shoji checkout>/nvim")
--   require("shoji").setup({})
--   :Shoji https://example.com        or  require("shoji").open(url_or_file [, { file = path }])
--   require("shoji").attach(buf, path, { file = path })   -- show a local HTML file in `buf`
--
-- In a page: keys go to it only while a text field in it has focus, as in a browser
-- (Esc leaves the field; Ctrl/Cmd keys always stay Neovim's; i forces typing for pages
-- without fields). Otherwise j/k scroll, Ctrl+D/U a screen, gg/G, r reload, b/f
-- back/forward, o new address, q close. Only clicks that land on the page go to it.
-- An agent can drive the same page: shoji ctl --name <b:shoji of the buffer> text / click …
--
-- Needs Neovim with nvim_ui_send and a terminal with kitty graphics + unicode
-- placeholders (Ghostty, kitty).
local M = {}

local config = {
  bin = nil,          -- path of the shoji binary (default: on PATH, else this checkout's release build)
  editor_win = nil,   -- function() -> window :Shoji / open() should use (default: the current window)
  close = nil,        -- function(buf): what `q` does (default: delete the buffer)
  file_hint = nil,    -- extra text in the window bar of a local file's page, e.g. "Space m q code"
  cell_size = nil,    -- function() -> cell width, cell height in pixels (default: asks the terminal)
  command = true,     -- create :Shoji
}

-- the kitty protocol's row/column diacritics, in order (0, 1, 2, …)
local DIACRITICS = vim.split("0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244", ",")
for i, hex in ipairs(DIACRITICS) do DIACRITICS[i] = vim.fn.nr2char(tonumber(hex, 16)) end
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)

local ns = vim.api.nvim_create_namespace("shoji")
local next_id = 0xEE0000 + (vim.fn.getpid() % 0x100) * 0x100   -- image ids (also the placeholder colour)
local pages = {}   -- [buf] = { job, id, name, target, file, cols, rows, typing, status }
local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")   -- <checkout>/nvim/lua/shoji.lua

---The shoji binary, or nil when there is none.
function M.bin()
  if config.bin then return vim.fn.executable(config.bin) == 1 and config.bin or nil end
  local found = vim.fn.exepath("shoji")
  if found ~= "" then return found end
  local dev = repo .. "/.build/release/shoji"
  return vim.fn.executable(dev) == 1 and dev or nil
end

---Send one protocol message to the page of `buf`.
function M.send(buf, msg)
  local s = pages[buf]
  if s and s.job then pcall(vim.fn.chansend, s.job, vim.json.encode(msg) .. "\n") end
end
local send = M.send

-- Cell size in pixels: from the terminal (TIOCGWINSZ), as Snacks does when it's there.
local cell
local function cell_size()
  if config.cell_size then return config.cell_size() end
  if cell then return cell[1], cell[2] end
  local snacks = package.loaded["snacks"] and rawget(_G, "Snacks")
  if snacks then
    local ok, sz = pcall(function() return snacks.image.terminal.size() end)
    if ok and sz and sz.cell_width then return sz.cell_width, sz.cell_height end
  end
  local w, h = 9, 18
  pcall(function()
    local ffi = require("ffi")
    ffi.cdef([[
      typedef struct { unsigned short row, col, xpixel, ypixel; } shoji_winsize;
      int ioctl(int, unsigned long, ...);
    ]])
    local req = vim.fn.has("linux") == 1 and 0x5413 or 0x40087468   -- TIOCGWINSZ
    local ws = ffi.new("shoji_winsize")
    if ffi.C.ioctl(1, req, ws) == 0 and ws.xpixel > 0 and ws.col > 0 and ws.row > 0 then
      w, h = ws.xpixel / ws.col, ws.ypixel / ws.row
    end
  end)
  cell = { w, h }
  return w, h
end

-- Fill the window with placeholders for this image: row/column in diacritics,
-- the image id as the foreground colour. The terminal draws the image there.
local function grid(buf, win, force)
  local s = pages[buf]
  if not s or not vim.api.nvim_win_is_valid(win) then return end
  local cols = math.min(vim.api.nvim_win_get_width(win), #DIACRITICS)
  local rows = math.min(vim.api.nvim_win_get_height(win), #DIACRITICS)
  if cols == s.cols and rows == s.rows and not force then return end
  s.cols, s.rows = cols, rows
  local lines = {}
  for r = 1, rows do
    local line = {}
    for c = 1, cols do line[#line + 1] = PLACEHOLDER .. DIACRITICS[r] .. DIACRITICS[c] end
    lines[r] = table.concat(line)
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_row = rows, hl_group = "ShojiImage" .. s.id, hl_eol = false })
  local cw, ch = cell_size()
  send(buf, { cmd = "resize", cols = cols, rows = rows, cellWidth = cw, cellHeight = ch })
end

local function winbar(buf)
  local s = pages[buf]
  if not s then return end
  local st = s.status or {}
  local hint = s.file and (config.file_hint and config.file_hint .. " · " or "") or "o address · "
  local mode = s.typing and "%#DiagnosticWarn# ● typing into the page · Esc stops %*"
    or ("%#Comment# click a field to type · " .. hint .. "j/k scroll · b/f back/fwd · r reload %*")
  local title = (st.title and st.title ~= "") and st.title or (st.url or "")
  local text = (st.loading and "⟳ " or "󰖟 ") .. title:gsub("%%", "%%%%") .. "%#Comment#  " .. (st.url or ""):gsub("%%", "%%%%") .. "%*"
  for _, w in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_set_option_value("winbar", " " .. text .. "%=" .. mode, { scope = "local", win = w })
  end
end

local function stop_typing(buf)
  if pages[buf] and pages[buf].typing then pages[buf].typing = false; winbar(buf) end
end

-- Window look for a page: only this buffer in this window (setlocal)
local function win_opts(win)
  for opt, val in pairs({ number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0",
    statuscolumn = "", list = false, wrap = false, cursorline = false, colorcolumn = "", spell = false,
    scrolloff = 0, sidescrolloff = 0 }) do
    vim.api.nvim_set_option_value(opt, val, { scope = "local", win = win })
  end
end

-- Start the page's WebKit process (only while the buffer is visible)
local function start(buf)
  local s = pages[buf]
  local win = vim.fn.bufwinid(buf)
  if not s or s.job or win == -1 then return end
  local partial = ""
  local args = { s.bin, "--embed", "--image-id", tostring(s.id), "--name", s.name, s.target }
  -- a local file stays offline (every web address blocked); an address opened with
  -- :Shoji / open() is online on purpose
  if s.file then table.insert(args, 2, "--offline") end
  s.job = vim.fn.jobstart(args, {
    on_stdout = function(_, data)
      data[1] = partial .. data[1]
      partial = table.remove(data)
      for _, line in ipairs(data) do
        local ok, ev = pcall(vim.json.decode, line)
        if ok and type(ev) == "table" and pages[buf] then
          if ev.ui then pcall(vim.api.nvim_ui_send, ev.ui)
          elseif ev.status then pages[buf].status = ev.status; winbar(buf)
          elseif ev.focus then                                   -- a text field got/lost focus: type into it
            pages[buf].typing = ev.focus.editable == true and vim.api.nvim_get_current_buf() == buf
            winbar(buf)
          elseif ev.ready then                                   -- now it can hear its size
            local w = vim.fn.bufwinid(buf)
            if w ~= -1 then grid(buf, w, true) end
          end
        end
      end
    end,
    on_exit = function() if pages[buf] then pages[buf].job = nil end end,
  })
  grid(buf, win, true)
end

-- Stop it (the buffer stays; showing it again starts a fresh one)
local function stop(buf)
  local s = pages[buf]
  if not (s and s.job) then return end
  local job = s.job
  s.job, s.cols, s.rows = nil, 0, 0
  pcall(vim.fn.chanclose, job, "stdin")                        -- shoji removes its image and exits
  vim.defer_fn(function() pcall(vim.fn.jobstop, job) end, 1500)
end

local MAPS = { "<LeftMouse>", "<LeftRelease>", "<LeftDrag>", "<ScrollWheelDown>", "<ScrollWheelUp>",
  "<2-LeftMouse>", "j", "k", "<Down>", "<Up>", "<C-d>", "<C-u>", "<PageDown>", "<PageUp>", "gg", "G",
  "r", "b", "f", "q", "i", "o" }

local function close(buf)
  if config.close then return config.close(buf) end
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

---Turn `buf` into a live page of `target` (a URL, or a file path).
---opts.file: the local file shown; the page is then offline and reloads when the file
---(or an SVG/CSS/JS/image next to it) changes. Returns false when shoji isn't there.
function M.attach(buf, target, opts)
  local bin = M.bin()
  if not bin then return false end
  local file = opts and opts.file
  next_id = next_id + 1
  local id = next_id
  pages[buf] = { bin = bin, id = id, name = "nvim-" .. vim.fn.getpid() .. "-" .. buf, target = target, file = file,
    cols = 0, rows = 0, typing = false, status = { url = target } }
  local s = pages[buf]
  vim.bo[buf].buftype, vim.bo[buf].modifiable = "nowrite", true   -- never written over the file
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "shoji"
  vim.b[buf].shoji = s.name
  vim.api.nvim_set_hl(0, "ShojiImage" .. id, { fg = string.format("#%06x", id), nocombine = true })

  -- mouse: cells -> the page (col/row; shoji turns them into page pixels).
  -- Only clicks that land on the page go to it; anything else (a file's tab, another
  -- window, the window bar) is Neovim's own click, as usual.
  local function at(kind, key)
    return function()
      local m = vim.fn.getmousepos()
      if m.winid == 0 or m.line == 0 or vim.api.nvim_win_get_buf(m.winid) ~= buf then return key end
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(m.winid) then return end
        if m.winid ~= vim.api.nvim_get_current_win() then vim.api.nvim_set_current_win(m.winid) end
        -- the buffer line is the grid row (the window bar doesn't count)
        send(buf, { cmd = "mouse", kind = kind, col = m.wincol - 1, row = m.line - 1 })
      end)
      -- typing switches on when the page reports a focused text field (not on any click)
      return ""
    end
  end
  local function map(lhs, rhs, expr) vim.keymap.set("n", lhs, rhs, { buffer = buf, expr = expr, desc = "which_key_ignore" }) end
  map("<LeftMouse>", at("press", "<LeftMouse>"), true)
  map("<LeftRelease>", at("release", "<LeftRelease>"), true)
  map("<LeftDrag>", at("move", "<LeftDrag>"), true)
  map("<ScrollWheelDown>", at("wheeldown", "<ScrollWheelDown>"), true)
  map("<ScrollWheelUp>", at("wheelup", "<ScrollWheelUp>"), true)
  map("<2-LeftMouse>", at("press", "<2-LeftMouse>"), true)
  -- reading keys (when not typing into the page)
  local function cmd(t) return function() send(buf, t) end end
  map("j", cmd({ cmd = "scroll", dy = 80 }))
  map("k", cmd({ cmd = "scroll", dy = -80 }))
  map("<Down>", cmd({ cmd = "scroll", dy = 80 }))
  map("<Up>", cmd({ cmd = "scroll", dy = -80 }))
  map("<C-d>", cmd({ cmd = "scroll", pages = 1 }))
  map("<C-u>", cmd({ cmd = "scroll", pages = -1 }))
  map("<PageDown>", cmd({ cmd = "scroll", pages = 1 }))
  map("<PageUp>", cmd({ cmd = "scroll", pages = -1 }))
  map("gg", cmd({ cmd = "scroll", to = "top" }))
  map("G", cmd({ cmd = "scroll", to = "bottom" }))
  map("r", cmd({ cmd = "reload", wait = false }))
  map("b", cmd({ cmd = "back", wait = false }))
  map("f", cmd({ cmd = "forward", wait = false }))
  map("q", function() close(buf) end)
  map("i", function() s.typing = true; winbar(buf) end)
  map("o", function()
    vim.ui.input({ prompt = "Address: ", default = (s.status or {}).url }, function(u)
      if u and u ~= "" then send(buf, { cmd = "open", url = u, wait = false }) end
    end)
  end)

  -- a local file: reload when it (or an SVG/CSS/JS/image next to it) changes
  if file then
    local w, timer = vim.uv.new_fs_event(), vim.uv.new_timer()
    s.watch, s.timer = w, timer
    local name = vim.fn.fnamemodify(file, ":t")
    w:start(vim.fn.fnamemodify(file, ":h"), {}, function(_, fname)
      if fname and (fname == name or fname:match("%.svg$") or fname:match("%.css$") or fname:match("%.js$")
        or fname:match("%.png$") or fname:match("%.jpe?g$")) then
        timer:stop()
        timer:start(300, 0, vim.schedule_wrap(function() send(buf, { cmd = "reload", wait = false }) end))
      end
    end)
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do win_opts(win) end
  winbar(buf)
  start(buf)
  return true
end

---Back to a plain buffer (the page's process stops; maps and window bar go).
function M.detach(buf)
  local s = pages[buf]
  if not s then return end
  stop(buf)
  if s.watch then pcall(function() s.watch:stop(); s.watch:close(); s.timer:close() end) end
  for _, lhs in ipairs(MAPS) do pcall(vim.keymap.del, "n", lhs, { buffer = buf }) end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.b[buf].shoji = nil
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      vim.api.nvim_set_option_value("winbar", nil, { scope = "local", win = w })
    end
  end
  pages[buf] = nil
end

---Any URL or file in a new buffer, in config.editor_win() or the current window.
---opts as for attach: { file = path } keeps a local file offline and reloads it on change.
function M.open(target, opts)
  if not target or target == "" then return end
  if not M.bin() then
    return vim.notify("shoji isn't built or on PATH (swift build -c release in its checkout)", vim.log.levels.WARN)
  end
  local buf = vim.api.nvim_create_buf(true, true)
  pcall(vim.api.nvim_buf_set_name, buf, "shoji://" .. target)
  local win = config.editor_win and config.editor_win()
  if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_set_current_win(win) end
  vim.api.nvim_win_set_buf(0, buf)
  M.attach(buf, target, opts)
  vim.cmd("stopinsert")
  return buf
end

-- Typing into the page: every key goes to it, except Esc (stop typing) and
-- Ctrl/Cmd keys (Neovim's: moving between windows…).
local KEYS = {
  [vim.keycode("<CR>")] = "Enter", [vim.keycode("<Tab>")] = "Tab", [vim.keycode("<BS>")] = "Backspace",
  [vim.keycode("<Del>")] = "Delete", [vim.keycode("<Up>")] = "Up", [vim.keycode("<Down>")] = "Down",
  [vim.keycode("<Left>")] = "Left", [vim.keycode("<Right>")] = "Right", [vim.keycode("<Home>")] = "Home",
  [vim.keycode("<End>")] = "End", [vim.keycode("<PageUp>")] = "PageUp", [vim.keycode("<PageDown>")] = "PageDown",
}
local function on_key(key, typed)
  local buf = vim.api.nvim_get_current_buf()
  local s = pages[buf]
  if not (s and s.typing) then return end
  -- right after a click Neovim reports the next key with an empty "typed", or with
  -- the leftover mouse codes in front of it: use the key that follows them
  if not typed or typed == "" then typed = key end
  while typed and #typed > 3 and typed:byte(1) == 0x80 do typed = typed:sub(4) end
  if not typed or typed == "" then return end
  if vim.fn.mode() ~= "n" then return end
  if typed == vim.keycode("<Esc>") then
    vim.schedule(function() stop_typing(buf); send(buf, { cmd = "blur" }) end)
    return ""
  end
  if KEYS[typed] then send(buf, { cmd = "key", key = KEYS[typed] }); return "" end
  local b = typed:byte(1)
  if b == 0x80 or b < 0x20 then return end   -- Ctrl/Cmd keys, mouse: always Neovim's
  send(buf, { cmd = "type", text = typed })
  return ""
end

local did_setup = false
---Call once. opts: see `config` at the top of this file.
function M.setup(opts)
  config = vim.tbl_extend("force", config, opts or {})
  if did_setup then return M end
  did_setup = true
  vim.on_key(on_key, vim.api.nvim_create_namespace("shoji.typing"))

  local group = vim.api.nvim_create_augroup("shoji", {})
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinResized", "VimResized" }, {
    group = group,
    callback = function(ev)
      if ev.event == "VimResized" then cell = nil end      -- the font size may have changed
      for buf in pairs(pages) do
        if vim.api.nvim_buf_is_valid(buf) then
          for _, w in ipairs(vim.fn.win_findbuf(buf)) do win_opts(w); grid(buf, w) end
          start(buf)                       -- shown again: start its page
          winbar(buf)
        end
      end
    end,
  })
  -- Hidden (no window shows it): stop its WebKit process to free the memory
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    callback = function(ev)
      local buf = ev.buf
      vim.schedule(function()
        if pages[buf] and #vim.fn.win_findbuf(buf) == 0 then stop(buf) end
      end)
    end,
  })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    group = group,
    callback = function(ev) stop_typing(ev.buf) end,
  })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = group,
    callback = function(ev) M.detach(ev.buf) end,
  })
  if config.command then
    vim.api.nvim_create_user_command("Shoji", function(o) M.open(o.args) end,
      { nargs = "?", complete = "file", desc = "Live browser in this window" })
  end
  return M
end

return M
