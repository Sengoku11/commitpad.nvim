---@class CommitPadStatusPaneModule
local M = {}
local Config = require("commitpad.config")
local Utils = require("commitpad.utils")

local header_ns = vim.api.nvim_create_namespace("commitpad_status_headers")

---@param primary string
---@param fallback string
---@return string
local function pick_hl(primary, fallback)
	if vim.fn.hlexists(primary) == 1 then
		return primary
	end
	return fallback
end

---@param text string
---@param max_chars integer
---@return string
local function truncate_text(text, max_chars)
	if vim.fn.strchars(text) <= max_chars then
		return text
	end
	if max_chars <= 1 then
		return "…"
	end
	return vim.fn.strcharpart(text, 0, max_chars - 1) .. "…"
end

---@class CommitPadStatusLineMeta
---@field full_line string
---@field full_path? string
---@field orig_path? string
---@field hover_col? integer
---@field hover_text? string
---@field section? "staged"|"unstaged"
---@field partial? boolean
---@field show_hover boolean

---@class CommitPadStatusSnapshot
---@field staged_list table[]
---@field unstaged_list table[]
---@field totals table|nil
---@field branch_name string

---@class CommitPadStatusPane
---@field popup NuiPopup|nil
---@field line_meta table<integer, CommitPadStatusLineMeta>
---@field hover_buf integer|nil
---@field hover_win integer|nil
---@field refresh_seq integer
---@field action_in_flight boolean
---@field last_snapshot CommitPadStatusSnapshot|nil
local StatusPane = {}
StatusPane.__index = StatusPane

---Create a status-pane helper object.
---@param popup NuiPopup|nil
---@return CommitPadStatusPane
function M.new(popup)
	return setmetatable({
		popup = popup,
		-- PERF: Store full-row metadata once during status render so hover expansion is O(1) (no git/fs refetch).
		line_meta = {},
		hover_buf = nil,
		hover_win = nil,
		refresh_seq = 0,
		action_in_flight = false,
		last_snapshot = nil,
	}, StatusPane)
end

function StatusPane:clear_hover()
	if self.hover_win and vim.api.nvim_win_is_valid(self.hover_win) then
		pcall(vim.api.nvim_win_close, self.hover_win, true)
	end
	self.hover_win = nil
end

function StatusPane:destroy()
	self.action_in_flight = false
	self:clear_hover()
	if self.hover_buf and vim.api.nvim_buf_is_valid(self.hover_buf) then
		pcall(vim.api.nvim_buf_delete, self.hover_buf, { force = true })
	end
	self.hover_buf = nil
end

---@return integer
function StatusPane:ensure_hover_buf()
	if self.hover_buf and vim.api.nvim_buf_is_valid(self.hover_buf) then
		return self.hover_buf
	end

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = false
	self.hover_buf = buf
	return buf
end

