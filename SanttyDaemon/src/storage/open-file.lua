local path, line, col = ...
local function canonical(p)
  if not p or p == '' then return '' end
  return vim.fn.resolve(vim.fn.fnamemodify(p, ':p'))
end
local function is_floating(win)
  local cfg = vim.api.nvim_win_get_config(win)
  return cfg and cfg.relative ~= nil and cfg.relative ~= ''
end
local function is_normal_editor_win(win)
  if is_floating(win) then return false end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].buftype == ''
end
local target_real = canonical(path)
local wins = vim.api.nvim_tabpage_list_wins(0)
local chosen = nil
for _, w in ipairs(wins) do
  if not is_floating(w) then
    local buf = vim.api.nvim_win_get_buf(w)
    if canonical(vim.api.nvim_buf_get_name(buf)) == target_real then
      chosen = w
      break
    end
  end
end
if not chosen then
  local cur = vim.api.nvim_get_current_win()
  if is_normal_editor_win(cur) then
    chosen = cur
  else
    for _, w in ipairs(wins) do
      if is_normal_editor_win(w) then
        chosen = w
        break
      end
    end
  end
end
local mode = vim.api.nvim_get_mode().mode
if mode:sub(1, 1) == 'i' or mode:sub(1, 1) == 't' then
  vim.cmd('stopinsert')
end
if chosen then
  vim.api.nvim_set_current_win(chosen)
else
  for _, w in ipairs(wins) do
    if not is_floating(w) then
      vim.api.nvim_set_current_win(w)
      break
    end
  end
  vim.cmd('vsplit')
end
local cur_buf = vim.api.nvim_get_current_buf()
if canonical(vim.api.nvim_buf_get_name(cur_buf)) ~= target_real then
  local escaped = vim.fn.fnameescape(path)
  if vim.bo[cur_buf].modified and not vim.o.hidden then
    vim.cmd('split ' .. escaped)
  else
    vim.cmd('edit ' .. escaped)
  end
end
if line and line > 0 then
  local max_line = math.max(1, vim.api.nvim_buf_line_count(0))
  local target_line = math.min(line, max_line)
  local line_text = vim.api.nvim_buf_get_lines(0, target_line - 1, target_line, false)[1] or ''
  local target_col = 0
  if col and col > 0 then
    target_col = math.min(math.max(0, col - 1), math.max(0, #line_text - 1))
  end
  vim.api.nvim_win_set_cursor(0, { target_line, target_col })
  pcall(vim.cmd, 'normal! zvzz')
end
return true
