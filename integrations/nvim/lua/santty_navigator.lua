-- Seamless Ctrl-h/j/k/l navigation across Neovim splits and Santty panes.
-- Communicates over $SANTTY_NAV_SOCK (or discovers nav.*.sock beside
-- $SANTTY_CONTROL_SOCKET for long-lived local Herdr shells) using $SANTTY_PANE_ID.
-- Falls back to plain `wincmd` outside Santty.

local M = {}

local pane = vim.env.SANTTY_PANE_ID
local DIRECTIONS = { h = "left", j = "down", k = "up", l = "right" }

local uv = vim.uv or vim.loop
local channel = nil
local claiming = false
local reconnect_timer = nil
local reconnect_delay_ms = 500
local MAX_RECONNECT_DELAY_MS = 5000

local function stop_reconnect_timer()
  if reconnect_timer then
    pcall(function()
      reconnect_timer:stop()
      reconnect_timer:close()
    end)
    reconnect_timer = nil
  end
  reconnect_delay_ms = 500
end

local function candidate_socks()
  local explicit = vim.env.SANTTY_NAV_SOCK
  if explicit and explicit ~= "" then
    return { explicit }
  end
  -- Fallback for long-lived local Herdr shells started before SANTTY_NAV_SOCK existed.
  -- Remote Herdr shells never receive SANTTY_CONTROL_SOCKET, so this stays strictly local.
  local ctrl = vim.env.SANTTY_CONTROL_SOCKET
  if not ctrl or ctrl == "" then
    return {}
  end
  local dir = vim.fn.fnamemodify(ctrl, ":h")
  local matches = vim.fn.glob(dir .. "/nav.*.sock", false, true)
  table.sort(matches, function(a, b)
    local a_dev = a:match("%.dev%.sock$") ~= nil
    local b_dev = b:match("%.dev%.sock$") ~= nil
    if a_dev ~= b_dev then
      return not a_dev
    end
    return a < b
  end)
  return matches
end

local function under_santty()
  if not pane or pane == "" then
    return false
  end
  local explicit = vim.env.SANTTY_NAV_SOCK
  if explicit and explicit ~= "" then
    return true
  end
  local ctrl = vim.env.SANTTY_CONTROL_SOCKET
  return ctrl ~= nil and ctrl ~= ""
end

local schedule_reconnect

local function connect()
  for _, path in ipairs(candidate_socks()) do
    local ok, chan = pcall(vim.fn.sockconnect, "pipe", path, {
      on_data = function(id, data)
        if id == channel and data[1] == "" and #data == 1 then
          channel = nil
          if claiming then
            schedule_reconnect()
          end
        end
      end,
    })
    if ok and chan ~= 0 then
      stop_reconnect_timer()
      return chan
    end
  end
  return nil
end

local function write(payload)
  if not channel then
    return false
  end
  local ok, sent = pcall(vim.fn.chansend, channel, vim.fn.json_encode(payload) .. "\n")
  return ok and sent > 0
end

local function claim()
  return { cmd = "setvim", pane = pane, vim = true, hold = true }
end

local function send(payload)
  if not under_santty() then
    return false
  end
  if write(payload) then
    return true
  end

  if channel then
    pcall(vim.fn.chanclose, channel)
    channel = nil
  end
  channel = connect()
  if not channel then
    if claiming then
      schedule_reconnect()
    end
    return false
  end
  if claiming and payload.cmd ~= "setvim" then
    write(claim())
  end
  return write(payload)
end

-- Re-establish the held connection automatically after Santty restarts while
-- long-lived Herdr Neovim sessions remain running in the background.
schedule_reconnect = function()
  if not claiming or not under_santty() or channel ~= nil or reconnect_timer ~= nil then
    return
  end
  local timer = uv.new_timer()
  if not timer then
    return
  end
  reconnect_timer = timer
  local delay = reconnect_delay_ms
  reconnect_delay_ms = math.min(reconnect_delay_ms * 2, MAX_RECONNECT_DELAY_MS)
  timer:start(
    delay,
    0,
    vim.schedule_wrap(function()
      if reconnect_timer == timer then
        reconnect_timer = nil
      end
      pcall(function()
        timer:stop()
        timer:close()
      end)
      if not claiming or channel ~= nil then
        return
      end
      send(claim())
    end)
  )
end