---Render full-path hover expansion as an overlay on the current row.
---This is intentionally drawn as an overlay window so text can exceed the status pane width.
function StatusPane:render_hover()
	if not self.popup then
		self:clear_hover()
		return
	end

	local s_buf = self.popup.bufnr
	local s_win = self.popup.winid
	if not vim.api.nvim_buf_is_valid(s_buf) or not s_win or not vim.api.nvim_win_is_valid(s_win) then
		self:clear_hover()
		return
	end

	if vim.api.nvim_get_current_buf() ~= s_buf then
		self:clear_hover()
		return
	end

	local row = vim.api.nvim_win_get_cursor(s_win)[1]
	local meta = self.line_meta[row]
	if not meta or not meta.show_hover then
		self:clear_hover()
		return
	end

	local hover_text = meta.hover_text or meta.full_line
	local hover_col = meta.hover_col or 0
	local view = vim.api.nvim_win_call(s_win, vim.fn.winsaveview)
	local screen_row = row - view.topline
	local win_height = vim.api.nvim_win_get_height(s_win)
	if screen_row < 0 or screen_row >= win_height then
		self:clear_hover()
		return
	end

	local screen_col = math.max(0, hover_col - view.leftcol)
	local win_pos = vim.api.nvim_win_get_position(s_win)
	local max_width = math.max(1, vim.o.columns - (win_pos[2] + screen_col))

	local hover_buf = self:ensure_hover_buf()
	vim.bo[hover_buf].modifiable = true
	vim.api.nvim_buf_set_lines(hover_buf, 0, -1, false, { hover_text })
	vim.bo[hover_buf].modifiable = false

	local config = {
		relative = "win",
		win = s_win,
		row = screen_row,
		col = screen_col,
		width = math.max(1, math.min(max_width, vim.fn.strdisplaywidth(hover_text))),
		height = 1,
		style = "minimal",
		focusable = false,
		zindex = 200,
	}

	if self.hover_win and vim.api.nvim_win_is_valid(self.hover_win) then
		vim.api.nvim_win_set_buf(self.hover_win, hover_buf)
		vim.api.nvim_win_set_config(self.hover_win, config)
	else
		self.hover_win = vim.api.nvim_open_win(hover_buf, false, config)
	end

	pcall(vim.api.nvim_set_option_value, "wrap", false, { win = self.hover_win })
	pcall(vim.api.nvim_set_option_value, "winhighlight", "Normal:Comment,FloatBorder:Comment", { win = self.hover_win })
	pcall(vim.api.nvim_set_option_value, "number", false, { win = self.hover_win })
	pcall(vim.api.nvim_set_option_value, "relativenumber", false, { win = self.hover_win })
	pcall(vim.api.nvim_set_option_value, "signcolumn", "no", { win = self.hover_win })
	pcall(vim.api.nvim_set_option_value, "foldcolumn", "0", { win = self.hover_win })
end

