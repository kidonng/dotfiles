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
