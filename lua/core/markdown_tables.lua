local width = vim.api.nvim_strwidth
local query = vim.treesitter.query.parse('markdown', '(pipe_table) @table')
local highlights = vim.treesitter.query.get('markdown_inline', 'highlights')

-- Virtual lines don't inherit buffer highlights or conceal. Apply the same inline
-- Markdown query before measuring the cell, so hidden link URLs don't take space.
local function cell(text)
  text = vim.trim(text):gsub('\\|', '|'):gsub('%s+', ' ')
  if not text:find('%p') then return { text = text, styles = {} } end
  local parser = vim.treesitter.get_string_parser(text, 'markdown_inline')
  local root = parser:parse()[1]:root()
  local styles, conceal = {}, {}
  for id, node, meta in highlights:iter_captures(root, text) do
    local name = highlights.captures[id]
    local replacement = meta.conceal or (meta[id] or {}).conceal
    if replacement or name:match('^markup%.') then
      local range = vim.treesitter.get_range(node, text, meta[id])
      for i = range[3] + 1, range[6] do
        if replacement then
          conceal[i] = i == range[3] + 1 and replacement or ''
        else
          styles[i] = name == 'markup.raw' and 'RenderMarkdownCodeInline' or '@' .. name .. '.markdown_inline'
        end
      end
    end
  end
  parser:destroy()
  local visible, groups, pos = {}, {}, 0
  for i = 1, #text do
    local s = conceal[i] or text:sub(i, i)
    visible[i] = s
    for j = 1, #s do groups[pos + j] = styles[i] end
    pos = pos + #s
  end
  return { text = table.concat(visible), styles = groups }
end

local function wrap(text, limit)
  local lines, line = {}, ''
  for word in text:gmatch('%S+') do
    if line ~= '' and width(line .. ' ' .. word) <= limit then
      line = line .. ' ' .. word
    else
      if line ~= '' then lines[#lines + 1] = line end
      line = word
      if width(word) > limit then
        line = ''
        for _, char in ipairs(vim.fn.split(word, [[\zs]])) do
          if width(line .. char) > limit then
            lines[#lines + 1], line = line, ''
          end
          line = line .. char
        end
      end
    end
  end
  lines[#lines + 1] = line
  return lines
end

local function render(buf, node, available, marks, config)
  local rows, widths = {}, {}
  local first, col = node:start()
  local prefix = vim.api.nvim_buf_get_lines(buf, first, first + 1, false)[1]:sub(1, col)
  for row in node:iter_children() do
    if row:type() ~= 'block_continuation' then
      local text = vim.trim(vim.treesitter.get_node_text(row, buf))
      local cells = vim.fn.split(text, [[\\\@<!|]], true)
      if cells[#cells] == '' then table.remove(cells) end
      if cells[1] == '' then table.remove(cells, 1) end
      local delimiter = row:type() == 'pipe_table_delimiter_row'
      if not delimiter then
        for i, value in ipairs(cells) do
          cells[i] = cell(value)
          widths[i] = math.max(widths[i] or 1, width(cells[i].text))
        end
      end
      local lnum, _, _, last_col = row:range()
      rows[#rows + 1] = { line = lnum, last_col = last_col, cells = cells, delimiter = delimiter }
    end
  end

  local order, remaining = {}, available - width(prefix) - 1 - 3 * #widths
  local needed = 0
  for i, size in ipairs(widths) do order[i], needed = i, needed + size end
  if needed <= remaining or remaining < 2 * #widths then return end
  -- Give short columns their natural width, then share what's left among long ones.
  table.sort(order, function(a, b) return widths[a] < widths[b] end)
  for n, i in ipairs(order) do
    widths[i] = math.min(widths[i], math.floor(remaining / (#order - n + 1)))
    remaining = remaining - widths[i]
  end

  local border = config.border
  local function rule(index, hl)
    local bars = vim.tbl_map(function(size) return border[11]:rep(size + 2) end, widths)
    return { { prefix .. border[index] .. table.concat(bars, border[index + 1]) .. border[index + 2], hl } }
  end
  for n, row in ipairs(rows) do
    local lines = {}
    if row.delimiter then
      lines[1] = rule(4, config.head)
    else
      local hl = n == 1 and config.head or config.row
      if n == 1 then lines[1] = rule(1, hl) end
      local body = {}
      for i, size in ipairs(widths) do
        local c = row.cells[i] or { text = '', styles = {} }
        local offset = 1
        for j, part in ipairs(wrap(c.text, size)) do
          body[j] = body[j] or {}
          local chunks = {}
          -- Look up source styling in the visible text, including after word wraps.
          local pos = c.text:find(part, offset, true) or offset
          local k = 1
          while k <= #part do
            local style = c.styles[pos + k - 1] or hl
            local stop = k + 1
            while stop <= #part and (c.styles[pos + stop - 1] or hl) == style do stop = stop + 1 end
            chunks[#chunks + 1] = { part:sub(k, stop - 1), style }
            k = stop
          end
          offset = pos + #part
          chunks[#chunks + 1] = { (' '):rep(size - width(part)), hl }
          body[j][i] = chunks
        end
      end
      for _, columns in ipairs(body) do
        local line = { { prefix .. border[10] .. ' ', hl } }
        for i, size in ipairs(widths) do
          vim.list_extend(line, columns[i] or { { (' '):rep(size), hl } })
          line[#line + 1] = { ' ' .. border[10] .. (i < #widths and ' ' or ''), hl }
        end
        lines[#lines + 1] = line
      end
    end
    if n == #rows then
      lines[#lines + 1] = rule(7, config.row)
    elseif n > 2 then
      lines[#lines + 1] = rule(4, 'Comment')
    end
    marks[row.line] = {
      start_row = row.line, start_col = 0, conceal = false,
      opts = {
        end_col = row.last_col, conceal = '', priority = 200,
        virt_text = table.remove(lines, 1), virt_text_win_col = 0, virt_lines = lines,
      },
    }
  end
end

return { parse = function(ctx)
  -- Extmarks belong to the buffer, so fit the narrowest window showing it.
  local available = math.huge
  for _, id in ipairs(vim.fn.win_findbuf(ctx.buf)) do
    local win = vim.fn.getwininfo(id)[1]
    available = math.min(available, win.width - win.textoff)
  end
  local wrapped = {}
  local context = require('render-markdown.request.context').get(ctx.buf)
  for _, node in query:iter_captures(ctx.root, ctx.buf) do
    if context.view:overlaps(node) then render(ctx.buf, node, available, wrapped, context.config.pipe_table) end
  end
  local builtin = require('render-markdown.handler.markdown').parse(ctx)
  local marks = vim.tbl_filter(function(mark) return not wrapped[mark.start_row] end, builtin)
  return vim.list_extend(marks, vim.tbl_values(wrapped))
end }