---Format and render a cached status snapshot into the status buffer.
---@param snapshot CommitPadStatusSnapshot
---@param total_width integer
---@param focus_path? string
---@param focus_section? "staged"|"unstaged"
---@param focus_row? integer
---@param focus_index? integer
function StatusPane:render_snapshot(snapshot, total_width, focus_path, focus_section, focus_row, focus_index)
	if not self.popup then
		return
	end

	local s_buf = self.popup.bufnr
	local s_win = self.popup.winid
	if not vim.api.nvim_buf_is_valid(s_buf) then
		return
	end

	local staged_list = snapshot.staged_list
	local unstaged_list = snapshot.unstaged_list
	local totals = snapshot.totals
	local branch_name = snapshot.branch_name

	self:clear_hover()
	local formatted_lines = {}
	local paths_by_name = {}
	local name_counts = {}
	self.line_meta = {}
	local show_diff_counts = Config.options.hints.diff_counts ~= false
	local staged_totals = (totals and totals.staged) or { added = 0, deleted = 0 }
	local unstaged_totals = (totals and totals.unstaged) or { added = 0, deleted = 0 }

	local function map_files(list)
		for _, f in ipairs(list) do
			local name = vim.fn.fnamemodify(f.path, ":t")
			local seen = paths_by_name[name]
			if not seen then
				seen = {}
				paths_by_name[name] = seen
				name_counts[name] = 0
			end
			if not seen[f.path] then
				seen[f.path] = true
				name_counts[name] = name_counts[name] + 1
			end
		end
	end
	map_files(staged_list)
	map_files(unstaged_list)

	local inner_width = math.floor(total_width * 0.3) - 2
	if s_win and vim.api.nvim_win_is_valid(s_win) then
		-- nvim_win_get_width already returns inner content width (excluding Nui borders).
		inner_width = vim.api.nvim_win_get_width(s_win)
	end
	local content_width = math.max(5, inner_width)
	-- Effective text width: content width - 3 (status "M ").
	local max_len = math.max(5, content_width - 3)
	local branch_max_len = content_width

	---@class CommitPadHeaderHighlight
	---@field row integer 0-based line index
	---@field spans { start_col: integer, end_col: integer, hl: string }[]
	local header_highlights = {}

	---@param section_name string
	---@param count integer
	---@param section_totals GitLineTotals
	---@param heading_hl string
	---@param count_hl string
	---@return string line
	---@return { start_col: integer, end_col: integer, hl: string }[] spans
	local function format_section_header(section_name, count, section_totals, heading_hl, count_hl)
		local label = string.format("%s (%d)", section_name, count)
		local spans = {}

		local function add_label_spans(shown_label)
			local paren_idx = shown_label:find(" (", 1, true)
			if paren_idx then
				if paren_idx > 1 then
					table.insert(spans, { start_col = 0, end_col = paren_idx - 1, hl = heading_hl })
				end
				local digits_start, digits_end = shown_label:find("%d+", paren_idx + 2)
				if digits_start and digits_end then
					table.insert(spans, { start_col = digits_start - 1, end_col = digits_end, hl = count_hl })
				end
			elseif #shown_label > 0 then
				table.insert(spans, { start_col = 0, end_col = #shown_label, hl = heading_hl })
			end
		end

		if not show_diff_counts then
			label = truncate_text(label, content_width)
			add_label_spans(label)
			return label, spans
		end

		local added_str = string.format("+%d", section_totals.added)
		local deleted_str = string.format("-%d", section_totals.deleted)
		local summary = added_str .. " " .. deleted_str
		local summary_len = vim.fn.strchars(summary)
		local max_label_len = math.max(1, content_width - summary_len - 1)
		label = truncate_text(label, max_label_len)
		add_label_spans(label)

		local spaces = math.max(1, content_width - vim.fn.strchars(label) - summary_len)
		local line = label .. string.rep(" ", spaces) .. summary
		local added_start = #label + spaces
		local added_end = added_start + #added_str
		local deleted_start = added_end + 1
		local deleted_end = deleted_start + #deleted_str
		table.insert(spans, { start_col = added_start, end_col = added_end, hl = "String" })
		table.insert(spans, { start_col = deleted_start, end_col = deleted_end, hl = "ErrorMsg" })
		return line, spans
	end

	local branch_text = truncate_text(branch_name, branch_max_len)
	local branch_over_limit = vim.fn.strchars(branch_name) > branch_max_len

	local branch_display_line = branch_text
	local branch_full_line = branch_name
	table.insert(formatted_lines, branch_display_line)
	self.line_meta[#formatted_lines] = {
		full_line = branch_full_line,
		show_hover = branch_display_line ~= branch_full_line or branch_over_limit,
	}

	local has_changes = (#staged_list > 0) or (#unstaged_list > 0)
	if has_changes then
		table.insert(formatted_lines, "")
	end

	local function format_and_append(list, section)
		for _, f in ipairs(list) do
			local name = vim.fn.fnamemodify(f.path, ":t")
			local path_text = name
			local over_limit_before_trunc = false

			-- If collision exists across distinct paths, show full path (simplest "smart fold")
			if (name_counts[name] or 0) > 1 then
				path_text = f.path
			end

			-- Truncate path if too long
			over_limit_before_trunc = vim.fn.strchars(path_text) > max_len
			if over_limit_before_trunc then
				local parts = vim.split(path_text, "/")
				if #parts > 1 then
					local built = parts[#parts]
					for i = #parts - 1, 1, -1 do
						local candidate = parts[i] .. "/" .. built
						if vim.fn.strchars("…/" .. candidate) <= max_len then
							built = candidate
						else
							break
						end
					end
					path_text = "…/" .. built
				end
				if vim.fn.strchars(path_text) > max_len then
					path_text = truncate_text(path_text, max_len)
				end
			end

			local mark = f.status
			if f.partial then
				mark = mark .. "*"
			end

			local display_line = string.format("%-2s %s", mark, path_text)
			local full_line = string.format("%-2s %s", mark, f.path)
			table.insert(formatted_lines, display_line)
			self.line_meta[#formatted_lines] = {
				full_line = full_line,
				full_path = f.path,
				orig_path = f.orig_path,
				hover_col = 3,
				hover_text = f.path,
				section = section,
				partial = f.partial,
				show_hover = (display_line ~= full_line) or over_limit_before_trunc,
			}
		end
	end

	local staged_heading_hl = pick_hl("fugitiveStagedHeading", "Include")
	local unstaged_heading_hl = pick_hl("fugitiveUnstagedHeading", "Macro")
	local count_hl = pick_hl("fugitiveCount", "Number")

	if #staged_list > 0 then
		local header_line, spans = format_section_header("Staged", #staged_list, staged_totals, staged_heading_hl, count_hl)
		table.insert(formatted_lines, header_line)
		table.insert(header_highlights, { row = #formatted_lines - 1, spans = spans })
		format_and_append(staged_list, "staged")
	end

	if #unstaged_list > 0 then
		if #staged_list > 0 then
			table.insert(formatted_lines, "")
		end
		local header_line, spans =
			format_section_header("Unstaged", #unstaged_list, unstaged_totals, unstaged_heading_hl, count_hl)
		table.insert(formatted_lines, header_line)
		table.insert(header_highlights, { row = #formatted_lines - 1, spans = spans })
		format_and_append(unstaged_list, "unstaged")
	end

	if not has_changes then
		table.insert(formatted_lines, "")
		table.insert(formatted_lines, "No changes.")
	end

	vim.bo[s_buf].modifiable = true
	vim.api.nvim_buf_set_lines(s_buf, 0, -1, false, formatted_lines)
	vim.bo[s_buf].modifiable = false

	vim.api.nvim_buf_clear_namespace(s_buf, header_ns, 0, -1)
	for _, entry in ipairs(header_highlights) do
		for _, span in ipairs(entry.spans) do
			vim.api.nvim_buf_set_extmark(s_buf, header_ns, entry.row, span.start_col, {
				end_col = span.end_col,
				hl_group = span.hl,
				priority = 200,
			})
		end
	end
	if s_win and vim.api.nvim_win_is_valid(s_win) then
		local target_row = nil
		if focus_section and focus_index then
			local section_count = 0
			local last_section_row = nil
			for row = 1, #formatted_lines do
				local meta = self.line_meta[row]
				if meta and meta.full_path and meta.section == focus_section then
					section_count = section_count + 1
					last_section_row = row
					if section_count == focus_index then
						target_row = row
						break
					end
				end
			end

			if not target_row then
				target_row = last_section_row
			end
		end

		if not target_row and focus_row then
			local clamped_row = math.max(1, math.min(#formatted_lines, focus_row))
			local function actionable_row(row)
				local meta = self.line_meta[row]
				if meta and meta.full_path then
					return row
				end
				return nil
			end

			target_row = actionable_row(clamped_row)
			if not target_row then
				for distance = 1, #formatted_lines do
					local down = actionable_row(clamped_row + distance)
					if down then
						target_row = down
						break
					end

					local up = actionable_row(clamped_row - distance)
					if up then
						target_row = up
						break
					end
				end
			end
		end

		if not target_row and focus_path then
			for row = 1, #formatted_lines do
				local meta = self.line_meta[row]
				if meta and meta.full_path == focus_path then
					if focus_section == nil or meta.section == focus_section then
						target_row = row
						break
					end
					target_row = target_row or row
				end
			end
		end

		if target_row then
			pcall(vim.api.nvim_win_set_cursor, s_win, { target_row, 0 })
		end
	end
	self:render_hover()
end

---Re-format cached status rows for a resized popup without re-running git commands.
---@param total_width integer
function StatusPane:rerender(total_width)
	if not self.popup or not self.last_snapshot then
		return
	end

	self:render_snapshot(self.last_snapshot, total_width)
end

---Refresh status contents and cached full-row metadata asynchronously.
---@param git CommitPadGit
---@param root string
---@param total_width integer
---@param focus_path? string
---@param focus_section? "staged"|"unstaged"
---@param focus_row? integer
---@param focus_index? integer
function StatusPane:refresh_async(git, root, total_width, focus_path, focus_section, focus_row, focus_index)
	if not self.popup then
		self.action_in_flight = false
		return
	end

	local s_buf = self.popup.bufnr
	self.refresh_seq = self.refresh_seq + 1
	local seq = self.refresh_seq

	local status_done = false
	local branch_done = false
	local staged_list, unstaged_list, totals
	local branch_name = "(unknown)"

	local function try_finish()
		if not status_done or not branch_done then
			return
		end
		vim.schedule(function()
			if seq ~= self.refresh_seq then
				return
			end
			self.action_in_flight = false
			if not vim.api.nvim_buf_is_valid(s_buf) then
				return
			end

			self.last_snapshot = {
				staged_list = staged_list,
				unstaged_list = unstaged_list,
				totals = totals,
				branch_name = branch_name,
			}
			self:render_snapshot(self.last_snapshot, total_width, focus_path, focus_section, focus_row, focus_index)
		end)
	end

	git.get_status_files_async(root, function(staged, unstaged, diff_totals)
		staged_list = staged
		unstaged_list = unstaged
		totals = diff_totals
		status_done = true
		try_finish()
	end)

	if git.get_branch_label_async then
		git.get_branch_label_async(root, function(label)
			branch_name = label
			branch_done = true
			try_finish()
		end)
	else
		vim.schedule(function()
			local resolved = git.current_branch and git.current_branch(root) or nil
			if not resolved and git.out then
				local short_head = git.out({ "git", "rev-parse", "--short", "HEAD" }, root)
				if short_head and short_head ~= "" then
					resolved = "detached@" .. short_head
				end
			end
			branch_name = resolved or "(unknown)"
			branch_done = true
			try_finish()
		end)
	end
end

---@param result table|nil
---@param fallback string
---@return string
local function format_action_error(result, fallback)
	local err = ""
	if result then
		err = Utils.trim(result.stderr or "")
		if err == "" then
			err = Utils.trim(result.stdout or "")
		end
	end
	if err == "" then
		return fallback
	end
	return err
end

---@class CommitPadStatusCursorActionOpts
---@field execute fun(git: CommitPadGit, root: string, path: string, callback: fun(result: table|nil))
---@field verb string
---@field error_fallback string

---Run a stage/unstage-like action against the file under cursor.
---@param self CommitPadStatusPane
---@param git CommitPadGit
---@param root string
---@param total_width integer
---@param meta CommitPadStatusLineMeta
---@param opts CommitPadStatusCursorActionOpts
---@param row integer
---@param section_index integer
local function run_file_action(self, git, root, total_width, meta, opts, row, section_index)
	if self.action_in_flight then
		return
	end

	local path = meta.full_path
	if not path then
		Utils.notify("No file under cursor.", vim.log.levels.WARN)
		return
	end

	self.action_in_flight = true
	opts.execute(git, root, path, function(result)
		vim.schedule(function()
			if result and result.code == 0 then
				self:refresh_async(git, root, total_width, nil, meta.section, row, section_index)
				return
			end
			self.action_in_flight = false
			Utils.notify(
				string.format(
					"Failed to %s `%s`: %s",
					opts.verb,
					path,
					format_action_error(result, opts.error_fallback)
				),
				vim.log.levels.ERROR
			)
		end)
	end)
end

---@return CommitPadStatusLineMeta|nil
---@return integer|nil
---@return integer|nil
function StatusPane:file_under_cursor()
	if not self.popup then
		return nil
	end

	local s_win = self.popup.winid
	if not s_win or not vim.api.nvim_win_is_valid(s_win) then
		return nil
	end

	local row = vim.api.nvim_win_get_cursor(s_win)[1]
	local meta = self.line_meta[row]
	if not meta or not meta.full_path then
		return nil
	end

	local section_index = 0
	for index = 1, row do
		local row_meta = self.line_meta[index]
		if row_meta and row_meta.full_path and row_meta.section == meta.section then
			section_index = section_index + 1
		end
	end

	return meta, row, section_index
end

---Toggle stage/unstage for file under cursor in status pane and refresh status view.
---@param git CommitPadGit
---@param root string
---@param total_width integer
function StatusPane:toggle_stage_under_cursor(git, root, total_width)
	local meta, row, section_index = self:file_under_cursor()
	if not meta then
		Utils.notify("No file under cursor.", vim.log.levels.WARN)
		return
	end

	local opts = nil
	if meta.section == "staged" then
		local unstage_target = meta.orig_path and { meta.orig_path, meta.full_path } or meta.full_path
		opts = {
			execute = function(git_mod, cwd, _, callback)
				git_mod.unstage_file_async(cwd, unstage_target, callback)
			end,
			verb = "unstage",
			error_fallback = "git unstage failed.",
		}
	elseif meta.section == "unstaged" then
		opts = {
			execute = function(git_mod, cwd, path, callback)
				git_mod.stage_file_async(cwd, path, callback)
			end,
			verb = "stage",
			error_fallback = "git add failed.",
		}
	else
		Utils.notify("No actionable file under cursor.", vim.log.levels.WARN)
		return
	end

	run_file_action(self, git, root, total_width, meta, opts, row, section_index)
end

---Attach status hover autocmds to a shared lifecycle augroup.
---@param augroup integer
function StatusPane:setup_autocmds(augroup)
	if not self.popup then
		return
	end

	vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, {
		group = augroup,
		buffer = self.popup.bufnr,
		callback = function()
			self:render_hover()
		end,
	})
	vim.api.nvim_create_autocmd("WinScrolled", {
		group = augroup,
		callback = function()
			local s_win = self.popup and self.popup.winid
			if s_win and vim.v.event[tostring(s_win)] then
				self:render_hover()
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufLeave", {
		group = augroup,
		buffer = self.popup.bufnr,
		callback = function()
			self:clear_hover()
		end,
	})
end

---Apply syntax highlights for status marks and branch line.
function StatusPane:apply_highlights()
	if not self.popup or not self.popup.winid or not vim.api.nvim_win_is_valid(self.popup.winid) then
		return
	end

	local branch_hl = pick_hl("fugitiveHeader", "Label")

	-- Apply status-pane match highlights in the popup window context.
	vim.api.nvim_win_call(self.popup.winid, function()
		-- Branch line (row 1): match fugitive's "Head:" label color.
		vim.fn.matchaddpos(branch_hl, { { 1 } }, 15)
		-- STRICT regex: ^Char then optional * then whitespace.
		vim.fn.matchadd("String", [[\v^A\*?\s]])    -- Green (Added)
		vim.fn.matchadd("Function", [[\v^M\*?\s]])  -- Blue (Modified)
		vim.fn.matchadd("ErrorMsg", [[\v^D\*?\s]])  -- Red (Deleted)
		vim.fn.matchadd("WarningMsg", [[\v^R\*?\s]]) -- Orange (Renamed)
		vim.fn.matchadd("ErrorMsg", [[\v^U\*?\s]])   -- Red (Unmerged)
		vim.fn.matchadd("WarningMsg", [[\v^\?\*?\s]]) -- Orange/Warn (Untracked)
		-- Highlight star specifically with high priority
		vim.fn.matchadd("Special", [[\v^.\zs\*\ze\s]], 20)
	end)
end

---Yank canonical value from status line(s), excluding status prefixes like "M " for file rows.
function StatusPane:yank_line()
	if not self.popup then
		return
	end

	local s_buf = self.popup.bufnr
	local s_win = self.popup.winid
	if not s_win or not vim.api.nvim_win_is_valid(s_win) then
		return
	end

	local line_count = vim.api.nvim_buf_line_count(s_buf)
	local start_row = vim.api.nvim_win_get_cursor(s_win)[1]
	local end_row = math.min(line_count, start_row + vim.v.count1 - 1)
	local yanked = {}

	for row = start_row, end_row do
		local meta = self.line_meta[row]
		if meta then
			if meta.full_path then
				table.insert(yanked, meta.full_path)
			else
				table.insert(yanked, meta.full_line)
			end
		else
			local text = vim.api.nvim_buf_get_lines(s_buf, row - 1, row, false)[1] or ""
			table.insert(yanked, text)
		end
	end

	local payload = table.concat(yanked, "\n") .. "\n"
	local reg = vim.v.register
	if reg == "" then
		reg = '"'
	end
	if reg == "_" then
		return
	end

	vim.fn.setreg(reg, payload, "V")
	if reg ~= '"' then
		vim.fn.setreg('"', payload, "V")
	end
	vim.fn.setreg("0", payload, "V")
end

return M
