--!strict
-- The `ls` lens: `mise ls` as a native table.
--
-- mise wraps its table cells to the terminal width (even columns with long
-- names or paths), so the parser reads the column offsets from the header and
-- stitches each column's wrapped chunks back together per row. Rows are
-- delimited by the version column, which every row starts with.

local ui = tern.ui

local MAX_ROWS = 5000
local HEADER = { "Tool", "Version", "Source", "Requested" }

type Row = { tool: string, version: string, source: string, requested: string }
type Group = { name: string?, rows: { Row } }
type Run = { start: number, text: string }

type State = {
	lines: { string },
	cwd: string?,
	all_sources: boolean,
	json: boolean,
}

local function trim_end(s: string): string
	return (string.gsub(s, "%s+$", ""))
end

local function trim(s: string): string
	return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", ""))
end

local function contains(s: string, sub: string): boolean
	return string.find(s, sub, 1, true) ~= nil
end

local function runs(line: string): { Run }
	local out: { Run } = {}
	local i = 1
	while true do
		local s, e = string.find(line, "%S+", i)
		if not s or not e then
			break
		end
		table.insert(out, { start = s, text = string.sub(line, s, e) })
		i = e + 1
	end
	return out
end

local function header_runs(line: string): { Run }?
	local rs = runs(line)
	if #rs ~= 4 then
		return nil
	end
	for k = 1, 4 do
		local word = HEADER[k]
		if string.sub(word, 1, #rs[k].text) ~= rs[k].text then
			return nil
		end
	end
	return rs
end

local function slice(line: string, start: number, width: number): string
	return trim_end(string.sub(line, start, start + width - 1))
end

local function count_char(s: string, ch: string): number
	local n = 0
	local i = 1
	while true do
		local p = string.find(s, ch, i, true)
		if not p then
			break
		end
		n += 1
		i = p + 1
	end
	return n
end

local function has_unclosed(s: string): boolean
	return count_char(s, "(") > count_char(s, ")") or count_char(s, "[") > count_char(s, "]")
end

local function ends_ellipsis(s: string): boolean
	return #s >= 3 and string.sub(s, -3) == "..."
end

local function parse_rows(body: { string }, starts: { number }, ws: { number }, all_sources: boolean): { Row }?
	local rows: { Row } = {}
	local cur: any = nil

	local function start_row()
		cur = {
			cells = { "", "", "", "" },
			prev = { nil, nil, nil, nil },
			closed = { false, false, false, false },
			version = "",
		}
	end

	local function end_row()
		if cur == nil then
			return
		end
		local cells = cur.cells
		if cells[1] ~= "" or cells[2] ~= "" or cells[3] ~= "" or cells[4] ~= "" then
			local tool, version = cells[1], cells[2]
			-- Rows of --all-sources that repeat a tool for another source leave
			-- the tool and version cells blank.
			if all_sources and tool == "" and version == "" and #rows > 0 then
				tool = rows[#rows].tool
				version = rows[#rows].version
			end
			table.insert(rows, { tool = tool, version = version, source = cells[3], requested = cells[4] })
		end
		cur = nil
	end

	for _, line in body do
		local chunks: { string } = { "", "", "", "" }
		local lens: { number } = { 0, 0, 0, 0 }
		for k = 1, 4 do
			local c = slice(line, starts[k], ws[k])
			chunks[k] = c
			lens[k] = #c
		end
		local t, v, r = chunks[1], chunks[2], chunks[4]
		if cur == nil then
			start_row()
		else
			local start_new = false
			if v ~= "" then
				local first = string.sub(v, 1, 1)
				-- A cell mise cut to one line ends in "..." and is complete,
				-- even when it fills its column's width.
				local version_continues = if ends_ellipsis(cur.version)
					then false
					else has_unclosed(cur.version)
						or (cur.version ~= "" and (first == "(" or first == "["))
						or cur.prev[2] == ws[2]
				-- A completed tool cell cannot resume, so this line starts a
				-- new row even if the version's last chunk filled its width.
				if version_continues and cur.closed[1] and t ~= "" then
					version_continues = false
				end
				if not version_continues then
					start_new = true
				end
			elseif all_sources and t == "" and r ~= "" and cur.closed[4] then
				start_new = true
			end
			if start_new then
				end_row()
				start_row()
			end
		end

		for k = 1, 4 do
			local ch = chunks[k]
			if ch ~= "" then
				local prev = cur.prev[k]
				local add_space = prev ~= nil and prev < ws[k]
				if k == 2 and cur.cells[k] ~= "" and (string.sub(ch, 1, 1) == "(" or string.sub(ch, 1, 1) == "[") then
					local last = string.sub(cur.cells[k], -1)
					if last ~= "(" and last ~= "[" then
						add_space = true
					end
				end
				if add_space then
					cur.cells[k] = cur.cells[k] .. " " .. ch
				else
					cur.cells[k] = cur.cells[k] .. ch
				end
				cur.prev[k] = #ch
				if k == 2 then
					cur.version = cur.version .. ch
				end
			elseif cur.prev[k] ~= nil then
				cur.closed[k] = true
			end
			if (k == 1 or k == 4) and (lens[k] < ws[k] or ends_ellipsis(ch)) then
				cur.closed[k] = true
			end
		end
	end
	end_row()

	if #rows == 0 then
		return nil
	end
	for _, row in rows do
		if row.tool == "" or row.version == "" then
			return nil
		end
	end
	return rows
end

local function parse_table(block: { string }, all_sources: boolean): { Row }?
	local hr = header_runs(block[1])
	if not hr then
		return nil
	end
	local starts = { hr[1].start, hr[2].start, hr[3].start, hr[4].start }
	local ws = { starts[2] - starts[1] - 2, starts[3] - starts[2] - 2, starts[4] - starts[3] - 2, 0 }
	if ws[1] < 1 or ws[2] < 1 or ws[3] < 1 then
		return nil
	end

	-- Consume the header, which may wrap like any other row.
	local got = { "", "", "", "" }
	local i = 1
	local header_done = false
	while i <= #block do
		local line = block[i]
		for k = 1, 4 do
			local endp = if k < 4 then starts[k + 1] - 1 else #line
			got[k] = got[k] .. trim(string.sub(line, starts[k], endp))
		end
		i += 1
		if got[1] == HEADER[1] and got[2] == HEADER[2] and got[3] == HEADER[3] and got[4] == HEADER[4] then
			header_done = true
			break
		end
	end
	if not header_done then
		return nil
	end

	local body: { string } = {}
	while i <= #block do
		if trim(block[i]) == "" then
			break
		end
		table.insert(body, block[i])
		i += 1
	end
	if #body == 0 then
		return {}
	end

	-- The last column has no following offset to measure against. When the
	-- header is uncut its width is at least "Requested" (9) and grows to the
	-- longest chunk seen; when it wraps, its first chunk is the full width.
	local header3 = trim_end(string.sub(block[1], starts[4]))
	if #header3 < 9 then
		ws[4] = #header3
	else
		local m = 9
		for _, line in body do
			local n = #trim_end(string.sub(line, starts[4]))
			if n > m then
				m = n
			end
		end
		ws[4] = m
	end
	if ws[4] < 1 then
		return nil
	end

	return parse_rows(body, starts, ws, all_sources)
end

local function split_table_line(line: string): { string }
	local out: { string } = {}
	local s = trim(line)
	if s == "" then
		return out
	end
	local pos = 1
	while true do
		local a, b = string.find(s, "%s%s+", pos)
		if not a or not b then
			table.insert(out, string.sub(s, pos))
			break
		end
		table.insert(out, string.sub(s, pos, a - 1))
		pos = b + 1
	end
	return out
end

-- `mise ls --no-header` has no header to read column offsets from. Columns
-- still start at the same offsets on every row (and wrapped chunk), so the
-- most frequent run starts are the version, source and requested columns.
-- A simple table of short rows falls back to splitting on runs of spaces.
local function parse_headerless(lines: { string }, all_sources: boolean): { Row }?
	local body: { string } = {}
	local counts: { [number]: number } = {}
	for _, line in lines do
		if trim(line) ~= "" then
			table.insert(body, line)
			for _, r in runs(line) do
				if r.start > 1 then
					counts[r.start] = (counts[r.start] or 0) + 1
				end
			end
		end
	end
	if #body == 0 then
		return nil
	end
	local cands: { { pos: number, n: number } } = {}
	for pos, n in counts do
		if n >= 2 then
			table.insert(cands, { pos = pos, n = n })
		end
	end
	table.sort(cands, function(a, b)
		if a.n ~= b.n then
			return a.n > b.n
		end
		return a.pos < b.pos
	end)
	if #cands >= 3 then
		local chosen = { cands[1].pos, cands[2].pos, cands[3].pos }
		table.sort(chosen)
		local s1, s2, s3 = chosen[1], chosen[2], chosen[3]
		local ws = { s1 - 3, s2 - s1 - 2, s3 - s2 - 2, 0 }
		if ws[1] >= 1 and ws[2] >= 1 and ws[3] >= 1 then
			local m = 1
			for _, line in body do
				local n = #trim_end(string.sub(line, s3))
				if n > m then
					m = n
				end
			end
			ws[4] = m
			local rows = parse_rows(body, { 1, s1, s2, s3 }, ws, all_sources)
			if rows then
				return rows
			end
		end
	end
	local rows: { Row } = {}
	for _, line in body do
		local fields = split_table_line(line)
		if #fields < 2 or #fields > 4 or fields[1] == "" or fields[2] == "" then
			return nil
		end
		table.insert(rows, {
			tool = fields[1],
			version = fields[2],
			source = fields[3] or "",
			requested = fields[4] or "",
		})
	end
	if #rows == 0 then
		return nil
	end
	return rows
end

local function version_cell(version: string): any
	local base, rest = string.match(version, "^([^%s]+)(.*)$")
	if not base then
		return { ui.span(version, "mono") }
	end
	local spans: { any } = { ui.span(base, "mono") }
	if rest ~= "" then
		local tone = "muted"
		if contains(rest, "(missing)") or contains(rest, "(broken") then
			tone = "error"
		elseif contains(rest, "(outdated)") then
			tone = "warning"
		elseif contains(rest, "(symlink)") then
			tone = "info"
		end
		table.insert(spans, ui.span(rest, tone))
	end
	return spans
end

local function source_cell(source: string, cwd: string?): any
	if source == "" then
		return ""
	end
	if string.find(source, "/", 1, true) or string.sub(source, 1, 1) == "~" then
		return ui.path(source, cwd)
	end
	return { ui.span(source, "muted") }
end

local ls: LensDef<State> = {
	open = function(run, _cx)
		local all_sources = false
		local json = false
		for _, arg in run.args do
			if arg == "--all-sources" then
				all_sources = true
			elseif arg == "-J" or arg == "--json" then
				json = true
			elseif string.sub(arg, 1, 1) == "-" and string.sub(arg, 1, 2) ~= "--" and contains(string.sub(arg, 2), "J") then
				json = true
			end
		end
		return { lines = {}, cwd = run.cwd, all_sources = all_sources, json = json }
	end,

	line = function(state, l)
		table.insert(state.lines, l.text)
	end,

	finish = function(_state, _status) end,

	view = function(state)
		local lines = state.lines
		local first = ""
		for _, line in lines do
			local t = trim(line)
			if t ~= "" then
				first = t
				break
			end
		end
		if first == "" then
			return nil
		end

		if state.json or string.sub(first, 1, 1) == "{" or string.sub(first, 1, 1) == "[" then
			local text = table.concat(lines, "\n")
			local node = tern.parse.json_tree(text)
			if node then
				return node
			end
			if state.json then
				return nil
			end
		end

		local groups: { Group } = {}
		local notes: { string } = {}
		local pending: string? = nil
		local header_found = false
		local i = 1
		while i <= #lines do
			local line = lines[i]
			if trim(line) == "" then
				i += 1
			elseif header_runs(line) then
				header_found = true
				local block: { string } = {}
				local j = i
				while j <= #lines and trim(lines[j]) ~= "" do
					table.insert(block, lines[j])
					j += 1
				end
				local rows = parse_table(block, state.all_sources)
				if rows == nil then
					return nil
				end
				table.insert(groups, { name = pending, rows = rows })
				pending = nil
				i = j
			else
				local rs = runs(line)
				if #rs == 1 then
					local j = i + 1
					while j <= #lines and trim(lines[j]) == "" do
						j += 1
					end
					if j <= #lines and header_runs(lines[j]) then
						pending = rs[1].text
						i = j
					else
						table.insert(notes, trim(line))
						i += 1
					end
				else
					table.insert(notes, trim(line))
					i += 1
				end
			end
		end

		if not header_found then
			local rows = parse_headerless(lines, state.all_sources)
			if rows then
				table.insert(groups, { name = nil, rows = rows })
			end
		end
		if #groups == 0 then
			return nil
		end

		local total, missing, outdated, lazy, broken = 0, 0, 0, 0, 0
		local truncated = false
		local tools: { [string]: boolean } = {}
		for _, group in groups do
			for _, row in group.rows do
				total += 1
				tools[row.tool] = true
				if ends_ellipsis(row.tool) or ends_ellipsis(row.version) or ends_ellipsis(row.source) then
					truncated = true
				end
				if contains(row.version, "(missing)") then
					missing += 1
				elseif contains(row.version, "(broken") then
					broken += 1
				elseif contains(row.version, "(outdated)") then
					outdated += 1
				elseif contains(row.version, "(lazy)") then
					lazy += 1
				end
			end
		end
		local unique = 0
		for _ in tools do
			unique += 1
		end

		local head_spans: { any } = {
			ui.span(tostring(unique), "strong num"),
			ui.span(if unique == 1 then " tool" else " tools", "muted"),
		}
		if total > unique then
			table.insert(head_spans, ui.span(" · " .. tostring(total) .. " rows", "muted"))
		end
		local head: { Node } = { ui.text(head_spans) }
		if missing > 0 then
			table.insert(head, ui.badge(tostring(missing) .. " missing", "error"))
		end
		if broken > 0 then
			table.insert(head, ui.badge(tostring(broken) .. " broken", "error"))
		end
		if outdated > 0 then
			table.insert(head, ui.badge(tostring(outdated) .. " outdated", "warning"))
		end
		if lazy > 0 then
			table.insert(head, ui.badge(tostring(lazy) .. " lazy", "muted"))
		end

		local root: { Node } = { ui.row(head) }
		local cols: { Col } = {
			{ id = "tool", head = "Tool", grow = 1, truncate = "end" },
			{ id = "version", head = "Version", truncate = "end" },
			{ id = "source", head = "Source", priority = -2, grow = 2, truncate = "middle" },
			{ id = "requested", head = "Requested", priority = -1, truncate = "end" },
		}

		local shown = 0
		local overflow = 0
		for _, group in groups do
			local cells: { { any } } = {}
			for _, row in group.rows do
				if shown >= MAX_ROWS then
					overflow += 1
				else
					shown += 1
					table.insert(cells, {
						{ ui.span(row.tool, "strong") },
						version_cell(row.version),
						source_cell(row.source, state.cwd),
						if row.requested ~= "" then { ui.span(row.requested, "code") } else "",
					})
				end
			end
			local table_node = ui.table(cols, cells, { empty = "No tools" })
			local block: { Node } = { table_node }
			if group.name then
				table.insert(
					root,
					ui.section({ ui.span(group.name, "strong"), ui.span(" · " .. tostring(#group.rows), "muted") }, block)
				)
			else
				table.insert(root, table_node)
			end
		end
		if overflow > 0 then
			table.insert(root, ui.overflow(overflow))
		end
		if truncated then
			table.insert(root, ui.text({
				ui.span("mise truncated columns to fit the pane. Run `mise ls --no-truncate` for full values.", "muted"),
			}))
		end
		for _, note in notes do
			table.insert(root, ui.text({ ui.span(note, "muted") }))
		end
		return ui.col(root)
	end,
}

tern.lens.define("ls", ls)

-- The `dot_ls` lens: `mise dot ls` as a dotfile table plus lightly grouped
-- history sections. Text the lens does not model (repository, capture health,
-- conflicts, next steps) is kept verbatim, with only headings, status glyphs,
-- inline commands and a few known paths styled.

type DotRow = { target: string, mode: string, source: string, config: string, state: string }
type DotSection = { head: string, lines: { string } }
type DotState = { lines: { string }, cwd: string?, json: boolean }
type DotParsed = {
	file_rows: { DotRow },
	edit_rows: { { string } },
	sections: { DotSection },
	pre_notes: { string },
	post_notes: { string },
	truncated: boolean,
}

local DOT_FILE_HEADER: { string } = { "Target", "Mode", "Source", "Config", "State" }
local DOT_EDIT_HEADER: { string } = { "File", "Edit", "Config", "State" }
local DOT_MODES: { [string]: boolean } = {
	track = true,
	copy = true,
	symlink = true,
	["symlink-each"] = true,
	template = true,
	content = true,
	absent = true,
	permissions = true,
	fnox = true,
}

local function grid_header_runs(line: string, words: { string }): { Run }?
	local rs = runs(line)
	if #rs ~= #words then
		return nil
	end
	for k = 1, #words do
		local word = words[k]
		if string.sub(word, 1, #rs[k].text) ~= rs[k].text then
			return nil
		end
	end
	return rs
end

local function dot_header_words(line: string): { string }?
	if grid_header_runs(line, DOT_FILE_HEADER) then
		return DOT_FILE_HEADER
	end
	if grid_header_runs(line, DOT_EDIT_HEADER) then
		return DOT_EDIT_HEADER
	end
	return nil
end

-- Reassemble mise's aligned grid. Columns are located from the header (which
-- wraps at very narrow widths); a chunk shorter than its column width closes
-- that cell, and a non-empty chunk in an already closed column starts the next
-- row. A truncated cell (ending in "...") or a complete mode name is closed
-- even at full width.
local function parse_grid(block: { string }, words: { string }, file_table: boolean): { { string } }?
	local n = #words
	local hr = grid_header_runs(block[1], words)
	if not hr then
		return nil
	end
	local starts: { number } = {}
	for k = 1, n do
		starts[k] = hr[k].start
	end
	local ws: { number } = {}
	for k = 1, n - 1 do
		ws[k] = starts[k + 1] - starts[k] - 2
		if ws[k] < 1 then
			return nil
		end
	end

	local got: { string } = {}
	for k = 1, n do
		got[k] = ""
	end
	local i = 1
	local header_done = false
	while i <= #block do
		local line = block[i]
		for k = 1, n do
			local chunk = if k < n
				then trim(string.sub(line, starts[k], starts[k] + ws[k] - 1))
				else trim(string.sub(line, starts[k]))
			got[k] = got[k] .. chunk
		end
		i += 1
		local all_match = true
		local bad = false
		for k = 1, n do
			local word = words[k]
			if got[k] ~= word then
				all_match = false
			end
			if #got[k] > #word or string.sub(word, 1, #got[k]) ~= got[k] then
				bad = true
			end
		end
		if all_match then
			header_done = true
			break
		end
		if bad then
			return nil
		end
	end
	if not header_done then
		return nil
	end

	local body: { string } = {}
	while i <= #block do
		if trim(block[i]) == "" then
			break
		end
		table.insert(body, block[i])
		i += 1
	end
	if #body == 0 then
		return {}
	end

	local header_last = trim_end(string.sub(block[1], starts[n]))
	if #header_last < #words[n] then
		ws[n] = #header_last
	else
		local m = #words[n]
		for _, line in body do
			local len = #trim_end(string.sub(line, starts[n]))
			if len > m then
				m = len
			end
		end
		ws[n] = m
	end
	if ws[n] < 1 then
		return nil
	end

	local rows: { { string } } = {}
	local cells: { string } = {}
	local prev: { number? } = {}
	local has_row = false
	local mode_done = false

	local function reset()
		for k = 1, n do
			cells[k] = ""
			prev[k] = nil
		end
		has_row = false
		mode_done = false
	end

	local function flush()
		if not has_row then
			return
		end
		local any = false
		for k = 1, n do
			if cells[k] ~= "" then
				any = true
				break
			end
		end
		if any then
			table.insert(rows, table.clone(cells))
		end
		reset()
	end

	reset()

	for _, line in body do
		local chunks: { string } = {}
		local any = false
		for k = 1, n do
			chunks[k] = slice(line, starts[k], ws[k])
			if chunks[k] ~= "" then
				any = true
			end
		end
		if any then
			if file_table then
				-- The mode column starts every file row. A wrapped mode keeps
				-- appending until it matches a complete mode or ends short.
				if has_row and chunks[2] ~= "" and mode_done then
					flush()
				end
				if not has_row then
					if chunks[2] == "" then
						return nil
					end
					has_row = true
					mode_done = false
				end
			else
				-- Edit rows start where File, Edit and State all begin.
				local starts_row = has_row == false
					or (chunks[1] ~= "" and chunks[2] ~= "" and chunks[n] ~= "")
				if starts_row and has_row then
					flush()
				end
				if not has_row then
					if chunks[1] == "" then
						return nil
					end
					has_row = true
				end
			end
			for k = 1, n do
				local ch = chunks[k]
				if ch ~= "" then
					local prev_len = prev[k]
					local add_space = prev_len ~= nil and prev_len < ws[k]
					if add_space then
						cells[k] = cells[k] .. " " .. ch
					else
						cells[k] = cells[k] .. ch
					end
					prev[k] = #ch
				end
			end
			if file_table and chunks[2] ~= "" then
				if DOT_MODES[cells[2]] == true
					or ends_ellipsis(cells[2])
					or #chunks[2] < ws[2]
				then
					mode_done = true
				end
			end
		end
	end
	flush()
	return rows
end

local function is_indented(line: string): boolean
	return string.match(line, "^%s") ~= nil
end

local function parse_dot_output(lines: { string }): DotParsed?
	local file_rows: { DotRow } = {}
	local edit_rows: { { string } } = {}
	local sections: { DotSection } = {}
	local pre_notes: { string } = {}
	local post_notes: { string } = {}
	local truncated = false
	local seen_table = false

	local i = 1
	while i <= #lines do
		local line = lines[i]
		if trim(line) == "" then
			i += 1
		else
			local words = dot_header_words(line)
			if words then
				local block: { string } = {}
				local j = i
				while j <= #lines and trim(lines[j]) ~= "" do
					table.insert(block, lines[j])
					j += 1
				end
				local rows = parse_grid(block, words, words[1] == "Target")
				if rows == nil then
					return nil
				end
				if words[1] == "Target" then
					for _, cells in rows do
						if cells[1] == "" or cells[2] == "" or cells[5] == "" then
							return nil
						end
						for _, cell in cells do
							if ends_ellipsis(cell) then
								truncated = true
							end
						end
						table.insert(file_rows, {
							target = cells[1],
							mode = cells[2],
							source = cells[3],
							config = cells[4],
							state = cells[5],
						})
					end
				else
					for _, cells in rows do
						if cells[1] == "" or cells[2] == "" or cells[4] == "" then
							return nil
						end
						for _, cell in cells do
							if ends_ellipsis(cell) then
								truncated = true
							end
						end
						table.insert(edit_rows, cells)
					end
				end
				seen_table = true
				i = j
			elseif not is_indented(line) then
				local j = i + 1
				while j <= #lines and trim(lines[j]) == "" do
					j += 1
				end
				if j <= #lines and is_indented(lines[j]) then
					local body: { string } = {}
					local k = i + 1
					while k <= #lines do
						local l = lines[k]
						if trim(l) == "" or not is_indented(l) then
							break
						end
						table.insert(body, l)
						k += 1
					end
					if #body > 0 then
						table.insert(sections, { head = trim(line), lines = body })
						i = k
					else
						if seen_table then
							table.insert(post_notes, line)
						else
							table.insert(pre_notes, line)
						end
						i += 1
					end
				else
					if seen_table then
						table.insert(post_notes, line)
					else
						table.insert(pre_notes, line)
					end
					i += 1
				end
			else
				if seen_table then
					table.insert(post_notes, line)
				else
					table.insert(pre_notes, line)
				end
				i += 1
			end
		end
	end

	return {
		file_rows = file_rows,
		edit_rows = edit_rows,
		sections = sections,
		pre_notes = pre_notes,
		post_notes = post_notes,
		truncated = truncated,
	}
end

local function dot_state_cell(state: string): any
	local dot = "muted"
	local tone: string? = nil
	if state == "applied" or state == "absent" then
		dot = "success"
	elseif state == "tracked" then
		dot = "muted"
	elseif contains(state, "missing") or contains(state, "ambiguous") then
		dot = "error"
		tone = "error"
	elseif contains(state, "differs")
		or contains(state, "would remove")
		or contains(state, "orphaned")
		or contains(state, "omitted")
		or contains(state, "nested")
	then
		dot = "warning"
		tone = "warning"
	elseif contains(state, "not on this machine") then
		dot = "muted"
		tone = "muted"
	elseif string.sub(state, 1, 7) == "applied" then
		dot = "success"
	end
	return { dot = dot, text = { ui.span(state, tone) } }
end

local function push_inline(spans: { any }, text: string)
	local i = 1
	while i <= #text do
		local a = string.find(text, "`", i, true)
		if not a then
			table.insert(spans, string.sub(text, i))
			return
		end
		if a > i then
			table.insert(spans, string.sub(text, i, a - 1))
		end
		local b = string.find(text, "`", a + 1, true)
		if not b then
			table.insert(spans, string.sub(text, a))
			return
		end
		local inner = string.sub(text, a + 1, b - 1)
		if inner ~= "" then
			table.insert(spans, ui.span(inner, "code"))
		end
		i = b + 1
	end
end

local function line_spans(line: string, cwd: string?): { any }
	local t = trim(line)
	local spans: { any } = {}
	local marks: { { sym: string, tone: string } } = {
		{ sym = "✓", tone = "success" },
		{ sym = "⚠", tone = "warning" },
		{ sym = "✗", tone = "error" },
		{ sym = "↑", tone = "muted" },
		{ sym = "↓", tone = "muted" },
		{ sym = "→", tone = "accent" },
	}
	local matched = false
	for _, m in marks do
		if #t >= #m.sym and string.sub(t, 1, #m.sym) == m.sym then
			matched = true
			table.insert(spans, ui.span(m.sym, m.tone))
			local rest = trim(string.sub(t, #m.sym + 1))
			if rest ~= "" then
				table.insert(spans, " ")
				if m.sym == "→" then
					table.insert(spans, ui.span(rest, "code"))
				else
					push_inline(spans, rest)
				end
			end
			break
		end
	end
	if matched then
		return spans
	end
	local prefix = "Local history: "
	if string.sub(t, 1, #prefix) == prefix then
		local rest = trim(string.sub(t, #prefix + 1))
		table.insert(spans, ui.span(prefix, "muted"))
		table.insert(spans, ui.path(rest, cwd))
		return spans
	end
	if (string.sub(t, 1, 7) == "http://" or string.sub(t, 1, 8) == "https://") and not contains(t, " ") then
		table.insert(spans, ui.link(t, t))
		return spans
	end
	push_inline(spans, t)
	return spans
end

local function section_head_spans(head: string): { any }
	local t = trim(head)
	local marks: { { sym: string, tone: string } } = {
		{ sym = "✓", tone = "success" },
		{ sym = "⚠", tone = "warning" },
		{ sym = "✗", tone = "error" },
	}
	for _, m in marks do
		if #t > #m.sym and string.sub(t, -#m.sym) == m.sym then
			local base = trim(string.sub(t, 1, #t - #m.sym))
			if base ~= "" then
				return { ui.span(base, "strong"), " ", ui.span(m.sym, m.tone) }
			end
		end
	end
	return { ui.span(t, "strong") }
end

local dot_ls: LensDef<DotState> = {
	open = function(run, _cx)
		local json = false
		for _, arg in run.args do
			if arg == "-J" or arg == "--json" then
				json = true
			elseif string.sub(arg, 1, 1) == "-" and string.sub(arg, 1, 2) ~= "--" and contains(string.sub(arg, 2), "J") then
				json = true
			end
		end
		return { lines = {}, cwd = run.cwd, json = json }
	end,

	line = function(state, l)
		table.insert(state.lines, l.text)
	end,

	finish = function(_state, _status) end,

	view = function(state)
		local lines = state.lines
		local first = ""
		for _, line in lines do
			local t = trim(line)
			if t ~= "" then
				first = t
				break
			end
		end
		if first == "" then
			return nil
		end

		if state.json or string.sub(first, 1, 1) == "{" or string.sub(first, 1, 1) == "[" then
			local text = table.concat(lines, "\n")
			local node = tern.parse.json_tree(text)
			if node then
				return node
			end
			if state.json then
				return nil
			end
		end

		local parsed = parse_dot_output(lines)
		if not parsed then
			return nil
		end
		local has_upper = #parsed.file_rows > 0 or #parsed.edit_rows > 0
		if not has_upper and #parsed.sections == 0 and #parsed.pre_notes + #parsed.post_notes > 2 then
			return nil
		end

		local root: { Node } = {}

		if #parsed.file_rows > 0 then
			local total = #parsed.file_rows
			local missing, ambiguous, differs, partial, other = 0, 0, 0, 0, 0
			for _, row in parsed.file_rows do
				local s = row.state
				if contains(s, "missing") then
					missing += 1
				elseif contains(s, "ambiguous") then
					ambiguous += 1
				elseif contains(s, "differs") or contains(s, "would remove") then
					differs += 1
				elseif contains(s, "omitted") or contains(s, "nested") then
					partial += 1
				elseif contains(s, "not on this machine") then
					other += 1
				end
			end
			local head: { Node } = {
				ui.text({
					ui.span(tostring(total), "strong num"),
					ui.span(if total == 1 then " file" else " files", "muted"),
				}),
			}
			if missing > 0 then
				table.insert(head, ui.badge(tostring(missing) .. " missing", "error"))
			end
			if ambiguous > 0 then
				table.insert(head, ui.badge(tostring(ambiguous) .. " ambiguous", "error"))
			end
			if differs > 0 then
				table.insert(head, ui.badge(tostring(differs) .. " differ", "warning"))
			end
			if partial > 0 then
				table.insert(head, ui.badge(tostring(partial) .. " partial", "warning"))
			end
			if other > 0 then
				table.insert(head, ui.badge(tostring(other) .. " not selected", "muted"))
			end
			table.insert(root, ui.row(head))
		end

		if #parsed.pre_notes > 0 then
			local notes: { Node } = {}
			for _, note in parsed.pre_notes do
				table.insert(notes, ui.text(line_spans(note, state.cwd)))
			end
			table.insert(root, ui.lines(notes))
		end

		if #parsed.file_rows > 0 then
			local cols: { Col } = {
				{ id = "target", head = "Target", grow = 2, truncate = "middle" },
				{ id = "mode", head = "Mode", truncate = "end" },
				{ id = "source", head = "Source", grow = 1, priority = -2, truncate = "middle" },
				{ id = "config", head = "Config", grow = 1, priority = -1, truncate = "middle" },
				{ id = "state", head = "State", truncate = "end" },
			}
			local cells: { { any } } = {}
			local shown = 0
			local overflow = 0
			for _, row in parsed.file_rows do
				if shown >= MAX_ROWS then
					overflow += 1
				else
					shown += 1
					table.insert(cells, {
						{ ui.path(row.target, state.cwd) },
						{ ui.span(row.mode, "muted") },
						source_cell(row.source, state.cwd),
						source_cell(row.config, state.cwd),
						dot_state_cell(row.state),
					})
				end
			end
			table.insert(root, ui.table(cols, cells, { empty = "No files" }))
			if overflow > 0 then
				table.insert(root, ui.overflow(overflow))
			end
		end

		if #parsed.edit_rows > 0 then
			local cols: { Col } = {
				{ id = "file", head = "File", grow = 1, truncate = "middle" },
				{ id = "edit", head = "Edit", truncate = "end" },
				{ id = "config", head = "Config", priority = -1, truncate = "middle" },
				{ id = "state", head = "State", truncate = "end" },
			}
			local cells: { { any } } = {}
			local shown = 0
			local overflow = 0
			for _, row in parsed.edit_rows do
				if shown >= MAX_ROWS then
					overflow += 1
				else
					shown += 1
					table.insert(cells, {
						{ ui.path(row[1], state.cwd) },
						{ ui.span(row[2], "code") },
						source_cell(row[3], state.cwd),
						dot_state_cell(row[4]),
					})
				end
			end
			local body: { Node } = { ui.table(cols, cells, { empty = "No edits" }) }
			if overflow > 0 then
				table.insert(body, ui.overflow(overflow))
			end
			table.insert(root, ui.section({
				ui.span("Edits", "strong"),
				ui.span(" · " .. tostring(#parsed.edit_rows), "muted"),
			}, body))
		end

		if parsed.truncated then
			table.insert(root, ui.text({
				ui.span("mise truncated columns to fit the pane. Run ", "muted"),
				ui.span("mise dot ls --no-truncate", "code"),
				ui.span(" for full values.", "muted"),
			}))
		end

		if #parsed.post_notes > 0 then
			local notes: { Node } = {}
			for _, note in parsed.post_notes do
				table.insert(notes, ui.text(line_spans(note, state.cwd)))
			end
			table.insert(root, ui.lines(notes))
		end

		if has_upper and #parsed.sections > 0 then
			table.insert(root, ui.rule({ ui.span("History", "muted") }))
		end

		for _, section in parsed.sections do
			local body: { Node } = {}
			for _, l in section.lines do
				table.insert(body, ui.text(line_spans(l, state.cwd)))
			end
			table.insert(root, ui.section(section_head_spans(section.head), { ui.lines(body) }))
		end

		if #root == 0 then
			return nil
		end
		return ui.col(root)
	end,
}

tern.lens.define("dot-ls", dot_ls)
