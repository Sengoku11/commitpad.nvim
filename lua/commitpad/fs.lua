---@type CommitPadGit
local Git = require("commitpad.git")

---@class CommitPadFS
local M = {}

-- PERF: Memoize path resolution to eliminate process spawning overhead (~10-30ms) on repeated toggles.
local cache = {}

--- Create directory if it doesn't exist.
---@param path string
function M.ensure_dir(path)
	vim.fn.mkdir(path, "p")
end

--- Find an existing buffer matching an exact file path (avoids bufnr() globbing).
---@param path string
---@return integer bufnr or -1 if not found
local function find_buf_by_path(path)
	local target = vim.fs.normalize(path)
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(b) then
			local name = vim.api.nvim_buf_get_name(b)
			if name ~= "" and vim.fs.normalize(name) == target then
				return b
			end
		end
	end
	return -1
end

--- Return distinct files for body, title, and footer for the current worktree.
---@param is_amend boolean
---@param root_override? string
---@return string|nil body_path
---@return string|nil title_path
---@return string|nil footer_path
---@return string|nil root
function M.draft_paths_for_worktree(is_amend, root_override)
	local base = root_override or vim.uv.cwd()
	local key = base .. "|" .. tostring(is_amend)

	if cache[key] then
		local res = cache[key]
		local dir = vim.fs.dirname(res[1])
		if dir and not vim.uv.fs_stat(dir) then
			M.ensure_dir(dir)
		end
		return res[1], res[2], res[3], res[4]
	end

	local root = root_override or Git.worktree_root()
	if not root then
		return nil, nil, nil, nil
	end
	local gitdir = Git.worktree_gitdir(root)
	if not gitdir then
		return nil, nil, nil, nil
	end
	local dir = gitdir .. "/commitpad"
	M.ensure_dir(dir)

	local prefix = is_amend and "amend" or "draft"
	local result = {
		dir .. "/" .. prefix .. ".md",
		dir .. "/" .. prefix .. ".title",
		dir .. "/" .. prefix .. ".footer",
		root,
	}

	cache[key] = result
	return result[1], result[2], result[3], result[4]
end

--- Clear amend title/body drafts while preserving amend footer.
---@param root? string
function M.clear_amend_drafts(root)
	local amend_body, amend_title = M.draft_paths_for_worktree(true, root)

	local function wipe(path)
		if not path then
			return
		end

		local b = find_buf_by_path(path)
		if b ~= -1 and vim.api.nvim_buf_is_valid(b) then
			vim.api.nvim_buf_set_lines(b, 0, -1, false, {})
			vim.api.nvim_buf_call(b, function()
				vim.cmd("silent! write")
			end)
		else
			vim.fn.writefile({}, path)
		end
	end

	wipe(amend_body)
	wipe(amend_title)
end

return M