local function resolve_host_win(win)
  local seen = {}
  while win and win ~= 0 and not seen[win] do
    seen[win] = true
    local cfg = vim.api.nvim_win_get_config(win)
    if cfg.relative == "" then
      return win
    end
    if cfg.relative == "win" and cfg.win and vim.api.nvim_win_is_valid(cfg.win) then
      win = cfg.win
    else
      return nil
    end
  end
  return nil
end

local function focus_win(target_win, in_term_mode)
  if target_win == 0 or not vim.api.nvim_win_is_valid(target_win) then
    return
  end
  if in_term_mode then
    vim.schedule(function()
      if vim.api.nvim_win_is_valid(target_win) then
        vim.api.nvim_set_current_win(target_win)
      end
    end)
  else
    vim.api.nvim_set_current_win(target_win)
  end
end

function M.navigate(key)
  local cur = vim.api.nvim_get_current_win()
  local cfg = vim.api.nvim_win_get_config(cur)
  local in_term_mode = vim.api.nvim_get_mode().mode == "t"

  if cfg.relative ~= "" then
    -- Floating windows anchored to a tiled host split (e.g. Snacks Explorer's
    -- sidebar floats over `snacks_layout_box`) cause `:wincmd h/j/k/l` to jump
    -- back to the previous normal window instead of respecting their visual edge.
    -- Resolve direction from the underlying host split instead.
    local host = resolve_host_win(cur)
    if host then
      local host_nr = vim.fn.win_id2win(host)
      local target_nr = vim.api.nvim_win_call(host, function()
        return vim.fn.winnr(key)
      end)
      if target_nr == host_nr then
        send({ cmd = "focus", dir = DIRECTIONS[key], pane = pane })
      else
        focus_win(vim.fn.win_getid(target_nr), in_term_mode)
      end
      return
    end

    -- Standalone floating overlays (e.g. Snacks.lazygit(), floating terminals,
    -- Lazy/Mason popups): hand off directly to Santty so Ctrl-hjkl crosses out
    -- to adjacent Santty panes while keeping the overlay open and interactive.
    if under_santty() then
      send({ cmd = "focus", dir = DIRECTIONS[key], pane = pane })
      return
    end

    -- Outside Santty, preserve terminal passthrough for floating terminals.
    if in_term_mode then
      vim.api.nvim_feedkeys(vim.keycode("<C-" .. key .. ">"), "n", false)
      return
    end
  end

  local from = vim.fn.winnr()
  local target_nr = vim.fn.winnr(key)
  if target_nr == from then
    send({ cmd = "focus", dir = DIRECTIONS[key], pane = pane })
  elseif in_term_mode then
    vim.schedule(function()
      vim.cmd("wincmd " .. key)
    end)
  else
    vim.cmd("wincmd " .. key)
  end
end

local function set_vim(on)
  claiming = on
  if on then
    send(claim())
  else
    stop_reconnect_timer()
    send({ cmd = "setvim", pane = pane, vim = false })
  end
end

local function bind_terminal_buffer(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for key, dir in pairs(DIRECTIONS) do
    vim.keymap.set("t", "<C-" .. key .. ">", function()
      M.navigate(key)
    end, { buffer = buf, silent = true, desc = "Santty: move " .. dir })
  end
end

function M.setup(opts)
  opts = opts or {}

  local group = vim.api.nvim_create_augroup("SanttyNavigator", { clear = true })
  vim.api.nvim_create_autocmd({ "VimEnter", "VimResume" }, {
    group = group,
    callback = function()
      set_vim(true)
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      if claiming and not channel then
        stop_reconnect_timer()
        send(claim())
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "VimLeave", "VimSuspend" }, {
    group = group,
    callback = function()
      set_vim(false)
    end,
  })
  if vim.v.vim_did_enter == 1 then
    set_vim(true)
  end

  if opts.default_mappings ~= false then
    for key, dir in pairs(DIRECTIONS) do
      vim.keymap.set({ "n", "t" }, "<C-" .. key .. ">", function()
        M.navigate(key)
      end, { silent = true, desc = "Santty: move " .. dir })
    end

    -- Override Snacks.terminal / Snacks.lazygit buffer-local <C-h/j/k/l>
    -- mappings after snacks.win finishes attaching them to the terminal buffer.
    vim.api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = "snacks_terminal",
      callback = function(ev)
        vim.schedule(function()
          bind_terminal_buffer(ev.buf)
        end)
      end,
    })
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "snacks_terminal" then
        bind_terminal_buffer(buf)
      end
    end
  end
end

return M
